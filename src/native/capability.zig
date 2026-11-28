//! The types that an extension author uses for each capability in the fixed
//! set of native capabilities.

const std = @import("std");
const abi = @import("ecl-native-abi");

pub const Outcome = enum(u32) {
    complete = @backingInt(abi.CallResult.complete),
    fail = @backingInt(abi.CallResult.fail),
    yield = @backingInt(abi.CallResult.yield),
};

pub const Kind = abi.ValueKindWire;
pub const ErrorKind = abi.ErrorKindWire;

/// Returns the longest prefix of `message` that fits the host's error message
/// limit and does not split a UTF-8 code point. Both callback interfaces use
/// this prefix before they pass the host a borrowed message.
pub fn boundedErrorMessage(message: []const u8) []const u8 {
    var end = @min(message.len, abi.max_error_message_bytes);
    if (end < message.len) {
        while (end != 0 and message[end] & 0xc0 == 0x80) end -= 1;
    }
    return message[0..end];
}

pub const Candidate = enum(u64) {
    invalid = 0,
    _,
};

pub const Scalar = struct {
    wire: abi.Scalar,

    pub fn int(item: i64) Scalar {
        return .{ .wire = .{ .kind = .int, .bits = @bitCast(item) } };
    }

    pub fn float(item: f64) Scalar {
        return .{ .wire = .{ .kind = .float, .bits = @bitCast(item) } };
    }

    pub fn char(item: u32) Scalar {
        return .{ .wire = .{ .kind = .char, .bits = item } };
    }

    pub fn symbol(bytes: []const u8) Scalar {
        return .{ .wire = .{
            .kind = .symbol,
            .bytes_ptr = bytes.ptr,
            .bytes_len = bytes.len,
        } };
    }
};

pub const ViewState = struct {
    wire: abi.ValueView,
    invocation: *Invocation,
    input_index: u32,
};

pub const CursorStep = union(enum) {
    item: *const ValueView,
    end,
    yield_required,
    invalid,
};

pub const DictCursorStep = union(enum) {
    item: struct { key: *const ValueView, value: *const ValueView },
    end,
    yield_required,
    invalid,
};

pub const ListCursorState = struct {
    invocation: *Invocation,
    input_index: u32,
    next_index: u64,
    length: u64,
    item_state: ViewState,
};

/// Access to one declared list input, valid only for the current turn. Each
/// access charges the work budget. The cursor owns no ECL storage and exposes
/// no backing slice. After a yield, the extension must open it again from a
/// position that it stored as a scalar in its continuation state.
pub const ListCursor = opaque {
    fn state(self: *ListCursor) *ListCursorState {
        return @ptrCast(@alignCast(self));
    }

    pub fn initAdapter(
        cursor_state: *?ListCursorState,
        invocation: *Invocation,
        input_index: u32,
        length: u64,
        start: u64,
    ) *ListCursor {
        cursor_state.* = .{
            .invocation = invocation,
            .input_index = input_index,
            .next_index = start,
            .length = length,
            .item_state = .{
                .wire = .{ .kind = .int },
                .invocation = invocation,
                .input_index = input_index,
            },
        };
        return @ptrCast(&cursor_state.*.?);
    }

    pub fn next(self: *ListCursor) CursorStep {
        const cursor = self.state();
        if (cursor.next_index == cursor.length) return .end;
        const status = (cursor.invocation.host.list_at orelse unreachable)(
            cursor.invocation.context,
            cursor.input_index,
            cursor.next_index,
            &cursor.item_state.wire,
        );
        return switch (status) {
            .ok => item: {
                cursor.next_index += 1;
                break :item .{ .item = @ptrCast(&cursor.item_state) };
            },
            .yield_required => .yield_required,
            .invalid => .invalid,
            .out_of_memory => unreachable,
            _ => .invalid,
        };
    }
};

pub const DictCursorState = struct {
    invocation: *Invocation,
    input_index: u32,
    next_index: u64,
    length: u64,
    key_state: ViewState,
    value_state: ViewState,
};

