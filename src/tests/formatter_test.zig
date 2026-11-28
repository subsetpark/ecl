const std = @import("std");
const formatter = @import("../formatter.zig");
const doc_text = @import("../doc.zig");
const heap = @import("../heap.zig");
const printer = @import("../print.zig");
const reader = @import("../reader.zig");
const equal = @import("../equal.zig");
const support = @import("kernel_test_support.zig");

const allocator = std.testing.allocator;

test "documentation normalization folds physical prose lines" {
    var host = heap.HostOwner.init(allocator);
    defer host.cleanup().drain();
    var diag: reader.Diag = .{};
    var parsed = switch (try reader.read(host.cleanup(), "doc.ecl", "\"a\n    b\n\n    - one\n      more\"", &diag)) {
        .complete => |complete| complete,
        .incomplete => return error.UnexpectedIncomplete,
    };
    defer parsed.deinit();
    const normalized = try doc_text.normalize(allocator, parsed.values()[0]);
    defer host.domain().releaseValue(normalized);
    const rendered = try printer.toOwnedString(allocator, normalized);
    defer allocator.free(rendered);
    try std.testing.expectEqualStrings("\"a b\\n\\n- one more\"", rendered);
}

fn expectFormat(source: []const u8, expected: []const u8) !void {
    const formatted = try formatter.format(allocator, source);
    defer allocator.free(formatted);
    try std.testing.expectEqualStrings(expected, formatted);
    const repeated = try formatter.format(allocator, formatted);
    defer allocator.free(repeated);
    try std.testing.expectEqualStrings(formatted, repeated);
}

fn expectParseEquivalent(source: []const u8) !void {
    var host = heap.HostOwner.init(allocator);
    defer host.cleanup().drain();
    const formatted = try formatter.format(allocator, source);
    defer allocator.free(formatted);
    var original_diag: reader.Diag = .{};
    var formatted_diag: reader.Diag = .{};
    var original = switch (try reader.read(host.cleanup(), "original.ecl", source, &original_diag)) {
        .complete => |parsed| parsed,
        .incomplete => return error.UnexpectedIncomplete,
    };
    defer original.deinit();
    var reparsed = switch (try reader.read(host.cleanup(), "formatted.ecl", formatted, &formatted_diag)) {
        .complete => |parsed| parsed,
        .incomplete => return error.UnexpectedIncomplete,
    };
    defer reparsed.deinit();
    try std.testing.expectEqual(original.values().len, reparsed.values().len);
    for (original.values(), reparsed.values()) |before, after| {
        try std.testing.expect(try equal.testing.match(allocator, before, after));
    }
}

test "formatter keeps a module annotation with its registration" {
    // The annotation belongs under the registration's header, and it stays on
    // its own line above the operands. The operands after it do not get a
    // second header.
    const annotated = "(: \"Doc.\") ((1) `x def) `stats @defm\n";
    try expectFormat(
        annotated,
        "### module stats\n(: \"Doc.\")\n(\n ### def x\n (1) `x def) `stats @defm\n",
    );
    try expectParseEquivalent(annotated);
    try expectFormat(
        "(: \"Doc.\") (() `x def) `stats @defm\n",
        "### module stats\n(: \"Doc.\")\n(\n ### def x\n () `x def) `stats @defm\n",
    );
    // An implementation comment beneath the header stays there.
    const commented = "### module stats\n# Note.\n(: \"Doc.\")\n() `stats @defm\n";
    try expectFormat(commented, commented);
}

test "formatter leaves a non-documentation list before a module registration as data" {
    // `@defm` reads only `(: "text")` as documentation. Therefore a stack-effect
    // annotation with a docstring is ordinary data, and the formatter must
    // keep its string unchanged.
    try expectParseEquivalent("(x -- y : \"a\\n  b\") () `m @defm\n");
}

test "formatter measures a module registration against its opening line" {
    const source = "((1) `x def) `stats @defm\n";
    try expectFormat(
        source,
        "### module stats\n(\n ### def x\n (1) `x def) `stats @defm\n",
    );
    try expectParseEquivalent(source);

    try expectFormat(
        "() `empty @defm\n",
        "### module empty\n() `empty @defm\n",
    );

    const wide_body = &@as([89]u8, @splat('b'));
    const wide_body_source = try std.fmt.allocPrint(
        allocator,
        "({s}) `m @defm\n",
        .{wide_body},
    );
    defer allocator.free(wide_body_source);
    const wide_body_expected = try std.fmt.allocPrint(
        allocator,
        "### module m\n({s}) `m @defm\n",
        .{wide_body},
    );
    defer allocator.free(wide_body_expected);
    try expectFormat(wide_body_source, wide_body_expected);

    const long_name = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const long_source = try std.fmt.allocPrint(allocator, "((1) `x def) `{s} @defm\n", .{long_name});
    defer allocator.free(long_source);
    const long_expected = try std.fmt.allocPrint(
        allocator,
        "### module {s}\n(\n ### def x\n (1) `x def)\n`{s} @defm\n",
        .{ long_name, long_name },
    );
    defer allocator.free(long_expected);
    try expectFormat(long_source, long_expected);
}

