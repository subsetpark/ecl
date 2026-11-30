//! Public Session coverage for the `net` listener capability.
//!
//! Every case runs source text through a Session and uses loopback sockets.
//! The cases check effects through the public runtime, and through a Zig
//! loopback probe: a connect that succeeds while the socket is bound and is
//! refused after it closes. Sessions run only source strings, so the traceless
//! session heap is the right allocator (`test_heap.zig` explains why). The
//! tests use no wall-clock sleeps and no ambient network. The only fixture is
//! the process executable, which is used only to produce a port value of
//! another kind.
const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const fixture = @import("process_fixture_options");
const bundled_net = @import("bundled-net");
const process = @import("bundled-proc");
const session = @import("../session.zig");
const support = @import("kernel_test_support.zig");
const test_heap = @import("test_heap.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const IpAddress = std.Io.net.IpAddress;
const Limits = bundled_net.Limits;

const listen_ephemeral = "{address \"127.0.0.1\" port 0} net.listen";

const LimitsConfig = struct {
    net: Limits = .{},
    process: process.Limits = .{},
};

/// One Session, plus the writers that it uses. Open it in place and never
/// move it afterwards, because the Session holds pointers into this struct.
const Runtime = struct {
    inputs: ?runtime_fixture.Fixture = null,
    heap: test_heap.SessionHeap = .init,
    output_buffer: [256]u8 = @splat(0),
    diagnostics_buffer: [256]u8 = @splat(0),
    output: ?std.Io.Writer.Discarding = null,
    diagnostics: ?std.Io.Writer.Discarding = null,
    session: session.Session = .consumed,

    fn open(self: *Runtime, limits: LimitsConfig, config: session.Config) !void {
        self.output = std.Io.Writer.Discarding.init(&self.output_buffer);
        self.diagnostics = std.Io.Writer.Discarding.init(&self.diagnostics_buffer);
        self.inputs = try runtime_fixture.Fixture.init();
        errdefer {
            self.inputs.?.deinit();
            self.inputs = null;
        }
        self.session = try session.Session.init(self.heap.allocator(), &.{}, self.inputs.?.inputs(.{
            .io = io,
            .output = &self.output.?.writer,
            .diagnostics = &self.diagnostics.?.writer,
            .net_limits = limits.net,
            .process_limits = limits.process,
        }), config, .evaluate);
    }

    fn close(self: *Runtime) void {
        if (self.session == .consumed) return;
        self.session.deinit();
        self.inputs.?.deinit();
        self.inputs = null;
        test_heap.retire(&self.heap);
    }

    fn run(self: *Runtime, program: []const u8) !void {
        switch (try self.session.runUnit("<net-test>", program)) {
            .ok => {},
            .incomplete => return error.UnexpectedIncomplete,
            .err => |failure| {
                defer self.session.release(failure);
                var rendered = try self.session.renderValue(failure);
                defer rendered.deinit();
                std.log.err("unexpected net error: {s}", .{rendered.bytes()});
                return error.UnexpectedLanguageError;
            },
        }
    }

    fn runError(self: *Runtime, program: []const u8, expected: support.ErrorCase) !void {
        const failure = switch (try self.session.runUnit("<net-test>", program)) {
            .ok, .incomplete => return error.ExpectedLanguageError,
            .err => |item| item,
        };
        defer self.session.release(failure);
        try support.expectLanguageError(failure, expected);
    }

    fn expectDisplay(self: *Runtime, expected: []const u8) !void {
        var display = try self.session.stackDisplay();
        defer display.deinit();
        try std.testing.expectEqualStrings(expected, display.bytes());
    }

    /// Returns every `'port N` in the current stack display, in order.
    fn ports(self: *Runtime, storage: []u16) ![]u16 {
        var display = try self.session.stackDisplay();
        defer display.deinit();
        return portsIn(display.bytes(), storage);
    }
};

fn portsIn(text: []const u8, storage: []u16) ![]u16 {
    var count: usize = 0;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "port ")) |start| {
        rest = rest[start + "port ".len ..];
        // The type symbol `'port` also matches, so only a following run of
        // digits counts as a port.
        const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
        if (end == 0) continue;
        if (count == storage.len) return error.TooManyPorts;
        storage[count] = try std.fmt.parseInt(u16, rest[0..end], 10);
        count += 1;
    }
    return storage[0..count];
}

fn expectStack(limits: LimitsConfig, program: []const u8, expected: []const u8) !void {
    var runtime: Runtime = .{};
    try runtime.open(limits, .cooperative);
    defer runtime.close();
    try runtime.run(program);
    try runtime.expectDisplay(expected);
}

fn expectError(limits: LimitsConfig, program: []const u8, expected: support.ErrorCase) !void {
    var runtime: Runtime = .{};
    try runtime.open(limits, .cooperative);
    defer runtime.close();
    try runtime.runError(program, expected);
}

const Probe = enum { accepted, refused };

/// Connects to the loopback port from outside the Session. A bound listener
/// completes the handshake into its backlog, and a closed one refuses the
/// connection. In both cases the loopback connect completes synchronously. No
/// deadline is set, because Zig 0.17's threaded backend panics on
/// `ConnectOptions.timeout` (`TODO implement netConnectIpPosix with timeout`).
/// A deadline can be added when std implements it.
fn probe(port: u16) !Probe {
    const address: IpAddress = .{ .ip4 = .loopback(port) };
    const stream = IpAddress.connect(&address, io, .{ .mode = .stream }) catch |err| switch (err) {
        error.ConnectionRefused => return .refused,
        else => return err,
    };
    stream.close(io);
    return .accepted;
}

fn reason(name: []const u8) support.DataField {
    return .{ .name = "reason", .expected = .{ .symbol = name } };
}

fn processFixturePath() ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, fixture.process_exe, allocator);
}

test "net: registered listener factories preserve identity" {
    try expectStack(.{}, "net.core.listener dup type swap net.core.listener match?", "port 1");
}

