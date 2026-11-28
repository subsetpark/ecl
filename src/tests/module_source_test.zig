//! Module behavior driven entirely through session source.
//!
//! These tests give a `Session` nothing but source strings. Therefore they use
//! the traceless session heap from `test_heap.zig` rather than
//! `std.testing.allocator`. The traceless heap detects leaks and invalid frees
//! without recording a stack trace for every allocation. This choice matters
//! for run time: the tail-call walk within one module below runs twenty
//! thousand activations, and tracing every allocation along the way took
//! 15.4s instead of 4.2s, recording provenance that no assertion here reads.
//!
//! The related file `module_test.zig` holds the tests whose correctness
//! depends on their allocator: the ones that build a value on the host and
//! publish it into a session, where the value and the session must use the
//! same allocator, and the ones that own a counting allocator in order to
//! state a memory bound.
const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const intern = @import("../intern.zig");
const session = @import("../session.zig");
const test_heap = @import("test_heap.zig");

test "search: project files supply modules under any filename, several to a file" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    const dir = inputs.temporary.dir;
    try dir.createDir(std.testing.io, "local", .default_dir);
    try dir.createDirPath(std.testing.io, ".ecl/packages/dep");
    try dir.writeFile(std.testing.io, .{ .sub_path = "ecl.pkg", .data = "" });
    try dir.writeFile(std.testing.io, .{ .sub_path = "local/one.ecl", .data = "((10) `answer def) `localmod @defm" });
    try dir.writeFile(std.testing.io, .{ .sub_path = "pair.ecl", .data = "((indirect.answer) `answer def) `direct @defm ((7) `answer def) `sibling @defm" });
    try dir.writeFile(std.testing.io, .{ .sub_path = ".ecl/packages/dep/whatever.ecl", .data = "((42) `answer def) `indirect @defm" });
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "localmod.answer direct.answer sibling.answer");
    try std.testing.expectEqual(@as(i64, 10), runtime.stackItems()[0].int);
    try std.testing.expectEqual(@as(i64, 42), runtime.stackItems()[1].int);
    try std.testing.expectEqual(@as(i64, 7), runtime.stackItems()[2].int);
    // A loaded file is not executed again, even after the file is removed.
    try dir.deleteFile(std.testing.io, "pair.ecl");
    try expectOk(&runtime, "direct.answer sibling.answer");
    // The search path is scanned once per Session.
    try dir.writeFile(std.testing.io, .{ .sub_path = "local/two.ecl", .data = "((20) `answer def) `newlocal @defm" });
    try expectErrorContains(&runtime, "newlocal.answer", &.{"undefined-word"});
    var next = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer next.deinit();
    try expectOk(&next, "newlocal.answer");
    try std.testing.expectEqual(@as(i64, 20), next.stackItems()[0].int);
}

test "search: a found module reads its own exports and doc through *module*" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    const dir = inputs.temporary.dir;
    try dir.writeFile(std.testing.io, .{
        .sub_path = "direct.ecl",
        .data = "(: \"Direct doc.\") ((*module* exports) `names def (*module* module-doc) `about def " ++
            "(indirect.names) `inner-names def (indirect.about) `inner-about def) `direct @defm " ++
            "((7) `answer def) `sibling @defm",
    });
    try dir.writeFile(std.testing.io, .{
        .sub_path = "indirect.ecl",
        .data = "(: \"Indirect doc.\") ((*module* exports) `names def (*module* module-doc) `about def " ++
            "(1) `hidden defp) `indirect @defm",
    });
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectStack(&runtime, "direct.names", "(`about `inner-about `inner-names `names)");
    try expectStack(&runtime, "direct.about", "\"Direct doc.\"");
    try expectStack(&runtime, "direct.inner-names", "(`about `names)");
    try expectStack(&runtime, "direct.inner-about", "\"Indirect doc.\"");
}

test "search: outside a project only the startup directory's own files are searched" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    try inputs.temporary.dir.createDir(std.testing.io, "nested", .default_dir);
    try writeInput(&inputs, "top.ecl", "((1) `v def) `top @defm");
    try writeInput(&inputs, "nested/deep.ecl", "((2) `v def) `deep @defm");
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectStack(&runtime, "top.v", "1");
    try expectErrorContains(&runtime, "deep.v", &.{ "kind undefined-word", "word deep.v" });
}

test "search: a file too large to read declares nothing" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    const big = try std.testing.allocator.alloc(u8, 16 * 1024 * 1024 + 1);
    defer std.testing.allocator.free(big);
    @memset(big, ' ');
    const declaration = "() `huge @defm";
    @memcpy(big[0..declaration.len], declaration);
    try writeInput(&inputs, "huge.ecl", big);
    try writeInput(&inputs, "small.ecl", "((4) `v def) `small @defm");
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectStack(&runtime, "small.v", "4");
    try expectErrorContains(&runtime, "huge.x", &.{ "kind undefined-word", "word huge.x" });
}

test "search: the project root is the nearest directory holding ecl.pkg" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    const dir = inputs.temporary.dir;
    try dir.createDirPath(std.testing.io, "app/sub");
    try dir.writeFile(std.testing.io, .{ .sub_path = "app/ecl.pkg", .data = "" });
    try dir.writeFile(std.testing.io, .{ .sub_path = "app/lib.ecl", .data = "((3) `answer def) `rooted @defm" });
    const start = try std.fs.path.join(std.testing.allocator, &.{ inputs.cwd, "app", "sub" });
    defer std.testing.allocator.free(start);
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{ .initial_cwd = start }), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectStack(&runtime, "rooted.answer", "3");
}

