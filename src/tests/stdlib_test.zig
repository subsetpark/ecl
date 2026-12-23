//! Embedded-stdlib resolution: import-miss and qualified-miss auto-load,
//! precedence against `ECL_PATH`, and lazy-registration convergence.
//!
//! These cases pass only source strings to a Session, so they run on the
//! traceless session heap (`test_heap.zig` explains why). Most of them check
//! that embedded modules resolve with an isolated runtime and no search path.
const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const session = @import("../session.zig");
const stdlib = @import("../stdlib.zig");
const support = @import("kernel_test_support.zig");
const test_heap = @import("test_heap.zig");

const allocator = std.testing.allocator;

fn expectOk(runtime: *session.Session, source: []const u8) !void {
    switch (try runtime.runUnit("<stdlib-test>", source)) {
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

fn expectDisplay(runtime: *session.Session, source: []const u8, expected: []const u8) !void {
    try expectOk(runtime, source);
    var display = try runtime.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings(expected, display.bytes());
}

test "stdlib: source inspection is inert and reports only literal top-level declarations" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "(0) `inspection-side-effect def");
    try expectDisplay(&runtime,
        \\(99 `inspection-side-effect def
        \\ () `sample.one @defm
        \\ (() `nested @defm)
        \\ [@defm list-only @defm]
        \\ {code (`dict-only @defm)}
        \\ "'string-only @defm"
        \\ # 'comment-only @defm
        \\ () "computed" symbol @defm
        \\ () `sample.two @defm
        \\ () `sample.one @defm) source.declarations
    , "(`sample.one `sample.two `sample.one)");
    try expectDisplay(&runtime, "pop inspection-side-effect", "0");
    try expectDisplay(&runtime, "pop () source.declarations", "()");
    try expectDisplay(&runtime, "pop \"() `parsed @defm\" parse source.declarations", "(`parsed)");
    try expectDisplay(&runtime, "pop (" ++ support.repeated("`many @defm ", 4097) ++ ") source.declarations len", "4097");
    try support.expectError(.{
        .name = "source inspection rejects non-list input",
        .source = "42 source.declarations",
        .kind = "type",
    });
    try support.expectError(.{
        .name = "source inspection does not hide parse errors",
        .source = "\")\" parse source.declarations",
        .kind = "parse",
    });
}