test "formatter applies uniform aligned structural layout" {
    try expectFormat(
        "(alpha beta gamma)",
        "(alpha beta gamma)\n",
    );
    try expectFormat(
        "(aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb " ++
            "(cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc " ++
            "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd))",
        "(aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n" ++
            " (cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc\n" ++
            "  dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd))\n",
    );
    try expectFormat("(alpha beta\ngamma delta)", "(alpha beta\n gamma delta)\n");
    try expectFormat("(\n foo\n)", "(\n foo\n)\n");
    try expectFormat("(| x y | x y)", "(|x y| x y)\n");
    try expectFormat("( .y  .x * )", "(.y .x *)\n");
}

test "multiline child does not force the following sibling to break" {
    try expectFormat("(alpha\n beta) gamma", "(alpha\n beta) gamma\n");
}

test "multiline modules break only their local top-level run" {
    const source = "((1) `x def) apply dup `stats pair wrap";
    try expectFormat(
        source,
        "(\n ### def x\n (1) `x def) apply dup `stats pair wrap\n",
    );
    try expectParseEquivalent(source);

    const trailing_break = "((1) `x def\n) apply dup `stats pair wrap";
    try expectFormat(
        trailing_break,
        "(\n ### def x\n (1) `x def\n) apply dup `stats pair wrap\n",
    );
    try expectParseEquivalent(trailing_break);
}

test "long top-level runs pack locally to the configured width" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    for (0..60) |index| {
        if (index > 0) try source.append(allocator, ' ');
        const token = try std.fmt.allocPrint(allocator, "{d}", .{index});
        defer allocator.free(token);
        try source.appendSlice(allocator, token);
    }
    const formatted = try formatter.format(allocator, source.items);
    defer allocator.free(formatted);
    var saw_packed_continuation = false;
    var lines = std.mem.tokenizeScalar(u8, formatted, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(line.len <= formatter.max_width);
        if (std.mem.count(u8, line, " ") > 1) saw_packed_continuation = true;
    }
    try std.testing.expect(saw_packed_continuation);
}

test "broken nested runs refill each continuation line" {
    const a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const c = "cccccccccccccccccccc";
    const d = "dddddddddddddddddddd";
    try expectFormat(
        "(" ++ a ++ " " ++ b ++ " " ++ c ++ " " ++ d ++ ")",
        "(" ++ a ++ " " ++ b ++ "\n " ++ c ++ " " ++ d ++ ")\n",
    );
}

test "comments break only their local structural run" {
    const source = "(dup type `list match? (# nested comment\n dup len dup 0 > swap 2 mod 1 = and) if)";
    try expectFormat(
        source,
        "(dup type `list match?\n" ++
            " (# nested comment\n" ++
            "  dup len dup 0 > swap 2 mod 1 = and) if)\n",
    );
    try expectParseEquivalent(source);
}

test "formatter preserves comments and atomic literal contents" {
    const source =
        "# heading with  two spaces\n" ++
        "(foo # trailing exactly\n" ++
        " bar \"raw\n  string\" \\space)\n";
    try expectFormat(
        source,
        "# heading with  two spaces\n" ++
            "(foo # trailing exactly\n" ++
            " bar\n" ++
            " \"raw\n  string\" \\space)\n",
    );
    try expectParseEquivalent(source);
}

