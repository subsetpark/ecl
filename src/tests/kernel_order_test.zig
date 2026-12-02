//! Executable proofs for stable ordering, distinct, and group.
const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const list = @import("../list.zig");
const heap = @import("../heap.zig");
const session = @import("../session.zig");
const helper = @import("kernel_test_support.zig");

test "order: composite grouping and indexed lookup preserve whole keys and order" {
    try helper.expectStack(
        "[[1 2 1 1.0] [\"a\" \"b\" \"a\" \"a\"]] group-columns dict.pairs " ++
            "[[] []] group-columns " ++
            "{\"a\" 7 [1 2] 8} [\"a\" [1 2] \"missing\" \"a\"] 9 dict.at-or " ++
            "[1 1.0 2 1] group dict.vals",
        "(((1 \"a\") [0 2 3]) ((2 \"b\") [1])) {} (7 8 9 7) ([0 1 3] [2])",
    );
    try helper.expectErrors(&.{
        .{ .name = "no columns", .source = "[] group-columns", .kind = "shape", .word = "group-columns" },
        .{ .name = "ragged columns", .source = "[[1] []] group-columns", .kind = "shape", .word = "group-columns" },
        .{ .name = "scalar column", .source = "[1] group-columns", .kind = "type", .word = "group-columns" },
    });
}

test "order: grouped reductions compose from nested selectors" {
    try helper.expectStack(
        "[10 20 30] [[2 0 2] []] at (sum) each " ++
            "[\"a\" [1]] [[1 0 1] []] at (len) each " ++
            "[4 2.5 9] [[0 1] [2]] at ((min) fold1) each " ++
            "[1e16 -1e16 1.0] [[0 1 2] [0 2 1]] at (sum) each",
        "[70 0] [3 0] (2.5 9) [1.0 0.0]",
    );
    try helper.expectErrors(&.{
        .{ .name = "negative index", .source = "[1] [[-1]] at", .kind = "domain", .word = "at" },
        .{ .name = "out of range", .source = "[1] [[0] [1]] at", .kind = "domain", .word = "at" },
        .{ .name = "empty min", .source = "[] [[]] at ((min) fold1) each", .kind = "domain", .word = "fold1" },
        .{ .name = "sum overflow", .source = "[9223372036854775807 1] [[0 1]] at (sum) each", .kind = "overflow", .word = "sum" },
    });
}

test "order: cmp and grade share exact whole-value ordering" {
    try helper.expectStack(
        "1 1 cmp 1 2 cmp 2 1 cmp " ++
            "9223372036854775807 -9223372036854775808 cmp " ++
            "9007199254740993 9007199254740992.0 cmp " ++
            "\"apple\" \"apricot\" cmp \"a\" \"aa\" cmp [\"b\" \"a\"] grade",
        "0 -1 1 1 1 -1 -1 [1 0]",
    );
    try helper.expectErrors(&.{
        .{ .name = "symbols are unordered", .source = "`a `b cmp", .kind = "type", .word = "cmp" },
        .{ .name = "cross-domain values are unordered", .source = "1 \"x\" cmp", .kind = "type", .word = "cmp" },
        .{ .name = "dicts are unordered", .source = "{} {} cmp", .kind = "type", .word = "cmp" },
    });
}

test "order: cmp orders lists lexicographically at any depth" {
    try helper.expectStack(
        "[1 2] [1 3] cmp [1 3] [1 2] cmp [1] [1 0] cmp [1 0] [1] cmp [] [] cmp " ++
            "[] \"a\" cmp [1.5] [1] cmp " ++
            "[[1] [2]] [[1] [3]] cmp [[[[]]]] [[[[1]]]] cmp [\"b\" 1] [\"a\" 2] cmp " ++
            "[[1 [2 3]]] [[1 [2 3]]] cmp",
        "-1 1 -1 1 0 -1 1 -1 -1 1 0",
    );
    try helper.expectErrors(&.{
        .{ .name = "list against a number", .source = "[1] 1 cmp", .kind = "type", .word = "cmp" },
        .{ .name = "string against numbers", .source = "\"abc\" [97 98] cmp", .kind = "type", .word = "cmp" },
        .{ .name = "unordered elements in the shared prefix", .source = "[1 a] [1 a] cmp", .kind = "type", .word = "cmp" },
        .{ .name = "unordered nested elements", .source = "[[1 a]] [[1 b]] cmp", .kind = "type", .word = "cmp" },
    });
}

