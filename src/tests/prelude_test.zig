const std = @import("std");
const support = @import("kernel_test_support.zig");
const prelude = @import("../prelude.zig");
const prims = @import("../prims.zig");
const env = @import("../env.zig");
const modules = @import("../modules.zig");
const spans = @import("../spans.zig");
const intern = @import("../intern.zig");
const heap = @import("../heap.zig");

test "embedded prelude exposes source bodies and derived dataflow" {
    try support.expectStacks(&.{
        // These cases do not extract the prelude's source bodies, because no
        // word extracts a published body. Each definition is instead checked
        // by its behavior, and wherever a test asserts a rendering, `see`
        // renders the stored body.
        .{ .name = "pack", .source = "1 2 3 4 4 pack", .expected = "[1 2 3 4]" },
        .{ .name = "collect", .source = "9 (1 2 3 +) collect", .expected = "9 [1 5]" },
        .{
            .name = "migrated stack and quotation words",
            .source = "1 2 over (1) (2) cat apply 4 7 (1 +) dip 42 str",
            .expected = "1 2 1 1 2 5 7 \"42\"",
        },
        .{
            .name = "three-value stack shuffles",
            .source = "1 2 3 rollup 4 5 6 rolldown",
            .expected = "3 1 2 5 6 4",
        },
        .{ .name = "two-value stack copy", .source = "1 2 dup2", .expected = "1 2 1 2" },
        .{
            .name = "migrated numeric words",
            .source = "7 3 mod -2 neg -2 abs 2 3 not= 2 2 not= 2 3 <= 3 2 <= " ++
                "3 2 >= 2 3 >= 1 0 and 1 0 or",
            .expected = "1 2 2 1 0 1 0 1 0 0 1",
        },
        .{
            .name = "migrated sequence and dictionary words",
            .source = "[1 2 3] first [1 2 3] rest [1 2 3] reverse " ++
                "[1 2 1 3 2] distinct {a 1 b 2} dict.vals",
            .expected = "1 [2 3] [3 2 1] [1 2 3] [1 2]",
        },
        .{ .name = "partition", .source = "[1 2 3 4] (2 >) partition", .expected = "[3 4] [1 2]" },
        .{ .name = "aggregates", .source = "[1 2 3] sum [1 2 3] product", .expected = "6 6" },
        .{
            .name = "sum starts from its first element",
            .source = "[] sum [7] sum [-0.0] sum [-0.0 -0.0] sum [[1 2] [3 4]] sum [[1.5 -0.0] [2.0 -0.0]] sum",
            .expected = "0 7 -0.0 -0.0 [4 6] [3.5 -0.0]",
        },
        .{
            .name = "product starts from its first element",
            .source = "[] product [7] product [1.5 -0.0] product [[1 2] [3 4]] product",
            .expected = "1 7 -0.0 [3 8]",
        },
        .{ .name = "find", .source = "[2 3 2] 3 find [2 3 2] 9 find (foo) dup first find", .expected = "1 3 0" },
        .{
            .name = "at-path",
            .source = "[[10 20] [30 40]] [1 0] at-path " ++
                "{users ({name \"Ada\"} {name \"Lin\"})} [users 1 name] at-path " ++
                "42 [] at-path",
            .expected = "30 \"Lin\" 42",
        },
        .{
            .name = "wrapped values are data",
            .source = "(foo) first wrap apply 42 wrap apply [1 2] wrap apply",
            .expected = "foo 42 [1 2]",
        },
        .{
            .name = "wrapped representation",
            .source = "(foo) first wrap first dup type 42 wrap first type",
            .expected = "foo symbol int",
        },
        .{
            .name = "partial application",
            .source = "3 (2 *) cons apply (foo) first (type) cons apply",
            .expected = "6 symbol",
        },
        .{
            .name = "quotation with initial values",
            .source = "[2 3] (+) cat apply (type) first 7 pair (pop type) cat apply",
            .expected = "5 symbol",
        },
        .{
            .name = "attempts tasks and modules",
            .source = "(42) @attempt (2 3 +) @attempt " ++
                "(2 3 +) @spawn task.await (0 0 /) @attempt result.ok? " ++
                "(2 3 +) @attempt (2 3 +) @spawn task.await match? " ++
                "(4 5 + `sum set) `summed @defm summed.sum",
            .expected = "{ok [42]} {ok [5]} {ok [5]} 0 1 9",
        },
        .{ .name = "results", .source = "(2 3 +) @attempt result.ok? (2 3 +) @attempt result.or-raise (missing) @attempt 9 result.or-default", .expected = "1 [5] 9" },
        .{
            .name = "cleaves",
            .source = "1 2 nip 3 (1 +) above 3 (1 +) (2 *) bi 3 (1 +) (2 *) (1 -) tri " ++
                "2 3 (1 +) both 2 3 (+) (*) bi 2 3 (+) (*) (-) tri " ++
                "3 [(1 +) (2 *) (1 -)] cleave 3 [] cleave `w [(type) ()] cleave " ++
                "2 3 [(+) (pop)] cleave 2 3 [(pop) (+)] cleave 1 2 3 [(+ +) (* *)] cleave [(7) (8)] cleave " ++
                "2 3 (+) above `w 4 (pop type) above (type) dip 1 2 3 (10 +) dip2",
            .expected = "2 4 3 4 6 4 6 2 3 4 5 6 5 6 -1 4 6 2 3 symbol 5 5 6 6 7 8 5 2 3 symbol symbol 4 11 2 3",
        },
        .{
            .name = "cleaves keep a quoted symbol input quoted",
            .source = "(`m) first [()] cleave wrap apply (`m) first [(type)] cleave",
            .expected = "m symbol",
        },
        .{
            .name = "derived control and scalar",
            .source = "1 (0 >) (pop 7) when 0 (0 >) (8) when 0 (0 >) (pop 9) unless 1 (0 >) (10) unless " ++
                "3 [1 (10) 3 (30) (90)] case (foo) first [foo (70) (90)] case " ++
                "-5 signum 0 signum 3 signum 5 1 4 clamp",
            .expected = "7 0 9 1 30 70 -1 0 1 4",
        },
        .{
            .name = "case-with dispatches on a key and keeps the subject",
            .source = "{type b v 5} [a (pop 1) b (`v at) (pop 0)] (`type at) case-with " ++
                "{type z} [a (pop 1) (nip)] (`type at) case-with " ++
                "7 [1 (10 +) (0 *)] (2 mod) case-with",
            .expected = "5 z 17",
        },
        .{
            .name = "sequence construction",
            .source = "[1 2 3] last 7 wrap 7 8 pair 1 2 3 3 pack [1 2] 3 append " ++
                "[1 2 3] uncons [1 2 3] unappend [] empty? [1] empty? " ++
                "[1 2] [3 4] zip [3 1 2] dup grade at",
            .expected = "                                                ([1 3]\n" ++
                "3 [7] [7 8] [1 2 3] [1 2 3] 1 [2 3] [1 2] 3 1 0  [2 4]) [1 2 3]",
        },
        .{
            .name = "selection and aggregation",
            .source = "{a 1 b 2} dict.pairs [1 2 3 4] (2 >) filter [0 0 1] (0 >) any? " ++
                "[1 1 0] (0 >) all? [1 2 3] mean",
            .expected = "((`a 1) (`b 2)) [3 4] 1 0 2.0",
        },
        .{
            .name = "exact dictionary keys",
            .source = "{a 1 b 2} [b a] dict.keys-exactly? " ++
                "{a 1} [a b] dict.keys-exactly? {a 1 b 2} [a] dict.keys-exactly? " ++
                "{a 1 b 2} [a a] dict.keys-exactly?",
            .expected = "1 0 0 0",
        },
        .{
            .name = "custom lexicographic comparison stops at the first difference",
            .source = "[1 a] [2 b] (- signum) lex-cmp-with",
            .expected = "-1",
        },
        .{
            .name = "custom lexicographic comparison orders an equal prefix by length",
            .source = "[1 2] [1 2 3] (cmp) lex-cmp-with [1 2] [1 2] (- signum) lex-cmp-with " ++
                "[[1] [2]] [[1] [3]] (cmp) lex-cmp-with [] [1] (pop pop 9) lex-cmp-with",
            .expected = "-1 0 -1 -1",
        },
        .{
            .name = "fold1 reduces from the first element through any quotation",
            .source = "[[1 2] [3 4]] (+) fold1 [\"a\" \"b\" \"c\"] (swap \"-\" cat swap cat) fold1",
            .expected = "[4 6] \"a-b-c\"",
        },
        .{
            .name = "cyclic rotation",
            .source = "[10 20 30 40] 1 rotate [10 20 30 40] -1 rotate " ++
                "[10 20 30 40] 6 rotate [] 3 rotate \"hello\" 2 rotate [1 2 3] 0 rotate",
            .expected = "[20 30 40 10] [40 10 20 30] [30 40 10 20] () \"llohe\" [1 2 3]",
        },
        .{
            .name = "derived adverb combinators",
            .source = "\"abcdef\" 3 windows [12 13 11 17 14] 10 (-) each-prior " ++
                "[] 9 (+) each-prior [1 2 3] (+) fold1 [7] (+) fold1 " ++
                "[1 2 3] (+) scan1 [7] (+) scan1 1 5 (2 *) iterations 1 0 (2 *) iterations",
            .expected = "(\"abc\" \"bcd\" \"cde\" \"def\") [-2 -1 2 -6 3] () 6 7 [1 3 6] [7] [1 2 4 8 16 32] [1]",
        },
        .{
            .name = "cut-derived chunks and digit conversion",
            .source = "[0 1 2 3 4 5 6] 3 chunk [] 3 chunk \"abcde\" 2 chunk " ++
                "[1 0 1] 2 from-digits [[1 0] [0 1] [1 1]] 2 from-digits [1 2 3] [24 60 60] from-digits " ++
                "[] 2 from-digits 13 [2 2 2 2] to-digits 3723 [24 60 60] to-digits -7 [10 10] to-digits " ++
                "300 [2 2] to-digits [5 3 255 -1] [2] 8 take to-digits 2 from-digits",
            .expected = "([0 1 2] [3 4 5] [6]) () (\"ab\" \"cd\" \"e\") 5 [5 3] 3723 0 [1 1 0 1] [1 2 3] [9 3] [0 0] " ++
                "[5 3 255 255]",
        },
        .{
            .name = "chunk and digit conversion at the integer boundaries",
            .source = "[1] 9223372036854775807 chunk 1 [9223372036854775807] to-digits " ++
                "-9223372036854775808 [10] to-digits 9223372036854775807 [10 10] to-digits " ++
                "-9223372036854775808 [9223372036854775807 9223372036854775807] to-digits",
            .expected = "([1]) [1] [2] [0 7] [9223372036854775805 9223372036854775806]",
        },
        .{
            .name = "state iteration combinators",
            .source = "3 (0 >) (1 -) while-values 100 (2 div) converges " ++
                "100 (2 div) converge 0 (1 + 3 mod) converges 1 (0 +) converges",
            .expected = "[3 2 1 0] [100 50 25 12 6 3 1 0] 0 [0 1 2] [1]",
        },
    });
}

