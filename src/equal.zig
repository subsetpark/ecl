//! Structural equality and hashing. Both are iterative, and both give the
//! same result whatever the representation of the values.

const std = @import("std");
const env = @import("env.zig");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const poll = @import("poll.zig");

pub const Value = value.Value;
pub const DictHandle = value.DictHandle;

const Pair = struct { a: Value, b: Value };
const DictSearch = struct {
    a: *DictHandle,
    b: *DictHandle,
    entry: usize,
    candidate: usize,
};

const Action = union(enum) {
    compare: Pair,
    string_compare: struct { a: *value.ListHandle, b: *value.ListHandle, index: usize = 0 },
    list_continue: struct {
        a: Value,
        b: Value,
        next: usize,
        len: usize,
    },
    dict_search: DictSearch,
    dict_after_key: struct {
        a: *DictHandle,
        b: *DictHandle,
        entry: usize,
        candidate: usize,
    },
    dict_after_value: struct {
        a: *DictHandle,
        b: *DictHandle,
        entry: usize,
    },
};

/// Blocking structural equality and hashing. These functions drive a cursor
/// to completion in one call, so they exist only in test builds. Production
/// code drives `MatchCursor` or `HashCursor` against its owner's work
/// budget.
pub const testing = if (@import("builtin").is_test) struct {
    pub fn match(allocator: std.mem.Allocator, a: Value, b: Value) error{OutOfMemory}!bool {
        var cursor = try MatchCursor.init(allocator, a, b);
        defer cursor.deinit();
        return poll.testing.driveInSlices(bool, &cursor, std.math.maxInt(usize));
    }

    pub fn hash(allocator: std.mem.Allocator, item: Value) error{OutOfMemory}!u64 {
        var cursor = try HashCursor.init(allocator, item);
        defer cursor.deinit();
        return poll.testing.driveInSlices(u64, &cursor, std.math.maxInt(usize));
    }
} else struct {};

/// Returns the result of a comparison that needs no worklist, decided within
/// one charged transition. Such a comparison is any pair that is not a list
/// compared with a list or a dict compared with a dict, and also two flat
/// leaves of at most `flat_leaf_grain` elements. Returns null when the pair
/// has structure to walk. `MatchCursor` decides its own leaf case with this
/// function, so a caller that uses this result directly cannot disagree with
/// the cursor.
pub fn matchWithoutStructure(a: Value, b: Value) ?bool {
    if (numericPair(a, b)) return numberEqual(a, b);
    if (a.tag() != b.tag()) return false;
    if (a == .list) return matchFlatLeaves(a.list, b.list);
    return switch (a) {
        .int, .float => unreachable,
        .char => |codepoint| codepoint == b.char,
        // Two symbols match when they have the same name. A symbol's link,
        // which identifies the cell it resolves through, is resolution metadata and
        // not part of its identity as a value. For example, `(dup)` written in
        // a module, `(dup)` written at the session, and `"dup" symbol` are the
        // same datum, and `match?` reports that they match. However, a lowered
        // locals operation's count or index is part of its meaning, unlike
        // resolution metadata, so it is compared.
        .symbol => |reference| reference.name == b.symbol.name and
            std.meta.eql(env.localOperand(reference.link), env.localOperand(b.symbol.link)),
        .task => |header| header == b.task,
        .port => |header| header == b.port,
        .address => |header| heap.addressTarget(header) == heap.addressTarget(b.address),
        // Lists were handled before this switch.
        .list => unreachable,
        .dict => null,
    };
}

pub const MatchProgress = poll.Progress(bool);