test "order: cmp leaves elements after the first difference unvisited" {
    try helper.expectStack("[1 a] [2 b] cmp [[0 a]] [[1 {}]] cmp", "-1 -1");
}

test "order: grade orders lists by cmp" {
    try helper.expectStack(
        "[[1 2] [1 1] [0 9 9] [1]] grade " ++
            "[[\"b\" 1] [\"a\" 2] [\"a\" 1]] dup grade at " ++
            "[[2 1] [1 2] [2 1]] grade " ++
            "[[1 x]] grade",
        "[2 3 1 0] ((\"a\" 1) (\"a\" 2) (\"b\" 1)) [1 0 2] [0]",
    );
    try helper.expectErrors(&.{
        .{
            .name = "a list among numbers",
            .source = "[[1 2] 3] grade",
            .kind = "type",
            .word = "grade",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
        .{
            .name = "an unordered pair found only by the sort",
            .source = "[[1] [1 \"a\"] [1 2]] grade",
            .kind = "type",
            .word = "grade",
            .data = &.{.{ .name = "index", .expected = .{ .int = 2 } }},
        },
        .{
            .name = "an unordered value",
            .source = "[{}] grade",
            .kind = "type",
            .word = "grade",
            .data = &.{.{ .name = "index", .expected = .{ .int = 0 } }},
        },
    });
}

test "order: cmp compares strings across char storage widths" {
    try helper.expectStack(
        "\"a\" \"λ\" cmp \"λ\" \"a\" cmp \"λ\" \"🙂\" cmp \"🙂\" \"λ\" cmp " ++
            "\"aλ\" \"aλ\" cmp",
        "-1 1 -1 1 0",
    );
}

test "order: grade is stable" {
    try helper.expectStack("[2 1 2 1] grade", "[1 3 0 2]");
}

test "order: grade-down reverses the order and keeps equal elements stable" {
    // The cases cover each typed leaf (bytes, ints, floats, chars) and the
    // generic driver (lists). Equal elements, including both zeros, keep their
    // original order.
    try helper.expectStack(
        "[2 1 2 1] grade-down [300 -5 300 7] grade-down [0.0 1.5 -0.0 -inf] grade-down " ++
            "\"bab\" grade-down [[1 2] [1] [1 2]] grade-down [3 1 2] dup grade-down at",
        "[0 2 1 3] [0 2 3 1] [1 0 2 3] [0 2 1] [0 2 1] [3 2 1]",
    );
    try helper.expectErrors(&.{
        .{ .name = "a scalar", .source = "1 grade-down", .kind = "type", .word = "grade-down" },
        .{
            .name = "an unordered pair",
            .source = "[[1] [1 \"a\"] [1 2]] grade-down",
            .kind = "type",
            .word = "grade-down",
            .data = &.{.{ .name = "index", .expected = .{ .int = 2 } }},
        },
    });
}

test "order: grade-down sorts runs longer than one insertion-sorted run" {
    const allocator = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(allocator);
    try source.append(allocator, '[');
    for (0..64) |index| {
        if (index != 0) try source.append(allocator, ' ');
        try appendNumber(&source, allocator, @intCast(index % 4));
    }
    try source.appendSlice(allocator, "] grade-down");
    try expected.append(allocator, '[');
    for (0..4) |bucket| for (0..16) |offset| {
        if (bucket != 0 or offset != 0) try expected.append(allocator, ' ');
        try appendNumber(&expected, allocator, @intCast(3 - bucket + offset * 4));
    };
    try expected.append(allocator, ']');
    try helper.expectStack(source.items, expected.items);
}

test "order: a dict's entry order is part of its value" {
    // Matching compares entries in order, and so does the key identity of a
    // dictionary used as a key, which depends on hashing.
    try helper.expectStack(
        "{a 1 b 2} {b 2 a 1} match? {a 1 b 2} {a 1.0 b 2} match? " ++
            "{{a 1 b 2} x} {b 2 a 1} has? {{a 1 b 2} x} {a 1.0 b 2} has? " ++
            "[{a 1 b 2}] [{b 2 a 1}] in?",
        "0 1 0 1 [0]",
    );
}

test "order: dict operations keep the order of the entries they retain" {
    // `put` replaces in place and appends a new key. A merge keeps the left
    // entries, then appends the right operand's new keys in their order.
    try helper.expectStack(
        "{b 1 a 2} `b 9 put {b 1 a 2} `c 9 put {b 1 a 2} {c 3 b 4} dict.merge " ++
            "{b 1 a 2} {c 3 b 4} + {c 1 b 2 a 3} `b del {c 1 b 2 a 3} [a c] dict.take",
        "{b 9 a 2} {b 1 a 2 c 9} {b 4 a 2 c 3} {b 5 a 2 c 3} {c 1 a 3} {a 3 c 1}",
    );
}

test "order: dict.take returns entries in the order of its key list" {
    // A graded key list reorders a dict the way a graded index list reorders
    // a list through `at`. A repeated key keeps its first position, and a key
    // absent from the dict is skipped.
    try helper.expectStack(
        "{a 3 b 1 c 2} dup grade dict.take {a 3 b 1 c 2} dup grade-down dict.take " ++
            "{a 1 b 2} [b a b] dict.take {a 1 b 2} [c b] dict.take {} [a] dict.take " ++
            "{a 1 b 2 c 3} [c] dict.del",
        "{b 1 c 2 a 3} {a 3 c 2 b 1} {b 2 a 1} {b 2} {} {a 1 b 2}",
    );
}

test "order: grading a dict returns its keys ordered by their values" {
    // Keys whose values are equal keep their entry order, which for `group`
    // is the order of first occurrence.
    try helper.expectStack(
        "{a 3 b 1 c 2} grade {a 3 b 1 c 2} grade-down " ++
            "\"cabacadcbe\" group (len) each grade-down " ++
            "\"cabacadcbe\" group (len) each grade " ++
            "{[1 2] \"b\" x \"a\"} grade {} grade-down",
        "(`b `c `a) (`a `c `b) \"cabde\" \"debca\" (`x [1 2]) ()",
    );
    try helper.expectError(.{
        .name = "values that cmp cannot order",
        .source = "{a 1 b \"x\"} grade",
        .kind = "type",
        .word = "grade",
        .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
    });
}

fn appendNumber(buffer: *std.ArrayList(u8), allocator: std.mem.Allocator, number: i64) !void {
    const rendered = try std.fmt.allocPrint(allocator, "{d}", .{number});
    defer allocator.free(rendered);
    try buffer.appendSlice(allocator, rendered);
}

fn appendDescendingExpectation(
    buffer: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    count: usize,
) !void {
    try buffer.append(allocator, '[');
    var index = count;
    while (index > 0) {
        index -= 1;
        if (index + 1 < count) try buffer.append(allocator, ' ');
        try appendNumber(buffer, allocator, @intCast(index));
    }
    try buffer.append(allocator, ']');
}

test "order: grade handles large numeric char and generic inputs" {
    const allocator = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(allocator);

    try source.append(allocator, '[');
    for (0..64) |index| {
        if (index != 0) try source.append(allocator, ' ');
        try appendNumber(&source, allocator, @intCast(index % 4));
    }
    try source.appendSlice(allocator, "] grade");
    try expected.append(allocator, '[');
    for (0..4) |bucket| for (0..16) |offset| {
        if (bucket != 0 or offset != 0) try expected.append(allocator, ' ');
        try appendNumber(&expected, allocator, @intCast(bucket + offset * 4));
    };
    try expected.append(allocator, ']');
    try helper.expectStack(source.items, expected.items);

    source.clearRetainingCapacity();
    expected.clearRetainingCapacity();
    try source.append(allocator, '[');
    for (0..40) |index| {
        if (index != 0) try source.append(allocator, ' ');
        try appendNumber(&source, allocator, @as(i64, @intCast(40 - index)) * 10_000 - 200_000);
    }
    try source.appendSlice(allocator, "] grade");
    try appendDescendingExpectation(&expected, allocator, 40);
    try helper.expectStack(source.items, expected.items);

    source.clearRetainingCapacity();
    try source.append(allocator, '[');
    for (0..40) |index| {
        if (index != 0) try source.append(allocator, ' ');
        try appendNumber(&source, allocator, @intCast(40 - index));
        try source.appendSlice(allocator, ".5");
    }
    try source.appendSlice(allocator, "] grade");
    try helper.expectStack(source.items, expected.items);

    source.clearRetainingCapacity();
    expected.clearRetainingCapacity();
    try source.appendSlice(allocator, "[-0.0 0.0");
    for (1..37) |number| {
        try source.append(allocator, ' ');
        try appendNumber(&source, allocator, @intCast(number));
        try source.appendSlice(allocator, ".0");
    }
    try source.appendSlice(allocator, " -inf inf] grade");
    try expected.appendSlice(allocator, "[38 0 1");
    for (2..38) |index| {
        try expected.append(allocator, ' ');
        try appendNumber(&expected, allocator, @intCast(index));
    }
    try expected.appendSlice(allocator, " 39]");
    try helper.expectStack(source.items, expected.items);

    source.clearRetainingCapacity();
    expected.clearRetainingCapacity();
    try source.append(allocator, '"');
    for (0..40) |index| try source.appendSlice(allocator, if (index % 2 == 0) "Ā" else "ā");
    try source.appendSlice(allocator, "\" grade");
    try expected.append(allocator, '[');
    for (0..2) |parity| for (0..20) |offset| {
        if (parity != 0 or offset != 0) try expected.append(allocator, ' ');
        try appendNumber(&expected, allocator, @intCast(parity + offset * 2));
    };
    try expected.append(allocator, ']');
    try helper.expectStack(source.items, expected.items);

    source.clearRetainingCapacity();
    expected.clearRetainingCapacity();
    try source.append(allocator, '[');
    for (0..34) |index| {
        if (index != 0) try source.append(allocator, ' ');
        try appendNumber(&source, allocator, @intCast(34 - index));
        if (index == 0) try source.appendSlice(allocator, ".0");
    }
    try source.appendSlice(allocator, "] grade");
    try appendDescendingExpectation(&expected, allocator, 34);
    try helper.expectStack(source.items, expected.items);
}

test "order: distinct keeps first values across hash collisions" {
    try helper.expectStack(
        "[9007199254740993 9007199254740992.0 9007199254740993] distinct",
        "(9007199254740993 9007199254740992.0)",
    );
}

test "order: group maps first-seen keys to stable index leaves" {
    try helper.expectStack("[1 2 1 3] group [3 1 3 2] group dict.keys", "{1 [0 2] 2 [1] 3 [3]} [3 1 2]");
}

test "order: distinct charges nested structural hash and equality work" {
    const allocator = std.testing.allocator;
    var cleanup = heap.testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();

    const integers = try allocator.alloc(i64, 70_000);
    defer allocator.free(integers);
    for (integers, 0..) |*integer, index| integer.* = @intCast(index);

    const left = try list.testing.fromI64Slice(allocator, integers);
    defer cleanup.releaseValue(left);
    const right = try list.testing.fromI64Slice(allocator, integers);
    defer cleanup.releaseValue(right);
    const outer = try list.fromValuesGeneric(allocator, &.{ left, right });
    var outer_owned = true;
    defer if (outer_owned) cleanup.releaseValue(outer);
    try runtime.pushOwned(outer);
    outer_owned = false;

    try std.testing.expect((try runtime.runUnit("<test>", "distinct pop")) == .ok);
    try std.testing.expect(runtime.lastPolls() >= 2);
}

test "order: dup grade at sorts as the unfused words do" {
    // The same words run both fused and unfused. A quotation is not the word
    // `at`, so `(at) apply` does not match the idiom. It runs the ordinary
    // `at`, which gathers by the permutation that `grade` returned.
    try helper.expectStack(
        "[3 1 2] dup grade at [] dup grade at [\"b\" \"a\"] dup grade at [0.1 -0.0 0.2] dup grade at " ++
            "[3 1 2] dup grade (at) apply [0.1 -0.0 0.2] dup grade (at) apply " ++
            "[2 1 2 1] dup grade at [2 1 2 1] dup grade (at) apply",
        "[1 2 3] () (\"a\" \"b\") [-0.0 0.1 0.2] [1 2 3] [-0.0 0.1 0.2] [1 1 2 2] [1 1 2 2]",
    );
    // Two lists that are equal but are not the same value: one gathers by the
    // grade of the other.
    try helper.expectStack("[3 1 2] [3 1 2] grade at [9 8 7] [3 1 2] grade at", "[1 2 3] [8 7 9]");
    try helper.expectError(.{
        .name = "dup grade at reports grade for incomparable elements",
        .source = "[1 \"x\"] dup grade at",
        .kind = "type",
        .word = "grade",
        .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
    });
}
