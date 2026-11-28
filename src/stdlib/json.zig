//! The internal `json` module: RFC 8259 JSON, built on `std.json`.
//!
//! The module is implemented with builtin primitives instead of the native
//! SDK, because the SDK does not provide, on purpose, what a JSON parser
//! needs: an allocator, and state that lasts across a yield without fitting
//! in a fixed plain-data record. Because the module has an allocator, the
//! parser can use `std.json.Scanner` instead of a hand-written grammar.
//!
//! Value mapping: an object becomes a dict with string keys, and an array
//! becomes a list. An integral number in range becomes an int, and every other
//! number becomes a float. The three JSON literals become the ordinary data
//! symbols `'null`, `'true`, and `'false`. They do not add a nil value or
//! booleans to the language, so a document round-trips instead of collapsing
//! the literals into 0 and 1.
const std = @import("std");
const value = @import("../value.zig");
const heap = @import("../heap.zig");
const list = @import("../list.zig");
const dict = @import("../dict.zig");
const intern = @import("../intern.zig");
const env = @import("../env.zig");
const machine = @import("../machine.zig");
const kernel_storage = @import("../kernel_storage.zig");
const Value = value.Value;
const Fiber = machine.Fiber;
const MachineError = machine.MachineError;

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\RFC 8259 JSON. `parse` reads JSON text into ECL values, and `emit` renders a value as JSON
    \\text.
;

pub const words = [_]env.BuiltinWord{
    .{
        .name = "parse",
        .effect = "text -- value",
        .doc = "Parse RFC 8259 JSON. Objects become string-keyed dicts, arrays become lists, in-range integral numbers become ints, and other numbers become floats. JSON null and booleans become the ordinary symbols `` `null ``, `` `true ``, and `` `false ``.",
        .primitive = parse,
    },
    .{
        .name = "emit",
        .effect = "value -- text",
        .doc = "Render an ECL value as RFC 8259 JSON. Dict keys must be strings or symbols. The only symbols that may appear as values are `` `null ``, `` `true ``, and `` `false ``.",
        .primitive = emit,
    },
};

fn parse(fiber: *Fiber) MachineError!void {
    var text = try fiber.popString();
    defer text.deinit();
    const encoder = kernel_storage.StringEncoder.init(fiber.allocator, text.borrow());
    try fiber.startDriver(ParseDriver{
        .allocator = fiber.allocator,
        .text = .init(text.take()),
        .encoder = .init(encoder),
    });
}

/// One partly built container. The values are temporary host storage, which
/// is the kind of state that an SDK module cannot keep across a yield.
const Frame = struct {
    kind: enum { array, object },
    values: std.ArrayList(Value) = .empty,
    /// An object's pending key, held until its value arrives.
    key: ?Value = null,
};