/// A cursor that owns the state of one structural comparison. `advance`
/// performs at most as many worklist transitions as the work budget allows,
/// including the hashing of nested dict keys.
pub const MatchCursor = struct {
    allocator: std.mem.Allocator,
    actions: poll.ChunkStack(Action),
    last: bool = false,
    hashing: ?Hashing = null,

    const Hashing = struct {
        search: DictSearch,
        side: enum { left, right },
        left_hash: u64 = 0,
        cursor: HashCursor,
    };

    pub fn init(allocator: std.mem.Allocator, a: Value, b: Value) error{OutOfMemory}!MatchCursor {
        var actions = poll.ChunkStack(Action).init(allocator);
        errdefer actions.deinit();
        try actions.push(.{ .compare = .{ .a = a, .b = b } });
        return .{ .allocator = allocator, .actions = actions };
    }

    pub fn deinit(self: *MatchCursor) void {
        if (self.hashing) |*hashing| hashing.cursor.deinit();
        self.actions.deinit();
        self.* = undefined;
    }

    /// Advances against the caller's shared work budget. Because the budget
    /// is shared, a parent cursor can continue after completion without
    /// estimating how much work the completed comparison consumed.
    pub fn advance(
        self: *MatchCursor,
        work: *poll.WorkBudget,
    ) error{OutOfMemory}!MatchProgress {
        while (work.spend()) {
            if (try self.step(work)) |result| return .{ .complete = result };
        }
        return .pending;
    }

    /// Compares one pair of child values in one bounded transition. A pair
    /// with no structure is decided at once, and any other pair is pushed
    /// onto the worklist.
    fn compareChild(self: *MatchCursor, a: Value, b: Value) error{OutOfMemory}!void {
        // A scalar child completes within its parent's charged transition.
        // Only a structural descent needs another worklist entry.
        if (matchWithoutStructure(a, b)) |result| {
            self.last = result;
        } else {
            try self.actions.push(.{ .compare = .{ .a = a, .b = b } });
        }
    }

    fn step(self: *MatchCursor, work: *poll.WorkBudget) error{OutOfMemory}!?bool {
        if (self.hashing) |*hashing| {
            const maybe_hash = try hashing.cursor.step(work);
            const computed_hash = maybe_hash orelse return null;
            hashing.cursor.deinit();
            switch (hashing.side) {
                .left => {
                    hashing.left_hash = computed_hash;
                    hashing.side = .right;
                    hashing.cursor = try HashCursor.init(
                        self.allocator,
                        dictItem(hashing.search.b, true, hashing.search.candidate),
                    );
                },
                .right => {
                    const search = hashing.search;
                    const hashes_match = hashing.left_hash == computed_hash;
                    self.hashing = null;
                    if (hashes_match) {
                        try self.actions.push(.{ .dict_after_key = .{
                            .a = search.a,
                            .b = search.b,
                            .entry = search.entry,
                            .candidate = search.candidate,
                        } });
                        try self.actions.push(.{ .compare = .{
                            .a = dictItem(search.a, true, search.entry),
                            .b = dictItem(search.b, true, search.candidate),
                        } });
                    } else {
                        try self.actions.push(.{ .dict_search = .{
                            .a = search.a,
                            .b = search.b,
                            .entry = search.entry,
                            .candidate = search.candidate + 1,
                        } });
                    }
                },
            }
            return null;
        }
        const action = self.actions.pop() orelse return self.last;
        switch (action) {
            .compare => |pair| {
                if (matchWithoutStructure(pair.a, pair.b)) |result| {
                    self.last = result;
                    return null;
                }
                switch (pair.a) {
                    .int, .float, .char, .symbol, .task, .port, .address => unreachable,
                    .list => |a_header| {
                        const b_header = pair.b.list;
                        if (a_header == b_header) {
                            self.last = true;
                            return null;
                        }
                        const a_len: usize = @intCast(a_header.length());
                        const b_len: usize = @intCast(b_header.length());
                        if (a_len != b_len) {
                            self.last = false;
                        } else if (a_len == 0) {
                            self.last = true;
                        } else if (pair.a.isString() and pair.b.isString()) {
                            try self.actions.push(.{ .string_compare = .{ .a = a_header, .b = b_header } });
                        } else {
                            try self.actions.push(.{ .list_continue = .{
                                .a = pair.a,
                                .b = pair.b,
                                .next = 1,
                                .len = a_len,
                            } });
                            try self.compareChild(list.atUnchecked(pair.a, 0), list.atUnchecked(pair.b, 0));
                        }
                    },
                    .dict => |a_header| {
                        const b_header = pair.b.dict;
                        if (a_header == b_header) {
                            self.last = true;
                        } else if (a_header.length() != b_header.length()) {
                            self.last = false;
                        } else if (a_header.length() == 0) {
                            self.last = true;
                        } else {
                            try self.actions.push(.{ .dict_search = .{
                                .a = a_header,
                                .b = b_header,
                                .entry = 0,
                                .candidate = 0,
                            } });
                        }
                    },
                }
            },
            .string_compare => |continuation| {
                var next = continuation;
                const remaining: usize = @intCast(next.a.length() - next.index);
                // The transition has already been charged for its first character.
                const count = 1 + work.take(@min(remaining - 1, 255));
                self.last = matchStringRange(next.a, next.b, next.index, count);
                next.index += count;
                if (self.last and next.index != next.a.length())
                    try self.actions.push(.{ .string_compare = next });
            },
            .list_continue => |continuation| {
                if (!self.last) return null;
                if (continuation.next == continuation.len) {
                    self.last = true;
                    return null;
                }
                try self.actions.push(.{ .list_continue = .{
                    .a = continuation.a,
                    .b = continuation.b,
                    .next = continuation.next + 1,
                    .len = continuation.len,
                } });
                try self.compareChild(
                    list.atUnchecked(continuation.a, continuation.next),
                    list.atUnchecked(continuation.b, continuation.next),
                );
            },
            .dict_search => |search| {
                const b_len: usize = @intCast(search.b.length());
                if (search.candidate == b_len) {
                    self.last = false;
                    return null;
                }
                self.hashing = .{
                    .search = search,
                    .side = .left,
                    .cursor = try HashCursor.init(
                        self.allocator,
                        dictItem(search.a, true, search.entry),
                    ),
                };
            },
            .dict_after_key => |continuation| {
                if (!self.last) {
                    try self.actions.push(.{ .dict_search = .{
                        .a = continuation.a,
                        .b = continuation.b,
                        .entry = continuation.entry,
                        .candidate = continuation.candidate + 1,
                    } });
                    return null;
                }
                try self.actions.push(.{ .dict_after_value = .{
                    .a = continuation.a,
                    .b = continuation.b,
                    .entry = continuation.entry,
                } });
                try self.actions.push(.{ .compare = .{
                    .a = dictItem(continuation.a, false, continuation.entry),
                    .b = dictItem(continuation.b, false, continuation.candidate),
                } });
            },
            .dict_after_value => |continuation| {
                if (!self.last) return null;
                const next = continuation.entry + 1;
                if (next == continuation.a.length()) {
                    self.last = true;
                } else {
                    try self.actions.push(.{ .dict_search = .{
                        .a = continuation.a,
                        .b = continuation.b,
                        .entry = next,
                        .candidate = 0,
                    } });
                }
            },
        }
        return if (self.hashing == null and self.actions.isEmpty()) self.last else null;
    }
};

