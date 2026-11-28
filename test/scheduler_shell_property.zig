//! Generated public-runtime checks for the scheduler's imperative shell.
const std = @import("std");
const minish = @import("minish");
const build_options = @import("build_options");
const cli = @import("cli_test_support.zig");

const allocator = std.testing.allocator;
const scenario_timeout_seconds: u64 = switch (build_options.optimize) {
    // The installed Debug binary uses the tracing DebugAllocator. With that
    // allocator, the teardown of a task tree allocates heavily, so it can take
    // longer than the release liveness deadline without being stuck. This is
    // most likely after many subprocess cases.
    .debug => 30,
    .safe, .fast, .small => 5,
};
const cancel_tree_width: usize = switch (build_options.optimize) {
    // At eight workers, the tracing DebugAllocator serializes every child's
    // allocations and releases on one mutex. Sixty-four children still exercise
    // the real cancellation tree, and the release builds still run the full
    // width.
    .debug => 64,
    .safe, .fast, .small => 300,
};

const Operation = enum(u5) {
    par_each,
    task_join,
    await_one,
    await_any,
    await_for,
    exit,
    wait_graph,
    kernel_fairness,
    result_fairness,
    raise_fairness,
    attempt_materialization,
    wide_wait_setup,
    cancel_tree,
    tasks_mutation,
    root_quiescence,
    infra_stack_handoff,
    infra_fairness,
    value_owner_handoff,
};

const Scenario = struct {
    operation: Operation,
    width: usize,
    workers: []const u8,

    fn decode(encoded: u16) Scenario {
        const operation_count = @typeInfo(Operation).@"enum".field_names.len;
        const operation: Operation = @fromBackingInt(@intCast(encoded % operation_count));
        const width = 1 + (encoded / operation_count) % 12;
        const worker_index = (encoded / (operation_count * 12)) % 4;
        return .{
            .operation = operation,
            .width = width,
            .workers = switch (worker_index) {
                0 => "1",
                1 => "2",
                2 => "4",
                else => "8",
            },
        };
    }
};

fn appendValues(writer: *std.Io.Writer, width: usize, square: bool) !void {
    try writer.writeByte('[');
    for (0..width) |index| {
        if (index != 0) try writer.writeByte(' ');
        const item = if (square) index * index else index;
        try writer.print("{d}", .{item});
    }
    try writer.writeByte(']');
}

fn appendTasks(writer: *std.Io.Writer, width: usize) !void {
    for (0..width) |index| try writer.print("({d}) @spawn ", .{index});
    try writer.print("{d} pack", .{width});
}