test "all embedded vocabulary entries expose nonempty documentation" {
    const names = [_][]const u8{
        "first",        "wrap",         "dip",       "over",
        "rollup",       "rolldown",     "mod",       "neg",
        "abs",          "not=",         "<=",        ">=",
        "and",          "or",           "nip",       "dip2",
        "both",         "when",         "unless",    "case",
        "signum",       "clamp",        "last",      "pair",
        "pack",         "append",       "rest",      "reverse",
        "uncons",       "unappend",     "empty?",    "zip",
        "lex-cmp-with", "distinct",     "at-path",   "filter",
        "partition",    "any?",         "all?",      "sum",
        "product",      "mean",         "fail",      "find",
        "set",          "setp",         "assert",    "rotate",
        "windows",      "each-prior",   "fold1",     "scan1",
        "iterations",   "while-values", "converges", "converge",
        "chunk",        "from-digits",  "to-digits", "collect",
        "dup2",         "case-with",
    };
    for (names) |name| {
        const source = try std.fmt.allocPrint(
            std.testing.allocator,
            "`{s} doc len 0 >",
            .{name},
        );
        defer std.testing.allocator.free(source);
        try support.expectStack(source, "1");
    }
}

fn expectInvalidPrelude(source: []const u8) !void {
    const allocator = std.testing.allocator;
    var host = heap.HostOwner.init(allocator);
    defer host.cleanup().drain();
    var environment, var building = try env.Env.initBuilding(&host);
    defer environment.deinit();
    try prims.install(&building);
    var registry = try modules.Registry.init(host.cleanup(), environment.claimCells());
    defer registry.deinit();
    var archive_owner = try spans.SpanArchiveOwner.init(&host);
    defer archive_owner.deinit();
    var cancelled: std.atomic.Value(bool) = .init(false);
    try std.testing.expectError(error.InvalidPrelude, prelude.installSource(
        host.cleanup(),
        &building,
        &registry,
        &archive_owner,
        &cancelled,
        "invalid-prelude.ecl",
        source,
    ));
    // A failed prelude leaves core unsealed: it still accepts a definition.
    const definition = try env.Definition.create(allocator, .{ .builtin = stillWritable }, .{ .root = .core });
    try building.corePublisher().publish(try intern.internNamespace("still-writable"), definition);
}

