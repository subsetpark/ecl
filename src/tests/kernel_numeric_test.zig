//! Executable proofs for numeric dispatch, pervasion, faults, and ownership.
const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const session = @import("../session.zig");
const heap = @import("../heap.zig");
const list = @import("../list.zig");
const helper = @import("kernel_test_support.zig");

test "numeric: scalar leaf and mixed numeric semantics match" {
    try helper.expectStack(
        "[1 2 3] 0.5 + 9007199254740993 9007199254740992.0 = \\a 1 + " ++
            "[0 127 128 255] 1 + [0 1 255] neg [0 255] abs",
        "[1.5 2.5 3.5] 0 98 [1 128 129 256] [0 -1 -255] [0 255]",
    );
    try helper.expectError(.{
        .name = "symbols are not numeric leaves",
        .source = "`not-a-number 1 +",
        .kind = "type",
        .word = "+",
    });
}

test "numeric: empty leaves bypass scalar signature selection" {
    try helper.expectStack("\"\" \"\" + \"\" neg", "() ()");
}

test "numeric: characters are codepoints in arithmetic and comparison" {
    try helper.expectStacks(&.{
        .{
            .name = "leaf pairs across all character widths leave as ints",
            .source = "\"az\" \"λμ\" - \"λμ\" \"🙂🙃\" < \"🙂🙃\" \"az\" max",
            .expected = "[-858 -834] [1 1] [128578 128579]",
        },
        .{
            .name = "character scalars are codepoints too",
            .source = "\\λ \"az\" - \"λμ\" \\🙂 < \"🙂🙃\" \\a min",
            .expected = "[858 833] [1 1] [97 97]",
        },
        .{
            .name = "numeric leaves and scalar broadcasting",
            .source = "\"az\" [1 2] + [1 2] \"az\" + 1 \"λμ\" + \"🙂🙃\" 1 -",
            .expected = "[98 124] [98 124] [956 957] [128577 128578]",
        },
        .{
            .name = "char is the way back to a string",
            .source = "\"λμ\" [1 2] - char \"az\" 1 + char",
            .expected = "\"κκ\" \"b{\"",
        },
    });
}

test "numeric: stored widths compute and fault as ints across blocks" {
    // 300 elements span two 256-element blocks, so each case reads past the
    // first block of a widened operand.
    try helper.expectStacks(&.{
        .{
            .name = "char leaves against int leaves and each other",
            .source = "300 range 1000 + char 300 range + 299 at " ++
                "300 range 65 + char 300 range 1000 + char - 299 at " ++
                "300 range 2 mod 0 = 300 range 70000 + char < 0 swap (+) fold",
            .expected = "1598 -935 300",
        },
        .{
            .name = "a char leaf against a real scalar, and inside a spine",
            .source = "300 range 1000 + char 0.5 * 299 at " ++
                "300 range 1000 + char wrap 300 range wrap + 0 at 299 at",
            .expected = "649.5 1598",
        },
        .{
            .name = "a byte mask over a char leaf may take over the mask",
            .source = "300 range 2 mod 0 = 300 range 2 mod char or 0 swap (+) fold",
            .expected = "300",
        },
        .{
            .name = "row folds and reductions over stored widths",
            .source = "300 range 1000 + char wrap 300 range 70000 + char wrap cat " ++
                "300 range 2 mod 0 = wrap cat (+) fold1 299 at " ++
                "300 range 2 mod 0 = 0 swap (+) fold " ++
                "300 range 1000 + char 0 swap (+) scan 299 at " ++
                "300 range 1000 + char 0.5 swap (+) fold",
            .expected = "71598 150 344850 344850.5",
        },
    });
    try helper.expectErrors(&.{
        .{
            .name = "a char leaf against an int scalar faults in its second block",
            .source = "300 range 1000 + char 9223372036854774552 +",
            .kind = "overflow",
            .word = "+",
            .data = &.{.{ .name = "index", .expected = .{ .int = 256 } }},
        },
        .{
            .name = "a char leaf against an int leaf faults in its second block",
            .source = "300 range 1000 + char 300 range 9223372036854774296 + +",
            .kind = "overflow",
            .word = "+",
            .data = &.{.{ .name = "index", .expected = .{ .int = 256 } }},
        },
        .{
            .name = "a byte mask taken over reports the stored operand's fault",
            .source = "300 range 2 mod 0 = 300 range 2 mod 300 range 256 = 2 * + char and",
            .kind = "type",
            .word = "and",
            .data = &.{.{ .name = "index", .expected = .{ .int = 256 } }},
        },
        .{
            .name = "a row fold over a char row faults in its second block",
            .source = "300 range 9223372036854774296 + wrap 300 range 1000 + char wrap cat " ++
                "300 range wrap cat (+) fold1",
            .kind = "overflow",
            .word = "+",
            .data = &.{.{ .name = "index", .expected = .{ .int = 256 } }},
        },
    });
}

