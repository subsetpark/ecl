const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const test_heap = @import("test_heap.zig");
const session = @import("../session.zig");
const native_fixture = @import("native_fixture_options");

fn runOk(runtime: *session.Session, source: []const u8) !void {
    switch (try runtime.runUnit("concurrency.ecl", source)) {
        .ok => {},
        .incomplete => return error.UnexpectedIncomplete,
        .err => |failure| {
            defer runtime.release(failure);
            return error.UnexpectedLanguageError;
        },
    }
}

fn display(runtime: *session.Session) !session.RenderedText {
    return runtime.stackDisplay();
}

/// Runs a submission that is expected to fail and releases its error, so that
/// a test can check what the failure left behind.
fn runErr(runtime: *session.Session, source: []const u8) !void {
    switch (try runtime.runUnit("concurrency.ecl", source)) {
        .ok => return error.ExpectedLanguageError,
        .incomplete => return error.UnexpectedIncomplete,
        .err => |failure| runtime.release(failure),
    }
}

test "concurrency: cooperative sessions preserve public task behavior" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "(1 2 +) @spawn task.await");
    var actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("{ok [3]}", actual.bytes());
}

test "concurrency: native shutdown releases delayed continuations and image pins" {
    var counting: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = test_heap.stack_trace_frames }) = .init;
    const allocator = counting.allocator();
    {
        var output_buffer: [64]u8 = undefined;
        var diagnostic_buffer: [64]u8 = undefined;
        var output = std.Io.Writer.Discarding.init(&output_buffer);
        var diagnostics = std.Io.Writer.Discarding.init(&diagnostic_buffer);
        var runtime_inputs = try runtime_fixture.Fixture.init();
        defer runtime_inputs.deinit();
        var runtime = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{
            .io = std.testing.io,
            .output = &output.writer,
            .diagnostics = &diagnostics.writer,
            .ecl_path = native_fixture.directory,
        }), .{ .worker_pool = 1 }, .evaluate);
        try runOk(&runtime, "(9 sample.yield-forever) @spawn pop");
        runtime.deinit();
    }
    try std.testing.expectEqual(.ok, counting.deinit());
}

test "concurrency: cooperative ready work cannot starve bounded retirement" {
    var counting: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = test_heap.stack_trace_frames }) = .init;
    const allocator = counting.allocator();
    {
        var runtime_inputs = try runtime_fixture.Fixture.init();
        defer runtime_inputs.deinit();
        var runtime = try session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{}), .cooperative, .evaluate);
        defer runtime.deinit();
        counting.requested_memory_limit = counting.total_requested_bytes + 512 * 1024;
        try runOk(
            &runtime,
            "((1) () while) @spawn `spinner set " ++
                "(0 (dup 4096 <) (1 + [1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16] pop) while pop) " ++
                "@spawn task.await pop spinner task.cancel spinner task.await pop",
        );
    }
    try std.testing.expectEqual(.ok, counting.deinit());
}

test "concurrency: relocating a session handle preserves live runtime links" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var original = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    try runOk(&original, "((1) () while) @spawn `relocated-task set");

    // Session is deliberately a movable handle. After this copy, the live task,
    // the root task scope, and the environment must hold pointers only into the
    // part of the Session that stays at a fixed heap address.
    var runtime = original;
    original = undefined;
    defer runtime.deinit();

    try runOk(&runtime, "relocated-task dup task.cancel task.await");
    var actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expect(std.mem.indexOf(u8, actual.bytes(), "kind cancelled") != null);
}

test "concurrency: task identity rendering dict keys and cached await are observable" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 2 }, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "(7) @spawn dup str");
    {
        var actual = try display(&runtime);
        defer actual.deinit();
        try std.testing.expectEqualStrings("<task:1> \"<task:1>\"", actual.bytes());
    }
    try runOk(
        &runtime,
        "pop `identity-task set " ++
            "identity-task type identity-task dup match? " ++
            "identity-task 9 pair dict.from-kvs identity-task has?",
    );
    {
        var actual = try display(&runtime);
        defer actual.deinit();
        try std.testing.expectEqualStrings("task 1 1", actual.bytes());
    }
    try runOk(&runtime, "pop pop pop (2 3 +) @spawn dup task.await pop task.await");
    {
        var actual = try display(&runtime);
        defer actual.deinit();
        try std.testing.expectEqualStrings("{ok [5]}", actual.bytes());
    }
}

