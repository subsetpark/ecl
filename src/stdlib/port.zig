//! Host primitives for the `port` module, and the byte-stream primitives that
//! the `stream` module imports. The primitives open resources, begin and
//! observe exchanges, move bytes and messages through endpoints, and clean up
//! resources and exchanges. They do not depend on how a native library
//! invokes an operation.
const env = @import("../env.zig");
const heap = @import("../heap.zig");
const machine = @import("../machine.zig");
const Value = @import("../value.zig").Value;
const list = @import("../list.zig");
const std = @import("std");
const message = @import("../port_message.zig");
const scheduler = @import("../scheduler.zig");
const bytes = @import("../port_bytes.zig");
const transfer = @import("../port_transfer.zig");
const messages = @import("../port_messages.zig");
const dict = @import("../dict.zig");
const intern = @import("../intern.zig");
const Resource = @import("../port_resource.zig").Resource;
const factories = @import("../port_factory.zig");
const endpoints = @import("../port_endpoint.zig");
const exchanges = @import("../port_exchange.zig");

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\Host primitives for the `port` module, which builds its public words from them.
;

pub const words = [_]env.BuiltinWord{
    .{ .name = "open", .effect = "factory config -- resource", .doc = "Initialize a resource of the factory's registered kind from `config`. The calling task scope owns the resource.", .primitive = open },
    .{ .name = "begin", .effect = "resource operation request -- exchange", .doc = "Begin the operation that `operation` selects on `resource`, with `request` as its parameters, and return the exchange. `request` must fit the structured-value limits.", .primitive = begin },
    .{ .name = "endpoint", .effect = "source selector -- endpoint", .doc = "Return the endpoint of `source` that `selector` selects. The endpoint is borrowed from `source` and permits only the operations of its direction. A source that does not support the endpoint raises `` `domain ``.", .primitive = endpoint },
    .{ .name = "send", .effect = "sender message --", .doc = "Queue `message` on `sender` as one message: the whole message is queued, or none of it is. An empty value is a valid message. `message` must fit the structured-value limits.", .primitive = send },
    .{ .name = "receive", .effect = "receiver -- event", .doc = "Receive the next message as `{kind message value value}`, or `{kind eof}`. Only one receiver may wait on an endpoint at a time; a second receiver raises `` `contract ``.", .primitive = receive },
    .{ .name = "finish", .effect = "endpoint --", .doc = "Finish a writable endpoint. After the writes or sends that it has already accepted are delivered, a byte reader reads the end of input and a message receiver receives `{kind eof}`. Finishing the endpoint again has no effect, and a later write or send raises `` `io ``.", .primitive = finish },
    .{ .name = "cancel", .effect = "exchange --", .doc = "Request cancellation of `exchange`. The exchange's completion can still be awaited afterward.", .primitive = cancel },
    .{ .name = "shutdown", .effect = "resource --", .doc = "Shut `resource` down gracefully, as its kind specifies, and wait until its cleanup has finished. A resource whose kind has no graceful shutdown raises `` `domain ``.", .primitive = shutdown },
    .{ .name = "close", .effect = "resource-or-exchange --", .doc = "Abort a resource or an exchange, and wait until its cleanup has finished. Closing it again has no effect.", .primitive = close },
    .{ .name = "await", .effect = "exchange --", .doc = "Wait until `exchange` completes, without consuming its result or draining its output.", .primitive = awaitExchange },
    .{ .name = "result", .effect = "exchange -- value", .doc = "Wait until `exchange` completes, and claim its result. A result can be claimed only once; a later claim raises `` `contract ``.", .primitive = result },
};

fn endpoint(fiber: *machine.Fiber) machine.MachineError!void {
    var selector = try fiber.popValue();
    defer selector.deinit();
    var source = try fiber.popValue();
    defer source.deinit();
    const capability = endpoints.Selector.fromValue(selector.borrow()) orelse return fiber.typeError("an endpoint selector");
    const item = capability.borrow(source.borrow()) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WrongKind => fiber.typeError("a source of the endpoint selector's issuing kind"),
        error.Unsupported => fiber.fail(.domain, "source does not support this endpoint"),
    };
    try fiber.pushOwned(item);
}