test "search: a module two files declare fails when it is requested, naming both" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    try writeInput(&inputs, "a.ecl", "((1) `answer def) `twice @defm ((5) `answer def) `alone @defm");
    try writeInput(&inputs, "b.ecl", "((2) `answer def) `twice @defm");
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectErrorContains(&runtime, "twice.answer", &.{ "kind domain", "module `twice` is declared by both `", "a.ecl` and `", "b.ecl`" });
    try expectStack(&runtime, "alone.answer", "5");
}

test "search: scanning and lookup clean up every allocation failure" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    try inputs.temporary.dir.createDir(std.testing.io, "local", .default_dir);
    try inputs.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "local/one.ecl", .data = "() `localmod @defm () `other @defm" });
    try inputs.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "ecl.pkg", .data = "" });
    const Probe = struct {
        fn run(allocator: std.mem.Allocator, cwd: []const u8) !void {
            const search_api = @import("../module_search.zig");
            var owner = @import("../heap.zig").HostOwner.init(allocator);
            defer owner.cleanup().drain();
            const search = try search_api.Search.init(owner.cleanup(), std.testing.io, cwd, null, null);
            defer search.deinit();
            var scan = search.scan();
            defer scan.deinit();
            const built = while (true) switch (try scan.advance()) {
                .pending => {},
                .complete => |done| break done,
            };
            const catalog = search.publish(built);
            try std.testing.expect(catalog.find(try intern.internModuleName("other")) == .file);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{inputs.cwd});
}

test "search: a file both the project root and an ECL_PATH entry reach is one file" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    try inputs.temporary.dir.createDir(std.testing.io, "lib", .default_dir);
    try writeInput(&inputs, "ecl.pkg", "");
    try writeInput(&inputs, "lib/anything.ecl", "((7) `v def) `lib @defm");
    const entry = try std.fs.path.join(std.testing.allocator, &.{ inputs.cwd, "lib" });
    defer std.testing.allocator.free(entry);
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{ .ecl_path = entry }), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectStack(&runtime, "lib.v", "7");
}

test "search: ECL_PATH supplies native libraries through concurrent public requests" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    const native_root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, @import("native_fixture_options").directory, std.testing.allocator);
    defer std.testing.allocator.free(native_root);
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{ .ecl_path = native_root }), .{ .worker_pool = 4 }, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(40 sample.increment) @spawn (41 sample.increment) @spawn task.await `ok at pop task.await `ok at pop 9 sample.increment");
    try std.testing.expectEqual(@as(i64, 10), runtime.stackItems()[0].int);
}

test "loader: a found file's load registers only the modules it declares" {
    var fixture = try runtime_fixture.Fixture.init();
    defer fixture.deinit();
    try writeInput(&fixture, "foo.ecl", "((99) `answer def) \"root.foo.hidden\" intern @defm\n" ++
        "((1) `answer def) `root.foo @defm\n");
    try writeInput(&fixture, "bar.ecl", "((((7) `answer def) `baz @defm) `register def " ++
        "(2) `answer def) `root.bar @defm\n");

    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, fixture.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();

    // During the load, a registration under a name that the file does not
    // declare (here, a computed name) makes the load fail before the file's
    // export is registered.
    try expectErrorContains(&runtime, "root.foo.answer", &.{ "kind domain", "module `root.foo.hidden` is not declared by its source file `", "foo.ecl`" });
    // Outside the load, a word that the file defines registers with the
    // registrant of the code that runs it, so it can register a module that
    // the file does not declare.
    try expectOk(&runtime, "root.bar.register baz.answer root.bar.answer");
    try std.testing.expectEqual(@as(i64, 7), runtime.stackItems()[0].int);
    try std.testing.expectEqual(@as(i64, 2), runtime.stackItems()[1].int);
}

fn expectOk(runtime: *session.Session, source: []const u8) !void {
    const outcome = try runtime.runUnit("module-source-test.ecl", source);
    switch (outcome) {
        .ok => {},
        .err => |failure| {
            defer runtime.release(failure);
            var rendered = try runtime.renderValue(failure);
            defer rendered.deinit();
            std.debug.print("unexpected ecl error: {s}\n", .{rendered.bytes()});
            return error.UnexpectedLanguageError;
        },
        .incomplete => return error.UnexpectedIncomplete,
    }
}

fn expectStack(runtime: *session.Session, source: []const u8, expected: []const u8) !void {
    try expectOk(runtime, source);
    {
        var display = try runtime.stackDisplay();
        defer display.deinit();
        try std.testing.expectEqualStrings(expected, display.bytes());
    }
    while (runtime.stackItems().len != 0) try expectOk(runtime, "pop");
}

fn containsCandidate(items: []const []const u8, expected: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, expected)) return true;
    return false;
}

/// Checks that a reflective name listing is sorted and has no duplicates.
/// Every listing has this property, so both module suites check it the same
/// way.
fn expectSortedUnique(items: []const []const u8) !void {
    for (items[1..], items[0..items.len -| 1]) |current, previous| {
        try std.testing.expect(std.mem.order(u8, previous, current) == .lt);
    }
}

/// Checks that reflection does not intern a name that it only looked up.
fn expectInternMissing(bytes: []const u8) !void {
    var lookup = intern.lookupCursor(bytes);
    while (true) switch (lookup.advance()) {
        .pending => {},
        .complete => |found| {
            try std.testing.expectEqual(@as(?u32, null), found);
            return;
        },
    };
}