test "net: common factory resources retain scope ownership and joined cleanup" {
    for ([_]u32{ 1, 8 }) |workers| {
        var runtime: Runtime = .{};
        try runtime.open(.{}, .{ .worker_pool = workers });
        defer runtime.close();
        try runtime.run("net.core.listener {address \"127.0.0.1\" port 0} port.open `l set " ++
            "l net.local-address `port at 0 > " ++
            "l wrap (port.shutdown) @give task.await `ok at len " ++
            "l (net.local-address) cons @attempt `err at `kind at " ++
            "l port.close l port.shutdown " ++
            "(net.core.listener {address \"127.0.0.1\" port 0} port.open) @spawn " ++
            "task.await `ok at first dup type swap (net.local-address) cons @attempt `err at `kind at");
        try runtime.expectDisplay("1 0 io port io");
    }
}

test "net: common factories validate structured bounds before opening a resource" {
    try expectStack(.{}, "(net.core.listener (dup) port.open) @attempt `err at `kind at " ++
        "(net.core.listener [0] 4097 take port.open) @attempt `err at `kind at " ++
        "(0 net.core.listener [] port.begin) @attempt `err at `kind at", "type overflow type");
}

test "net: process endpoint selectors reject network resources" {
    try expectStack(.{}, listen_ephemeral ++ " `l set " ++
        "l (proc.core.stdout port.endpoint) cons @attempt `err at `kind at l port.close", "type");
}

test "net: invalid service limits fail Session construction" {
    var output = std.Io.Writer.Discarding.init(&.{});
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    for ([_]Limits{
        .{ .max_live_listeners = 0 },   .{ .kernel_backlog = 0 },
        .{ .max_live_connections = 0 }, .{ .receive_capacity = 0 },
        .{ .send_capacity = 0 },        .{ .max_live_listeners = std.math.maxInt(usize) },
    }) |limits| try std.testing.expectError(error.InvalidHostConfig, session.Session.init(allocator, &.{}, runtime_inputs.inputs(.{
        .io = io,
        .output = &output.writer,
        .diagnostics = &output.writer,
        .net_limits = limits,
    }), .default, .evaluate));
}

test "net: listen binds an ephemeral loopback port and local-address reports it" {
    for ([_][]const u8{ "127.0.0.1", "::ffff:127.0.0.1" }) |address| {
        var runtime: Runtime = .{};
        try runtime.open(.{}, .cooperative);
        defer runtime.close();
        const program = try std.fmt.allocPrint(allocator, "{{address \"{s}\" port 0}} net.listen dup type swap net.local-address", .{address});
        defer allocator.free(program);
        try runtime.run(program);
        var display = try runtime.session.stackDisplay();
        defer display.deinit();
        try std.testing.expect(std.mem.startsWith(u8, display.bytes(), "port {address \"127.0.0.1\" port "));
        var storage: [1]u16 = undefined;
        const ports = try portsIn(display.bytes(), &storage);
        try std.testing.expectEqual(@as(usize, 1), ports.len);
        try std.testing.expect(ports[0] != 0);
        try std.testing.expectEqual(Probe.accepted, try probe(ports[0]));
    }
}

test "net: a bind conflict is an io initialization failure" {
    const held: IpAddress = .{ .ip4 = .loopback(0) };
    var server = try IpAddress.listen(&held, io, .{});
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const program = try std.fmt.allocPrint(allocator, "{{address \"127.0.0.1\" port {d}}} net.listen", .{port});
    defer allocator.free(program);
    try expectError(.{}, program, .{
        .name = "in use",
        .source = program,
        .kind = "io",
        .word = "port.core.open",
        .message_contains = "in use",
    });
}

test "net: a port left in TIME_WAIT by a closed connection can be bound again at once" {
    // A server that closes a connection first leaves its port in TIME_WAIT.
    // Without address reuse, the next listen on that port fails for up to a
    // minute. This is why a restarted program can find its own port "in use".
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .read_until_eof);
    try runtime.run("l net.accept `c set c [111 107] net.write c port.shutdown l port.shutdown");
    try expectPeerBytes(peer.join(), "ok");
    const program = try std.fmt.allocPrint(
        allocator,
        "{{address \"127.0.0.1\" port {d}}} net.listen net.local-address `port at",
        .{port},
    );
    defer allocator.free(program);
    try runtime.run(program);
    var expected: [8]u8 = undefined;
    try runtime.expectDisplay(try std.fmt.bufPrint(&expected, "{d}", .{port}));
}

test "net: config validation rejects malformed dictionaries before listening" {
    // No limits are set, so a malformed config must fail because it is
    // malformed, and never with `'unavailable`.
    const cases = [_]struct { source: []const u8, kind: []const u8 }{
        .{ .source = "1 net.listen", .kind = "type" },
        .{ .source = "{} net.listen", .kind = "domain" },
        .{ .source = "{address 1 port 0} net.listen", .kind = "type" },
        .{ .source = "{address \"127.0.0.1\" port \"0\"} net.listen", .kind = "type" },
        .{ .source = "{address \"127.0.0.1\" port 65536} net.listen", .kind = "domain" },
        .{ .source = "{address \"localhost\" port 0} net.listen", .kind = "domain" },
        .{ .source = "{address \"127.0.0.1\" port 0 extra 1} net.listen", .kind = "domain" },
        .{ .source = "{address \"127.0.0.1\" extra 1} net.listen", .kind = "domain" },
    };
    for (cases) |case| {
        try expectError(.{}, case.source, .{
            .name = case.source,
            .source = case.source,
            .kind = case.kind,
            .word = "port.core.open",
        });
    }
    try expectError(.{}, "{address \"localhost\" port 0} net.listen", .{
        .name = "not a literal",
        .source = "{address \"localhost\" port 0} net.listen",
        .kind = "domain",
        .word = "port.core.open",
        .data = &.{reason("invalid")},
    });
}

