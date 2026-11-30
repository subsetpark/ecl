//! Dictionaries in the style of K, which keep their entries in insertion
//! order. Two dictionaries with the same entries are equal, whatever order the
//! entries were inserted in.
//!
//! A dictionary stores three parallel lists: keys, values, and the cached hash
//! of each key (`value.DictPayload`). Insertion order is a representation
//! choice. The language promises only that every enumeration of one
//! dictionary value visits its entries in the same order. Equality and
//! hashing in `equal.zig` treat a dictionary as an unordered mapping, so the
//! dictionary hash combines its entry hashes commutatively. A dictionary with
//! fewer than `index_threshold` entries is searched linearly. A larger one
//! also has a lookup index, which does not change the order of the lists.

const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const equal = @import("equal.zig");
const poll = @import("poll.zig");

pub const Value = value.Value;
pub const Header = value.Header;
pub const DictHandle = value.DictHandle;
pub const Pair = [2]Value;

pub const Error = error{ OutOfMemory, DuplicateKey, NotADict };

const index_threshold = 16;
const empty_index: u32 = 0;

pub const MaterializeProgress = union(enum) {
    pending,
    complete: Value,
    duplicate_key,
};

/// The only traversal that constructs a dictionary. Duplicate-key detection
/// and the lookup index that the dictionary keeps both depend on
/// `index_threshold`, so whether a native builder or a scheduler builder runs
/// the construction cannot change either policy.
pub const Materializer = struct {
    pub const owned_disposal: heap.OwnedDisposal = .retire;

    const State = union(enum) {
        copy: struct { keys: []const Value, vals: []const Value, index: usize = 0 },
        copy_pairs: struct { pairs: []const Pair, index: usize = 0 },
        table_init: usize,
        hash: struct {
            index: usize = 0,
            cursor: ?equal.HashCursor = null,
        },
        duplicate_linear: struct {
            index: usize,
            candidate: usize = 0,
            cursor: ?equal.MatchCursor = null,
        },
        duplicate_index: struct {
            index: usize,
            bucket: usize,
            cursor: ?equal.MatchCursor = null,
        },
        keys: list.ValueMaterializer,
        vals: struct { keys: Value, materializer: list.ValueMaterializer },
        hashes: struct { keys: Value, vals: Value, materializer: list.I64Materializer },
        finish: struct { keys: Value, vals: Value, hashes: Value },
        complete,
    };

    allocator: std.mem.Allocator,
    check_duplicates: bool,
    keys: []Value,
    vals: []Value,
    hashes: []i64,
    table: ?[]u32,
    state: State,

    /// Creates a materializer that copies `pairs` immediately. Every entry
    /// enters the dictionary as data through `value.datum`, whichever path
    /// wrote it. As a result, a dictionary entry never runs as code, and
    /// `dict.keys` and `dict.vals` return the stored lists unchanged.
    pub fn init(
        allocator: std.mem.Allocator,
        pairs: []const Pair,
        check_duplicates: bool,
    ) error{OutOfMemory}!Materializer {
        if (pairs.len >= std.math.maxInt(u32)) return error.OutOfMemory;
        const keys = try allocator.alloc(Value, pairs.len);
        errdefer allocator.free(keys);
        const vals = try allocator.alloc(Value, pairs.len);
        errdefer allocator.free(vals);
        const hashes = try allocator.alloc(i64, pairs.len);
        errdefer allocator.free(hashes);
        const table = try allocateIndex(allocator, pairs.len);
        for (pairs, 0..) |pair, index| {
            keys[index] = value.datum(pair[0]);
            vals[index] = value.datum(pair[1]);
        }
        return initOwned(allocator, keys, vals, hashes, table, check_duplicates);
    }

    /// Creates a materializer that borrows the source slices until it
    /// completes or is retired. The copy happens inside `advance`, so that
    /// native builders and scheduler builders both do bounded work per turn.
    pub fn initBorrowedSlices(
        allocator: std.mem.Allocator,
        source_keys: []const Value,
        source_vals: []const Value,
        check_duplicates: bool,
    ) error{OutOfMemory}!Materializer {
        if (source_keys.len != source_vals.len or source_keys.len >= std.math.maxInt(u32)) return error.OutOfMemory;
        const keys = try allocator.alloc(Value, source_keys.len);
        errdefer allocator.free(keys);
        const vals = try allocator.alloc(Value, source_vals.len);
        errdefer allocator.free(vals);
        const hashes = try allocator.alloc(i64, source_keys.len);
        errdefer allocator.free(hashes);
        const table = try allocateIndex(allocator, source_keys.len);
        var result = initOwned(allocator, keys, vals, hashes, table, check_duplicates);
        result.state = .{ .copy = .{ .keys = source_keys, .vals = source_vals } };
        return result;
    }

    /// Creates a materializer that borrows `pairs` until it completes or is
    /// retired. The pairs are copied only inside `advance`.
    pub fn initBorrowedPairs(allocator: std.mem.Allocator, pairs: []const Pair, check_duplicates: bool) error{OutOfMemory}!Materializer {
        if (pairs.len >= std.math.maxInt(u32)) return error.OutOfMemory;
        const keys = try allocator.alloc(Value, pairs.len);
        errdefer allocator.free(keys);
        const vals = try allocator.alloc(Value, pairs.len);
        errdefer allocator.free(vals);
        const hashes = try allocator.alloc(i64, pairs.len);
        errdefer allocator.free(hashes);
        const table = try allocateIndex(allocator, pairs.len);
        var result = initOwned(allocator, keys, vals, hashes, table, check_duplicates);
        result.state = .{ .copy_pairs = .{ .pairs = pairs } };
        return result;
    }

    fn initOwned(
        allocator: std.mem.Allocator,
        keys: []Value,
        vals: []Value,
        hashes: []i64,
        table: ?[]u32,
        check_duplicates: bool,
    ) Materializer {
        return .{
            .allocator = allocator,
            .check_duplicates = check_duplicates,
            .keys = keys,
            .vals = vals,
            .hashes = hashes,
            .table = table,
            .state = if (table != null) .{ .table_init = 0 } else .{ .hash = .{} },
        };
    }

    pub fn deinit(self: *Materializer) void {
        std.debug.assert(self.state == .complete);
        self.freeBuffers();
    }
    pub fn retire(self: *Materializer, releases: *heap.ReleaseDomain) void {
        switch (self.state) {
            .copy, .copy_pairs, .table_init => {},
            .hash => |*state| if (state.cursor) |*cursor| cursor.deinit(),
            .duplicate_linear => |*state| if (state.cursor) |*cursor| cursor.deinit(),
            .duplicate_index => |*state| if (state.cursor) |*cursor| cursor.deinit(),
            .keys => |*materializer| materializer.retire(releases),
            .vals => |*state| {
                state.materializer.retire(releases);
                releases.releaseValue(state.keys);
            },
            .hashes => |*state| {
                state.materializer.retire(releases);
                releases.releaseValue(state.keys);
                releases.releaseValue(state.vals);
            },
            .finish => |state| {
                releases.releaseValue(state.keys);
                releases.releaseValue(state.vals);
                releases.releaseValue(state.hashes);
            },
            .complete => {},
        }
        self.freeBuffers();
    }
    fn freeBuffers(self: *Materializer) void {
        self.allocator.free(self.keys);
        self.allocator.free(self.vals);
        self.allocator.free(self.hashes);
        if (self.table) |table| self.allocator.free(table);
    }

    /// Advances construction and charges the caller's work budget. The
    /// function returns `pending` only after the budget is spent, so moving
    /// from one phase to the next does not end a turn.
    pub fn advance(self: *Materializer, work: *poll.WorkBudget) error{OutOfMemory}!MaterializeProgress {
        std.debug.assert(self.state != .complete);
        while (true) switch (self.state) {
            .copy_pairs => |*source| {
                const end = source.index + work.take(source.pairs.len - source.index);
                for (source.index..end) |index| {
                    self.keys[index] = value.datum(source.pairs[index][0]);
                    self.vals[index] = value.datum(source.pairs[index][1]);
                }
                source.index = end;
                if (end != source.pairs.len) return .pending;
                self.state = if (self.table != null) .{ .table_init = 0 } else .{ .hash = .{} };
            },
            .copy => |*source| {
                const end = source.index + work.take(source.keys.len - source.index);
                for (source.index..end) |index| {
                    self.keys[index] = value.datum(source.keys[index]);
                    self.vals[index] = value.datum(source.vals[index]);
                }
                source.index = end;
                if (end != source.keys.len) return .pending;
                self.state = if (self.table != null) .{ .table_init = 0 } else .{ .hash = .{} };
            },
            .table_init => |*index| {
                const table = self.table.?;
                const end = index.* + work.take(table.len - index.*);
                @memset(table[index.*..end], empty_index);
                index.* = end;
                if (index.* != table.len) return .pending;
                self.state = .{ .hash = .{} };
            },
            .hash => |*state| {
                if (state.index == self.keys.len) {
                    self.state = .{ .keys = .init(self.allocator, self.keys) };
                    continue;
                }
                if (state.cursor == null)
                    state.cursor = try .init(self.allocator, self.keys[state.index]);
                switch (try state.cursor.?.advance(work)) {
                    .pending => return .pending,
                    .complete => |computed| {
                        state.cursor.?.deinit();
                        state.cursor = null;
                        self.hashes[state.index] = @bitCast(computed);
                        if (self.table) |table| {
                            self.state = .{ .duplicate_index = .{
                                .index = state.index,
                                .bucket = @intCast(computed & (table.len - 1)),
                            } };
                        } else if (self.check_duplicates and state.index != 0) {
                            self.state = .{ .duplicate_linear = .{ .index = state.index } };
                        } else {
                            state.index += 1;
                        }
                    },
                }
            },
            .duplicate_linear => |*state| {
                while (state.candidate != state.index) {
                    if (self.hashes[state.candidate] != self.hashes[state.index]) {
                        if (!work.spend()) return .pending;
                        state.candidate += 1;
                        continue;
                    }
                    if (state.cursor == null) state.cursor = try .init(
                        self.allocator,
                        self.keys[state.candidate],
                        self.keys[state.index],
                    );
                    switch (try state.cursor.?.advance(work)) {
                        .pending => return .pending,
                        .complete => |matches| {
                            state.cursor.?.deinit();
                            state.cursor = null;
                            if (matches) return .duplicate_key;
                            state.candidate += 1;
                        },
                    }
                }
                self.state = .{ .hash = .{ .index = state.index + 1 } };
            },
            .duplicate_index => |*state| {
                const table = self.table.?;
                while (true) {
                    const encoded = table[state.bucket];
                    if (encoded == empty_index) {
                        table[state.bucket] = @intCast(state.index + 1);
                        self.state = .{ .hash = .{ .index = state.index + 1 } };
                        break;
                    }
                    const candidate = encoded - 1;
                    if (!self.check_duplicates or self.hashes[candidate] != self.hashes[state.index]) {
                        if (!work.spend()) return .pending;
                        state.bucket = (state.bucket + 1) & (table.len - 1);
                        continue;
                    }
                    if (state.cursor == null) state.cursor = try .init(
                        self.allocator,
                        self.keys[candidate],
                        self.keys[state.index],
                    );
                    switch (try state.cursor.?.advance(work)) {
                        .pending => return .pending,
                        .complete => |matches| {
                            state.cursor.?.deinit();
                            state.cursor = null;
                            if (matches) return .duplicate_key;
                            state.bucket = (state.bucket + 1) & (table.len - 1);
                        },
                    }
                }
            },
            .keys => |*materializer| switch (try materializer.advance(work)) {
                .pending => return .pending,
                .complete => |item| {
                    self.state = .{ .vals = .{
                        .keys = item,
                        .materializer = .init(self.allocator, self.vals),
                    } };
                },
            },
            .vals => |*state| switch (try state.materializer.advance(work)) {
                .pending => return .pending,
                .complete => |item| {
                    self.state = .{ .hashes = .{
                        .keys = state.keys,
                        .vals = item,
                        .materializer = .init(self.allocator, self.hashes),
                    } };
                },
            },
            .hashes => |*state| switch (try state.materializer.advance(work)) {
                .pending => return .pending,
                .complete => |item| {
                    self.state = .{ .finish = .{
                        .keys = state.keys,
                        .vals = state.vals,
                        .hashes = item,
                    } };
                    continue;
                },
            },
            .finish => |state| {
                var builder = try heap.DictBuilder.init(self.allocator, self.keys.len);
                const header = builder.finish(.{
                    .keys = state.keys.list,
                    .vals = state.vals.list,
                    .hashes = state.hashes.list,
                }, self.table);
                self.table = null;
                self.state = .complete;
                return .{ .complete = .{ .dict = header } };
            },
            .complete => unreachable,
        };
    }
};