fn expectErrorContains(
    runtime: *session.Session,
    source: []const u8,
    needles: []const []const u8,
) !void {
    const outcome = try runtime.runUnit("module-source-test.ecl", source);
    const failure = switch (outcome) {
        .err => |item| item,
        .ok => return error.ExpectedLanguageError,
        .incomplete => return error.UnexpectedIncomplete,
    };
    defer runtime.release(failure);
    var rendered = try runtime.renderValue(failure);
    defer rendered.deinit();
    for (needles) |needle| try std.testing.expect(std.mem.indexOf(u8, rendered.bytes(), needle) != null);
}

test "binding: set installs and replaces values while let is absent" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "1 `x set x 2 `x set x");
    try std.testing.expectEqual(@as(i64, 1), runtime.stackItems()[0].int);
    try std.testing.expectEqual(@as(i64, 2), runtime.stackItems()[1].int);
    try expectErrorContains(&runtime, "3 `y let", &.{ "kind undefined-word", "word let" });
    try expectErrorContains(&runtime, "3 `bad def", &.{ "kind type", "use set for values" });
}

test "scope: @attempt keeps its invoker's right to define and import" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // A failed @attempt restores the stack, not the environment.
    try expectOk(&runtime, "(1 `k set missing) @attempt pop k");
    try std.testing.expectEqual(@as(i64, 1), runtime.stackItems()[0].int);
    try expectOk(&runtime, "(7 `x set) `m @defm");
    try expectOk(&runtime, "(`m (x) import) @attempt pop x");
    try std.testing.expectEqual(@as(i64, 7), runtime.stackItems()[1].int);
}

test "module: privacy module-body contract top-level private and qualified trace" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(40 `s setp ( -- n ) (s 2 +) `f def) `m @defm m.f");
    try std.testing.expectEqual(@as(i64, 42), runtime.stackItems()[0].int);
    try expectErrorContains(&runtime, "m.s", &.{ "kind undefined-word", "word m.s" });
    try expectOk(&runtime, "(( -- n ) (41) `g defp ( -- n ) (g 1 +) `f def) `private-word @defm private-word.f");
    try std.testing.expectEqual(@as(i64, 42), runtime.stackItems()[1].int);
    try expectErrorContains(&runtime, "private-word.g", &.{ "kind undefined-word", "word private-word.g" });
    try expectErrorContains(&runtime, "1 `x setp", &.{ "kind domain", "defp/setp" });
    // A body that leaves a value behind is refused and registers nothing.
    try expectErrorContains(&runtime, "(1) `bad @defm", &.{ "kind domain", "left 1 value" });
    try expectErrorContains(&runtime, "bad.x", &.{"kind undefined-word"});
    // A word that resolves to nothing fails where it is reached.
    try expectOk(&runtime, "(( -- n ) (missing) `boom def) `trace-module @defm");
    try expectErrorContains(&runtime, "trace-module.boom", &.{ "kind undefined-word", "word missing" });
    try expectOk(&runtime, "(( n -- n ) (dup 0 > (1 - f 1 +) (pop missing) if) `f def) `recursive @defm");
    try expectErrorContains(&runtime, "2 recursive.f", &.{"trace (`missing `recursive.f `recursive.f `recursive.f)"});
}

test "module: qualified import replacement" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectStack(&runtime, "(1 `x set) `a @defm (2 `x set) `b @defm " ++
        "`a (x) import `b (x) import x `a (x) import x", "2 1");
}

test "module: qualified calls follow reloads" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();

    try expectOk(
        &runtime,
        "((1) `v def) `cache-heal @defm (cache-heal.v) `probe def probe " ++
            "((2) `v def) `cache-heal @defm probe",
    );
    var display = try runtime.stackDisplay();
    defer display.deinit();
    // A qualified call resolves each time it runs, so a reload reaches it.
    try std.testing.expectEqualStrings("1 2", display.bytes());
}

test "module: a failed construction discards the definitions it staged" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // The body stages `staged` and then reaches a word with no definition,
    // which aborts the construction: nothing it staged is registered.
    try expectErrorContains(&runtime, "((1) `staged def missing) `bad @defm", &.{
        "kind undefined-word",
        "word missing",
    });
    try expectErrorContains(&runtime, "bad.staged", &.{
        "kind undefined-word",
        "word bad.staged",
    });
}