test "net: listeners are opaque port values distinct from process ports" {
    const fixture_path = try processFixturePath();
    defer allocator.free(fixture_path);
    const limits: LimitsConfig = .{};
    try expectStack(limits, listen_ephemeral ++ " dup type swap dup match?", "port 1");
    try expectError(limits, listen_ephemeral ++ " proc.wait", .{
        .name = "proc word on a listener",
        .source = listen_ephemeral,
        .kind = "type",
        .word = "port.core.begin",
    });
    const spawn = try std.fmt.allocPrint(
        allocator,
        "`proc (spawn) import {{executable \"{s}\" args (\"exit\" \"0\")}} spawn",
        .{fixture_path},
    );
    defer allocator.free(spawn);
    for ([_][]const u8{"net.local-address"}) |word| {
        const program = try std.fmt.allocPrint(allocator, "{s} {s}", .{ spawn, word });
        defer allocator.free(program);
        try expectError(limits, program, .{
            .name = word,
            .source = program,
            .kind = "type",
            .word = "port.core.begin",
        });
    }
}

test "net: scope closure releases the socket even while a listener value is retained" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    try runtime.run("(" ++ listen_ephemeral ++ " dup net.local-address) @spawn task.await `ok at");
    var storage: [1]u16 = undefined;
    const ports = try runtime.ports(&storage);
    try std.testing.expectEqual(@as(usize, 1), ports.len);
    const port = ports[0];
    try std.testing.expect(port != 0);
    try std.testing.expectEqual(Probe.refused, try probe(port));
    try runtime.runError("first net.local-address", .{
        .name = "closed listener",
        .source = "first net.local-address",
        .kind = "io",
        .word = "port.core.begin",
        .message_contains = "closed",
    });
    const rebind = try std.fmt.allocPrint(allocator, "{{address \"127.0.0.1\" port {d}}} net.listen net.local-address", .{port});
    defer allocator.free(rebind);
    try runtime.run(rebind);
    var rebound: [2]u16 = undefined;
    const after = try runtime.ports(&rebound);
    try std.testing.expectEqual(@as(usize, 2), after.len);
    try std.testing.expectEqual(port, after[0]);
    try std.testing.expectEqual(Probe.accepted, try probe(port));
}

test "net: the live-listener quota is released when a scope closes" {
    const one: Limits = .{ .max_live_listeners = 1 };
    const second = listen_ephemeral ++ " `first set " ++ listen_ephemeral;
    try expectError(.{ .net = one }, second, .{
        .name = "over quota",
        .source = second,
        .kind = "domain",
        .word = "port.core.open",
        .message_contains = "limit",
    });
    var runtime: Runtime = .{};
    try runtime.open(.{ .net = one }, .cooperative);
    defer runtime.close();
    try runtime.run("(" ++ listen_ephemeral ++ ") @spawn task.await pop " ++ listen_ephemeral ++ " net.local-address `address at");
    try runtime.expectDisplay("\"127.0.0.1\"");
}

test "net: close releases the socket immediately and is idempotent" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    try runtime.run(listen_ephemeral ++ " dup net.local-address swap dup port.shutdown dup port.shutdown");
    var storage: [1]u16 = undefined;
    const ports = try runtime.ports(&storage);
    try std.testing.expectEqual(@as(usize, 1), ports.len);
    const port = ports[0];
    try std.testing.expectEqual(Probe.refused, try probe(port));
    try runtime.runError("net.local-address", .{
        .name = "closed listener",
        .source = "net.local-address",
        .kind = "io",
        .word = "port.core.begin",
        .message_contains = "closed",
    });
    const rebind = try std.fmt.allocPrint(allocator, "pop {{address \"127.0.0.1\" port {d}}} net.listen net.local-address", .{port});
    defer allocator.free(rebind);
    try runtime.run(rebind);
    var rebound: [2]u16 = undefined;
    const after = try runtime.ports(&rebound);
    try std.testing.expectEqual(@as(usize, 2), after.len);
    try std.testing.expectEqual(port, after[1]);
    try std.testing.expectEqual(Probe.accepted, try probe(port));
}

test "net: concurrent listens under the worker pool close with their scopes" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .{ .worker_pool = 4 });
    defer runtime.close();
    const child = "(" ++ listen_ephemeral ++ " net.local-address) @spawn";
    try runtime.run("(" ++ child ++ " " ++ child ++ " task.await swap task.await) @spawn " ++ child ++ " task.await swap task.await");
    var storage: [3]u16 = undefined;
    const ports = try runtime.ports(&storage);
    try std.testing.expectEqual(@as(usize, 3), ports.len);
    for (ports) |port| {
        try std.testing.expect(port != 0);
        try std.testing.expectEqual(Probe.refused, try probe(port));
    }
}

test "net: words cold-load through the builtin manifest and are documented" {
    try support.expectStack(
        "`net.listen doc len 0 > `net.local-address doc len 0 >",
        "1 1",
    );
    try support.expectStack("`net (listen local-address) import 1", "1");
}

// Connection words. Every case drives the public Session, and a `Peer` acts as
// the other end of the connection. A `Peer` is a Zig thread that connects to
// the listener's port and runs one fixed script. Synchronization happens
// through bytes on the socket, never through sleeping: a peer that must act
// after the server has reached a certain point waits for a sync byte that the
// program writes.

const posix = std.posix;

const Script = union(enum) {
    /// Connect, then read until EOF.
    read_until_eof,
    /// Connect, and reply only after reading EOF from the server's sending
    /// side.
    read_eof_then_reply: []const u8,
    /// Connect, write the bytes, then read until EOF.
    write_then_read_until_eof: []const u8,
    /// Connect, write the bytes, then close at once so that the server reads
    /// EOF.
    write_then_close: []const u8,
    /// Connect and close at once, sending nothing.
    connect_then_close,
    /// Connect, wait for one sync byte, write the bytes, then read until EOF.
    sync_then_write: []const u8,
    /// Connect, wait for one sync byte, then close with SO_LINGER zero so that
    /// the server's connection is reset.
    sync_then_reset,
};

const Observed = struct {
    received: [64]u8 = @splat(0),
    received_len: usize = 0,
    eof: bool = false,
    local_port: u16 = 0,
    failure: ?anyerror = null,

    fn bytes(self: *const Observed) []const u8 {
        return self.received[0..self.received_len];
    }
};

