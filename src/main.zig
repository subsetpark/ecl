//! The `ecl` command, which is the only host of a Session.
//!
//! `entry` reads the startup directory and the environment entries once, and
//! every command that starts a Session passes the same `Startup` value to it,
//! so all Sessions of one command run against the same host inputs. Project
//! root discovery starts at that startup directory.
//!
//! Each command that evaluates source creates one `CliRuntime`. The runtime
//! holds the writer buffers, the writers, the filesystem root storage, and the
//! Session, because the Session holds pointers into the other fields until it
//! is destroyed. When Session construction fails, the runtime holds no live
//! Session.
//!
//! The command constructs the line editor only when standard input is a
//! terminal and no arguments were given. Every other mode (a script, `-e`,
//! source text, or standard input that is not a terminal) runs its source as
//! one submission through the same `Session.runUnit` that the REPL uses.
const std = @import("std");
const ecl = @import("ecl-internal");
/// The errors of the command-line entry point. `HostConfigReported` means that
/// Session construction rejected its host configuration, and that
/// `CliRuntime.init` has already printed the reason.
const AppError = error{ OutOfMemory, Io, HostConfigReported };
const help =
    \\ecl — a homoiconic concatenative array calculator
    \\
    \\USAGE:
    \\    ecl                         Start a REPL (or read stdin as one submission)
    \\    ecl -e <SOURCE> [ARGS...]  Evaluate source and print the stack
    \\    ecl <FILE> [ARGS...]       Run a UTF-8 script
    \\    ecl -p <FILE> [ARGS...]    Run a UTF-8 script and print the stack
    \\    ecl <SOURCE> [ARGS...]     Evaluate source and print the stack
    \\    ecl fmt <FILE|->           Format source to standard output
    \\    ecl fmt -w <FILE>          Format and atomically rewrite a file
    \\    ecl <APPLICATION> [ARGS...] Run an installed application
    \\    ecl test [OPTIONS] [-- ARGS...]  Run the project's tests
    \\
    \\OPTIONS:
    \\    -e, --eval <SOURCE>        Evaluate source text
    \\    -p, --print-stack          Print the final stack after a script
    \\    -h, --help                 Show this help
    \\    -V, --version              Show the version
    \\
;
pub fn main(init: std.process.Init) void {
    const status = entry(init) catch |err| switch (err) {
        error.OutOfMemory => failure: {
            writeFile(init.io, .stderr, "ecl: out of memory\n") catch
                std.process.exit(2);
            break :failure 2;
        },
        error.Io => failure: {
            writeFile(init.io, .stderr, "ecl: I/O failure\n") catch
                std.process.exit(1);
            break :failure 1;
        },
        error.HostConfigReported => 1,
    };
    if (status != 0) std.process.exit(status);
}
const Startup = struct {
    process: std.process.Init,
    cwd: []const u8,
    environ: []const ecl.machine.Environ.Entry,
    /// The project root that an installed application runs in. When it is
    /// set, it replaces the caller's project and `ECL_PATH`.
    module_root: ?[]const u8 = null,
    /// The number of scheduler workers. `configuredWorkers` sets it, and every
    /// command that starts a Session calls `configuredWorkers` first.
    worker_count: usize = 1,
};

// Without this, Debug builds use the checked allocator from `std.start`, which
// unwinds seven DWARF frames on every allocation. On macOS that cost dominates
// any run of an installed package application. Therefore the CLI keeps the
// checks, but records only as many allocation trace frames as
// `-Dalloc-trace-frames` requests.
const own_debug_allocator = @import("builtin").mode == .debug;
const alloc_trace_frames = @import("alloc_options").trace_frames;

fn entry(inherited: std.process.Init) AppError!u8 {
    var checked: ?std.heap.SafeAllocator = null;
    var process = inherited;
    if (own_debug_allocator) {
        checked = .init(std.heap.page_allocator, .{ .stack_trace_frames = alloc_trace_frames });
        process.gpa = checked.?.allocator();
    }
    defer if (checked) |*allocator| {
        _ = allocator.deinit();
    };
    const cwd = std.Io.Dir.cwd().realPathFileAlloc(process.io, ".", process.gpa) catch return error.Io;
    defer process.gpa.free(cwd);
    const init: Startup = .{ .process = process, .cwd = cwd, .environ = try environSnapshot(process) };
    return dispatch(init);
}