test "module: hot reload commit failure and a word that reloads its own module" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(1 `x setp " ++
        "( -- n ) ((2 `x setp ( -- n ) (x) `get def) `m @defm x) `probe def " ++
        "( -- n ) (x) `get def) `m @defm m.probe m.get");
    // `probe` reloads its own module and then reads `x`. A word written in a
    // module resolves in the module as it is registered when the word is
    // reached. Therefore the read finds the registration that `probe` just
    // made, as the new `m.get` afterwards does.
    try std.testing.expectEqual(@as(i64, 2), runtime.stackItems()[0].int);
    try std.testing.expectEqual(@as(i64, 2), runtime.stackItems()[1].int);
    try expectErrorContains(&runtime, "(3 `x setp missing) `m @defm", &.{"kind undefined-word"});
    try expectOk(&runtime, "m.get");
    try std.testing.expectEqual(@as(i64, 2), runtime.stackItems()[2].int);
    try expectErrorContains(&runtime, "(( -- n ) (9) `get def) `kept @defm missing", &.{"kind undefined-word"});
    try expectOk(&runtime, "kept.get");
    try std.testing.expectEqual(@as(i64, 9), runtime.stackItems()[3].int);
}

test "module: effect shape cross-home contract and same-home TCO" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // A module word may omit its annotation entirely. Only a malformed
    // annotation that is recognized as one raises 'domain.
    try expectOk(&runtime, "((dup) `f def) `fine @defm");
    try expectErrorContains(&runtime, "((a -- b -- c) (dup) `f def) `bad @defm", &.{"kind domain"});
    try expectErrorContains(&runtime, "((a 1 -- b) (dup) `f def) `bad @defm", &.{"kind domain"});
    try expectOk(&runtime, "(( n -- ) (dup 0 > (1 - countdown) (pop) if) `countdown def) `m @defm");
    try expectOk(&runtime, "20 m.countdown");
    try expectOk(&runtime, "20000 m.countdown");
    try expectErrorContains(&runtime, "(( a -- b c ) (dup +) `f def) `lies @defm 1 lies.f", &.{ "kind contract", "word lies.f" });
    try expectErrorContains(&runtime, "(( a -- a a ) (dup) `f def) `needs @defm needs.f", &.{ "kind contract", "seeded 0" });
    try expectErrorContains(&runtime, "(( -- n ) (missing) `f def) `throws @defm throws.f", &.{ "kind undefined-word", "word missing" });
    try expectOk(&runtime, "(dup +) `session-double def 4 session-double");
    try std.testing.expectEqual(@as(i64, 8), runtime.stackItems()[runtime.stackItems().len - 1].int);
}

test "module: import explicitly replaces requested bindings and preserves metadata" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer diagnostics.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{
        .io = std.testing.io,
        .output = &output.writer,
        .diagnostics = &diagnostics.writer,
        .ecl_path = null,
    }), .default, .evaluate);
    defer runtime.deinit();
    // `average` and `count` do not share a name with any core word, so
    // replacing them produces no warning.
    try expectOk(&runtime, "(3 `average set ( -- n : \"Count.\") (4) `count def 5 `other set) `stats @defm " ++
        "1 `average set `stats (average count) import average count " ++
        "`count doc \"Count.\" match? `count see");
    try std.testing.expectEqualStrings("", diagnostics.written());
    // An import creates an alias, and reflection shows the definition that
    // the alias selects.
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "(-- n : \"Count.\") (4)\n") != null);
    try std.testing.expectEqual(@as(i64, 3), runtime.stackItems()[0].int);
    try std.testing.expectEqual(@as(i64, 4), runtime.stackItems()[1].int);
    try std.testing.expectEqual(@as(i64, 1), runtime.stackItems()[2].int);
    try expectErrorContains(&runtime, "`stats (stats.count) import", &.{
        "kind domain",
        "import attributes must be unqualified",
    });
    try expectErrorContains(&runtime, "`result use", &.{
        "kind undefined-word",
        "word use",
    });
}

test "module: import checks every spelling before publishing a name" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();

    try expectOk(&runtime, "(1 `one set 2 `two set 4 `fresh set) `batch @defm " ++
        "`batch (one two) import one two");
    try std.testing.expectEqual(@as(i64, 1), runtime.stackItems()[0].int);
    try std.testing.expectEqual(@as(i64, 2), runtime.stackItems()[1].int);

    // A refused request publishes none of its names.
    try expectErrorContains(&runtime, "`batch (fresh batch.one) import", &.{
        "kind domain",
        "import attributes must be unqualified",
    });
    try expectErrorContains(&runtime, "fresh", &.{ "kind undefined-word", "word fresh" });
    try expectErrorContains(&runtime, "`batch `one import", &.{"kind type"});
}

test "module: import inside a module body binds module-locally" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // Inside a module construction, `import` stores its alias in the module's
    // image, in the same way that `def` stores a definition there.
    try expectOk(&runtime, "((1) `x def) `src @defm (`src (x) import) `holder @defm holder.x");
    try std.testing.expectEqual(@as(i64, 1), runtime.stackItems()[0].int);
    // The alias is stored only in the image built by `@defm`.
    try expectErrorContains(&runtime, "x", &.{ "kind undefined-word", "word x" });
}

test "module: importp binds a module-private forwarding word" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "((-- n : \"One.\") (1) `x def) `src @defm " ++
        "(`src (x) importp (x 1 +) `y def) `holder @defm holder.y");
    try std.testing.expectEqual(@as(i64, 2), runtime.stackItems()[0].int);
    try expectErrorContains(&runtime, "holder.x", &.{ "kind undefined-word", "name holder.x" });
    try expectErrorContains(&runtime, "x", &.{ "kind undefined-word", "word x" });
    try expectErrorContains(&runtime, "`src (x) importp", &.{ "kind domain", "word importp" });
    // An empty request is refused after construction too.
    try expectOk(&runtime, "((`src () importp) `late def) `later @defm");
    try expectErrorContains(&runtime, "later.late", &.{ "kind domain", "word importp" });
    // A private import of a missing name fails where its word is reached.
    try expectOk(&runtime, "(`src (missing) importp (missing) `y def) `bad @defm");
    try expectErrorContains(&runtime, "bad.y", &.{ "kind undefined-word", "word missing", "trace (`missing `bad.y)" });
}

