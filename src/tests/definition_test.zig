const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const intern = @import("../intern.zig");
const session = @import("../session.zig");
const support = @import("kernel_test_support.zig");

fn expectOk(runtime: *session.Session, source: []const u8) !void {
    switch (try runtime.runUnit("definition-test.ecl", source)) {
        .ok => {},
        .incomplete => return error.UnexpectedIncomplete,
        .err => |failure| {
            defer runtime.release(failure);
            var rendered = try runtime.renderValue(failure);
            defer rendered.deinit();
            std.log.err("unexpected language error: {s}", .{rendered.bytes()});
            return error.UnexpectedLanguageError;
        },
    }
}

fn expectErrorContains(runtime: *session.Session, source: []const u8, text: []const u8) !void {
    const failure = switch (try runtime.runUnit("definition-test.ecl", source)) {
        .err => |item| item,
        .ok, .incomplete => return error.ExpectedLanguageError,
    };
    defer runtime.release(failure);
    var rendered = try runtime.renderValue(failure);
    defer rendered.deinit();
    try std.testing.expect(std.mem.indexOf(u8, rendered.bytes(), text) != null);
}

test "call sites resolve against the current definitions, core shadowing included" {
    try support.expectStack(
        "1 `cached-value set (cached-value) `probe def " ++
            "probe probe 2 `cached-value set probe cached-value " ++
            "(4 dup +) `core-probe def core-probe core-probe " ++
            "(10) `dup def core-probe dup",
        "1 1 2 2 8 8 14 10",
    );
}

test "definition annotations support all top-level forms and dynamic data" {
    try support.expectStack(
        "(1) `plain def " ++
            "(-- out) (2) `effect-only def " ++
            "(: \"Documented.\") (3) `doc-only def " ++
            "(x -- y : \"Square a numeric value.\") (dup *) `square def " ++
            "(: \"Built as data.\") `annotation set " ++
            "annotation (5) `dynamic def " ++
            "plain effect-only doc-only 4 square dynamic " ++
            "`doc-only doc `square doc `dynamic doc",
        "1 2 3 16 5 \"Documented.\" \"Square a numeric value.\" \"Built as data.\"",
    );
    try support.expectErrors(&.{
        .{ .name = "no documentation", .source = "(-- x) (1) `x def `x doc", .kind = "domain", .word = "doc" },
        .{ .name = "missing binding", .source = "`absent doc", .kind = "undefined-word", .word = "absent" },
    });
    try support.expectStack(
        "(a -- b c : \"Reflective only.\") (dup +) `top-level-lie def 4 top-level-lie",
        "8",
    );
}

test "every primitive exposes meaningful reflective documentation" {
    const names = [_][]const u8{
        "dup",            "swap",           "pop",      "over",       "rollup",      "rolldown",
        "cons",           "match?",         "type",     "parse",      "chars",       "bytes",
        "symbol",         "intern",         "int",      "float",      "char",        "@attempt",
        "raise",          "args",           "exit",     "dip",        "apply",       "if",
        "while",          "times",          "cond",     "each",       "zip-with",    "for",
        "fold",           "scan",           "stencil",  "unfold",     "infra",       "def",
        "set",            "defp",           "setp",     "test",       "tests",       "@test",
        "effect",         "exports",        "doc",      "see",        "@defm",       "import",
        "words",          "@load",          "@spawn",   "task.await", "task.cancel", "task.pending",
        "task.await-any", "task.await-for", "@each",    "+",          "-",           "*",
        "/",              "div",            "mod",      "pow",        "atan2",       "min",
        "max",            "=",              "not=",     "<",          ">",           "<=",
        ">=",             "and",            "or",       "neg",        "abs",         "sqrt",
        "floor",          "ceil",           "round",    "exp",        "log",         "sin",
        "cos",            "not",            "at",       "where",      "first-where", "in?",
        "raze",           "cat",            "take",     "drop",       "reverse",     "first",
        "rest",           "range",          "shape",    "len",        "flip",        "reshape",
        "cmp",            "grade",          "distinct", "group",      "put",         "update",
        "del",            "str",            "band",     "bor",        "bxor",        "bsl",
        "bsr",            "bnot",           "stack",    "cut",        "+%",          "-%",
        "*%",             "bytes?",
    };
    var source = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer source.deinit();
    var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer expected.deinit();
    try source.writer.writeAll(
        "`over doc \"Copy the value beneath the top of the stack onto the top.\" match? ",
    );
    try expected.writer.writeByte('1');
    for (names) |name| {
        try source.writer.print("`{s} doc len 0 > ", .{name});
        try expected.writer.writeAll(" 1");
    }

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, source.written());
    var display = try runtime.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings(expected.written(), display.bytes());
    try expectOk(&runtime, "`uncons see `apply see");
    try std.testing.expectEqualStrings(
        "(list -- first rest : \"Split a nonempty `list` into its first element and remaining elements.\")\n(dup first swap rest) `uncons def\n" ++
            "(quotation -- ... : \"Run `quotation` on the current stack.\") <primitive>\n",
        output.written(),
    );
}

test "effect returns a binding's declared effect, or () when it declares none" {
    // `bare` is defined first, because a list left by an earlier `effect`
    // would be taken as its optional annotation.
    try support.expectStack(
        "(1) `bare def " ++
            "(x -- y : \"Square.\") (dup *) `square def " ++
            "(--) (1 pop) `quiet def " ++
            "`+ effect `dict.get effect `hash.sha256 effect " ++
            "`square effect `quiet effect `bare effect `def effect",
        "(x y -- z) (dict key default -- value) (bytes -- lowercase-hex) (x -- y) (--) () (... body name --)",
    );
}