test "formatter owns canonical definition section comments" {
    const source =
        "# ordinary lead\n" ++
        "# defp stale-public\n" ++
        "# public details\n" ++
        "(-- n)\n(1)\n`public def\n\n\n" ++
        "# set stale-private\n" ++
        "[-- n]\n(2)\n`private defp\n" ++
        "# setp stale-constant\n" ++
        "\"secret\" `constant setp\n" ++
        "42 `answer set\n" ++
        "### overview\n" ++
        "\"ab\" `letters def\n";
    try expectFormat(
        source,
        "# ordinary lead\n\n" ++
            "### def public\n" ++
            "# public details\n" ++
            "(-- n)\n(1)\n`public def\n\n" ++
            "### defp private\n" ++
            "[-- n]\n(2)\n`private defp\n" ++
            "\n### setp constant\n" ++
            "\"secret\" `constant setp\n" ++
            "\n### set answer\n" ++
            "42 `answer set\n" ++
            "### overview\n\n" ++
            "### def letters\n" ++
            "\"ab\" `letters def\n",
    );
    try expectParseEquivalent(source);

    const nested =
        "(\n" ++
        "(-- n)\n(1)\n`visible def\n" ++
        "# note\n# def stale\n# hidden details\n" ++
        "(-- n)\n(2)\n`hidden defp\n" ++
        ") `m @defm\n";
    try expectFormat(
        nested,
        "### module m\n" ++
            "(\n" ++
            " ### def visible\n" ++
            " (-- n)\n (1)\n `visible def\n # note\n\n" ++
            " ### defp hidden\n" ++
            " # hidden details\n" ++
            " (-- n)\n (2)\n `hidden defp\n) `m @defm\n",
    );
    try expectParseEquivalent(nested);

    const nested_synthesized =
        "(\n" ++
        "# attached inside the module\n" ++
        "(-- n)\n(3)\n`generated def\n" ++
        ") `m @defm\n";
    try expectFormat(
        nested_synthesized,
        "### module m\n" ++
            "(\n" ++
            " ### def generated\n" ++
            " # attached inside the module\n" ++
            " (-- n)\n (3)\n `generated def\n" ++
            ") `m @defm\n",
    );
    try expectParseEquivalent(nested_synthesized);

    const synthesized =
        "# attached details\n" ++
        "# remain with the definition\n" ++
        "(-- n)\n(3)\n`generated def\n";
    try expectFormat(
        synthesized,
        "### def generated\n" ++
            "# attached details\n" ++
            "# remain with the definition\n" ++
            "(-- n)\n(3)\n`generated def\n",
    );
    try expectParseEquivalent(synthesized);

    const duplicated_between_annotation_and_body =
        "### def generated\n" ++
        "(-- n)\n" ++
        "### def generated\n" ++
        "(3)\n" ++
        "`generated def\n";
    try expectFormat(
        duplicated_between_annotation_and_body,
        "### def generated\n" ++
            "(-- n)\n" ++
            "(3)\n" ++
            "`generated def\n",
    );
    try expectParseEquivalent(duplicated_between_annotation_and_body);

    const inert_dict = "{(-- n) (1) not-a-definition def}";
    try expectFormat(inert_dict, inert_dict ++ "\n");
    try expectParseEquivalent(inert_dict);
}

test "formatter reflows only structurally recognized documentation" {
    const source =
        "### def explain\n" ++
        "(value -- value : \"This documentation contains enough ordinary prose to exceed the configured " ++
        "width and therefore needs to flow across several lines at clean word boundaries.\")\n" ++
        "(dup)\n" ++
        "`explain def\n";
    const expected =
        "### def explain\n" ++
        "(value -- value :\n" ++
        " \"This documentation contains enough ordinary prose to exceed the configured width and therefore\n" ++
        "  needs to flow across several lines at clean word boundaries.\")\n" ++
        "(dup)\n" ++
        "`explain def\n";
    try expectFormat(source, expected);

    const square_source =
        "[value -- value : \"This square-delimited annotation contains enough ordinary prose to exceed " ++
        "the configured width and must retain its original delimiters when reflowed.\"]\n" ++
        "(dup)\n" ++
        "`square-doc def\n";
    const square_expected =
        "### def square-doc\n" ++
        "[value -- value :\n" ++
        " \"This square-delimited annotation contains enough ordinary prose to exceed the configured width and\n" ++
        "  must retain its original delimiters when reflowed.\"]\n" ++
        "(dup)\n" ++
        "`square-doc def\n";
    try expectFormat(square_source, square_expected);

    // A nested effect may appear as one element of an effect, so the formatter
    // still recognizes the annotation.
    const nested_source =
        "(list (a -- bool) (then: -- ...) -- bool : \"This documentation contains enough ordinary prose to " ++
        "exceed the configured width beside its nested quotation effects.\")\n" ++
        "(dup)\n" ++
        "`nested-doc def\n";
    const nested_expected =
        "### def nested-doc\n" ++
        "(list (a -- bool) (then: -- ...) -- bool :\n" ++
        " \"This documentation contains enough ordinary prose to exceed the configured width beside its nested\n" ++
        "  quotation effects.\")\n" ++
        "(dup)\n" ++
        "`nested-doc def\n";
    try expectFormat(nested_source, nested_expected);

    const ordinary = "(\"This ordinary string is deliberately kept byte-for-byte, even when it is much longer " ++
        "than the target formatting width and contains   repeated spaces.\")";
    try expectFormat(ordinary, ordinary ++ "\n");
}

