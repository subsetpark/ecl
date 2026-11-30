//! The Session: the persistent runtime that one host runs units in. The
//! Session keeps one operand stack across root units, and a root unit that
//! fails leaves that stack as it was before the unit ran.
const runtime_fixture = @import("tests/runtime_fixture.zig");
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const reader = @import("reader.zig");
const spans = @import("spans.zig");
const env = @import("env.zig");
const modules = @import("modules.zig");
const native_port = @import("native_port.zig");
const native_module = @import("native_module.zig");
const machine = @import("machine.zig");
const prims = @import("prims.zig");
const prelude = @import("prelude.zig");
const printer = @import("print.zig");
const intern = @import("intern.zig");
const poll = @import("poll.zig");
const reflection = @import("reflection.zig");
const scheduler_api = @import("scheduler.zig");
const console_api = @import("console.zig");
const standard_streams = @import("standard_streams.zig");
const module_search = @import("module_search.zig");
const session_options = @import("session_options");
const stdlib = @import("stdlib.zig");
const bundled_proc = @import("bundled-proc");
const filesystem_port = @import("filesystem_port.zig");
pub const Filesystem = filesystem_port;
const bundled_net = @import("bundled-net");
const http_service = @import("http_service.zig");
pub const Value = value.Value;
/// The errors of Session construction. Construction distinguishes invalid
/// host configuration from allocation failure. For example, a filesystem
/// root with an invalid name, a relative or missing directory, or an
/// unsupported target is a configuration error (`InvalidHostConfig`), which
/// the caller must report.
pub const InitError = error{ OutOfMemory, InvalidHostConfig };

/// The reason that Session construction rejected its host configuration.
/// The caller owns the storage. After construction fails with
/// `InvalidHostConfig`, the storage holds one reason of bounded length that
/// identifies the rejected input, so the caller can report it without
/// working the reason out again.
pub const InitDiagnostic = struct {
    buffer: [512]u8 = @splat(0),
    len: usize = 0,

    pub fn message(self: *const InitDiagnostic) []const u8 {
        return self.buffer[0..self.len];
    }

    fn fail(self: *InitDiagnostic, comptime format: []const u8, args: anytype) error{InvalidHostConfig} {
        var writer: std.Io.Writer = .fixed(&self.buffer);
        // If the text is truncated, the start of the reason is kept, because
        // the start identifies the rejected input.
        writer.print(format, args) catch {};
        self.len = console_api.completeUtf8Len(self.buffer[0..writer.end]);
        return error.InvalidHostConfig;
    }
};
pub const UnitOutcome = union(enum) {
    ok,
    incomplete: reader.Incomplete,
    err: Value,
};
pub const Config = union(enum) {
    default,
    cooperative,
    /// Cooperative scheduling, in which the seed chooses the order of the
    /// fibers that are ready to run.
    cooperative_explored: u64,
    worker_pool: usize,

    fn schedulerConfig(self: Config) scheduler_api.Config {
        return switch (self) {
            .default => .{ .worker_pool = default_worker_count },
            .cooperative => .cooperative,
            .cooperative_explored => |seed| .{ .cooperative_explored = seed },
            .worker_pool => |count| .{ .worker_pool = count },
        };
    }
};
pub const CommandMode = enum {
    evaluate,
    language_tests,
};

pub const default_worker_count: usize = session_options.default_worker_count;

/// Fixed inputs for HTTPS certificate verification, so that verification is
/// deterministic. `ca_file` is borrowed. The Session copies it and owns the
/// copy for the lifetime of every Fiber. The path is absolute, or relative to
/// the process working directory.
pub const TlsTrustOverride = struct {
    ca_file: []const u8,
    now: std.Io.Timestamp,
};

/// The source of wall-clock time: the host clock for ordinary execution, or a
/// fixed value for deterministic tests.
pub const WallClockPolicy = union(enum) {
    /// Reads the process's realtime clock through runtime I/O.
    host,
    /// Every read returns this Unix timestamp in milliseconds.
    fixed: i64,
    /// Every read returns this Unix timestamp in milliseconds, plus the
    /// monotonic milliseconds that have elapsed since Session construction.
    anchored: i64,
};

/// The clock configuration of one Session. The time used for TLS
/// verification and the host I/O are separate inputs, and this configuration
/// does not affect them.
pub const ClockPolicy = struct {
    /// `host` reads the process's awake clock. `manual` starts at zero and
    /// changes only through `Session.advanceManualClock`.
    monotonic: scheduler_api.ClockSource = .host,
    wall: WallClockPolicy = .host,
};

/// The host services that a Session inherits from its process. They are
/// grouped in one struct with named fields, so that adding a service, such as
/// an environment snapshot or a standard-input mode, does not add another
/// positional argument to `init` that differs from its neighbours only by
/// type.
pub const RuntimeInputs = struct {
    /// The capacity for resources that trusted native modules define. The
    /// Session validates it at creation, separately from the filesystem,
    /// process, and network limits.
    native_port_limits: native_port.Limits = .{},
    native_instances: []const native_module.Configuration = &.{},
    io: std.Io,
    output: *std.Io.Writer,
    diagnostics: *std.Io.Writer,
    tls_trust: ?TlsTrustOverride = null,
    ecl_path: ?[]const u8 = null,
    /// The project root that module search starts from. If it is null, the
    /// Session uses the nearest ancestor of `initial_cwd` that contains
    /// `ecl.pkg`, or else `initial_cwd` itself.
    module_root: ?[]const u8 = null,
    /// The environment variables, as borrowed name and value pairs. The
    /// Session stores its own copy.
    environ: []const machine.Environ.Entry,
    /// Whether the process has already used stdin as the program source.
    standard_input: machine.StandardInput.Availability = .data,
    /// The absolute startup directory, which process execution and module
    /// search use.
    initial_cwd: []const u8,
    process_limits: bundled_proc.Limits = .{},
    filesystem: filesystem_port.Config = .{},
    net_limits: bundled_net.Limits = .{},
    http_limits: http_service.Limits = .{},
    /// The clocks. The default is the real clocks. The deterministic
    /// alternatives are inputs for internal tests.
    clock: ClockPolicy = .{},
};

const CompletionBacking = struct {
    allocator: std.mem.Allocator,
    candidates: [][]const u8,
    bytes: []u8,
};

/// An owned set of rendered completion candidates. The candidate slices
/// point into this set. They remain valid until `deinit`, even after the
/// Session is destroyed.
pub const CompletionSet = enum(usize) {
    consumed = 0,
    empty = 1,
    _,

    fn fromBacking(owned: *CompletionBacking) CompletionSet {
        return @fromBackingInt(@intCast(@intFromPtr(owned)));
    }
    fn backing(self: CompletionSet) *CompletionBacking {
        std.debug.assert(self != .consumed and self != .empty);
        return @ptrFromInt(@backingInt(self));
    }
    pub fn items(self: CompletionSet) []const []const u8 {
        std.debug.assert(self != .consumed);
        return if (self == .empty) &.{} else self.backing().candidates;
    }
    pub fn deinit(self: *CompletionSet) void {
        if (self.* == .consumed) return;
        if (self.* != .empty) {
            const owned = self.backing();
            const allocator = owned.allocator;
            allocator.free(owned.bytes);
            allocator.free(owned.candidates);
            allocator.destroy(owned);
        }
        self.* = .consumed;
    }
};

const RenderedTextBacking = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
};

/// An owned, opaque rendering of text. The bytes remain valid until
/// `deinit`, even after the Session is destroyed. The allocator and the
/// release domain stay private.
pub const RenderedText = enum(usize) {
    consumed = 0,
    empty = 1,
    _,

    fn fromOwned(allocator: std.mem.Allocator, owned_bytes: []u8) error{OutOfMemory}!RenderedText {
        if (owned_bytes.len == 0) {
            allocator.free(owned_bytes);
            return .empty;
        }
        const owned = allocator.create(RenderedTextBacking) catch |err| {
            allocator.free(owned_bytes);
            return err;
        };
        owned.* = .{ .allocator = allocator, .bytes = owned_bytes };
        return @fromBackingInt(@intCast(@intFromPtr(owned)));
    }
    fn backing(self: RenderedText) *RenderedTextBacking {
        std.debug.assert(self != .consumed and self != .empty);
        return @ptrFromInt(@backingInt(self));
    }
    pub fn bytes(self: RenderedText) []const u8 {
        std.debug.assert(self != .consumed);
        return if (self == .empty) "" else self.backing().bytes;
    }
    pub fn deinit(self: *RenderedText) void {
        if (self.* == .consumed) return;
        if (self.* != .empty) {
            const owned = self.backing();
            const allocator = owned.allocator;
            allocator.free(owned.bytes);
            allocator.destroy(owned);
        }
        self.* = .consumed;
    }
};