/// Access to one declared dictionary input, valid only for the current turn.
/// Each successful step reads one key and value pair and charges one unit of
/// the work budget.
pub const DictCursor = opaque {
    fn state(self: *DictCursor) *DictCursorState {
        return @ptrCast(@alignCast(self));
    }

    pub fn initAdapter(
        cursor_state: *?DictCursorState,
        invocation: *Invocation,
        input_index: u32,
        length: u64,
        start: u64,
    ) *DictCursor {
        const empty: ViewState = .{
            .wire = .{ .kind = .int },
            .invocation = invocation,
            .input_index = input_index,
        };
        cursor_state.* = .{
            .invocation = invocation,
            .input_index = input_index,
            .next_index = start,
            .length = length,
            .key_state = empty,
            .value_state = empty,
        };
        return @ptrCast(&cursor_state.*.?);
    }

    pub fn next(self: *DictCursor) DictCursorStep {
        const cursor = self.state();
        if (cursor.next_index == cursor.length) return .end;
        const status = (cursor.invocation.host.dict_at orelse unreachable)(
            cursor.invocation.context,
            cursor.input_index,
            cursor.next_index,
            &cursor.key_state.wire,
            &cursor.value_state.wire,
        );
        return switch (status) {
            .ok => item: {
                cursor.next_index += 1;
                break :item .{ .item = .{
                    .key = @ptrCast(&cursor.key_state),
                    .value = @ptrCast(&cursor.value_state),
                } };
            },
            .yield_required => .yield_required,
            .invalid => .invalid,
            .out_of_memory => unreachable,
            _ => .invalid,
        };
    }
};

pub const ValueView = opaque {
    fn state(self: *const ValueView) *const ViewState {
        return @ptrCast(@alignCast(self));
    }

    pub fn kind(self: *const ValueView) Kind {
        return self.state().wire.kind;
    }

    pub fn int(self: *const ValueView) ?i64 {
        return if (self.kind() == .int) @bitCast(self.state().wire.scalar_bits) else null;
    }

    pub fn float(self: *const ValueView) ?f64 {
        return if (self.kind() == .float) @bitCast(self.state().wire.scalar_bits) else null;
    }

    pub fn char(self: *const ValueView) ?u32 {
        return if (self.kind() == .char) @intCast(self.state().wire.scalar_bits) else null;
    }

    pub fn bytes(self: *const ValueView) ?[]const u8 {
        return switch (self.kind()) {
            .symbol => self.state().wire.bytes_ptr.?[0..self.state().wire.bytes_len],
            .int, .float, .char, .list, .dict, .port => null,
            _ => null,
        };
    }

    pub fn isString(self: *const ValueView) bool {
        return self.kind() == .list and self.state().wire.text == .string;
    }
    pub fn aggregateLength(self: *const ValueView) ?u64 {
        return switch (self.kind()) {
            .list, .dict => self.state().wire.aggregate_len,
            .int, .float, .char, .symbol, .port => null,
            _ => null,
        };
    }
};

/// The result of one nested input read. `invalid` covers both a malformed path
/// and a path that leads outside the aggregate, so the author never has to
/// work out which of its own index computations the host rejected.
pub const NestedStep = union(enum) {
    item: *const ValueView,
    yield_required,
    invalid,
};

/// Constructors for the steps of a path into a declared aggregate input. A
/// step into a list is the element's index, and a step into a dict addresses
/// an entry's key or value. An author builds steps with these constructors,
/// so author code never depends on the wire encoding.
pub const Path = struct {
    pub const max_depth: usize = abi.max_read_path_depth;

    pub fn item(index: u64) u64 {
        return index;
    }
    pub fn key(entry: u64) u64 {
        return entry * 2;
    }
    pub fn value(entry: u64) u64 {
        return entry * 2 + 1;
    }
};

pub const NestedState = struct {
    wire: abi.ValueView,
    invocation: *Invocation,
    input_index: u32,
};

