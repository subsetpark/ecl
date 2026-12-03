//! Executable proofs for sequence, search, and shape kernels.
const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const helper = @import("kernel_test_support.zig");
const session = @import("../session.zig");

fn expectDisplay(source: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var original = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer original.deinit();
    try runDisplaySource(&original, "<display-source>", source);
    var rendered = try original.stackDisplay();
    defer rendered.deinit();
    try std.testing.expectEqualStrings(expected, rendered.bytes());
}

/// Checks that a display which is also valid source reads back to the same
/// value. Row breaks inside one value keep its delimiters, so a single value
/// reads back unchanged. A stack of several values does not, because the
/// display places its items side by side, and a reader reads one row at a
/// time. SPEC.md gives the display no round-trip guarantee, so only
/// single-value cases belong here.
fn expectRoundTripDisplay(source: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var runtime_inputs1 = try runtime_fixture.Fixture.init();
    defer runtime_inputs1.deinit();
    var original = try session.Session.init(allocator, &.{}, runtime_inputs1.inputs(.{}), .default, .evaluate);
    defer original.deinit();
    try runDisplaySource(&original, "<display-source>", source);
    var rendered = try original.stackDisplay();
    defer rendered.deinit();
    try std.testing.expectEqualStrings(expected, rendered.bytes());

    var runtime_inputs2 = try runtime_fixture.Fixture.init();
    defer runtime_inputs2.deinit();
    var reread = try session.Session.init(allocator, &.{}, runtime_inputs2.inputs(.{}), .default, .evaluate);
    defer reread.deinit();
    try runDisplaySource(&reread, "<display-output>", rendered.bytes());
    var repeated = try reread.stackDisplay();
    defer repeated.deinit();
    try std.testing.expectEqualStrings(rendered.bytes(), repeated.bytes());
}

fn runDisplaySource(
    runtime: *session.Session,
    name: []const u8,
    source: []const u8,
) !void {
    switch (try runtime.runUnit(name, source)) {
        .ok => {},
        .incomplete => return error.TestUnexpectedResult,
        .err => |failure| {
            runtime.release(failure);
            return error.TestUnexpectedResult;
        },
    }
}

test "sequence: len shape and ragged shape errors" {
    try helper.expectStack(
        "[[1 2] [3 4]] dup len swap shape [] empty? [1] empty?",
        "2 [2 2] 1 0",
    );
    try helper.expectError(.{
        .name = "len rejects dictionaries",
        .source = "{a 1} len",
        .kind = "type",
        .word = "len",
    });
    try helper.expectError(.{
        .name = "ragged shape",
        .source = "[[1 2] [3]] shape",
        .kind = "shape",
        .word = "shape",
    });
}

test "sequence: at gathers list string and dict indices" {
    try helper.expectStack(
        "[10 20 30] [2 0] at \"abc\" [2 0] at {a 7} `a at " ++
            "[0 127 128 255] [3 1] at",
        "[30 10] \"ca\" 7 [255 127]",
    );
}

test "sequence: flat generic gathers preserve whole cells repeats and narrowing" {
    try helper.expectStack(
        "[\"λ😀\" [1 2] {a 3} 7] [2 0 1 0] at " ++
            "[\"unused\" 7 9] [2 1 2] at " ++
            "[\"unused\"] \"aλ\" cat [2 1] at " ++
            "[\"x\" [1]] [] at " ++
            "[\"x\" [1]] [0] 513 take at len",
        "({a 3} \"λ😀\" [1 2] \"λ😀\") [9 7 9] \"λa\" () 513",
    );
    try helper.expectErrors(&.{
        .{ .name = "generic gather negative", .source = "[\"x\" [1]] [0 -1] at", .kind = "domain", .word = "at", .message = "at index is negative" },
        .{ .name = "generic gather bounds", .source = "[\"x\" [1]] [1 2] at", .kind = "domain", .word = "at", .message = "at index is out of bounds" },
    });
}