/// Returns the exact ordering of two scalars. A comparison of an int with a
/// float never rounds the int through f64 first.
pub fn compareScalars(a: Value, b: Value) error{NotComparable}!std.math.Order {
    return switch (a) {
        .int => |a_int| switch (b) {
            .int => |b_int| orderInt(a_int, b_int),
            .float => |b_float| intFloatOrder(a_int, b_float) orelse
                error.NotComparable,
            .char, .symbol, .list, .dict, .task, .port, .address => error.NotComparable,
        },
        .float => |a_float| switch (b) {
            .int => |b_int| reverseOrder(intFloatOrder(b_int, a_float) orelse
                return error.NotComparable),
            .float => |b_float| {
                if (std.math.isNan(a_float) or std.math.isNan(b_float)) {
                    return error.NotComparable;
                }
                return orderFloat(a_float, b_float);
            },
            .char, .symbol, .list, .dict, .task, .port, .address => error.NotComparable,
        },
        .char => |a_char| switch (b) {
            .char => |b_char| orderInt(a_char, b_char),
            .int, .float, .symbol, .list, .dict, .task, .port, .address => error.NotComparable,
        },
        .symbol, .list, .dict, .task, .port, .address => error.NotComparable,
    };
}

fn intFloatOrder(integer: i64, floating: f64) ?std.math.Order {
    const i64_min_f64: f64 = -9_223_372_036_854_775_808.0;
    const i64_max_exclusive_f64: f64 = 9_223_372_036_854_775_808.0;
    if (std.math.isNan(floating)) return null;
    if (floating < i64_min_f64) return .gt;
    if (floating >= i64_max_exclusive_f64) return .lt;

    const truncated: i64 = @intFromFloat(floating);
    const integer_order = orderInt(integer, truncated);
    if (integer_order != .eq) return integer_order;
    const fraction = floating - @trunc(floating);
    if (fraction > 0.0) return .lt;
    if (fraction < 0.0) return .gt;
    return .eq;
}

fn orderInt(a: anytype, b: @TypeOf(a)) std.math.Order {
    return if (a < b) .lt else if (a > b) .gt else .eq;
}

fn orderFloat(a: f64, b: f64) std.math.Order {
    return if (a < b) .lt else if (a > b) .gt else .eq;
}

fn reverseOrder(order: std.math.Order) std.math.Order {
    return switch (order) {
        .lt => .gt,
        .eq => .eq,
        .gt => .lt,
    };
}

const HashAction = union(enum) {
    string_hash: struct { header: *value.ListHandle, index: usize = 0, state: u64 },
    visit: Value,
    list_after: struct {
        collection: Value,
        index: usize,
        state: u64,
    },
    dict_after_key: struct {
        header: *DictHandle,
        index: usize,
        state: u64,
    },
    dict_after_value: struct {
        header: *DictHandle,
        index: usize,
        state: u64,
        key_hash: u64,
    },
};