const Peer = struct {
    thread: ?std.Thread = null,
    port: u16,
    script: Script,
    observed: Observed = .{},

    fn start(port: u16, script: Script) !*Peer {
        const peer = try allocator.create(Peer);
        peer.* = .{ .port = port, .script = script };
        peer.thread = try std.Thread.spawn(.{}, run, .{peer});
        return peer;
    }

    fn join(self: *Peer) Observed {
        self.thread.?.join();
        const observed = self.observed;
        allocator.destroy(self);
        return observed;
    }

    fn run(self: *Peer) void {
        self.observed = execute(self.port, self.script) catch |err| .{ .failure = err };
    }

    fn execute(port: u16, script: Script) !Observed {
        var observed: Observed = .{};
        const address: IpAddress = .{ .ip4 = .loopback(port) };
        const stream = IpAddress.connect(&address, io, .{ .mode = .stream }) catch |err| switch (err) {
            error.ConnectionRefused => return observed,
            else => return err,
        };
        var closed = false;
        defer if (!closed) stream.close(io);
        // SAFETY: getsockname fills `storage` before it is read. On failure,
        // the local port stays zero.
        var storage: std.Io.Threaded.PosixAddress = undefined;
        var length: posix.socklen_t = @sizeOf(std.Io.Threaded.PosixAddress);
        if (posix.system.getsockname(stream.socket.handle, &storage.any, &length) == 0)
            observed.local_port = std.Io.Threaded.addressFromPosix(&storage).getPort();
        var read_buffer: [64]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var writer = stream.writer(io, &.{});
        switch (script) {
            .read_until_eof, .read_eof_then_reply => {},
            .write_then_read_until_eof => |payload| {
                try writer.interface.writeAll(payload);
                try writer.interface.flush();
            },
            .write_then_close => |payload| {
                try writer.interface.writeAll(payload);
                try writer.interface.flush();
                stream.close(io);
                closed = true;
                observed.eof = true;
                return observed;
            },
            .connect_then_close => {
                stream.close(io);
                closed = true;
                observed.eof = true;
                return observed;
            },
            .sync_then_write => |payload| {
                _ = try reader.interface.takeByte();
                try writer.interface.writeAll(payload);
                try writer.interface.flush();
            },
            .sync_then_reset => {
                _ = try reader.interface.takeByte();
                const hard: posix.linger = .{ .onoff = 1, .linger = 0 };
                try posix.setsockopt(stream.socket.handle, posix.SOL.SOCKET, posix.SO.LINGER, std.mem.asBytes(&hard));
                stream.close(io);
                closed = true;
                return observed;
            },
        }
        while (true) {
            const count = reader.interface.readSliceShort(observed.received[observed.received_len..]) catch |err| {
                // A reset or any other read failure is not an orderly close.
                observed.failure = err;
                return observed;
            };
            if (count == 0) {
                observed.eof = true;
                if (script == .read_eof_then_reply) {
                    try writer.interface.writeAll(script.read_eof_then_reply);
                    try writer.interface.flush();
                }
                return observed;
            }
            observed.received_len += count;
            if (observed.received_len == observed.received.len) return observed;
        }
    }
};

fn expectPeerBytes(observed: Observed, expected: []const u8) !void {
    if (observed.failure) |failure| return failure;
    try std.testing.expect(observed.eof);
    try std.testing.expectEqualSlices(u8, expected, observed.bytes());
}

/// Binds an ephemeral listener under `limits`, runs `program` with `l` set to
/// the listener, and returns the port so that peers can connect.
fn listenerPort(runtime: *Runtime) !u16 {
    try runtime.run(listen_ephemeral ++ " `l set l net.local-address `port at");
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    const port = try std.fmt.parseInt(u16, std.mem.trim(u8, display.bytes(), " \n"), 10);
    try std.testing.expect(port != 0);
    try runtime.run("pop");
    return port;
}

test "net: common endpoints finish output while preserving input and closed identity" {
    for ([_]u32{ 1, 8 }) |workers| {
        var runtime: Runtime = .{};
        try runtime.open(.{ .net = .{ .receive_capacity = 1, .send_capacity = 1 } }, .{ .worker_pool = workers });
        defer runtime.close();
        const port = try listenerPort(&runtime);
        var peer: ?*Peer = try Peer.start(port, .{ .read_eof_then_reply = "ok" });
        defer if (peer) |remaining| {
            runtime.close();
            _ = remaining.join();
        };
        try runtime.run("l net.accept `c set c net.input `r set c net.output `w set " ++
            "w [0 1 255] stream.write w port.finish w port.finish " ++
            "r 8 stream.read r 8 stream.read r 8 stream.read r 8 stream.read " ++
            "(w [] stream.write) @attempt `err at `kind at " ++
            "c port.close c port.close w type r type " ++
            "r 1 stream.read");
        try runtime.expectDisplay("[111] [107] [] [] io port port []");
        const observed = peer.?.join();
        peer = null;
        try expectPeerBytes(observed, &.{ 0, 1, 255 });
    }
}

test "net: common endpoint selectors reject foreign resources and wrong directions" {
    try expectStack(.{}, "net.core.input dup type swap net.core.input match? " ++
        "(net.core.listener net.core.input port.endpoint) @attempt `err at `kind at", "port 1 type");
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    var peer: ?*Peer = try Peer.start(port, .read_until_eof);
    defer if (peer) |remaining| {
        runtime.close();
        _ = remaining.join();
    };
    try runtime.run("l net.accept `c set c net.input `r set c net.output `w set " ++
        "(w 1 stream.read) @attempt `err at `kind at " ++
        "(r [] stream.write) @attempt `err at `kind at " ++
        "(r port.finish) @attempt `err at `kind at " ++
        "(c proc.core.stdout port.endpoint) @attempt `err at `kind at c port.close");
    try runtime.expectDisplay("type type type type");
    const observed = peer.?.join();
    peer = null;
    try expectPeerBytes(observed, "");
}

test "net: accept parks until a peer connects and yields a connection port" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    // The peer connects before any accept is outstanding, so the handshake
    // completes into the kernel backlog and the connection waits there.
    const early = try Peer.start(port, .{ .write_then_read_until_eof = "hello" });
    try runtime.run("l net.accept `c set c type c 5 net.read c port.shutdown");
    try runtime.expectDisplay("port [104 101 108 108 111]");
    try expectPeerBytes(early.join(), "");
    // A second accept parks with nothing queued until a peer arrives.
    const late = try Peer.start(port, .{ .write_then_read_until_eof = "x" });
    try runtime.run("pop pop l net.accept `d set d 1 net.read d port.shutdown");
    try runtime.expectDisplay("[120]");
    try expectPeerBytes(late.join(), "");
}