const ParseDriver = struct {
    pub const ownership: heap.DriverOwnership = .bounded_retirement;
    retirement: heap.ReleaseDomain.Retirement = .{},
    allocator: std.mem.Allocator,
    text: heap.Owned(Value),
    encoder: heap.Owned(kernel_storage.StringEncoder),
    bytes: ?[]u8 = null,
    arena: ?std.heap.ArenaAllocator = null,
    scanner: ?std.json.Scanner = null,
    frames: std.ArrayList(Frame) = .empty,
    root: ?Value = null,
    /// The materialization in progress, or null. It is set while a container
    /// or a string is being materialized in bounded steps.
    building: ?Building = null,

    /// A materialization in progress. The materializers take their own
    /// references to the values they copy, so the driver still owns the
    /// collected values. The driver releases them after the container exists,
    /// both on success and on teardown.
    const Building = struct {
        target: union(enum) {
            values: list.ValueMaterializer,
            pairs: dict.Materializer,
            text: kernel_storage.TextMaterializer,
        },
        values: ?[]Value = null,
        pairs: ?[]dict.Pair = null,
    };

    pub fn advance(fiber: *Fiber, self: *ParseDriver) MachineError!machine.WorkProgress {
        if (self.bytes == null) {
            switch (self.encoder.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidCodepoint => return fiber.fail(
                    .domain,
                    "string contains an invalid Unicode scalar",
                ),
            }) {
                .pending => return .stepped,
                .complete => |encoded| {
                    self.bytes = encoded;
                    self.arena = .init(self.allocator);
                    self.scanner = .initCompleteInput(self.arena.?.allocator(), encoded);
                    return .stepped;
                },
            }
        }
        const work = fiber.workBudget();
        while (!work.exhausted()) {
            if (self.building != null) {
                if (try self.advanceBuilding(fiber)) |item| try self.place(fiber, item);
                continue;
            }
            _ = work.spend();
            if (self.root) |root| {
                // A well-formed document holds exactly one value; the scanner
                // still has to confirm nothing follows it.
                switch (self.scanner.?.next() catch return self.failParse(fiber)) {
                    .end_of_document => {
                        self.root = null;
                        return .{ .output = root };
                    },
                    else => return fiber.fail(.parse, "json.parse found trailing content"),
                }
            }
            const token = self.scanner.?.nextAlloc(self.arena.?.allocator(), .alloc_if_needed) catch
                return self.failParse(fiber);
            switch (token) {
                .object_begin => try self.frames.append(self.allocator, .{ .kind = .object }),
                .array_begin => try self.frames.append(self.allocator, .{ .kind = .array }),
                .object_end, .array_end => try self.closeFrame(fiber.releases),
                .null => try self.place(fiber, .{ .symbol = .{ .name = try intern.intern("null") } }),
                .true => try self.place(fiber, .{ .symbol = .{ .name = try intern.intern("true") } }),
                .false => try self.place(fiber, .{ .symbol = .{ .name = try intern.intern("false") } }),
                .number, .allocated_number => |text| try self.place(
                    fiber,
                    try numberValue(fiber, text),
                ),
                .string, .allocated_string => |text| self.beginText(text),
                .end_of_document => return fiber.fail(.parse, "json.parse found no value"),
                // Partial tokens only occur while streaming; complete input
                // never produces them.
                else => return fiber.fail(.parse, "json.parse could not tokenize the input"),
            }
        }
        return .stepped;
    }

    fn failParse(self: *ParseDriver, fiber: *Fiber) MachineError {
        _ = self;
        return fiber.fail(.parse, "json.parse rejected malformed JSON");
    }

    fn beginText(self: *ParseDriver, text: []const u8) void {
        self.building = .{ .target = .{ .text = .init(self.allocator, text) } };
    }

    /// Closes the innermost container by passing its collected values to the
    /// ordinary resumable materializer, so that a large array or object is
    /// built in bounded steps like every other aggregate.
    fn closeFrame(
        self: *ParseDriver,
        releases: *heap.ReleaseDomain,
    ) error{OutOfMemory}!void {
        if (self.frames.items.len == 0) return error.OutOfMemory;
        var frame = self.frames.pop().?;
        // Cleanup is explicit instead of an errdefer, because both arms move
        // the collected values to storage that outlives the list. After the
        // move, the list is empty and must not be walked again.
        switch (frame.kind) {
            .array => {
                const values = frame.values.toOwnedSlice(self.allocator) catch |err| {
                    self.releaseFrame(releases, &frame);
                    return err;
                };
                self.building = .{
                    .target = .{ .values = .init(self.allocator, values) },
                    .values = values,
                };
            },
            .object => {
                const entries = frame.values.items.len / 2;
                const pairs = self.allocator.alloc(dict.Pair, entries) catch |err| {
                    self.releaseFrame(releases, &frame);
                    return err;
                };
                for (0..entries) |index| pairs[index] = .{
                    frame.values.items[index * 2],
                    frame.values.items[index * 2 + 1],
                };
                const materializer = dict.Materializer.init(
                    self.allocator,
                    pairs,
                    true,
                ) catch |err| {
                    self.allocator.free(pairs);
                    self.releaseFrame(releases, &frame);
                    return err;
                };
                frame.values.deinit(self.allocator);
                self.building = .{
                    .target = .{ .pairs = materializer },
                    .pairs = pairs,
                };
            },
        }
    }

    fn releaseFrame(self: *ParseDriver, releases: *heap.ReleaseDomain, frame: *Frame) void {
        for (frame.values.items) |item| releases.releaseValue(item);
        frame.values.deinit(self.allocator);
    }

    fn advanceBuilding(self: *ParseDriver, fiber: *Fiber) MachineError!?Value {
        const building = &self.building.?;
        const result: ?Value = switch (building.target) {
            .values => |*materializer| switch (try materializer.advance(fiber.workBudget())) {
                .pending => null,
                .complete => |item| item,
            },
            .pairs => |*materializer| switch (try materializer.advance(fiber.workBudget())) {
                .pending => null,
                .duplicate_key => {
                    // RFC 8259 leaves duplicate names to the implementation;
                    // ECL dicts have unique keys, so the last one wins.
                    return fiber.fail(.domain, "json.parse found a duplicate object name");
                },
                .complete => |item| item,
            },
            .text => |*materializer| switch (try materializer.advance(fiber.workBudget())) {
                .pending => null,
                .complete => |item| item,
            },
        };
        const built = result orelse return null;
        const building_done = &self.building.?;
        switch (building_done.target) {
            .values => |*materializer| materializer.deinit(),
            .pairs => |*materializer| materializer.deinit(),
            .text => |*materializer| materializer.deinit(),
        }
        self.releaseCollected(fiber.releases);
        return built;
    }

    /// Releases the collected values of a finished or abandoned
    /// materialization.
    fn releaseCollected(self: *ParseDriver, releases: *heap.ReleaseDomain) void {
        const building = &self.building.?;
        if (building.values) |values| {
            for (values) |item| releases.releaseValue(item);
            self.allocator.free(values);
        }
        if (building.pairs) |pairs| {
            for (pairs) |pair| {
                releases.releaseValue(pair[0]);
                releases.releaseValue(pair[1]);
            }
            self.allocator.free(pairs);
        }
        self.building = null;
    }

    /// Stores one finished value as an object key, an object value, an array
    /// element, or the document root. The caller passes ownership of the value,
    /// so a failed append releases the value instead of leaking it.
    fn place(self: *ParseDriver, fiber: *Fiber, item: Value) error{OutOfMemory}!void {
        // A parsed `null`, `true`, or `false` is a symbol value that is stored
        // in a list or a dict. Therefore it is data, like every value that a
        // word stores.
        const stored = value.datum(item);
        if (self.frames.items.len == 0) {
            self.root = stored;
            return;
        }
        const frame = &self.frames.items[self.frames.items.len - 1];
        frame.values.append(self.allocator, stored) catch |err| {
            fiber.releases.releaseValue(stored);
            return err;
        };
    }

    pub fn advanceRetirement(
        releases: *heap.ReleaseDomain,
        storage_allocator: std.mem.Allocator,
        self: *ParseDriver,
    ) bool {
        if (self.building) |*building| {
            switch (building.target) {
                .values => |*materializer| materializer.retire(releases),
                .pairs => |*materializer| materializer.retire(releases),
                .text => |*materializer| materializer.retire(releases),
            }
            self.releaseCollected(releases);
        }
        for (self.frames.items) |*frame| {
            for (frame.values.items) |item| releases.releaseValue(item);
            frame.values.deinit(self.allocator);
        }
        self.frames.deinit(self.allocator);
        if (self.root) |root| releases.releaseValue(root);
        self.root = null;
        if (self.scanner) |*scanner| scanner.deinit();
        self.scanner = null;
        if (self.arena) |*arena| arena.deinit();
        self.arena = null;
        if (self.bytes) |bytes| self.allocator.free(bytes);
        self.bytes = null;
        self.encoder.deinit(releases, storage_allocator);
        self.text.deinit(releases, storage_allocator);
        storage_allocator.destroy(self);
        return true;
    }
};