pub const HashProgress = poll.Progress(u64);

/// A cursor that owns the state of one structural hash. Every transition is
/// bounded, and the cursor never moves its accumulated worklist.
pub const HashCursor = struct {
    actions: poll.ChunkStack(HashAction),
    last: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, item: Value) error{OutOfMemory}!HashCursor {
        var actions = poll.ChunkStack(HashAction).init(allocator);
        errdefer actions.deinit();
        try actions.push(.{ .visit = item });
        return .{ .actions = actions };
    }

    pub fn deinit(self: *HashCursor) void {
        self.actions.deinit();
        self.* = undefined;
    }

    pub fn advance(self: *HashCursor, work: *poll.WorkBudget) error{OutOfMemory}!HashProgress {
        while (work.spend()) {
            if (try self.step(work)) |result| return .{ .complete = result };
        }
        return .pending;
    }

    fn visitChild(self: *HashCursor, child: Value) error{OutOfMemory}!void {
        if (scalarHash(child)) |result| {
            self.last = result;
        } else {
            try self.actions.push(.{ .visit = child });
        }
    }

    fn step(self: *HashCursor, work: *poll.WorkBudget) error{OutOfMemory}!?u64 {
        const action = self.actions.pop() orelse return self.last;
        switch (action) {
            .visit => |current| {
                if (scalarHash(current)) |result| {
                    self.last = result;
                    return null;
                }
                switch (current) {
                    .list => |header| {
                        const count: usize = @intCast(header.length());
                        const state = mix(0x4c49_5354, count);
                        if (count == 0) {
                            self.last = state;
                        } else if (current.isString()) {
                            try self.actions.push(.{ .string_hash = .{ .header = header, .state = state } });
                        } else {
                            try self.actions.push(.{ .list_after = .{
                                .collection = current,
                                .index = 0,
                                .state = state,
                            } });
                            try self.visitChild(list.atUnchecked(current, 0));
                        }
                    },
                    .dict => |header| {
                        const count: usize = @intCast(header.length());
                        const state = mix(0x4449_4354, count);
                        if (count == 0) {
                            self.last = state;
                        } else {
                            try self.actions.push(.{ .dict_after_key = .{
                                .header = header,
                                .index = 0,
                                .state = state,
                            } });
                            try self.actions.push(.{ .visit = dictItem(header, true, 0) });
                        }
                    },
                    .int, .float, .char, .symbol, .task, .port, .address => unreachable,
                }
            },
            .string_hash => |continuation| {
                var next = continuation;
                const remaining: usize = @intCast(next.header.length() - next.index);
                const count = 1 + work.take(@min(remaining - 1, 255));
                next.state = hashStringRange(next.header, next.index, count, next.state);
                next.index += count;
                self.last = next.state;
                if (next.index != next.header.length())
                    try self.actions.push(.{ .string_hash = next });
            },
            .list_after => |continuation| {
                const state = mix(continuation.state, self.last);
                const next = continuation.index + 1;
                if (next == @as(usize, @intCast(continuation.collection.list.length()))) {
                    self.last = state;
                } else {
                    try self.actions.push(.{ .list_after = .{
                        .collection = continuation.collection,
                        .index = next,
                        .state = state,
                    } });
                    try self.visitChild(list.atUnchecked(continuation.collection, next));
                }
            },
            .dict_after_key => |continuation| {
                const key_hash = self.last;
                try self.actions.push(.{ .dict_after_value = .{
                    .header = continuation.header,
                    .index = continuation.index,
                    .state = continuation.state,
                    .key_hash = key_hash,
                } });
                try self.actions.push(.{
                    .visit = dictItem(continuation.header, false, continuation.index),
                });
            },
            .dict_after_value => |continuation| {
                const entry_hash = mix(continuation.key_hash ^ 0x9e37_79b9, self.last);
                const state = continuation.state +% avalanche(entry_hash);
                const next = continuation.index + 1;
                if (next == @as(usize, @intCast(continuation.header.length()))) {
                    self.last = state;
                } else {
                    try self.actions.push(.{ .dict_after_key = .{
                        .header = continuation.header,
                        .index = next,
                        .state = state,
                    } });
                    try self.actions.push(.{ .visit = dictItem(continuation.header, true, next) });
                }
            },
        }
        return if (self.actions.isEmpty()) self.last else null;
    }
};

const string_kinds = [_]value.HeapKind{ .leaf_char1, .leaf_char2, .leaf_char4 };