test "net: read returns exact bytes bounded by max and the receive capacity and an empty list at EOF" {
    var runtime: Runtime = .{};
    try runtime.open(.{ .net = .{ .receive_capacity = 4 } }, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .{ .write_then_close = &.{ 1, 2, 3, 4, 5, 6, 7, 8 } });
    try runtime.run("l net.accept `c set c 8 net.read dup len 4 <= swap 2 (c 8 net.read cat) times c 8 net.read c 8 net.read");
    try runtime.expectDisplay("1 [1 2 3 4 5 6 7 8] [] []");
    try runtime.run("pop pop pop pop c 2 net.read");
    try runtime.expectDisplay("[]");
    try runtime.run("pop c port.shutdown");
    try expectPeerBytes(peer.join(), "");
    // The count is validated before the connection's state is consulted.
    try runtime.runError("c 0 net.read", .{
        .name = "zero count",
        .source = "c 0 net.read",
        .kind = "domain",
        .word = "stream.core.read",
    });
}

test "net: write delivers exact bytes in order under bounded send pressure" {
    var runtime: Runtime = .{};
    try runtime.open(.{ .net = .{ .send_capacity = 4 } }, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .read_until_eof);
    try runtime.run("l net.accept `c set c [1 2 3 4 5 6 7 8] net.write c [9 10] net.write c port.shutdown");
    try expectPeerBytes(peer.join(), &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 });
    const second = try Peer.start(port, .read_until_eof);
    try runtime.run("l net.accept `d set " ++
        "(d [256] net.write) @attempt `err at `kind at " ++
        "(d \"text\" net.write) @attempt `err at `kind at " ++
        "(d 1 net.write) @attempt `err at `kind at " ++
        "d [7] net.write d port.shutdown");
    try runtime.expectDisplay("domain type type");
    try expectPeerBytes(second.join(), &.{7});
}

test "net: peer-address and local-address describe both ends of a connection" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .read_until_eof);
    try runtime.run("l net.accept `c set c net.peer-address c net.local-address `port at c port.shutdown");
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    const observed = peer.join();
    try expectPeerBytes(observed, "");
    var expected_buffer: [96]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buffer, "{{address \"127.0.0.1\" port {d}}} {d}", .{ observed.local_port, port });
    try std.testing.expectEqualStrings(expected, display.bytes());
    try runtime.runError("c net.peer-address", .{
        .name = "closed connection",
        .source = "c net.peer-address",
        .kind = "io",
        .word = "port.core.begin",
        .message_contains = "closed",
    });
    // New address operations are rejected after the resource is closed.
    try runtime.runError("c net.local-address", .{
        .name = "closed connection local end",
        .source = "c net.local-address",
        .kind = "io",
        .word = "port.core.begin",
        .message_contains = "closed",
    });
}

test "net: a connection on a wildcard listener reports the endpoint it was reached on" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    try runtime.run("{address \"0.0.0.0\" port 0} net.listen `l set l net.local-address `port at");
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    const port = try std.fmt.parseInt(u16, std.mem.trim(u8, display.bytes(), " \n"), 10);
    const peer = try Peer.start(port, .read_until_eof);
    try runtime.run("pop l net.accept `c set c net.local-address `address at c port.shutdown");
    try runtime.expectDisplay("\"127.0.0.1\"");
    try expectPeerBytes(peer.join(), "");
}

test "net: a peer that closes at once yields a connection at EOF" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .connect_then_close);
    try expectPeerBytes(peer.join(), "");
    try runtime.run("l net.accept `c set c 4 net.read c 4 net.read c net.peer-address `address at c port.shutdown");
    try runtime.expectDisplay("[] [] \"127.0.0.1\"");
}

test "net: a connection belongs to the accepting unit's scope and closes with it" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .read_until_eof);
    try runtime.run("(l net.accept) @spawn task.await `ok at first `c set c type");
    try runtime.expectDisplay("port");
    try expectPeerBytes(peer.join(), "");
    try runtime.runError("c 4 net.read", .{
        .name = "connection swept by its scope",
        .source = "c 4 net.read",
        .kind = "io",
        .word = "stream.core.read",
        .message_contains = "closed",
    });
    try runtime.runError("c [1] net.write", .{
        .name = "write after scope closure",
        .source = "c [1] net.write",
        .kind = "io",
        .word = "stream.core.write",
        .message_contains = "finished",
    });
}

test "net: close flushes queued bytes before the peer observes EOF and is idempotent" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .read_until_eof);
    try runtime.run("l net.accept `c set c [111 107] net.write c port.shutdown c port.shutdown 1");
    try runtime.expectDisplay("1");
    try expectPeerBytes(peer.join(), "ok");
}

test "net: common shutdown drains connections and closes listeners independently" {
    for ([_]u32{ 1, 8 }) |workers| {
        var runtime: Runtime = .{};
        var limits: Limits = .{};
        limits.send_capacity = 1;
        try runtime.open(.{ .net = limits }, .{ .worker_pool = workers });
        defer runtime.close();
        const port = try listenerPort(&runtime);
        const peer = try Peer.start(port, .read_until_eof);
        try runtime.run("l net.accept `c set l port.shutdown l port.close " ++
            "c [111 107] net.write c port.shutdown c port.shutdown c port.close c type");
        try runtime.expectDisplay("port");
        try expectPeerBytes(peer.join(), "ok");
        try std.testing.expectEqual(Probe.refused, try probe(port));
    }
}

test "net: common close interrupts a connection reader and preserves closed identity" {
    for ([_]u32{ 1, 8 }) |workers| {
        var runtime: Runtime = .{};
        try runtime.open(.{}, .{ .worker_pool = workers });
        defer runtime.close();
        const port = try listenerPort(&runtime);
        const peer = try Peer.start(port, .read_until_eof);
        try runtime.run("l net.accept `c set (c 1 net.read) @spawn `reader set " ++
            "c port.close c port.close reader task.await `err at `kind at c type l port.close");
        try runtime.expectDisplay("io port");
        try expectPeerBytes(peer.join(), "");
    }
}

