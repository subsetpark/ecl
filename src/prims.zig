//! The stack and control primitives, and the installer for the closed set of
//! kernel words.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const dict = @import("dict.zig");
const equal = @import("equal.zig");
const intern = @import("intern.zig");
const lexer = @import("lexer.zig");
const printer = @import("print.zig");
const env = @import("env.zig");
const machine = @import("machine.zig");
const floor = @import("floor.zig");
const module_prims = @import("module_prims.zig");
const combinators = @import("combinators.zig");
const kernels = @import("kernels.zig");
const kernel_storage = @import("kernel_storage.zig");
const kernel_flat = @import("kernel_flat.zig");
const task_prims = @import("task_prims.zig");
const test_prims = @import("test_prims.zig");
const Value = value.Value;
const Fiber = machine.Fiber;
const MachineError = machine.MachineError;
pub fn install(core: *env.BuildingEnv) error{OutOfMemory}!void {
    const definitions = comptime [_]env.BuiltinWord{
        .{ .name = "dup", .primitive = dup, .effect = "x -- x x", .doc = "Duplicate the top stack value." },
        .{ .name = "swap", .primitive = swap, .effect = "x y -- y x", .doc = "Exchange the top two stack values." },
        .{ .name = "over", .primitive = over, .effect = "x y -- x y x", .doc = "Copy the value beneath the top of the stack onto the top." },
        .{ .name = "pop", .primitive = pop, .effect = "x --", .doc = "Discard the top stack value." },
        .{ .name = "id", .primitive = identity, .effect = "x -- x", .doc = "Return the top value unchanged. Inside a measured quotation it takes the value from beneath, so `(pop id)` selects the second value." },
        .{ .name = "retain", .primitive = retain, .effect = "... counts -- ...", .doc = "Keep each of the values beneath `counts` as many times as its count, in order: the first count applies to the deepest of them, and the values consumed are as many as `counts` holds. The stack form of `where at`." },
        .{ .name = "nip", .primitive = nip, .effect = "x y -- y", .doc = "Discard the second value on the stack." },
        .{ .name = "dup2", .primitive = dup2, .effect = "x y -- x y x y", .doc = "Copy the top two stack values onto the top, preserving their order." },
        .{ .name = "rollup", .primitive = rollup, .effect = "x y z -- z x y", .doc = "Rotate the top three stack values upward." },
        .{ .name = "rolldown", .primitive = rolldown, .effect = "x y z -- y z x", .doc = "Rotate the top three stack values downward." },
        .{ .name = "stack", .primitive = stack, .effect = null, .doc = "Copy the operand stack into a bottom-to-top list while leaving every original value in place." },
        .{ .name = "match?", .primitive = match, .effect = "left right -- bool", .doc = "Compare two whole values for equality." },
        .{ .name = "type", .primitive = typeWord, .effect = "value -- type", .doc = "Return the value's kind as a symbol: one of `int`, `float`, `char`, `symbol`, `list`, `dict`, `task`, `port`, or `address`." },
        .{ .name = "execute", .primitive = execute, .effect = "word -- ...", .doc = "Evaluate a symbol's binding and dispatch." },
        .{ .name = "parse", .primitive = parse, .effect = "string -- quotation", .doc = "Parse source text into an unevaluated quotation. Reading interns every symbol and word in the string." },
        .{ .name = "chars", .primitive = chars, .effect = "value -- string", .doc = "Return a value's text content as a string." },
        .{ .name = "bytes", .primitive = bytesWord, .effect = "value -- bytes", .doc = "Encode a UTF-8 string as a byte list: an integer list whose elements are 0 through 255." },
        .{ .name = "bytes?", .primitive = bytesPredicate, .effect = "value -- bool", .doc = "Return 1 when the value is a byte list, a list of integers in `0...255` such as `bytes` returns and `stream.write` accepts as one piece, and 0 for anything else, including a string." },
        .{ .name = "symbol", .primitive = symbolWord, .effect = "value -- symbol", .doc = "Given a string, return the symbol with the same spelling. Returns a symbol unchanged." },
        .{ .name = "intern", .primitive = internWord, .effect = "value -- symbol", .doc = "Given a string, return the symbol with the same spelling. Returns a symbol unchanged. A new valid spelling is added to the intern table. Interned symbols live for the whole process and are never reclaimed, and the table's capacity is fixed, so interning unbounded external input can exhaust it and fail with out-of-memory." },
        .{ .name = "int", .primitive = intWord, .effect = "value -- int", .doc = "Convert a value to an int, or parse a string representation of an int." },
        .{ .name = "float", .primitive = floatWord, .effect = "value -- float", .doc = "Convert a value to a float, or parse a string representation of a float." },
        .{ .name = "char", .primitive = charWord, .effect = "value -- chars", .doc = "Return a char unchanged, or the char with an int's codepoint. A string is returned unchanged, and a list of chars or codepoints becomes the string of those chars. An int or list element outside the Unicode scalar range is `domain`. Unlike `chars`, integers are codepoints, not UTF-8 bytes." },
        .{ .name = "@attempt", .primitive = attempt, .effect = "quotation -- result", .doc = "Run the quotation as a new unit on an empty, isolated stack. It will push a result object, containing either `ok <values>` with the successful stack values as a list, or `{err <error dict>}`." },
        .{ .name = "raise", .primitive = raise, .effect = "error --", .doc = "Raise an error from an error dict." },
        .{ .name = "assert", .primitive = assertWord, .effect = "bool error --", .doc = "Raise `error` unless `bool` is 1." },
        .{ .name = "fail", .primitive = failWord, .effect = "msg --", .doc = "Raise an error with the shape `{kind user msg msg}`." },
        .{ .name = "args", .primitive = args, .effect = "-- arguments", .doc = "The process arguments following the script or source, as a list of strings." },
        .{ .name = "exit", .primitive = exit, .effect = "status --", .doc = "Called from the root unit, cancel and quiesce all descendants, then terminate the process with the given status." },
        .{ .name = "getenv", .primitive = getenv, .effect = "name -- value", .doc = "Return the value of the variable `name` in the process environment." },
    };
    try core.installBuiltins(&definitions);
    try combinators.install(core);
    try kernels.install(core);
    try module_prims.install(core);
    try task_prims.install(core);
    try test_prims.install(core);
}
/// The words that only move values.
pub const Shuffle = enum { dup, swap, over, pop };

pub fn shuffle(primitive: env.PrimitiveImpl) ?Shuffle {
    if (primitive == &dup) return .dup;
    if (primitive == &swap) return .swap;
    if (primitive == &over) return .over;
    if (primitive == &pop) return .pop;
    return null;
}