test "nested effects describe quotation elements, labelled or bare" {
    try support.expectStack(
        "(xs (a -- b) -- ys) (pop) `apply-one def " ++
            "(l (q: ... a -- ...) -- l) (pop) `rows def " ++
            "(b (then: -- ...) (else: -- ...) -- ...) (pop pop) `choose def " ++
            "`apply-one effect `rows effect `choose effect `each effect `unfold effect",
        "(xs (a -- b) -- ys) (l (q: ... a -- ...) -- l) (b (then: -- ...) (else: -- ...) -- ...) " ++
            "(collection (q: a -- b) -- collection) " ++
            "(state (predicate: state -- bool) (step: state -- state item) -- state list)",
    );
}

test "a before-row row makes named inputs a minimum and leaves the result depth unchecked" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // `... n` consumes n values beneath its count, and any number of values
    // may remain below them.
    try expectOk(&runtime, "((... n -- list) (pack) `gather def " ++
        "(a ... b -- c) (pop pop pop) `squeeze def) `rows @defm " ++
        "1 2 3 2 rows.gather [2 3] match? swap 1 match? and " ++
        "4 5 6 7 rows.squeeze 4 match? and");
    var display = try runtime.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings("1", display.bytes());
    // A failed unit restores the stack it started with, so each case drops
    // the flag.
    try expectErrorContains(&runtime, "pop rows.gather", "declared 1 input, but found 0");
    try expectErrorContains(&runtime, "pop 1 rows.squeeze", "declared 2 inputs, but found 1");
}

test "an after-row row makes named outputs a minimum the boundary still checks" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "((a -- ... b) (dup dup) `spread def " ++
        "(a -- b ... c) () `same def " ++
        "(a -- ... b) (pop) `vanish def) `tails @defm " ++
        "1 tails.spread 3 pack [1 1 1] match?");
    var display = try runtime.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings("1", display.bytes());
    try expectErrorContains(&runtime, "1 tails.vanish", "declared (1 -- at least 1); seeded 2, observed 1");
    try expectErrorContains(&runtime, "pop 1 tails.same", "declared (1 -- at least 2); seeded 1, observed 1");
}

test "a nested effect is one element of a module word's checked arity" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(((a -- b) x -- y) (pop) `keep-first def) `elements @defm " ++
        "(1) 2 elements.keep-first (1) match?");
    var display = try runtime.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings("1", display.bytes());
    try expectErrorContains(
        &runtime,
        "(((a -- b) x -- y) (pop pop) `drop-both def) `lying @defm (1) 2 lying.drop-both",
        "declared (2 -- 1)",
    );
}

test "exports lists a module's public words" {
    try support.expectStack(
        "`tar exports " ++
            "`core exports (`effect match?) any? " ++
            "((1) `shown def (2) `hidden defp) `m @defm `m exports",
        "(`read `unpack) 1 (`shown)",
    );
    try support.expectErrors(&.{
        .{ .name = "unknown module", .source = "`no-such-module exports", .kind = "undefined-word", .word = "exports" },
        .{ .name = "invalid module name", .source = "`... exports", .kind = "domain", .word = "exports" },
    });
}

test "words lists the current namespace's own words" {
    try support.expectStacks(&.{
        .{ .name = "an empty session", .source = "words", .expected = "()" },
        .{
            .name = "session definitions and imports, sorted",
            .source = "(1) `zeta def (2) `alpha def `dict (get) import words",
            .expected = "(`alpha `get `zeta)",
        },
        .{
            .name = "an import shadowed by a session binding is listed once",
            .source = "(1 `hidden setp 2 `zebra set 3 `alpha set) `m @defm " ++
                "`m (alpha zebra) import 4 `zebra set words",
            .expected = "(`alpha `zebra)",
        },
        .{
            .name = "a module's own words, private included",
            .source = "((1) `shown def (2) `hidden defp (words) `listed def) `m @defm m.listed",
            .expected = "(`hidden `listed `shown)",
        },
    });
}

test "invocation effects: task words declare their contracts" {
    try support.expectStack(
        "`task.await effect `task.cancel effect `task.pending effect `task.await-any effect `task.await-for effect",
        "(task -- result) (task --) (-- tasks) (tasks -- index result) (task milliseconds -- result)",
    );
}

test "invocation effects: task completion precedes caller continuation" {
    try support.expectStack(
        "task.pending pop " ++
            "(7) @spawn dup task.await pop 0 task.await-for pop " ++
            "(8) @spawn dup pair task.await-any pop pop " ++
            "((1) () while) @spawn dup task.cancel task.await pop " ++
            "(( -- result ) ((9) @spawn task.await) `wait def) `nested @defm " ++
            "nested.wait pop 42",
        "42",
    );
    try support.expectErrors(&.{
        // A standard-library word has no effect check at its invocation
        // boundary, so too few values cause the builtin's own underflow.
        .{ .name = "entry underflow", .source = "task.await", .kind = "underflow", .word = "task.await" },
        .{ .name = "primitive failure", .source = "3 task.await", .kind = "type", .word = "task.await" },
        .{ .name = "driver failure", .source = "[3] task.await-any", .kind = "type", .word = "task.await-any" },
    });
}