fn renderDisplayBlocks(
    allocator: std.mem.Allocator,
    items: []const Value,
) error{OutOfMemory}!std.ArrayList(printer.DisplayBlock) {
    var blocks: std.ArrayList(printer.DisplayBlock) = .empty;
    errdefer releaseDisplayBlocks(allocator, &blocks);
    try blocks.ensureTotalCapacityPrecise(allocator, items.len);
    for (items) |item| {
        const text = try printer.toOwnedDisplayString(allocator, item);
        errdefer allocator.free(text);
        blocks.appendAssumeCapacity(try printer.measureDisplayBlock(text));
    }
    return blocks;
}

fn releaseDisplayBlocks(
    allocator: std.mem.Allocator,
    blocks: *std.ArrayList(printer.DisplayBlock),
) void {
    for (blocks.items) |block| allocator.free(block.text);
    blocks.deinit(allocator);
}

const EnvironSnapshot = @import("startup_environment.zig").Snapshot;

const SessionCore = struct {
    host_owner: *heap.HostOwner,
    environment: env.Env,
    registry: modules.Registry,
    test_authority: ?modules.TestAuthority,
    native_owner: *native_module.Owner,
    filesystem_owner: *filesystem_port.FilesystemOwner,
    http_owner: *http_service.Owner,
    stack: std.ArrayList(Value) = .empty,
    archive_owner: spans.SpanArchiveOwner,
    archive: spans.SpanArchive,
    /// The context that every root unit's fiber inherits, built once. The
    /// Session owns the copied strings and the argument list that the context
    /// refers to.
    inherited: machine.InheritedContext,
    module_search: *module_search.Search,
    local_preload: LocalPreloadState = .idle,
    environ: EnvironSnapshot,
    standard_streams: standard_streams.Devices,
    console: console_api.Console,
    scheduler: scheduler_api.Scheduler,
    root_tasks: scheduler_api.TaskScope,
    requested_exit: ?u8 = null,
    last_polls: u64 = 0,
    last_root_execution_metrics: if (machine.root_execution_metrics_enabled) machine.RootExecutionMetrics else void = if (machine.root_execution_metrics_enabled) .{} else {},

    fn allocator(self: *const SessionCore) std.mem.Allocator {
        return self.host_owner.cleanup().allocator();
    }

    fn releaseDomain(self: *const SessionCore) *heap.ReleaseDomain {
        return self.host_owner.domain();
    }
};
comptime {
    heap.requireSingleHostOwner(SessionCore);
}
const OpaqueSessionCore = opaque {};

/// The cancellation flag of every root unit, which is never set. The host
/// runs each root unit to its end, and a task is cancelled through its own
/// handle.
const root_never_cancelled: std.atomic.Value(bool) = .init(false);
const LocalPreloadState = union(enum) {
    idle,
    cursor: module_search.ProjectSourceCursor,
    complete,
};

pub const LocalPreloadProgress = union(enum) {
    pending,
    complete,
    invalid: []const u8,
    err: Value,
};

const is_test = @import("builtin").is_test;

/// The type of a test-only operation outside a test build. It is a value
/// that cannot be called, so any use of the operation fails to compile.
const TestOnlyOperation = struct {};

/// Returns `function` in a test build, and a `TestOnlyOperation` in any other
/// build.
fn testOnly(comptime function: anytype) if (is_test) @TypeOf(function) else TestOnlyOperation {
    return if (is_test) function else .{};
}