fn dup(fiber: *Fiber) MachineError!void {
    try fiber.require(1);
    try fiber.pushBorrowed(fiber.stack.items[fiber.stack.items.len - 1]);
}
fn swap(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    const items = fiber.stack.items;
    std.mem.swap(Value, &items[items.len - 1], &items[items.len - 2]);
}
fn over(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    try fiber.pushBorrowed(fiber.stack.items[fiber.stack.items.len - 2]);
}
fn pop(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    item.deinit();
}
/// Implements `id`, which requires its operand without changing it. Over a
/// soft floor the check admits the value, and that is all the word does.
fn identity(fiber: *Fiber) MachineError!void {
    try fiber.require(1);
}
/// Implements `retain`, which works in three passes:
///
/// 1. It checks its counts.
/// 2. It takes one value per count off the stack.
/// 3. It pushes each value back as many times as its count, the deepest
///    first.
///
/// All three passes are user-sized, so each advances only as far as the
/// turn's work budget allows. When the budget covers the whole mask, the
/// word finishes where it is invoked.
fn retain(fiber: *Fiber) MachineError!void {
    var counts = try fiber.popValue();
    defer counts.deinit();
    if (counts.borrow() != .list) return fiber.typeError("a list of counts");
    const count: usize = @intCast(counts.borrow().list.length());
    // The count is checked before it sizes the buffer, and the check admits
    // no values.
    try floor.requireReachable(fiber, count);
    const buffer = try heap.OwnedValueBuffer.init(fiber.releases, count);
    var state: RetainDriver = .{
        .counts = .init(counts.take().list),
        .taken = .init(buffer),
        .count = count,
        .word = fiber.active_word,
    };
    const finished = state.work(fiber) catch |err| {
        heap.deinitDriverFields(fiber.releases, fiber.allocator, &state);
        return err;
    };
    if (!finished) return fiber.startDriver(state);
    heap.deinitDriverFields(fiber.releases, fiber.allocator, &state);
}

const RetainDriver = struct {
    counts: heap.Owned(*value.ListHandle),
    /// The values that the counts apply to, with the top of the stack
    /// first.
    taken: heap.Owned(heap.OwnedValueBuffer),
    count: usize,
    word: intern.TraceWord,
    index: usize = 0,
    /// The number of copies of the value at `index` already pushed.
    copies: usize = 0,
    phase: enum { validate, take, keep } = .validate,

    /// The driver marks its word active before it checks for cancellation, so
    /// a cancellation is attributed to that word.
    pub const cancellation: machine.DriverCancellation = .own;
    pub const ownership: heap.DriverOwnership = .fields;

    /// Advances the work, and returns whether the word has finished. Nothing
    /// is taken until every count has been checked, so a bad count leaves the
    /// stack as it was.
    fn work(self: *RetainDriver, fiber: *Fiber) MachineError!bool {
        const budget = fiber.workBudget();
        const counts: Value = .{ .list = self.counts.borrow() };
        while (true) switch (self.phase) {
            .validate => {
                const end = self.index + budget.take(self.count - self.index);
                while (self.index != end) : (self.index += 1) {
                    const item = list.atUnchecked(counts, self.index);
                    if (item != .int) return fiber.typeError("a list of int counts");
                    if (item.int < 0) return fiber.fail(.domain, "retain counts must be nonnegative");
                }
                if (self.index != self.count) return false;
                self.index = 0;
                self.phase = .take;
            },
            .take => {
                const end = self.index + budget.take(self.count - self.index);
                while (self.index != end) : (self.index += 1) {
                    var taken = try fiber.popValue();
                    self.taken.borrowMut().appendOwned(taken.take());
                }
                if (self.index != self.count) return false;
                self.index = 0;
                self.phase = .keep;
            },
            .keep => {
                while (self.index != self.count) {
                    const wanted: usize = @intCast(list.atUnchecked(counts, self.index).int);
                    const item = self.taken.borrow().values()[self.count - 1 - self.index];
                    const granted = budget.take(wanted - self.copies);
                    for (0..granted) |_| {
                        heap.retainValue(item);
                        try fiber.pushOwned(item);
                    }
                    self.copies += granted;
                    if (self.copies != wanted) return false;
                    // Moving to the next value costs its own unit, so a mask
                    // of zeros is bounded like any other mask.
                    if (budget.take(1) == 0) return false;
                    self.copies = 0;
                    self.index += 1;
                }
                return true;
            },
        };
    }

    pub fn advance(fiber: *Fiber, self: *RetainDriver) MachineError!machine.WorkProgress {
        fiber.active_word = self.word;
        try fiber.pollKernel();
        return if (try self.work(fiber)) .completed else .stepped;
    }
};
fn nip(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    try swap(fiber);
    try pop(fiber);
}
fn dup2(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var copies = try fiber.reserveStack(2);
    const items = fiber.stack.items;
    const x = items[items.len - 2];
    const y = items[items.len - 1];
    copies.pushBorrowed(x);
    copies.pushBorrowed(y);
}
fn rollup(fiber: *Fiber) MachineError!void {
    try fiber.require(3);
    const top = fiber.stack.items[fiber.stack.items.len - 3 ..];
    std.mem.rotate(Value, top, 2);
}
fn rolldown(fiber: *Fiber) MachineError!void {
    try fiber.require(3);
    const top = fiber.stack.items[fiber.stack.items.len - 3 ..];
    std.mem.rotate(Value, top, 1);
}

/// A retained, bottom-to-top copy of the visible operand window. The copy is
/// captured in chunks, because the window is user-sized. The exact backing
/// allocation never moves while a later cursor borrows it.
const StackSnapshot = struct {
    values: heap.OwnedValueBuffer,
    depth: usize,
    index: usize = 0,

    fn init(fiber: *Fiber) error{OutOfMemory}!StackSnapshot {
        const depth = fiber.available();
        return .{
            .values = try .init(fiber.releases, depth),
            .depth = depth,
        };
    }

    fn advanceCapture(self: *StackSnapshot, fiber: *Fiber) bool {
        std.debug.assert(fiber.available() == self.depth);
        const end = self.index + fiber.workBudget().take(self.depth - self.index);
        // The snapshot is a list built from stack values, so each value enters
        // it as data (`value.datum`), as `cons` would store it.
        while (self.index != end) : (self.index += 1)
            self.values.appendBorrowed(value.datum(fiber.visibleOperandBorrowed(self.index)));
        return self.index == self.depth;
    }

    fn items(self: *const StackSnapshot) []const Value {
        std.debug.assert(self.index == self.depth);
        return self.values.values();
    }

    pub fn retire(self: *StackSnapshot, _: *heap.ReleaseDomain) void {
        self.values.deinit();
    }
};

