//! Module lifecycle: optional source annotations, namespaced lookup, the
//! `core` qualifier, `execute`, auto-loading, and hot reload. The hot reload
//! cases include reloads that race calls, and the memory bound across many
//! cycles of construction and reload. The build file routes tests whose names
//! start with `concurrency: ` into `test-workers` (at 1 and 8 workers) and
//! `test-tsan`. The other tests run in the ordinary suite.
const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const test_heap = @import("test_heap.zig");
const session = @import("../session.zig");

test "concurrency: auto-loads of one found file converge through one loading lease" {
    var fixture = try ConcurrentLoadFixture.init();
    defer fixture.deinit();
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer diagnostics.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{
        .io = std.testing.io,
        .output = &output.writer,
        .diagnostics = &diagnostics.writer,
        .initial_cwd = fixture.nested,
    }), .{ .worker_pool = 8 }, .evaluate);
    defer runtime.deinit();
    try expectStack(
        &runtime,
        "[1 2 3 4 5 6 7 8] (race.answer) @each",
        "[42 42 42 42 42 42 42 42]",
    );
}

const ConcurrentLoadFixture = struct {
    directory: std.testing.TmpDir,
    root: [:0]u8,
    nested: []u8,

    fn init() !ConcurrentLoadFixture {
        const allocator = std.testing.allocator;
        var directory = std.testing.tmpDir(.{});
        errdefer directory.cleanup();
        const root = try directory.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        errdefer allocator.free(root);
        try directory.dir.createDir(std.testing.io, "project", .default_dir);
        try directory.dir.createDir(std.testing.io, "project/nested", .default_dir);
        try directory.dir.writeFile(std.testing.io, .{ .sub_path = "project/ecl.pkg", .data = "" });
        try directory.dir.writeFile(std.testing.io, .{
            .sub_path = "project/race.ecl",
            .data = "((pop 42) `answer def) `race @defm\n",
        });
        const nested = try std.fs.path.join(allocator, &.{ root, "project", "nested" });
        errdefer allocator.free(nested);
        return .{ .directory = directory, .root = root, .nested = nested };
    }

    fn deinit(self: *ConcurrentLoadFixture) void {
        const allocator = std.testing.allocator;
        allocator.free(self.nested);
        allocator.free(self.root);
        self.directory.cleanup();
    }
};