// These slices are borrowed only within one charged transition. The cursor's
// caller keeps the source values alive until completion or cancellation.
fn stringSlice(comptime kind: value.HeapKind, header: *value.ListHandle) []const heap.LeafElement(kind) {
    return switch (kind) {
        .leaf_char1 => heap.chars8(header),
        .leaf_char2 => heap.chars16(header),
        .leaf_char4 => heap.chars32(header),
        else => unreachable,
    };
}

/// The largest number of elements of two flat leaves that are compared in
/// one charged transition. This is also the chunk size of the cursor's own
/// string comparison.
pub const flat_leaf_grain = 256;

/// Every typed leaf representation, numeric and string.
pub const flat_leaf_kinds = [_]value.HeapKind{ .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 };

/// Compares two typed leaves element by element under the scalar rules, with
/// no worklist. Returns null for a generic spine or for a leaf longer than
/// `flat_leaf_grain`.
fn matchFlatLeaves(a: *value.ListHandle, b: *value.ListHandle) ?bool {
    const a_kind = a.kind();
    const b_kind = b.kind();
    if (!isFlatLeaf(a_kind) or !isFlatLeaf(b_kind)) return null;
    if (a == b) return true;
    const length = a.length();
    if (length != b.length()) return false;
    if (length == 0) return true;
    if (length > flat_leaf_grain) return null;
    inline for (flat_leaf_kinds) |left_kind| {
        if (a_kind == left_kind) inline for (flat_leaf_kinds) |right_kind| {
            if (b_kind == right_kind)
                return leafElementsMatch(left_kind, right_kind, heap.leafElements(left_kind, a), heap.leafElements(right_kind, b));
        };
    }
    unreachable;
}

/// Whether two equally long runs of typed-leaf elements match element by
/// element under the scalar rules. Numbers match by mathematical value across
/// widths and across int and float, characters match by codepoint across
/// widths, and a character never matches a number. Every flat comparison,
/// inside a cursor or a fused kernel, compares elements with this function.
/// The caller charges the work.
pub fn leafElementsMatch(
    comptime left_kind: value.HeapKind,
    comptime right_kind: value.HeapKind,
    left: []const heap.LeafElement(left_kind),
    right: []const heap.LeafElement(right_kind),
) bool {
    std.debug.assert(left.len == right.len);
    const left_string = comptime isStringKind(left_kind);
    if (comptime left_string != isStringKind(right_kind)) return left.len == 0;
    // Floats exclude NaN, so `==` is value equality. Their bits differ from
    // value equality only at signed zero, so floats are never compared as
    // bytes.
    if (comptime left_kind == right_kind and left_kind != .leaf_f64)
        return std.mem.eql(heap.LeafElement(left_kind), left, right);
    if (comptime left_string) {
        for (left, right) |l, r| if (@as(u32, l) != @as(u32, r)) return false;
        return true;
    }
    for (left, right) |l, r|
        if (!numberEqual(numericElement(left_kind, l), numericElement(right_kind, r))) return false;
    return true;
}

/// Whether boxed `values` match the equally long typed-leaf `items` element
/// by element. A typed element is a scalar, so `matchWithoutStructure`
/// decides every pair with no worklist. The caller charges the work.
pub fn valuesMatchLeafElements(
    comptime kind: value.HeapKind,
    values: []const Value,
    items: []const heap.LeafElement(kind),
) bool {
    std.debug.assert(values.len == items.len);
    for (values, items) |boxed, item|
        if (!(matchWithoutStructure(boxed, leafElementValue(kind, item)) orelse unreachable)) return false;
    return true;
}

fn leafElementValue(comptime kind: value.HeapKind, item: heap.LeafElement(kind)) Value {
    return switch (kind) {
        .leaf_u8, .leaf_i64, .leaf_f64 => numericElement(kind, item),
        .leaf_char1, .leaf_char2, .leaf_char4 => .{ .char = item },
        else => @compileError("a typed leaf is required"),
    };
}

pub fn isFlatLeaf(kind: value.HeapKind) bool {
    return switch (kind) {
        .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => true,
        .generic_spine, .dict, .task, .port, .address => false,
    };
}

fn isStringKind(kind: value.HeapKind) bool {
    return switch (kind) {
        .leaf_char1, .leaf_char2, .leaf_char4 => true,
        .generic_spine, .leaf_u8, .leaf_i64, .leaf_f64, .dict, .task, .port, .address => false,
    };
}