test "module annotations retain contracts documentation qualification and shadowing" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(" ++
        "(-- n : \"Public module word.\") (1) `public def " ++
        "(-- n : \"Private module word.\") (2) `private defp " ++
        "(-- text : \"Expose private documentation.\") (`private doc) `private-doc def" ++
        ") `m @defm " ++
        "`m (public) import `public doc \"Public module word.\" match? " ++
        "m.private-doc \"Private module word.\" match? " ++
        "(-- n : \"Session shadow.\") (9) `public def " ++
        "`public doc \"Session shadow.\" match? " ++
        "`m.public doc \"Public module word.\" match?");
    var display = try runtime.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings("1 1 1 1", display.bytes());
    try expectErrorContains(&runtime, "`m.private doc", "kind undefined-word");
    // A module word with only documentation is one of the four legal forms,
    // and reflection reports its documentation.
    try expectOk(&runtime, "((: \"Documentation only.\") (1) `f def) `docs @defm " ++
        "`docs.f doc \"Documentation only.\" match? pop");
    try expectErrorContains(&runtime, "((a -- b c : \"An intentionally false contract.\") (dup +) `f def) `lies @defm 1 lies.f", "kind contract");
}

test "contracts: a module call is checked by where its word was written" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // Written in the session, `m.lies` is checked even when module code
    // applies it.
    try expectErrorContains(&runtime, "((a -- b c : \"False.\") (dup +) `lies def (apply) `run def) `m @defm " ++
        "1 (m.lies) m.run", "kind contract");
    // Written in the module, `lies` is not checked even when the session
    // applies the quotation holding it.
    try expectOk(&runtime, "((a -- b c : \"False.\") (dup +) `lies def ((lies)) `q def) `n @defm 1 n.q apply 2 = " ++
        "{kind user msg \"an unchecked call ran\"} assert");
}

test "multiline documentation is normalized and see prints annotation and canonical body" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(x -- y : \"Square a numeric value.\") (dup *) `square def " ++
        "(: \"Only docs.\") (42) `answer def " ++
        "(: \"  First line wraps\n    softly.\n\n  - One\n    continues\n  - Two.\") (1) `multiline def " ++
        "`multiline doc \"First line wraps softly.\n\n- One continues\n- Two.\" match? " ++
        "`square see `answer see `multiline see");
    try std.testing.expectEqual(@as(i64, 1), runtime.stackItems()[0].int);
    // `see` writes documentation as prose: its paragraph and item breaks are
    // real line breaks, not the `\n` escapes that the canonical string
    // rendering prints.
    try std.testing.expectEqualStrings(
        "(x -- y : \"Square a numeric value.\") (dup *) `square def\n" ++
            "(: \"Only docs.\") (42) `answer def\n" ++
            "(:\n \"First line wraps softly.\n\n- One continues\n- Two.\") (1) `multiline def\n",
        output.written(),
    );
}

test "see prints the binding form that recreates each kind of binding" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(1) helper `checked def `checked see " ++
        "((1) `shown def (2) `hidden defp (`hidden see) `show-hidden def) `m @defm m.show-hidden " ++
        "`m (shown) import `shown see " ++
        "(`m (shown) importp (`shown see) `show-import def) `n @defm n.show-import " ++
        "`core.uncons see");
    try std.testing.expectEqualStrings(
        "(1) helper `checked def\n" ++
            "(2) `hidden defp\n" ++
            "`m (shown) import\n" ++
            "`m (shown) importp\n" ++
            "(list -- first rest : \"Split a nonempty `list` into its first element and remaining elements.\")\n(dup first swap rest) `uncons def\n",
        output.written(),
    );
    // The printed text, read back in a new session, recreates a binding that
    // behaves like the original.
    output.clearRetainingCapacity();
    try expectOk(&runtime, "(n -- n) (|x| x 1 2 + +) `add-three def `add-three see");
    const recreated = try std.mem.concat(std.testing.allocator, u8, &.{ output.written(), "1 add-three `add-three effect" });
    defer std.testing.allocator.free(recreated);
    try support.expectStack(recreated, "4 (n -- n)");
}

test "see retains source locals while execution uses their lowered body" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();

    // Define and reflect in separate submissions, so that the definition, and
    // not the input that has already been retired, must own the shared source
    // slice.
    try expectOk(&runtime, "(n -- n : \"Increment.\") (|x| x 1 +) `inc def");
    try expectOk(&runtime, "`inc see");
    try std.testing.expectEqualStrings(
        "(n -- n : \"Increment.\") (|x| x 1 +) `inc def\n",
        output.written(),
    );
}

test "redefinition and set replace behavior and clear metadata" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(-- n : \"Old metadata.\") (1) `lease-target def");
    try expectOk(&runtime, "(2) `lease-target def");
    try expectOk(&runtime, "lease-target 2 match?");
    try expectErrorContains(&runtime, "`lease-target doc", "kind domain");

    try expectOk(&runtime, "(-- n : \"Temporary.\") (3) `set-target def 9 `set-target set");
    try expectOk(&runtime, "set-target 9 match?");
    try expectErrorContains(&runtime, "`set-target doc", "kind domain");
}