test "sequence: fold and fold1 boolean and numeric results" {
    try helper.expectStack(
        "1 [1 0 1] (and) fold 0 [0 0 1] (or) fold " ++
            "[1 0 1] (and) fold1 [0 0 1] (or) fold1 " ++
            "[1 2 3] (+) fold1 [5] (or) fold1 7 [] (and) fold " ++
            "[10 3 2] (-) fold1",
        "0 1 0 1 6 5 7 5",
    );
    try helper.expectErrors(&.{
        .{ .name = "empty fold1", .source = "[] (or) fold1", .kind = "domain" },
        .{ .name = "and validates later values", .source = "1 [0 2] (and) fold", .kind = "type", .word = "and" },
        .{ .name = "or validates later values", .source = "[1 2] (or) fold1", .kind = "type", .word = "or" },
    });
}

test "sequence: running int sums agree across blocks and fault where they overflow" {
    try helper.expectStack(
        "600 range 0 swap (+) fold 600 range 5 swap (+) scan last 600 range 2 mod 0 = 0 swap (+) fold " ++
            "600 range 2 mod 0 = 7 swap (+) scan 0 swap (+) fold 600 range 2 mod 0 = 9223372036854775507 swap (+) fold " ++
            "600 range 300 - 0 swap (+) scan (min) fold1",
        "179700 179705 300 94500 9223372036854775807 -45150",
    );
    try helper.expectErrors(&.{
        .{ .name = "a fold overflows in its last block", .source = "600 range 599 9223372036854775807 put 0 swap (+) fold", .kind = "overflow", .word = "+" },
        .{ .name = "a scan overflows in a middle block", .source = "600 range 300 9223372036854775807 put 1 swap (+) scan", .kind = "overflow", .word = "+" },
        // The wrapped total is back in range; the step that left it still faults.
        .{ .name = "a sum that wraps back still faults", .source = "[9223372036854775807 1 -2] 300 take 0 swap (+) fold", .kind = "overflow", .word = "+" },
        .{ .name = "a mask fold overflows its seed", .source = "600 range 2 mod 0 = 9223372036854775508 swap (+) fold", .kind = "overflow", .word = "+" },
        .{ .name = "a mask scan overflows its seed", .source = "600 range 2 mod 0 = 9223372036854775807 swap (+) scan", .kind = "overflow", .word = "+" },
    });
}

test "sequence: put stores ints into a list of small ints" {
    // A list of small ints is stored as one byte per element. A put of larger
    // or negative ints returns the same list that those values would have
    // produced if written directly.
    try helper.expectStack(
        "[1 2 3 4] 600 take [0 599 300] [1000 -5 70000] put dup 0 swap (+) fold swap [0 1 599 300 301] at " ++
            "[1 2 3] [0 2] 999 put [1 2 3] [1 1] [500 600] put [1 2 3] [] [] put 1 wrap 5 take [4 0] [-1 300] put",
        "72489 [1000 2 -5 70000 2] [999 2 999] [1 600 3] [1 2 3] [300 1 1 1 -1]",
    );
    try helper.expectErrors(&.{
        .{ .name = "an index past the end", .source = "[1 2 3] [0 3] [500 600] put", .kind = "domain", .word = "put", .message = "put index is out of bounds" },
        .{ .name = "a negative index", .source = "[1 2 3] [-1] [500] put", .kind = "domain", .word = "put", .message = "put index is negative" },
        .{ .name = "too few replacements", .source = "[1 2 3] [0 1] [500] put", .kind = "conform", .word = "put" },
    });
}

test "sequence: a short list taken cyclically fills a long one" {
    try helper.expectStack(
        "1 wrap 1000 take 0 swap (+) fold \"ab\" 7 take [1 2 3] 1000 take 0 swap (+) fold [1 2 3] 2 take " ++
            "[1.5 2.5] 5 take \"aλ\" 5 take [1 2 3] -1000 take 0 swap (+) fold [1 2 3] 4 rotate",
        "1000 \"abababa\" 1999 [1 2] [1.5 2.5 1.5 2.5 1.5] \"aλaλa\" 2001 [2 3 1]",
    );
}