fn stack(fiber: *Fiber) MachineError!void {
    try fiber.startDriver(StackSnapshotDriver{
        .snapshot = .init(try .init(fiber)),
    });
}

const StackSnapshotDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;

    snapshot: heap.Owned(StackSnapshot),
    materializer: ?heap.Owned(list.ValueMaterializer) = null,
    result: ?heap.Owned(Value) = null,

    pub fn advance(fiber: *Fiber, self: *StackSnapshotDriver) MachineError!machine.WorkProgress {
        if (!self.snapshot.borrowMut().advanceCapture(fiber)) return .stepped;

        if (self.materializer == null) {
            self.materializer = .init(.init(fiber.allocator, self.snapshot.borrow().items()));
            return .stepped;
        }
        if (self.result == null) switch (try self.materializer.?.borrowMut().advance(fiber.workBudget())) {
            .pending => return .stepped,
            .complete => |result| {
                self.result = .init(result);
                return .stepped;
            },
        };

        self.snapshot.deinit(fiber.releases, fiber.allocator);
        const result = self.result.?.take();
        self.result = null;
        return .{ .output = result };
    }
};

fn match(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var right = try fiber.popValue();
    defer right.deinit();
    var left = try fiber.popValue();
    defer left.deinit();
    // Only a list compared with a list, or a dict compared with a dict, has
    // structure to walk. Every other pair needs one comparison, which the
    // cursor would reach only after allocating a worklist and a driver to
    // hold it.
    if (equal.matchWithoutStructure(left.borrow(), right.borrow())) |matches| {
        return fiber.pushOwned(.{ .int = @intFromBool(matches) });
    }
    const cursor = try equal.MatchCursor.init(fiber.allocator, left.borrow(), right.borrow());
    try fiber.startDriver(MatchDriver{
        .left = .init(left.take()),
        .right = .init(right.take()),
        .cursor = .init(cursor),
    });
}

const MatchDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    left: heap.Owned(Value),
    right: heap.Owned(Value),
    cursor: heap.Owned(equal.MatchCursor),

    pub fn advance(fiber: *Fiber, self: *MatchDriver) MachineError!machine.WorkProgress {
        return switch (try self.cursor.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |matches| .{ .output = .{ .int = @intFromBool(matches) } },
        };
    }
};
fn typeWord(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    const spelling: []const u8 = switch (item.borrow()) {
        .int => "int",
        .float => "float",
        .char => "char",
        .symbol => "symbol",
        .list => "list",
        .dict => "dict",
        .task => "task",
        .port => "port",
        .address => "address",
    };
    try fiber.pushOwned(.{ .symbol = .{ .name = try intern.intern(spelling) } });
}
fn execute(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    const word = switch (item.borrow()) {
        // `execute` runs the word that a symbol refers to, whether or not the
        // occurrence is quoted.
        .symbol => |word| value.Symbol{ .name = word.name, .link = env.unquoted(word.link) },
        else => return fiber.typeError("a symbol"),
    };
    try fiber.executeWord(word);
}
fn parse(fiber: *Fiber) MachineError!void {
    var source_value = try fiber.popString();
    defer source_value.deinit();
    const source = source_value.borrow();
    try fiber.startDriver(ParseDriver{
        .source_value = .init(source_value.take()),
        .encoder = .init(.init(fiber.allocator, source)),
    });
}
const ParseDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    source_value: heap.Owned(Value),
    encoder: heap.Owned(kernel_storage.StringEncoder),
    source: ?heap.Owned([]u8) = null,
    pub fn advance(fiber: *Fiber, self: *ParseDriver) MachineError!machine.WorkProgress {
        if (self.source == null) switch (self.encoder.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCodepoint => return fiber.fail(.domain, "string contains an invalid Unicode scalar"),
        }) {
            .pending => return .stepped,
            .complete => |source| self.source = .init(source),
        };
        const source = self.source.?.take();
        self.source = null;
        fiber.retireDriver(self);
        try fiber.parseSourceOwned(source);
        return .detached;
    }
};

pub const NumericParseTarget = enum {
    integer,
    float,

    pub fn spelling(self: NumericParseTarget) []const u8 {
        return switch (self) {
            .integer => "int",
            .float => "float",
        };
    }
};

// ── Kind conversions ────────────────────────────────────────────────────────
//
// Each word identifies its target kind and accepts the documented source
// kinds, and it fails with `'type` for anything else. For conversion to
// text, one polymorphic word (`chars`) is enough, because every source has
// one text content. For conversion from text, the target must be stated
// (`int`, `float`, `char`, `symbol`, `bytes`), because a string alone does
// not determine what it should become. `str` remains the readable
// representation and `parse` remains the reader, and neither is a
// conversion.

const chars_expected = "a string, symbol, word, char, or byte list";

fn chars(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    switch (item.borrow()) {
        .list => {
            if (item.borrow().isString()) return fiber.pushOwned(item.take());
            const encoder = kernel_storage.ByteVectorEncoder.init(fiber.allocator, item.borrow());
            try fiber.startDriver(BytesToCharsDriver{
                .source_value = .init(item.take()),
                .encoder = .init(encoder),
            });
        },
        .symbol => |id| try startSpellingChars(fiber, id.name),
        .char => |codepoint| {
            const one = [_]u32{codepoint};
            try fiber.pushOwned(try list.fromCodepoints(fiber.allocator, &one));
        },
        else => return fiber.typeError(chars_expected),
    }
}

/// Starts building the string of an interned spelling. Spellings are bytes
/// that live for the whole process and are validated as UTF-8 when they are
/// interned, so the driver borrows them and owns only the string it builds.
fn startSpellingChars(fiber: *Fiber, id: u32) MachineError!void {
    try fiber.startDriver(SpellingCharsDriver{
        .text = .init(.init(fiber.allocator, intern.get(id))),
    });
}

const SpellingCharsDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    text: heap.Owned(kernel_storage.Utf8Materializer),

    pub fn advance(fiber: *Fiber, self: *SpellingCharsDriver) MachineError!machine.WorkProgress {
        return switch (self.text.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return invalidUtf8(fiber, "spelling is not valid UTF-8"),
        }) {
            .pending => .stepped,
            .complete => |text| .{ .output = text },
        };
    }
};

fn invalidUtf8(fiber: *Fiber, message: []const u8) MachineError {
    const failure = fiber.fail(.domain, message);
    fiber.addErrorReason(.{ .symbol = .{ .name = intern.intern("invalid-utf8") catch return error.OutOfMemory } });
    return failure;
}

const BytesToCharsDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    source_value: heap.Owned(Value),
    encoder: heap.Owned(kernel_storage.ByteVectorEncoder),
    bytes: ?heap.Owned(kernel_storage.ByteVector) = null,
    text: ?heap.Owned(kernel_storage.Utf8Materializer) = null,

    pub fn advance(fiber: *Fiber, self: *BytesToCharsDriver) MachineError!machine.WorkProgress {
        if (self.bytes == null) switch (self.encoder.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidByte => return fiber.typeError(chars_expected),
        }) {
            .pending => return .stepped,
            .complete => |bytes| {
                self.bytes = .init(bytes);
                self.text = .init(.init(fiber.allocator, self.bytes.?.borrowMut().bytes()));
                return .stepped;
            },
        };
        return switch (self.text.?.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return invalidUtf8(fiber, "byte list is not valid UTF-8"),
        }) {
            .pending => .stepped,
            .complete => |text| .{ .output = text },
        };
    }
};

fn bytesWord(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    if (item.borrow() != .list) return fiber.typeError("a string or byte list");
    if (item.borrow().isString()) {
        const encoder = kernel_storage.StringEncoder.init(fiber.allocator, item.borrow());
        return fiber.startDriver(StringBytesDriver{
            .source_value = .init(item.take()),
            .encoder = .init(encoder),
        });
    }
    const encoder = kernel_storage.ByteVectorEncoder.init(fiber.allocator, item.borrow());
    try fiber.startDriver(ByteListIdentityDriver{
        .source_value = .init(item.take()),
        .encoder = .init(encoder),
    });
}

fn bytesPredicate(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    const source = item.borrow();
    if (source != .list) return fiber.pushOwned(.{ .int = 0 });
    switch (source.list.kind()) {
        .leaf_u8 => return fiber.pushOwned(.{ .int = 1 }),
        .leaf_i64, .generic_spine => {},
        else => return fiber.pushOwned(.{ .int = 0 }),
    }
    if (source.list.length() == 0) return fiber.pushOwned(.{ .int = 1 });
    try fiber.startDriver(BytesPredicate{ .source = .init(item.take()) });
}

/// The work driver for `bytes?` over an int list or a generic list, one
/// block at a time. An int leaf is checked by each block's minimum and
/// maximum, and a generic list is checked element by element.
const BytesPredicate = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    source: heap.Owned(Value),
    index: usize = 0,

    pub fn advance(fiber: *Fiber, self: *BytesPredicate) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        const source = self.source.borrow();
        const count: usize = @intCast(source.list.length());
        while (!work.exhausted()) {
            if (self.index == count) return .{ .output = .{ .int = 1 } };
            const end = self.index + work.take(count - self.index);
            const accepted = switch (source.list.kind()) {
                .leaf_i64 => range: {
                    var low: i64 = std.math.maxInt(i64);
                    var high: i64 = std.math.minInt(i64);
                    for (heap.i64s(source.list)[self.index..end]) |number| {
                        low = @min(low, number);
                        high = @max(high, number);
                    }
                    break :range low >= 0 and high <= 255;
                },
                else => each: {
                    for (self.index..end) |position| {
                        const element = list.atUnchecked(source, position);
                        if (element != .int or element.int < 0 or element.int > 255) break :each false;
                    }
                    break :each true;
                },
            };
            if (!accepted) return .{ .output = .{ .int = 0 } };
            self.index = end;
        }
        return .stepped;
    }
};

const StringBytesDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    source_value: heap.Owned(Value),
    encoder: heap.Owned(kernel_storage.StringEncoder),
    encoded: ?heap.Owned([]u8) = null,
    materializer: ?heap.Owned(list.ByteListMaterializer) = null,

    pub fn advance(fiber: *Fiber, self: *StringBytesDriver) MachineError!machine.WorkProgress {
        if (self.encoded == null) switch (self.encoder.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCodepoint => return fiber.fail(.domain, "string contains an invalid Unicode scalar"),
        }) {
            .pending => return .stepped,
            .complete => |encoded| {
                self.encoded = .init(encoded);
                self.materializer = .init(.init(fiber.allocator, self.encoded.?.borrow()));
                return .stepped;
            },
        };
        return switch (try self.materializer.?.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |result| .{ .output = result },
        };
    }
};

/// The work driver for `bytes` over a list that may already be a byte list.
/// A byte list is already bytes, so the driver only checks that the list is
/// one before it returns the same value. Therefore `bytes` is idempotent,
/// like `chars`.
const ByteListIdentityDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    source_value: heap.Owned(Value),
    encoder: heap.Owned(kernel_storage.ByteVectorEncoder),

    pub fn advance(fiber: *Fiber, self: *ByteListIdentityDriver) MachineError!machine.WorkProgress {
        switch (self.encoder.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidByte => return fiber.typeError("a string or byte list"),
        }) {
            .pending => return .stepped,
            .complete => |vector| {
                var owned = vector;
                owned.retire(fiber.releases, fiber.allocator);
                return .{ .output = self.source_value.take() };
            },
        }
    }
};

const SymbolConversion = enum { lookup, insert };

fn symbolWord(fiber: *Fiber) MachineError!void {
    return startSymbolConversion(fiber, .lookup);
}

fn internWord(fiber: *Fiber) MachineError!void {
    return startSymbolConversion(fiber, .insert);
}

fn startSymbolConversion(fiber: *Fiber, mode: SymbolConversion) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    switch (item.borrow()) {
        .symbol => try fiber.pushOwned(item.take()),
        .list => {
            if (!item.borrow().isString()) return fiber.typeError("a string or symbol");
            const encoder = kernel_storage.StringEncoder.init(fiber.allocator, item.borrow());
            try fiber.startDriver(SymbolConversionDriver{
                .source_value = .init(item.take()),
                .encoder = .init(encoder),
                .mode = mode,
            });
        },
        else => return fiber.typeError("a string or symbol"),
    }
}