fn dispatch(startup: Startup) AppError!u8 {
    var init = startup;
    const arguments = init.process.minimal.args.toSlice(init.process.arena.allocator()) catch
        return error.OutOfMemory;
    const cli = arguments[1..];
    const first: []const u8 = if (cli.len > 0) cli[0] else "";
    if (std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help")) {
        try writeFile(init.process.io, .stdout, help);
        return 0;
    }
    if (std.mem.eql(u8, first, "-V") or std.mem.eql(u8, first, "--version")) {
        var buffer: [64]u8 = undefined;
        const version = std.fmt.bufPrint(&buffer, "ecl {s}\n", .{ecl.version}) catch
            @panic("version string exceeds its fixed output buffer");
        try writeFile(init.process.io, .stdout, version);
        return 0;
    }
    if (std.mem.eql(u8, first, "fmt")) return formatCommand(init, cli[1..]);
    if (std.mem.eql(u8, first, "test")) return testCommand(init, cli[1..]);
    init = try configuredWorkers(init) orelse return 2;
    // `-p` makes script files and installed applications print the final
    // stack. Every other evaluation mode prints it without the flag.
    const print_stack = std.mem.eql(u8, first, "-p") or std.mem.eql(u8, first, "--print-stack");
    return evaluate(init, if (print_stack) cli[1..] else cli, print_stack);
}

fn evaluate(init: Startup, cli: []const []const u8, print_stack: bool) AppError!u8 {
    if (cli.len == 0) {
        const tty = std.Io.File.stdin().isTty(init.process.io) catch return error.Io;
        return if (tty) repl(init) else runStdin(init, &.{});
    }
    const first = cli[0];
    if (std.mem.eql(u8, first, "-e") or std.mem.eql(u8, first, "--eval")) {
        if (cli.len < 2) return emitSyntheticError(
            init,
            .io,
            "-e/--eval requires source text",
            null,
        );
        return executeSource(init, "<command>", cli[1], cli[2..], true, .data);
    }
    if (std.mem.eql(u8, first, "-")) return runStdin(init, cli[1..]);
    if (try installedApplication(init, first, cli[1..], print_stack)) |status| return status;
    const is_file: bool = file: {
        std.Io.Dir.cwd().access(init.process.io, first, .{ .read = true }) catch |err| switch (err) {
            error.FileNotFound, error.NameTooLong, error.BadPathName => break :file false,
            else => return emitIoError(init, "cannot access script", err),
        };
        break :file true;
    };
    if (is_file) {
        const source = std.Io.Dir.cwd().readFileAlloc(
            init.process.io,
            first,
            init.process.gpa,
            .unlimited,
        ) catch |err| return emitIoError(init, "cannot read script", err);
        defer init.process.gpa.free(source);
        return executeSource(init, first, source, cli[1..], print_stack, .data);
    }
    if (std.mem.endsWith(u8, first, ".ecl")) {
        var buffer: [512]u8 = undefined;
        const message = std.fmt.bufPrint(
            &buffer,
            "script file `{s}` does not exist",
            .{first},
        ) catch "script file does not exist";
        return emitSyntheticError(init, .io, message, null);
    }
    return executeSource(init, "<command>", first, cli[1..], true, .data);
}

fn applicationName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    return true;
}

fn installedApplication(init: Startup, name: []const u8, arguments: []const []const u8, print_stack: bool) AppError!?u8 {
    if (!applicationName(name)) return null;
    const allocator = init.process.gpa;
    const executable = std.process.executablePathAlloc(init.process.io, allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Io,
    };
    defer allocator.free(executable);
    const bin = std.fs.path.dirname(executable) orelse return null;
    const prefix = std.fs.path.dirname(bin) orelse return null;
    const app_dir = try std.fs.path.join(allocator, &.{ prefix, "share", "ecl", "apps", name });
    defer allocator.free(app_dir);
    // An installed application is a directory that contains `main.ecl`. The
    // application finds its modules only in that directory.
    const entry_path = try std.fs.path.join(allocator, &.{ app_dir, "main.ecl" });
    defer allocator.free(entry_path);
    const source = std.Io.Dir.cwd().readFileAlloc(init.process.io, entry_path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        error.OutOfMemory => return error.OutOfMemory,
        else => return try emitIoError(init, "cannot read installed application entry", err),
    };
    defer allocator.free(source);
    var application = init;
    application.module_root = app_dir;
    return try executeSource(application, entry_path, source, arguments, print_stack, .data);
}

const test_help =
    \\USAGE:
    \\    ecl test [--runner <qualified-word>] [-- <arguments...>]
    \\
    \\OPTIONS:
    \\    --runner <qualified-word>  Select a public userland runner
    \\