test "scope: an undefined word reports the chain it searched" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectErrorContains(&runtime, "nope", &.{"scope session"});
    // A module cannot reach the session, and the error states that, rather
    // than leaving the reader to work out why a name they just defined is
    // missing.
    try expectErrorContains(&runtime, "(1) `base def ((base) `r def) `m @defm m.r", &.{
        "scope module",
        "word base",
    });
    // A dotted reference searches only the registry.
    try expectErrorContains(&runtime, "((7) `answer def) `named @defm named.nope", &.{"scope qualified"});
    try expectErrorContains(&runtime, "no.such.word", &.{"scope qualified"});
}

test "module: a construction sees only its parameters its own definitions and core" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // A module body's words resolve in the module's own definitions and then
    // in core. They never resolve to a session definition, however recently
    // it was defined.
    try expectOk(&runtime, "(1) `base def");
    try expectErrorContains(&runtime, "((base) `read def) `unparameterized @defm unparameterized.read", &.{
        "kind undefined-word",
        "word base",
    });
    // Core stays reachable.
    try expectOk(&runtime, "((2 3 +) `go def) `core-only @defm core-only.go");
    try std.testing.expectEqual(@as(i64, 5), runtime.stackItems()[0].int);
    // This applies only to words written in the module. A word that the module
    // calls but that belongs to no module, such as a primitive or an embedded
    // prelude definition, still resolves in the root that it was written in.
}

test "module: a construction body cannot reach session words" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // The isolation comes from the unit-constructor boundary itself. `@defm`
    // relinks the construction body to the image's root, whatever root its
    // text was written in. Therefore a bare `k` inside the body is undefined,
    // however recently the session defined one, and the module's construction
    // fails.
    try expectErrorContains(&runtime, "(3) `k def (k `scale set) `body-dep @defm", &.{
        "kind undefined-word",
        "word k",
    });
}

test "reflection: see omits the definition wrapper" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer diagnostics.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{
        .io = std.testing.io,
        .output = &output.writer,
        .diagnostics = &diagnostics.writer,
        .ecl_path = null,
    }), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(40 `s setp ( -- n ) (s 2 +) `f def) `m @defm `m (f) import " ++
        "`m.f see 9 `f set `f see words");
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "(s 2 +)\n") != null);
    // `see` prints the stored capture rather than reconstructing the `set`
    // spelling.
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "[9]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), " f ") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), " s ") == null);
}

test "session completion: core names are available before the first unit" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    var candidates = try runtime.completionCandidates("sq");
    defer candidates.deinit();
    try expectSortedUnique(candidates.items());
    try std.testing.expectEqual(@as(usize, 1), candidates.items().len);
    try std.testing.expectEqualStrings("sqrt", candidates.items()[0]);
}

test "session completion: live and registered names are sorted unique" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    const missing_prefix = "completion-prefix-that-must-not-be-interned-47f19";
    try expectInternMissing(missing_prefix);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    try expectOk(
        &runtime,
        "(1 `hidden setp 2 `public set) `completion-module @defm " ++
            "`completion-module (public) import " ++
            "3 `repl-live set",
    );
    var all = try runtime.completionCandidates("");
    defer all.deinit();
    try expectSortedUnique(all.items());
    try std.testing.expect(containsCandidate(all.items(), "repl-live"));
    try std.testing.expect(containsCandidate(all.items(), "sqrt"));
    try std.testing.expect(containsCandidate(all.items(), "public"));
    try std.testing.expect(containsCandidate(all.items(), "completion-module"));
    try std.testing.expect(!containsCandidate(all.items(), "hidden"));

    var missing = try runtime.completionCandidates(missing_prefix);
    defer missing.deinit();
    try std.testing.expectEqual(@as(usize, 0), missing.items().len);
    try expectInternMissing(missing_prefix);

    var surviving = try runtime.completionCandidates("repl-live");
    runtime.deinit();
    defer surviving.deinit();
    try std.testing.expectEqualStrings("repl-live", surviving.items()[0]);
}

test "session completion: a dotted prefix exposes only the current public exports" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(
        &runtime,
        "(1 `old-public set 2 `private-name setp) `completion-module @defm " ++
            "(3 `new-public set 4 `new-private setp) `completion-module @defm",
    );
    var canonical = try runtime.completionCandidates("completion-module.");
    defer canonical.deinit();
    try expectSortedUnique(canonical.items());
    try std.testing.expectEqual(@as(usize, 1), canonical.items().len);
    try std.testing.expectEqualStrings("completion-module.new-public", canonical.items()[0]);

    var invalid = try runtime.completionCandidates("completion-module.new.");
    defer invalid.deinit();
    try std.testing.expectEqual(@as(usize, 0), invalid.items().len);
}

test "loader: @load is one isolated unit and preserves file provenance" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer diagnostics.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{
        .io = std.testing.io,
        .output = &output.writer,
        .diagnostics = &diagnostics.writer,
        .ecl_path = null,
    }), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "10");
    try expectErrorContains(&runtime, "\"test/acceptance/load-rollback.ecl\" @load", &.{ "kind undefined-word", "word missing" });
    try std.testing.expectEqual(@as(usize, 1), runtime.stackItems().len);
    try std.testing.expectEqual(@as(i64, 10), runtime.stackItems()[0].int);
    try std.testing.expectEqualStrings("side", output.written());
    try expectOk(&runtime, "persist");
    try std.testing.expectEqual(@as(i64, 7), runtime.stackItems()[1].int);
    try expectOk(&runtime, "loaded.answer");
    try std.testing.expectEqual(@as(i64, 8), runtime.stackItems()[2].int);
    // The file's stack starts empty and ends empty. The file can neither read
    // nor change the caller's stack.
    try expectOk(&runtime, "\"test/acceptance/load-stack.ecl\" @load");
    try std.testing.expectEqual(@as(usize, 3), runtime.stackItems().len);
    try expectErrorContains(&runtime, "\"test/acceptance/load-underflow.ecl\" @load", &.{ "kind underflow", "found 0\"" });
    // A word that resolves to nothing fails where it is reached, at its source.
    try expectErrorContains(&runtime, "\"test/acceptance/load-provenance.ecl\" @load", &.{ "word missing", "source \"test/acceptance/load-provenance.ecl\"" });
    // A file that keeps stack state is refused, as a module body is.
    try expectErrorContains(&runtime, "\"test/acceptance/load-leftover.ecl\" @load", &.{ "kind domain", "left 1 value" });
    try std.testing.expectEqual(@as(usize, 3), runtime.stackItems().len);
    try std.testing.expectEqualStrings("side42\n6\n", output.written());
}