/// Returns an int for an integral number in range, and a float for every
/// other number.
fn numberValue(fiber: *Fiber, text: []const u8) MachineError!Value {
    if (std.json.isNumberFormattedLikeAnInteger(text)) {
        if (std.fmt.parseInt(i64, text, 10)) |number| {
            return .{ .int = number };
        } else |_| {}
    }
    const number = std.fmt.parseFloat(f64, text) catch
        return fiber.fail(.parse, "json.parse could not represent a number");
    return .{ .float = number };
}

fn emit(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    try fiber.startDriver(EmitDriver{
        .allocator = fiber.allocator,
        .item = .init(item.take()),
    });
}

/// One position in the value being rendered. An object stays on the frame
/// stack while its keys and values are rendered, so nesting uses this stack
/// instead of native recursion.
const EmitFrame = union(enum) {
    /// A value whose rendering has not started.
    value: Value,
    /// The elements of an array, after `[` has been written.
    array: struct { item: Value, index: u64 },
    /// The entries of an object, after `{` has been written.
    object: struct {
        item: Value,
        index: u64,
        part: enum { key, colon, value } = .key,
    },
    /// The characters of a string, after the opening quote has been written.
    text: struct { item: Value, index: u64 },
    /// The bytes of a symbol rendered as a JSON string, after the opening
    /// quote has been written.
    name: struct { id: u32, index: usize },
};