test "net: closing a listener cancels admitted accepts and leaves accepted connections open" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .{ .write_then_read_until_eof = "in" });
    var peer_joined = false;
    defer if (!peer_joined) {
        runtime.close();
        _ = peer.join();
    };
    try runtime.run("l net.accept `c set l net.core.accept [] port.begin `waiting set " ++
        "l port.close waiting (port.await) cons @attempt `err at `kind at");
    try runtime.expectDisplay("cancelled");
    try runtime.run("pop waiting port.close c 2 net.read c [111 117 116] net.write c port.shutdown");
    try runtime.expectDisplay("[105 110]");
    const observed = peer.join();
    peer_joined = true;
    try expectPeerBytes(observed, "out");
    try runtime.runError("l net.accept", .{
        .name = "accept on a closed listener",
        .source = "l net.accept",
        .kind = "io",
        .word = "port.core.begin",
        .message_contains = "closed",
    });
}

test "net: overlapping reads on one connection are a contract failure" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .{ .sync_then_write = "ab" });
    // The child parks in its read first. The parent yields once to make sure
    // of that order, and then the parent's own read finds that the connection
    // already has a reader.
    try runtime.run("l net.accept `c set (c 2 net.read) @spawn `reader set 0 clock.sleep " ++
        "(c 2 net.read) @attempt `err at `kind at " ++
        "c [1] net.write reader task.await `ok at first c port.shutdown");
    try runtime.expectDisplay("contract [97 98]");
    // The peer consumed the sync byte before writing, and no other bytes
    // reached it.
    try expectPeerBytes(peer.join(), "");
}

test "net: a peer reset fails reads and address operations" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .sync_then_reset);
    try runtime.run("l net.accept `c set c net.peer-address `port at c [1] net.write");
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    const peer_port = try std.fmt.parseInt(u16, std.mem.trim(u8, display.bytes(), " \n"), 10);
    const observed = peer.join();
    if (observed.failure) |failure| return failure;
    try std.testing.expectEqual(observed.local_port, peer_port);
    try runtime.runError("c 16 net.read", .{
        .name = "read after reset",
        .source = "c 16 net.read",
        .kind = "io",
        .word = "stream.core.read",
        .message_contains = "reset",
    });
    // A connection that the peer reset cannot recover, and its address words
    // no longer return live addresses.
    try runtime.runError("c net.peer-address", .{
        .name = "peer-address after reset",
        .source = "c net.peer-address",
        .kind = "io",
        .word = "port.core.result",
        .message_contains = "failed",
    });
    try runtime.run("c port.shutdown c port.shutdown c port.close l port.close");
}

test "net: accept parks at the live-connection quota and proceeds when a connection closes" {
    var runtime: Runtime = .{};
    try runtime.open(.{ .net = .{ .max_live_connections = 1 } }, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const first = try Peer.start(port, .read_until_eof);
    // One connection fills the quota, so a child's accept parks behind it. The
    // child reads and closes inside its own task scope, which owns the
    // connection.
    try runtime.run("l net.accept `c set (l net.accept dup 1 net.read swap port.shutdown) @spawn `waiting set 0 clock.sleep");
    // A second peer completes its handshake into the kernel backlog. The
    // parked accept neither fails with the limit nor proceeds.
    const second = try Peer.start(port, .{ .write_then_read_until_eof = "x" });
    try runtime.run("waiting 0 task.await-for `err at `kind at");
    try runtime.expectDisplay("timeout");
    // Closing the first connection frees its place in the quota. Then the
    // child's accept returns the queued peer, and the child reads what the
    // peer wrote.
    try runtime.run("pop c port.shutdown waiting task.await `ok at first");
    try runtime.expectDisplay("[120]");
    try expectPeerBytes(first.join(), "");
    try expectPeerBytes(second.join(), "");
}

test "net: cancelling a parked accept or read leaves the listener and connection usable" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    // The cancelled accept had left the acceptor waiting in poll. The
    // connection that arrives afterwards must stay in the kernel backlog,
    // without a reset, until the next accept takes it.
    try runtime.run("(l net.accept) @spawn `waiting set 0 clock.sleep waiting dup task.cancel task.await `err at `kind at");
    try runtime.expectDisplay("cancelled");
    const early = try Peer.start(port, .{ .write_then_read_until_eof = "q" });
    try runtime.run("pop l net.accept `e set e 1 net.read e port.shutdown");
    try runtime.expectDisplay("[113]");
    try expectPeerBytes(early.join(), "");
    const peer = try Peer.start(port, .{ .sync_then_write = "abcd" });
    try runtime.run("pop l net.accept `c set (c 4 net.read) @spawn 0 clock.sleep dup task.cancel task.await `err at `kind at");
    try runtime.expectDisplay("cancelled");
    try runtime.run("pop c [1] net.write c 4 net.read c port.shutdown");
    try runtime.expectDisplay("[97 98 99 100]");
    try expectPeerBytes(peer.join(), "");
}

test "net: connection words reject listeners, process ports, and non-ports with type" {
    const fixture_path = try processFixturePath();
    defer allocator.free(fixture_path);
    const limits: LimitsConfig = .{};
    for ([_][]const u8{ "l 4 net.read", "l [1] net.write", "l net.peer-address" }) |source| {
        const program = try std.fmt.allocPrint(allocator, "{s} `l set {s}", .{ listen_ephemeral, source });
        defer allocator.free(program);
        try expectError(limits, program, .{ .name = source, .source = program, .kind = "type" });
    }
    const spawn = try std.fmt.allocPrint(
        allocator,
        "`proc (spawn) import {{executable \"{s}\" args (\"exit\" \"0\")}} spawn",
        .{fixture_path},
    );
    defer allocator.free(spawn);
    for ([_][]const u8{ "net.accept", "net.peer-address", "4 net.read" }) |word| {
        const program = try std.fmt.allocPrint(allocator, "{s} {s}", .{ spawn, word });
        defer allocator.free(program);
        try expectError(limits, program, .{ .name = word, .source = program, .kind = "type" });
    }
    try expectError(limits, "1 net.accept", .{ .name = "int", .source = "1 net.accept", .kind = "type", .word = "port.core.begin" });
    var runtime: Runtime = .{};
    try runtime.open(limits, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .read_until_eof);
    try runtime.run("l net.accept `c set");
    try runtime.runError("c net.accept", .{ .name = "accept on a connection", .source = "c net.accept", .kind = "type", .word = "port.core.begin" });
    try runtime.run("c port.shutdown");
    try expectPeerBytes(peer.join(), "");
}