test "doc-only prose keeps its prefix and preserves paragraphs and bullets" {
    const source =
        "(: \"  First prose line that continues softly across\n" ++
        "      physical source lines and is long enough to need canonical wrapping in the formatter output.\n\n" ++
        "      - One bullet whose continuation is also folded into the same logical bullet item.\n" ++
        "        More words for that item.\n" ++
        "      - Two.\")\n" ++
        "(1)\n" ++
        "`documented def\n";
    const formatted = try formatter.format(allocator, source);
    defer allocator.free(formatted);
    try std.testing.expect(std.mem.startsWith(u8, formatted, "### def documented\n(: \"First prose line"));
    try std.testing.expect(std.mem.indexOf(u8, formatted, "\n    - One bullet") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "\n    - Two.\")") != null);
    var lines = std.mem.splitScalar(u8, formatted, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(line.len <= formatter.max_width);
    }
    const repeated = try formatter.format(allocator, formatted);
    defer allocator.free(repeated);
    try std.testing.expectEqualStrings(formatted, repeated);

    const executable = try std.fmt.allocPrint(allocator, "{s} `documented doc", .{formatted});
    defer allocator.free(executable);
    try support.expectStack(
        executable,
        "\"First prose line that continues softly across physical source lines and is long enough to need " ++
            "canonical wrapping in the formatter output.\\n\\n- One bullet whose continuation is also folded " ++
            "into the same logical bullet item. More words for that item.\\n- Two.\"",
    );
}

test "a docstring paragraph whose lines start at different columns keeps its lines" {
    const source =
        "(x -- x :\n" ++
        "   \"Prose folds\n" ++
        "    as before.\n\n" ++
        "    Ex:\n" ++
        "      1  2 +\n" ++
        "    3\n\n" ++
        "        [a\n" ++
        "         b]\n\n" ++
        "    - A bullet\n" ++
        "      continues.\")\n" ++
        "(dup)\n" ++
        "`laid-out def\n";
    const expected =
        "### def laid-out\n" ++
        "(x -- x :\n" ++
        " \"Prose folds as before.\n" ++
        "\n" ++
        "  Ex:\n" ++
        "    1  2 +\n" ++
        "  3\n" ++
        "\n" ++
        "      [a\n" ++
        "       b]\n" ++
        "\n" ++
        "  - A bullet continues.\")\n" ++
        "(dup)\n" ++
        "`laid-out def\n";
    try expectFormat(source, expected);

    const executable = try std.fmt.allocPrint(allocator, "{s} `laid-out doc", .{expected});
    defer allocator.free(executable);
    try support.expectStack(
        executable,
        "\"Prose folds as before.\\n\\nEx:\\n  1  2 +\\n3\\n\\n    [a\\n     b]\\n\\n- A bullet continues.\"",
    );
}

test "formatter rejects invalid source without evaluating valid source" {
    try std.testing.expectError(error.InvalidUtf8, formatter.format(allocator, &.{0xff}));
    try std.testing.expectError(error.InvalidSource, formatter.format(allocator, "(unclosed"));
    try expectFormat("{kind user msg \"not raised\"} raise", "{kind user msg \"not raised\"} raise\n");
}

test "formatting preserves parsed structure across the ordinary grammar" {
    try expectParseEquivalent(
        "1, 2 (|x y| x y [1 {2 \\newline}] # keep this comment\n" ++
            "          (3 4)) quoted \"literal   bytes\"",
    );
}

/// Forwards allocation and free but never resizes in place. The formatter's
/// arena grows its first node through the backing allocator, and whether the
/// host can extend a large mapping in place varies from run to run on Linux,
/// which changes the allocation count the injection sweep depends on.
const FixedBlocks = struct {
    parent: std.mem.Allocator,

    fn allocator(self: *FixedBlocks) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FixedBlocks = @ptrCast(@alignCast(raw));
        return self.parent.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *FixedBlocks = @ptrCast(@alignCast(raw));
        self.parent.rawFree(memory, alignment, ra);
    }
};

fn formatterAllocationProbe(failing_backing: std.mem.Allocator) !void {
    var fixed: FixedBlocks = .{ .parent = failing_backing };
    const failing = fixed.allocator();
    const output = try formatter.format(
        failing,
        "((value -- value : \"Documentation that exercises normalized prose.\") " ++
            "(dup) `x def) `m @defm",
    );
    failing.free(output);
}