fn runShellScenario(encoded: u16) !void {
    const scenario = Scenario.decode(encoded);
    errdefer std.log.err("scheduler scenario: operation={s}, width={d}, workers={s}, encoded={d}", .{
        @tagName(scenario.operation), scenario.width, scenario.workers, encoded,
    });
    var source_buffer = std.Io.Writer.Allocating.init(allocator);
    defer source_buffer.deinit();
    var expected_buffer = std.Io.Writer.Allocating.init(allocator);
    defer expected_buffer.deinit();
    var expected_exit: u8 = 0;

    switch (scenario.operation) {
        .kernel_fairness, .result_fairness, .raise_fairness, .infra_fairness => {
            // The source imports `await-any` before it spawns the finite
            // competitors. Otherwise the first qualified lookup of the word,
            // which is not yet loaded, can park the parent while both
            // children finish. await-any then correctly chooses the lowest
            // finished index, and that result says nothing about cooperative
            // fairness.
            //
            // The spawns also run inside a task. With one worker, that task
            // holds the worker until it parks in await-any, so no competitor
            // can start before the short task exists. If the root thread
            // spawned the competitors instead, an OS preemption between the
            // two spawns could let the long competitor finish first, and the
            // one-worker assertion would fail under load.
            try source_buffer.writer.writeAll("`task (await-any) import ");
        },
        else => {},
    }

    switch (scenario.operation) {
        .par_each => {
            try appendValues(&source_buffer.writer, scenario.width, false);
            try source_buffer.writer.writeAll(" (dup *) @each");
            try appendValues(&expected_buffer.writer, scenario.width, true);
            try expected_buffer.writer.writeByte('\n');
        },
        .task_join => {
            try appendTasks(&source_buffer.writer, scenario.width);
            try source_buffer.writer.writeAll(" (task.await `ok at first) @each");
            try appendValues(&expected_buffer.writer, scenario.width, false);
            try expected_buffer.writer.writeByte('\n');
        },
        .await_one => {
            try source_buffer.writer.writeAll("(42) @spawn task.await");
            try expected_buffer.writer.writeAll("{ok [42]}\n");
        },
        .await_any => {
            try source_buffer.writer.writeAll("(42) @spawn ");
            for (1..scenario.width) |_| try source_buffer.writer.writeAll("dup ");
            try source_buffer.writer.print("{d} pack task.await-any", .{scenario.width});
            try expected_buffer.writer.writeAll("0 {ok [42]}\n");
        },
        .await_for => {
            try source_buffer.writer.writeAll("(42) @spawn dup task.await pop 0 task.await-for");
            try expected_buffer.writer.writeAll("{ok [42]}\n");
        },
        .exit => {
            for (0..scenario.width) |_| {
                try source_buffer.writer.writeAll("((1) () while) @spawn pop ");
            }
            try source_buffer.writer.writeAll("7 exit");
            expected_exit = 7;
        },
        .wait_graph => {
            try source_buffer.writer.writeAll("((1) () while) @spawn `gate set ");
            for (0..scenario.width) |_| try source_buffer.writer.writeAll("(gate task.await) @spawn ");
            try source_buffer.writer.print(
                "{d} pack gate task.cancel (task.await) @each len",
                .{scenario.width},
            );
            try expected_buffer.writer.print("{d}\n", .{scenario.width});
        },
        .kernel_fairness => {
            try source_buffer.writer.writeAll(
                "(([1] 100000 take sum) @spawn pop " ++
                    "([1] 100000 take sum) @spawn " ++
                    "(7) @spawn pair task.await-any pop) @spawn task.await `ok at first",
            );
            try expected_buffer.writer.writeAll("1\n");
        },
        .result_fairness => {
            try source_buffer.writer.writeAll(
                "(([1] 200000 take apply) @spawn " ++
                    "(7) @spawn pair task.await-any pop) @spawn task.await `ok at first",
            );
            try expected_buffer.writer.writeAll("1\n");
        },
        .raise_fairness => {
            try source_buffer.writer.writeAll(
                "[x] 200000 take `trace-value set " ++
                    "(((`kind `custom `trace trace-value 4 pack dict.from-kvs raise) @attempt) @spawn " ++
                    "(7) @spawn pair task.await-any pop) @spawn task.await `ok at first",
            );
            try expected_buffer.writer.writeAll("1\n");
        },
        .attempt_materialization => {
            try source_buffer.writer.writeAll(
                "[1] 200000 take `wide set " ++
                    "((wide apply) @attempt) @spawn task.await `ok at apply `ok at len",
            );
            try expected_buffer.writer.writeAll("200000\n");
        },
        .wide_wait_setup => {
            try source_buffer.writer.writeAll(
                "((1) () while) @spawn `gate set " ++
                    "(gate wrap 200000 take task.await-any) @spawn " ++
                    "(7) @spawn pair task.await-any pop",
            );
            try expected_buffer.writer.writeAll("1\n");
        },
        .cancel_tree => {
            try source_buffer.writer.print(
                "([1] {d} take (((1) () while) @spawn pop) each " ++
                    "(1) () while) @spawn dup 20 task.await-for pop dup task.cancel task.await pop",
                .{cancel_tree_width},
            );
        },
        .tasks_mutation => {
            const width = 300 + scenario.width * 20;
            try source_buffer.writer.print(
                "((1) () while) @spawn `gate set [1] {d} take " ++
                    "(pop (gate task.await pop) @spawn) each pop " ++
                    "gate task.cancel task.pending len pop",
                .{width},
            );
        },
        .root_quiescence => {
            for (0..scenario.width * 20) |_| {
                try source_buffer.writer.writeAll("(1) @spawn pop ");
            }
        },
        .infra_stack_handoff => {
            try appendValues(&source_buffer.writer, scenario.width, false);
            try source_buffer.writer.writeAll(" (dup) infra");
            try expected_buffer.writer.writeByte('[');
            for (0..scenario.width) |index| {
                if (index != 0) try expected_buffer.writer.writeByte(' ');
                try expected_buffer.writer.print("{d}", .{index});
            }
            try expected_buffer.writer.print(" {d}]\n", .{scenario.width - 1});
        },
        .infra_fairness => {
            try source_buffer.writer.writeAll(
                "(([1] 200000 take () infra len) @spawn " ++
                    "(7) @spawn pair task.await-any pop) @spawn task.await `ok at first",
            );
            try expected_buffer.writer.writeAll("1\n");
        },
        .value_owner_handoff => {
            try source_buffer.writer.writeByte('[');
            for (0..scenario.width) |index| {
                if (index != 0) try source_buffer.writer.writeByte(' ');
                try source_buffer.writer.print("{d}", .{index % 3});
            }
            try source_buffer.writer.writeAll("] dup group dict.size swap wrap \"{}\" str.format pop");
            try expected_buffer.writer.print("{d}\n", .{@min(scenario.width, 3)});
        },
    }

    const source = try source_buffer.toOwnedSlice();
    defer allocator.free(source);
    const expected = try expected_buffer.toOwnedSlice();
    defer allocator.free(expected);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("ECL_WORKERS", scenario.workers);
    var result = cli.runOptions(.{
        .argv = &.{ build_options.ecl_exe, source },
        .environ_map = &environment,
        .timeout = .{
            .duration = .{
                .clock = .awake,
                // Release builds keep the strict deadline as a deadlock
                // detector. Debug builds get a separate, longer deadline, which
                // is selected above, so that the release liveness contract is
                // not weakened.
                .raw = .fromSeconds(scenario_timeout_seconds),
            },
        },
    }) catch |err| switch (err) {
        error.Timeout => return error.SchedulerLivenessFailure,
        else => |other| return other,
    };
    defer result.deinit();
    const concurrent_finite_race = !std.mem.eql(u8, scenario.workers, "1") and switch (scenario.operation) {
        .kernel_fairness,
        .result_fairness,
        .raise_fairness,
        .infra_fairness,
        => true,
        else => false,
    };
    if (concurrent_finite_race) {
        // Both tasks are finite, and they run on different workers. Either
        // completion can reach the waiter first, so the result of await-any is
        // deliberately nondeterministic. The one-worker cases still make the
        // exact cooperative-fairness assertion.
        try result.expect(.{
            .exit_code = expected_exit,
            .stderr = "",
        });
        try std.testing.expect(
            std.mem.eql(u8, result.stdout, "0\n") or
                std.mem.eql(u8, result.stdout, "1\n"),
        );
        return;
    }
    try result.expect(.{
        .exit_code = expected_exit,
        .stdout = expected,
        .stderr = "",
    });
}