test "stdlib: every embedded module documents itself" {
    var backing: test_heap.SessionHeap = .init;
    defer test_heap.retire(&backing);
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    var runtime = try session.Session.init(backing.allocator(), &.{}, inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    // Source, builtin, and native transports each publish a nonempty
    // documentation string with the module's first generation.
    for (stdlib.names()) |name| {
        const source = try std.fmt.allocPrint(allocator, "`{s} module-doc dup str.str? swap len 0 >", .{name});
        defer allocator.free(source);
        try expectDisplay(&runtime, source, "1 1");
        try expectOk(&runtime, "pop pop");
    }
}

test "stdlib: embedded module resolves via import with no ECL_PATH" {
    // No search path is configured, so embedded modules resolve without the
    // isolated filesystem inputs.
    for (stdlib.names(), support.stdlib_exports) |name, qualified| {
        var heap: test_heap.SessionHeap = .init;
        defer test_heap.retire(&heap);
        var runtime_inputs = try runtime_fixture.Fixture.init();
        defer runtime_inputs.deinit();
        var runtime = try session.Session.init(heap.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
        defer runtime.deinit();
        try std.testing.expect(std.mem.startsWith(u8, qualified, name));
        const source = try std.fmt.allocPrint(
            allocator,
            "`{s} ({s}) import `{s} effect pop",
            .{ name, qualified[name.len + 1 ..], qualified[name.len + 1 ..] },
        );
        defer allocator.free(source);
        try expectOk(&runtime, source);
    }
    try support.expectStack("`result (ok) import [1 2] ok", "{ok [1 2]}");
}

test "stdlib: an imported standard-library builtin is that builtin under its import's contract" {
    // `dict` imports its kernels from `dict.core`, as a session may. The
    // imported definition is the builtin itself, so a failure inside it
    // reports the builtin's qualified name, with no forwarding frame. The
    // effect of a standard-library word is not checked at the boundary, so
    // too few values cause the builtin's own underflow. The effect of a user
    // module's word is still checked.
    try support.expectStacks(&.{
        .{
            .name = "a kernel failure reports the kernel",
            .source = "([1 2] 0 9 dict.get) @attempt `err at dup `word at swap `trace at",
            .expected = "dict.core.get (`dict.core.get)",
        },
        .{
            .name = "a session import binds the same way",
            .source = "`dict.core [get] import ([1 2] 0 9 get) @attempt `err at dup `word at swap `trace at " ++
                "{a 5} `a 0 get",
            .expected = "dict.core.get (`dict.core.get) 5",
        },
        .{
            .name = "too few values are the kernel's underflow",
            .source = "({a 1} dict.get) @attempt `err at dup `kind at swap `word at",
            .expected = "underflow dict.core.get",
        },
        .{
            .name = "a user module's effect is still a contract",
            .source = "((a -- b : \"B.\") (pop pop) `w def) `checked @defm " ++
                "(checked.w) @attempt `err at dup `kind at swap `word at",
            .expected = "contract checked.w",
        },
    });
}

test "stdlib: qualified reference auto-loads an unregistered module" {
    // There is no import, no registration, and no path. The first use of the
    // dotted name loads the module.
    try support.expectStack("[1 2] result.ok", "{ok [1 2]}");
    // The reference is retried in place, so a value pushed before it and a
    // word applied after it both use the ordinary stack.
    try support.expectStack("7 [1 2] result.ok `ok at len", "7 2");
    // The retry costs one bounded search, and then it fails as an undefined
    // word.
    try support.expectErrors(&.{
        .{
            .name = "unknown module",
            .source = "nosuch-module.word",
            .kind = "undefined-word",
            .word = "nosuch-module.word",
        },
        .{
            .name = "known module without the export",
            .source = "result.nope",
            .kind = "undefined-word",
            .word = "result.nope",
        },
    });
}

test "stdlib: a body refers to a word of an unregistered module without loading it" {
    // Defining a body does not load a module that the body refers to. The word
    // resolves, and the module loads, when the body first reaches the word.
    // Therefore a misspelled export or module is reported by the call, not by
    // the definition.
    try support.expectStacks(&.{
        .{
            .name = "a definition referring to a missing export still defines",
            .source = "(result.nope) `f def 7",
            .expected = "7",
        },
        .{
            .name = "a definition referring to an unknown module still defines",
            .source = "(nosuch-module.word) `f def 7",
            .expected = "7",
        },
        .{
            .name = "a module referring to a missing export still seals",
            .source = "((result.nope) `f def) `m @defm 7",
            .expected = "7",
        },
        .{
            .name = "a definition resolves its word at first call",
            .source = "([1 2] result.ok) `f def f",
            .expected = "{ok [1 2]}",
        },
        .{
            .name = "a module word resolves its word at first call",
            .source = "(([3] result.ok) `f def) `m @defm m.f m.f",
            .expected = "{ok [3]} {ok [3]}",
        },
        .{
            .name = "a prefix not yet interned denotes a module that has not loaded",
            .source = "(\"a,b\" csv.parse) `f def f",
            .expected = "((\"a\" \"b\"))",
        },
        .{
            .name = "an applied quotation binds without loading",
            .source = "5 0 (result.nope) (1 +) branch",
            .expected = "6",
        },
    });
    try support.expectErrors(&.{
        .{
            .name = "the call reports the missing export",
            .source = "(result.nope) `f def f",
            .kind = "undefined-word",
            .word = "result.nope",
        },
        .{
            .name = "the call reports the unknown module",
            .source = "(nosuch-module.word) `f def f",
            .kind = "undefined-word",
            .word = "nosuch-module.word",
        },
        .{
            .name = "a module word's call reports the missing export",
            .source = "((result.nope) `f def) `m @defm m.f",
            .kind = "undefined-word",
            .word = "result.nope",
        },
    });
}

test "stdlib: a loaded module's missing export fails where it is called" {
    var heap: test_heap.SessionHeap = .init;
    defer test_heap.retire(&heap);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(heap.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // With `result` already registered, the definition still succeeds,
    // because a missing export of a registered module is a lookup miss like
    // any other.
    try expectDisplay(&runtime, "[1] result.ok pop (result.nope) `f def", "");
    // The call, in its own unit, reports the miss.
    const failure = switch (try runtime.runUnit("<stdlib-test>", "f")) {
        .err => |item| item,
        .ok => return error.ExpectedLanguageError,
        .incomplete => return error.UnexpectedIncomplete,
    };
    defer runtime.release(failure);
    try support.expectLanguageError(failure, .{
        .name = "the call reports the missing export",
        .source = "f",
        .kind = "undefined-word",
        .word = "result.nope",
    });
}

test "stdlib: concurrent first calls of a body's unloaded standard-library word converge" {
    for ([_]usize{ 1, 8 }) |workers| {
        var heap: test_heap.SessionHeap = .init;
        defer test_heap.retire(&heap);
        var runtime_inputs = try runtime_fixture.Fixture.init();
        defer runtime_inputs.deinit();
        var runtime = try session.Session.init(heap.allocator(), &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = workers }, .evaluate);
        defer runtime.deinit();
        try expectDisplay(
            &runtime,
            "(wrap result.ok) `f def [1 2 3 4 5 6 7 8] (f) @each",
            "({ok [1]} {ok [2]} {ok [3]} {ok [4]} " ++
                "{ok [5]} {ok [6]} {ok [7]} {ok [8]})",
        );
    }
}

test "stdlib: dynamic qualified execution auto-loads every embedded transport" {
    try support.expectStacks(&.{
        .{
            .name = "embedded ECL source",
            .source = "[1] `result `ok qualify execute",
            .expected = "{ok [1]}",
        },
        .{
            .name = "embedded builtin table",
            .source = "\"[1]\" `json `parse qualify execute",
            .expected = "[1]",
        },
        .{
            .name = "an embedded source module by qualified name",
            .source = "\"a,b\" `csv `parse qualify execute",
            .expected = "((\"a\" \"b\"))",
        },
    });
    try support.expectError(.{
        .name = "cold dynamic miss retains the requested word",
        .source = "`result `nope qualify execute",
        .kind = "undefined-word",
        .word = "result.nope",
    });
}

test "stdlib: qualified reflection auto-loads every module transport" {
    try support.expectStack("`str.upper doc len 0 > `io.pp doc len 0 >", "1 1");

    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var heap: test_heap.SessionHeap = .init;
    defer test_heap.retire(&heap);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(heap.allocator(), &.{}, runtime_inputs.inputs(.{ .output = &output.writer }), .default, .evaluate);
    defer runtime.deinit();
    try expectOk(&runtime, "`csv.parse see `result.ok see");
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Split RFC 4180") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "(dup type `list match?") != null);
}

test "stdlib: embedded resolution precedence against ECL_PATH follows the ruling" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    // A path module that would shadow a stdlib name, and one that would not.
    try directory.dir.writeFile(std.testing.io, .{
        .sub_path = "result.ecl",
        .data = "((999) `ok def) `result @defm",
    });
    try directory.dir.writeFile(std.testing.io, .{
        .sub_path = "site-local.ecl",
        .data = "((7) `answer def) `site-local @defm",
    });
    try directory.dir.writeFile(std.testing.io, .{
        .sub_path = "cold-local.ecl",
        .data = "((8) `answer def (9) `also def) `cold-local @defm",
    });
    const search = try directory.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(search);

    var heap: test_heap.SessionHeap = .init;
    defer test_heap.retire(&heap);
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();

    // A registry that has loaded nothing proves import precedence, because no
    // earlier reference has already selected and published the embedded
    // module.
    {
        var imported_output = std.Io.Writer.Allocating.init(allocator);
        defer imported_output.deinit();
        var imported_diagnostics = std.Io.Writer.Allocating.init(allocator);
        defer imported_diagnostics.deinit();
        var runtime_inputs2 = try runtime_fixture.Fixture.init();
        defer runtime_inputs2.deinit();
        var imported = try session.Session.init(heap.allocator(), &.{}, runtime_inputs2.inputs(.{
            .io = std.testing.io,
            .output = &imported_output.writer,
            .diagnostics = &imported_diagnostics.writer,
            .ecl_path = search,
        }), .default, .evaluate);
        defer imported.deinit();
        try expectDisplay(&imported, "`result (ok) import [3] ok", "{ok [3]}");
    }

    var runtime_inputs3 = try runtime_fixture.Fixture.init();
    defer runtime_inputs3.deinit();
    var runtime = try session.Session.init(heap.allocator(), &.{}, runtime_inputs3.inputs(.{
        .io = std.testing.io,
        .output = &output.writer,
        .diagnostics = &diagnostics.writer,
        .ecl_path = search,
    }), .default, .evaluate);
    defer runtime.deinit();

    // The embedded module also takes precedence for a literal qualified
    // reference to a module that has not been loaded.
    try expectDisplay(&runtime, "[1 2] result.ok", "{ok [1 2]}");
    // Completion finds the same ECL_PATH module before any execution or
    // reflection has registered it.
    var completed = try runtime.completionCandidates("cold-local.a");
    defer completed.deinit();
    try std.testing.expectEqual(@as(usize, 2), completed.items().len);
    try std.testing.expectEqualStrings("cold-local.also", completed.items()[0]);
    try std.testing.expectEqualStrings("cold-local.answer", completed.items()[1]);
    // The same search path still provides a name that the stdlib does not
    // use. This shows that the stdlib takes precedence, rather than ECL_PATH
    // being ignored.
    try expectDisplay(&runtime, "site-local.answer", "{ok [1 2]} 7");
}