fn stillWritable(_: *@import("../machine.zig").Fiber) @import("../machine.zig").MachineError!void {}

test "bootstrap rejects malformed failing and unbalanced source" {
    try expectInvalidPrelude("(");
    try expectInvalidPrelude("missing");
    try expectInvalidPrelude("1");
}

test "embedded definitions retain provenance and deferred words stay absent" {
    try support.expectErrors(&.{
        .{
            .name = "prelude provenance",
            .source = "1 1 case",
            .kind = "type",
            .word = "raise",
            .data = &.{.{ .name = "source", .expected = .{ .string = "prelude.ecl" } }},
        },
        .{
            .name = "a prelude helper reports its caller",
            .source = "\"boom\" fail",
            .kind = "user",
            .word = "raise",
            .data = &.{
                .{ .name = "source", .expected = .{ .string = "<kernel-test>" } },
                .{ .name = "line", .expected = .{ .int = 1 } },
                .{ .name = "col", .expected = .{ .int = 8 } },
            },
        },
        .{ .name = "pp moved to io", .source = "1 pp", .kind = "undefined-word", .word = "pp" },
        .{ .name = "print moved to io", .source = "\"x\" print", .kind = "undefined-word", .word = "print" },
        .{ .name = "inspect moved to io", .source = "1 inspect", .kind = "undefined-word", .word = "inspect" },
        .{ .name = "no ambient lines", .source = "\"x\" lines", .kind = "undefined-word", .word = "lines" },
        .{ .name = "prin moved to io", .source = "\"x\" prin", .kind = "undefined-word", .word = "prin" },
        .{ .name = "no ambient slurp", .source = "slurp", .kind = "undefined-word", .word = "slurp" },
        .{ .name = "no ambient spit", .source = "spit", .kind = "undefined-word", .word = "spit" },
        .{ .name = "getenv needs a name", .source = "getenv", .kind = "underflow", .word = "getenv" },
        .{
            .name = "stdin moved to io",
            .source = "stdin",
            .kind = "undefined-word",
            .word = "stdin",
        },
        .{ .name = "result.or-raise identity", .source = "(missing) @attempt result.or-raise", .kind = "undefined-word", .word = "missing" },
        .{
            .name = "execute runs a symbol a quotation pushes",
            .source = "(foo) first (execute 7) cons apply",
            .kind = "undefined-word",
            .word = "foo",
        },
        .{ .name = "case shape", .source = "1 [] case", .kind = "shape" },
        .{ .name = "case type", .source = "1 2 case", .kind = "type" },
        .{ .name = "cleave type", .source = "1 2 cleave", .kind = "type" },
        .{ .name = "bi type", .source = "1 (1 +) 2 bi", .kind = "type" },
        .{ .name = "bi underflow", .source = "(1 +) bi", .kind = "underflow" },
        .{ .name = "tri type", .source = "1 () 2 () tri", .kind = "type" },
        .{ .name = "cleave validates before running", .source = "1 [(missing) 2] cleave", .kind = "type" },
        .{ .name = "at-path propagates lookup failure", .source = "{a [1]} [a 4] at-path", .kind = "domain", .word = "at" },
        .{ .name = "pack negative", .source = "1 -1 pack", .kind = "domain", .word = "times" },
        .{ .name = "pack type", .source = "1 1.0 pack", .kind = "type", .word = "times" },
        .{ .name = "pack underflow", .source = "1 2 pack", .kind = "underflow", .word = "cons" },
        .{ .name = "chunk size zero", .source = "[1 2] 0 chunk", .kind = "domain" },
        .{ .name = "to-digits radix zero", .source = "1 [2 0] to-digits", .kind = "domain" },
        .{ .name = "to-digits float radix", .source = "1 [2.5] to-digits", .kind = "domain" },
        .{ .name = "to-digits symbol radix", .source = "1 [a] to-digits", .kind = "domain" },
    });
}

