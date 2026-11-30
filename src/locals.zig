//! Lowers a list's locals declaration, while the list is read, into ordinary
//! forms that use no names. The output list starts with a word that moves the
//! locals off the operand stack, replaces each read of a local with a word
//! that pushes that local, and ends with a word that drops the locals.
//!
//! Each of the three words stores its count or index in its link with
//! `env.local_operand_flag` set, so dispatch runs it without a lookup. Their
//! names are reserved (`intern.isReservedWordBytes`), so in every root they
//! can denote only their core primitives. Slots use the same lowering: the
//! reader declares a list's slots as the names `.x` through its highest slot.
//! No symbol has a slot's spelling, so a slot cannot capture a word that the
//! body writes. Each produced form keeps the source span of the text it came
//! from, so a diagnostic points at what the user wrote.

const std = @import("std");
const env = @import("env.zig");
const value = @import("value.zig");
const heap = @import("heap.zig");
const intern = @import("intern.zig");
const lexer = @import("lexer.zig");
const poll = @import("poll.zig");

pub const Value = value.Value;
pub const Span = lexer.Span;
pub const Diag = lexer.Diag;

pub const Name = struct {
    bytes: []const u8,
    span: Span,
};

pub const SpannedValue = struct {
    value: Value,
    span: Span,
};

pub const Error = error{ OutOfMemory, Parse };
const LocalName = enum(u32) { _ };
const LocalMap = poll.FixedMap(LocalName, usize);
pub const Lowered = struct {
    forms: []SpannedValue,
    values: heap.OwnedValueBuffer,
};
pub const LowerProgress = poll.Progress(Lowered);

