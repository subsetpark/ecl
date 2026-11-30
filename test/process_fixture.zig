//! Hermetic subprocess fixture for the public `proc` acceptance surface.
//!
//! Every behavior is selected by an explicit mode. The fixture performs no
//! PATH lookup, shell invocation, network access, or timing-based readiness.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len < 2) return error.MissingMode;
    const mode = arguments[1];
    if (std.mem.eql(u8, mode, "--ecl-private-git-helper")) {
        if (init.environ_map.get("ECL_OOM_PROBE") != null) return error.InheritedEnvironment;
        const dir = std.Io.Dir.cwd();
        try dir.createDirPath(init.io, "repository/objects/nested");
        try dir.writeFile(init.io, .{ .sub_path = "repository/objects/nested/object", .data = "object" });
        try dir.writeFile(init.io, .{ .sub_path = "commit", .data = &@as([40]u8, @splat('a')) });
        try dir.writeFile(init.io, .{ .sub_path = "manifest", .data = "{}" });
        try dir.writeFile(init.io, .{ .sub_path = "artifact.tgz", .data = "ab" });
        return;
    }
    if (std.mem.eql(u8, mode, "inspect")) return inspect(init, arguments[2..]);
    if (std.mem.eql(u8, mode, "echo")) return echo(init);
    if (std.mem.eql(u8, mode, "split")) return split(init, arguments[2..]);
    if (std.mem.eql(u8, mode, "exit")) return exitWith(arguments[2..]);
    if (std.mem.eql(u8, mode, "large")) return large(init, arguments[2..]);
    if (std.mem.eql(u8, mode, "flood")) return flood(init);
    if (std.mem.eql(u8, mode, "block")) return block(init);
    if (std.mem.eql(u8, mode, "ready")) return readyBlock(init);
    if (std.mem.eql(u8, mode, "close-stdin")) return closeStdin(init);
    if (std.mem.eql(u8, mode, "first-byte")) return firstByte(init);
    if (std.mem.eql(u8, mode, "ignore-term")) return ignoreTerm(init);
    if (std.mem.eql(u8, mode, "ignore-term-stderr")) return ignoreTermStderr(init);
    if (std.mem.eql(u8, mode, "descendant")) return descendant(init, arguments[0]);
    if (std.mem.eql(u8, mode, "orphan-descendant"))
        return orphanDescendant(init, arguments[0], arguments[2..]);
    return error.UnknownMode;
}

fn stdoutWriter(io: std.Io, buffer: []u8) std.Io.File.Writer {
    return std.Io.File.stdout().writerStreaming(io, buffer);
}

fn stderrWriter(io: std.Io, buffer: []u8) std.Io.File.Writer {
    return std.Io.File.stderr().writerStreaming(io, buffer);
}

fn inspect(init: std.process.Init, arguments: []const []const u8) !void {
    var output_buffer: [4096]u8 = undefined;
    var output = stdoutWriter(init.io, &output_buffer);
    const cwd = try std.process.currentPathAlloc(init.io, init.gpa);
    defer init.gpa.free(cwd);
    try output.interface.print("cwd={s}\n", .{cwd});
    try output.interface.print("probe={s}\n", .{init.environ_map.get("ECL_PROCESS_PROBE") orelse "<absent>"});
    for (arguments, 0..) |argument, index|
        try output.interface.print("arg[{d}]={s}\n", .{ index, argument });
    try output.interface.flush();
}

fn echo(init: std.process.Init) !void {
    var input_buffer: [8192]u8 = undefined;
    var input = std.Io.File.stdin().reader(init.io, &input_buffer);
    var output_buffer: [8192]u8 = undefined;
    var output = stdoutWriter(init.io, &output_buffer);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const amount = try input.interface.readSliceShort(&chunk);
        if (amount == 0) break;
        try output.interface.writeAll(chunk[0..amount]);
        try output.interface.flush();
    }
}

fn split(init: std.process.Init, arguments: []const []const u8) !void {
    if (arguments.len != 2) return error.BadArguments;
    var output_buffer: [4096]u8 = undefined;
    var output = stdoutWriter(init.io, &output_buffer);
    var error_buffer: [4096]u8 = undefined;
    var error_output = stderrWriter(init.io, &error_buffer);
    try output.interface.writeAll(arguments[0]);
    try error_output.interface.writeAll(arguments[1]);
    try output.interface.flush();
    try error_output.interface.flush();
}

fn exitWith(arguments: []const []const u8) !void {
    if (arguments.len != 1) return error.BadArguments;
    std.process.exit(try std.fmt.parseInt(u8, arguments[0], 10));
}

fn large(init: std.process.Init, arguments: []const []const u8) !void {
    if (arguments.len != 2) return error.BadArguments;
    const stdout_bytes = try std.fmt.parseInt(usize, arguments[0], 10);
    const stderr_bytes = try std.fmt.parseInt(usize, arguments[1], 10);
    var output_buffer: [8192]u8 = undefined;
    var output = stdoutWriter(init.io, &output_buffer);
    var error_buffer: [8192]u8 = undefined;
    var error_output = stderrWriter(init.io, &error_buffer);
    var remaining_stdout = stdout_bytes;
    var remaining_stderr = stderr_bytes;
    const stdout_chunk = &@as([4096]u8, @splat('o'));
    const stderr_chunk = &@as([4096]u8, @splat('e'));
    while (remaining_stdout != 0 or remaining_stderr != 0) {
        if (remaining_stdout != 0) {
            const amount = @min(remaining_stdout, stdout_chunk.len);
            try output.interface.writeAll(stdout_chunk[0..amount]);
            try output.interface.flush();
            remaining_stdout -= amount;
        }
        if (remaining_stderr != 0) {
            const amount = @min(remaining_stderr, stderr_chunk.len);
            try error_output.interface.writeAll(stderr_chunk[0..amount]);
            try error_output.interface.flush();
            remaining_stderr -= amount;
        }
    }
}