;

fn testUsage(init: Startup) AppError!u8 {
    try writeFile(init.process.io, .stderr, test_help);
    return 1;
}

fn validateRunner(name: []const u8) AppError!bool {
    const separator = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    if (separator == 0 or separator + 1 == name.len) return false;
    _ = ecl.intern.internModuleName(name[0..separator]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidName => return false,
    };
    _ = ecl.intern.internNamespace(name[separator + 1 ..]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidName => return false,
    };
    return true;
}

/// The runtime state of one CLI command. It must be initialized at its final
/// address, and it must not be moved after `init`, because the writers hold
/// pointers to these buffers, and the Session holds pointers to the writers
/// and to the filesystem roots until teardown.
const CliRuntime = struct {
    output_buffer: [4096]u8,
    diagnostic_buffer: [4096]u8,
    output_writer: std.Io.File.Writer,
    diagnostic_writer: std.Io.File.Writer,
    roots: [1]ecl.Filesystem.Root,
    session: ecl.session.Session,

    fn init(
        self: *CliRuntime,
        startup: Startup,
        arguments: []const []const u8,
        standard_input: ecl.machine.StandardInput.Availability,
        mode: ecl.session.CommandMode,
    ) AppError!void {
        self.output_writer = std.Io.File.stdout().writerStreaming(startup.process.io, &self.output_buffer);
        self.diagnostic_writer = std.Io.File.stderr().writerStreaming(startup.process.io, &self.diagnostic_buffer);
        self.roots[0] = cwdRoot(startup.cwd);
        var diagnostic: ecl.session.InitDiagnostic = .{};
        self.session = ecl.session.Session.initDiagnosed(
            startup.process.gpa,
            arguments,
            .{
                .io = startup.process.io,
                .output = &self.output_writer.interface,
                .diagnostics = &self.diagnostic_writer.interface,
                .ecl_path = if (startup.module_root == null) startup.process.environ_map.get("ECL_PATH") else null,
                .module_root = startup.module_root,
                .environ = startup.environ,
                .standard_input = standard_input,
                .initial_cwd = startup.cwd,
                .filesystem = .{ .roots = &self.roots },
            },
            .{ .worker_pool = startup.worker_count },
            mode,
            &diagnostic,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidHostConfig => {
                try writeFile(startup.process.io, .stderr, "ecl: ");
                try writeEscapedFile(startup.process.io, diagnostic.message());
                try writeFile(startup.process.io, .stderr, "\n");
                return error.HostConfigReported;
            },
        };
        self.session.setNativeDiagnostics(startup.process.environ_map.get("ECL_NATIVE_DIAGNOSTICS") != null);
    }

    fn deinit(self: *CliRuntime) void {
        self.session.deinit();
        self.* = undefined;
    }
};

fn testCommand(init: Startup, arguments: []const []const u8) AppError!u8 {
    var runner: []const u8 = "test.default.run";
    var trailing: []const []const u8 = &.{};
    var index: usize = 0;
    while (index < arguments.len) {
        const argument = arguments[index];
        if (std.mem.eql(u8, argument, "--")) {
            trailing = arguments[index + 1 ..];
            index = arguments.len;
            break;
        }
        if (std.mem.eql(u8, argument, "--runner")) {
            if (index + 1 >= arguments.len) return testUsage(init);
            runner = arguments[index + 1];
            index += 2;
            continue;
        }
        return testUsage(init);
    }
    if (!try validateRunner(runner)) return emitSyntheticError(
        init,
        .domain,
        "ecl test runner must be a qualified public word",
        null,
    );

    const configured = try configuredWorkers(init) orelse return 2;
    // SAFETY: init fills the buffers, the writers, and the Session before any
    // use. Only a successful init installs the teardown defer, and cli stays at
    // this address.
    var cli: CliRuntime = undefined;
    try cli.init(configured, trailing, .data, .language_tests);
    defer cli.deinit();
    const runtime = &cli.session;

    while (true) switch (try runtime.advanceLocalPreload()) {
        .pending => {},
        .complete => break,
        .invalid => |message| return emitSyntheticError(init, .io, message, null),
        .err => |failure| {
            defer runtime.release(failure);
            try printSessionError(init, runtime, failure);
            return 1;
        },
    };
    if (runtime.requestedExit()) |status| return status;

    const outcome = try runtime.runUnit("<test-runner>", runner);
    if (runtime.requestedExit()) |status| return status;
    return switch (outcome) {
        .ok => 0,
        .incomplete => |incomplete| emitSyntheticError(
            init,
            .parse,
            incomplete.message,
            .{ .source_name = "<test-runner>", .span = incomplete.span },
        ),
        .err => |failure| status: {
            defer runtime.release(failure);
            try printSessionError(init, runtime, failure);
            break :status 1;
        },
    };
}