test "stdlib: concurrent first references converge on one published module" {
    // Both spellings of the miss (a word qualified by the reader, and a word
    // built at run time) race for the same lazy registration of a module that
    // has not been loaded. They race from tasks, which are not root units. The
    // registry's loading lease serializes them, so every unit uses the same
    // module.
    for ([_]usize{ 1, 8 }) |workers| {
        var heap: test_heap.SessionHeap = .init;
        defer test_heap.retire(&heap);
        var runtime_inputs = try runtime_fixture.Fixture.init();
        defer runtime_inputs.deinit();
        var runtime = try session.Session.init(heap.allocator(), &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = workers }, .evaluate);
        defer runtime.deinit();
        try expectDisplay(
            &runtime,
            "([1] result.ok) ([2] `result `ok qualify execute) pair (@spawn) each (task.await) each " ++
                "[[1] [2] [3] [4] [5] [6] [7] [8]] (result.ok) @each",
            "({ok ({ok [1]})} {ok ({ok [2]})}) " ++
                "({ok [1]} {ok [2]} {ok [3]} {ok [4]} " ++
                "{ok [5]} {ok [6]} {ok [7]} {ok [8]})",
        );
    }
}

test "stdlib: embedded module names complete before anything has loaded them" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // The registry knows only published modules. Completion must still
    // list a stdlib module name before an import or a qualified call has
    // loaded the module. Otherwise a user would have to type the name in full
    // before the editor listed it.
    const expected = [_][]const u8{ "result", "rand" };
    var cold = try runtime.completionCandidates("r");
    defer cold.deinit();
    for (expected) |name| {
        var seen = false;
        for (cold.items()) |candidate| {
            if (std.mem.eql(u8, candidate, name)) seen = true;
        }
        if (!seen) {
            std.log.err("cold completion is missing embedded module `{s}`", .{name});
            return error.TestExpectedEqual;
        }
    }
    // Loading one must not make it appear twice.
    try expectOk(&runtime, "[7 0] rand.float pop pop");
    var warm = try runtime.completionCandidates("rand");
    defer warm.deinit();
    var occurrences: usize = 0;
    for (warm.items()) |candidate| {
        if (std.mem.eql(u8, candidate, "rand")) occurrences += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), occurrences);
}