/// A movable, opaque handle to the runtime state, which is stored on the heap
/// and never moves. The authority to change the environment and the registry
/// stays behind this handle. Therefore every host call that can publish,
/// such as `runUnit`, also settles the retirement it caused: it drains the
/// release domain before it returns to the host.
pub const Session = enum(usize) {
    consumed = 0,
    _,

    fn coreState(self: *const Session) *SessionCore {
        std.debug.assert(self.* != .consumed);
        const erased: *OpaqueSessionCore = @ptrFromInt(@backingInt(self.*));
        return @ptrCast(@alignCast(erased));
    }
    /// Creates a Session. The inputs may be freed after `init` returns,
    /// because `init` copies the borrowed configuration strings and the
    /// environment entries before it succeeds. On failure, the caller keeps
    /// ownership of the inputs.
    pub fn init(
        allocator: std.mem.Allocator,
        arguments: []const []const u8,
        host: RuntimeInputs,
        config: Config,
        mode: CommandMode,
    ) InitError!Session {
        var diagnostic: InitDiagnostic = .{};
        return initDiagnosed(allocator, arguments, host, config, mode, &diagnostic);
    }

    /// Creates a Session, as `init` does, and also reports why the host
    /// configuration was rejected. The function writes `diagnostic` only when
    /// construction fails with `InvalidHostConfig`.
    pub fn initDiagnosed(
        allocator: std.mem.Allocator,
        arguments: []const []const u8,
        host: RuntimeInputs,
        config: Config,
        mode: CommandMode,
        diagnostic: *InitDiagnostic,
    ) InitError!Session {
        if (!std.fs.path.isAbsolute(host.initial_cwd) or std.mem.indexOfScalar(u8, host.initial_cwd, 0) != null)
            return diagnostic.fail("startup directory `{s}` must be an absolute path without NUL bytes", .{host.initial_cwd});
        const scheduler_config = config.schedulerConfig();
        scheduler_config.validate() catch return error.OutOfMemory;
        const host_owner = try allocator.create(heap.HostOwner);
        host_owner.* = .init(allocator);
        const release_domain = host_owner.domain();
        errdefer {
            host_owner.cleanup().drain();
            allocator.destroy(host_owner);
        }
        var environment, var building = try env.Env.initBuilding(host_owner);
        errdefer environment.deinit();
        try prims.install(&building);
        var registry = try modules.Registry.init(host_owner.cleanup(), environment.claimCells());
        errdefer registry.deinit();
        host.net_limits.validate() catch return diagnostic.fail("network limits are invalid", .{});
        const net_configuration = host.net_limits.encode();
        const native_configurations = try allocator.alloc(native_module.Configuration, host.native_instances.len + 2);
        defer allocator.free(native_configurations);
        @memcpy(native_configurations[0..host.native_instances.len], host.native_instances);
        native_configurations[host.native_instances.len] = .{
            .name = "net.core",
            .bytes = &net_configuration,
            .memory_limit = std.math.maxInt(usize),
            .port_limits = .{
                .max_live_ports = host.net_limits.max_live_listeners + host.net_limits.max_live_connections,
                .ring_capacity = @max(host.net_limits.receive_capacity, host.net_limits.send_capacity),
            },
        };
        const process_configuration = bundled_proc.Configuration.encode(allocator, host.process_limits, host.initial_cwd) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidConfig => diagnostic.fail("process limits or environment entries are invalid", .{}),
        };
        defer allocator.free(process_configuration);
        native_configurations[host.native_instances.len + 1] = .{
            .name = "proc.core",
            .bytes = process_configuration,
            .memory_limit = std.math.maxInt(usize),
            .port_limits = .{
                .max_live_ports = host.process_limits.max_live_ports,
                .ring_capacity = @max(host.process_limits.stdin_capacity, host.process_limits.stdout_capacity, host.process_limits.stderr_capacity),
            },
        };
        const native_owner = native_module.Owner.initConfigured(host_owner.cleanup(), host.native_port_limits, native_configurations) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidLimits => diagnostic.fail("native port limits are invalid", .{}),
            error.InvalidConfiguration => diagnostic.fail("native module configuration is invalid", .{}),
        };
        errdefer native_owner.closeCalls().settle().deinit();
        // A Session builds exactly one archive on its own host owner, so the
        // provenance owner is always free here. A refusal is therefore
        // reported as an allocation failure, which keeps the public Session
        // error set unchanged.
        var archive_owner = spans.SpanArchiveOwner.init(host_owner) catch |err| switch (err) {
            error.OutOfMemory, error.CodeProvenanceTaken => return error.OutOfMemory,
        };
        errdefer archive_owner.deinit();
        const archive = archive_owner.view();
        var bootstrap_cancelled: std.atomic.Value(bool) = .init(false);
        prelude.install(host_owner.cleanup(), &building, &registry, &archive_owner, &bootstrap_cancelled) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPrelude => @panic("embedded prelude is invalid"),
        };
        const owned_search = try module_search.Search.init(host_owner.cleanup(), host.io, host.initial_cwd, host.module_root, host.ecl_path);
        errdefer owned_search.deinit();
        const owned_tls_trust: ?machine.TlsTrust = if (host.tls_trust) |trust| .{
            .ca_file = try allocator.dupe(u8, trust.ca_file),
            .now = trust.now,
        } else null;
        errdefer if (owned_tls_trust) |trust| allocator.free(trust.ca_file);
        const http_owner = http_service.Owner.init(host_owner.cleanup(), host.io, owned_tls_trust, host.http_limits) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidConfig => return diagnostic.fail("HTTP limits or TLS trust configuration are invalid", .{}),
        };
        errdefer http_owner.deinit();
        var test_authority = if (mode == .language_tests)
            @as(?modules.TestAuthority, try registry.createTestAuthority())
        else
            null;
        errdefer if (test_authority) |*authority| authority.deinit();
        var snapshot = EnvironSnapshot.capture(
            allocator,
            host.environ,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidConfig => diagnostic.fail("environment entries are invalid", .{}),
        };
        errdefer snapshot.deinit();
        const startup_cwd = try allocator.dupe(u8, host.initial_cwd);
        errdefer allocator.free(startup_cwd);
        const filesystem_owner = owner: {
            const owned = try allocator.create(filesystem_port.FilesystemOwner);
            errdefer allocator.destroy(owned);
            owned.* = filesystem_port.FilesystemOwner.init(host_owner.cleanup(), host.io, host.filesystem) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidConfig => return diagnostic.fail("filesystem roots or limits are invalid", .{}),
            };
            break :owner owned;
        };
        errdefer {
            filesystem_owner.deinit();
            allocator.destroy(filesystem_owner);
        }
        var argv = heap.OwnedValue.init(
            release_domain,
            try argumentsValue(allocator, release_domain, arguments),
        );
        errdefer argv.deinit();
        const core = try allocator.create(SessionCore);
        errdefer allocator.destroy(core);
        const clock_policy = host.clock;
        const scheduler = try scheduler_api.Scheduler.init(
            host_owner.cleanup(),
            scheduler_config,
            clock_policy.monotonic,
        );
        const root_tasks = scheduler_api.TaskScope.init(scheduler.worker());
        core.* = .{
            .host_owner = host_owner,
            .environment = environment,
            .registry = registry,
            .test_authority = test_authority,
            .native_owner = native_owner,
            .filesystem_owner = filesystem_owner,
            .http_owner = http_owner,
            .archive_owner = archive_owner,
            .archive = archive,
            // SAFETY: the devices and the inherited context hold pointers to
            // fields of this core, so they are initialized on the lines after
            // the core is. Nothing reads either field before that.
            .inherited = undefined,
            .module_search = owned_search,
            .environ = snapshot,
            // SAFETY: see `inherited` above.
            .standard_streams = undefined,
            .console = console_api.Console.init(
                host.output,
                host.diagnostics,
            ),
            .scheduler = scheduler,
            .root_tasks = root_tasks,
        };
        core.standard_streams = .init(allocator, host.io, host.standard_input, &core.console);
        core.inherited = .{
            .registry = &core.registry,
            .test_observation = if (test_authority) |authority| authority.observation() else null,
            .test_execution = if (test_authority) |authority| authority.execution() else null,
            .tls_trust = owned_tls_trust,
            .module_search = owned_search,
            .phase = .{ .runtime = .{
                .native_loader = native_owner.loader(),
                .console = &core.console,
                .host_io = host.io,
                .startup_cwd = startup_cwd,
                .filesystem_access = filesystem_owner.access(),
                .http_access = http_owner.access(),
                .wall_clock = switch (clock_policy.wall) {
                    .host => .{ .host = host.io },
                    .fixed => |timestamp| .{ .fixed = timestamp },
                    .anchored => |base| .{ .anchored = base },
                },
                .environ = core.environ.view(),
                .standard_streams = &core.standard_streams,
                .arguments = argv.take(),
            } },
        };
        core.scheduler.attachRetirement();
        test_authority = null;
        return @fromBackingInt(@intCast(@intFromPtr(core)));
    }
    /// Destroys the Session. Teardown destroys every object before it
    /// destroys the owner that issued the object.
    ///
    /// 1. What the Session holds: tasks, ports, cursors, pins, and module
    ///    images hold references that are released through the release
    ///    domain. Some of them also hold pins on native instances, or
    ///    descriptors that the filesystem owner opened.
    /// 2. Who runs: only the host thread runs `deinit`. The scheduler's
    ///    workers stop during step 2 below, and after that no other thread
    ///    creates or releases a lifetime.
    /// 3. Why no lifetime outlives its issuer:
    ///    1. `closeCalls` stops new native calls.
    ///    2. Scheduler shutdown cancels and joins every task in the root task
    ///       scope, which closes every port that the scope owns, and then it
    ///       drains the release domain.
    ///    3. The stack, the arguments, the standard streams, the HTTP owner,
    ///       the registry, and the source archive are released, and the
    ///       domain is drained before the Env is destroyed.
    ///    4. The Env is destroyed, and the domain is drained again while the
    ///       native owner that issued the released pins is still alive.
    ///    5. The native owner is settled, the domain is drained, and the
    ///       native owner is destroyed.
    ///    6. The filesystem owner is destroyed after every filesystem
    ///       resource, admitted driver, and queued retirement has finished.
    ///    7. The host owner, which holds the allocator, is destroyed last.
    pub fn deinit(self: *Session) void {
        const core = self.coreState();
        const allocator = core.allocator();
        const host = core.host_owner.cleanup();
        const closing_native_owner = core.native_owner.closeCalls();
        core.scheduler.deinit(&core.root_tasks);
        for (core.stack.items) |item| core.releaseDomain().releaseValue(item);
        core.stack.deinit(core.allocator());
        const services = core.inherited.runtime();
        core.releaseDomain().releaseValue(services.arguments);
        core.standard_streams.deinit(core.releaseDomain());
        core.http_owner.deinit();
        if (core.inherited.tls_trust) |trust| core.allocator().free(trust.ca_file);
        if (core.test_authority) |*authority| authority.deinit();
        core.registry.deinit();
        core.archive_owner.deinit();
        // Registry teardown retires images as deferred work. The release
        // domain is drained before the Env is destroyed, so that no deferred
        // image release runs after what the Env owns is freed.
        host.drain();
        core.environment.deinit();
        // The retirement of the environment and the registry holds pins on
        // native module instances. The release domain is drained while the
        // native owner that issued the pins is still alive. Then the native
        // owner, which only the host can use, destroys its descriptors and
        // closes its shared libraries, and the last drain releases their ECL
        // values.
        host.drain();
        core.allocator().free(services.startup_cwd);
        core.module_search.deinit();
        core.environ.deinit();
        const settled_native_owner = closing_native_owner.settle();
        host.drain();
        settled_native_owner.deinit();
        // The filesystem owner is destroyed after every resource, every
        // admitted driver, and every queued retirement, including the
        // reservations that escaped descendant tasks inherited.
        core.filesystem_owner.deinit();
        core.allocator().destroy(core.filesystem_owner);
        allocator.destroy(core.host_owner);
        allocator.destroy(core);
        self.* = .consumed;
    }
    pub fn runUnit(
        self: *Session,
        source_name: []const u8,
        source: []const u8,
    ) error{OutOfMemory}!UnitOutcome {
        const core = self.coreState();
        defer core.scheduler.settleRootRetirement();
        var transaction = try RootTransaction.begin(core);
        defer transaction.finish();
        const fiber = &transaction.fiber;
        try machine.initializeSource(fiber, source_name, source);
        core.scheduler.runInitializedRoot(fiber) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Ecl => return .{ .err = fiber.takeError().? },
        };
        transaction.commit();
        if (fiber.takeSourceIncomplete()) |incomplete|
            return .{ .incomplete = incomplete };
        return .ok;
    }

    /// A root unit that runs on the Session's persistent stack. A root unit is
    /// the only kind of unit whose restored stack a program can read
    /// afterward.
    ///
    /// 1. `begin` saves a checkpoint of the Session stack and moves the stack
    ///    into a root fiber.
    /// 2. `finish` restores the checkpoint, unless the unit committed, and
    ///    then moves the fiber's stack back to the Session.
    ///
    /// Every way out of a root unit passes through `finish`, so no failure
    /// path can skip the restore.
    const RootTransaction = struct {
        core: *SessionCore,
        checkpoint: heap.OwnedValueBuffer,
        fiber: machine.Fiber,
        committed: bool = false,

        fn begin(core: *SessionCore) error{OutOfMemory}!RootTransaction {
            var checkpoint = try heap.OwnedValueBuffer.init(core.releaseDomain(), core.stack.items.len);
            for (core.stack.items) |item| checkpoint.appendBorrowed(item);
            const fiber = initRootFiber(core);
            core.stack = .empty;
            return .{ .core = core, .checkpoint = checkpoint, .fiber = fiber };
        }

        fn commit(self: *RootTransaction) void {
            self.committed = true;
        }

        fn finish(self: *RootTransaction) void {
            if (!self.committed)
                self.fiber.restoreStackBorrowedAssumeCapacity(self.checkpoint.values());
            finishRootFiber(self.core, &self.fiber);
            self.checkpoint.deinit();
        }
    };

    fn initRootFiber(core: *SessionCore) machine.Fiber {
        const fiber = machine.Fiber.init(
            core.allocator(),
            core.releaseDomain(),
            core.stack,
            &core.environment,
            &core.archive,
            core.inherited,
            &root_never_cancelled,
            .{ .root = .{ .scheduler = core.scheduler.worker(), .scope = &core.root_tasks } },
            .{ .root = core.environment.sessionRootId() },
        );
        return fiber;
    }

    fn finishRootFiber(core: *SessionCore, fiber: *machine.Fiber) void {
        core.stack = fiber.takeStack();
        core.last_polls = fiber.polls;
        if (comptime machine.root_execution_metrics_enabled)
            core.last_root_execution_metrics = fiber.root_execution_metrics;
        core.requested_exit = fiber.exitStatus();
        fiber.deinit();
    }

    /// Loads the module `name` through the ordinary loader, without calling
    /// any of its words. The caller must already have validated `name`. A
    /// failure is returned as an error value, so that the CLI can report the
    /// same diagnostic that an ordinary qualified lookup would report.
    fn loadModule(
        self: *Session,
        name: intern.ModuleName,
    ) error{OutOfMemory}!UnitOutcome {
        const core = self.coreState();
        var acquisition = core.registry.acquireCursor(name);
        defer acquisition.deinit();
        if (poll.drive(?modules.Generation, &acquisition, .{}) != null) return .ok;
        return self.loadTarget(.{ .module = name });
    }

    const LoadTarget = union(enum) { module: intern.ModuleName, source: *const module_search.Source };

    fn loadTarget(self: *Session, target: LoadTarget) error{OutOfMemory}!UnitOutcome {
        const core = self.coreState();
        var root = heap.OwnedValue.init(
            core.releaseDomain(),
            try list.fromValuesGeneric(core.allocator(), &.{}),
        );
        defer root.deinit();
        // Loading publishes registrations and must leave the Session stack as
        // it was, so this unit never commits.
        var transaction = try RootTransaction.begin(core);
        defer transaction.finish();
        const fiber = &transaction.fiber;
        machine.initialize(fiber, root.borrow().list);
        const started = switch (target) {
            .module => |name| fiber.loadModuleOnly(name),
            .source => |source| fiber.loadSourceOnly(source),
        };
        started catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Ecl => return .{ .err = fiber.takeError().? },
        };
        core.scheduler.runInitializedRoot(fiber) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Ecl => return .{ .err = fiber.takeError().? },
        };
        return .ok;
    }

    /// Advances the loading of the project root's source files. Each call
    /// inspects at most one file and loads at most one source file. If no
    /// lookup has scanned the search path yet, the first call scans it. The
    /// cursor stays inside SessionCore, so a host cannot keep a borrowed
    /// pointer into the catalog after the Session is destroyed.
    pub fn advanceLocalPreload(self: *Session) error{OutOfMemory}!LocalPreloadProgress {
        const core = self.coreState();
        if (core.local_preload == .idle) {
            const catalog = core.module_search.current() orelse scanned: {
                var scan = core.module_search.scan();
                defer scan.deinit();
                const built = while (true) switch (try scan.advance()) {
                    .pending => {},
                    .complete => |done| break done,
                };
                break :scanned core.module_search.publish(built);
            };
            if (catalog.failure) |reason| {
                core.local_preload = .complete;
                return .{ .invalid = reason };
            }
            core.local_preload = .{ .cursor = catalog.projectSources() };
        }
        return switch (core.local_preload) {
            .idle => unreachable,
            .complete => .complete,
            .cursor => |*cursor| switch (cursor.advance()) {
                .pending => .pending,
                .complete => result: {
                    core.local_preload = .complete;
                    break :result .complete;
                },
                .item => |source| switch (try self.loadTarget(.{ .source = source })) {
                    .ok => .pending,
                    .err => |failure| .{ .err = failure },
                    .incomplete => .{ .invalid = "project source loader returned incomplete source" },
                },
            },
        };
    }

    /// Loads a module for completion, and returns whether the module is
    /// available. Completion deliberately ignores loader failures. However,
    /// it uses the same module-load path as other callers, so that the error
    /// value has one ownership contract.
    fn loadModuleForObservation(
        self: *Session,
        namespace: []const u8,
    ) error{OutOfMemory}!bool {
        const name = intern.internModuleName(namespace) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidName => return false,
        };
        return switch (try self.loadModule(name)) {
            .ok => true,
            .incomplete => false,
            .err => |failure| result: {
                self.release(failure);
                break :result false;
            },
        };
    }
    pub fn stackDisplay(self: *const Session) error{OutOfMemory}!RenderedText {
        const core = self.coreState();
        const allocator = core.allocator();
        var blocks = try renderDisplayBlocks(allocator, core.stack.items);
        defer releaseDisplayBlocks(allocator, &blocks);
        return .fromOwned(allocator, try printer.toOwnedStackDisplayString(allocator, blocks.items));
    }
    fn renderValueForTest(self: *const Session, item: Value) error{OutOfMemory}!RenderedText {
        const allocator = self.coreState().allocator();
        return .fromOwned(allocator, try printer.toOwnedString(allocator, item));
    }
    /// Returns the completion candidates for `prefix`. It runs one blocking
    /// turn without giving the caller access to the environment, the
    /// registry, or the release domain. The result holds no lease, so it can
    /// outlive this Session.
    pub fn completionCandidates(
        self: *Session,
        prefix: []const u8,
    ) error{OutOfMemory}!CompletionSet {
        const dot = lastDot(prefix);
        if (dot) |separator| {
            if (separator == 0) return .empty;
            if (!try self.loadModuleForObservation(prefix[0..separator])) return .empty;
        }
        const core = self.coreState();
        defer core.scheduler.settleRootRetirement();
        var found = poll.ChunkList(u32).init(core.allocator());
        defer found.retire(core.releaseDomain());

        if (dot) |separator| {
            const namespace_bytes = prefix[0..separator];
            const word_prefix = prefix[separator + 1 ..];
            // `loadModuleForObservation` has already loaded the module
            // through the ordinary loader. Therefore completion reads the
            // module's current generation, however the module was supplied and
            // whatever ran before.
            if (lookupInterned(namespace_bytes)) |namespace_id| {
                if (intern.moduleName(namespace_id) catch null) |module_name| {
                    var acquisition = core.registry.acquireCursor(module_name);
                    defer acquisition.deinit();
                    if (poll.drive(?modules.Generation, &acquisition, .{})) |generation| {
                        var names = generation.publicNameCursor();
                        while (true) switch (names.advance()) {
                            .pending => {},
                            .complete => break,
                            .item => |name| if (std.mem.startsWith(
                                u8,
                                intern.get(name),
                                word_prefix,
                            )) try found.append(name),
                        };
                        return materializeCompletion(core.allocator(), &found, namespace_bytes);
                    }
                }
            }
            return .empty;
        }

        var visible = reflection.VisibleNameCursor.init(
            .{ .session = core.registry.view() },
            &core.environment,
        );
        defer visible.deinit();
        while (true) switch (visible.advance()) {
            .pending => {},
            .complete => break,
            .item => |name| if (std.mem.startsWith(u8, intern.get(name), prefix))
                try found.append(name),
        };
        // An embedded module is loaded the first time a program refers to
        // it, so its name is a valid completion before anything has loaded
        // it. The registry contains only the modules already published.
        // Therefore the embedded names are added here; otherwise a
        // standard-library module would appear in completion only after the
        // user had typed its full name once.
        const embedded = stdlib.names();
        var embedded_ids: [embedded.len]?u32 = @splat(null);
        for (embedded, &embedded_ids) |name, *maybe_id| {
            if (!std.mem.startsWith(u8, name, prefix)) continue;
            maybe_id.* = intern.intern(name) catch null;
        }
        var namespaces = core.registry.namespaceCursor();
        defer namespaces.deinit();
        while (true) switch (namespaces.advance()) {
            .pending => {},
            .complete => break,
            .item => |name| {
                const id = name;
                // A standard-library name that is already registered is
                // listed once, from the registry.
                for (&embedded_ids) |*maybe_id| {
                    if (maybe_id.* == id) maybe_id.* = null;
                }
                if (std.mem.startsWith(u8, intern.get(id), prefix)) try found.append(id);
            },
        };
        for (embedded_ids) |maybe_id| if (maybe_id) |id| try found.append(id);
        return materializeCompletion(core.allocator(), &found, null);
    }
    /// Returns the terminal capability for the REPL editor. The editor never
    /// receives the Session, the console, a writer, or a byte slice that it
    /// could turn into a control sequence. It can perform only the
    /// operations on `EditorTerminal` and `CompletionObserve`.
    ///
    /// Both capabilities hold the address of the core, which is stored on the
    /// heap and never moves, instead of the address of this handle, which
    /// can move. A capability that held the handle's address would become
    /// invalid as soon as the Session value was moved.
    pub fn editorTerminal(self: *const Session) EditorTerminal {
        return @fromBackingInt(@intCast(@backingInt(self.*)));
    }
    pub fn completionObserve(self: *const Session) CompletionObserve {
        return @fromBackingInt(@intCast(@backingInt(self.*)));
    }
    /// Releases a value that this Session returned, into the Session's
    /// release domain. The caller must not use the value afterward. The
    /// scheduler performs any traversal that the release needs.
    pub fn release(self: *Session, item: Value) void {
        self.coreState().releaseDomain().releaseValue(item);
    }
    fn stackItemsForTest(self: *const Session) []const Value {
        return self.coreState().stack.items;
    }
    fn pushBorrowedForTest(self: *Session, item: Value) error{OutOfMemory}!void {
        const core = self.coreState();
        heap.retainValue(item);
        core.stack.append(core.allocator(), item) catch |err| {
            core.releaseDomain().releaseValue(item);
            return err;
        };
    }
    fn pushOwnedForTest(self: *Session, item: Value) error{OutOfMemory}!void {
        const core = self.coreState();
        core.stack.append(core.allocator(), item) catch |err| {
            core.releaseDomain().releaseValue(item);
            return err;
        };
    }
    fn setIdiomModeForTest(self: *Session, mode: machine.IdiomMode) void {
        self.coreState().inherited.idiom_mode = mode;
    }
    pub fn setNativeDiagnostics(self: *Session, enabled: bool) void {
        self.coreState().inherited.native_diagnostics = enabled;
    }
    pub fn requestedExit(self: *const Session) ?u8 {
        return self.coreState().requested_exit;
    }
    pub fn lastPolls(self: *const Session) u64 {
        return self.coreState().last_polls;
    }
    pub fn writeOutputLine(self: *Session, bytes: []const u8) error{WriteFailed}!void {
        return self.coreState().console.writeOutput(bytes, true);
    }
    pub fn writeDiagnosticsLine(self: *Session, bytes: []const u8) error{WriteFailed}!void {
        return self.coreState().console.writeDiagnostics(bytes, true);
    }
    fn schedulerTimerEntryCountForTest(self: *Session) usize {
        return self.coreState().scheduler.timerEntryCount();
    }
    /// Advances a `manual` monotonic clock by whole milliseconds. Pending
    /// sleeps and deadlines whose time has been reached become ready through
    /// the ordinary timer path. The call returns after the clock has changed,
    /// not after the woken tasks run, so a test checks for delivery with
    /// `task.await`. Returns `HostClock` if the clock is a host clock.
    /// Returns `Overflow`, and leaves the clock unchanged, if the sum would
    /// be outside the clock's range.
    fn advanceManualClockForTest(
        self: *Session,
        milliseconds: u64,
    ) error{ HostClock, Overflow }!void {
        return self.coreState().scheduler.advanceManualClock(milliseconds);
    }

    // Test-only controls and inspection functions. Each one exists in a test
    // build and is a compile error in any other build, so the application
    // cannot inject values into a running Session or control it from
    // outside.
    pub const renderValue = testOnly(renderValueForTest);
    pub const stackItems = testOnly(stackItemsForTest);
    pub const pushBorrowed = testOnly(pushBorrowedForTest);
    pub const pushOwned = testOnly(pushOwnedForTest);
    pub const setIdiomMode = testOnly(setIdiomModeForTest);
    pub const schedulerTimerEntryCount = testOnly(schedulerTimerEntryCountForTest);
    pub const advanceManualClock = testOnly(advanceManualClockForTest);
};