test "numeric: integer division floors and mod takes the divisor's sign" {
    try helper.expectStacks(&.{
        .{
            .name = "scalar operands of every sign",
            .source = "-7 2 div 7 -2 div -7 -2 div 7 2 div -7 2 mod 7 -2 mod -7 -2 mod 7 2 mod",
            .expected = "-4 -4 3 3 1 -1 -1 1",
        },
        .{
            .name = "elementwise operands of every sign",
            .source = "[-7 7 -7 7] [2 -2 -2 2] div [-7 7 -7 7] [2 -2 -2 2] mod",
            .expected = "[-4 -4 3 3] [1 -1 -1 1]",
        },
        .{
            .name = "a wide array over a scalar divisor",
            .source = "24 range 12 - 5 div 24 range 12 - -5 mod",
            .expected = "[-3 -3 -2 -2 -2 -2 -2 -1 -1 -1 -1 -1 0 0 0 0 0 1 1 1 1 1 2 2] " ++
                "[-2 -1 0 -4 -3 -2 -1 0 -4 -3 -2 -1 0 -4 -3 -2 -1 0 -4 -3 -2 -1 0 -4]",
        },
    });
}

test "numeric: transcendental non-finite edges" {
    try helper.expectStacks(&.{
        .{
            .name = "transcendental identities",
            .source = "0 exp 1 log 0 sin 0 cos 0 0 atan2",
            .expected = "1.0 0.0 0.0 1.0 0.0",
        },
        .{
            .name = "accepted nonfinite operands",
            .source = "inf log -inf exp",
            .expected = "inf 0.0",
        },
        .{
            .name = "finite operands reach infinity at poles and on overflow",
            .source = "0 log 1000 exp 0 -1 pow 1e308 10 *",
            .expected = "-inf inf inf inf",
        },
        .{
            .name = "float division by either zero is a signed infinity",
            .source = "1 0 / 1 -0.0 / -1 0 /",
            .expected = "inf -inf -inf",
        },
        .{
            .name = "transcendental leaf pervasion",
            .source = "[0 0] exp [0 0] [1 1] atan2",
            .expected = "[1.0 1.0] [0.0 0.0]",
        },
    });
    try helper.expectErrors(&.{
        .{ .name = "log negative is outside the domain", .source = "-1 log", .kind = "domain", .word = "log" },
        .{ .name = "sin infinity is outside the domain", .source = "inf sin", .kind = "domain", .word = "sin" },
        .{ .name = "zero over zero is outside the domain", .source = "0 0 /", .kind = "domain", .word = "/" },
        .{
            .name = "pervasive log reports the failing index",
            .source = "[1 -1] log",
            .kind = "domain",
            .word = "log",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
    });
}

test "numeric: ragged broadcast dict alignment and representation parity" {
    try helper.expectStack("[[1 2] [3]] 10 *", "([10 20] [30])");
    try helper.expectStack("[[1 2] [3 4]] 1 +", "([2 3]\n [4 5])");
    try helper.expectStack("[\"az\" \"λ🙂\"] 1 +", "([98 123]\n [956 128579])");
    try helper.expectStack(
        "{a 1 b 2} {b 10 c 30} + {a 1} [10 20] +",
        "{a 1 b 12 c 30} {a [11 21]}",
    );
    try helper.expectError(.{
        .name = "a fault in a nested typed leaf reports its inner index",
        .source = "[[1 2] [3 9223372036854775807]] 1 +",
        .kind = "overflow",
        .word = "+",
        .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
    });
}

test "numeric: fault blocks report first index before aliased stores" {
    const allocator = std.testing.allocator;
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try std.testing.expect((try runtime.runUnit("<test>", "9223372036854775806")) == .ok);
    const failure = (try runtime.runUnit("<test>", "[1 2] +")).err;
    defer runtime.release(failure);
    try std.testing.expectEqual(@as(usize, 1), runtime.stackItems().len);
    try std.testing.expectEqual(@as(i64, 9223372036854775806), runtime.stackItems()[0].int);
    try helper.expectLanguageError(failure, .{
        .name = "aliased block failure",
        .source = "[1 2] +",
        .kind = "overflow",
        .word = "+",
        .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
    });
    try helper.expectErrors(&.{
        .{
            .name = "first element fails",
            .source = "9223372036854775807 [1] +",
            .kind = "overflow",
            .word = "+",
            .data = &.{.{ .name = "index", .expected = .{ .int = 0 } }},
        },
        .{
            .name = "second fault block reports its first failure",
            .source = "9223372036854775552 300 range +",
            .kind = "overflow",
            .word = "+",
            .data = &.{.{ .name = "index", .expected = .{ .int = 256 } }},
        },
        .{
            .name = "float zero over zero in a second block",
            .source = "300 range 1.0 * 256 - dup /",
            .kind = "domain",
            .word = "/",
            .data = &.{.{ .name = "index", .expected = .{ .int = 256 } }},
        },
        .{
            .name = "an overflow's infinity meets its negation in a later lane",
            .source = "[1.0 1.0e308 2.0] [1.0 10.0 1.0] * dup neg +",
            .kind = "domain",
            .word = "+",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
        .{
            .name = "an infinite operand propagates until it meets its negation",
            .source = "[1.0 inf 2.0] [2.0 1.0 inf] * inf -",
            .kind = "domain",
            .word = "-",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
    });
}

test "numeric: aliased fault replay retains source representation across retags" {
    try helper.expectErrors(&.{
        .{
            .name = "float input reused for integer output",
            .source = "[1.0 1.0e100] floor",
            .kind = "overflow",
            .word = "floor",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
        .{
            .name = "integer input reused for float output",
            .source = "[4 -8] 0.5 pow",
            .kind = "domain",
            .word = "pow",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
        .{
            .name = "unary integer input reused for float output",
            .source = "[1 -1] sqrt",
            .kind = "domain",
            .word = "sqrt",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
    });
}

test "numeric: conform and depth diagnostics are bounded" {
    try helper.expectError(.{
        .name = "nonconforming leading axes",
        .source = "[1 2] [3] +",
        .kind = "conform",
        .word = "+",
        .data = &.{
            .{ .name = "left", .expected = .{ .int = 2 } },
            .{ .name = "right", .expected = .{ .int = 1 } },
        },
    });
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    for (0..257) |_| try source.append(std.testing.allocator, '[');
    try source.append(std.testing.allocator, '1');
    for (0..257) |_| try source.append(std.testing.allocator, ']');
    try source.appendSlice(std.testing.allocator, " 1 +");
    try helper.expectError(.{
        .name = "pervasion depth guard",
        .source = source.items,
        .kind = "domain",
        .word = "+",
        .message_contains = "exceeds 256 levels",
    });
}

test "numeric: long leaves poll at bounded chunks" {
    const allocator = std.testing.allocator;
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try std.testing.expect((try runtime.runUnit("<test>", "70000 range 1 + len")) == .ok);
    try std.testing.expect(runtime.lastPolls() >= 2);
    try std.testing.expectEqual(@as(i64, 70_000), runtime.stackItems()[0].int);
}

test "numeric: result materialization remains cancellable" {
    const allocator = std.testing.allocator;
    var cleanup = heap.testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    const integers = try allocator.alloc(i64, 70_000);
    defer allocator.free(integers);
    for (integers, 0..) |*integer, index| integer.* = @intCast(index);
    const input = try list.testing.fromI64Slice(allocator, integers);
    defer cleanup.releaseValue(input);

    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try runtime.pushBorrowed(input);
    try std.testing.expect((try runtime.runUnit("<test>", "1 + pop")) == .ok);
    // The typed kernel writes its result directly. Therefore the poll comes
    // from the single traversal, which is longer than one kernel quantum.
    try std.testing.expect(runtime.lastPolls() >= 1);
}

test "numeric: short kernel loops share the unit poll budget" {
    const allocator = std.testing.allocator;
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try std.testing.expect((try runtime.runUnit(
        "<test>",
        "40000 range pop 40000 range pop",
    )) == .ok);
    try std.testing.expect(runtime.lastPolls() >= 1);
}

test "kernel: wrapping words are integer arithmetic modulo 2^64" {
    try helper.expectStacks(&.{
        .{
            .name = "wrapping where the checked words overflow",
            .source = "9223372036854775807 1 +% -9223372036854775808 1 -% 4294967295 4294967295 *% 3 4 *%",
            .expected = "-9223372036854775808 9223372036854775807 -8589934591 12",
        },
        .{
            .name = "pervasion, bytes widen, and a modular LCG step",
            .source = "[9223372036854775807 5] [1 2] +% [200] bytes 2 *% " ++
                "1103515245 4198498305 *% 12345 +% 4294967295 band",
            .expected = "[-9223372036854775808 7] [400] 1325825702",
        },
    });
    try helper.expectError(.{
        .name = "wrapping is int-only",
        .source = "1.5 2 +%",
        .kind = "type",
        .word = "+%",
    });
    try helper.expectStack("\\a 1 *% \\a -1 +%", "97 96");
}

test "kernel: bitwise words are pattern words over the integer bit pattern" {
    try helper.expectStacks(&.{
        .{
            .name = "the three total pattern words",
            .source = "12 10 band 12 10 bor 12 10 bxor",
            .expected = "8 14 6",
        },
        .{
            .name = "pattern laws",
            .source = "5 bnot bnot 7 7 bxor 0 bnot -1 bnot",
            .expected = "5 0 -1 0",
        },
        .{
            // Shifts move bits, so `bsl` truncates off the top instead of
            // raising the overflow every arithmetic word raises.
            .name = "shifts move bits rather than scaling",
            .source = "1 4 bsl 9223372036854775807 1 bsl -8 1 bsl",
            .expected = "16 -2 -16",
        },
        .{
            // `bsr` is logical: it fills zeros, so a negative pattern becomes
            // a large positive one rather than staying negative.
            .name = "right shift fills zeros from the top",
            .source = "-1 1 bsr 16 4 bsr 5 0 bsl",
            .expected = "9223372036854775807 1 5",
        },
        .{
            .name = "shifts round-trip inside the pattern width",
            .source = "6 3 bsl 3 bsr",
            .expected = "6",
        },
        .{
            .name = "pervasion and dict alignment come from the shared cursor",
            .source = "[1 2 4] 1 bsl [12 10] bnot {a 6 b 3} 1 band",
            .expected = "[2 4 8] [-13 -11] {a 0 b 1}",
        },
    });
    try helper.expectErrors(&.{
        .{
            .name = "bitwise words are int-only",
            .source = "1.5 1 band",
            .kind = "type",
            .word = "band",
        },
        .{
            .name = "floats are not patterns under pervasion either",
            .source = "[1.5] bnot",
            .kind = "type",
            .word = "bnot",
        },
        .{
            .name = "a shift count above the width is domain",
            .source = "1 64 bsl",
            .kind = "domain",
            .word = "bsl",
        },
        .{
            .name = "a negative shift count is domain",
            .source = "1 -1 bsr",
            .kind = "domain",
            .word = "bsr",
        },
        .{
            // A failing element is identified exactly as overflow is.
            .name = "a failing shift reports its index",
            .source = "1 [1 64] bsl",
            .kind = "domain",
            .word = "bsl",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
    });
}

test "numeric: derived comparisons, negation, remainder, and totals" {
    try helper.expectStacks(&.{
        .{ .name = "negation and magnitude", .source = "-2 neg -0.0 neg [-2 3] abs", .expected = "2 0.0 [2 3]" },
        .{ .name = "remainder", .source = "7 3 mod -7 3 mod", .expected = "1 2" },
        .{
            .name = "comparisons and booleans",
            .source = "[1 2] [1 3] not= 1 2 <= 2 1 >= [0 1] [1 1] and [0 1] [1 0] or",
            .expected = "[0 1] 1 1 [0 1] [1 1]",
        },
        .{
            .name = "symbols compare by name under = and not=, whatever their occurrence",
            .source = "`a `a = `a `b = `a `a not= `a 1 = 1 `a not= [`a 1] [a 2] = (`a) first `a = {k a} {k a} =",
            .expected = "1 0 0 0 1 [1 0] 1 {k 1}",
        },
        .{
            .name = "totals start from the first element",
            .source = "[1 2 3] sum [] sum [[1 2] [3 4] [5 6]] sum [-0.0 -0.0] sum [2 3 4] product [] product",
            .expected = "6 0 [9 12] -0.0 24 1",
        },
    });
    try helper.expectErrors(&.{
        .{ .name = "abs overflow", .source = "-9223372036854775808 abs", .kind = "overflow", .word = "abs" },
        .{ .name = "neg overflow", .source = "-9223372036854775808 neg", .kind = "overflow", .word = "neg" },
        .{ .name = "mod by zero", .source = "7 0 mod", .kind = "domain", .word = "mod" },
        .{ .name = "and of a non-boolean", .source = "2 1 and", .kind = "type", .word = "and" },
        .{ .name = "a symbol has no ordering", .source = "`a `a <", .kind = "type", .word = "<" },
        .{ .name = "a symbol has no ordering against a number", .source = "`a 1 >=", .kind = "type", .word = ">=" },
        .{ .name = "min rejects a symbol", .source = "`a `b min", .kind = "type", .word = "min" },
        .{ .name = "sum of an atom", .source = "5 sum", .kind = "type", .word = "sum" },
        .{ .name = "sum of a dict", .source = "{a 1} sum", .kind = "type", .word = "sum" },
        .{ .name = "sum of an incompatible row", .source = "[[1 2] [3 bad]] sum", .kind = "type", .word = "sum" },
    });
}

test "numeric: masks keep their values through chains across blocks" {
    // 300 elements span two 256-element blocks. Each chain mixes words that
    // give masks with words that read them, in one run of straight-line code.
    try helper.expectStacks(&.{
        .{
            .name = "boolean words over masks",
            .source = "300 range 2 mod 0 = 300 range 3 mod 0 = or not 300 range 5 mod 0 = and 0 swap (+) fold",
            .expected = "20",
        },
        .{
            .name = "one mask read by a boolean word and by arithmetic",
            .source = "300 range 2 mod 0 = dup not swap 3 * + 0 swap (+) fold",
            .expected = "600",
        },
        .{
            .name = "comparisons of ints feed a boolean word",
            .source = "300 range 100 > 300 range 200 < and 0 swap (+) fold",
            .expected = "99",
        },
        .{
            .name = "selection between masks stays a mask",
            .source = "300 range 2 mod 0 = 300 range 3 mod 0 = min 300 range 5 mod 0 = max 0 swap (+) fold",
            .expected = "100",
        },
        .{
            .name = "a mask against a scalar, then arithmetic on the result",
            .source = "300 range 2 mod 0 = 1 = not 7 * 299 at [1.5 2.5] [1 3] < not",
            .expected = "7 [1 0]",
        },
    });
    try helper.expectErrors(&.{
        .{
            .name = "a boolean word mid-chain faults in its second block",
            .source = "300 range 2 mod 0 = 300 range 256 = 2 * and not",
            .kind = "type",
            .word = "and",
            .data = &.{.{ .name = "index", .expected = .{ .int = 256 } }},
        },
        .{
            .name = "the earliest word to fault is the one reported",
            .source = "[1 0 1] [1 1 0] = [1 5 1] and [1 1 7] or",
            .kind = "type",
            .word = "and",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
    });
}

test "numeric: every binary word reduces and scans in order" {
    try helper.expectStacks(&.{
        .{
            .name = "inequality scans a mask to its running parity",
            .source = "300 range 7 mod 0 = 0 swap (not=) scan 0 swap (+) fold " ++
                "0 [1 0 1 1 0] (not=) scan 1 [1 0 1 1 0] (not=) scan " ++
                "0 [1 0 1 1 0] (not=) fold [1 0 1 1 0] (not=) fold1",
            .expected = "153 [1 1 0 1 1] [0 0 1 0 0] 1 1",
        },
        .{
            .name = "inequality compares the accumulator, whatever the operands",
            .source = "5 [5 5 0 7] (not=) scan 0 [1.5 0 1] (not=) scan \"ab\\\"c\\\"d\" \\\" = 0 swap (not=) scan",
            .expected = "[0 1 1 1] [1 1 0] [0 0 1 1 0 0]",
        },
        .{
            .name = "a parity scan feeds a chain of boolean words",
            .source = "0 [1 0 1 1 0] (not=) scan [1 1 1 1 1] and not",
            .expected = "[0 0 1 0 0]",
        },
        .{
            .name = "bitwise and arithmetic words keep their accumulator",
            .source = "0 [300 7 1] (bxor) scan [300 7 1] (bxor) fold1 100 [10 3 2] (-) fold " ++
                "100 [7 2] (mod) scan 0 [1 2 3] (<) scan 8 [2 4] (/) scan",
            .expected = "[300 299 298] 298 85 [2 0] [1 1 1] [4.0 1.0]",
        },
    });
    try helper.expectErrors(&.{
        .{
            .name = "an int-only word faults on a real element",
            .source = "0 [1 2.5] (bxor) scan",
            .kind = "type",
            .word = "bxor",
        },
        .{
            .name = "a reduction faults where its step does",
            .source = "8 [2 0] (div) fold",
            .kind = "domain",
            .word = "div",
        },
    });
}