test "scheduler shell property: cancellation progresses while children replenish retirement" {
    // Repeated public CLI runs keep the coverage that the tracing
    // DebugAllocator provides. The root must reach task.cancel while child
    // loops that allocate keep the reclamation queue nonempty. Then the root
    // must join the entire tree before the process exits.
    const operation_count: u16 = @typeInfo(Operation).@"enum".field_names.len;
    for (0..4) |_| {
        for ([_]u16{ 0, 3 }) |worker_index| {
            try runShellScenario(@backingInt(Operation.cancel_tree) + worker_index * operation_count * 12);
        }
    }
}

test "scheduler shell property: generated public waits always quiesce" {
    try runShellScenario(@backingInt(Operation.kernel_fairness));
    try runShellScenario(@backingInt(Operation.result_fairness));
    try runShellScenario(@backingInt(Operation.raise_fairness));
    try runShellScenario(@backingInt(Operation.attempt_materialization));
    try runShellScenario(@backingInt(Operation.wide_wait_setup));
    try runShellScenario(@backingInt(Operation.tasks_mutation));
    try runShellScenario(@backingInt(Operation.infra_stack_handoff));
    try runShellScenario(@backingInt(Operation.infra_fairness));
    try runShellScenario(@backingInt(Operation.value_owner_handoff));
    try minish.check(allocator, minish.gen.int(u16), runShellScenario, .{
        .num_runs = 42,
        .seed = 0x5e11_c0de,
        .max_shrink_attempts = 12,
    });
}

test "scheduler shell property: a cold builtin load finishes within its unit's turn" {
    // Loading a builtin module takes many small bounded steps. The steps spend
    // the unit's own work budget, rather than one scheduler turn each.
    // Therefore, on one worker, the loading child finishes before a competitor
    // that needs a few turns.
    const source =
        "`task (await-any) import " ++
        "(`json (parse) import 0) @spawn " ++
        "(1500 (1 pop) times 1) @spawn " ++
        "pair task.await-any pop";
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("ECL_WORKERS", "1");
    var result = cli.runOptions(.{
        .argv = &.{ build_options.ecl_exe, source },
        .environ_map = &environment,
        .timeout = .{
            .duration = .{
                .clock = .awake,
                .raw = .fromSeconds(scenario_timeout_seconds),
            },
        },
    }) catch |err| switch (err) {
        error.Timeout => return error.SchedulerLivenessFailure,
        else => |other| return other,
    };
    defer result.deinit();
    try result.expect(.{ .exit_code = 0, .stdout = "0\n", .stderr = "" });
}

test "scheduler shell property: process waits cancel and quiesce" {
    const process_exe = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        build_options.process_exe,
        allocator,
    );
    defer allocator.free(process_exe);
    const source = try std.fmt.allocPrint(
        allocator,
        "`proc (spawn wait) import " ++
            "({{executable \"{s}\" args (\"block\")}} spawn wait) @spawn " ++
            "dup 20 task.await-for pop dup task.cancel task.await pop",
        .{process_exe},
    );
    defer allocator.free(source);
    for ([_][]const u8{ "1", "8" }) |workers| {
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try environment.put("ECL_WORKERS", workers);
        var result = cli.runOptions(.{
            .argv = &.{ build_options.ecl_exe, source },
            .environ_map = &environment,
            .timeout = .{
                .duration = .{
                    .clock = .awake,
                    .raw = .fromSeconds(scenario_timeout_seconds),
                },
            },
        }) catch |err| switch (err) {
            error.Timeout => return error.SchedulerLivenessFailure,
            else => |other| return other,
        };
        defer result.deinit();
        try result.expect(.{ .exit_code = 0, .stdout = "", .stderr = "" });
    }
}