/// Reads at most the requested number of bytes from a readable endpoint
/// (`stream.read`). The byte-stream primitives belong to the `stream` module,
/// and `port` keeps the resource and exchange words. The byte-stream
/// primitives are defined here because they use the same endpoint and
/// transfer code as the message words.
pub fn read(fiber: *machine.Fiber) machine.MachineError!void {
    var maximum = try fiber.popValue();
    defer maximum.deinit();
    if (maximum.borrow() != .int) return fiber.typeError("a positive byte count");
    if (maximum.borrow().int <= 0) return fiber.fail(.domain, "stream.read count must be positive");
    var item = try fiber.popValue();
    errdefer item.deinit();
    const backend = ReadBackend.fromValue(item.borrow()) orelse return fiber.typeError("a readable byte endpoint");
    backend.beginRead() catch return fiber.fail(.contract, "endpoint already has a pending reader");
    errdefer backend.endRead();
    const buffer = try fiber.allocator.alloc(u8, @min(@as(usize, @intCast(maximum.borrow().int)), backend.readCapacity()));
    errdefer fiber.allocator.free(buffer);
    const driver = try fiber.allocator.create(ReadDriver);
    driver.* = .{ .allocator = fiber.allocator, .port = item.take(), .backend = backend, .buffer = buffer };
    fiber.adoptDriver(driver);
}

/// Reads the bytes through the next newline (`stream.read-line`). The driver
/// reads one transport chunk at a time into the endpoint's read-ahead buffer,
/// and the bytes that follow the newline stay in that buffer for the next
/// read. At the end of input, the rest of the stream is the line. Because
/// every other line ends with a newline, the result is `[]` only at the end
/// of input.
pub fn readLine(fiber: *machine.Fiber) machine.MachineError!void {
    var item = try fiber.popValue();
    errdefer item.deinit();
    const backend = ReadBackend.fromValue(item.borrow()) orelse return fiber.typeError("a readable byte endpoint");
    backend.beginRead() catch return fiber.fail(.contract, "endpoint already has a pending reader");
    errdefer backend.endRead();
    const driver = try fiber.allocator.create(LineReadDriver);
    driver.* = .{ .allocator = fiber.allocator, .port = item.take(), .backend = backend };
    fiber.adoptDriver(driver);
}

const LineReadDriver = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .self_owned;
    /// The most bytes that one step requests from the transport. A pipe
    /// returns the bytes it has available, and a file returns this many
    /// unless it reaches the end.
    const chunk: usize = 64 * 1024;
    allocator: std.mem.Allocator,
    port: Value,
    backend: ReadBackend,
    scanned: usize = 0,
    state: union(enum) {
        reading,
        materializing: struct { line: []u8, materializer: list.ByteListMaterializer },
        complete,
    } = .reading,

    pub fn deinit(self: *LineReadDriver, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        switch (self.state) {
            .materializing => |*building| {
                building.materializer.retire(releases);
                allocator.free(building.line);
            },
            .reading, .complete => {},
        }
        self.backend.endRead();
        releases.releaseValue(self.port);
    }

    fn take(self: *LineReadDriver, count: usize) error{OutOfMemory}!void {
        const line = try self.allocator.dupe(u8, self.backend.reader.buffered()[0..count]);
        self.backend.reader.consume(count);
        self.state = .{ .materializing = .{ .line = line, .materializer = .init(self.allocator, line) } };
    }

    pub fn advance(fiber: *machine.Fiber, self: *LineReadDriver) machine.MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        while (self.state == .reading) {
            const waiting = self.backend.reader.buffered();
            if (std.mem.indexOfScalarPos(u8, waiting, self.scanned, '\n')) |newline| {
                try self.take(newline + 1);
                break;
            }
            self.scanned = waiting.len;
            switch (try self.backend.fill(fiber, @min(chunk, self.backend.readCapacity()))) {
                .pending => {
                    try fiber.park(.{ .external = self.backend.readSource() });
                    return .{ .yielded = .park };
                },
                .eof => {
                    try self.take(waiting.len);
                    break;
                },
                .data => |count| if (work.take(count) < count or work.exhausted()) return .stepped,
            }
        }
        return switch (try self.state.materializing.materializer.advance(work)) {
            .pending => .stepped,
            .complete => |line| complete: {
                self.state.materializing.materializer.deinit();
                self.allocator.free(self.state.materializing.line);
                self.state = .complete;
                break :complete .{ .output = line };
            },
        };
    }
};