test "formatter reports every allocation failure without leaking" {
    try std.testing.checkAllAllocationFailures(allocator, formatterAllocationProbe, .{});
}

test "formatter handles the reader's maximum nesting without host recursion" {
    const depth = 10_000;
    const source = try allocator.alloc(u8, depth * 2 + 1);
    defer allocator.free(source);
    @memset(source[0..depth], '(');
    source[depth] = '1';
    @memset(source[depth + 1 ..], ')');
    const formatted = try formatter.format(allocator, source);
    defer allocator.free(formatted);
    try std.testing.expectEqual(source.len + 1, formatted.len);
    try std.testing.expectEqualSlices(u8, source, formatted[0..source.len]);
    try std.testing.expectEqual(@as(u8, '\n'), formatted[formatted.len - 1]);
}

test "formatter synthesizes and normalizes module navigation headers" {
    // A registration gets a header under the same rules as a definition, and
    // the body keeps the definition headers that its own definitions get.
    const registration = "((1) `x def) `stats @defm\n";
    const headed = "### module stats\n(\n ### def x\n (1) `x def) `stats @defm\n";
    try expectFormat(registration, headed);
    // The formatter does not trust a stale header. It rewrites the header from
    // the registration itself.
    try expectFormat("### module wrong\n" ++ registration, headed);
    // An attached comment stays below the header exactly as it does for a
    // definition.
    const commented = "# a counter\n((1 +) `tick def) `counter @defm\n";
    try expectFormat(commented, "### module counter\n# a counter\n(\n ### def tick\n (1 +) `tick def) `counter @defm\n");
    // A body built with `cat` is ordinary composition rather than a
    // registration. Therefore it gets no module navigation header, and the
    // formatter formats it as the independent forms that the program
    // evaluates.
    const composed = "[1] ((1) `x def) cat `legacy @defm\n";
    try expectFormat(
        composed,
        "[1]\n(\n ### def x\n (1) `x def) cat `legacy @defm\n",
    );
    // A computed name gets no header, matching def's rule.
    try expectFormat(
        "((1) `x def) chosen-name @defm\n",
        "(\n ### def x\n (1) `x def) chosen-name @defm\n",
    );
    // The formatter creates or rewrites a header only where it recognizes a
    // registration. Above any other expression, the text stays an ordinary
    // comment. It does not become a navigation header for a definition that
    // the file does not contain.
    try expectFormat(
        "### module stats\n((1) `x def) @attempt\n",
        "### module stats\n(\n ### def x\n (1) `x def) @attempt\n",
    );
    try expectParseEquivalent(registration);
    try expectParseEquivalent(commented);
    try expectParseEquivalent(composed);
}

test "formatter: synthesizes and normalizes test navigation headers" {
    const source = "((1) `works test) `suite @defm\n";
    const expected =
        "### module suite\n(\n" ++
        " ### test works\n" ++
        " (1) `works test) `suite @defm\n";
    try expectFormat(source, expected);
    try expectFormat(
        "### module stale\n(\n ### test stale\n (1) `works test) `suite @defm\n",
        "### module suite\n(\n ### test works\n (1) `works test) `suite @defm\n",
    );
    try expectFormat(
        "# test stale\n(1) `works test\n",
        "### test works\n(1) `works test\n",
    );
    // A test-looking comment is navigation only for a test declaration. For
    // an ordinary definition it remains user text and the real definition
    // receives its own synthesized header.
    try expectFormat(
        "### test stale\n(1) `value def\n",
        "### test stale\n\n### def value\n(1) `value def\n",
    );
    try expectFormat(
        "(# test stale\n (1) `value def) `ordinary @defm\n",
        "### module ordinary\n(\n ### def value\n # test stale\n (1) `value def) `ordinary @defm\n",
    );
}

test "formatter keeps a ragged first documentation paragraph stable" {
    try expectFormat(
        "(x -- y : \"\n    first\n      second\")\n[] `f def\n",
        "### def f\n(x -- y :\n \"\n  first\n    second\")\n[] `f def\n",
    );
}

test "formatter handles a module registration after a comment in a nested sequence" {
    const formatted = try formatter.format(allocator, "(\n# note\n() `m @defm\n)");
    defer allocator.free(formatted);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "### module m") != null);
    try expectParseEquivalent("(\n# note\n() `m @defm\n)");
}

test "formatter is idempotent for a nested module header" {
    const first = try formatter.format(allocator, "(\n# note\n() `m @defm\n)");
    defer allocator.free(first);
    const second = try formatter.format(allocator, first);
    defer allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
}