test "net: concurrent connections under the worker pool close with their scopes" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .{ .worker_pool = 4 });
    defer runtime.close();
    const port = try listenerPort(&runtime);
    var peers: [3]*Peer = undefined;
    for (&peers, 0..) |*peer, index| {
        const payload: []const u8 = switch (index) {
            0 => "a",
            1 => "b",
            else => "c",
        };
        peer.* = try Peer.start(port, .{ .write_then_read_until_eof = payload });
    }
    // Each child keeps its connection on its own stack. A shared `set` name
    // would race across workers and give one child another child's connection.
    const child = "(l net.accept 1 net.read) @spawn";
    try runtime.run(child ++ " " ++ child ++ " " ++ child ++ " `t3 set `t2 set `t1 set " ++
        "t1 task.await `ok at first t2 task.await `ok at first t3 task.await `ok at first cat cat");
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    var total: usize = 0;
    for ([_][]const u8{ "97", "98", "99" }) |byte| {
        if (std.mem.indexOf(u8, display.bytes(), byte) != null) total += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), total);
    for (&peers) |peer| try expectPeerBytes(peer.*.join(), "");
}

test "net: connection words cold-load through the builtin manifest and are documented" {
    try support.expectStack(
        "`net.accept doc len 0 > `net.read doc len 0 > `net.write doc len 0 > `net.peer-address doc len 0 >",
        "1 1 1 1",
    );
    try support.expectStack("`net (accept read write peer-address) import 1", "1");
}

/// Runs a program that leaves one integer on the stack, and returns the
/// integer.
fn runForPort(runtime: *Runtime, program: []const u8) !u16 {
    try runtime.run(program);
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    return std.fmt.parseInt(u16, std.mem.trim(u8, display.bytes(), " \n"), 10);
}

test "net: @give moves listener ownership, so the child's end closes the socket" {
    const capture = listen_ephemeral ++ " dup net.local-address `port at swap ";
    {
        // `@give` transfers the listener, so the child owns it and the listener
        // closes when the child ends.
        var runtime: Runtime = .{};
        try runtime.open(.{}, .cooperative);
        defer runtime.close();
        const port = try runForPort(&runtime, capture ++ "wrap (pop) @give task.await pop");
        try std.testing.expect(port != 0);
        try std.testing.expectEqual(Probe.refused, try probe(port));
    }
    {
        // A listener that is only passed as a value is still owned by the
        // caller, so it outlives the child.
        var runtime: Runtime = .{};
        try runtime.open(.{}, .cooperative);
        defer runtime.close();
        const port = try runForPort(&runtime, capture ++ "(pop) cons @spawn task.await pop");
        try std.testing.expect(port != 0);
        try std.testing.expectEqual(Probe.accepted, try probe(port));
    }
}

test "net: a given listener is usable by the child and can be given onward" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    try runtime.run(listen_ephemeral ++
        " wrap (wrap (net.local-address `port at 0 >) @give task.await) @give task.await" ++
        " `ok at first `ok at first");
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings("1", std.mem.trim(u8, display.bytes(), " \n"));
}

test "net: @give refuses a port the calling unit does not own" {
    const program = listen_ephemeral ++ " dup (wrap (pop) @give task.await) cons @spawn task.await nip";
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    try runtime.run(program ++ " `err at `msg at");
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings(
        "\"@give can only give a port owned by the calling unit\"",
        std.mem.trim(u8, display.bytes(), " \n"),
    );
}

test "net: @give refuses a closed port and a non-port" {
    try expectError(.{}, listen_ephemeral ++ " dup port.shutdown wrap (pop) @give", .{
        .name = "closed",
        .source = listen_ephemeral ++ " dup port.shutdown wrap (pop) @give",
        .kind = "domain",
        .word = "@give",
    });
    try expectError(.{}, "[1] (pop) @give", .{
        .name = "non-port",
        .source = "[1] (pop) @give",
        .kind = "type",
        .word = "@give",
    });
}

test "net: @give refuses the same port twice and leaves it owned by the caller" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    try runtime.run(listen_ephemeral ++ " dup net.local-address `port at swap" ++
        " wrap dup cat (pop pop) pair (@give) cat @attempt `err at `kind at");
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    const shown = std.mem.trim(u8, display.bytes(), " \n");
    try std.testing.expect(std.mem.endsWith(u8, shown, " domain"));
    const port = try std.fmt.parseInt(u16, shown[0 .. shown.len - " domain".len], 10);
    // The refusal left the listener where it was, so it is still bound.
    try std.testing.expectEqual(Probe.accepted, try probe(port));
}

test "net: a process port is givable too, and dies with the unit it was given to" {
    const fixture_path = try processFixturePath();
    defer allocator.free(fixture_path);
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    const program = try std.fmt.allocPrint(
        allocator,
        "`proc (spawn wait) import {{executable \"{s}\" args (\"block\")}} spawn" ++
            " dup wrap (pop) @give task.await pop (wait) cons @attempt `err at `kind at",
        .{fixture_path},
    );
    defer allocator.free(program);
    // When the child's task scope exits, it joins the process that the child
    // owns. The caller still holds the process value, but that does not allow
    // the caller to start a new operation after the process is closed.
    try runtime.run(program);
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings("io", std.mem.trim(u8, display.bytes(), " \n"));
}

test "net: @give with no ports is @spawn" {
    try support.expectStack("[] (40 2 +) @give task.await `ok at first", "42");
}