test "concurrency: two parked waiters share one cached result with one worker" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(
        &runtime,
        "(42) @spawn `shared-task set " ++
            "shared-task shared-task pair (task.await) @each",
    );
    var actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("({ok [42]} {ok [42]})", actual.bytes());
}

test "concurrency: runtime task markers cannot be parsed bare or nested" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    const bare = (try runtime.runUnit("marker.ecl", "\"<task:4>\" parse")).err;
    runtime.release(bare);
    const nested = (try runtime.runUnit("marker.ecl", "\"(<task:4>)\" parse")).err;
    runtime.release(nested);
    try runOk(&runtime, "\"\\\"<task:4>\\\"\" parse");
}

test "concurrency: cancellation timeout and later await remain distinct" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "((1) () while) @spawn dup 1 task.await-for swap task.cancel");
    var actual = try display(&runtime);
    try std.testing.expect(std.mem.indexOf(u8, actual.bytes(), "kind timeout") != null);
    actual.deinit();
    try runOk(&runtime, "pop ((1) () while) @spawn dup task.cancel task.await");
    actual = try display(&runtime);
    try std.testing.expect(std.mem.indexOf(u8, actual.bytes(), "kind cancelled") != null);
    actual.deinit();
}

test "concurrency: task module cancellation reaches a runnable child" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    // Module resolution can yield before cancellation is requested. The child
    // stays active, so that this case tests cancellation whatever the dispatch
    // order is.
    try runOk(&runtime, "(((1) () while) @spawn dup task.cancel task.await) @spawn task.await");
    var actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expect(std.mem.indexOf(u8, actual.bytes(), "kind cancelled") != null);
    try std.testing.expect(std.mem.indexOf(u8, actual.bytes(), "ok [1]") == null);
}

test "concurrency: a deadline wait on a finished task returns its result at once" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "(1) @spawn dup task.await pop 1000000 task.await-for pop");
}

test "concurrency: an already-expired pending deadline times out at once" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "((1) () while) @spawn dup 0 task.await-for");
    var actual = try display(&runtime);
    try std.testing.expect(std.mem.indexOf(u8, actual.bytes(), "kind timeout") != null);
    actual.deinit();
    try runOk(&runtime, "pop dup task.cancel task.await pop");
}

test "concurrency: cancelling a deadline waiter leaves no far-future wait behind" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(
        &runtime,
        "((1) () while) @spawn `target-task set " ++
            "(target-task 1000000 task.await-for) @spawn dup task.cancel task.await pop " ++
            "target-task task.cancel target-task task.await pop",
    );
}

test "concurrency: seventy concurrent deadline waits all resolve" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(
        &runtime,
        "((1) () while) @spawn `timer-target set " ++
            "[20] 70 take (timer-target swap task.await-for) @each pop " ++
            "timer-target task.cancel timer-target task.await pop",
    );
}

test "concurrency: tasks persist across units and structured close reaches quiescence" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "((1) () while) @spawn");
    try runOk(&runtime, "task.pending first task.cancel task.await");
    var actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expect(std.mem.indexOf(u8, actual.bytes(), "kind cancelled") != null);
}

test "concurrency: tasks snapshots include pending descendants in @spawn preorder" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(
        &runtime,
        "(((1) () while) @spawn pop (1) () while) @spawn dup 2 task.await-for pop task.pending len",
    );
    var actual = try display(&runtime);
    try std.testing.expectEqualStrings("<task:1> 2", actual.bytes());
    actual.deinit();
    try runOk(&runtime, "pop dup task.cancel task.await pop");
    actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("", actual.bytes());
}

test "concurrency: transitioning reductions share inputs and remain cancellable" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // The parent constructs the input once, and every child uses the same
    // float list without copying it. The worker-count gates run this case at
    // both one and eight workers.
    try runOk(&runtime, "131073 range 0.0 * 1.0 + `reduction-input set " ++
        "[0 1 2 3] (pop reduction-input 0 (+) fold reduction-input 0 (+) scan last pair) @each " ++
        "[[131073.0 131073.0] [131073.0 131073.0] [131073.0 131073.0] [131073.0 131073.0]] match?");
    var actual = try display(&runtime);
    try std.testing.expectEqualStrings("1", actual.bytes());
    actual.deinit();
    // The child repeats its reductions, so it stays alive whatever the worker
    // speed is. A peer can finish, and then the child can be cancelled and
    // joined.
    try runOk(&runtime, "pop ((1) (reduction-input 0 (+) fold pop reduction-input 0 (+) scan pop) while) @spawn " ++
        "(7) @spawn task.await pop dup task.cancel task.await `err at `kind at");
    actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("cancelled", actual.bytes());
}