pub const Invocation = struct {
    host: *const abi.HostTable,
    context: *anyopaque,

    pub fn makeCandidate(self: *Invocation, item: anytype) error{ OutOfMemory, InvalidValue }!Candidate {
        const Item = @TypeOf(item);
        if (Item == Candidate) return item;
        if (Item != Scalar) @compileError("ecl-native: outputs must be Candidate or Scalar values");
        var wire = item.wire;
        var result: abi.Candidate = 0;
        try requireOk(self.host.scalar(self.context, &wire, &result));
        return @fromBackingInt(@intCast(result));
    }
};

pub const BuildResult = union(enum) {
    candidate: Candidate,
    yield_required,
    invalid,
};

pub const BuildAppendResult = enum {
    appended,
    yield_required,
    invalid,
};

pub const BuildValues = opaque {
    fn invocation(self: *BuildValues) *Invocation {
        return @ptrCast(@alignCast(self));
    }

    pub fn scalar(self: *BuildValues, item: Scalar) error{ OutOfMemory, InvalidValue }!Candidate {
        return self.invocation().makeCandidate(item);
    }

    pub fn appendBulk(self: *BuildValues, slot: u32, kind: abi.BulkKind, count: u64, reverse: bool, words: []const u64) error{OutOfMemory}!BuildAppendResult {
        var unused: abi.Candidate = 0;
        return self.bulk(slot, .append, kind, count, reverse, @constCast(words), &unused);
    }

    /// Appends a candidate value to a bulk builder. As with `appendList`, the
    /// candidate's builder is consumed only on success.
    pub fn appendBulkValue(self: *BuildValues, slot: u32, count: u64, reverse: bool, item: Candidate) error{OutOfMemory}!BuildAppendResult {
        var wire = @backingInt(item);
        return self.bulk(slot, .append_candidate, .values, count, reverse, &.{}, &wire);
    }

    /// Appends a contiguous text or UTF-8 span from an input to a generic list
    /// builder that is filled forward. The host checks the length and
    /// character-width hints. After a yield, the extension must repeat the
    /// identical request. No value is appended until decoding has finished.
    pub fn appendTextSpan(self: *BuildValues, slot: u32, count: u64, input_index: u32, start: u64, length: u64, decoded_length: u64, width: abi.BulkKind) error{OutOfMemory}!BuildAppendResult {
        var unused: abi.Candidate = 0;
        var request = [_]u64{ input_index, start, length, decoded_length, @backingInt(width) };
        return self.bulk(slot, .append_text_span, .values, count, false, &request, &unused);
    }

    pub fn finishBulk(self: *BuildValues, slot: u32, kind: abi.BulkKind, count: u64, reverse: bool) error{OutOfMemory}!BuildResult {
        var output: abi.Candidate = 0;
        return switch (try self.bulk(slot, .finish, kind, count, reverse, &.{}, &output)) {
            .appended => .{ .candidate = @fromBackingInt(@intCast(output)) },
            .yield_required => .yield_required,
            .invalid => .invalid,
        };
    }

    fn bulk(self: *BuildValues, slot: u32, action: abi.BulkAction, kind: abi.BulkKind, count: u64, reverse: bool, words: []u64, output: *abi.Candidate) error{OutOfMemory}!BuildAppendResult {
        if (words.len > abi.max_bulk_units) return .invalid;
        return buildAppendResult((self.invocation().host.bulk_build orelse unreachable)(self.invocation().context, slot, action, kind, count, @intFromBool(reverse), words.ptr, @intCast(words.len), output));
    }

    /// Appends one value to a list builder that the host owns and that has an
    /// exact size. `slot` is a logical identifier that is safe to store in
    /// continuation state; it is not a pointer or a host handle. A call on a
    /// later turn with the same `slot` and count resumes the same builder.
    pub fn appendList(
        self: *BuildValues,
        slot: u32,
        item_count: u64,
        item: Candidate,
    ) error{OutOfMemory}!BuildAppendResult {
        return buildAppendResult((self.invocation().host.build_list_append orelse unreachable)(
            self.invocation().context,
            slot,
            item_count,
            @backingInt(item),
        ));
    }

    pub fn finishList(
        self: *BuildValues,
        slot: u32,
        item_count: u64,
    ) error{OutOfMemory}!BuildResult {
        var output: abi.Candidate = 0;
        return buildResult(
            (self.invocation().host.build_list_finish orelse unreachable)(
                self.invocation().context,
                slot,
                item_count,
                &output,
            ),
            output,
        );
    }

    pub fn appendDict(
        self: *BuildValues,
        slot: u32,
        entry_count: u64,
        key: Candidate,
        item: Candidate,
    ) error{OutOfMemory}!BuildAppendResult {
        return buildAppendResult((self.invocation().host.build_dict_append orelse unreachable)(
            self.invocation().context,
            slot,
            entry_count,
            @backingInt(key),
            @backingInt(item),
        ));
    }

    pub fn finishDict(
        self: *BuildValues,
        slot: u32,
        entry_count: u64,
    ) error{OutOfMemory}!BuildResult {
        var output: abi.Candidate = 0;
        return buildResult(
            (self.invocation().host.build_dict_finish orelse unreachable)(
                self.invocation().context,
                slot,
                entry_count,
                &output,
            ),
            output,
        );
    }
};