/// The work driver for `symbol` and `intern`, which differ only in the final
/// cursor. A lookup fails with `'domain` when the name is absent, and an
/// insertion grows the intern table, which lives for the whole process. In
/// both cases the symbol is linked in the root of the activation that built
/// it, as a symbol written there would be. In other words, a symbol built
/// from a string is linked lexically, not dynamically.
const SymbolConversionDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    source_value: heap.Owned(Value),
    encoder: heap.Owned(kernel_storage.StringEncoder),
    mode: SymbolConversion,
    spelling: ?heap.Owned([]u8) = null,
    validation: ?lexer.SymbolCursor = null,
    name: union(enum) {
        none,
        lookup: intern.InternLookupCursor,
        insert: intern.InternInsertionCursor,
    } = .none,

    pub fn advance(fiber: *Fiber, self: *SymbolConversionDriver) MachineError!machine.WorkProgress {
        if (self.spelling == null) switch (self.encoder.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCodepoint => return fiber.fail(.domain, "string contains an invalid Unicode scalar"),
        }) {
            .pending => return .stepped,
            .complete => |spelling| {
                self.spelling = .init(spelling);
                self.validation = .init(spelling);
                return .stepped;
            },
        };
        const work = fiber.workBudget();
        if (self.validation) |*validation| {
            while (work.spend()) switch (validation.advance()) {
                .pending => {},
                .complete => |valid| {
                    if (!valid) return fiber.fail(.domain, "string is not a valid symbol spelling");
                    self.validation = null;
                    const spelling = self.spelling.?.borrow();
                    self.name = switch (self.mode) {
                        .lookup => .{ .lookup = intern.lookupCursor(spelling) },
                        .insert => .{ .insert = intern.insertionCursor(spelling) },
                    };
                    break;
                },
            };
            if (self.validation != null) return .stepped;
        }
        while (work.spend()) switch (self.name) {
            .none => unreachable,
            .lookup => |*cursor| switch (cursor.advance()) {
                .pending => {},
                .complete => |maybe_id| {
                    const id = maybe_id orelse
                        return fiber.fail(.domain, "symbol spelling is not interned; use intern to create it");
                    return .{ .output = .{ .symbol = try fiber.linkedWord(id) } };
                },
            },
            .insert => |*cursor| switch (try cursor.advance()) {
                .pending => {},
                .complete => |id| return .{ .output = .{ .symbol = try fiber.linkedWord(id) } },
            },
        };
        return .stepped;
    }
};

fn intWord(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    switch (item.borrow()) {
        .int => try fiber.pushOwned(item.take()),
        .char => |codepoint| try fiber.pushOwned(.{ .int = codepoint }),
        .list => {
            if (!item.borrow().isString()) return fiber.typeError(int_expected);
            try startNumericParse(fiber, &item, .integer);
        },
        else => return fiber.typeError(int_expected),
    }
}

const int_expected = "an int, char, or integer string (floor, round, or ceil convert a float)";
const float_expected = "a float, int, or numeric string";

fn floatWord(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    switch (item.borrow()) {
        .float => try fiber.pushOwned(item.take()),
        .int => |number| try fiber.pushOwned(.{ .float = @floatFromInt(number) }),
        .list => {
            if (!item.borrow().isString()) return fiber.typeError(float_expected);
            try startNumericParse(fiber, &item, .float);
        },
        else => return fiber.typeError(float_expected),
    }
}

fn charWord(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    switch (item.borrow()) {
        .char => try fiber.pushOwned(item.take()),
        .int => |number| {
            const codepoint = std.math.cast(u21, number) orelse
                return fiber.fail(.domain, "char expects a Unicode scalar value");
            if (!std.unicode.utf8ValidCodepoint(codepoint))
                return fiber.fail(.domain, "char expects a Unicode scalar value");
            try fiber.pushOwned(.{ .char = codepoint });
        },
        .list => {
            if (item.borrow().isString()) return fiber.pushOwned(item.take());
            try fiber.startDriver(CodepointsDriver{ .source = .init(item.take()) });
        },
        else => return fiber.typeError("a char, int, or list of codepoints"),
    }
}

/// The work driver for `char` over a list, which returns the string whose
/// chars are the list's codepoints. This is how a program converts the
/// result of arithmetic back to a string, and it is the only place where a
/// string's width is chosen from the values that it will hold. A profiling
/// pass first finds the widest codepoint, and then a fill pass writes into
/// the writer that width selects. Each pass charges one unit per element.
const CodepointsDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    source: heap.Owned(Value),
    phase: enum { profile, fill } = .profile,
    index: usize = 0,
    max_codepoint: u32 = 0,
    writer: ?heap.Owned(kernel_flat.CodepointWriter) = null,

    fn scalar(fiber: *Fiber, number: i64) MachineError!u32 {
        const narrowed = std.math.cast(u21, number) orelse
            return fiber.fail(.domain, "char expects a Unicode scalar value");
        if (!std.unicode.utf8ValidCodepoint(narrowed))
            return fiber.fail(.domain, "char expects a Unicode scalar value");
        return narrowed;
    }

    fn codepoint(fiber: *Fiber, item: Value) MachineError!u32 {
        return switch (item) {
            .char => |existing| existing,
            .int => |number| scalar(fiber, number),
            else => fiber.typeError("a char, int, or list of codepoints"),
        };
    }

    /// Returns the widest codepoint of a block of ints, and validates the
    /// block as a whole. The range test is a minimum and a maximum over the
    /// block, and only a block that fails the test, or that reaches the
    /// surrogate range, is walked to find the faulting element. Arithmetic on
    /// a string produces an int leaf, so this is the usual input.
    fn profileInts(fiber: *Fiber, numbers: []const i64) MachineError!u32 {
        var low: i64 = std.math.maxInt(i64);
        var high: i64 = std.math.minInt(i64);
        for (numbers) |number| {
            low = @min(low, number);
            high = @max(high, number);
        }
        if (low < 0 or high > 0x10FFFF or (high >= 0xD800 and low <= 0xDFFF)) {
            for (numbers) |number| _ = try scalar(fiber, number);
        }
        return @intCast(high);
    }

    pub fn advance(fiber: *Fiber, self: *CodepointsDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        const source = self.source.borrow();
        const count: usize = @intCast(source.list.length());
        const kind = source.list.kind();
        while (!work.exhausted()) switch (self.phase) {
            .profile => {
                if (self.index == count) {
                    self.writer = .init(try .init(fiber.allocator, count, self.max_codepoint));
                    self.phase = .fill;
                    self.index = 0;
                    continue;
                }
                const end = self.index + work.take(count - self.index);
                switch (kind) {
                    .leaf_i64 => self.max_codepoint = @max(
                        self.max_codepoint,
                        try profileInts(fiber, heap.i64s(source.list)[self.index..end]),
                    ),
                    .leaf_u8 => for (heap.u8s(source.list)[self.index..end]) |byte| {
                        self.max_codepoint = @max(self.max_codepoint, byte);
                    },
                    else => for (self.index..end) |position| {
                        self.max_codepoint = @max(self.max_codepoint, try codepoint(fiber, list.atUnchecked(source, position)));
                    },
                }
                self.index = end;
            },
            .fill => {
                if (self.index == count) {
                    var writer = self.writer.?.take();
                    return .{ .output = writer.finish() };
                }
                const end = self.index + work.take(@min(count - self.index, kernel_flat.block_size));
                var block: [kernel_flat.block_size]u32 = undefined;
                const filled = block[0 .. end - self.index];
                switch (kind) {
                    // The profile pass validated every element.
                    .leaf_i64 => for (heap.i64s(source.list)[self.index..end], filled) |number, *target| {
                        target.* = @truncate(@as(u64, @bitCast(number)));
                    },
                    .leaf_u8 => for (heap.u8s(source.list)[self.index..end], filled) |byte, *target| {
                        target.* = byte;
                    },
                    else => for (self.index..end, filled) |position, *target| {
                        target.* = try codepoint(fiber, list.atUnchecked(source, position));
                    },
                }
                self.writer.?.borrowMut().writeCodepoints(self.index, filled);
                self.index = end;
            },
        };
        return .stepped;
    }
};