fn allocateIndex(allocator: std.mem.Allocator, count: usize) error{OutOfMemory}!?[]u32 {
    if (count < index_threshold) return null;
    var table_len: usize = 32;
    const minimum = std.math.mul(usize, count, 2) catch return error.OutOfMemory;
    while (table_len < minimum)
        table_len = std.math.mul(usize, table_len, 2) catch return error.OutOfMemory;
    return try allocator.alloc(u32, table_len);
}

pub const FindProgress = poll.Progress(?Value);

/// The cursor that performs every structural key lookup, for both indexed and
/// small dictionaries.
pub const FindCursor = struct {
    allocator: std.mem.Allocator,
    header: *DictHandle,
    key: Value,
    key_hash: ?u64 = null,
    hash_cursor: ?equal.HashCursor = null,
    match_cursor: ?equal.MatchCursor = null,
    candidate: usize = 0,
    bucket: ?usize = null,
    buckets_checked: usize = 0,

    pub fn init(allocator: std.mem.Allocator, dictionary: Value, key: Value) error{NotADict}!FindCursor {
        return initHeader(allocator, try dictHeader(dictionary), key);
    }
    pub fn initHeader(allocator: std.mem.Allocator, header: *DictHandle, key: Value) FindCursor {
        return .{ .allocator = allocator, .header = header, .key = key };
    }
    pub fn deinit(self: *FindCursor) void {
        if (self.hash_cursor) |*cursor| cursor.deinit();
        if (self.match_cursor) |*cursor| cursor.deinit();
        self.* = undefined;
    }
    pub fn foundIndex(self: *const FindCursor) ?usize {
        return if (self.candidate < @as(usize, @intCast(self.header.length()))) self.candidate else null;
    }
    pub fn advance(self: *FindCursor, work: *poll.WorkBudget) error{OutOfMemory}!FindProgress {
        if (self.key_hash == null) {
            if (equal.scalarHash(self.key)) |computed| {
                self.key_hash = computed;
            } else {
                if (self.hash_cursor == null) self.hash_cursor = try .init(self.allocator, self.key);
                switch (try self.hash_cursor.?.advance(work)) {
                    .pending => return .pending,
                    .complete => |computed| {
                        self.hash_cursor.?.deinit();
                        self.hash_cursor = null;
                        self.key_hash = computed;
                    },
                }
            }
        }
        const count: usize = @intCast(self.header.length());
        const table = heap.dictStorageConst(self.header).index();
        if (table == null) return self.advanceLinear(count, work);
        if (self.bucket == null) self.bucket = @intCast(self.key_hash.? & (table.?.len - 1));
        while (self.buckets_checked != table.?.len) {
            const encoded = table.?[self.bucket.?];
            if (encoded == empty_index) return self.notFound(count);
            self.candidate = encoded - 1;
            if (self.match_cursor == null and !work.spend()) return .pending;
            if (hashAt(self.header, self.candidate) == self.key_hash.?) {
                const matches = try self.matchCandidate(work) orelse return .pending;
                if (matches) return .{ .complete = valueAt(self.header, self.candidate) };
            }
            self.bucket = (self.bucket.? + 1) & (table.?.len - 1);
            self.buckets_checked += 1;
        }
        return self.notFound(count);
    }
    fn advanceLinear(self: *FindCursor, count: usize, work: *poll.WorkBudget) error{OutOfMemory}!FindProgress {
        while (self.candidate != count) {
            if (self.match_cursor == null and !work.spend()) return .pending;
            if (hashAt(self.header, self.candidate) == self.key_hash.?) {
                const matches = try self.matchCandidate(work) orelse return .pending;
                if (matches) return .{ .complete = valueAt(self.header, self.candidate) };
            }
            self.candidate += 1;
        }
        return .{ .complete = null };
    }
    /// Compares the current candidate's key with the lookup key. The function
    /// returns null when a structural comparison spent the budget before it
    /// finished, and a boolean when a scalar or structural comparison
    /// completed.
    fn matchCandidate(self: *FindCursor, work: *poll.WorkBudget) error{OutOfMemory}!?bool {
        if (equal.matchWithoutStructure(keyAt(self.header, self.candidate), self.key)) |matches|
            return matches;
        if (self.match_cursor == null) self.match_cursor = try .init(
            self.allocator,
            keyAt(self.header, self.candidate),
            self.key,
        );
        return switch (try self.match_cursor.?.advance(work)) {
            .pending => null,
            .complete => |matches| result: {
                self.match_cursor.?.deinit();
                self.match_cursor = null;
                break :result matches;
            },
        };
    }
    fn notFound(self: *FindCursor, count: usize) FindProgress {
        self.candidate = count;
        return .{ .complete = null };
    }
};