const ReadDriver = transfer.ReadDriver(ReadBackend);
const ReadBackend = struct {
    reader: *endpoints.Reader,

    fn fromValue(item: Value) ?ReadBackend {
        const capability = endpoints.Endpoint.fromValue(item) orelse return null;
        return .{ .reader = capability.reader() orelse return null };
    }
    fn beginRead(self: ReadBackend) error{Busy}!void {
        return self.reader.beginRead();
    }
    fn readCapacity(self: ReadBackend) usize {
        return self.reader.readCapacity();
    }
    pub fn endRead(self: ReadBackend) void {
        self.reader.endRead();
    }
    pub fn readSource(self: ReadBackend) @import("../external.zig").ReadinessSource {
        return self.reader.readSource();
    }
    pub fn read(self: ReadBackend, fiber: *machine.Fiber, buffer: []u8) machine.MachineError!transfer.ReadProgress {
        return switch (self.reader.read(buffer)) {
            .pending => .pending,
            .eof => .eof,
            .data => |count| .{ .data = count },
            .failed => |failure| transportFailure(fiber, failure),
        };
    }
    fn fill(self: ReadBackend, fiber: *machine.Fiber, max: usize) machine.MachineError!transfer.ReadProgress {
        return switch (try self.reader.fill(max)) {
            .pending => .pending,
            .eof => .eof,
            .data => |count| .{ .data = count },
            .failed => |failure| transportFailure(fiber, failure),
        };
    }
};

pub fn write(fiber: *machine.Fiber) machine.MachineError!void {
    var input = try fiber.popValue();
    errdefer input.deinit();
    if (input.borrow() != .list) return fiber.typeError("a byte list");
    if (input.borrow().list.length() > 0 and input.borrow().isString())
        return fiber.typeError("a byte list; encode text with io.write");
    var item = try fiber.popValue();
    errdefer item.deinit();
    const capability = endpoints.Endpoint.fromValue(item.borrow()) orelse return fiber.typeError("a writable byte endpoint");
    const writer = capability.writer() orelse return fiber.typeError("a writable byte endpoint");
    const permit = writer.beginWrite() catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Finished => fiber.fail(.io, "endpoint input is finished"),
    };
    errdefer permit.cancel();
    const driver = try fiber.allocator.create(WriteDriver);
    driver.* = .init(fiber.allocator, item.take(), input.take(), .{}, permit);
    fiber.adoptDriver(driver);
}

const WriteDriver = transfer.WriteDriver(WriteBackend);
const WriteBackend = struct {
    pub const WritePermit = *endpoints.WritePermit;
    pub const invalid_byte_message = "stream.write contains a value outside 0...255";
    pub fn write(_: WriteBackend, fiber: *machine.Fiber, permit: WritePermit, buffer: []const u8) machine.MachineError!transfer.WriteProgress {
        return switch (permit.write(buffer)) {
            .pending => .pending,
            .written => |count| .{ .written = count },
            .failed => |failure| transportFailure(fiber, failure),
        };
    }
};

pub fn finish(fiber: *machine.Fiber) machine.MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    const capability = endpoints.Endpoint.fromValue(item.borrow()) orelse return fiber.typeError("a writable endpoint");
    if (capability.writer()) |writer| writer.finish() else if (capability.sender()) |queue| queue.finish() else return fiber.typeError("a writable endpoint");
}