test "search: ECL_PATH entries supply modules, and a name two entries declare is reported" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    const search = try std.fmt.allocPrint(
        std.testing.allocator,
        "test/acceptance/path-first{c}test/acceptance/path-second",
        .{std.fs.path.delimiter},
    );
    defer std.testing.allocator.free(search);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{ .ecl_path = search }), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(`attempted (answer) import answer) @attempt pop attempted.answer");
    try std.testing.expectEqual(@as(i64, 3), runtime.stackItems()[0].int);
    // The import inside the @attempt defined the alias `answer` in the session.
    try expectOk(&runtime, "answer");
    try std.testing.expectEqual(@as(i64, 3), runtime.stackItems()[1].int);
    try expectErrorContains(&runtime, "`stats (answer) import answer", &.{ "kind domain", "path-first/stats.ecl` and `", "path-second/stats.ecl`" });

    var no_path_inputs = try runtime_fixture.Fixture.init();
    defer no_path_inputs.deinit();
    var no_path = try session.Session.init(backing.allocator(), &.{}, no_path_inputs.inputs(.{ .ecl_path = "" }), .default, .evaluate);
    defer no_path.deinit();
    try expectErrorContains(&no_path, "`stats (answer) import answer", &.{ "kind undefined-word", "word answer" });
}

test "modules: module set and setp publish unannotated constants" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();
    // The successful registration proves that a module definition may have no
    // effect at all. `set` publishes the bare capture, so constants need no
    // special case and no synthesized metadata.
    try expectOk(&runtime, "(7 `x set 8 `h setp (-- n) (h) `peek def) `m @defm");
    try expectOk(&runtime, "m.x m.peek");
    try std.testing.expectEqual(@as(i64, 7), runtime.stackItems()[0].int);
    try std.testing.expectEqual(@as(i64, 8), runtime.stackItems()[1].int);
    // Privacy is unchanged, and `see` prints the bare capture.
    try expectErrorContains(&runtime, "m.h", &.{ "kind undefined-word", "word m.h" });
    try expectOk(&runtime, "`m.x see");
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "(-- value)") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "[7]\n") != null);
}

test "modules: cross-home constant references cross unchecked while declared effects still bind" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // A constant reached across a module boundary declares no effect, so no
    // effect-check frame is installed. Qualified access, imported access, and
    // access from inside the module all agree without one.
    try expectOk(&runtime, "(7 `x set 8 `h setp (-- n) (h) `peek def) `m @defm");
    try expectOk(&runtime, "m.x `m (x) import x m.peek");
    try std.testing.expectEqual(@as(usize, 3), runtime.stackItems().len);
    try std.testing.expectEqual(@as(i64, 7), runtime.stackItems()[0].int);
    try std.testing.expectEqual(@as(i64, 7), runtime.stackItems()[1].int);
    try std.testing.expectEqual(@as(i64, 8), runtime.stackItems()[2].int);
    // The frame still checks `(-- value)` declarations: a module word that
    // declares that effect and leaves two values violates its contract.
    try expectErrorContains(
        &runtime,
        "((-- value) (1 2) `two def) `liar @defm liar.two",
        // The error reports absolute stack depths, so the test asserts only
        // the parts that do not depend on what this session left on the stack.
        &.{ "kind contract", "word liar.two", "declared (0 -- 1)" },
    );
}

test "module: a module literal reaches its own private through a combinator" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // `(pop secret)` is written inside the module body, so it resolves in the
    // image whichever activation hands it to `each`.
    try expectOk(&runtime, "((41) `secret defp ([1] (pop secret) each first) `go def) `m @defm m.go");
    try std.testing.expectEqual(@as(i64, 41), runtime.stackItems()[0].int);
    // A session name of the same spelling does not perturb it.
    try expectOk(&runtime, "(99) `secret def m.go");
    try std.testing.expectEqual(@as(i64, 41), runtime.stackItems()[1].int);
}

test "module: a module word runs a caller's quotation in the caller's chain" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // The caller wrote `(bump)`, so `bump` resolves in the caller even though
    // the activation applying it belongs to the module.
    try expectOk(&runtime, "((|q| 2 q apply) `invoke def) `m @defm (1 +) `bump def (bump) m.invoke");
    try std.testing.expectEqual(@as(i64, 3), runtime.stackItems()[0].int);
    // The stdlib higher-order words are the same case.
    try expectOk(&runtime, "[1] result.ok (bump) result.map pop");
}