fn numericElement(comptime kind: value.HeapKind, item: heap.LeafElement(kind)) Value {
    return switch (kind) {
        .leaf_u8, .leaf_i64 => .{ .int = item },
        .leaf_f64 => .{ .float = item },
        else => @compileError("a numeric leaf is required"),
    };
}

fn matchStringRange(a: *value.ListHandle, b: *value.ListHandle, start: usize, count: usize) bool {
    inline for (string_kinds) |left_kind| {
        if (a.kind() == left_kind) inline for (string_kinds) |right_kind| {
            if (b.kind() == right_kind) return leafElementsMatch(
                left_kind,
                right_kind,
                stringSlice(left_kind, a)[start..][0..count],
                stringSlice(right_kind, b)[start..][0..count],
            );
        };
    }
    unreachable;
}

fn hashStringRange(header: *value.ListHandle, start: usize, count: usize, initial: u64) u64 {
    inline for (string_kinds) |kind| {
        if (header.kind() == kind) {
            var state = initial;
            for (stringSlice(kind, header)[start..][0..count]) |cp| state = mix(state, characterHash(cp));
            return state;
        }
    }
    unreachable;
}

fn characterHash(codepoint: u32) u64 {
    return mix(0x4348_4152, codepoint);
}

fn numericPair(a: Value, b: Value) bool {
    const a_numeric = switch (a) {
        .int, .float => true,
        .char, .symbol, .list, .dict, .task, .port, .address => false,
    };
    const b_numeric = switch (b) {
        .int, .float => true,
        .char, .symbol, .list, .dict, .task, .port, .address => false,
    };
    return a_numeric and b_numeric;
}

/// Whether two numbers are equal. The language excludes NaN at its boundary.
/// Equality of an int and a float must not round the int to f64. Instead,
/// the float is equal only when it is integral, inside the i64 range, and
/// converts back to the original int.
fn numberEqual(a: Value, b: Value) bool {
    return switch (a) {
        .int => |a_int| switch (b) {
            .int => |b_int| a_int == b_int,
            .float => |b_float| intFloatEqual(a_int, b_float),
            .char, .symbol, .list, .dict, .task, .port, .address => unreachable,
        },
        .float => |a_float| switch (b) {
            .int => |b_int| intFloatEqual(b_int, a_float),
            .float => |b_float| a_float == b_float,
            .char, .symbol, .list, .dict, .task, .port, .address => unreachable,
        },
        .char, .symbol, .list, .dict, .task, .port, .address => unreachable,
    };
}

/// A leaf element's identity under whole-value matching, as a hashable key.
/// Numbers match by mathematical value across int and float, so a float that
/// equals an int has the same key as that int. Any other float is keyed by
/// its bits, and `==` agrees with the bits because floats exclude NaN.
/// Codepoints and symbols are keyed as themselves, and callers never compare
/// across those domains.
pub const LeafMatchKey = struct {
    class: enum(u8) { empty, integer, real, other },
    bits: u64,

    pub fn of(comptime kind: value.HeapKind, item: heap.LeafElement(kind)) LeafMatchKey {
        return switch (kind) {
            .leaf_u8 => .{ .class = .integer, .bits = item },
            .leaf_i64 => .{ .class = .integer, .bits = @bitCast(item) },
            .leaf_f64 => if (std.math.isFinite(item) and @trunc(item) == item and
                item >= -9_223_372_036_854_775_808.0 and item < 9_223_372_036_854_775_808.0)
                .{ .class = .integer, .bits = @bitCast(@as(i64, @intFromFloat(item))) }
            else
                .{ .class = .real, .bits = @bitCast(item) },
            .leaf_char1, .leaf_char2, .leaf_char4 => .{ .class = .other, .bits = item },
            .generic_spine, .dict, .task, .port, .address => unreachable,
        };
    }

    pub fn eql(self: LeafMatchKey, other: LeafMatchKey) bool {
        return self.class == other.class and self.bits == other.bits;
    }

    pub fn hash(self: LeafMatchKey) u64 {
        return (self.bits ^ @backingInt(self.class)) *% 0x9E37_79B9_7F4A_7C15;
    }
};

/// Whether an int and a float are exactly equal. Typed leaf kernels use this
/// same rule instead of rounding an int through `f64` or defining a second
/// kind of numeric equality beside structural `match?`.
pub fn intFloatEqual(integer: i64, floating: f64) bool {
    const i64_min_f64: f64 = -9_223_372_036_854_775_808.0;
    const i64_max_exclusive_f64: f64 = 9_223_372_036_854_775_808.0;
    if (!std.math.isFinite(floating) or @trunc(floating) != floating) return false;
    if (floating < i64_min_f64 or floating >= i64_max_exclusive_f64) return false;
    return @as(i64, @intFromFloat(floating)) == integer;
}