test "sequence: raze joins many short children, empty ones included" {
    try helper.expectStack(
        "[\"ab\" \"\" \"cde\"] 300 take raze dup len swap 5 take " ++
            "[\"ab\" \"λ\" [1 2]] raze [[1 2] [3.5]] 200 take raze 0 swap (+) fold [] raze [[] []] raze",
        "500 \"abcde\" (\\a \\b \\λ 1 2) 650.0 () ()",
    );
}

test "sequence: a narrow leaf compares with an int it can and cannot hold" {
    // Bytes and characters are stored narrower than the int they are compared
    // with. An int in their range compares as the stored value, and an int
    // outside the range never equals them.
    try helper.expectStack(
        "[0 1 255 7] 40 take dup 255 = 0 swap (+) fold swap dup 256 = 0 swap (+) fold swap dup -1 > 0 swap (+) fold swap " ++
            "dup 256 < 0 swap (+) fold swap dup 7 >= 0 swap (+) fold swap 7 swap < 0 swap (+) fold",
        "10 0 40 40 20 10",
    );
    try helper.expectStack(
        "\"a,b,c\" 9 take dup \\, = swap dup 44 = swap dup 300 not= swap \\, swap =",
        "[0 1 0 1 0 0 1 0 1] [0 1 0 1 0 0 1 0 1] [1 1 1 1 1 1 1 1 1] [0 1 0 1 0 0 1 0 1]",
    );
    try helper.expectStack("\"aλ,b\" 3 take dup \\, = swap dup \\λ = swap 70000 <", "[0 0 1] [0 1 0] [1 1 1]");
}

test "sequence: a scan of not= over a mask is its running parity, across blocks" {
    // 600 elements span three 256-element blocks, and 601 elements leave a
    // partial word. The reference recomputes each parity from a running count.
    try helper.expectStack(
        "600 range 7 mod 0 = dup 0 swap (not=) scan swap 0 swap (+) scan 2 mod = 1 swap (and) fold " ++
            "601 range 3 mod 0 = dup 1 swap (not=) scan swap 0 swap (+) scan 1 + 2 mod = 1 swap (and) fold " ++
            "0 [1 0 1 1 0] (not=) scan 1 [1 0 1 1 0] (not=) scan [1 1 0] (not=) scan1",
        "1 1 [1 1 0 1 1] [0 0 1 0 0] [1 0 0]",
    );
    // `not=` compares its operands, and it acts as XOR only over 0 and 1. A
    // start or an element that is neither 0 nor 1 gives 1 wherever it differs.
    try helper.expectStack(
        "5 [1 0 1] (not=) scan [0 0 1 1 0 0 0 0 0 0 1 0] 600 take 599 0 put 300 1 put 7 swap (not=) scan 0 swap (+) fold " ++
            "600 range 7 mod 0 = 2 * 0 swap (not=) scan 0 swap (+) fold " ++
            "[1 1 1 1 1 1 1 1 1 0 2 1] 600 take 0 swap (not=) scan 0 swap (+) fold",
        "[1 1 0] 306 600 350",
    );
}