/// Functions that read execution counters. They exist only in a separately
/// compiled build that counts these metrics. The ordinary runtime and test
/// builds receive an empty namespace, so they cannot inspect the Session's
/// representation.
pub const RootExecutionObservation = if (machine.root_execution_metrics_enabled) struct {
    pub fn last(runtime: *const Session) machine.RootExecutionMetrics {
        return runtime.coreState().last_root_execution_metrics;
    }
} else struct {};

/// The line editor's access to the terminal: prompts, terminal actions such
/// as a bell, candidate lists, and, only where the row width can be measured,
/// redrawing a single row. The type has no operation that writes program
/// output or that accepts control bytes from the caller. Therefore the type
/// enforces that restriction, and no one has to remember it as a rule.
///
/// The value is the address of the core, which is stored on the heap and
/// never moves. For this reason the capability remains valid after the
/// Session handle that created it is moved.
pub const EditorTerminal = enum(usize) {
    _,

    fn owner(self: EditorTerminal) Session {
        return @fromBackingInt(@intCast(@backingInt(self)));
    }
    /// Returns the row capability, or null if the row width cannot be
    /// measured. Single-row editing needs a measured row width. If this
    /// returns null, the caller must use the canonical reader, because no
    /// width is ever assumed for it.
    pub fn row(self: EditorTerminal) ?RowTerminal {
        return switch (console_api.geometry()) {
            .known => |columns| .{ .terminal = self, .columns = columns },
            .unavailable => null,
        };
    }
    pub fn writePrompt(self: EditorTerminal, prompt: console_api.Prompt) error{WriteFailed}!void {
        var session = self.owner();
        return session.coreState().console.writePrompt(prompt);
    }
    pub fn signal(self: EditorTerminal, action: console_api.TerminalAction) error{WriteFailed}!void {
        var session = self.owner();
        return session.coreState().console.signal(action);
    }
    pub fn writeCandidates(
        self: EditorTerminal,
        candidates: []const []const u8,
    ) error{WriteFailed}!void {
        var session = self.owner();
        return session.coreState().console.writeCandidates(candidates);
    }
};