fn send(fiber: *machine.Fiber) machine.MachineError!void {
    var input = try fiber.popValue();
    defer input.deinit();
    var endpoint_value = try fiber.popValue();
    defer endpoint_value.deinit();
    const capability = endpoints.Endpoint.fromValue(endpoint_value.borrow()) orelse return fiber.typeError("a message sender");
    const queue = capability.sender() orelse return fiber.typeError("a message sender");
    const driver = try fiber.allocator.create(SendDriver);
    errdefer fiber.allocator.destroy(driver);
    const validating = try message.Message.create(fiber.allocator, input.borrow(), .{});
    driver.* = .{ .endpoint = endpoint_value.take(), .queue = queue, .state = .{ .validating = validating } };
    fiber.adoptDriver(driver);
}

const SendDriver = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .self_owned;
    endpoint: Value,
    queue: *messages.Queue,
    state: union(enum) { validating: *message.Message, ready: *messages.Envelope, consumed },

    pub fn deinit(self: *SendDriver, releases: *heap.ReleaseDomain, _: std.mem.Allocator) void {
        switch (self.state) {
            .validating => |input| input.retire(releases),
            .ready => |input| input.release(),
            .consumed => {},
        }
        releases.releaseValue(self.endpoint);
    }
    pub fn advance(fiber: *machine.Fiber, self: *SendDriver) machine.MachineError!machine.WorkProgress {
        if (self.state == .validating) {
            const input = self.state.validating;
            const progress = input.advance(fiber.workBudget()) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidValue => fiber.typeError("a structured message without executable words, tasks, or modules"),
                error.Overflow => fiber.fail(.overflow, "port message exceeds its structured value limits"),
            };
            if (progress == .pending) return .stepped;
            const envelope = try self.queue.envelope(input.validated().?);
            self.state = .{ .ready = envelope };
            input.retire(fiber.releases);
        }
        switch (self.queue.send(self.state.ready)) {
            .accepted => {
                self.state = .consumed;
                return .completed;
            },
            .pending => |source| try fiber.park(.{ .external = source }),
            .overflow => return fiber.fail(.overflow, "message exceeds the resource queue byte budget"),
            .failed => |failure| return transportFailure(fiber, failure),
        }
        return fiber.afterStep();
    }
};

fn receive(fiber: *machine.Fiber) machine.MachineError!void {
    var endpoint_value = try fiber.popValue();
    defer endpoint_value.deinit();
    const capability = endpoints.Endpoint.fromValue(endpoint_value.borrow()) orelse return fiber.typeError("a message receiver");
    const queue = capability.receiver() orelse return fiber.typeError("a message receiver");
    queue.beginRead() catch return fiber.fail(.contract, "endpoint already has a pending receiver");
    errdefer queue.endRead();
    const driver = try fiber.allocator.create(ReceiveDriver);
    driver.* = .{ .endpoint = endpoint_value.take(), .queue = queue };
    fiber.adoptDriver(driver);
}

const ReceiveDriver = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .self_owned;
    endpoint: Value,
    queue: *messages.Queue,
    pub fn deinit(self: *ReceiveDriver, releases: *heap.ReleaseDomain, _: std.mem.Allocator) void {
        self.queue.endRead();
        releases.releaseValue(self.endpoint);
    }
    const Preparation = struct {
        pub const Error = machine.MachineError;
        fiber: *machine.Fiber,
        pub fn prepare(self: *@This(), value: Value) Error!Value {
            return dict.fromUniquePairs(self.fiber.allocator, self.fiber.releases, &.{
                .{ .{ .symbol = .{ .name = try intern.intern("kind") } }, .{ .symbol = .{ .name = try intern.intern("message") } } },
                .{ .{ .symbol = .{ .name = try intern.intern("value") } }, value },
            });
        }
        pub fn release(self: *@This(), value: Value) void {
            self.fiber.releases.releaseValue(value);
        }
    };
    pub fn advance(fiber: *machine.Fiber, self: *ReceiveDriver) machine.MachineError!machine.WorkProgress {
        const scope = try callingScope(fiber);
        const output = try fiber.reserveStack(1);
        var preparation: Preparation = .{ .fiber = fiber };
        const delivery = self.queue.receive(scope, &preparation) catch |err| return switch (err) {
            error.ScopeClosing => publicationFailure(fiber, error.ScopeClosing),
            error.Overflow => publicationFailure(fiber, error.Overflow),
            else => |failure| failure,
        };
        switch (delivery) {
            .pending => try fiber.park(.{ .external = self.queue.source() }),
            .failed => |failure| return transportFailure(fiber, failure),
            .eof => return output.output(try dict.fromUniquePairs(fiber.allocator, fiber.releases, &.{.{ .{ .symbol = .{ .name = try intern.intern("kind") } }, .{ .symbol = .{ .name = try intern.intern("eof") } } }})),
            .message => |event| return output.output(event),
        }
        return fiber.afterStep();
    }
};