test "sequence: boolean folds agree across blocks, over masks and ints" {
    // 600 elements span three 256-element blocks; a mask is a byte per
    // position and `range mod` is an int per position.
    try helper.expectStack(
        "600 range 599 = 0 swap (or) fold 600 range 600 = 0 swap (or) fold " ++
            "600 range 0 >= 1 swap (and) fold 600 range 599 < 1 swap (and) fold " ++
            "600 range 599 = 600 * 600 div 0 swap (or) fold 600 range 0 * 1 + 1 swap (and) fold " ++
            "600 range 0 * 1 swap (or) fold 600 range 0 >= 0 swap (and) fold " ++
            "600 range 300 = (or) fold1 600 range 300 not= (and) fold1",
        "1 0 1 0 1 1 1 0 1 0",
    );
    try helper.expectErrors(&.{
        .{ .name = "or meets a later block's 2", .source = "600 range 599 = 2 * 0 swap (or) fold", .kind = "type", .word = "or" },
        .{ .name = "and meets a later block's -1", .source = "600 range 599 = 0 swap - 1 swap (and) fold", .kind = "type", .word = "and" },
        .{ .name = "or refuses its seed over a mask", .source = "600 range 0 >= 5 swap (or) fold", .kind = "type", .word = "or" },
        .{ .name = "and refuses a byte that is not a boolean", .source = "600 range 255 mod 1 swap (and) fold", .kind = "type", .word = "and" },
    });
}

test "sequence: has? and of are in? and at with their operands reversed" {
    try helper.expectStack(
        "[1 2 3] [2 4] has? [1 2 3] 2 has? [1 2 3] 9 has? " ++
            "[2 0] [10 20 30] of 1 [10 20 30] of `b {a 1 b 2} of [0 2] \"cab\" of",
        "[1 0] 1 0 [30 10] 20 2 \"cb\"",
    );
    // A dict haystack takes the needle as one whole key, as `at` does.
    try helper.expectStack(
        "{a 1} `a has? `b {a 1} in? {[1 2] 9} [1 2] has? [1 2] {[1 2] 9} in?",
        "1 0 1 1",
    );
    try helper.expectErrors(&.{
        .{ .name = "has? requires a list haystack", .source = "1 2 has?", .kind = "type", .word = "has?" },
        .{ .name = "of reports an out-of-bounds index", .source = "5 [1 2 3] of", .kind = "domain", .word = "of" },
    });
}