/// Constructs a dictionary in one call, without yielding. The caller must
/// guarantee that the keys are distinct and must bound the number of pairs.
pub fn fromUniquePairs(
    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    pairs: []const Pair,
) error{OutOfMemory}!Value {
    var materializer = try Materializer.init(allocator, pairs, false);
    var completed = false;
    defer if (!completed) materializer.retire(releases);
    var work = poll.unbounded();
    while (true) switch (try materializer.advance(&work)) {
        .pending => {},
        .duplicate_key => unreachable,
        .complete => |dictionary| {
            materializer.deinit();
            completed = true;
            return dictionary;
        },
    };
}

/// Helpers that construct a dictionary or look up a key in one call, without
/// yielding. They drive a cursor to completion in one call, so they exist only
/// in test builds. Production code drives `Materializer` or `FindCursor`
/// against its owner's work budget.
pub const testing = if (@import("builtin").is_test) struct {
    pub fn fromPairs(
        allocator: std.mem.Allocator,
        releases: *heap.ReleaseDomain,
        pairs: []const Pair,
    ) error{ OutOfMemory, DuplicateKey }!Value {
        var materializer = try Materializer.init(allocator, pairs, true);
        var completed = false;
        defer if (!completed) materializer.retire(releases);
        var work = poll.testing.budget(std.math.maxInt(usize));
        while (true) switch (try materializer.advance(&work)) {
            .pending => {},
            .duplicate_key => return error.DuplicateKey,
            .complete => |dictionary| {
                materializer.deinit();
                completed = true;
                return dictionary;
            },
        };
    }

    /// Returns the value stored under `key`, or null when the key is absent.
    /// The value is borrowed, because the dictionary continues to own its heap
    /// children.
    pub fn get(
        allocator: std.mem.Allocator,
        dictionary: Value,
        key: Value,
    ) error{ OutOfMemory, NotADict }!?Value {
        const header = try dictHeader(dictionary);
        var cursor = FindCursor.initHeader(allocator, header, key);
        defer cursor.deinit();
        _ = try poll.testing.driveInSlices(?Value, &cursor, std.math.maxInt(usize));
        const found = cursor.foundIndex() orelse return null;
        return valueAt(header, found);
    }

    /// Returns the value stored under the symbol `key`. This is `get` for call
    /// sites that have already checked that `dictionary` is a dictionary.
    pub fn symbolField(
        allocator: std.mem.Allocator,
        dictionary: Value,
        key: u32,
    ) error{OutOfMemory}!?Value {
        return get(allocator, dictionary, .{ .symbol = .{ .name = key } }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotADict => unreachable,
        };
    }
} else struct {};