fn open(fiber: *machine.Fiber) machine.MachineError!void {
    try startRequest(fiber, .factory);
}

fn begin(fiber: *machine.Fiber) machine.MachineError!void {
    try startRequest(fiber, .operation_selector);
}

fn startRequest(fiber: *machine.Fiber, comptime role: @import("../value.zig").PortVariant) machine.MachineError!void {
    var input = try fiber.popValue();
    defer input.deinit();
    var capability = try fiber.popValue();
    defer capability.deinit();
    const factory: ?*factories.Factory = if (role == .factory) factories.Factory.fromValue(capability.borrow()) else null;
    const operation_selector: ?*exchanges.Selector = if (role == .operation_selector) exchanges.Selector.fromValue(capability.borrow()) else null;
    if (factory == null and operation_selector == null)
        return fiber.typeError(if (role == .factory) "a factory" else "an operation selector");
    var resource: ?heap.OwnedValue = if (role == .operation_selector) try fiber.popValue() else null;
    defer if (resource) |*owned| owned.deinit();
    if (role == .operation_selector) {
        if (!operation_selector.?.accepts(resource.?.borrow())) return fiber.typeError("a resource of the selector's issuing kind");
    }
    const driver = try fiber.allocator.create(Request);
    errdefer fiber.allocator.destroy(driver);
    const validated = try message.Message.create(fiber.allocator, input.borrow(), if (role == .factory) factory.?.messageLimits() else operation_selector.?.messageLimits());
    driver.* = .{
        .capability = capability.take(),
        .kind = if (role == .operation_selector)
            .{ .operation = .{ .resource = resource.?.take(), .selector = operation_selector.? } }
        else
            .{ .factory = factory.? },
        .message = validated,
    };
    fiber.adoptDriver(driver);
}