fn flood(init: std.process.Init) !void {
    var output_buffer: [4096]u8 = undefined;
    var output = stdoutWriter(init.io, &output_buffer);
    var error_buffer: [4096]u8 = undefined;
    var error_output = stderrWriter(init.io, &error_buffer);
    while (true) {
        try output.interface.writeAll(&@as([4096]u8, @splat('o')));
        try output.interface.flush();
        try error_output.interface.writeAll(&@as([4096]u8, @splat('e')));
        try error_output.interface.flush();
    }
}

fn block(init: std.process.Init) !void {
    var input_buffer: [256]u8 = undefined;
    var input = std.Io.File.stdin().reader(init.io, &input_buffer);
    var discarded: [256]u8 = undefined;
    while (try input.interface.readSliceShort(&discarded) != 0) {}
    // EOF on input is only an input event. It does not make the blocking
    // fixture terminate. This keeps the `proc.run` deadline tests hermetic,
    // because `proc.run` always closes the child's input. TERM and KILL still
    // stop the process.
    var forever: std.Io.Event = .unset;
    forever.waitUncancelable(init.io);
}

fn closeStdin(init: std.process.Init) !void {
    std.Io.File.stdin().close(init.io);
    var buffer: [16]u8 = undefined;
    var output = stdoutWriter(init.io, &buffer);
    try output.interface.writeAll("!");
    try output.interface.flush();
    var forever: std.Io.Event = .unset;
    forever.waitUncancelable(init.io);
}

fn firstByte(init: std.process.Init) !void {
    var input_buffer: [8192]u8 = undefined;
    var input = std.Io.File.stdin().reader(init.io, &input_buffer);
    var first: ?u8 = null;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const amount = try input.interface.readSliceShort(&chunk);
        if (amount == 0) break;
        if (first == null) first = chunk[0];
    }
    var output_buffer: [1]u8 = undefined;
    var output = stdoutWriter(init.io, &output_buffer);
    try output.interface.writeByte(first orelse return error.MissingInput);
    try output.interface.flush();
}

fn ignoreTerm(init: std.process.Init) !void {
    ignoreTermSignal();
    try readyBlock(init);
}

fn readyBlock(init: std.process.Init) !void {
    var output_buffer: [1]u8 = undefined;
    var output = stdoutWriter(init.io, &output_buffer);
    try output.interface.writeByte(1);
    try output.interface.flush();
    try block(init);
}

fn ignoreTermStderr(init: std.process.Init) !void {
    ignoreTermSignal();
    var output_buffer: [1]u8 = undefined;
    var output = stderrWriter(init.io, &output_buffer);
    try output.interface.writeByte(1);
    try output.interface.flush();
    try block(init);
}

fn ignoreTermSignal() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &action, null);
}

fn descendant(init: std.process.Init, executable: []const u8) !void {
    var child = try std.process.spawn(init.io, .{
        .argv = &.{ executable, "ignore-term" },
        .stdin = .inherit,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    const ready_file = child.stdout.?;
    child.stdout = null;
    defer ready_file.close(init.io);
    var ready: [1]u8 = undefined;
    var ready_len: usize = 0;
    while (ready_len != ready.len) {
        const amount = try ready_file.readStreaming(init.io, &.{ready[ready_len..]});
        if (amount == 0) return error.DescendantExitedBeforeReady;
        ready_len += amount;
    }
    if (ready[0] != 1) return error.InvalidDescendantReady;
    var output_buffer: [128]u8 = undefined;
    var output = stdoutWriter(init.io, &output_buffer);
    try output.interface.print(
        "descendant={d} leader={d}\n",
        .{ child.id.?, std.posix.system.getpid() },
    );
    try output.interface.flush();
    try block(init);
    _ = try child.wait(init.io);
}

fn orphanDescendant(init: std.process.Init, executable: []const u8, arguments: []const []const u8) !void {
    if (arguments.len != 1) return error.BadArguments;
    const retained = if (std.mem.eql(u8, arguments[0], "retained"))
        true
    else if (std.mem.eql(u8, arguments[0], "redirected"))
        false
    else
        return error.BadArguments;
    var child = try std.process.spawn(init.io, .{
        .argv = &.{ executable, "ignore-term-stderr" },
        .stdin = if (retained) .inherit else .ignore,
        .stdout = if (retained) .inherit else .ignore,
        .stderr = .pipe,
    });
    const ready_file = child.stderr.?;
    child.stderr = null;
    defer ready_file.close(init.io);
    var ready: [1]u8 = undefined;
    var ready_len: usize = 0;
    while (ready_len != ready.len) {
        const amount = try ready_file.readStreaming(init.io, &.{ready[ready_len..]});
        if (amount == 0) return error.DescendantExitedBeforeReady;
        ready_len += amount;
    }
    if (ready[0] != 1) return error.InvalidDescendantReady;
    var output_buffer: [128]u8 = undefined;
    var output = stdoutWriter(init.io, &output_buffer);
    try output.interface.print(
        "descendant={d} leader={d}\n",
        .{ child.id.?, std.posix.system.getpid() },
    );
    try output.interface.flush();
}