/// The capability to redraw a row. Code can obtain it only from a measured
/// row width.
pub const RowTerminal = struct {
    terminal: EditorTerminal,
    columns: console_api.Columns,

    pub fn redraw(
        self: RowTerminal,
        prompt: console_api.Prompt,
        view: console_api.DisplayView,
    ) error{WriteFailed}!void {
        var session = self.terminal.owner();
        return session.coreState().console.redraw(self.columns, prompt, view);
    }
};

/// The capability to list names for completion. It can render matching names
/// and nothing else. It gives no access to the environment, the registry,
/// the intern table, or the release domain.
pub const CompletionObserve = enum(usize) {
    _,

    pub fn candidates(
        self: CompletionObserve,
        prefix: []const u8,
    ) error{OutOfMemory}!CompletionSet {
        var session: Session = @fromBackingInt(@intCast(@backingInt(self)));
        return session.completionCandidates(prefix);
    }
};

const SessionAuthorityPosition = enum { parameter, result };

fn sessionTypeExposesAuthority(
    comptime T: type,
    comptime depth: u8,
    comptime position: SessionAuthorityPosition,
) bool {
    if (T == env.Definition or T == modules.Generation) return true;
    if (position == .result and
        (T == std.mem.Allocator or
            T == std.Io or
            T == std.Io.Writer or
            T == SessionCore or
            T == OpaqueSessionCore or
            T == heap.HostOwner or
            T == heap.ReleaseDomain or
            T == env.Env or
            T == modules.Registry or
            T == machine.Fiber or
            T == scheduler_api.Scheduler or
            T == console_api.Console))
        return true;
    if (depth == 0) return false;
    return switch (@typeInfo(T)) {
        .optional => |optional| sessionTypeExposesAuthority(optional.child, depth - 1, position),
        .pointer => |pointer| sessionTypeExposesAuthority(pointer.child, depth - 1, position),
        .array => |array| sessionTypeExposesAuthority(array.child, depth - 1, position),
        .vector => |vector| sessionTypeExposesAuthority(vector.child, depth - 1, position),
        .error_union => |error_union| sessionTypeExposesAuthority(error_union.payload, depth - 1, position),
        .@"struct" => |structure| exposed: {
            inline for (structure.field_types) |field_type|
                if (sessionTypeExposesAuthority(field_type, depth - 1, position)) break :exposed true;
            break :exposed false;
        },
        .@"union" => |union_info| exposed: {
            inline for (union_info.field_types) |field_type|
                if (sessionTypeExposesAuthority(field_type, depth - 1, position)) break :exposed true;
            break :exposed false;
        },
        else => false,
    };
}