fn buildAppendResult(status: abi.HostStatus) error{OutOfMemory}!BuildAppendResult {
    return switch (status) {
        .ok => .appended,
        .yield_required => .yield_required,
        .invalid => .invalid,
        .out_of_memory => error.OutOfMemory,
        _ => .invalid,
    };
}

fn buildResult(status: abi.HostStatus, output: abi.Candidate) error{OutOfMemory}!BuildResult {
    return switch (status) {
        .ok => .{ .candidate = @fromBackingInt(@intCast(output)) },
        .yield_required => .yield_required,
        .invalid => .invalid,
        .out_of_memory => error.OutOfMemory,
        _ => .invalid,
    };
}

var empty_scratch: [0]u8 align(64) = .{};

/// Returns the typed interface for a cooperative continuation. The host owns
/// the continuation state, which contains no pointers or short-lived
/// capabilities and survives only while the native call's work driver is
/// alive. The interface lets the extension charge the work budget and yield,
/// and never exposes an allocator, the scheduler, a fiber, or raw ECL storage.
pub fn Reschedule(comptime Spec: type) type {
    comptime validateContinuationSpec(Spec);
    return opaque {
        const Self = @This();
        pub const ecl_reschedule_marker = void;
        pub const State = Spec.State;
        pub const continuation_size: u32 = @sizeOf(State);
        pub const continuation_alignment: u32 = @alignOf(State);

        pub const AdapterState = struct {
            invocation: *Invocation,
            state_ptr: *anyopaque,
        };

        pub fn initAdapter(invocation: *Invocation) error{OutOfMemory}!AdapterState {
            var state_ptr: ?*anyopaque = null;
            switch ((invocation.host.continuation_state orelse unreachable)(invocation.context, &state_ptr)) {
                .ok => {},
                .out_of_memory => return error.OutOfMemory,
                .invalid, .yield_required => unreachable,
                _ => unreachable,
            }
            return .{ .invocation = invocation, .state_ptr = state_ptr.? };
        }

        pub fn adapterPointer(adapter_state: *AdapterState) *Self {
            return @ptrCast(@alignCast(adapter_state));
        }

        fn adapterState(self: *Self) *AdapterState {
            return @ptrCast(@alignCast(self));
        }

        pub fn state(self: *Self) *State {
            return @ptrCast(@alignCast(self.adapterState().state_ptr));
        }

        pub fn consume(self: *Self, units: u32) bool {
            return switch ((self.adapterState().invocation.host.consume orelse unreachable)(
                self.adapterState().invocation.context,
                units,
            )) {
                .ok => true,
                .yield_required => false,
                .out_of_memory, .invalid => unreachable,
                _ => unreachable,
            };
        }

        pub fn yield(self: *Self) error{OutOfMemory}!Outcome {
            switch ((self.adapterState().invocation.host.request_yield orelse unreachable)(
                self.adapterState().invocation.context,
            )) {
                .ok, .yield_required => return .yield,
                .out_of_memory => return error.OutOfMemory,
                .invalid => unreachable,
                _ => unreachable,
            }
        }

        /// Returns the call's scratch bytes. The host owns this storage. It
        /// survives yields, and it is released when the call ends, however
        /// the call ends. The slice is valid only until the next resize or the
        /// end of this turn, so `State` must record offsets into it, never
        /// addresses.
        pub fn scratch(self: *Self) []align(64) u8 {
            return self.scratchRequest(.observe, 0) orelse unreachable;
        }

        /// Resizes the scratch bytes, and keeps the bytes that the old and new
        /// lengths have in common. Growth is charged to the module instance's
        /// native memory limit. When the resize is refused, the function
        /// returns null and the bytes are unchanged.
        pub fn resizeScratch(self: *Self, length: usize) ?[]align(64) u8 {
            return self.scratchRequest(.resize, length);
        }

        fn scratchRequest(self: *Self, action: abi.ScratchAction, length: usize) ?[]align(64) u8 {
            var bytes: ?[*]align(64) u8 = null;
            var bytes_len: u64 = 0;
            switch ((self.adapterState().invocation.host.continuation_scratch orelse unreachable)(
                self.adapterState().invocation.context,
                action,
                length,
                &bytes,
                &bytes_len,
            )) {
                .ok => {},
                .out_of_memory => return null,
                .invalid, .yield_required => unreachable,
                _ => unreachable,
            }
            const result_len: usize = @intCast(bytes_len);
            if (result_len == 0) return &empty_scratch;
            return bytes.?[0..result_len];
        }

        pub fn initState(raw: *anyopaque) callconv(.c) void {
            const state_ptr: *State = @ptrCast(@alignCast(raw));
            state_ptr.* = Spec.init();
        }

        pub fn deinitState(raw: *anyopaque) callconv(.c) void {
            const state_ptr: *State = @ptrCast(@alignCast(raw));
            Spec.deinit(state_ptr);
        }
    };
}