test "concurrency: vector reductions own their accumulator across safe points" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();
    // The children share the rows, and each child owns only its own
    // accumulators. Each row is longer than one kernel quantum, so a step that
    // has taken ownership of its accumulator reaches a safe point in the
    // middle of a row.
    try runOk(&runtime, "3 range (pop 131073 range 0.0 * 1.0 +) each `rows set " ++
        "[0 1 2 3] (pop rows (+) fold1 first) @each [3.0 3.0 3.0 3.0] match?");
    var actual = try display(&runtime);
    try std.testing.expectEqualStrings("1", actual.bytes());
    actual.deinit();
    // Cancellation can arrive while a cursor owns the accumulator that was
    // handed to it. If that accumulator were mishandled, the testing allocator
    // would report a leaked or doubly released value.
    try runOk(&runtime, "pop ((1) (rows (+) fold1 pop) while) @spawn " ++
        "(7) @spawn task.await pop dup task.cancel task.await `err at `kind at");
    actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("cancelled", actual.bytes());
}

test "concurrency: one-worker kernel safe points let another unit progress" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(
        &runtime,
        "([1] 5000000 take sum) @spawn pop " ++
            "([1] 5000000 take sum) @spawn " ++
            "(7) @spawn pair task.await-any pop",
    );
    var actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("1", actual.bytes());
}

test "concurrency: a large built body and a large re-scope cannot starve a peer task" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    // There is one worker, so the short task can finish first only if the long
    // task yields. The long task contains both user-sized parts of opening a
    // fiber: a 70,000-value body built for a new substack, and a construction
    // body relinked against a new image. If either part ran to completion
    // inside one scheduler step, the peer could not report first.
    try runOk(
        &runtime,
        "(70000 range (69999 (pop) times) cat @attempt pop " ++
            "70000 range (69999 (pop) times) ((1) `x defp ( -- n ) (x) `go def) " ++
            "`starve @defm `starve.go execute) @spawn " ++
            "(7) @spawn pair task.await-any pop",
    );
    var actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("1", actual.bytes());
}

test "concurrency: a failing sibling cancels peers mid-construction" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    // The leftmost child fails at once, while each of its siblings is part-way
    // through building and running a large body. Cancellation must reach the
    // siblings between slices. Therefore a construction that yielded only when
    // it completed would make this case hang rather than fail.
    const failure = switch (try runtime.runUnit(
        "concurrency.ecl",
        "[0 1 2 3] ((0 =) (1 0 div) (30000 range (29999 (pop) times) cat @attempt pop 1) if) @each",
    )) {
        .err => |item| item,
        .ok, .incomplete => return error.ExpectedLanguageError,
    };
    defer runtime.release(failure);
}

test "concurrency: large task results materialize across scheduler slices" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "([1] 70000 take apply) @spawn task.await `ok at len");
    var actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("70000", actual.bytes());
}

test "concurrency: @each failure cancellation reaches sibling descendants" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(
        &runtime,
        "([([1] 70000 take sum pop missing) " ++
            "(((1) () while) @spawn pop (1) () while)] " ++
            "(apply) @each) @attempt pop",
    );
}

test "concurrency: await-any ties and @each preserve program order" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 8 }, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "(10) @spawn dup task.await pop dup pair task.await-any pop");
    var actual = try display(&runtime);
    try std.testing.expectEqualStrings("0", actual.bytes());
    actual.deinit();
    try runOk(&runtime, "pop [1 2 3] (dup *) @each");
    actual = try display(&runtime);
    try std.testing.expectEqualStrings("[1 4 9]", actual.bytes());
    actual.deinit();
}

test "concurrency: @each is unaffected by a session redefinition of a core word" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "(x -- y) (pop 99) `first def [1 2 3] () @each");
    var actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("[1 2 3]", actual.bytes());
}

test "concurrency: task results compose with each in input order" {
    for ([_]usize{ 1, 8 }) |worker_count| {
        var runtime_inputs = try runtime_fixture.Fixture.init();
        defer runtime_inputs.deinit();
        var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = worker_count }, .evaluate);
        defer runtime.deinit();
        try runOk(&runtime, "[(10) (20 21) ()] (@spawn) each (task.await) each");
        var actual = try display(&runtime);
        defer actual.deinit();
        try std.testing.expectEqualStrings("({ok [10]} {ok [20 21]} {ok ()})", actual.bytes());
        try runOk(&runtime, "pop [] (task.await) each");
        var empty = try display(&runtime);
        defer empty.deinit();
        try std.testing.expectEqualStrings("()", empty.bytes());
    }
}