comptime {
    @setEvalBranchQuota(4_000);
    for (@typeInfo(Session).@"enum".decl_names) |declaration_name| {
        const declaration_info = @typeInfo(@TypeOf(@field(Session, declaration_name)));
        if (declaration_info != .@"fn") continue;
        const function = declaration_info.@"fn";
        for (function.param_types) |maybe_parameter_type| {
            const parameter_type = maybe_parameter_type orelse continue;
            if (sessionTypeExposesAuthority(parameter_type, 8, .parameter))
                @compileError("public Session parameter exposes owner authority: " ++ declaration_name);
        }
        const return_type = function.return_type orelse continue;
        if (sessionTypeExposesAuthority(return_type, 8, .result))
            @compileError("public Session return exposes owner authority: " ++ declaration_name);
    }
}

fn lastDot(bytes: []const u8) ?usize {
    var cursor = intern.lastDotCursor(bytes);
    return poll.drive(?usize, &cursor, .{});
}

fn lookupInterned(bytes: []const u8) ?u32 {
    var cursor = intern.lookupCursor(bytes);
    return poll.drive(?u32, &cursor, .{});
}

fn materializeCompletion(
    allocator: std.mem.Allocator,
    found: *poll.ChunkList(u32),
    qualifier: ?[]const u8,
) error{OutOfMemory}!CompletionSet {
    if (found.count == 0) return .empty;
    var cursor = try reflection.SortedUniqueNameCursor.init(allocator, found);
    defer cursor.deinit();
    var work = poll.unbounded();
    var sorted = try poll.driveFallible(
        reflection.SortedUniqueNames,
        &cursor,
        .{&work},
    );
    defer sorted.deinit(allocator);
    const names = sorted.items();

    var byte_count: usize = 0;
    for (names) |name| {
        byte_count = std.math.add(usize, byte_count, intern.get(name).len) catch
            return error.OutOfMemory;
        if (qualifier) |namespace| {
            byte_count = std.math.add(usize, byte_count, namespace.len + 1) catch
                return error.OutOfMemory;
        }
    }
    const backing = try allocator.create(CompletionBacking);
    errdefer allocator.destroy(backing);
    const candidates = try allocator.alloc([]const u8, names.len);
    errdefer allocator.free(candidates);
    const bytes = try allocator.alloc(u8, byte_count);
    errdefer allocator.free(bytes);
    var written: usize = 0;
    for (names, 0..) |name, candidate_index| {
        const start = written;
        if (qualifier) |namespace| {
            @memcpy(bytes[written..][0..namespace.len], namespace);
            written += namespace.len;
            bytes[written] = '.';
            written += 1;
        }
        const atom = intern.get(name);
        @memcpy(bytes[written..][0..atom.len], atom);
        written += atom.len;
        candidates[candidate_index] = bytes[start..written];
    }
    backing.* = .{ .allocator = allocator, .candidates = candidates, .bytes = bytes };
    return .fromBacking(backing);
}

fn argumentsValue(
    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    arguments: []const []const u8,
) error{OutOfMemory}!Value {
    const items = try allocator.alloc(Value, arguments.len);
    defer allocator.free(items);
    var initialized: usize = 0;
    defer for (items[0..initialized]) |item| releases.releaseValue(item);
    for (arguments) |argument| {
        items[initialized] = try machine.stringValue(allocator, releases, argument);
        initialized += 1;
    }
    return list.fromValuesGeneric(allocator, items);
}

/// Returns the text of the symbol that a failure dictionary stores under
/// `name`.
fn dictSymbol(
    allocator: std.mem.Allocator,
    dictionary: Value,
    name: []const u8,
) ![]const u8 {
    const dict = @import("dict.zig");
    const key = try intern.intern(name);
    const found = (try dict.testing.symbolField(allocator, dictionary, key)).?;
    return intern.get(found.symbol.name);
}