fn startNumericParse(
    fiber: *Fiber,
    source_value: *heap.OwnedValue,
    target: NumericParseTarget,
) MachineError!void {
    const source = source_value.borrow();
    if (source.list.kind() != .leaf_char1) return invalidNumericText(fiber, target);
    const length: usize = @intCast(source.list.length());
    const bytes = heap.chars8(source.list)[0..length];
    try fiber.startDriver(NumericParseDriver{
        .source_value = .init(source_value.take()),
        .classifier = .init(bytes),
        .target = target,
    });
}

fn invalidNumericText(fiber: *Fiber, target: NumericParseTarget) MachineError {
    return switch (target) {
        .integer => fiber.fail(.parse, "int expects an integer literal"),
        .float => fiber.fail(.parse, "float expects a numeric literal"),
    };
}

const NumericParseDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;

    source_value: heap.Owned(Value),
    classifier: lexer.ClassifyCursor,
    target: NumericParseTarget,

    pub fn advance(fiber: *Fiber, self: *NumericParseDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        while (work.spend()) switch (self.classifier.advance()) {
            .pending => {},
            .complete => |classification| return self.finish(fiber, classification),
        };
        return .stepped;
    }

    fn finish(
        self: *NumericParseDriver,
        fiber: *Fiber,
        classification: lexer.Classification,
    ) MachineError!machine.WorkProgress {
        return .{ .output = try numericParseResult(fiber, classification, self.target) };
    }
};

/// Returns the value that a classified string converts to for `target`, or
/// fails as the conversion word does.
fn numericParseResult(fiber: *Fiber, classification: lexer.Classification, target: NumericParseTarget) MachineError!Value {
    return switch (classification) {
        .int => |number| switch (target) {
            .integer => .{ .int = number },
            .float => .{ .float = @floatFromInt(number) },
        },
        .float => |number| switch (target) {
            .integer => invalidNumericText(fiber, target),
            .float => .{ .float = number },
        },
        .symbol => invalidNumericText(fiber, target),
        .out_of_range => switch (target) {
            .integer => fiber.fail(.overflow, "int result is outside int64"),
            .float => fiber.fail(.overflow, "float input is outside the ECL numeric range"),
        },
    };
}
/// Starts `(int) each` or `(float) each`, which converts every element of
/// the list beneath the quotation and writes the results directly into the
/// typed result. Each element converts exactly as its word converts it
/// alone. A fault is reported as that word's fault, with no list position,
/// as the quotation applied to each element would report it. The caller's
/// stack holds the list and the quotation until the result is pushed.
pub fn startConversionEach(fiber: *Fiber, target: NumericParseTarget) MachineError!void {
    const items = fiber.stack.items;
    const input = items[items.len - 2];
    const count: usize = @intCast(input.list.length());
    switch (target) {
        inline else => |selected| {
            const Driver = ConversionEachDriver(selected);
            const writer = try heap.LeafWriter(Driver.kind).init(fiber.allocator, count);
            try fiber.startDriver(Driver{ .input = input, .writer = .init(writer) });
        },
    }
}

fn ConversionEachDriver(comptime target: NumericParseTarget) type {
    return struct {
        const Self = @This();
        pub const ownership: heap.DriverOwnership = .fields;
        const kind: value.HeapKind = switch (target) {
            .integer => .leaf_i64,
            .float => .leaf_f64,
        };

        input: Value,
        writer: heap.Owned(heap.LeafWriter(kind)),
        index: usize = 0,
        /// The cursor that reads the current string element, across turns.
        classifier: ?lexer.ClassifyCursor = null,

        pub fn advance(fiber: *Fiber, self: *Self) MachineError!machine.WorkProgress {
            const work = fiber.workBudget();
            const count: usize = @intCast(self.input.list.length());
            while (self.index != count) {
                if (self.classifier == null) {
                    if (!work.spend()) return .stepped;
                    const item = list.atUnchecked(self.input, self.index);
                    if (try atom(fiber, item)) |converted| {
                        self.store(converted);
                        continue;
                    }
                    if (item.list.kind() != .leaf_char1) return invalidNumericText(fiber, target);
                    self.classifier = .init(heap.chars8(item.list)[0..@intCast(item.list.length())]);
                }
                const classification = while (work.spend()) switch (self.classifier.?.advance()) {
                    .pending => {},
                    .complete => |classification| break classification,
                } else return .stepped;
                self.classifier = null;
                self.store(try parsed(fiber, classification));
            }
            fiber.discard(2);
            return .{ .output = self.writer.borrowMut().finish() };
        }

        fn store(self: *Self, converted: heap.LeafElement(kind)) void {
            self.writer.borrowMut().fillRange(self.index, 1, converted);
            self.index += 1;
        }

        /// Returns a non-string element's conversion, or null for a string.
        /// Fails with the word's own type error for any other element.
        fn atom(fiber: *Fiber, item: Value) MachineError!?heap.LeafElement(kind) {
            return switch (target) {
                .integer => switch (item) {
                    .int => |number| number,
                    .char => |codepoint| codepoint,
                    .list => if (item.isString()) null else fiber.typeError(int_expected),
                    else => fiber.typeError(int_expected),
                },
                .float => switch (item) {
                    .float => |number| number,
                    .int => |number| @floatFromInt(number),
                    .list => if (item.isString()) null else fiber.typeError(float_expected),
                    else => fiber.typeError(float_expected),
                },
            };
        }

        fn parsed(fiber: *Fiber, classification: lexer.Classification) MachineError!heap.LeafElement(kind) {
            return switch (try numericParseResult(fiber, classification, target)) {
                .int => |number| if (target == .integer) number else unreachable,
                .float => |number| if (target == .float) number else unreachable,
                else => unreachable,
            };
        }
    };
}

/// Whether `primitive` runs code that a stack summary cannot read, or changes
/// definitions. No summary may depend on such a primitive's declared effect,
/// because the words that the summary read could refer to something else by
/// the time they run.
pub fn unsummarizable(primitive: env.PrimitiveImpl) bool {
    return primitive == &attempt or module_prims.reshapesWords(primitive) or task_prims.starts(primitive);
}