test "stdlib: qualified exports complete before execution for every transport" {
    var heap: test_heap.SessionHeap = .init;
    defer test_heap.retire(&heap);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(heap.allocator(), &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();

    var all = try runtime.completionCandidates("json.");
    defer all.deinit();
    try std.testing.expectEqual(@as(usize, 2), all.items().len);
    try std.testing.expectEqualStrings("json.emit", all.items()[0]);
    try std.testing.expectEqualStrings("json.parse", all.items()[1]);

    var partial = try runtime.completionCandidates("json.pa");
    defer partial.deinit();
    try std.testing.expectEqual(@as(usize, 1), partial.items().len);
    try std.testing.expectEqualStrings("json.parse", partial.items()[0]);

    var source = try runtime.completionCandidates("str.trim");
    defer source.deinit();
    try std.testing.expectEqual(@as(usize, 3), source.items().len);
    try std.testing.expectEqualStrings("str.trim", source.items()[0]);
    try std.testing.expectEqualStrings("str.trim-left", source.items()[1]);
    try std.testing.expectEqualStrings("str.trim-right", source.items()[2]);

    var native = try runtime.completionCandidates("csv.e");
    defer native.deinit();
    try std.testing.expectEqual(@as(usize, 1), native.items().len);
    try std.testing.expectEqualStrings("csv.emit", native.items()[0]);
}