fn expectOk(runtime: *session.Session, source: []const u8) !void {
    switch (try runtime.runUnit("module-lifecycle-test.ecl", source)) {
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

fn expectErrorContains(runtime: *session.Session, source: []const u8, needles: []const []const u8) !void {
    const failure = switch (try runtime.runUnit("module-lifecycle-test.ecl", source)) {
        .err => |item| item,
        .ok, .incomplete => return error.ExpectedLanguageError,
    };
    defer runtime.release(failure);
    var rendered = try runtime.renderValue(failure);
    defer rendered.deinit();
    for (needles) |needle| std.testing.expect(
        std.mem.indexOf(u8, rendered.bytes(), needle) != null,
    ) catch |failed| {
        std.log.err("error {s} lacked {s}", .{ rendered.bytes(), needle });
        return failed;
    };
}

/// Runs one source, checks the values it left, and then pops them. The session
/// stack persists across submissions, so every assertion here starts with an
/// empty stack and leaves an empty stack behind.
fn expectStack(runtime: *session.Session, source: []const u8, expected: []const u8) !void {
    try expectOk(runtime, source);
    {
        var display = try runtime.stackDisplay();
        defer display.deinit();
        try std.testing.expectEqualStrings(expected, display.bytes());
    }
    while (runtime.stackItems().len != 0) try expectOk(runtime, "pop");
}

test "definitions: module def and defp accept all four annotation forms" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();
    // All four forms register, publicly and privately, and each word runs.
    try expectOk(&runtime, "(" ++
        "(1 +) `bare def " ++
        "( n -- n ) (2 *) `effected def " ++
        "( : \"Subtract three.\" ) (3 -) `documented def " ++
        "( n -- n : \"Divide by four.\" ) (4 div) `complete def " ++
        "(dup +) `hidden defp " ++
        "(hidden 1 +) `via-private def" ++
        ") `forms @defm");
    try expectStack(
        &runtime,
        "10 forms.bare 10 forms.effected 10 forms.documented 12 forms.complete 10 forms.via-private",
        "11 20 7 3 21",
    );
    // Reflection preserves exactly which parts of the annotation were
    // supplied. The documentation is also available separately through `doc`.
    try expectOk(&runtime, "`forms.bare see `forms.effected see " ++
        "`forms.documented see `forms.complete see");
    try std.testing.expectEqualStrings(
        "(1 +) `bare def\n" ++
            "(n -- n) (2 *) `effected def\n" ++
            "(: \"Subtract three.\") (3 -) `documented def\n" ++
            "(n -- n : \"Divide by four.\") (4 div) `complete def\n",
        output.written(),
    );
    try expectStack(&runtime, "`forms.documented doc", "\"Subtract three.\"");
    try expectErrorContains(&runtime, "`forms.bare doc", &.{ "kind domain", "documentation" });
    // A supplied effect is still checked when a call crosses the module
    // boundary. Omitting the effect adds no inferred check, so a word that
    // leaves two values crosses the boundary without an error.
    try expectErrorContains(
        &runtime,
        "(( -- n ) (1 2) `two def) `liar @defm liar.two",
        &.{ "kind contract", "word liar.two", "declared (0 -- 1)" },
    );
    try expectStack(&runtime, "((1 2) `two def) `quiet @defm quiet.two", "1 2");
    // A malformed annotation that is recognized as one still raises 'domain
    // in a module root.
    try expectErrorContains(
        &runtime,
        "(( : ) (3) `bad def) `broken @defm",
        &.{ "kind domain", "malformed definition annotation" },
    );
}

test "definitions: set and setp publish exact captures without synthesized metadata" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();
    // The equivalence is exact, both in the body and in the missing metadata:
    // both spellings expose the same capture body.
    try expectStack(
        &runtime,
        "42 `answer set 42 wrap `spelled def answer spelled match?",
        "1",
    );
    try expectOk(&runtime, "`answer see `spelled see");
    try std.testing.expectEqualStrings("[42] `answer def\n[42] `spelled def\n", output.written());
    try expectErrorContains(&runtime, "`answer doc", &.{ "kind domain", "documentation" });
    // `setp` behaves the same way in a module root, where the published
    // constant needs no effect declaration in order to register.
    try expectOk(&runtime, "(7 `x set 8 `h setp (h) `peek def) `m @defm");
    try expectStack(&runtime, "m.x m.peek", "7 8");
    output.clearRetainingCapacity();
    try expectOk(&runtime, "`m.x see");
    try std.testing.expectEqualStrings("[7] `x def\n", output.written());
}

test "modules: *module* reports the running module's name" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();

    // Two modules built from the same body report their own names.
    try expectStack(
        &runtime,
        "((*module*) `name def) `left @defm ((*module*) `name def) `right @defm " ++
            "left.name right.name",
        "left right",
    );
    // An imported word runs as its module, so it reports that module's name
    // rather than the root that imported it.
    try expectStack(&runtime, "`left (name) import name", "left");

    // A module's code runs as that module wherever it runs: both under
    // `@attempt` and in a task that the module spawns.
    try expectStack(
        &runtime,
        "(((*module*) @attempt `ok at first) `attempted def " ++
            "((*module*) @spawn task.await `ok at first) `spawned def) `nested @defm " ++
            "nested.attempted nested.spawned",
        "nested nested",
    );
    // Session code does not run as any module, so it has no module name to
    // report, and neither does a task spawned from session code.
    try expectErrorContains(&runtime, "(*module*) @spawn task.await `err at raise", &.{
        "kind domain",
        "registered module",
    });
    try expectErrorContains(&runtime, "*module*", &.{
        "kind domain",
        "registered module",
    });
    // A construction body already knows the name that it is being built under:
    // `*module*` returns that name, and the construction then refuses the body
    // because it leaves that value on the stack.
    try expectErrorContains(&runtime, "(*module*) `building @defm", &.{
        "kind domain",
        "left 1 value",
    });
    try expectOk(&runtime, "((*module*) `name set) `escaped @defm");
    try expectErrorContains(&runtime, "escaped.name apply", &.{
        "kind domain",
        "registered module",
    });
}