fn attempt(fiber: *Fiber) MachineError!void {
    var body = try fiber.popQuotation();
    try fiber.attemptOwned(body.take().list);
}
fn raise(fiber: *Fiber) MachineError!void {
    try startErrorShape(fiber, .raise);
}
fn assertWord(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var err_value = try fiber.popValue();
    defer err_value.deinit();
    var cond = try fiber.popValue();
    defer cond.deinit();
    if (cond.borrow() != .int or (cond.borrow().int != 0 and cond.borrow().int != 1))
        return fiber.typeError("a boolean (0 or 1)");
    if (cond.borrow().int == 1) return;
    return startErrorShapeValue(fiber, err_value.take(), .raise);
}
fn failWord(fiber: *Fiber) MachineError!void {
    var message = try fiber.popValue();
    defer message.deinit();
    if (!message.borrow().isString()) return fiber.typeError("a string message");
    const kind_key = try intern.intern("kind");
    const user_sym = try intern.intern("user");
    const msg_key = try intern.intern("msg");
    const raised = try dict.fromUniquePairs(fiber.allocator, fiber.releases, &.{
        .{ .{ .symbol = .{ .name = kind_key } }, .{ .symbol = .{ .name = user_sym } } },
        .{ .{ .symbol = .{ .name = msg_key } }, message.borrow() },
    });
    return fiber.raiseOwned(raised);
}
/// Implements `error.core.valid?`, which reports, without raising, whether
/// `raise` would accept the value as an error dict. The two words share the
/// driver, so there is one definition of the schema.
pub fn errorValid(fiber: *Fiber) MachineError!void {
    try startErrorShape(fiber, .report);
}
fn startErrorShape(fiber: *Fiber, outcome: ErrorShapeDriver.Outcome) MachineError!void {
    var raised = try fiber.popValue();
    return startErrorShapeValue(fiber, raised.take(), outcome);
}
fn startErrorShapeValue(
    fiber: *Fiber,
    value_to_check: Value,
    outcome: ErrorShapeDriver.Outcome,
) MachineError!void {
    var raised = heap.OwnedValue.init(fiber.releases, value_to_check);
    defer raised.deinit();
    if (raised.borrow() != .dict) switch (outcome) {
        .raise => return fiber.typeError("an error dict"),
        .report => return fiber.pushIntoFreed(.{ .int = 0 }),
    };
    const keys = [5]u32{
        try intern.intern("kind"),
        try intern.intern("msg"),
        try intern.intern("word"),
        try intern.intern("trace"),
        try intern.intern("data"),
    };
    try fiber.startDriver(ErrorShapeDriver{ .raised = .init(raised.take()), .keys = keys, .outcome = outcome });
}
/// The work driver that checks the error-dict schema: a symbol at `kind`,
/// and, when they are present, a string at `msg`, a symbol at `word`, a list
/// of symbols at `trace`, and a dict at `data`.
const ErrorShapeDriver = struct {
    const Outcome = enum { raise, report };

    raised: heap.Owned(Value),
    keys: [5]u32,
    outcome: Outcome,
    field_index: usize = 0,
    lookup: ?heap.Owned(dict.FindCursor) = null,
    trace: ?Value = null,
    trace_index: usize = 0,
    phase: enum { lookup, trace, finish } = .lookup,

    pub fn advance(fiber: *Fiber, self: *ErrorShapeDriver) MachineError!machine.WorkProgress {
        switch (self.phase) {
            .lookup => {
                if (self.field_index == self.keys.len) {
                    self.phase = .finish;
                    return .stepped;
                }
                if (self.lookup == null) self.lookup = .init(.initHeader(
                    fiber.allocator,
                    self.raised.borrow().dict,
                    .{ .symbol = .{ .name = self.keys[self.field_index] } },
                ));
                switch (try self.lookup.?.borrowMut().advance(fiber.workBudget())) {
                    .pending => return .stepped,
                    .complete => |found| {
                        self.lookup.?.deinit(fiber.releases, fiber.allocator);
                        self.lookup = null;
                        if (self.invalidField(found)) |expected| return self.reject(fiber, expected);
                        if (self.phase == .lookup) self.field_index += 1;
                        return .stepped;
                    },
                }
            },
            .trace => {
                const trace = self.trace.?;
                const count: usize = @intCast(trace.list.length());
                const end = self.trace_index + fiber.workBudget().take(count - self.trace_index);
                while (self.trace_index != end) : (self.trace_index += 1) {
                    if (list.atUnchecked(trace, self.trace_index) != .symbol)
                        return self.reject(fiber, "an error dict with symbols at `trace");
                }
                if (self.trace_index == count) {
                    self.trace = null;
                    self.field_index += 1;
                    self.phase = .lookup;
                }
                return .stepped;
            },
            .finish => switch (self.outcome) {
                .raise => return fiber.raiseOwned(self.raised.take()),
                .report => return .{ .output = .{ .int = 1 } },
            },
        }
    }
    fn reject(self: *ErrorShapeDriver, fiber: *Fiber, expected: []const u8) MachineError!machine.WorkProgress {
        return switch (self.outcome) {
            .raise => fiber.typeError(expected),
            .report => .{ .output = .{ .int = 0 } },
        };
    }
    /// Returns the schema violation in the current field, or null when there
    /// is none.
    fn invalidField(self: *ErrorShapeDriver, found: ?Value) ?[]const u8 {
        switch (self.field_index) {
            0 => if (found == null or found.? != .symbol)
                return "an error dict containing a symbol at `kind",
            1 => if (found) |message| {
                if (!message.isString())
                    return "an error dict with a string at `msg";
            },
            2 => if (found) |word| {
                if (word != .symbol)
                    return "an error dict with a symbol at `word";
            },
            3 => if (found) |trace| {
                if (trace != .list)
                    return "an error dict with symbols at `trace";
                self.trace = trace;
                self.trace_index = 0;
                self.phase = .trace;
            },
            4 => if (found) |data| {
                if (data != .dict)
                    return "an error dict with a dict at `data";
            },
            else => unreachable,
        }
        return null;
    }
    pub const ownership: heap.DriverOwnership = .fields;
};
pub fn ioPp(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    const render = try printer.OwnedStringCursor.initDisplay(fiber.allocator, item.borrow());
    try fiber.startDriver(PpDriver{
        .item = .init(item.take()),
        .render = .init(render),
    });
}

const PpDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    item: heap.Owned(Value),
    render: heap.Owned(printer.OwnedStringCursor),

    pub fn advance(fiber: *Fiber, self: *PpDriver) MachineError!machine.WorkProgress {
        return switch (try self.render.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |rendered| completed: {
                defer fiber.allocator.free(rendered);
                fiber.inherited.runtime().console.writeOutput(rendered, true) catch
                    return fiber.fail(.io, "standard output write failed");
                break :completed .completed;
            },
        };
    }
};