test "net: a @give child starts on exactly the given ports, in list order" {
    var runtime: Runtime = .{};
    try runtime.open(.{}, .cooperative);
    defer runtime.close();
    try runtime.run(listen_ephemeral ++ " `a set " ++ listen_ephemeral ++ " `b set" ++
        " a b pair (stack) @give task.await `ok at last a b pair match?");
    var display = try runtime.session.stackDisplay();
    defer display.deinit();
    try std.testing.expectEqualStrings("1", std.mem.trim(u8, display.bytes(), " \n"));
}

test "net: @give bounds its port list before doing any per-port work" {
    // The limit is checked before the elements are scanned, so the whole
    // operation stays inside one scheduler step whatever the caller passes.
    const over = "[1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17] (pop) @give";
    try support.expectStack(
        "(" ++ over ++ ") @attempt `err at `kind at",
        "domain",
    );
    const at_limit = "[1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16] (pop) @give";
    try support.expectStack(
        "(" ++ at_limit ++ ") @attempt `err at `kind at",
        "type",
    );
}

test "net: accepted results publish once and outlive listener closure" {
    for ([_]u32{ 1, 8 }) |workers| {
        var runtime: Runtime = .{};
        try runtime.open(.{ .net = .{
            .max_live_connections = 1,
            .receive_capacity = 1,
            .send_capacity = 1,
        } }, .{ .worker_pool = workers });
        defer runtime.close();
        const port = try listenerPort(&runtime);
        const peer = try Peer.start(port, .{ .write_then_read_until_eof = "in" });
        var joined = false;
        defer if (!joined) {
            runtime.close();
            _ = peer.join();
        };
        try runtime.run("l net.core.accept [] port.begin `x set " ++
            "x port.await x port.await l port.close x port.result `c set " ++
            "x (port.result) cons @attempt `err at `kind at " ++
            "c 1 net.read c 1 net.read cat c [111 107] net.write c port.shutdown x port.close");
        try runtime.expectDisplay("contract [105 110]");
        const observed = peer.join();
        joined = true;
        try expectPeerBytes(observed, "ok");
    }
}

test "net: giving a completed accept transfers provisional result ownership" {
    for ([_]u32{ 1, 8 }) |workers| {
        var runtime: Runtime = .{};
        try runtime.open(.{ .net = .{
            .max_live_connections = 1,
            .receive_capacity = 1,
            .send_capacity = 1,
        } }, .{ .worker_pool = workers });
        defer runtime.close();
        const port = try listenerPort(&runtime);
        const peer = try Peer.start(port, .read_until_eof);
        var joined = false;
        defer if (!joined) {
            runtime.close();
            _ = peer.join();
        };
        try runtime.run("l net.core.accept [] port.begin `x set x port.await " ++
            "x wrap (dup port.result swap port.close dup [7] net.write) @give " ++
            "task.await `ok at first dup type swap (net.peer-address) cons @attempt `err at `kind at l port.shutdown");
        try runtime.expectDisplay("port io");
        const observed = peer.join();
        joined = true;
        // Only an explicit graceful completion guarantees delivery. Here the
        // task scope's exit proves that cleanup happens, and it may discard the
        // accepted byte.
        if (observed.failure) |failure| return failure;
        try std.testing.expect(observed.eof);
    }
}

test "net: discarded accepted results release connection capacity" {
    for ([_]u32{ 1, 8 }) |workers| {
        var runtime: Runtime = .{};
        try runtime.open(.{ .net = .{
            .max_live_connections = 1,
            .receive_capacity = 1,
            .send_capacity = 1,
        } }, .{ .worker_pool = workers });
        defer runtime.close();
        const port = try listenerPort(&runtime);
        for (0..2) |_| {
            const peer = try Peer.start(port, .read_until_eof);
            var joined = false;
            defer if (!joined) {
                runtime.close();
                _ = peer.join();
            };
            try runtime.run("l net.core.accept [] port.begin dup port.await port.close");
            const observed = peer.join();
            joined = true;
            try expectPeerBytes(observed, "");
        }
        try runtime.run("l port.shutdown 1");
        try runtime.expectDisplay("1");
    }
}

test "net: EOF remains stable across endpoint borrows and resource closure" {
    for ([_]u32{ 1, 8 }) |workers| {
        var runtime: Runtime = .{};
        try runtime.open(.{ .net = .{
            .receive_capacity = 1,
            .send_capacity = 1,
        } }, .{ .worker_pool = workers });
        defer runtime.close();
        const port = try listenerPort(&runtime);
        const peer = try Peer.start(port, .connect_then_close);
        var joined = false;
        defer if (!joined) {
            runtime.close();
            _ = peer.join();
        };
        try runtime.run("l net.accept `c set c net.input `r set " ++
            "r 1 stream.read c port.close r 1 stream.read c 1 net.read l port.close");
        try runtime.expectDisplay("[] [] []");
        const observed = peer.join();
        joined = true;
        try expectPeerBytes(observed, "");
    }
}

test "net: configuration and structured quota errors survive full service capacity" {
    var runtime: Runtime = .{};
    try runtime.open(.{ .net = .{ .max_live_listeners = 1, .max_live_connections = 1 } }, .cooperative);
    defer runtime.close();
    const port = try listenerPort(&runtime);
    const peer = try Peer.start(port, .read_until_eof);
    defer {
        runtime.close();
        _ = peer.join();
    }
    try runtime.run("l net.accept `c set");
    try runtime.runError("42 net.listen", .{ .name = "validation at full capacity", .source = "42 net.listen", .kind = "type" });
    try runtime.runError(listen_ephemeral, .{ .name = "structured quota", .source = listen_ephemeral, .kind = "domain", .data = &.{reason("limit")} });
}

test "net: bundled instances keep Session listener quotas independent" {
    var first: Runtime = .{};
    try first.open(.{ .net = .{ .max_live_listeners = 1 } }, .cooperative);
    defer first.close();
    var second: Runtime = .{};
    try second.open(.{ .net = .{ .max_live_listeners = 2 } }, .cooperative);
    defer second.close();
    try first.run(listen_ephemeral ++ " `l set " ++
        "(" ++ listen_ephemeral ++ ") @attempt `err at `data at `reason at `limit match? {kind user msg \"first quota\"} assert");
    try second.run(listen_ephemeral ++ " `a set " ++ listen_ephemeral ++ " `b set a port.close b port.close");
    try first.run("l port.close");
}