test "invocation effects: completion owns immediate deferred nested and failing calls" {
    const Probe = struct {
        const completion = @import("driver_completion.zig");
        const YieldingDriver = struct {
            pub const ownership: heap.DriverOwnership = .bounded_retirement;
            retirement: heap.ReleaseDomain.Retirement = .{},
            terminal: completion.Completion = .{},
            first: bool = true,

            /// The driver checks for cancellation itself while its operation
            /// runs, because its cleanup must finish even after cancellation.
            pub const cancellation: machine.DriverCancellation = .own;

            pub fn advance(fiber: *machine.Fiber, self: *@This()) machine.MachineError!machine.WorkProgress {
                return self.terminal.advance(fiber, self);
            }
            pub fn advanceOperation(self: *@This(), fiber: *machine.Fiber) machine.MachineError!completion.Progress {
                if (self.first) {
                    self.first = false;
                    _ = fiber.workBudget().take(fiber.remainingKernelBudget() -| 8);
                    return .yielded;
                }
                if (fiber.remainingKernelBudget() < machine.kernel_poll_quantum / 2)
                    return fiber.fail(.user, "host yield retained its worker turn");
                return .{ .output = .{ .int = 11 } };
            }
            pub fn advanceCleanup(_: *@This(), _: *heap.ReleaseDomain, _: std.mem.Allocator) bool {
                return true;
            }
            pub fn advanceRetirement(releases: *heap.ReleaseDomain, allocator: std.mem.Allocator, self: *@This()) bool {
                if (!self.terminal.retire(self, releases, allocator)) return false;
                allocator.destroy(self);
                return true;
            }
        };
        fn runOk(runtime: *Session, source: []const u8) !void {
            switch (try runtime.runUnit("invocation.ecl", source)) {
                .ok => {},
                .incomplete => return error.UnexpectedIncomplete,
                .err => |failure_value| {
                    defer runtime.release(failure_value);
                    var rendered = try runtime.renderValue(failure_value);
                    defer rendered.deinit();
                    std.log.err("unexpected invocation failure: {s}", .{rendered.bytes()});
                    return error.UnexpectedLanguageError;
                },
            }
        }
        const Driver = struct {
            pub const ownership: heap.DriverOwnership = .fields;
            mode: enum { output, empty, failure, chain, forever, exhausted_output, exhausted_empty, exhausted_chain },
            remaining: u8 = 2,

            pub fn advance(fiber: *machine.Fiber, self: *@This()) machine.MachineError!machine.WorkProgress {
                if (fiber.workBudget().exhausted()) return fiber.fail(.user, "driver ran on an exhausted turn");
                if (self.remaining != 0) {
                    self.remaining -= 1;
                    return .{ .yielded = .wait };
                }
                return switch (self.mode) {
                    .exhausted_output => blk: {
                        _ = fiber.workBudget().take(machine.kernel_poll_quantum);
                        break :blk .{ .output = .{ .int = 11 } };
                    },
                    .exhausted_empty => blk: {
                        _ = fiber.workBudget().take(machine.kernel_poll_quantum);
                        break :blk .completed;
                    },
                    .exhausted_chain => blk: {
                        _ = fiber.workBudget().take(machine.kernel_poll_quantum);
                        fiber.retireDriver(self);
                        try fiber.startDriver(Driver{ .mode = .output, .remaining = 0 });
                        break :blk .detached;
                    },
                    .output => .{ .output = .{ .int = 11 } },
                    .empty => .completed,
                    .failure => fiber.fail(.user, "deferred failure"),
                    .forever => .{ .yielded = .wait },
                    .chain => blk: {
                        fiber.retireDriver(self);
                        try fiber.startDriver(Driver{ .mode = .output });
                        break :blk .detached;
                    },
                };
            }
        };
        fn immediate(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.pushOwned(.{ .int = 11 });
        }
        fn hostYield(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.startDriver(YieldingDriver{});
        }
        fn empty(_: *machine.Fiber) machine.MachineError!void {}
        fn deferred(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.startDriver(Driver{ .mode = .output });
        }
        fn wrong(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.startDriver(Driver{ .mode = .empty });
        }
        fn failure(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.startDriver(Driver{ .mode = .failure });
        }
        fn chain(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.startDriver(Driver{ .mode = .chain });
        }
        fn forever(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.startDriver(Driver{ .mode = .forever });
        }
        fn exhaustedOutput(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.startDriver(Driver{ .mode = .exhausted_output, .remaining = 0 });
        }
        fn exhaustedEmpty(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.startDriver(Driver{ .mode = .exhausted_empty, .remaining = 0 });
        }
        fn exhaustedChain(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.startDriver(Driver{ .mode = .exhausted_chain, .remaining = 0 });
        }
        fn freshTurn(fiber: *machine.Fiber) machine.MachineError!void {
            if (fiber.remainingKernelBudget() < 128) return fiber.fail(.user, "successor ran without a fresh allowance");
            try fiber.pushOwned(.{ .int = 1 });
        }
        fn shortTurn(fiber: *machine.Fiber) machine.MachineError!void {
            _ = fiber.workBudget().take(fiber.remainingKernelBudget() -| 100);
        }
        fn nested(fiber: *machine.Fiber) machine.MachineError!void {
            var body = try fiber.popQuotation();
            try fiber.callOwned(body.take().list);
        }
        fn reflect(fiber: *machine.Fiber) machine.MachineError!void {
            try fiber.executeWord(.{ .name = try intern.intern("see") });
        }
    };
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{
        .io = std.testing.io,
        .output = &output.writer,
        .diagnostics = &output.writer,
    }), .cooperative, .evaluate);
    defer runtime.deinit();
    // The module is published through the same candidate and registration
    // path as in production. Only the setup uses the registry directly. The
    // assertions check only the public Session output.
    const registry = &runtime.coreState().registry;
    var candidate = try modules.Registry.BuiltinCandidateCursor.init(registry, try runtime.coreState().environment.moduleRoot(try intern.internModuleName("probe")), .ordinary, .{ .doc = "Scheduler probe words.", .words = &.{
        .{ .name = "immediate", .primitive = Probe.immediate, .effect = "-- n", .doc = "Return one number." },
        .{ .name = "host-yield", .primitive = Probe.hostYield, .effect = "-- n", .doc = "Yield without parking before returning a number." },
        .{ .name = "empty", .primitive = Probe.empty, .effect = "-- n", .doc = "Violate the output contract immediately." },
        .{ .name = "deferred", .primitive = Probe.deferred, .effect = "-- n", .doc = "Return one number after yielding." },
        .{ .name = "wrong", .primitive = Probe.wrong, .effect = "-- n", .doc = "Violate the output contract after yielding." },
        .{ .name = "failure", .primitive = Probe.failure, .effect = "-- n", .doc = "Fail after yielding." },
        .{ .name = "chain", .primitive = Probe.chain, .effect = "-- n", .doc = "Transfer work to another driver." },
        .{ .name = "forever", .primitive = Probe.forever, .effect = "-- n", .doc = "Wait for cancellation." },
        .{ .name = "exhausted-output", .primitive = Probe.exhaustedOutput, .doc = "Deliver output on the last unit of work." },
        .{ .name = "exhausted-empty", .primitive = Probe.exhaustedEmpty, .doc = "Complete on the last unit of work." },
        .{ .name = "exhausted-chain", .primitive = Probe.exhaustedChain, .doc = "Install a successor on the last unit of work." },
        .{ .name = "fresh-turn", .primitive = Probe.freshTurn, .doc = "Check that evaluation has a work allowance." },
        .{ .name = "short-turn", .primitive = Probe.shortTurn, .doc = "Leave a small shared allowance for the next operation." },
        .{ .name = "nested", .primitive = Probe.nested, .effect = "quotation -- n", .doc = "Invoke a quotation." },
        .{ .name = "reflect", .primitive = Probe.reflect, .effect = "symbol --", .doc = "Reflect a word, loading its module if necessary." },
    } });
    defer candidate.deinit();
    var image = while (true) switch (try candidate.advance()) {
        .pending => {},
        .complete => |owned| break owned,
    };
    defer image.deinit();
    var sealed = try image.sealLiteralGroup();
    defer sealed.deinit();
    try modules.testing.register(registry, &sealed);

    try Probe.runOk(&runtime, "`task.pending probe.reflect 99");
    try std.testing.expectEqual(@as(i64, 99), runtime.stackItems()[0].int);
    try Probe.runOk(&runtime, "pop");

    for ([_][]const u8{
        "probe.exhausted-output probe.fresh-turn swap pop",
        "probe.exhausted-empty probe.fresh-turn",
        "probe.exhausted-chain probe.fresh-turn swap pop",
        "10000 range probe.short-turn flip probe.fresh-turn swap pop",
    }) |source| {
        try Probe.runOk(&runtime, source);
        try std.testing.expectEqual(@as(i64, 1), runtime.stackItems()[0].int);
        try Probe.runOk(&runtime, "pop");
    }

    for ([_][]const u8{ "probe.immediate", "probe.deferred", "probe.chain", "probe.host-yield", "(probe.deferred) probe.nested" }) |call| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "{s} 88 +", .{call});
        defer std.testing.allocator.free(source);
        try Probe.runOk(&runtime, source);
        var display = try runtime.stackDisplay();
        defer display.deinit();
        try std.testing.expectEqualStrings("99", display.bytes());
        try Probe.runOk(&runtime, "pop");
    }
    for ([_]struct { source: []const u8, kind: []const u8, word: []const u8 }{
        .{ .source = "probe.empty 99", .kind = "contract", .word = "probe.empty" },
        .{ .source = "probe.wrong 99", .kind = "contract", .word = "probe.wrong" },
        .{ .source = "probe.failure 99", .kind = "user", .word = "probe.failure" },
        .{ .source = "(11 12) probe.nested pop", .kind = "contract", .word = "probe.nested" },
        .{ .source = "(probe.wrong) probe.nested", .kind = "contract", .word = "probe.wrong" },
    }) |case| {
        const failure = (try runtime.runUnit("invocation.ecl", case.source)).err;
        defer runtime.release(failure);
        try std.testing.expectEqualStrings(case.kind, try dictSymbol(std.testing.allocator, failure, "kind"));
        try std.testing.expectEqualStrings(case.word, try dictSymbol(std.testing.allocator, failure, "word"));
        var rendered = try runtime.renderValue(failure);
        defer rendered.deinit();
        try std.testing.expect(std.mem.indexOf(u8, rendered.bytes(), "\"invocation.ecl\"") != null);
        try std.testing.expectEqual(@as(usize, 0), runtime.stackItems().len);
    }
    try Probe.runOk(&runtime, "(probe.forever) @spawn dup 0 task.await-for pop dup task.cancel task.await");
    var cancelled = try runtime.stackDisplay();
    defer cancelled.deinit();
    try std.testing.expect(std.mem.indexOf(u8, cancelled.bytes(), "kind cancelled") != null);
}
test "port writes share the remaining turn allowance with boxed byte encoding" {
    const Counts = struct {
        written: usize = 0,
        calls: usize = 0,
        finished: bool = false,
    };
    const Probe = struct {
        counts: *Counts,
        pub const invalid_byte_message = "invalid byte";
        pub const WritePermit = struct {
            probe: *Counts,
            pub fn finish(self: @This()) void {
                self.probe.finished = true;
            }
            pub fn cancel(_: @This()) void {}
            pub fn source(_: @This()) @import("external.zig").ReadinessSource {
                unreachable;
            }
        };
        pub fn write(self: *@This(), fiber: *machine.Fiber, _: WritePermit, bytes: []const u8) machine.MachineError!@import("port_transfer.zig").WriteProgress {
            if (bytes.len == 0 or bytes.len > fiber.remainingKernelBudget())
                return fiber.fail(.user, "write exceeds remaining allowance");
            self.counts.calls += 1;
            self.counts.written += bytes.len;
            return .{ .written = bytes.len };
        }
    };
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .cooperative, .evaluate);
    defer runtime.deinit();
    try std.testing.expect((try runtime.runUnit("write-budget.ecl", "")) == .ok);
    var fiber = Session.initRootFiber(runtime.coreState());
    defer fiber.deinit();
    const Driver = @import("port_transfer.zig").WriteDriver(Probe);
    for ([_]usize{ 5, machine.kernel_poll_quantum }) |length| {
        const items = try std.testing.allocator.alloc(Value, length);
        defer std.testing.allocator.free(items);
        @memset(items, .{ .int = 97 });
        const bytes = try list.fromValuesGeneric(std.testing.allocator, items);
        var probe: Counts = .{};
        var driver = Driver.init(std.testing.allocator, .{ .int = 0 }, bytes, .{ .counts = &probe }, .{ .probe = &probe });
        defer driver.deinit(fiber.releases, std.testing.allocator);
        const grant = if (length == 5) 8 else length;
        fiber.kernel_budget = poll.testing.budget(grant);
        try std.testing.expect((try Driver.advance(&fiber, &driver)) == .stepped);
        try std.testing.expectEqual(grant - length, probe.written);
        try std.testing.expectEqual(@as(usize, 0), fiber.kernel_budget.remaining);
        try std.testing.expectEqual(@as(usize, if (length == 5) 1 else 0), probe.calls);
        while (!probe.finished) {
            fiber.kernel_budget = poll.testing.budget(7);
            _ = try Driver.advance(&fiber, &driver);
        }
        try std.testing.expectEqual(length, probe.written);
    }
}