pub fn ioStack(fiber: *Fiber) MachineError!void {
    if (fiber.available() == 0) return;
    try fiber.startDriver(StackDisplayDriver{
        .snapshot = .init(try .init(fiber)),
    });
}

const StackDisplayDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;

    snapshot: heap.Owned(StackSnapshot),
    index: usize = 0,
    render: ?heap.Owned(printer.OwnedStringCursor) = null,
    rendered: ?heap.Owned([]u8) = null,
    prefix_written: bool = false,
    written: usize = 0,

    pub fn advance(fiber: *Fiber, self: *StackDisplayDriver) MachineError!machine.WorkProgress {
        if (!self.snapshot.borrowMut().advanceCapture(fiber)) return .stepped;

        var prefix_buffer: [64]u8 = undefined;
        const prefix = stackDisplayPrefix(&prefix_buffer, self.index);
        if (self.rendered == null) {
            if (self.render == null) {
                self.render = .init(try printer.OwnedStringCursor.initDisplayAtColumn(
                    fiber.allocator,
                    self.snapshot.borrow().items()[self.index],
                    prefix.len,
                ));
            }
            switch (try self.render.?.borrowMut().advance(fiber.workBudget())) {
                .pending => return .stepped,
                .complete => |text| {
                    self.render.?.deinit(fiber.releases, fiber.allocator);
                    self.render = null;
                    self.rendered = .init(text);
                    return .stepped;
                },
            }
        }

        if (!self.prefix_written) {
            try writeStackDisplayChunk(fiber, prefix, false);
            self.prefix_written = true;
            return .stepped;
        }

        const text = self.rendered.?.borrow();
        // Console output is written in chunks of at most 256 bytes, and each
        // byte is charged one unit, so a large display spans several turns.
        const end = self.written + fiber.workBudget().take(@min(256, text.len - self.written));
        const complete = end == text.len;
        try writeStackDisplayChunk(fiber, text[self.written..end], complete);
        self.written = end;
        if (!complete) return .stepped;

        self.rendered.?.deinit(fiber.releases, fiber.allocator);
        self.rendered = null;
        self.prefix_written = false;
        self.written = 0;
        self.index += 1;
        return if (self.index == self.snapshot.borrow().items().len) .completed else .stepped;
    }
};

fn stackDisplayPrefix(buffer: *[64]u8, index: usize) []const u8 {
    var fixed = std.Io.Writer.fixed(buffer);
    fixed.print("[{d}] ", .{index}) catch unreachable;
    return fixed.buffered();
}

fn writeStackDisplayChunk(
    fiber: *Fiber,
    bytes: []const u8,
    newline: bool,
) MachineError!void {
    fiber.inherited.runtime().console.writeOutput(bytes, newline) catch
        return fiber.fail(.io, "standard output write failed");
}

pub fn ioPrin(fiber: *Fiber) MachineError!void {
    var item = try fiber.popString();
    defer item.deinit();
    const string = item.borrow();
    try fiber.startDriver(PrinDriver{
        .item = .init(item.take()),
        .encoder = .init(.init(fiber.allocator, string)),
    });
}

const PrinDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    item: heap.Owned(Value),
    encoder: heap.Owned(kernel_storage.StringEncoder),

    pub fn advance(fiber: *Fiber, self: *PrinDriver) MachineError!machine.WorkProgress {
        return switch (self.encoder.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCodepoint => return fiber.fail(
                .domain,
                "string contains an invalid Unicode scalar",
            ),
        }) {
            .pending => .stepped,
            .complete => |encoded| completed: {
                defer fiber.allocator.free(encoded);
                fiber.inherited.runtime().console.writeOutput(encoded, false) catch
                    return fiber.fail(.io, "standard output write failed");
                break :completed .completed;
            },
        };
    }
};
/// Reads one variable from the session's immutable snapshot of the host
/// environment. An unset variable raises an error, because absence has no
/// empty-string representation. The idiom for a default value is `@attempt`
/// with `result.or-default`.
fn getenv(fiber: *Fiber) MachineError!void {
    var name_value = try fiber.popValue();
    defer name_value.deinit();
    if (!name_value.borrow().isString()) return fiber.typeError("a string variable name");
    const encoder = kernel_storage.StringEncoder.init(fiber.allocator, name_value.borrow());
    try fiber.startDriver(GetenvDriver{
        .name_value = .init(name_value.take()),
        .encoder = .init(encoder),
    });
}

const GetenvDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    name_value: heap.Owned(Value),
    encoder: heap.Owned(kernel_storage.StringEncoder),
    name: ?heap.Owned([]u8) = null,
    lookup: ?machine.Environ.LookupCursor = null,
    text: ?heap.Owned(kernel_storage.Utf8Materializer) = null,

    pub fn advance(fiber: *Fiber, self: *GetenvDriver) MachineError!machine.WorkProgress {
        if (self.name == null) switch (self.encoder.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCodepoint => return fiber.fail(
                .domain,
                "variable name contains an invalid Unicode scalar",
            ),
        }) {
            .pending => return .stepped,
            .complete => |name| self.name = .init(name),
        };
        if (self.text == null) {
            if (self.lookup == null)
                self.lookup = fiber.environLookup(self.name.?.borrow());
            switch (self.lookup.?.advance(fiber.workBudget())) {
                .pending => return .stepped,
                .complete => |found| {
                    const bytes = found orelse return fiber.unsetEnvironVariable(
                        self.name.?.borrow(),
                        self.name_value.borrow(),
                    );
                    self.text = .init(.init(fiber.allocator, bytes));
                    return .stepped;
                },
            }
        }
        return switch (self.text.?.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return fiber.fail(
                .io,
                "environment variable value is not valid UTF-8",
            ),
        }) {
            .pending => .stepped,
            .complete => |text| .{ .output = text },
        };
    }
};

fn args(fiber: *Fiber) MachineError!void {
    try fiber.pushBorrowed(fiber.inherited.runtime().arguments);
}
fn exit(fiber: *Fiber) MachineError!void {
    var status = try fiber.popValue();
    defer status.deinit();
    if (status.borrow() != .int or status.borrow().int < 0 or status.borrow().int > 255) {
        return fiber.typeError("an exit status from 0 through 255");
    }
    if (fiber.role == .task or fiber.inAttempt()) {
        return fiber.fail(.domain, "exit is available only to the root unit outside @attempt");
    }
    try fiber.park(.{ .close_scope = @intCast(status.borrow().int) });
}