fn cwdRoot(initial_cwd: []const u8) ecl.Filesystem.Root {
    return .{ .name = "cwd", .absolute_path = initial_cwd };
}
/// Returns an immutable view of the process environment. The entry array is
/// allocated in the process arena, and its entries refer to the strings of the
/// environment map. The Session copies the view once during init.
fn environSnapshot(init: std.process.Init) AppError![]const ecl.machine.Environ.Entry {
    const names = init.environ_map.keys();
    const values = init.environ_map.values();
    const entries = init.arena.allocator().alloc(ecl.machine.Environ.Entry, names.len) catch
        return error.OutOfMemory;
    for (names, values, entries) |name, value, *variable|
        variable.* = .{ .name = name, .value = value };
    return entries;
}
/// Returns `init` with the worker count that ECL_WORKERS requests, or with one
/// worker per CPU when ECL_WORKERS is unset. Returns null after it reports a
/// value that is not a positive base-10 integer.
fn configuredWorkers(init: Startup) AppError!?Startup {
    var configured = init;
    const raw = init.process.environ_map.get("ECL_WORKERS") orelse {
        configured.worker_count = @max(@as(usize, 1), std.Thread.getCpuCount() catch 1);
        return configured;
    };
    // This check is needed because `parseInt` alone also accepts a sign and
    // digit separators.
    const digits = std.mem.indexOfNone(u8, raw, "0123456789") == null;
    configured.worker_count = if (digits) std.fmt.parseInt(usize, raw, 10) catch 0 else 0;
    if (configured.worker_count == 0) {
        try writeFile(init.process.io, .stderr, "ecl: ECL_WORKERS must be a positive base-10 integer\n");
        return null;
    }
    return configured;
}
fn runStdin(init: Startup, arguments: []const []const u8) AppError!u8 {
    var buffer: [8192]u8 = undefined;
    var file_reader = std.Io.File.stdin().reader(init.process.io, &buffer);
    const source = file_reader.interface.allocRemaining(init.process.gpa, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return emitIoError(init, "cannot read stdin", err),
    };
    defer init.process.gpa.free(source);
    return executeSource(init, "<stdin>", source, arguments, true, .program_source);
}

fn readFormatStdin(init: Startup) AppError![]u8 {
    var buffer: [8192]u8 = undefined;
    var file_reader = std.Io.File.stdin().reader(init.process.io, &buffer);
    return file_reader.interface.allocRemaining(init.process.gpa, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Io,
    };
}

fn formatCommand(init: Startup, arguments: []const []const u8) AppError!u8 {
    const write_in_place = arguments.len > 0 and std.mem.eql(u8, arguments[0], "-w");
    if ((write_in_place and arguments.len != 2) or (!write_in_place and arguments.len != 1)) {
        try writeFile(init.process.io, .stderr, "ecl fmt: usage: ecl fmt [-w] <FILE|->\n");
        return 1;
    }
    const source_path = arguments[@intFromBool(write_in_place)];
    if (write_in_place and std.mem.eql(u8, source_path, "-")) {
        try writeFile(init.process.io, .stderr, "ecl fmt: -w requires a file path\n");
        return 1;
    }
    var permissions: std.Io.File.Permissions = .default_file;
    if (write_in_place) {
        const info = std.Io.Dir.cwd().statFile(
            init.process.io,
            source_path,
            .{ .follow_symlinks = false },
        ) catch |err| return emitIoError(init, "cannot inspect format input", err);
        if (info.kind != .file) return formatTargetNotRegular(init, source_path);
        permissions = info.permissions;
    }
    const source = if (std.mem.eql(u8, source_path, "-"))
        try readFormatStdin(init)
    else
        std.Io.Dir.cwd().readFileAlloc(init.process.io, source_path, init.process.gpa, .unlimited) catch |err|
            return emitIoError(init, "cannot read format input", err);
    defer init.process.gpa.free(source);
    const formatted = ecl.formatter.format(init.process.gpa, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => {
            try writeFile(init.process.io, .stderr, "ecl fmt: source is not valid UTF-8\n");
            return 1;
        },
        error.InvalidSource => {
            try writeFile(init.process.io, .stderr, "ecl fmt: source does not parse\n");
            return 1;
        },
    };
    defer init.process.gpa.free(formatted);
    if (write_in_place) {
        if (std.mem.eql(u8, source, formatted)) return 0;
        return writeFormattedFile(init, source_path, permissions, formatted);
    }
    try writeFile(init.process.io, .stdout, formatted);
    return 0;
}

