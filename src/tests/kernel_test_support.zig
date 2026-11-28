//! Shared behavioral test helpers for the kernel families.
//!
//! Every case here builds and tears down a whole session, so these helpers
//! run on the traceless `test_heap.SessionHeap`. A leak still fails the test,
//! but the failure reports no allocation site. This is safe only because these
//! helpers pass nothing but source strings to the session. A helper that gave
//! the session a value built by the host (through `define` or `pushOwned`)
//! would free that value with a different allocator than the one that
//! allocated it. Put such a test in `definition_test` or `module_test`, which
//! use `std.testing.allocator`. `test_heap.zig` states the full policy and
//! which suite each kind of memory assertion belongs in.
const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const value = @import("../value.zig");
const session = @import("../session.zig");
const list = @import("../list.zig");
const dict = @import("../dict.zig");
const intern = @import("../intern.zig");
const printer = @import("../print.zig");
const test_heap = @import("test_heap.zig");

/// Strings and comparisons use the tracing allocator, because they allocate
/// little and an allocation site is useful when one leaks. Only the per-case
/// session, which runs the whole prelude bootstrap again, uses the traceless
/// heap.
const allocator = std.testing.allocator;

pub const StackCase = struct {
    name: []const u8,
    source: []const u8,
    expected: []const u8,
};

pub const ExpectedValue = union(enum) {
    int: i64,
    symbol: []const u8,
    string: []const u8,
};

pub const DataField = struct {
    name: []const u8,
    expected: ExpectedValue,
};

pub const ErrorCase = struct {
    name: []const u8,
    source: []const u8,
    kind: []const u8,
    word: ?[]const u8 = null,
    data: []const DataField = &.{},
    message: ?[]const u8 = null,
    message_contains: ?[]const u8 = null,
};

pub fn expectStack(source: []const u8, expected: []const u8) !void {
    return expectStackCase(.{ .name = source, .source = source, .expected = expected });
}

pub fn expectStacks(cases: []const StackCase) !void {
    for (cases) |case| expectStackCase(case) catch |err| {
        std.log.err("stack case `{s}` failed; source: {s}", .{ case.name, case.source });
        return err;
    };
}

pub fn expectError(case: ErrorCase) !void {
    return expectErrorCase(case);
}

pub fn expectErrors(cases: []const ErrorCase) !void {
    for (cases) |case| expectErrorCase(case) catch |err| {
        std.log.err("language-error case `{s}` failed; source: {s}", .{ case.name, case.source });
        return err;
    };
}

pub fn expectLanguageError(failure: value.Value, expected: ErrorCase) !void {
    if (failure != .dict) {
        const rendered = try printer.toOwnedString(allocator, failure);
        defer allocator.free(rendered);
        std.log.err("expected a language-error dict, got: {s}", .{rendered});
        return error.TestUnexpectedResult;
    }

    try expectSymbolField(failure, "kind", expected.kind);
    if (expected.word) |word| try expectSymbolField(failure, "word", word);

    const data = try requiredField(failure, "data");
    if (data != .dict) {
        std.log.err("language-error field `data` is not a dict", .{});
        return error.TestUnexpectedResult;
    }
    for (expected.data) |field| {
        const actual = try requiredField(data, field.name);
        try expectValue(actual, field.expected);
    }

    if (expected.message != null or expected.message_contains != null) {
        const message = try requiredField(failure, "msg");
        const bytes = try stringBytes(message);
        defer allocator.free(bytes);
        if (expected.message) |exact| try std.testing.expectEqualStrings(exact, bytes);
        if (expected.message_contains) |fragment| {
            try std.testing.expect(std.mem.indexOf(u8, bytes, fragment) != null);
        }
    }
}