fn dictItem(header: *DictHandle, keys: bool, index: usize) Value {
    const payload = heap.dictStorageConst(header).payload().*;
    const child = Value{ .list = if (keys) payload.keys else payload.vals };
    return list.atUnchecked(child, index);
}

fn numericHash(number: f64) u64 {
    const normalized = if (number == 0.0) 0.0 else number;
    return mix(0x4e55_4d42, @bitCast(normalized));
}

/// Returns the hash that `HashCursor` computes without a worklist, for a value
/// with no structure to walk. Returns null when the value has structure. The
/// cursor's own leaf case calls this function, so a caller that uses this
/// result directly cannot disagree with the cursor.
pub fn scalarHash(item: Value) ?u64 {
    return switch (item) {
        .int => |number| numericHash(@floatFromInt(number)),
        .float => |number| numericHash(number),
        .char => |codepoint| characterHash(codepoint),
        .symbol => |id| mix(0x5359_4d42, id.name) ^ (if (env.localOperand(id.link)) |operand| mix(0x4c4f_4341, operand) else 0),
        .task => |header| mix(0x5441_534b, @intFromPtr(header)),
        .port => |header| mix(0x504f_5254, @intFromPtr(header)),
        .address => |header| mix(0x4144_4452, @intFromPtr(heap.addressTarget(header))),
        .list, .dict => null,
    };
}

fn mix(state: u64, input: u64) u64 {
    return avalanche(state ^ (input +% 0x9e37_79b9_7f4a_7c15));
}

fn avalanche(input: u64) u64 {
    var result = input;
    result ^= result >> 30;
    result *%= 0xbf58_476d_1ce4_e5b9;
    result ^= result >> 27;
    result *%= 0x94d0_49bb_1331_11eb;
    result ^= result >> 31;
    return result;
}

fn allocationFailureProbe(allocator: std.mem.Allocator) !void {
    var cleanup = heap.testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    const left = try list.fromValuesGeneric(allocator, &.{
        .{ .int = 1 },
        .{ .float = 2.0 },
        .{ .symbol = .{ .name = 3 } },
    });
    defer cleanup.releaseValue(left);
    const right = try list.fromValuesGeneric(allocator, &.{
        .{ .float = 1.0 },
        .{ .int = 2 },
        .{ .symbol = .{ .name = 3 } },
    });
    defer cleanup.releaseValue(right);
    _ = try testing.match(allocator, left, right);
    _ = try testing.hash(allocator, left);
}

// A word's link is resolution metadata and not part of its identity, so both
// equality and hashing must ignore it. Relinking during module construction
// depends on this: it shares the source dict's hash list rather than
// rehashing each key, which is correct only while a relinked key hashes and
// compares identically. If that ever changes, this test fails, instead of
// the sharing silently producing a dict whose hashes do not match its keys.
test "identity: a word's slot changes neither equality nor hash" {
    const written_at_session: Value = .{ .symbol = .{ .name = 7, .link = 0 } };
    const written_in_module: Value = .{ .symbol = .{ .name = 7, .link = 42 } };
    try std.testing.expectEqual(
        @as(?bool, true),
        matchWithoutStructure(written_at_session, written_in_module),
    );
    try std.testing.expectEqual(
        scalarHash(written_at_session),
        scalarHash(written_in_module),
    );
    // A different name still differs, so the invariance concerns the link
    // alone, and words do not all compare equal to each other.
    const other_name: Value = .{ .symbol = .{ .name = 8, .link = 42 } };
    try std.testing.expectEqual(
        @as(?bool, false),
        matchWithoutStructure(written_at_session, other_name),
    );
}

test "deep structural identity uses explicit worklists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var cleanup = heap.testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    var left = Value{ .int = 1 };
    var right = Value{ .float = 1.0 };
    for (0..100_000) |_| {
        const next_left = try list.fromValuesGeneric(allocator, &.{left});
        if (left.heapHeader()) |_| cleanup.releaseValue(left);
        left = next_left;
        const next_right = try list.fromValuesGeneric(allocator, &.{right});
        if (right.heapHeader()) |_| cleanup.releaseValue(right);
        right = next_right;
    }
    defer cleanup.releaseValue(left);
    defer cleanup.releaseValue(right);
    try std.testing.expect(try testing.match(allocator, left, right));
    try std.testing.expectEqual(try testing.hash(allocator, left), try testing.hash(allocator, right));
}

test "allocator-aware equality paths propagate every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        allocationFailureProbe,
        .{},
    );
}