const Request = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .self_owned;
    capability: Value,
    kind: union(enum) {
        factory: *factories.Factory,
        operation: struct { resource: Value, selector: *exchanges.Selector },
    },
    message: *message.Message,
    state: union(enum) { validating, ready, preparing: *factories.Opening, opening: Value, failed_open: struct { resource: Value, failure: @import("../port_error_data.zig").Observation }, consumed } = .validating,

    pub fn deinit(self: *Request, releases: *heap.ReleaseDomain, _: std.mem.Allocator) void {
        const pending: ?Value = switch (self.state) {
            .opening => |item| item,
            .failed_open => |failed| failed.resource,
            .preparing, .validating, .ready, .consumed => null,
        };
        if (pending) |item| {
            Resource.fromValue(item).?.close();
            releases.releaseValue(item);
        }
        if (self.state == .preparing) self.state.preparing.release();
        self.message.retire(releases);
        releases.releaseValue(self.capability);
        switch (self.kind) {
            .operation => |operation| releases.releaseValue(operation.resource),
            .factory => {},
        }
    }

    pub fn advance(fiber: *machine.Fiber, self: *Request) machine.MachineError!machine.WorkProgress {
        if (self.state == .validating) {
            const progress = self.message.advance(fiber.workBudget()) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidValue => fiber.fail(.type, "port messages cannot contain executable words, tasks, or modules"),
                error.Overflow => fiber.fail(.overflow, "port message exceeds its structured value limits"),
            };
            if (progress == .pending) return .stepped;
            self.state = .ready;
        }
        if (self.state == .preparing) {
            const opening = self.state.preparing;
            switch (try opening.advance(fiber.workBudget())) {
                .yielded => {},
                .pending => |source| try fiber.park(.{ .external = source }),
                .failed => |failure| return factoryFailure(fiber, failure),
                .resource => |item| {
                    self.state = .{ .opening = item };
                    opening.release();
                },
            }
            return fiber.afterStep();
        }
        if (self.state == .failed_open) {
            const failed = self.state.failed_open;
            const resource = Resource.fromValue(failed.resource).?;
            if (!resource.joined()) {
                try fiber.park(.{ .external = resource.source() });
                return .{ .yielded = .park };
            }
            return fiber.failWithErrorData(failed.failure);
        }
        if (self.state == .opening) {
            const item = self.state.opening;
            const resource = Resource.fromValue(item).?;
            switch (resource.initialization()) {
                .pending => |source| {
                    try fiber.park(.{ .external = source });
                    return .{ .yielded = .park };
                },
                .failed => |failure| {
                    resource.close();
                    self.state = .{ .failed_open = .{ .resource = item, .failure = failure } };
                    return .stepped;
                },
                .ready => {
                    const output = try fiber.reserveStack(1);
                    self.state = .consumed;
                    return output.output(item);
                },
            }
        }
        const scope = try callingScope(fiber);
        switch (self.kind) {
            .operation => |request| {
                const output = try fiber.reserveStack(1);
                switch (request.selector.begin(request.resource, scope, self.message.validated().?) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.ScopeClosing => fiber.fail(.cancelled, "port scope is closing"),
                    error.WrongKind => fiber.typeError("a resource of the selector's issuing kind"),
                }) {
                    .exchange => |exchange| {
                        self.state = .consumed;
                        return output.output(exchange);
                    },
                    .pending => |source| try fiber.park(.{ .external = source }),
                    .closed => return fiber.fail(.io, "resource is closed"),
                    .unsupported => return fiber.fail(.domain, "operation lane is unavailable"),
                }
            },
            .factory => |factory| switch (try factory.open(.{ .scope = scope }, self.message.validated().?)) {
                .resource => |item| self.state = .{ .opening = item },
                .opening => |opening| self.state = .{ .preparing = opening },
                .failed => |failure| return factoryFailure(fiber, failure),
            },
        }
        return fiber.afterStep();
    }
};

fn factoryFailure(fiber: *machine.Fiber, failure: factories.Failure) machine.MachineError {
    return fiber.failWithErrorData(failure);
}
fn transportFailure(fiber: *machine.Fiber, failure: bytes.Failure) machine.MachineError {
    return switch (failure) {
        .out_of_memory => error.OutOfMemory,
        .report => |report| fiber.fail(report.kind, report.message[0..report.len]),
    };
}

fn cancel(fiber: *machine.Fiber) machine.MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    const exchange = exchanges.Exchange.fromValue(item.borrow()) orelse return fiber.typeError("an exchange");
    exchange.cancel();
}

fn shutdown(fiber: *machine.Fiber) machine.MachineError!void {
    var item = try fiber.popValue();
    errdefer item.deinit();
    const resource = Resource.fromValue(item.borrow()) orelse return fiber.typeError("a resource");
    try fiber.startDriver(Observe{ .owner = .init(item.take()), .target = .{ .resource = resource }, .mode = .shutdown });
}

fn close(fiber: *machine.Fiber) machine.MachineError!void {
    var item = try fiber.popValue();
    errdefer item.deinit();
    if (endpoints.Endpoint.fromValue(item.borrow())) |capability| {
        if (!capability.closable()) return fiber.typeError("a resource or exchange; a borrowed endpoint closes with its source");
        try fiber.startDriver(CloseEndpoint{ .owner = .init(item.take()), .endpoint = capability });
        return;
    }
    const target: Target = if (exchanges.Exchange.fromValue(item.borrow())) |exchange|
        .{ .exchange = exchange }
    else if (Resource.fromValue(item.borrow())) |resource|
        .{ .resource = resource }
    else
        return fiber.typeError("a resource or exchange");
    try fiber.startDriver(Observe{
        .owner = .init(item.take()),
        .target = target,
        .mode = .close,
    });
}