fn expectStackCase(case: StackCase) !void {
    var heap: test_heap.SessionHeap = .init;
    defer test_heap.retire(&heap);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(heap.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    switch (try runtime.runUnit("<kernel-test>", case.source)) {
        .ok => {},
        .incomplete => return error.TestUnexpectedResult,
        .err => |failure| {
            defer runtime.release(failure);
            const rendered = try printer.toOwnedString(allocator, failure);
            defer allocator.free(rendered);
            std.log.err("unexpected language error: {s}", .{rendered});
            return error.TestUnexpectedResult;
        },
    }
    var display = try runtime.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings(case.expected, display.bytes());
}

fn expectErrorCase(case: ErrorCase) !void {
    var heap: test_heap.SessionHeap = .init;
    defer test_heap.retire(&heap);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(heap.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    const failure = switch (try runtime.runUnit("<kernel-test>", case.source)) {
        .ok, .incomplete => return error.TestUnexpectedResult,
        .err => |item| item,
    };
    defer runtime.release(failure);
    try expectLanguageError(failure, case);
}

fn requiredField(dictionary: value.Value, name: []const u8) !value.Value {
    const key = try intern.intern(name);
    return (try dict.testing.symbolField(allocator, dictionary, key)) orelse {
        std.log.err("language-error dict is missing field `{s}`", .{name});
        return error.TestUnexpectedResult;
    };
}

fn expectSymbolField(dictionary: value.Value, name: []const u8, expected: []const u8) !void {
    const actual = try requiredField(dictionary, name);
    if (actual != .symbol) {
        std.log.err("language-error field `{s}` is not a symbol", .{name});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings(expected, intern.get(actual.symbol.name));
}

fn expectValue(actual: value.Value, expected: ExpectedValue) !void {
    switch (expected) {
        .int => |integer| {
            if (actual != .int) return error.TestUnexpectedResult;
            try std.testing.expectEqual(integer, actual.int);
        },
        .symbol => |symbol| {
            if (actual != .symbol) return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(symbol, intern.get(actual.symbol.name));
        },
        .string => |string| {
            const bytes = try stringBytes(actual);
            defer allocator.free(bytes);
            try std.testing.expectEqualStrings(string, bytes);
        },
    }
}

fn stringBytes(item: value.Value) ![]u8 {
    if (!item.isString()) return error.TestUnexpectedResult;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    const length: usize = @intCast(item.list.length());
    for (0..length) |index| {
        const codepoint = list.atUnchecked(item, index).char;
        var encoded: [4]u8 = undefined;
        const encoded_len = std.unicode.utf8Encode(@intCast(codepoint), &encoded) catch
            return error.TestUnexpectedResult;
        try result.appendSlice(allocator, encoded[0..encoded_len]);
    }
    return result.toOwnedSlice(allocator);
}

/// Returns `text` repeated `count` times, computed at compile time. This does
/// the job of the array-repetition operator for literals longer than one byte.
pub inline fn repeated(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    comptime {
        @setEvalBranchQuota(count * 2 + 1000);
        var result: [text.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(result[index * text.len ..][0..text.len], text);
        const final = result;
        return &final;
    }
}

/// One public qualified word per embedded standard module, in `stdlib.names()`
/// registration order, so a loop zipping the two covers every module and a new
/// module fails to compile until it is listed here.
pub const stdlib_exports = [_][]const u8{
    "port.await",
    "port.core.await",
    "task.pending",
    "dict.from-pairs",
    "dict.core.at",
    "error.new",
    "error.core.valid?",
    "result.ok",
    "str.upper",
    "str.core.split",
    "io.print",
    "io.core.print",
    "stream.in",
    "stream.core.in",
    "csv.parse",
    "json.parse",
    "host.cwd",
    "source.declarations",
    "table.table?",
    "http.send",
    "http.server.route",
    "http.request.new",
    "http.response.new",
    "proc.wait",
    "proc.core.process",
    "fs.read-text",
    "net.listen",
    "net.core.listener",
    "path.normalize",
    "gzip.decompress",
    "hash.sha256",
    "tar.read",
    "tar.core.read",
    "clock.now",
    "time.parse",
    "agent.start",
    "rand.float",
    "test.default.run",
};