test "module: every container the reader built inside a body is the module's text" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // Three spellings of one thing. A quotation that the reader built inside
    // the body refers to the image whatever container holds it. Therefore all
    // three reach the module's own private definition rather than the
    // session's definition. The dict literal checks that relinking continues
    // into dicts.
    try expectOk(&runtime, "(10) `k def");
    try expectOk(&runtime, "((99) `k defp [(k)] `d setp ( -- n ) (d first apply) `go def) `l @defm l.go");
    try std.testing.expectEqual(@as(i64, 99), runtime.stackItems()[0].int);
    try expectOk(&runtime, "((99) `k defp {a (k)} `d setp ( -- n ) (d `a at apply) `go def) `dl @defm dl.go");
    try std.testing.expectEqual(@as(i64, 99), runtime.stackItems()[1].int);
    try expectOk(&runtime, "((99) `k defp (a) ((k)) dict.zip `d setp ( -- n ) (d `a at apply) `go def) `td @defm td.go");
    try std.testing.expectEqual(@as(i64, 99), runtime.stackItems()[2].int);
    // When the module has no private definition, the session definition is
    // still not reachable.
    try expectErrorContains(
        &runtime,
        "({a (k)} `d setp ( -- n ) (d `a at apply) `go def) `leak @defm leak.go",
        &.{ "kind undefined-word", "word k" },
    );
}

test "module: an undefined word reports the chain its own scope searched" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // The reported search comes from the word's own root, independently of
    // the running activation. A caller's quotation applied by a module word
    // searched the caller's root, so reporting `'module` there would point to
    // the one place the search did not look.
    try expectOk(&runtime, "((|q| q apply) `invoke def) `m @defm");
    try expectErrorContains(&runtime, "(nope) m.invoke", &.{ "word nope", "scope session" });
    try expectErrorContains(&runtime, "((missing) `f def) `own @defm own.f", &.{ "word missing", "scope module" });
    try expectErrorContains(&runtime, "nope", &.{ "word nope", "scope session" });
}

test "module: a session quotation still resolves in the session" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // The session wrote these words, so they resolve in the session.
    try expectOk(&runtime, "(7) `mine def [1 2] (pop mine) each first");
    try std.testing.expectEqual(@as(i64, 7), runtime.stackItems()[0].int);
    try expectOk(&runtime, "(pop pop 42) `+ def [1 2 3] 0 (+) fold");
    try std.testing.expectEqual(@as(i64, 42), runtime.stackItems()[1].int);
}

test "module: a construction body's own words resolve in the current registration" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // The names that a body stages cannot be reached until the module is
    // registered. Therefore, on a first registration, the body's own words
    // resolve only in core.
    try expectErrorContains(&runtime, "((1) `k def k `seen set) `staged @defm", &.{
        "kind undefined-word",
        "word k",
        "scope module",
    });
    try expectOk(&runtime, "((1) `k def) `staged @defm");
    // During a reload, they resolve in the registration being replaced: `k`
    // here is the previous definition, not the one the body has just staged.
    try expectOk(&runtime, "((2) `k def k `seen set) `staged @defm staged.seen staged.k");
    try std.testing.expectEqual(@as(i64, 1), runtime.stackItems()[0].int);
    try std.testing.expectEqual(@as(i64, 2), runtime.stackItems()[1].int);
}

fn writeInput(fixture: *runtime_fixture.Fixture, path: []const u8, source: []const u8) !void {
    try fixture.temporary.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = source });
}

test "loader: a file whose load failed loads again for a module it has not registered" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    try writeInput(&inputs, "many.ecl", "((1) `answer def) `broken.first @defm missing-during-file-load ((2) `answer def) `broken.second @defm");
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectErrorContains(&runtime, "broken.second.answer", &.{"missing-during-file-load"});
    // What the failed load registered before failing stays registered.
    try expectStack(&runtime, "broken.first.answer", "1");
    try writeInput(&inputs, "many.ecl", "((3) `answer def) `broken.first @defm ((4) `answer def) `broken.second @defm");
    try expectStack(&runtime, "broken.second.answer broken.first.answer", "4 3");
}

test "loader: module-body imports do not depend on which file declares the module or where" {
    for ([_][]const u8{ "pair.left.sum", "pair.right.sum" }) |entry| {
        var inputs = try runtime_fixture.Fixture.init();
        defer inputs.deinit();
        // `pair.left` imports from a module declared after it in its own file
        // and from a file whose own module imports back from this one.
        try writeInput(&inputs, "left.ecl", "(`pair.later (base) importp `pair.right (step) importp " ++
            "(1) `one def (base step +) `sum def) `pair.left @defm\n" ++
            "((10) `base def) `pair.later @defm\n");
        try writeInput(&inputs, "right.ecl", "(`pair.left (one) importp (one 100 +) `step def " ++
            "(step base +) `sum def `pair.later (base) importp) `pair.right @defm\n");
        var backing: test_heap.SessionHeap = .init;
        defer test_heap.retire(&backing);
        var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
        defer runtime.deinit();
        try expectOk(&runtime, entry);
        try expectOk(&runtime, "pair.left.sum pair.right.sum");
        for (runtime.stackItems()) |item| try std.testing.expectEqual(@as(i64, 111), item.int);
    }
}