/// The driver that closes an endpoint that is its own resource. The driver
/// first requests the close, and then it parks until the endpoint's cleanup
/// has finished, as closing a resource does.
const CloseEndpoint = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    owner: heap.Owned(Value),
    endpoint: *endpoints.Endpoint,
    requested: bool = false,

    pub fn advance(fiber: *machine.Fiber, self: *CloseEndpoint) machine.MachineError!machine.WorkProgress {
        if (!self.requested) {
            self.endpoint.close();
            self.requested = true;
        }
        if (!self.endpoint.closeJoined()) {
            try fiber.park(.{ .external = self.endpoint.closeSource() });
            return .{ .yielded = .park };
        }
        return .completed;
    }
};

fn awaitExchange(fiber: *machine.Fiber) machine.MachineError!void {
    return observe(fiber, .observe);
}

fn result(fiber: *machine.Fiber) machine.MachineError!void {
    return observe(fiber, .claim);
}

fn observe(fiber: *machine.Fiber, mode: Observe.Mode) machine.MachineError!void {
    var item = try fiber.popValue();
    errdefer item.deinit();
    const exchange = exchanges.Exchange.fromValue(item.borrow()) orelse return fiber.typeError("an exchange");
    try fiber.startDriver(Observe{
        .owner = .init(item.take()),
        .target = .{ .exchange = exchange },
        .mode = mode,
    });
}

const Target = union(enum) { resource: *Resource, exchange: *exchanges.Exchange };
const Observe = struct {
    const Mode = enum { observe, close, shutdown, claim };
    pub const ownership: heap.DriverOwnership = .fields;
    owner: heap.Owned(Value),
    target: Target,
    mode: Mode,

    pub fn advance(fiber: *machine.Fiber, self: *Observe) machine.MachineError!machine.WorkProgress {
        switch (self.target) {
            .resource => |resource| {
                if (self.mode == .shutdown) {
                    switch (resource.shutdown()) {
                        .pending => {},
                        .ready => return .completed,
                        .unsupported => return fiber.fail(.domain, "resource does not support graceful shutdown"),
                        .failed => |failure| return transportFailure(fiber, failure),
                    }
                } else {
                    resource.close();
                    if (resource.joined()) return .completed;
                }
                try fiber.park(.{ .external = resource.source() });
            },
            .exchange => |exchange| {
                if (self.mode == .close) {
                    exchange.close();
                    if (exchange.closed()) return .completed;
                    try fiber.park(.{ .external = exchange.source(.cleanup) });
                } else if (self.mode == .claim) {
                    const output = try fiber.reserveStack(1);
                    switch (exchange.claimResult(try callingScope(fiber)) catch |err| return publicationFailure(fiber, err)) {
                        .pending => try fiber.park(.{ .external = exchange.source(.completion) }),
                        .value => |item| return output.output(item),
                        .claimed => return fiber.fail(.contract, "exchange result has already been claimed"),
                        .cancelled => return fiber.fail(.cancelled, "exchange was cancelled"),
                        .failed => |failure| return fiber.failWithErrorData(failure),
                    }
                } else switch (exchange.completion()) {
                    .pending => try fiber.park(.{ .external = exchange.source(.completion) }),
                    .ready => return .completed,
                    .cancelled => return fiber.fail(.cancelled, "exchange was cancelled"),
                    .failed => |failure| return fiber.failWithErrorData(failure),
                }
            },
        }
        return fiber.afterStep();
    }
};

fn callingScope(fiber: *machine.Fiber) machine.MachineError!*scheduler.TaskScope {
    return fiber.scheduling().scope;
}
fn publicationFailure(fiber: *machine.Fiber, err: error{ OutOfMemory, ScopeClosing, Overflow }) machine.MachineError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ScopeClosing => fiber.fail(.cancelled, "port scope is closing"),
        error.Overflow => fiber.fail(.overflow, "too many resource owners in one port publication"),
    };
}