pub fn keysOf(header: *DictHandle) Value {
    return .{ .list = heap.dictStorageConst(header).payload().keys };
}

pub fn valsOf(header: *DictHandle) Value {
    return .{ .list = heap.dictStorageConst(header).payload().vals };
}

pub fn keyAt(header: *DictHandle, index: usize) Value {
    return list.atUnchecked(.{ .list = heap.dictStorageConst(header).payload().keys }, index);
}

pub fn valueAt(header: *DictHandle, index: usize) Value {
    return list.atUnchecked(.{ .list = heap.dictStorageConst(header).payload().vals }, index);
}

fn dictHeader(dictionary: Value) error{NotADict}!*DictHandle {
    return switch (dictionary) {
        .dict => |header| header,
        .int, .float, .char, .symbol, .list, .task, .port, .address => error.NotADict,
    };
}

pub fn hashAt(header: *DictHandle, index: usize) u64 {
    const hashes = heap.dictStorageConst(header).payload().hashes;
    return @bitCast(heap.i64s(hashes)[index]);
}

fn constructionFailureProbe(allocator: std.mem.Allocator) !void {
    var cleanup = heap.testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    const releases = cleanup.domain();
    const dictionary = try testing.fromPairs(allocator, releases, &.{
        .{ .{ .int = 1 }, .{ .symbol = .{ .name = 10 } } },
        .{ .{ .float = 2.5 }, .{ .symbol = .{ .name = 20 } } },
    });
    cleanup.releaseValue(dictionary);

    var pairs: [index_threshold]Pair = undefined;
    for (&pairs, 0..) |*pair, index| pair.* = .{ .{ .int = @intCast(index) }, .{ .int = @intCast(index * 2) } };
    const indexed = try testing.fromPairs(allocator, releases, &pairs);
    cleanup.releaseValue(indexed);
}