/// A cursor that validates a locals declaration and lowers the list body. One
/// call to `advance` processes at most one token byte, one hash-table probe,
/// one body form, or one output form.
pub const LowerCursor = struct {
    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    names: []const Name,
    body: []const SpannedValue,
    locals_span: Span,
    diag: *Diag,
    /// Whether to validate the names. Names written in a declaration are
    /// validated. Slot spellings come from the reader itself, so they are
    /// interned without validation.
    validate_names: bool,
    local_indices: []?usize,
    state: State,

    const NameWork = union(enum) {
        classify: struct { index: usize, cursor: lexer.ClassifyCursor },
        symbol: struct { index: usize, cursor: lexer.SymbolCursor },
        bytes: struct { index: usize, byte_index: usize = 0 },
        intern: struct { index: usize, cursor: intern.InternInsertionCursor },
        put: struct { index: usize, cursor: LocalMap.PutCursor },
    };
    const BodyWork = union(enum) {
        top,
        lookup_top: LocalMap.RawLookupCursor,
    };
    const Words = [3]u32;
    const Output = struct {
        words: Words,
        forms: []SpannedValue,
        values: heap.OwnedValueBuffer,
        output_index: usize = 0,
        prefix_step: usize = 0,
        body_index: usize = 0,
        body_step: usize = 0,
        epilogue_step: usize = 0,
    };
    const State = union(enum) {
        locals_init: LocalMap.InitCursor,
        names: struct { locals: LocalMap, work: NameWork },
        body: struct {
            locals: LocalMap,
            index: usize = 0,
            work: BodyWork = .top,
        },
        word_start: struct { words: Words = @splat(0), index: usize = 0 },
        word_intern: struct {
            words: Words,
            index: usize,
            cursor: intern.InternInsertionCursor,
        },
        size: struct { words: Words, index: usize = 0, count: usize = 2 },
        allocate_output: struct { words: Words, count: usize },
        allocate_values: struct { words: Words, forms: []SpannedValue },
        output: Output,
        complete,

        fn deinit(self: *State, allocator: std.mem.Allocator) void {
            switch (self.*) {
                .locals_init => |*cursor| cursor.deinit(),
                .names => |*names_state| names_state.locals.deinit(),
                .body => |*body_state| body_state.locals.deinit(),
                .allocate_values => |allocation| allocator.free(allocation.forms),
                .output => |*output| {
                    output.values.deinit();
                    allocator.free(output.forms);
                },
                .word_start, .word_intern, .size, .allocate_output, .complete => {},
            }
        }
    };

    pub fn init(
        allocator: std.mem.Allocator,
        releases: *heap.ReleaseDomain,
        names: []const Name,
        body: []const SpannedValue,
        locals_span: Span,
        diag: *Diag,
        validate_names: bool,
    ) Error!LowerCursor {
        if (names.len == 0) {
            diag.set(locals_span, "a locals declaration must contain at least one name");
            return error.Parse;
        }
        const local_indices = try allocator.alloc(?usize, body.len);
        return .{
            .allocator = allocator,
            .releases = releases,
            .names = names,
            .body = body,
            .locals_span = locals_span,
            .diag = diag,
            .validate_names = validate_names,
            .local_indices = local_indices,
            .state = .{ .locals_init = LocalMap.initCursor(allocator, names.len) },
        };
    }

    pub fn deinit(self: *LowerCursor) void {
        self.state.deinit(self.allocator);
        self.allocator.free(self.local_indices);
        self.* = undefined;
    }

    fn nameWork(self: *const LowerCursor, index: usize) NameWork {
        const bytes = self.names[index].bytes;
        return if (self.validate_names)
            .{ .classify = .{ .index = index, .cursor = .init(bytes) } }
        else
            .{ .intern = .{ .index = index, .cursor = intern.insertionCursor(bytes) } };
    }

    fn failName(self: *LowerCursor, name: Name) error{Parse} {
        self.diag.setFmt(name.span, "invalid local name `{s}`", .{name.bytes});
        return error.Parse;
    }

    fn advanceName(
        self: *LowerCursor,
        names_state: *@FieldType(State, "names"),
    ) (error{ OutOfMemory, Parse })!bool {
        switch (names_state.work) {
            .classify => |*classification| switch (classification.cursor.advance()) {
                .pending => {},
                .complete => |kind| {
                    const name = self.names[classification.index];
                    if (kind != .symbol) return self.failName(name);
                    names_state.work = .{ .symbol = .{
                        .index = classification.index,
                        .cursor = .initSegment(name.bytes),
                    } };
                },
            },
            .symbol => |*symbol| switch (symbol.cursor.advance()) {
                .pending => {},
                .complete => |valid| {
                    const name = self.names[symbol.index];
                    if (!valid or intern.isReservedWordBytes(name.bytes) or
                        std.mem.indexOfScalar(u8, name.bytes, '\'') != null) return self.failName(name);
                    names_state.work = .{ .bytes = .{ .index = symbol.index } };
                },
            },
            .bytes => |*bytes| {
                const name = self.names[bytes.index];
                if (bytes.byte_index != name.bytes.len) {
                    if (name.bytes[bytes.byte_index] == '.') return self.failName(name);
                    bytes.byte_index += 1;
                } else names_state.work = .{ .intern = .{
                    .index = bytes.index,
                    .cursor = intern.insertionCursor(name.bytes),
                } };
            },
            .intern => |*insertion| switch (try insertion.cursor.advance()) {
                .pending => {},
                .complete => |id| names_state.work = .{ .put = .{
                    .index = insertion.index,
                    .cursor = names_state.locals.putCursor(@fromBackingInt(@intCast(id)), insertion.index),
                } },
            },
            .put => |*put| switch (put.cursor.advance()) {
                .pending => {},
                .complete => |inserted| {
                    const name = self.names[put.index];
                    if (!inserted) {
                        self.diag.setFmt(name.span, "duplicate local name `{s}`", .{name.bytes});
                        return error.Parse;
                    }
                    const next = put.index + 1;
                    if (next == self.names.len) return true;
                    names_state.work = self.nameWork(next);
                },
            },
        }
        return false;
    }

    fn advanceBody(
        self: *LowerCursor,
        body_state: *@FieldType(State, "body"),
    ) (error{ OutOfMemory, Parse })!bool {
        switch (body_state.work) {
            .lookup_top => |*lookup| switch (lookup.advance()) {
                .pending => return false,
                .complete => |found| {
                    self.local_indices[body_state.index] = found;
                    body_state.index += 1;
                    body_state.work = .top;
                    return false;
                },
            },
            .top => {
                if (body_state.index == self.body.len) return true;
                switch (self.body[body_state.index].value) {
                    // A quoted occurrence pushes its symbol. For example,
                    // `` (|x| `x) `` pushes the symbol `x` instead of reading
                    // the local.
                    .symbol => |id| if (env.isQuoted(id.link)) {
                        self.local_indices[body_state.index] = null;
                        body_state.index += 1;
                    } else {
                        body_state.work = .{ .lookup_top = body_state.locals.rawLookup(
                            @fromBackingInt(@intCast(id.name)),
                        ) };
                    },
                    // A local read is a word occurrence at the body's top
                    // level. A nested list or dict is data, so its symbols
                    // stay symbols. For example, `(|x| [x])` pushes a list
                    // that contains the symbol `x`.
                    .int, .float, .char, .list, .dict, .task, .port, .address => {
                        self.local_indices[body_state.index] = null;
                        body_state.index += 1;
                    },
                }
                return false;
            },
        }
    }

    fn append(output: *Output, form: SpannedValue) void {
        output.forms[output.output_index] = form;
        output.values.appendOwned(form.value);
        output.output_index += 1;
    }

    fn atom(self: *LowerCursor, output: *Output, item: Value) void {
        append(output, .{ .value = item, .span = self.locals_span });
    }

    fn advanceOutput(self: *LowerCursor, output: *Output) LowerProgress {
        if (output.body_index == self.body.len) {
            // The word that drops the locals (`intern.locals_drop`) is the
            // body's last form. It is not an operation threaded through the
            // body. This works because the locals never stay on the operand
            // stack, so no form between the declaration and this point has to
            // reach past them.
            switch (output.epilogue_step) {
                0 => {
                    self.atom(output, .{ .symbol = .{ .name = output.words[2], .link = env.localOperandLink(@intCast(self.names.len)) } });
                    output.epilogue_step = 1;
                    return .pending;
                },
                else => {},
            }
            const forms = output.forms;
            const values = output.values.take();
            self.state = .complete;
            return .{ .complete = .{ .forms = forms, .values = values } };
        }
        if (self.local_indices[output.body_index]) |index| {
            self.atom(output, .{ .symbol = .{ .name = output.words[1], .link = env.localOperandLink(@intCast(index)) } });
            output.body_index += 1;
            return .pending;
        }
        // Every form that is not a read of a local is copied to the output
        // unchanged.
        const form = self.body[output.body_index];
        heap.retainValue(form.value);
        append(output, form);
        output.body_index += 1;
        return .pending;
    }

    pub fn advance(self: *LowerCursor) (error{ OutOfMemory, Parse })!LowerProgress {
        return switch (self.state) {
            .locals_init => |*cursor| switch (try cursor.advance()) {
                .pending => .pending,
                .complete => |locals| result: {
                    cursor.deinit();
                    self.state = .{ .names = .{
                        .locals = locals,
                        .work = self.nameWork(0),
                    } };
                    break :result .pending;
                },
            },
            .names => |*names_state| result: {
                if (try self.advanceName(names_state)) {
                    const locals = names_state.locals;
                    self.state = .{ .body = .{ .locals = locals } };
                }
                break :result .pending;
            },
            .body => |*body_state| result: {
                if (try self.advanceBody(body_state)) {
                    body_state.locals.deinit();
                    self.state = .{ .word_start = .{} };
                }
                break :result .pending;
            },
            .word_start => |*words_state| result: {
                const names = [_][]const u8{ intern.locals_load, intern.locals_get, intern.locals_drop };
                if (words_state.index == names.len) {
                    const words = words_state.words;
                    self.state = .{ .size = .{ .words = words } };
                } else {
                    const words = words_state.words;
                    const index = words_state.index;
                    self.state = .{ .word_intern = .{
                        .words = words,
                        .index = index,
                        .cursor = intern.insertionCursor(names[index]),
                    } };
                }
                break :result .pending;
            },
            .word_intern => |*word_state| result: {
                switch (try word_state.cursor.advance()) {
                    .pending => {},
                    .complete => |id| {
                        var words = word_state.words;
                        const index = word_state.index;
                        words[index] = id;
                        self.state = .{ .word_start = .{
                            .words = words,
                            .index = index + 1,
                        } };
                    },
                }
                break :result .pending;
            },
            .size => |*size| result: {
                if (size.index != self.body.len) {
                    size.count = std.math.add(usize, size.count, 1) catch
                        return error.OutOfMemory;
                    size.index += 1;
                    break :result .pending;
                }
                const words = size.words;
                const count = size.count;
                self.state = .{ .allocate_output = .{
                    .words = words,
                    .count = count,
                } };
                break :result .pending;
            },
            .allocate_output => |allocation| result: {
                const forms = try self.allocator.alloc(SpannedValue, allocation.count);
                const words = allocation.words;
                self.state = .{ .allocate_values = .{
                    .words = words,
                    .forms = forms,
                } };
                break :result .pending;
            },
            .allocate_values => |allocation| result: {
                const values = try heap.OwnedValueBuffer.init(self.releases, allocation.forms.len);
                const words = allocation.words;
                const forms = allocation.forms;
                self.state = .{ .output = .{
                    .words = words,
                    .forms = forms,
                    .values = values,
                } };
                break :result .pending;
            },
            .output => |*output| result: {
                switch (output.prefix_step) {
                    0 => {
                        self.atom(output, .{ .symbol = .{ .name = output.words[0], .link = env.localOperandLink(@intCast(self.names.len)) } });
                        output.prefix_step = 1;
                        break :result .pending;
                    },
                    else => {},
                }
                break :result self.advanceOutput(output);
            },
            .complete => unreachable,
        };
    }
};