fn formatTargetNotRegular(init: Startup, path: []const u8) AppError!u8 {
    var buffer: [512]u8 = undefined;
    const message = std.fmt.bufPrint(
        &buffer,
        "ecl fmt: -w target `{s}` is not a regular file\n",
        .{path},
    ) catch "ecl fmt: -w target is not a regular file\n";
    try writeFile(init.process.io, .stderr, message);
    return 1;
}

fn writeFormattedFile(
    init: Startup,
    path: []const u8,
    permissions: std.Io.File.Permissions,
    formatted: []const u8,
) AppError!u8 {
    const parent_path = std.fs.path.dirname(path) orelse ".";
    var parent = std.Io.Dir.cwd().openDir(
        init.process.io,
        parent_path,
        .{ .follow_symlinks = false },
    ) catch |err| return emitIoError(init, "cannot open format output directory", err);
    defer parent.close(init.process.io);
    const basename = std.fs.path.basename(path);
    var atomic = parent.createFileAtomic(init.process.io, basename, .{
        .permissions = permissions,
        .replace = true,
    }) catch |err| return emitIoError(init, "cannot create format output", err);
    defer atomic.deinit(init.process.io);

    var output_buffer: [4096]u8 = undefined;
    var writer = atomic.file.writer(init.process.io, &output_buffer);
    writer.interface.writeAll(formatted) catch |err|
        return emitIoError(init, "cannot write format output", err);
    writer.interface.flush() catch |err|
        return emitIoError(init, "cannot write format output", err);
    atomic.file.sync(init.process.io) catch |err|
        return emitIoError(init, "cannot synchronize format output", err);

    const current = parent.statFile(
        init.process.io,
        basename,
        .{ .follow_symlinks = false },
    ) catch |err| return emitIoError(init, "cannot recheck format input", err);
    if (current.kind != .file) return formatTargetNotRegular(init, path);
    atomic.replace(init.process.io) catch |err|
        return emitIoError(init, "cannot publish format output", err);
    return 0;
}
fn executeSource(
    init: Startup,
    source_name: []const u8,
    source: []const u8,
    arguments: []const []const u8,
    print_stack: bool,
    standard_input: ecl.machine.StandardInput.Availability,
) AppError!u8 {
    // SAFETY: init fills the buffers, the writers, and the Session before any
    // use. Only a successful init installs the teardown defer, and cli stays at
    // this address.
    var cli: CliRuntime = undefined;
    try cli.init(init, arguments, standard_input, .evaluate);
    defer cli.deinit();
    const session = &cli.session;
    const outcome = try session.runUnit(source_name, source);
    if (session.requestedExit()) |status| return status;
    switch (outcome) {
        .ok => {
            if (print_stack) try printStack(session);
            return 0;
        },
        .incomplete => |incomplete| return emitSyntheticError(
            init,
            .parse,
            incomplete.message,
            .{ .source_name = source_name, .span = incomplete.span },
        ),
        .err => |error_value| {
            defer session.release(error_value);
            try printSessionError(init, session, error_value);
            return 1;
        },
    }
}
fn repl(init: Startup) AppError!u8 {
    // SAFETY: init fills the buffers, the writers, and the Session before any
    // use. Only a successful init installs the teardown defer, and cli stays at
    // this address.
    var cli: CliRuntime = undefined;
    try cli.init(init, &.{}, .program_source, .evaluate);
    defer cli.deinit();
    const session = &cli.session;
    const history_path = if (init.process.environ_map.get("HOME")) |home|
        std.Io.Dir.path.join(init.process.gpa, &.{ home, ".ecl_history" }) catch
            return error.OutOfMemory
    else
        null;
    defer if (history_path) |path| init.process.gpa.free(path);
    var editor = try ecl.line_editor.Editor.init(init.process.gpa, init.process.io, history_path);
    defer editor.deinit();
    var pending = try ecl.reader.PendingSubmission.init(init.process.gpa);
    defer pending.deinit();
    while (true) {
        const result = editor.readLine(
            session.editorTerminal(),
            session.completionObserve(),
            if (pending.isEmpty()) .primary else .continuation,
            pending,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed, error.WriteFailed, error.TerminalFailure => return error.Io,
        };
        if (editor.takeHistoryWarning()) |warning|
            session.writeDiagnosticsLine(warning) catch return error.Io;
        const line_bytes = switch (result) {
            .cancelled => {
                pending.clear();
                continue;
            },
            .eof => {
                if (pending.isEmpty()) return 0;
                return emitIncompleteAtEof(init, session, pending.source());
            },
            .line => |owned| bytes: {
                var line = owned;
                defer line.deinit();
                try pending.appendLine(line.bytes());
                break :bytes pending.source();
            },
        };
        const outcome = try session.runUnit("<repl>", line_bytes);
        if (session.requestedExit()) |status| return status;
        switch (outcome) {
            .incomplete => {},
            .ok => {
                try printStack(session);
                pending.clear();
            },
            .err => |error_value| {
                defer session.release(error_value);
                try printSessionError(init, session, error_value);
                pending.clear();
            },
        }
    }
}
fn emitIncompleteAtEof(
    init: Startup,
    session: *ecl.session.Session,
    pending: []const u8,
) AppError!u8 {
    const outcome = try session.runUnit("<repl>", pending);
    return switch (outcome) {
        .incomplete => |incomplete| emitSyntheticError(
            init,
            .parse,
            incomplete.message,
            .{ .source_name = "<repl>", .span = incomplete.span },
        ),
        .ok => 0,
        .err => |error_value| status: {
            defer session.release(error_value);
            try printSessionError(init, session, error_value);
            break :status 1;
        },
    };
}
fn printStack(session: *ecl.session.Session) AppError!void {
    var display = try session.stackDisplay();
    defer display.deinit();
    if (display.bytes().len == 0) return;
    session.writeOutputLine(display.bytes()) catch return error.Io;
}
fn emitSyntheticError(
    init: Startup,
    kind: ecl.machine.ErrorKind,
    message: []const u8,
    location: ?ecl.spans.LocatedSpan,
) AppError!u8 {
    var host = ecl.heap.HostOwner.init(init.process.gpa);
    const releases = host.domain();
    defer host.cleanup().drain();
    var language_error = ecl.machine.EclErr.init(kind, message);
    defer language_error.retire(releases);
    const error_value = try ecl.machine.errorValue(
        init.process.gpa,
        releases,
        &language_error,
        .{},
        location,
    );
    defer releases.releaseValue(error_value);
    try printError(init, error_value);
    return 1;
}
fn emitIoError(
    init: Startup,
    context: []const u8,
    host_error: anyerror,
) AppError!u8 {
    var buffer: [512]u8 = undefined;
    const message = std.fmt.bufPrint(
        &buffer,
        "{s}: {s}",
        .{ context, @errorName(host_error) },
    ) catch context;
    return emitSyntheticError(init, .io, message, null);
}
fn printError(init: Startup, error_value: ecl.value.Value) AppError!void {
    const rendered = try ecl.print.toOwnedString(init.process.gpa, error_value);
    defer init.process.gpa.free(rendered);
    try writeFile(init.process.io, .stderr, rendered);
    try writeFile(init.process.io, .stderr, "\n");
}
fn printSessionError(
    init: Startup,
    session: *ecl.session.Session,
    error_value: ecl.value.Value,
) AppError!void {
    const rendered = try ecl.print.toOwnedString(init.process.gpa, error_value);
    defer init.process.gpa.free(rendered);
    session.writeDiagnosticsLine(rendered) catch return error.Io;
}
/// Writes `bytes` to standard error with terminal control bytes shown as
/// `\xNN`. Diagnostics can quote names that the host supplied, so the control
/// bytes must not reach the terminal.
fn writeEscapedFile(io: std.Io, bytes: []const u8) AppError!void {
    var buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    ecl.console.writeDisplay(&file_writer.interface, bytes) catch return error.Io;
    file_writer.interface.flush() catch return error.Io;
}
const Output = enum { stdout, stderr };
fn writeFile(io: std.Io, output: Output, bytes: []const u8) AppError!void {
    var buffer: [4096]u8 = undefined;
    var file_writer = switch (output) {
        .stdout => std.Io.File.stdout().writerStreaming(io, &buffer),
        .stderr => std.Io.File.stderr().writerStreaming(io, &buffer),
    };
    file_writer.interface.writeAll(bytes) catch return error.Io;
    file_writer.interface.flush() catch return error.Io;
}