test "loader: a module-body import of a missing or private attribute fails where its word is reached" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    try writeInput(&inputs, "outer.ecl", "(`inner (x) importp (x) `go def) `outer @defm\n");
    try writeInput(&inputs, "inner.ecl", "(`outer (missing) importp (2) `x def (missing) `reach def) `inner @defm\n");
    try writeInput(&inputs, "private.ecl", "(`sealed (secret) importp (0) `go def (secret) `reach def) `private @defm\n((1) `secret defp) `sealed @defm\n");
    try writeInput(&inputs, "early.ecl", "(`late (y) importp y `v set) `early @defm\n((2) `y def) `late @defm\n");
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    // Both modules load although one imports a name the other lacks; only
    // the word that goes through that import fails.
    try expectOk(&runtime, "outer.go");
    try std.testing.expectEqual(@as(i64, 2), runtime.stackItems()[0].int);
    try expectErrorContains(&runtime, "inner.reach", &.{ "kind undefined-word", "word missing", "trace (`missing `inner.reach)", "inner.ecl" });
    try expectOk(&runtime, "private.go");
    try expectErrorContains(&runtime, "private.reach", &.{ "kind undefined-word", "word secret", "trace (`secret `private.reach)" });
    // A staged import is not visible before its module is registered, so
    // construction still cannot call a word its body has yet to define.
    try expectErrorContains(&runtime, "early.v", &.{ "kind undefined-word", "undefined word `y`" });
}

test "loader: found modules import from each other" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    try writeInput(&inputs, "ping.ecl", "(`pong (bounce) importp (1) `one def (bounce 10 +) `total def) `ping @defm");
    try writeInput(&inputs, "pong.ecl", "(`ping (one) importp (one 1 +) `bounce def) `pong @defm");
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "ping.total");
    try std.testing.expectEqual(@as(i64, 12), runtime.stackItems()[0].int);
}

test "search: malformed package state does not affect module search" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    try writeInput(&inputs, "ecl.pkg", "broken manifest");
    try writeInput(&inputs, "ecl.lock", "broken lock");
    try writeInput(&inputs, "ordinary.ecl", "((42) `answer def) `ordinary @defm");
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "ordinary.answer");
    try std.testing.expectEqual(@as(i64, 42), runtime.stackItems()[0].int);
}

test "loader: a found file cannot register a stdlib name" {
    var fixture = try runtime_fixture.Fixture.init();
    defer fixture.deinit();
    try writeInput(&fixture, "foo.ecl", "((a b -- c) (pop pop 0) `has? def) `dict @defm\n" ++
        "(({a 1} `a 7 dict.get) `lookup def) `root.foo @defm\n");

    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer diagnostics.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{
        .io = std.testing.io,
        .output = &output.writer,
        .diagnostics = &diagnostics.writer,
        .initial_cwd = fixture.cwd,
    }), .default, .evaluate);
    defer runtime.deinit();

    try expectErrorContains(&runtime, "root.foo.lookup", &.{"module name `dict` is reserved for the standard library"});
    try expectOk(&runtime, "{a 1} `a 7 dict.get 1 = {kind user msg \"dict.get lost dict\"} assert");
}

test "module source: unit constructors are refused during construction" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    const refusal = "is legal only outside module construction";
    try expectErrorContains(&runtime, "((1) @spawn pop (1) `x def) `m @defm", &.{ "kind domain", "word @spawn", refusal });
    try expectErrorContains(&runtime, "([] (1) @give pop (1) `x def) `m @defm", &.{ "kind domain", "word @give", refusal });
    // `@each` is a prelude definition over `@spawn`, so the trace reports it.
    try expectErrorContains(&runtime, "([1] (1) @each pop (1) `x def) `m @defm", &.{ "kind domain", "@each", refusal });
    try expectErrorContains(&runtime, "m.x", &.{"kind undefined-word"});
    try expectOk(&runtime, "task.pending len");
    try std.testing.expectEqual(@as(i64, 0), runtime.stackItems()[0].int);
}

test "module source: construction refusal reaches helper words and nested attempts" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    // A staged definition cannot run before its module is sealed, so a
    // construction body cannot reach a constructor through its own helper.
    try expectErrorContains(
        &runtime,
        "(((1) @spawn) `start def start) `helper @defm",
        &.{ "kind undefined-word", "word start" },
    );
    // An `@attempt` inside the body receives the refusal as data, and the
    // construction then completes without having started a task.
    try expectOk(&runtime, "(((1) @spawn) @attempt `err at `kind at `k set) `nested @defm nested.k task.pending len");
    var stack = try runtime.stackDisplay();
    defer stack.deinit();
    try std.testing.expectEqualStrings("domain 0", stack.bytes());
    // Outside construction the constructor is unchanged.
    try expectOk(&runtime, "pop pop (1) @spawn task.await");
    var after = try runtime.stackDisplay();
    defer after.deinit();
    try std.testing.expectEqualStrings("{ok [1]}", after.bytes());
}

test "module: core-qualified words link to core's link wherever they are written" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // A module that shadows `first` can still quote, because a quote pushes
    // its symbol without running any `first`. `core.first` refers to core's
    // `first` wherever it is written.
    try expectOk(&runtime, "((pop 99) `first def (`k) `go def ((1 2) core.first) `head def) `shadow @defm");
    try expectOk(&runtime, "shadow.go `k match? shadow.head 1 = and (7 8) shadow.first 99 = and " ++
        "{kind user msg \"core-qualified words resolve in core\"} assert");
    try expectOk(&runtime, "(9) `first def (`k) apply `k match? {kind user msg \"a session shadow does not reach a quote\"} assert");
    // The qualified spelling stays on the trace, and a missing core word is
    // reported as the qualified name.
    try expectErrorContains(&runtime, "() core.first", &.{ "word core.first", "trace (`core.first)" });
    try expectErrorContains(&runtime, "core.nope", &.{ "kind undefined-word", "word core.nope" });
}