test "modules: a qualified call reaches the reloaded module" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // `via` resolves `m.x` each time it runs, so a reload reaches it as it
    // reaches an explicit lookup.
    try expectOk(&runtime, "((1) `x def) `m @defm (m.x) `via def");
    try expectStack(&runtime, "via", "1");
    try expectStack(&runtime, "((2) `x def) `m @defm via m.x", "2 2");
    try expectStack(&runtime, "((3) `x def) `m @defm via `m.x execute", "3 3");
}

test "modules: dotted names qualify dynamically and split executable words at the final dot" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "((1) `utils def) `base @defm");
    try expectOk(&runtime, "((41) `f def (42) `g def) `base.utils @defm");
    try expectStack(&runtime, "base.utils base.utils.f", "1 41");
    try expectStack(&runtime, "`base.utils `f qualify dup type swap execute", "symbol 41");
    try expectStack(&runtime, "`base.utils 1 (`f) (`g) branch qualify execute", "41");
    try expectOk(&runtime, "`base.utils (g) import");
    try expectStack(&runtime, "g", "42");
    try expectOk(&runtime, "((43) `f def) `base.utils @defm");
    try expectStack(&runtime, "base.utils.f `base.utils `f qualify execute", "43 43");
    try expectOk(&runtime, "((44) `f def) `base.utils @defm");
    try expectStack(&runtime, "base.utils.f", "44");
}

test "modules: core qualifier reaches shadowed core words and is never a registration" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectStack(&runtime, "1 core.dup", "1 1");
    try expectOk(&runtime, "(2 *) `dup def");
    try expectStack(&runtime, "3 dup 3 core.dup", "6 3 3");
    try expectStack(&runtime, "`core `dup qualify 4 swap execute", "4 4");
    // A module whose own export shadows a core word reaches the original
    // through the qualifier, which is the case the standard library needs.
    try expectOk(&runtime, "((pop `shadowed) `where def ([0 1 1] core.where) `indices def) `shadow.host @defm");
    try expectStack(&runtime, "shadow.host.indices", "[1 2]");
    try expectStack(&runtime, "7 shadow.host.where", "shadowed");
    try expectErrorContains(&runtime, "core.no-such-binding", &.{ "kind undefined-word", "scope core" });
    // Core is a root, not a registration. Nothing may publish a module under
    // its name, and a name imported from core resolves as `core.x` does.
    try expectErrorContains(&runtime, "() `core @defm", &.{ "kind domain", "reserved for the core qualifier" });
    try expectStack(&runtime, "`core (swap) import 1 2 swap", "2 1");
    try expectErrorContains(&runtime, "`core (no-such-binding) import no-such-binding", &.{ "kind undefined-word", "scope core" });
    // The reservation covers the whole name, not a segment. A dotted name under
    // `core` registers, resolves, and qualifies like any other module.
    try expectOk(&runtime, "((1) `f def) `core.utils @defm");
    try expectStack(&runtime, "core.utils.f `core.utils `f qualify execute", "1 1");
    try expectStack(&runtime, "1 core.dup", "1 1");
}