const EmitDriver = struct {
    pub const ownership: heap.DriverOwnership = .bounded_retirement;
    retirement: heap.ReleaseDomain.Retirement = .{},
    allocator: std.mem.Allocator,
    item: heap.Owned(Value),
    out: std.ArrayList(u8) = .empty,
    frames: std.ArrayList(EmitFrame) = .empty,
    started: bool = false,
    materializer: ?kernel_storage.TextMaterializer = null,

    pub fn advance(fiber: *Fiber, self: *EmitDriver) MachineError!machine.WorkProgress {
        if (self.materializer) |*materializer| {
            return switch (try materializer.advance(fiber.workBudget())) {
                .pending => .stepped,
                .complete => |text| output: {
                    materializer.deinit();
                    self.materializer = null;
                    break :output .{ .output = text };
                },
            };
        }
        if (!self.started) {
            self.started = true;
            try self.frames.append(self.allocator, .{ .value = self.item.borrow() });
        }
        const work = fiber.workBudget();
        while (work.spend()) {
            if (self.frames.items.len == 0) {
                self.materializer = .init(self.allocator, self.out.items);
                return .stepped;
            }
            try self.step(fiber);
        }
        return .stepped;
    }

    fn step(self: *EmitDriver, fiber: *Fiber) MachineError!void {
        const frame = &self.frames.items[self.frames.items.len - 1];
        switch (frame.*) {
            .value => |item| {
                _ = self.frames.pop().?;
                try self.begin(fiber, item);
            },
            .array => |*cursor| {
                const length: u64 = @intCast(cursor.item.list.length());
                if (cursor.index == length) {
                    _ = self.frames.pop().?;
                    try self.out.append(self.allocator, ']');
                    return;
                }
                if (cursor.index != 0) try self.out.append(self.allocator, ',');
                const element = list.atUnchecked(cursor.item, @intCast(cursor.index));
                cursor.index += 1;
                try self.frames.append(self.allocator, .{ .value = element });
            },
            .object => |*cursor| {
                const entries: u64 = @intCast(dict.keysOf(cursor.item.dict).list.length());
                switch (cursor.part) {
                    .key => {
                        if (cursor.index == entries) {
                            _ = self.frames.pop().?;
                            try self.out.append(self.allocator, '}');
                            return;
                        }
                        if (cursor.index != 0) try self.out.append(self.allocator, ',');
                        const key = dict.keyAt(cursor.item.dict, @intCast(cursor.index));
                        cursor.part = .colon;
                        try self.beginKey(fiber, key);
                    },
                    .colon => {
                        try self.out.append(self.allocator, ':');
                        cursor.part = .value;
                        const item = dict.valueAt(cursor.item.dict, @intCast(cursor.index));
                        try self.frames.append(self.allocator, .{ .value = item });
                    },
                    .value => {
                        cursor.index += 1;
                        cursor.part = .key;
                    },
                }
            },
            .text => |*cursor| {
                const length: u64 = @intCast(cursor.item.list.length());
                if (cursor.index == length) {
                    _ = self.frames.pop().?;
                    try self.out.append(self.allocator, '"');
                    return;
                }
                const codepoint = list.atUnchecked(cursor.item, @intCast(cursor.index)).char;
                cursor.index += 1;
                try self.appendEscaped(fiber, codepoint);
            },
            .name => |*cursor| {
                const bytes = intern.get(cursor.id);
                if (cursor.index == bytes.len) {
                    _ = self.frames.pop().?;
                    try self.out.append(self.allocator, '"');
                    return;
                }
                // Interned names are valid UTF-8, so copying one byte at a time
                // is safe for every byte that does not need an escape.
                const byte = bytes[cursor.index];
                cursor.index += 1;
                if (byte < 0x80) try self.appendEscaped(fiber, byte) else try self.out.append(self.allocator, byte);
            },
        }
    }

    /// Starts rendering one value. A scalar is written at once, and a value
    /// whose size the user controls gets a frame on the frame stack.
    fn begin(self: *EmitDriver, fiber: *Fiber, item: Value) MachineError!void {
        switch (item) {
            .int => |number| {
                // SAFETY: written by bufPrint before it is read.
                var buffer: [32]u8 = undefined;
                const text = std.fmt.bufPrint(&buffer, "{d}", .{number}) catch
                    return fiber.fail(.domain, "json.emit cannot represent a number");
                try self.out.appendSlice(self.allocator, text);
            },
            .float => |number| {
                if (std.math.isNan(number) or std.math.isInf(number))
                    return fiber.fail(.domain, "json.emit cannot represent an infinite or NaN number");
                var buffer: [64]u8 = undefined;
                const text = std.fmt.bufPrint(&buffer, "{d}", .{number}) catch
                    return fiber.fail(.domain, "json.emit cannot represent a number");
                try self.out.appendSlice(self.allocator, text);
            },
            .symbol => |id| {
                const bytes = intern.get(id.name);
                // The three JSON literals round-trip through symbols; every
                // other symbol has no JSON form.
                if (std.mem.eql(u8, bytes, "null") or std.mem.eql(u8, bytes, "true") or
                    std.mem.eql(u8, bytes, "false"))
                {
                    try self.out.appendSlice(self.allocator, bytes);
                    return;
                }
                return fiber.failFmt(
                    .type,
                    "json.emit cannot represent the symbol `{s}`",
                    .{bytes},
                );
            },
            .list => {
                if (item.isString()) {
                    try self.out.append(self.allocator, '"');
                    try self.frames.append(self.allocator, .{ .text = .{ .item = item, .index = 0 } });
                    return;
                }
                try self.out.append(self.allocator, '[');
                try self.frames.append(self.allocator, .{ .array = .{ .item = item, .index = 0 } });
            },
            .dict => {
                try self.out.append(self.allocator, '{');
                try self.frames.append(self.allocator, .{ .object = .{ .item = item, .index = 0 } });
            },
            .char, .task, .port, .address => return fiber.fail(
                .type,
                "json.emit expects numbers, strings, lists, dicts, and the JSON literal symbols",
            ),
        }
    }

    /// Starts rendering an object key. An object key is the only place where
    /// a symbol is rendered as a string.
    fn beginKey(self: *EmitDriver, fiber: *Fiber, key: Value) MachineError!void {
        if (key.isString()) {
            try self.out.append(self.allocator, '"');
            try self.frames.append(self.allocator, .{ .text = .{ .item = key, .index = 0 } });
            return;
        }
        if (key == .symbol) {
            try self.out.append(self.allocator, '"');
            try self.frames.append(self.allocator, .{ .name = .{ .id = key.symbol.name, .index = 0 } });
            return;
        }
        return fiber.fail(.type, "json.emit requires string or symbol dictionary keys");
    }

    fn appendEscaped(self: *EmitDriver, fiber: *Fiber, codepoint: u32) MachineError!void {
        switch (codepoint) {
            '"' => try self.out.appendSlice(self.allocator, "\\\""),
            '\\' => try self.out.appendSlice(self.allocator, "\\\\"),
            '\n' => try self.out.appendSlice(self.allocator, "\\n"),
            '\r' => try self.out.appendSlice(self.allocator, "\\r"),
            '\t' => try self.out.appendSlice(self.allocator, "\\t"),
            0x08 => try self.out.appendSlice(self.allocator, "\\b"),
            0x0c => try self.out.appendSlice(self.allocator, "\\f"),
            else => {
                if (codepoint < 0x20) {
                    // SAFETY: written by bufPrint before it is read.
                    var buffer: [6]u8 = undefined;
                    const text = std.fmt.bufPrint(&buffer, "\\u{x:0>4}", .{codepoint}) catch
                        return fiber.fail(.domain, "json.emit cannot escape a scalar");
                    try self.out.appendSlice(self.allocator, text);
                    return;
                }
                var encoded: [4]u8 = undefined;
                const length = std.unicode.utf8Encode(
                    value.unicodeScalar(codepoint) orelse
                        return fiber.fail(.domain, "json.emit found an invalid Unicode scalar"),
                    &encoded,
                ) catch return fiber.fail(.domain, "json.emit found an invalid Unicode scalar");
                try self.out.appendSlice(self.allocator, encoded[0..length]);
            },
        }
    }

    pub fn advanceRetirement(
        releases: *heap.ReleaseDomain,
        storage_allocator: std.mem.Allocator,
        self: *EmitDriver,
    ) bool {
        if (self.materializer) |*materializer| materializer.retire(releases);
        self.materializer = null;
        self.frames.deinit(self.allocator);
        self.out.deinit(self.allocator);
        self.item.deinit(releases, storage_allocator);
        storage_allocator.destroy(self);
        return true;
    }
};