test "embedded definitions retain core resolution under session shadowing" {
    // `wrap` is `(() cons)`, and its words were written in core. Therefore a
    // session definition of `cons` shadows the name for session code, but it
    // does not change what an existing definition that uses `wrap` does.
    try support.expectStack("(pop pop 42) `cons def 1 wrap", "[1]");
    try support.expectStack("(1 wrap) `first-defined def (pop pop 42) `cons def first-defined", "[1]");
    // A word written in the session does resolve to the session's definition.
    // Lookup is still late-bound; the only difference is the root that each
    // word occurrence resolves in.
    try support.expectStack("(pop pop 42) `cons def 1 [] cons", "42");
    // To make `wrap` use the new `cons`, a program redefines `wrap` itself. The
    // new body is a session definition, so its words resolve in the session,
    // and it shadows the prelude's `wrap` for session callers.
    try support.expectStack("(pop pop 42) `cons def (() cons) `wrap def 1 wrap", "42");
    // A quotation's words resolve in the root where the quotation was written.
    // Therefore a quotation that session code passes to a combinator reaches
    // the session's definitions, not core's.
    try support.expectStack("(pop pop 42) `+ def 0 [1 2 3] (+) fold", "42");
    try support.expectStack("(7) `mine def [1 2] (pop mine) each", "[7 7]");
}

test "embedded quotation literals retain core resolution under session shadowing" {
    // `all?` is `(|l q| l q each 1 (and) fold)`. Its own `(and)` was written
    // in the prelude, so a session `and` cannot reach it.
    try support.expectStack("(pop pop 42) `and def [1 1] (1 =) all?", "1");
    // `over` is `(swap dup (swap) dip)`, so a session `swap` cannot reach its
    // words either.
    try support.expectStack("(pop pop 99) `swap def 1 2 over", "1 2 1");
    // The caller's quotation is unaffected: `all?` passes `each` the predicate
    // that the session wrote, and the predicate's words still resolve in the
    // session.
    try support.expectStack("(1 =) `one? def [1 1] (one?) all?", "1");
    // To make `all?` use the new `and`, a program redefines `all?` itself. The
    // replacement is a session definition, so its words resolve in the session.
    try support.expectStack("(pop pop 42) `and def (|l q| l q each 1 swap (and) fold) `all? def [1 1] (1 =) all?", "42");
}