fn lookupFailureProbe(allocator: std.mem.Allocator) !void {
    var cleanup = heap.testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    const releases = cleanup.domain();
    const stored_key = try list.fromValuesGeneric(allocator, &.{ .{ .int = 1 }, .{ .int = 2 } });
    defer cleanup.releaseValue(stored_key);
    const query_key = try list.fromValuesGeneric(allocator, &.{ .{ .int = 1 }, .{ .int = 2 } });
    defer cleanup.releaseValue(query_key);
    const dictionary = try testing.fromPairs(allocator, releases, &.{.{ stored_key, .{ .symbol = .{ .name = 10 } } }});
    defer cleanup.releaseValue(dictionary);
    _ = try testing.get(allocator, dictionary, query_key);
}

test "dict allocation paths are exhaustive and leak-free" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        constructionFailureProbe,
        .{},
    );
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        lookupFailureProbe,
        .{},
    );
}

test "blocking and resumable dictionary APIs share construction and lookup" {
    const allocator = std.testing.allocator;
    var cleanup = heap.testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    const releases = cleanup.domain();

    var pairs: [20]Pair = undefined;
    for (&pairs, 0..) |*pair, index| pair.* = .{
        .{ .int = @intCast(index) },
        .{ .int = @intCast(index * 10) },
    };
    var materializer = try Materializer.init(allocator, &pairs, true);
    var pending: usize = 0;
    const dictionary = while (true) {
        var step: poll.WorkBudget = .init(1);
        switch (try materializer.advance(&step)) {
            .pending => pending += 1,
            .duplicate_key => return error.UnexpectedDuplicateKey,
            .complete => |result| break result,
        }
    };
    materializer.deinit();
    defer cleanup.releaseValue(dictionary);
    try std.testing.expect(pending > pairs.len);

    for (pairs, 0..) |pair, index| {
        try std.testing.expectEqual(pair[0], keyAt(dictionary.dict, index));
        try std.testing.expectEqual(pair[1], (try testing.get(allocator, dictionary, pair[0])).?);
    }
    try std.testing.expect((try testing.get(allocator, dictionary, .{ .int = 99 })) == null);

    const duplicates = [_]Pair{
        .{ .{ .int = 1 }, .{ .int = 10 } },
        .{ .{ .int = 1 }, .{ .int = 20 } },
    };
    try std.testing.expectError(error.DuplicateKey, testing.fromPairs(allocator, releases, &duplicates));
    var duplicate_cursor = try Materializer.init(allocator, &duplicates, true);
    defer duplicate_cursor.retire(releases);
    while (true) {
        var step: poll.WorkBudget = .init(1);
        switch (try duplicate_cursor.advance(&step)) {
            .pending => {},
            .duplicate_key => break,
            .complete => return error.ExpectedDuplicateKey,
        }
    }
}