test "modules: execute preserves ordinary dispatch home contracts and errors" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "((3) `secret defp (secret 4 +) `f def) `private.home @defm");
    try expectStack(&runtime, "`private.home `f qualify execute", "7");
    try expectOk(&runtime, "((5) `five def (1 +) `inc def) `other.home @defm");
    try expectStack(
        &runtime,
        "`other.home `five qualify execute `other.home `inc qualify execute",
        "6",
    );
    try expectStack(&runtime, "3 (dup) first execute", "3 3");
    try expectErrorContains(&runtime, "`missing.home `f qualify execute", &.{
        "kind undefined-word",
        "missing.home.f",
    });
    try expectOk(&runtime, "(n -- n) (1 +) `annotated def");
    try expectErrorContains(&runtime, "(annotated) first execute", &.{ "kind underflow", "annotated" });
}

test "modules: removed identity builtin has no reservation and names validate by category" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    for ([_][]const u8{ "() `.bad @defm", "() `bad. @defm", "() `bad..path @defm" }) |source|
        try expectErrorContains(&runtime, source, &.{"kind parse"});
    try expectErrorContains(&runtime, "() 1 @defm", &.{"kind type"});
    try expectErrorContains(&runtime, "`x 1 import", &.{"kind type"});
    try expectErrorContains(&runtime, "((1) `bad.name def) `core.utils @defm", &.{"kind domain"});
    try expectErrorContains(&runtime, "1 `f qualify", &.{"kind type"});
    try expectErrorContains(&runtime, "`core.utils 1 qualify", &.{"kind type"});
    try expectErrorContains(&runtime, "`core..utils `f qualify", &.{"kind parse"});
    try expectErrorContains(&runtime, "`core.utils `bad.name qualify", &.{"kind domain"});
    try expectErrorContains(&runtime, "`core.utils `-- qualify", &.{"kind domain"});
    try expectErrorContains(&runtime, "1 execute", &.{"kind type"});
}

const churn_cycle = "((\"a module string\" [1 2 3] {k v}) `peek def) `churn @defm " ++
    "`churn.peek execute pop pop pop";

test "concurrency: repeated construct reload cycles keep live memory bounded" {
    var counting: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = test_heap.stack_trace_frames }) = .init;
    const allocator = counting.allocator();
    {
        var runtime_inputs = try runtime_fixture.Fixture.init();
        defer runtime_inputs.deinit();
        var runtime = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
        defer runtime.deinit();
        // Both batches run as one fiber each and differ by a single source
        // character, so their fixed per-fiber costs are the same and the only
        // variable is how many construct/reload cycles ran. A replaced image
        // is reclaimed with its definitions, so ten times the cycles must
        // retain nothing more.
        const small = "[1] 20 take (pop " ++ churn_cycle ++ ") for";
        const large = "[1] 200 take (pop " ++ churn_cycle ++ ") for";
        // Images replaced within one turn are reclaimed when the turn ends, so
        // the larger batch has more code alive at once. The test warms up with
        // the larger batch, because the index of source positions keeps its
        // pages at their high-water mark.
        try expectStack(&runtime, large, "");
        const before_small = counting.total_requested_bytes;
        try expectStack(&runtime, small, "");
        const after_small = counting.total_requested_bytes;
        try expectStack(&runtime, large, "");
        const after_large = counting.total_requested_bytes;
        // Both batches are sampled while the runtime is live, so a retirement
        // that happens between two reads can leave the second reading below
        // the first. A smaller footprint is not a regression, but an unsigned
        // subtraction would turn it into an integer-overflow panic. Therefore
        // the subtraction saturates. When the bound is exceeded, the test
        // prints the readings, so that a failure reports its numbers.
        const small_growth = after_small -| before_small;
        const large_growth = after_large -| after_small;
        std.testing.expect(large_growth <= small_growth + 4096) catch |err| {
            std.debug.print(
                "settled memory: before={d} after_small={d} after_large={d} " ++
                    "small_growth={d} large_growth={d}\n",
                .{ before_small, after_small, after_large, small_growth, large_growth },
            );
            return err;
        };
    }
    try std.testing.expect(counting.deinit() == .ok);
}