test "sequence: where, in?, and find validate and search" {
    try helper.expectStack(
        "[1 0 1 0] where [0 2 0] first-where [0 0] first-where [] first-where " ++
            "[1 -1] first-where [2 4] [1 2 3] in? [2 3 2] 2 find [2 3] 9 find " ++
            "[] 9 find [[1] [2]] [2] find \"abc\" \\b find " ++
            "{a 1} [{a 1} {b 2}] in? {z 1} [{a 1} {b 2}] in?",
        "[0 2] 1 2 0 0 [1 0] 0 2 0 1 1 1 0",
    );
    try helper.expectStack("[[1] [2]] [0] in?", "([0]\n [0])");
    try helper.expectErrors(&.{
        .{
            .name = "where rejects non-integer counts",
            .source = "[1 1.5] where",
            .kind = "type",
            .word = "where",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
        .{
            .name = "where rejects negative counts",
            .source = "[1 -1] where",
            .kind = "domain",
            .word = "where",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
        .{
            .name = "first-where rejects non-integer observed counts",
            .source = "[0 1.5 2] first-where",
            .kind = "type",
            .word = "first-where",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
        .{
            .name = "first-where rejects negative observed counts",
            .source = "[0 -1 2] first-where",
            .kind = "domain",
            .word = "first-where",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
        },
    });
}

test "sequence: take cycles and where replicates" {
    try helper.expectStack(
        "[1 2 3] 2 take [1 2 3] 3 take [1 2] 5 take [1 2] -5 take [] 0 take [2 0 3] where",
        "[1 2] [1 2 3] [1 2 1 2 1] [2 1 2 1 2] () [0 0 2 2 2]",
    );
    try helper.expectError(.{
        .name = "nonzero take from empty list",
        .source = "[] 1 take",
        .kind = "domain",
        .word = "take",
    });
}

test "sequence: cut splits at nondecreasing starts" {
    try helper.expectStack(
        "[0 1 2 3 4 5 6] [0 2 5] cut [0 1 2 3 4 5 6] [2 5] cut [0 1 2] [0 0 3] cut " ++
            "[1.5 2.5 3.5] [0 1] cut \"hello world\" [0 6] cut [0 1 2] [] cut " ++
            "[[1 2] 3 \"x\"] [0 1] cut",
        "([0 1] [2 3 4] [5 6]) ([2 3 4] [5 6]) ([] [0 1 2] []) ([1.5] [2.5 3.5]) " ++
            "(\"hello \" \"world\") () (([1 2]) (3 \"x\"))",
    );
    try helper.expectError(.{
        .name = "decreasing cut start",
        .source = "[0 1 2] [2 1] cut",
        .kind = "domain",
        .word = "cut",
        .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
    });
    try helper.expectError(.{
        .name = "cut start past the end",
        .source = "[0 1 2] [4] cut",
        .kind = "domain",
        .word = "cut",
        .data = &.{.{ .name = "index", .expected = .{ .int = 0 } }},
    });
    try helper.expectError(.{
        .name = "non-integer cut start",
        .source = "[0 1 2] [0.5] cut",
        .kind = "type",
        .word = "cut",
    });
    try helper.expectError(.{
        .name = "cut of a non-list",
        .source = "7 [0] cut",
        .kind = "type",
        .word = "cut",
    });
}

test "sequence: windows yields every overlapping piece" {
    // Rectangular numeric results print as a matrix, so they are compared
    // against literals rather than through their display.
    try helper.expectStack(
        "[1 2 3 4] 2 windows [[1 2] [2 3] [3 4]] match? [1 2 3] 3 windows [[1 2 3]] match? " ++
            "[1 2 3] 1 windows [[1] [2] [3]] match? [1.5 2.5 3.5] 2 windows [[1.5 2.5] [2.5 3.5]] match?",
        "1 1 1 1",
    );
    try helper.expectStack(
        "[1 2] 3 windows \"\" 1 windows \"abcd\" 3 windows \"λμν\" 2 windows [[1 2] 3 \"x\"] 2 windows",
        "() () (\"abc\" \"bcd\") (\"λμ\" \"μν\") (([1 2] 3) (3 \"x\"))",
    );
    try helper.expectError(.{
        .name = "zero windows width",
        .source = "[0 1 2] 0 windows",
        .kind = "domain",
        .word = "windows",
    });
    try helper.expectError(.{
        .name = "negative windows width",
        .source = "[0 1 2] -1 windows",
        .kind = "domain",
        .word = "windows",
    });
    try helper.expectError(.{
        .name = "non-integer windows width",
        .source = "[0 1 2] 1.5 windows",
        .kind = "type",
        .word = "windows",
    });
    try helper.expectError(.{
        .name = "windows of a dict",
        .source = "{a 1} 1 windows",
        .kind = "type",
        .word = "windows",
    });
}

test "sequence: match? compares flat leaves by value across representations and lengths" {
    // Strings across character widths, numbers across int and float leaves,
    // signed zero, a string against its codepoints, and leaves on either side
    // of one comparison grain.
    try helper.expectStack(
        "\"aλ\" 1 take \"a\" match? \"aλb\" 2 windows (\"λb\" match?) each [1 2] [1.0 2.0] match? " ++
            "[0.0] [-0.0] match? [1 2] [1 2.5] match? [97 98] \"ab\" match? [] \"\" match? " ++
            "[9007199254740993] [9007199254740992.0] match? " ++
            "[1] [256] reshape [1.0] [256] reshape match? [1] [257] reshape [1.0] [257] reshape match? " ++
            "[1] [256] reshape [1] [255] reshape [2] cat match?",
        "1 [0 1] 1 1 0 0 1 0 1 1 0",
    );
}

test "sequence: first rest take drop reverse and range preserve representation" {
    try helper.expectStack(
        "\"abc\" first \"abc\" rest [1 2 3] -2 take [1 2 3] -1 drop \"abc\" reverse 4 range",
        "\\a \"bc\" [2 3] [1 2] \"cba\" [0 1 2 3]",
    );
}

test "sequence: zero-length string results remain strings" {
    try helper.expectStack(
        "\"a\" rest \"\" reverse \"a\" 1 drop \"abc\" 0 take \"\" \"\" cat \"\" [] cat",
        "\"\" \"\" \"\" \"\" \"\" \"\"",
    );
    try helper.expectStack("\"a\" rest \",\" str.split", "(\"\")");
}

test "sequence: raze and cat specialize their outputs" {
    try helper.expectStack(
        "[[1 2] [3]] raze [1 2] [3 4] cat \"ab\" \"cd\" cat " ++
            "[0 255] [256] cat [0 255] 1 256 put",
        "[1 2 3] [1 2 3 4] \"abcd\" [0 255 256] [0 256]",
    );
}

test "sequence: cons cat and raze widen within one class" {
    // Bytes combine with ints, and narrower characters combine with wider
    // ones, in one typed result. Across classes the result is generic. `cons`
    // onto an empty list makes a leaf of the atom's own kind, so a string
    // stays a string.
    try helper.expectStack(
        "\\a \"bc\" cons \\λ \"bc\" cons \"ab\" \"😀\" cat \"λc\" \"ab\" cat " ++
            "[1 2] [300 400] cat 300 [1 2] cons 5 () cons \\a \"\" cons",
        "\"abc\" \"λbc\" \"ab😀\" \"λcab\" [1 2 300 400] [300 1 2] [5] \"a\"",
    );
    try helper.expectStack(
        "(\"ab\" \"λc\") raze ([1 2] [300]) raze ([1 2] [1.5]) raze 1.5 [1 2] cons [1 2] 3 append",
        "\"abλc\" [1 2 300] (1 2 1.5) (1.5 1 2) [1 2 3]",
    );
}

test "sequence: flip and reshape obey rectangular row-major semantics" {
    try helper.expectStack(
        "([\"a\" \"long\"] [\"bc\" \"d\"]) flip " ++
            "([\"a\" \"bc\"] [\"long\" \"d\"]) match? " ++
            "([1 [] {x 2}] [\"long\" [3 4] [[5] [6 7]]]) flip " ++
            "([1 \"long\"] [[] [3 4]] [{x 2} [[5] [6 7]]]) match? " ++
            "[\"ab\" \"cd\"] flip [\"ac\" \"bd\"] match? " ++
            "[] flip [] match? \"abc\" flip \"abc\" match? " ++
            "[1 {x 2}] flip [1 {x 2}] match?",
        "1 1 1 1 1 1",
    );
    try expectDisplay(
        "[[1 2] [3 4]] flip [1 2 3] [2 3] reshape [1 2] flip [] [2 0] reshape shape",
        "([1 3]  ([1 2 3]\n [2 4])  [1 2 3]) [1 2] [2 0]",
    );
    try expectRoundTripDisplay(
        "[0 1 2 3 4 5 6 7 8 9] [2 3 4] reshape",
        "(([0 1 2 3]\n  [4 5 6 7]\n  [8 9 0 1])\n" ++
            " ([2 3 4 5]\n  [6 7 8 9]\n  [0 1 2 3]))",
    );
    try helper.expectStack(
        "[0 1 2 3 4 5] [2 3] reshape str",
        "\"([0 1 2] [3 4 5])\"",
    );
    try helper.expectStack(
        "[] [0 3] reshape () match? " ++
            "[1 2 3] [0 2] reshape () match? " ++
            "([1] \"ab\") [0 2 2] reshape () match? " ++
            "[] [2 0 3] reshape (() ()) match? " ++
            "[1 2] [2 1 0 4] reshape (([]) ([])) match? " ++
            "[1 2] [2 0 5] reshape shape",
        "1 1 1 1 1 [2 0]",
    );
    try helper.expectStack(
        "[[] []] flip () match? " ++
            "(\"\" \"\" \"\") flip () match? " ++
            "([] ()) flip () match? " ++
            "[[]] flip () match? " ++
            "[] [3 0] reshape flip () match?",
        "1 1 1 1 1",
    );
    try helper.expectErrors(&.{
        .{
            .name = "flip rejects unequal row widths",
            .source = "[[1 2] [3]] flip",
            .kind = "shape",
            .word = "flip",
        },
        .{
            .name = "flip rejects scalar after row",
            .source = "[[1 2] 3] flip",
            .kind = "shape",
            .word = "flip",
        },
        .{
            .name = "flip rejects row after scalar",
            .source = "[3 [1 2]] flip",
            .kind = "shape",
            .word = "flip",
        },
        .{
            .name = "reshape validates axes after a zero dimension",
            .source = "[] [0 -1] reshape",
            .kind = "shape",
            .word = "reshape",
            .data = &.{.{ .name = "index", .expected = .{ .int = 1 } }},
            .message_contains = "non-negative",
        },
        .{
            .name = "flip rejects a nonempty row after empty rows",
            .source = "[[] [] [1]] flip",
            .kind = "shape",
            .word = "flip",
        },
    });
}

test "sequence: display indentation follows output columns and strings are not matrix rows" {
    try expectRoundTripDisplay(
        "(5 ([1 2] [3 4]))",
        "(5 ([1 2]\n    [3 4]))",
    );
    try expectRoundTripDisplay(
        "(\"a\" \"b\") (\"a\" \"bb\")",
        "(\"a\" \"b\") (\"a\" \"bb\")",
    );
}

test "sequence: display expands structural dictionaries and str stays canonical" {
    try expectRoundTripDisplay("{type empty}", "{type empty}");
    try expectRoundTripDisplay(
        "{type concat left {type empty} right {type epsilon}}",
        "{\n" ++
            "  type concat\n" ++
            "  left {type empty}\n" ++
            "  right {type epsilon}\n" ++
            "}",
    );
    try expectRoundTripDisplay(
        "{node {type concat left {type empty} right {type epsilon}}}",
        "{\n" ++
            "  node {\n" ++
            "    type concat\n" ++
            "    left {type empty}\n" ++
            "    right {type epsilon}\n" ++
            "  }\n" ++
            "}",
    );
    try expectRoundTripDisplay(
        "{matrix ((1 2) (3 4))}",
        "{\n" ++
            "  matrix ([1 2]\n" ++
            "          [3 4])\n" ++
            "}",
    );
    try helper.expectStack(
        "{type concat left {type empty} right {type epsilon}} str",
        "\"{type concat left {type empty} right {type epsilon}}\"",
    );
}

test "sequence: rest reverse and find" {
    try helper.expectStacks(&.{
        .{ .name = "rest", .source = "[1 2 3] rest [7] rest [0.1 -0.0 0.2] rest \"ab\" rest", .expected = "[2 3] [] [-0.0 0.2] \"b\"" },
        .{ .name = "reverse", .source = "[1 2 3] reverse [] reverse [0.1 -0.0 0.2] reverse \"ab\" reverse", .expected = "[3 2 1] () [0.2 -0.0 0.1] \"ba\"" },
        .{
            .name = "find compares whole values and answers the length on a miss",
            .source = "[1 2 1] 2 find [[1] [2]] [2] find [] [2] find [1 2] 3 find [1.0 2.0] 2.0 find [{}] {} find",
            .expected = "1 1 0 2 1 0",
        },
    });
    try helper.expectErrors(&.{
        .{ .name = "rest of empty", .source = "[] rest", .kind = "domain", .word = "rest" },
        .{ .name = "rest of an atom", .source = "1 rest", .kind = "type", .word = "rest" },
        .{ .name = "reverse of a dict", .source = "{a 1} reverse", .kind = "type", .word = "reverse" },
        .{ .name = "find in an atom", .source = "5 1 find", .kind = "type", .word = "find" },
    });
}

test "sequence: cons builds short spines in place and long ones through the copy driver" {
    try helper.expectStacks(&.{
        .{ .name = "list head onto a quotation", .source = "(1 -) (dip) cons", .expected = "((1 -) dip)" },
        .{ .name = "symbol head enters as data", .source = "`w (dip) cons `w () cons", .expected = "(`w dip) (`w)" },
        .{ .name = "a symbol taken from code enters as data too", .source = "(w) first (dip) cons [`w] first (dip) cons", .expected = "(`w dip) (`w dip)" },
        .{ .name = "the built quotation pushes the symbol", .source = "`w (dup) cons apply", .expected = "w w" },
        .{ .name = "execute runs a symbol the quotation pushes", .source = "5 `dup (execute 1) cons apply", .expected = "5 5 1" },
        .{ .name = "list head onto an empty list", .source = "[1] () cons [1] [] cons", .expected = "([1]) ([1])" },
        .{ .name = "list head onto a typed leaf", .source = "[0] [1 2 3] cons \"ab\" \"cd\" cons", .expected = "([0] 1 2 3) (\"ab\" \\c \\d)" },
        .{ .name = "dict head keeps the tail's elements", .source = "{a 1} [[2] [3]] cons", .expected = "({a 1} [2] [3])" },
        .{ .name = "atom head onto a mixed spine", .source = "1 (x 2) cons", .expected = "(1 x 2)" },
        .{ .name = "tail at the in-place limit", .source = "[] 16 range cons len", .expected = "17" },
        .{ .name = "tail beyond the in-place limit", .source = "[] 17 range cons len [] 17 range cons first", .expected = "18 ()" },
        .{ .name = "tail stays shared", .source = "(dip) dup (1 -) swap cons swap", .expected = "((1 -) dip) (dip)" },
    });
}

test "sequence: cons apply and cons dip run the quotation without building it" {
    try helper.expectStacks(&.{
        .{ .name = "cons apply runs the tail with the head on the stack", .source = "5 (1 +) cons apply", .expected = "6" },
        .{ .name = "cons apply with a quotation head", .source = "1 2 3 (1 -) (dip) cons (dip) cons apply", .expected = "0 2 3" },
        .{ .name = "cons apply onto a data list pushes every element", .source = "1 [2 3] cons apply", .expected = "1 2 3" },
        .{ .name = "cons apply onto an empty list pushes the head", .source = "7 () cons apply", .expected = "7" },
        .{ .name = "cons dip protects the value beneath the head", .source = "1 2 3 (1 -) (dip) cons dip", .expected = "0 2 3" },
        .{ .name = "cons dip with an atom head", .source = "10 20 1 (+) cons dip", .expected = "11 20" },
        .{ .name = "cons apply with a symbol head", .source = "`w (dup) cons apply", .expected = "w w" },
        .{ .name = "cons apply with a head taken from quoted code", .source = "[`w] first (dup) cons apply", .expected = "w w" },
        .{ .name = "cons dip with a symbol head", .source = "9 `w (dup) cons dip", .expected = "w w 9" },
        .{ .name = "a shadowed apply runs the words as written", .source = "(pop 42) `apply def 1 (2) cons apply", .expected = "42" },
        .{ .name = "a definition's tail cons apply", .source = "((2 *) cons apply) `twice def 4 twice", .expected = "8" },
    });
    try helper.expectErrors(&.{
        .{ .name = "cons apply without a list keeps cons's error", .source = "1 2 cons apply", .kind = "type", .word = "cons" },
        .{ .name = "cons dip without a list keeps cons's error", .source = "1 2 3 cons dip", .kind = "type", .word = "cons" },
        .{ .name = "cons dip needs the protected value", .source = "1 (2) cons dip", .kind = "underflow", .word = "dip" },
        .{ .name = "a fault in the quotation is the quotation's own", .source = "1 (pop pop) cons apply", .kind = "underflow", .word = "pop" },
    });
}