test "concurrency: complete console calls do not interleave bytes" {
    var bytes: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &writer }), .default, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "[(\"aaaa\" io.prin 0) (\"bbbb\" io.prin 0)] (apply) @each pop");
    const written = writer.buffered();
    try std.testing.expect(std.mem.eql(u8, written, "aaaabbbb") or
        std.mem.eql(u8, written, "bbbbaaaa"));
}

test "concurrency: @each is a reflective prelude definition" {
    var output_bytes: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_bytes);
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{ .output = &output }), .default, .evaluate);
    defer runtime.deinit();
    try runOk(
        &runtime,
        "`@each doc len 0 > `@each see words",
    );
    var reflected = try display(&runtime);
    defer reflected.deinit();
    try std.testing.expectEqualStrings("1", reflected.bytes());
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "@spawn") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "@each") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "task-join") == null);
}

test "concurrency: terminal @each child errors settle join cleanup" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    for ([_][]const u8{ "[1] (dup) @each", "[1] (missing) @each" }) |source| {
        switch (try runtime.runUnit("concurrency.ecl", source)) {
            .err => |failure| runtime.release(failure),
            .ok, .incomplete => return error.ExpectedLanguageError,
        }
        try runOk(&runtime, "task.pending len");
        var actual = try display(&runtime);
        try std.testing.expectEqualStrings("0", actual.bytes());
        actual.deinit();
        try runOk(&runtime, "pop");
    }
}

test "concurrency: exit is root-owned outside @attempt" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "(7 exit) @attempt (7 exit) @spawn task.await");
    try std.testing.expectEqual(@as(?u8, null), runtime.requestedExit());
}

test "concurrency: a task spawned inside @attempt belongs to the enclosing scope" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    // `@attempt` is a stack transaction, not a task scope. It returns while the
    // task is still alive, and the task then completes normally. A cancelled
    // task could never return this value, so the assertion does not depend on
    // timing.
    try runOk(&runtime, "((20 clock.sleep 7) @spawn) @attempt `ok at first task.await");
    var actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("{ok [7]}", actual.bytes());
}

test "concurrency: a failing @attempt cancels no spawned task" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runOk(&runtime, "(((1) () while) @spawn pop `domain error.new fail) @attempt pop task.pending len");
    var actual = try display(&runtime);
    try std.testing.expectEqualStrings("1", actual.bytes());
    actual.deinit();
    try runOk(&runtime, "pop task.pending first dup task.cancel task.await pop");
    actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("", actual.bytes());
}

test "concurrency: a failing root unit cancels no spawned task" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = 1 }, .evaluate);
    defer runtime.deinit();
    try runErr(&runtime, "((1) () while) @spawn pop `domain error.new fail");
    try runOk(&runtime, "task.pending len");
    var actual = try display(&runtime);
    try std.testing.expectEqualStrings("1", actual.bytes());
    actual.deinit();
    try runOk(&runtime, "pop task.pending first dup task.cancel task.await pop");
    actual = try display(&runtime);
    defer actual.deinit();
    try std.testing.expectEqualStrings("", actual.bytes());
}

test "concurrency: tasks see a redefinition at their next dispatch" {
    // Each task's loop body is a quotation applied at run time, so every
    // dispatch of `v` reads the definition that is current at that moment,
    // while the root replaces `v`. Every sum lies between the total with only
    // old definitions and the total with only new ones, and no replaced
    // definition is reclaimed while a task can still reach it.
    for ([_]usize{ 1, 8 }) |workers| {
        var heap: test_heap.SessionHeap = .init;
        defer test_heap.retire(&heap);
        var runtime_inputs = try runtime_fixture.Fixture.init();
        defer runtime_inputs.deinit();
        var runtime = try session.Session.init(heap.allocator(), &.{}, runtime_inputs.inputs(.{}), .{ .worker_pool = workers }, .evaluate);
        defer runtime.deinit();
        try runOk(
            &runtime,
            "(1) `v def [1 2 3 4 5 6 7 8] (pop (0 2000 (v +) times) @spawn) each " ++
                "(2) `v def (3) `v def (2) `v def " ++
                "(task.await `ok at first dup 2000 >= swap 6000 <= and) each",
        );
        var shown = try display(&runtime);
        defer shown.deinit();
        try std.testing.expectEqualStrings("[1 1 1 1 1 1 1 1]", shown.bytes());
    }
}