test "concurrency: applying an escaped quotation races reload" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // A quotation that left `racer` refers to the module by name. Spawned
    // tasks apply it while a concurrent `@defm` replaces the registration, so
    // each task resolves the word in whichever registration is current when
    // the task reaches it.
    //
    // The test's name places it in the `concurrency:` tier, so it runs under
    // ThreadSanitizer and at eight workers. The assertions are deliberately
    // weak: they check only that failures stay inside the result values and
    // that the runtime keeps making progress. TSan and the allocator are the
    // checks that matter here.
    try expectOk(&runtime, "((1) `k def ((k)) `q def) `racer @defm racer.q `held set");
    try expectOk(&runtime, "[1] 24 take (pop ((held apply) @attempt) @spawn) each " ++
        "((2) `k def ((k)) `q def) `racer @defm " ++
        "(task.await) each pop");
}

// The `concurrency:` prefix is required, because the TSan and 8-worker tiers
// select tests by it.

test "concurrency: escaped quotations follow a concurrent reload" {
    var counting: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = test_heap.stack_trace_frames }) = .init;
    const allocator = counting.allocator();
    {
        var runtime_inputs = try runtime_fixture.Fixture.init();
        defer runtime_inputs.deinit();
        var runtime = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 4 }, .evaluate);
        defer runtime.deinit();
        // The quotation leaves its module, and its words refer to the module
        // by name. Tasks apply it while a reload replaces the registration, so
        // each task runs the old word or the new one. The allocator checks
        // that nothing that the reload published or retired leaks.
        try expectOk(
            &runtime,
            "((1) `k def ((k)) `q def) `goner @defm goner.q `gone set",
        );
        // Every task completes with the result of one of the two definitions.
        // A failure inside any task leaves a 0 here.
        try expectStack(
            &runtime,
            "[1] 64 take (pop ((gone apply) @attempt) @spawn) each " ++
                "((2) `k def ((k)) `q def) `goner @defm (task.await) each " ++
                "(`ok at first `ok at first [1 2] swap has?) all?",
            "1",
        );
        // Once the reload has completed, the quotation runs the new word.
        try expectStack(&runtime, "gone apply", "2");
    }
    try std.testing.expectEqual(.ok, counting.deinit());
}

test "concurrency: a reload that drops a word leaves escaped quotations undefined" {
    var counting: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = test_heap.stack_trace_frames }) = .init;
    const allocator = counting.allocator();
    {
        var runtime_inputs = try runtime_fixture.Fixture.init();
        defer runtime_inputs.deinit();
        var runtime = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 4 }, .evaluate);
        defer runtime.deinit();
        // The reload removes `k` while tasks are still applying a quotation
        // that calls it. Each task either reaches the word before the reload,
        // or fails on it after the reload.
        try expectOk(
            &runtime,
            "((1) `k def ((k)) `q def) `reloaded @defm reloaded.q `held set",
        );
        // Every task completes, and its attempt holds either the old word's
        // result or the undefined-word error for `k`. Any other failure leaves
        // a 0 here.
        try expectStack(
            &runtime,
            "[1] 64 take (pop ((held apply) @attempt) @spawn) each " ++
                "((2) `j def) `reloaded @defm (task.await) each " ++
                "(`ok at first (`ok has?) (`ok at first 1 =) " ++
                "(`err at dup `kind at `undefined-word match? swap `word at `k match? and) if) all?",
            "1",
        );
        // Callers now reach the replacement, and the replacement has no
        // definition for the quotation's word.
        try expectStack(&runtime, "reloaded.j", "2");
        try expectErrorContains(&runtime, "held apply", &.{ "kind undefined-word", "word k", "scope module" });
    }
    try std.testing.expectEqual(.ok, counting.deinit());
}