fn validateContinuationSpec(comptime Spec: type) void {
    if (!@hasDecl(Spec, "State") or !@hasDecl(Spec, "init") or !@hasDecl(Spec, "deinit"))
        @compileError("ecl-native: Reschedule spec requires State, init, and deinit");
    if (@TypeOf(Spec.init) != fn () Spec.State)
        @compileError("ecl-native: Reschedule init must return State");
    if (@TypeOf(Spec.deinit) != fn (*Spec.State) void)
        @compileError("ecl-native: Reschedule deinit must accept *State and return void");
    if (@sizeOf(Spec.State) == 0 or @sizeOf(Spec.State) > abi.max_continuation_state_bytes or
        @alignOf(Spec.State) > abi.max_continuation_alignment)
        @compileError("ecl-native: Reschedule State exceeds the supported size or alignment");
    validateContinuationState(Spec.State);
}

fn validateContinuationState(comptime State: type) void {
    if (State == Candidate or State == ValueView or State == BuildValues)
        @compileError("ecl-native: Reschedule State cannot embed an ephemeral capability");
    switch (@typeInfo(State)) {
        .void, .bool, .int, .float, .@"enum" => {},
        .array => |array| validateContinuationState(array.child),
        .optional => |optional| validateContinuationState(optional.child),
        .@"struct" => |record| inline for (record.field_types) |field_type|
            validateContinuationState(field_type),
        .@"union" => |tagged| {
            if (tagged.tag_type == null) @compileError("ecl-native: Reschedule unions must be tagged");
            inline for (tagged.field_types) |field_type| validateContinuationState(field_type);
        },
        else => @compileError(
            "ecl-native: Reschedule State must contain only owned scalar value fields",
        ),
    }
}

pub fn requireOk(status: abi.HostStatus) error{ OutOfMemory, InvalidValue }!void {
    switch (status) {
        .ok => {},
        .out_of_memory => return error.OutOfMemory,
        .invalid, .yield_required => return error.InvalidValue,
        _ => return error.InvalidValue,
    }
}

comptime {
    if (@sizeOf(Candidate) != @sizeOf(abi.Candidate))
        @compileError("ecl-native Candidate wire size changed");
    _ = std;
}
