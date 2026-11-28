//! The host's environment variables as they were when the Session started.
//! `getenv` reads only this copy, and the copy never changes, so a program
//! reads one fixed environment and no primitive races with a change to the
//! process environment. A child process does not inherit the copy: each
//! process specification supplies its child's complete environment, so an
//! entry reaches a child only through a value that the program read with
//! `getenv`.
const std = @import("std");
const poll = @import("poll.zig");

pub const EnvironmentEntry = struct { name: []const u8, value: []const u8 };

pub const View = struct {
    pub const Entry = EnvironmentEntry;

    entries: []const Entry = &.{},

    /// A resumable lookup of one variable. The host determines the size of
    /// the environment, so the size is not a constant. Therefore the scan
    /// charges the work budget for each entry and returns `pending` when the
    /// budget runs out.
    pub const LookupCursor = struct {
        entries: []const Entry,
        name: []const u8,
        index: usize = 0,

        pub fn advance(self: *LookupCursor, work: *poll.WorkBudget) union(enum) { pending, complete: ?[]const u8 } {
            while (self.index != self.entries.len) {
                if (!work.spend()) return .pending;
                const entry = self.entries[self.index];
                self.index += 1;
                if (std.mem.eql(u8, entry.name, self.name)) return .{ .complete = entry.value };
            }
            return .{ .complete = null };
        }
    };

    pub fn lookupCursor(self: *const View, name: []const u8) LookupCursor {
        return .{ .entries = self.entries, .name = name };
    }
};

/// An owned copy of the host environment. All names and values are stored in
/// one byte block, so `deinit` makes two frees, however large the
/// environment was.
pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    entries: []EnvironmentEntry,
    bytes: ?[]u8,

    pub fn capture(
        allocator: std.mem.Allocator,
        source: []const EnvironmentEntry,
    ) error{ OutOfMemory, InvalidConfig }!Snapshot {
        if (source.len == 0) return .{ .allocator = allocator, .entries = &.{}, .bytes = null };
        var total: usize = 0;
        for (source) |entry| {
            if (!std.process.Environ.Map.validateKeyForPut(entry.name) or
                std.mem.indexOfScalar(u8, entry.value, 0) != null) return error.InvalidConfig;
            total = std.math.add(usize, total, entry.name.len) catch return error.OutOfMemory;
            total = std.math.add(usize, total, entry.value.len) catch return error.OutOfMemory;
        }
        const bytes = try allocator.alloc(u8, total);
        errdefer allocator.free(bytes);
        const entries = try allocator.alloc(EnvironmentEntry, source.len);
        var offset: usize = 0;
        for (source, entries) |entry, *copy| {
            const name_end = offset + entry.name.len;
            @memcpy(bytes[offset..name_end], entry.name);
            const value_end = name_end + entry.value.len;
            @memcpy(bytes[name_end..value_end], entry.value);
            copy.* = .{
                .name = bytes[offset..name_end],
                .value = bytes[name_end..value_end],
            };
            offset = value_end;
        }
        return .{ .allocator = allocator, .entries = entries, .bytes = bytes };
    }
    pub fn view(self: *const Snapshot) View {
        return .{ .entries = self.entries };
    }

    pub fn deinit(self: *Snapshot) void {
        const allocator = self.allocator;
        if (self.bytes) |bytes| allocator.free(bytes);
        if (self.entries.len != 0) allocator.free(self.entries);
        self.* = undefined;
    }
};

fn expectLookup(view: View, name: []const u8, expected: ?[]const u8) !void {
    var cursor = view.lookupCursor(name);
    while (true) switch (poll.testing.advanceWithin(&cursor, 1)) {
        .pending => {},
        .complete => |actual| {
            if (expected) |text| {
                try std.testing.expectEqualStrings(text, actual orelse return error.MissingEntry);
            } else try std.testing.expect(actual == null);
            return;
        },
    };
}

fn captureProbe(allocator: std.mem.Allocator) !void {
    var name = "NAME".*;
    var value = "first".*;
    var snapshot = try Snapshot.capture(allocator, &.{
        .{ .name = &name, .value = &value },
        .{ .name = "NAME", .value = "second" },
        .{ .name = "EMPTY", .value = "" },
    });
    defer snapshot.deinit();
    name[0] = 'X';
    value[0] = 'X';
    try expectLookup(snapshot.view(), "NAME", "first");
    try expectLookup(snapshot.view(), "EMPTY", "");
    try expectLookup(snapshot.view(), "ABSENT", null);
}

test "snapshot capture owns inputs and preserves lookup through allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, captureProbe, .{});
}

test "snapshot accepts an empty environment and rejects invalid entries" {
    var empty = try Snapshot.capture(std.testing.allocator, &.{});
    defer empty.deinit();
    try expectLookup(empty.view(), "ABSENT", null);
    for ([_]EnvironmentEntry{
        .{ .name = "", .value = "value" },
        .{ .name = "A=B", .value = "value" },
        .{ .name = "A\x00B", .value = "value" },
        .{ .name = "A", .value = "val\x00ue" },
    }) |entry| try std.testing.expectError(error.InvalidConfig, Snapshot.capture(std.testing.allocator, &.{entry}));
}