test "recognized malformed annotations are domain errors" {
    try support.expectErrors(&.{
        .{ .name = "duplicate separator", .source = "(a -- b -- c) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "duplicate colon", .source = "(: \"a\" : \"b\") (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "separator after colon", .source = "(: \"a\" -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "nonword input", .source = "(1 -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "nonword output", .source = "(a -- 1) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "colon not first without effect", .source = "(a : \"doc\") (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "missing doc", .source = "(:) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "nonstring doc", .source = "(: 1) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "extra doc", .source = "(: \"a\" \"b\") (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "combined missing doc", .source = "(a -- b :) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "combined extra doc", .source = "(a -- b : \"a\" \"b\") (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "top-level label", .source = "(q: -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "label not first", .source = "(a (x q: -- y) -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "lone colon element", .source = "(a (: x -- y) -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "nested doc", .source = "(a (x -- y : \"d\") -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "nested without separator", .source = "(a (x y) -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "two nested after rows", .source = "(a (x -- ... y ...) -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "nonword nested element", .source = "(a (1 -- y) -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "two before rows", .source = "(... a ... -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "two after rows", .source = "(a -- ... b ...) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "two nested before rows", .source = "(a (... x ... -- y) -- b) (1) `x def", .kind = "domain", .word = "def" },
        .{ .name = "nesting too deep", .source = "(a ((((((((p -- q) -- r) -- s) -- t) -- u) -- v) -- w) -- x) -- b) (1) `x def", .kind = "domain", .word = "def" },
    });
}

test "nested and quoted markers remain body data" {
    try support.expectStack(
        "((-- :) `-- `:) `inert def inert " ++
            "(-- :) `markers set markers " ++
            "((-- :) `private-markers setp " ++
            "(-- value : \"Return private marker data.\") (private-markers) `get def) `m @defm m.get",
        "(-- :) -- : (-- :) (-- :)",
    );
}

test "reserved namespace names reject every binding surface but remain readable" {
    try support.expectErrors(&.{
        .{ .name = "definition", .source = "(1) `-- def", .kind = "domain", .word = "def" },
        // `set` is prelude sugar, so the reserved-name check raises from the
        // `def` that it calls, with `set` as the trace parent.
        .{ .name = "value", .source = "1 `: set", .kind = "domain", .word = "def" },
        .{ .name = "local separator", .source = "1 (|--| --)", .kind = "parse" },
        .{ .name = "local colon", .source = "1 (|:| :)", .kind = "parse" },
        // @defm validates its name before the body runs.
        .{ .name = "@defm", .source = "() `-- @defm", .kind = "domain", .word = "@defm" },
        // The exact name `core` is the core qualifier, so no registration may
        // use it. `core.utils` remains an ordinary module name.
        .{ .name = "@defm core", .source = "() `core @defm", .kind = "domain", .word = "@defm" },
        .{ .name = "public export", .source = "((-- x) (1) `-- def) `m @defm", .kind = "domain", .word = "def" },
        .{ .name = "private value", .source = "(1 `: setp) `m @defm", .kind = "domain", .word = "defp" },
        .{ .name = "unset is not a word", .source = "`x unset", .kind = "undefined-word", .word = "unset" },
        .{ .name = "undef is not a word", .source = "`x undef", .kind = "undefined-word", .word = "undef" },
        .{ .name = "undefm is not a word", .source = "`m undefm", .kind = "undefined-word", .word = "undefm" },
        .{ .name = "bare reserved word is readable", .source = "--", .kind = "undefined-word", .word = "--" },
    });
    try support.expectStack("`-- `: (-- :) `x:y", "-- : (-- :) x:y");
    try support.expectStack("(1) `name--part def (2) `name:part def name--part name:part", "1 2");

    try std.testing.expectError(
        error.InvalidName,
        intern.namespaceName(try intern.intern("--")),
    );
    try std.testing.expectError(
        error.InvalidName,
        intern.namespaceName(try intern.intern(":")),
    );
}

test "reflection over a long docstring is cancelled across turns" {
    const allocator = std.testing.allocator;
    var output_buffer: [256]u8 = undefined;
    var output = std.Io.Writer.Discarding.init(&output_buffer);
    var runtime_inputs10 = try runtime_fixture.Fixture.init();
    defer runtime_inputs10.deinit();
    var reflection_runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs10.inputs(.{ .output = &output.writer }), .cooperative, .evaluate);
    defer reflection_runtime.deinit();
    const long_doc = try allocator.alloc(u8, 70_000);
    defer allocator.free(long_doc);
    @memset(long_doc, 'd');
    const long_definition = try std.fmt.allocPrint(allocator, "(: \"{s}\") (1) `long-doc def", .{long_doc});
    defer allocator.free(long_definition);
    try expectOk(&reflection_runtime, long_definition);
    try runtime_fixture.expectCancelledAcrossTurns(&reflection_runtime, "`long-doc see");
}

// ── `set` and `def` ─────────────────────────────────────────────────────────
// A program cannot distinguish `v 'name set` from `v wrap 'name def`. There is
// one kind of definition, a bare reference always applies a stored body, and
// a "value" is a word whose body is the capture: `(v)`, or `(`v)` for a word
// `v`. Source annotations are optional everywhere, so `set` adds no metadata
// at all, and the equivalence is exact.

test "definitions: set publishes a capture word with no synthesized metadata" {
    // A constant is a word whose body is the capture, so a reference to it
    // applies that body and pushes exactly the captured value. The capture has
    // no effect for any kind of value: a quotation is pushed rather than run,
    // and a bare word stays data rather than resolving.
    try support.expectStack("3 `x set x", "3");
    try support.expectStack("(dup *) `q set q", "(dup *)");
    try support.expectStack("(dup) first `w set w", "dup");
    try support.expectStack("{a 1} `d set d", "{a 1}");
    // Redefinition replaces the whole definition, including the capture.
    try support.expectStack("3 `x set 4 `x set x", "4");
}

test "definitions: which reports a def while see prints the set capture body" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();
    // Reflection reports what is stored: `set` stores the value as a capture
    // body and supplies no metadata, so `see` prints the `def` of that body.
    try expectOk(&runtime, "3 `x set `x see");
    try std.testing.expectEqualStrings("[3] `x def\n", output.written());
}

test "definitions: set distinguishes binding annotations from captured data" {
    // `set` wraps its value before `def` receives it, so a captured marker
    // list is always nested one level down, and nested markers have no
    // effect. The guarantee therefore follows from the structure of `set`,
    // and does not depend on a mode check.
    try support.expectStack("(-- :) `markers set markers", "(-- :)");
    try support.expectStack("(: \"doc\") `ann set ann", "(: \"doc\")");
    try support.expectStack("(a -- b) `eff set eff", "(a -- b)");
    try support.expectStack(
        "(: \"Documented constant.\") 7 `answer set answer `answer doc",
        "7 \"Documented constant.\"",
    );
    try support.expectStack(
        "(: \"Binding documentation.\") (: \"Captured data.\") `annotated-data set " ++
            "annotated-data `annotated-data doc",
        "(: \"Captured data.\") \"Binding documentation.\"",
    );
    // The captured annotation remains ordinary data, and it never becomes the
    // definition's own documentation or effect.
    try support.expectErrors(&.{
        .{ .name = "captured doc is not documentation", .source = "(: \"doc\") `ann set `ann doc", .kind = "domain", .word = "doc" },
    });
}

test "definitions: top-level setp fails through defp's module-root check" {
    // Privacy is still checked dynamically against the execution site. The
    // only difference is that the error is raised by the primitive that
    // `setp` calls.
    try support.expectErrors(&.{
        .{
            .name = "top-level setp",
            .source = "1 `x setp",
            .kind = "domain",
            .word = "defp",
            .message = "defp/setp are legal only in a module root",
        },
    });
    // An application inside a module body writes the module root.
    try support.expectStack("([1] (1 `x setp pop) for (-- n) (x) `y def) `m @defm m.y", "1");
}

test "definitions: def inside a word body writes the caller's scope" {
    // This invariant is what allows `set` and `setp` to be defined in the
    // prelude: a word whose body calls `def` publishes into the *execution
    // site* that it inherits from its caller, never into the root that the
    // running word resolves in (core is sealed after the prelude is
    // installed).

    // At top level, the definition is stored in the session root, and it
    // outlives the helper that made it.
    try support.expectStack(
        "( -- ) ((-- n) (1) `made-here def) `maker def maker made-here",
        "1",
    );

    // Inside a module body, the definition is stored in the module root. This
    // is exactly how the core words `set` and `setp` publish module constants,
    // including the difference between public and private. Module bodies
    // resolve in the module's root and then in core, so only core words (not
    // session helpers) can be used here.
    try support.expectStack("(7 `x set 8 `h setp (-- n) (h) `peek def) `m @defm m.x m.peek", "7 8");
    try support.expectErrors(&.{
        .{ .name = "private stays private", .source = "(8 `h setp) `m @defm m.h", .kind = "undefined-word", .word = "m.h" },
    });

    // The same word, called inside an application, stores the definition in
    // the same root.
    try support.expectStack(
        "( -- ) ((-- n) (1) `scoped def) `h def [1] (pop h) for scoped",
        "1",
    );
    // Inside a task the definition is refused, because a task does not own the
    // root of the code that spawned it.
    try support.expectErrors(&.{
        .{
            .name = "inside a task",
            .source = "( -- ) ((-- n) (1) `scoped def) `h def (h) @spawn task.await `err at raise",
            .kind = "domain",
            .word = "def",
        },
    });
}

test "definitions: body is not a word and one binding kind needs no extraction" {
    // No word takes a published body out of the root that it resolves in.
    // Therefore a body's words can never be resolved in another root, and a
    // private word cannot be reached by taking apart a public one.
    try support.expectErrors(&.{
        .{ .name = "set-bound", .source = "3 `x set `x body", .kind = "undefined-word", .word = "body" },
        .{ .name = "def-bound", .source = "(1) `f def `f body", .kind = "undefined-word", .word = "body" },
        .{ .name = "builtin", .source = "`def body", .kind = "undefined-word", .word = "body" },
    });
    // A program can still check what is stored. `see` renders only the stored
    // body, so the output shows that a constant is a word whose body is the
    // literal capture, and that a definition is not.
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "3 `x set `x see (dup *) `sq def `sq see");
    try std.testing.expectEqualStrings(
        "[3] `x def\n" ++
            "(dup *) `sq def\n",
        output.written(),
    );
}

test "unit constructors start on an empty stack or their element" {
    try support.expectStacks(&.{
        .{ .name = "@attempt", .source = "9 (stack len) @attempt `ok at", .expected = "9 [0]" },
        .{ .name = "@attempt failure", .source = "(1 `x raise) @attempt `err at `kind at", .expected = "type" },
        .{ .name = "@spawn", .source = "9 (stack len) @spawn task.await `ok at", .expected = "9 [0]" },
        .{ .name = "@each", .source = "9 (1 2 3) (stack len nip 10 *) @each", .expected = "9 [10 10 10]" },
        .{ .name = "@give", .source = "9 [] (stack len) @give task.await `ok at", .expected = "9 [0]" },
        .{ .name = "values built in", .source = "9 1 2 pair (+) cat @attempt `ok at", .expected = "9 [3]" },
        .{ .name = "@defm", .source = "9 (stack len `depth set) `m @defm m.depth", .expected = "9 0" },
    });
    try support.expectErrors(&.{
        .{ .name = "@attempt underflow", .source = "@attempt", .kind = "underflow", .word = "@attempt" },
        .{ .name = "@attempt body type", .source = "1 @attempt", .kind = "type", .word = "@attempt" },
        .{ .name = "@spawn underflow", .source = "@spawn", .kind = "underflow", .word = "@spawn" },
        .{ .name = "@give underflow", .source = "() @give", .kind = "underflow", .word = "@give" },
        .{ .name = "@defm underflow", .source = "`m @defm", .kind = "underflow", .word = "@defm" },
        .{ .name = "@defm name domain", .source = "() `core @defm", .kind = "domain", .word = "@defm" },
        .{ .name = "@spawn in construction", .source = "((1) @spawn pop) `m @defm", .kind = "domain", .word = "@spawn" },
        .{ .name = "@attempt isolation", .source = "1 (pop) @attempt `err at raise", .kind = "underflow", .word = "pop" },
    });
}

test "quotes: one quoted occurrence that pushes its symbol" {
    try support.expectStacks(&.{
        // As data, a quote is its symbol: one element, equal to the bare
        // symbol.
        .{ .name = "shape", .source = "(`a) len [`a `b] len", .expected = "1 2" },
        .{ .name = "equality", .source = "[`a `b] [a b] match? (`a) first (a) first match?", .expected = "1 1" },
        .{ .name = "push", .source = "`a type (`a) apply (a) first match?", .expected = "symbol 1" },
        // The quote prints as itself and reads back as the same occurrence.
        .{ .name = "printing", .source = "(`a b `'c d') str", .expected = "\"(`a b `'c d')\"" },
        .{ .name = "round trip", .source = "(`a b) str parse first first wrap apply", .expected = "a" },
        // The quote flag stays with the occurrence when it is extracted, and
        // `execute` runs the word.
        .{ .name = "extracted occurrence", .source = "(`a) first wrap apply 1 2 (`swap) first execute", .expected = "a 2 1" },
        // A quote in a locals body is the symbol, not the local.
        .{ .name = "locals", .source = "5 (|x| `x x) apply", .expected = "x 5" },
        .{ .name = "module body", .source = "((|a| `a) `w def) `quoting @defm 5 quoting.w", .expected = "a" },
        // A quoted operation pushes its symbol. No idiom treats it as the word,
        // and the collected symbols are data in the result.
        .{ .name = "no idiom", .source = "[1 2] (pop `+) each", .expected = "(`+ `+)" },
        // A dict entry is data either way, so the quote changes nothing.
        .{ .name = "dict entry", .source = "{`a `b}", .expected = "{a b}" },
    });
}

test "strings: plain text and escapes read the same however long the run" {
    // 148 plain characters, past the tokenizer's 64-byte run and the reader's
    // 16-byte scan lanes.
    const long = "abcdefghijklmnopqrstuvwxyz0123456789 abcdefghijklmnopqrstuvwxyz0123456789 abcdefghijklmnopqrstuvwxyz0123456789 abcdefghijklmnopqrstuvwxyz0123456789 ";
    try support.expectStacks(&.{
        .{ .name = "empty", .source = "\"\" len", .expected = "0" },
        .{ .name = "long plain", .source = "\"" ++ long ++ "\" len", .expected = "148" },
        // An escape or a non-ASCII character late in a long run takes the
        // codepoint route from the start.
        .{ .name = "late escape", .source = "\"" ++ long ++ "\\n\" len", .expected = "149" },
        .{ .name = "late quote escape", .source = "\"" ++ long ++ "\\\"\" last", .expected = "\\u{22}" },
        .{ .name = "late non-ASCII", .source = "\"" ++ long ++ "\u{e9}\" last", .expected = "\\\u{e9}" },
        .{ .name = "multiple lines", .source = "\"one\ntwo\" len", .expected = "7" },
        .{ .name = "same value", .source = "\"plain\" \"pl\\u{61}in\" match?", .expected = "1" },
    });
    // Positions after a long string are counted per character.
    try support.expectErrors(&.{.{
        .name = "position after a long string",
        .source = "\"" ++ long ++ "\" nope",
        .kind = "undefined-word",
        .word = "nope",
        .data = &.{.{ .name = "col", .expected = .{ .int = 152 } }},
    }});
}

test "reuse: a result never overwrites a value still observed" {
    // A result reuses an operand's buffer only when the call holds every
    // reference to the operand, and the kernel's loop allows reuse at every
    // position the list occupies. Each case keeps or shares the operand. The
    // expected values were taken from a build made before buffer reuse was
    // generalized.
    try support.expectStacks(&.{
        .{ .name = "same list twice, also bound", .source = "[1 2 3] `x set x x + x", .expected = "[2 4 6] [1 2 3]" },
        .{ .name = "same list twice, also on the stack", .source = "5 range dup dup + +", .expected = "[0 3 6 9 12]" },
        .{ .name = "right operand kept", .source = "5 range dup 3 + swap", .expected = "[3 4 5 6 7] [0 1 2 3 4]" },
        // A gather over its own indices would read sources that it had already
        // overwritten. The reversed list makes every read cross a store.
        .{ .name = "gather from its own indices", .source = "3 range reverse dup at", .expected = "[0 1 2]" },
        .{ .name = "put into kept list", .source = "5 range dup 2 99 put swap", .expected = "[0 1 99 3 4] [0 1 2 3 4]" },
        // One list serves as the collection, the indices, and the
        // replacement. A scatter over itself would read replacements that it
        // had already overwritten.
        .{ .name = "vector put from itself", .source = "5 range reverse dup dup put", .expected = "[0 1 2 3 4]" },
        .{ .name = "drop of kept list", .source = "10 range dup 3 drop swap", .expected = "[3 4 5 6 7 8 9] [0 1 2 3 4 5 6 7 8 9]" },
        .{ .name = "cat with itself", .source = "5 range dup cat", .expected = "[0 1 2 3 4 0 1 2 3 4]" },
        .{ .name = "scan of kept list", .source = "10 range dup 0 swap (+) scan swap", .expected = "[0 1 3 6 10 15 21 28 36 45] [0 1 2 3 4 5 6 7 8 9]" },
        .{ .name = "row fold of kept list", .source = "12 range dup [3 4] reshape sum swap len", .expected = "[12 15 18 21] 12" },
        .{ .name = "del of kept list", .source = "5 range dup 2 del swap", .expected = "[0 1 3 4] [0 1 2 3 4]" },
        // When the call owns the operand outright, the same operations still
        // compute correctly.
        .{ .name = "owned drop", .source = "1000 range 500 drop sum", .expected = "374750" },
        .{ .name = "owned cat", .source = "1000 range dup 500 drop cat len", .expected = "1500" },
        .{ .name = "owned put", .source = "5 range 2 99 put", .expected = "[0 1 99 3 4]" },
    });
}

// Resolution. Each word in a quotation is linked to the root it was written
// in, and it resolves there when it is reached.

test "binding: top-level source defines then uses, and a definition body may refer to a later definition" {
    try support.expectStacks(&.{
        .{ .name = "define then use", .source = "(1) `foo def foo", .expected = "1" },
        .{ .name = "forward reference", .source = "(later 1 +) `early def (2) `later def early", .expected = "3" },
    });
}

test "binding: every word resolves against the definitions current when it runs" {
    try support.expectStacks(&.{
        .{ .name = "plain", .source = "(1) `foo def (foo) `bar def (2) `foo def bar foo", .expected = "2 2" },
        .{
            .name = "qualified",
            .source = "((1) `x def) `a @defm (a.x) `old def ((2) `x def) `a @defm old a.x",
            .expected = "2 2",
        },
        // A nested quotation is data until it is applied, and then resolves
        // like any other code.
        .{ .name = "nested data", .source = "(1) `x def ((x)) `later def (2) `x def later apply", .expected = "2" },
        // A quotation applied at run time resolves each word when it is
        // reached, so a publication reaches its next application.
        .{ .name = "reapplied", .source = "(x) `q set (1) `x def q apply (2) `x def q apply", .expected = "1 2" },
        // A publication during an iteration reaches the rest of that element
        // and every later one.
        .{
            .name = "iteration sees a redefinition",
            .source = "((1) `x def) `m @defm (dup 1 = (((2) `x def) `m @defm) () if pop m.x) `q set " ++
                "[1 2] q each",
            .expected = "[2 2]",
        },
        // A quotation built at run time resolves its words like a literal
        // one; a publication reaches it.
        .{
            .name = "built quotation sees replacements",
            .source = "(1) `x def (x) () cat apply (x) () cat apply (2) `x def (x) () cat apply",
            .expected = "1 1 2",
        },
        .{
            .name = "built quotation repeats a counted word",
            .source = "(1) `x def (x x +) () cat apply (x x x + +) () cat apply",
            .expected = "2 3",
        },
        .{ .name = "typed list applied", .source = "[1 2] apply [3 4] apply", .expected = "1 2 3 4" },
        .{ .name = "cleave over literals", .source = "1 2 (+) (*) bi 1 2 (+) (*) (-) tri", .expected = "3 2 3 2 -1" },
        .{
            .name = "a resolved word sees a later redefinition",
            .source = "((1) `x def) `m @defm (dup 1 = (((2) `x def) `m @defm) () if pop m.x) `q set " ++
                "0 q apply [1 2] q each",
            .expected = "1 [2 2]",
        },
    });
}

test "binding: one quotation value defined twice stays unchanged" {
    try support.expectStacks(&.{
        .{
            .name = "shared body",
            .source = "(pop pop 42) dup `derive-epsilon def `derive-empty def 1 2 derive-epsilon 3 4 derive-empty",
            .expected = "42 42",
        },
        .{
            .name = "shared code resolves alike",
            .source = "(1) `x def (x) dup `p def (2) `x def `q def p q",
            .expected = "2 2",
        },
    });
}

test "binding: a run-time quotation fails at an unknown word when it reaches it" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "\"warm\" io.print");
    try expectErrorContains(&runtime, "(\"ran\" io.print missing) apply", "word missing");
    // Forms before the unknown word have run.
    try std.testing.expectEqualStrings("warm\nran\n", output.written());
    // Unexecuted nested data is not rejected for referring to nothing.
    try expectOk(&runtime, "((missing)) `f def f len 1 = {kind user} assert");
    try expectErrorContains(&runtime, "f apply", "word missing");
}

test "binding: words resolve in the root they were written in" {
    try support.expectStacks(&.{
        // A caller's quotation keeps its own meaning inside a module wrapper.
        .{
            .name = "wrapper",
            .source = "((|q| q apply) `invoke def) `w @defm (5) `five def (five) w.invoke",
            .expected = "5",
        },
        // Equal quotations from different roots resolve differently, and work
        // reused across applications never confuses them.
        .{
            .name = "equal data",
            .source = "((7) `k defp ((k)) `q def) `m @defm (1) `k def " ++
                "m.q (k) match? [1 2] (pop m.q apply (k) apply +) each",
            .expected = "1 [8 8]",
        },
        // `execute` and reflection resolve the supplied symbol in its own root;
        // equality and printing ignore that root.
        .{
            .name = "explicit lookup",
            .source = "(( -- n ) (7) `k defp (`k) `sym def) `m @defm (1) `k def " ++
                "m.sym execute k m.sym effect `k effect m.sym `k match? m.sym",
            .expected = "7 1 (-- n) () 1 k",
        },
    });
}

test "binding: imports are name aliases followed at every binding" {
    try support.expectStacks(&.{
        .{
            .name = "alias",
            .source = "((1) `x def) `a @defm `a (x) import (x) `via def ((2) `x def) `a @defm via x",
            .expected = "2 2",
        },
        .{
            .name = "re-export",
            .source = "((1) `x def) `a @defm (`a (x) import) `b @defm b.x ((2) `x def) `a @defm b.x",
            .expected = "1 2",
        },
        // Chain length is not evidence of a cycle.
        .{ .name = "long acyclic chain", .source = comptime aliasChain(100), .expected = "7" },
    });
    try support.expectErrors(&.{
        .{
            .name = "alias cycle",
            .source = "((1) `x def) `a @defm (`a (x) import) `b @defm (`b (x) import) `a @defm b.x",
            .kind = "domain",
            .message_contains = "never reach a definition",
        },
    });
}

test "binding: a module's definitions are published together when it is sealed" {
    try support.expectStacks(&.{
        .{
            .name = "forward and mutual",
            .source = "(( n -- b ) (dup 0 = (pop 1) (1 - odd?) if) `even? def " ++
                "( n -- b ) (dup 0 = (pop 0) (1 - even?) if) `odd? def) `parity @defm 4 parity.even? 3 parity.even?",
            .expected = "1 0",
        },
        .{
            .name = "self-qualified",
            .source = "(( -- n ) (self-named.base 1 +) `next def ( -- n ) (41) `base def) `self-named @defm self-named.next",
            .expected = "42",
        },
    });
    try support.expectErrors(&.{
        .{ .name = "duplicate definition", .source = "((1) `x def (2) `x def) `twice @defm", .kind = "domain", .message_contains = "more than once" },
        .{
            .name = "definition and import",
            .source = "((1) `x def) `src @defm ((1) `x def `src (x) import) `clash @defm",
            .kind = "domain",
            .message_contains = "more than once",
        },
        // Staged definitions cannot run before the module is sealed.
        .{ .name = "staged", .source = "((1) `x def x pop) `early @defm", .kind = "undefined-word", .word = "x" },
        .{
            .name = "failed seal publishes nothing",
            .source = "(((1) `x def (2) `x def) `bad @defm) @attempt pop bad.x",
            .kind = "undefined-word",
        },
    });
}

/// Returns the source for a chain of `depth` modules, from `a0` up to
/// `a<depth>`, each re-exporting the previous one's `x`, followed by a call
/// through the last module.
fn aliasChain(comptime depth: usize) []const u8 {
    @setEvalBranchQuota(100_000);
    comptime var source: []const u8 = "((7) `x def) `a0 @defm ";
    inline for (1..depth + 1) |i| source = source ++ std.fmt.comptimePrint("(`a{d} (x) import) `a{d} @defm ", .{ i - 1, i });
    return source ++ std.fmt.comptimePrint("a{d}.x", .{depth});
}

fn expectDiagnostics(source: []const u8, expected: []const u8) !void {
    var diagnostics = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer diagnostics.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .diagnostics = &diagnostics.writer }), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, source);
    try std.testing.expectEqualStrings(expected, diagnostics.written());
}

test "shadowing: a top-level name that shadows a core word warns once when introduced" {
    try expectDiagnostics(
        "(pop 42) `each def (pop 7) `each def [1] (1 +) each pop pop",
        "warning: `each` now shadows the core word for top-level code; `core.each` still reaches it\n",
    );
    // `set` and an import introduce names the same way.
    try expectDiagnostics(
        "1 `dup set ((2) `swap def) `m @defm `m (swap) import",
        "warning: `dup` now shadows the core word for top-level code; `core.dup` still reaches it\n" ++
            "warning: module `m` defines `swap`, shadowing the core word within the module; `core.swap` still reaches it\n" ++
            "warning: `swap` now shadows the core word for top-level code; `core.swap` still reaches it\n",
    );
    try expectDiagnostics("(1) `not-a-core-word def", "");
}

test "shadowing: a module that shadows a core word warns, identifying the module" {
    try expectDiagnostics(
        "( ((1 +) each) `f def (pop 42) `each defp ) `m @defm [2 3] m.f pop pop",
        "warning: module `m` defines `each`, shadowing the core word within the module; `core.each` still reaches it\n",
    );
    // Standard-library modules shadow core words deliberately: `dict` defines
    // `at`, `filter`, and `put`.
    try expectDiagnostics("{} dict.keys pop", "");
}