test "identity: scalar composite children use bounded allocation-free cursors" {
    const allocator = std.testing.allocator;
    var cleanup = heap.testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    var integers: [513]Value = @splat(.{ .int = 1 });
    var reals: [513]Value = @splat(.{ .float = 1 });
    integers[256] = .{ .int = 0 };
    reals[256] = .{ .float = -0.0 };
    const left = try list.fromValues(allocator, &integers);
    defer cleanup.releaseValue(left);
    const right = try list.fromValuesGeneric(allocator, &reals);
    defer cleanup.releaseValue(right);
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var comparison = try MatchCursor.init(failing.allocator(), left, right);
    defer comparison.deinit();
    var exhausted: poll.WorkBudget = .init(1);
    try std.testing.expect(exhausted.spend());
    try std.testing.expect(try comparison.advance(&exhausted) == .pending);
    try std.testing.expect(try poll.testing.advanceWithin(&comparison, 1) == .pending);
    try std.testing.expect(try poll.testing.driveInSlices(bool, &comparison, 1));
    var hashing = try HashCursor.init(failing.allocator(), left);
    defer hashing.deinit();
    try std.testing.expect(try hashing.advance(&exhausted) == .pending);
    try std.testing.expect(try poll.testing.advanceWithin(&hashing, 1) == .pending);
    try std.testing.expectEqual(
        try testing.hash(failing.allocator(), right),
        try poll.testing.driveInSlices(u64, &hashing, 1),
    );
    reals[512] = .{ .float = 2 };
    const different = try list.fromValuesGeneric(allocator, &reals);
    defer cleanup.releaseValue(different);
    try std.testing.expect(!try testing.match(failing.allocator(), left, different));
}

test "identity: strings share equality and hashes across widths and generic lists" {
    const allocator = std.testing.allocator;
    var cleanup = heap.testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    var characters: [513]Value = @splat(.{ .char = 'a' });
    characters[256] = .{ .char = 0 };
    const generic = try list.fromValuesGeneric(allocator, &characters);
    defer cleanup.releaseValue(generic);
    var strings: [3]Value = undefined;
    inline for (string_kinds, 0..) |kind, i| {
        var writer = try heap.LeafWriter(kind).init(allocator, characters.len);
        writer.fillRange(0, characters.len, 'a');
        writer.fillRange(256, 1, 0);
        strings[i] = writer.finish();
    }
    defer for (strings) |item| cleanup.releaseValue(item);
    const expected_hash = try testing.hash(allocator, generic);
    for (strings) |left| {
        try std.testing.expect(try testing.match(allocator, generic, left));
        try std.testing.expectEqual(expected_hash, try testing.hash(allocator, left));
        for (strings) |right| {
            var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
            try std.testing.expect(try testing.match(failing.allocator(), left, right));
            try std.testing.expectEqual(expected_hash, try testing.hash(failing.allocator(), left));
        }
    }
    var comparison = try MatchCursor.init(allocator, strings[0], strings[1]);
    defer comparison.deinit();
    try std.testing.expect(try poll.testing.advanceWithin(&comparison, 1) == .pending);
    try std.testing.expect(try poll.testing.advanceWithin(&comparison, 1) == .pending);
    try std.testing.expect(try poll.testing.driveInSlices(bool, &comparison, 17));
    var hashing = try HashCursor.init(allocator, strings[2]);
    defer hashing.deinit();
    try std.testing.expect(try poll.testing.advanceWithin(&hashing, 1) == .pending);
    try std.testing.expect(try poll.testing.advanceWithin(&hashing, 1) == .pending);
    try std.testing.expectEqual(expected_hash, try poll.testing.driveInSlices(u64, &hashing, 17));
    var mismatch_writer = try heap.LeafWriter(.leaf_char4).init(allocator, characters.len);
    mismatch_writer.fillRange(0, characters.len, 'a');
    mismatch_writer.fillRange(256, 1, 0);
    mismatch_writer.fillRange(512, 1, 0x1f600);
    const mismatch = mismatch_writer.finish();
    defer cleanup.releaseValue(mismatch);
    for (strings) |item| try std.testing.expect(!try testing.match(allocator, item, mismatch));
    characters[512] = .{ .char = 0x1f600 };
    const wide_generic = try list.fromValuesGeneric(allocator, &characters);
    defer cleanup.releaseValue(wide_generic);
    try std.testing.expect(try testing.match(allocator, wide_generic, mismatch));
    try std.testing.expectEqual(try testing.hash(allocator, wide_generic), try testing.hash(allocator, mismatch));
}