test "session runs the soul test" {
    const allocator = std.testing.allocator;
    var runtime_inputs1 = try runtime_fixture.Fixture.init();
    defer runtime_inputs1.deinit();
    var session = try Session.init(allocator, &.{}, runtime_inputs1.inputs(.{}), .default, .evaluate);
    defer session.deinit();
    try std.testing.expect((try session.runUnit("<test>", "3 4 +")) == .ok);
    var display = try session.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings("7", display.bytes());
}
test "failed units roll back stack while definitions survive" {
    const allocator = std.testing.allocator;
    var runtime_inputs2 = try runtime_fixture.Fixture.init();
    defer runtime_inputs2.deinit();
    var session = try Session.init(allocator, &.{}, runtime_inputs2.inputs(.{}), .default, .evaluate);
    defer session.deinit();
    try std.testing.expect((try session.runUnit("<test>", "10")) == .ok);
    const failed = (try session.runUnit("<test>", "(2 *) `double def 20 + missing")).err;
    session.release(failed);
    try std.testing.expectEqual(@as(usize, 1), session.stackItems().len);
    try std.testing.expectEqual(@as(i64, 10), session.stackItems()[0].int);
    const consumed = (try session.runUnit("<test>", "pop missing")).err;
    session.release(consumed);
    try std.testing.expectEqual(@as(usize, 1), session.stackItems().len);
    try std.testing.expectEqual(@as(i64, 10), session.stackItems()[0].int);
    try std.testing.expect((try session.runUnit("<test>", "double")) == .ok);
    try std.testing.expectEqual(@as(i64, 20), session.stackItems()[0].int);
}
test "parse diagnostics become parse error dicts" {
    const allocator = std.testing.allocator;
    var runtime_inputs3 = try runtime_fixture.Fixture.init();
    defer runtime_inputs3.deinit();
    var session = try Session.init(allocator, &.{}, runtime_inputs3.inputs(.{}), .default, .evaluate);
    defer session.deinit();
    const error_value = (try session.runUnit("broken.ecl", "1 ]")).err;
    defer session.release(error_value);
    try std.testing.expectEqualStrings("parse", try dictSymbol(allocator, error_value, "kind"));
}
test "parse diagnostics preserve source names beyond the inline error budget" {
    const allocator = std.testing.allocator;
    var runtime_inputs4 = try runtime_fixture.Fixture.init();
    defer runtime_inputs4.deinit();
    var session = try Session.init(allocator, &.{}, runtime_inputs4.inputs(.{}), .default, .evaluate);
    defer session.deinit();
    const source_name: [512]u8 = @splat('p');
    const error_value = switch (try session.runUnit(&source_name, "1 ]")) {
        .err => |failure| failure,
        .ok, .incomplete => return error.ExpectedParseFailure,
    };
    defer session.release(error_value);
    const dict = @import("dict.zig");
    const data_key = try intern.intern("data");
    const data_value = (try dict.testing.symbolField(allocator, error_value, data_key)).?;
    const source_key = try intern.intern("source");
    const source_value = (try dict.testing.symbolField(
        allocator,
        data_value,
        source_key,
    )).?;
    const rendered = try printer.toOwnedString(allocator, source_value);
    defer allocator.free(rendered);
    const expected = try std.fmt.allocPrint(allocator, "\"{s}\"", .{source_name});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, rendered);
}
test "source-defined failures retain provenance after their unit" {
    const allocator = std.testing.allocator;
    var runtime_inputs5 = try runtime_fixture.Fixture.init();
    defer runtime_inputs5.deinit();
    var session = try Session.init(allocator, &.{}, runtime_inputs5.inputs(.{}), .default, .evaluate);
    defer session.deinit();
    try std.testing.expect((try session.runUnit("defs.ecl", "(1 0 div) `boom def")) == .ok);
    const error_value = (try session.runUnit("call.ecl", "boom")).err;
    defer session.release(error_value);
    const rendered = try printer.toOwnedString(allocator, error_value);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\"defs.ecl\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "word div") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "trace (`div `boom)") != null);
    const runtime_error = (try session.runUnit(
        "assembled.ecl",
        "1 0 (div) cons cons apply",
    )).err;
    defer session.release(runtime_error);
    const runtime_rendered = try printer.toOwnedString(allocator, runtime_error);
    defer allocator.free(runtime_rendered);
    try std.testing.expect(std.mem.indexOf(u8, runtime_rendered, "source") == null);
}

test "session: invalid native port limits fail initialization" {
    var inputs = try runtime_fixture.Fixture.init();
    defer inputs.deinit();
    const invalid = [_]native_port.Limits{
        .{ .max_live_ports = 0 }, .{ .max_live_ports = 4097 },
        .{ .max_operations = 0 }, .{ .max_operations = 257 },
        .{ .ring_capacity = 0 },  .{ .ring_capacity = 16 * 1024 * 1024 + 1 },
    };
    for (invalid) |limits| try std.testing.expectError(error.InvalidHostConfig, Session.init(std.testing.allocator, &.{}, inputs.inputs(.{ .native_port_limits = limits }), .cooperative, .evaluate));
}
