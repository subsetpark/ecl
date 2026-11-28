//! The Session's HTTP client service. Each request runs on a controller
//! thread. A scheduler worker never awaits or cancels an I/O future; only the
//! controller that created the future does.
const std = @import("std");
const heap = @import("heap.zig");
const external = @import("external.zig");
const scheduler = @import("scheduler.zig");
const controllers = @import("port_controller.zig");
const transport = @import("port_bytes.zig");
const machine = @import("machine.zig");
pub const Failure = transport.Failure;
pub const Field = struct { name: []u8, value: []u8 };
pub const Input = struct {
    url: []u8,
    body: ?[]u8 = null,
    fields: std.ArrayList(Field) = .empty,

    /// Frees at most one field per call, and returns whether the input is
    /// completely freed. After it returns true, the input must not be used.
    pub fn retire(self: *Input, allocator: std.mem.Allocator) bool {
        if (!retireFields(&self.fields, allocator)) return false;
        if (self.body) |body| allocator.free(body);
        allocator.free(self.url);
        return true;
    }
};
pub const Response = struct {
    request: Input,
    status: u16 = 0,
    fields: std.ArrayList(Field) = .empty,
    body: std.ArrayList(u8) = .empty,

    /// Frees at most one owned field per call, and returns whether the
    /// response is completely freed. After it returns true, the response must
    /// not be used. Both a failed request and the fiber that converts a
    /// successful response into values use this function.
    pub fn retire(self: *Response, allocator: std.mem.Allocator) bool {
        if (!retireFields(&self.fields, allocator)) return false;
        if (!self.request.retire(allocator)) return false;
        self.body.deinit(allocator);
        return true;
    }
};
fn retireFields(fields: *std.ArrayList(Field), allocator: std.mem.Allocator) bool {
    if (fields.pop()) |field| {
        allocator.free(field.name);
        allocator.free(field.value);
        return false;
    }
    fields.deinit(allocator);
    fields.* = .empty;
    return true;
}
pub const Limits = struct {
    live_requests: usize = 16,
    deadline_ms: u63 = 30_000,
    target_bytes: usize = 16 * 1024,
    outbound_bytes: usize = 16 * 1024 * 1024,
    encoded_bytes: usize = 64 * 1024 * 1024,
    decoded_bytes: usize = 64 * 1024 * 1024,
    header_bytes: usize = 64 * 1024,
    header_fields: usize = 256,
    transport_bytes: usize = 64 * 1024,
    scratch_bytes: usize = 16 * 1024 * 1024,

    fn validate(self: Limits) error{InvalidConfig}!void {
        if (self.live_requests == 0 or self.live_requests > 256 or self.deadline_ms == 0 or
            self.target_bytes == 0 or self.target_bytes > 16 * 1024 or
            self.outbound_bytes > 16 * 1024 * 1024 or self.encoded_bytes > 64 * 1024 * 1024 or
            self.decoded_bytes > 64 * 1024 * 1024 or self.header_bytes == 0 or self.header_bytes > 64 * 1024 or
            self.header_fields == 0 or self.header_fields > 256 or self.transport_bytes == 0 or
            self.transport_bytes > 64 * 1024 or self.scratch_bytes == 0 or
            self.scratch_bytes > 16 * 1024 * 1024) return error.InvalidConfig;
    }
};
const Service = struct {
    host: *const heap.HostCleanup,
    io: std.Io,
    trust: ?machine.TlsTrust,
    limits: Limits,
    executor: *controllers.Owner,
    live: std.atomic.Value(usize) = .init(0),
    fn owner(self: *Service) *Owner {
        return @ptrCast(self);
    }
};
pub const Owner = opaque {
    fn state(self: *Owner) *Service {
        return @ptrCast(@alignCast(self));
    }
    pub fn init(host: *const heap.HostCleanup, io: std.Io, trust: ?machine.TlsTrust, limits: Limits) !*Owner {
        try limits.validate();
        const service = try host.allocator().create(Service);
        errdefer host.allocator().destroy(service);
        service.* = .{ .host = host, .io = io, .trust = trust, .limits = limits, .executor = try controllers.Owner.init(host.allocator(), limits.live_requests + 1) };
        return service.owner();
    }
    pub fn access(self: *Owner) *Access {
        return @ptrCast(self);
    }
    /// Destroys the service. Before this call, every task scope must have shut
    /// down and every driver must have been retired.
    pub fn deinit(self: *Owner) void {
        const service = self.state();
        service.executor.deinit();
        std.debug.assert(service.live.load(.acquire) == 0);
        service.host.allocator().destroy(service);
    }
};
pub const Access = opaque {
    fn state(self: *Access) *Service {
        return @ptrCast(@alignCast(self));
    }
    pub fn limits(self: *Access) Limits {
        return self.state().limits;
    }
    pub fn admit(self: *Access) error{ OutOfMemory, Overflow }!*Request {
        const service = self.state();
        var live = service.live.load(.acquire);
        while (true) {
            if (live == service.limits.live_requests) return error.Overflow;
            live = service.live.cmpxchgWeak(live, live + 1, .acq_rel, .acquire) orelse break;
        }
        errdefer _ = service.live.fetchSub(1, .acq_rel);
        const allocator = service.host.allocator();
        const cell = try allocator.create(Record);
        errdefer allocator.destroy(cell);
        const pair = transport.create(service.host, service.limits.transport_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCapacity => unreachable,
        };
        errdefer pair.pipe.release();
        const group = try Group.init(allocator, service.executor.access(), cell);
        cell.* = .{ .service = service, .allocator = allocator, .pair = pair, .group = group };
        return @ptrCast(cell);
    }
};
const Fault = union(enum) { out_of_memory, overflow, io: anyerror };
const Group = controllers.Group(Record, ?Fault, .{
    .retain = Record.retainReadiness,
    .release = Record.releaseReadiness,
    .retireLocked = Record.retireLocked,
    .ownership = Record.scopeOwnership,
});
const Record = struct {
    service: *Service,
    allocator: std.mem.Allocator,
    pair: transport.Pair,
    group: *Group,
    refs: std.atomic.Value(usize) = .init(1),
    cancelled: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    waits: external.WaitList(Record) = .{},
    ownership: external.Ownership = .provisional,
    phase: union(enum) {
        preparing,
        active: Response,
        joined: struct { response: Response, failure: ?Failure },
        taken,
    } = .preparing,
    method: std.http.Method = .GET,
    /// Whether to send a request without a body again to the `Location` of a
    /// 3xx response, up to the redirect limit.
    follow_redirects: bool = true,
    io_finished: bool = false,
    fn scopeOwnership(self: *Record) *external.Ownership {
        return &self.ownership;
    }
    pub fn retainReadiness(self: *Record) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    pub fn releaseReadiness(self: *Record) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        std.debug.assert(self.phase == .preparing or self.phase == .taken);
        self.group.deinit();
        self.pair.pipe.release();
        _ = self.service.live.fetchSub(1, .acq_rel);
        self.allocator.destroy(self);
    }
    pub fn retainExternalMember(self: *Record) void {
        self.retainReadiness();
    }
    pub fn releaseExternalMember(self: *Record) void {
        self.releaseReadiness();
    }
    pub fn cancelExternalMember(self: *Record, scope: *external.ScopeIdentity) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        if (self.ownership.authorizesCancellation(scope)) self.cancelLocked();
    }
    fn cancelLocked(self: *Record) void {
        self.cancelled.store(true, .release);
        self.pair.pipe.interrupt();
        self.changed.broadcast(blockingIo());
    }
    fn prepare(self: *Record, scope: *scheduler.TaskScope) !void {
        try @import("port_transfer.zig").publishScope(Record, self, scope, Record.scopeOwnership);
    }
    fn rollback(_: *Record) void {}
    fn retireLocked(self: *Record, result: controllers.Outcome(?Fault)) void {
        const failure = switch (result) {
            .aborted => Failure.init(.io, "HTTP controller startup failed"),
            .completed => |fault| if (fault) |f| switch (f) {
                .out_of_memory => Failure.out_of_memory,
                .overflow => Failure.init(.overflow, "HTTP transfer or scratch limit exceeded"),
                .io => |err| Failure.init(.io, @errorName(err)),
            } else null,
        };
        const response = self.phase.active;
        self.phase = .{ .joined = .{ .response = response, .failure = failure } };
        self.pair.pipe.finish();
        self.waits.notifyLocked(self);
    }
    pub fn readyLocked(self: *Record, _: u64) bool {
        return self.phase == .joined;
    }
    pub fn wakeReasonLocked(_: *Record, _: u64) external.Wake {
        return .ready;
    }
    pub fn registerReadiness(self: *Record, key: u64, target: external.WakeTarget) external.RegisterError!external.RegisterResult {
        return external.WaitList(Record).register(self, key, target);
    }
    fn run(_: *controllers.Execution, self: *Record) ?Fault {
        // Only this controller owns the future. Cancellation only signals this
        // controller, and a scheduler worker never operates on the future.
        var future = std.Io.concurrent(self.service.io, Record.exchangeTask, .{self}) catch |err| return .{ .io = err };
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        while (!self.io_finished and !self.cancelled.load(.acquire))
            self.changed.waitUncancelable(blockingIo(), &self.mutex);
        const cancel = self.cancelled.load(.acquire);
        std.Io.Threaded.mutexUnlock(&self.mutex);
        return if (cancel) future.cancel(self.service.io) else future.await(self.service.io);
    }
    fn exchangeTask(self: *Record) ?Fault {
        defer {
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            self.io_finished = true;
            self.changed.broadcast(blockingIo());
            std.Io.Threaded.mutexUnlock(&self.mutex);
        }
        var shield: CancelShield = .{ .parent = self.allocator, .io = self.service.io };
        var scratch: Accounting = .{ .parent = shield.allocator(), .limit = self.service.limits.scratch_bytes };
        self.exchange(shield.allocator(), scratch.allocator()) catch |err| return if (scratch.exhausted)
            .overflow
        else switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.Overflow => .overflow,
            else => .{ .io = err },
        };
        return null;
    }
    /// Performs the HTTP exchange. `owned` allocates what outlives the exchange,
    /// which is the response fields, and `scratch` allocates everything else.
    /// Both allocators run with cancellation blocked (see `CancelShield`).
    fn exchange(self: *Record, owned: std.mem.Allocator, scratch: std.mem.Allocator) !void {
        const limits = self.service.limits;
        const response = &self.phase.active;
        var uri = std.Uri.parse(response.request.url) catch return error.InvalidUrl;
        const extra = try scratch.alloc(std.http.Header, response.request.fields.items.len);
        defer scratch.free(extra);
        for (response.request.fields.items, extra) |field, *header| header.* = .{ .name = field.name, .value = field.value };
        var client: std.http.Client = .{ .allocator = scratch, .io = self.service.io, .read_buffer_size = limits.header_bytes + 8192 };
        defer client.deinit();
        if (self.service.trust) |trust| {
            client.now = trust.now;
            // Relative paths resolve against the working directory. The
            // absolute-only std entry point asserts on a relative path, which
            // would abort the process instead of failing the request.
            try client.ca_bundle.addCertsFromFilePath(scratch, self.service.io, trust.now, std.Io.Dir.cwd(), trust.ca_file);
        }
        const redirect_storage = try scratch.alloc(u8, 8 * 1024);
        defer scratch.free(redirect_storage);
        var redirect_space = redirect_storage;
        var redirects: usize = 0;
        // The caller's headers may contain credentials, so they are sent only
        // to the origin that the caller requested. After the first redirect to
        // another origin, they are dropped for the rest of the chain. A
        // redirect from https to http is refused.
        const origin_uri = uri;
        var send_headers = true;
        var secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        var method = self.method;
        var encoded: usize = 0;
        var decoded: usize = 0;
        var header_bytes: usize = 0;
        var header_fields: usize = 0;
        while (true) {
            if (self.cancelled.load(.acquire)) return error.Canceled;
            var request = try client.request(method, uri, .{ .redirect_behavior = .unhandled, .extra_headers = if (send_headers) extra else &.{} });
            defer request.deinit();
            if (method.requestHasBody()) {
                const payload = response.request.body orelse &.{};
                request.transfer_encoding = .{ .content_length = payload.len };
                var body = try request.sendBodyUnflushed(&.{});
                try body.writer.writeAll(payload);
                try body.end();
                try request.connection.?.flush();
            } else try request.sendBodiless();
            var head = request.receiveHead(&.{}) catch |err| switch (err) {
                error.HttpHeadersOversize => return error.Overflow,
                else => return err,
            };
            response.status = @backingInt(head.head.status);
            const status = head.head.status;
            // A request with a body is never sent again, so its 3xx response is
            // the final response.
            const redirect = self.follow_redirects and !method.requestHasBody() and
                status.class() == .redirect and status != .not_modified;
            const status_end = std.mem.indexOf(u8, head.head.bytes, "\r\n") orelse return error.HttpHeadersInvalid;
            const field_bytes = head.head.bytes.len - status_end - 4;
            if (field_bytes > limits.header_bytes - header_bytes) return error.Overflow;
            header_bytes += field_bytes;
            var iterator = head.head.iterateHeaders();
            while (iterator.next()) |field| {
                header_fields += 1;
                if (header_fields > limits.header_fields) return error.Overflow;
                if (redirect) continue;
                const name = try owned.dupe(u8, field.name);
                errdefer owned.free(name);
                const text = try owned.dupe(u8, field.value);
                errdefer owned.free(text);
                try response.fields.append(owned, .{ .name = name, .value = text });
            }
            const next_uri: ?std.Uri = if (redirect) blk: {
                if (redirects == 3) return error.TooManyHttpRedirects;
                const location = head.head.location orelse return error.HttpRedirectLocationMissing;
                if (location.len > redirect_space.len) return error.HttpRedirectLocationOversize;
                @memcpy(redirect_space[0..location.len], location);
                break :blk try uri.resolveInPlace(location.len, &redirect_space);
            } else null;
            const next_method: std.http.Method = if (redirect and head.head.status == .see_other) .GET else method;
            const encoding = head.head.content_encoding;
            if (encoding == .compress) return error.UnsupportedCompressionMethod;
            const decompress_buffer = try scratch.alloc(u8, encoding.minBufferCapacity());
            defer scratch.free(decompress_buffer);
            var transfer_buffer: [4096]u8 = undefined;
            var encoded_buffer: [4096]u8 = undefined;
            var counted: CountedReader = .{ .upstream = head.reader(&transfer_buffer), .count = &encoded, .limit = limits.encoded_bytes, .reader = .{ .vtable = &.{ .stream = CountedReader.stream }, .buffer = &encoded_buffer, .seek = 0, .end = 0 } };
            // SAFETY: init fills the selected decompressor before reader use.
            var decompress: std.http.Decompress = undefined;
            const reader = decompress.init(&counted.reader, decompress_buffer, encoding);
            var buffer: [16 * 1024]u8 = undefined;
            while (true) {
                const count = reader.readSliceShort(&buffer) catch |err| {
                    if (counted.exceeded) return error.Overflow;
                    return err;
                };
                if (count == 0) break;
                if (count > limits.decoded_bytes - decoded) return error.Overflow;
                decoded += count;
                if (!redirect) switch (self.pair.controller.writeAll(buffer[0..count], &self.cancelled)) {
                    .complete => {},
                    .cancelled => return error.Canceled,
                    .out_of_memory => return error.OutOfMemory,
                    .failed => return error.WriteFailed,
                };
            }
            // The compressed stream may end before the encoded body does, so
            // the remaining bytes are read and charged too.
            _ = counted.reader.discardRemaining() catch |err| {
                if (counted.exceeded) return error.Overflow;
                return err;
            };
            if (next_uri) |next| {
                const next_secure = std.ascii.eqlIgnoreCase(next.scheme, "https");
                if (secure and !next_secure) return error.HttpRedirectDowngrade;
                secure = next_secure;
                if (!sameOrigin(origin_uri, next)) send_headers = false;
                uri = next;
                method = next_method;
                redirects += 1;
            } else return;
        }
    }
};
fn componentText(component: std.Uri.Component) []const u8 {
    return switch (component) {
        .raw, .percent_encoded => |text| text,
    };
}
fn defaultPort(scheme: []const u8) u16 {
    return if (std.ascii.eqlIgnoreCase(scheme, "https")) 443 else 80;
}
fn sameOrigin(a: std.Uri, b: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    const a_host = if (a.host) |host| componentText(host) else return false;
    const b_host = if (b.host) |host| componentText(host) else return false;
    if (!std.ascii.eqlIgnoreCase(a_host, b_host)) return false;
    return (a.port orelse defaultPort(a.scheme)) == (b.port orelse defaultPort(b.scheme));
}
fn blockingIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Request = opaque {
    fn state(self: *Request) *Record {
        return @ptrCast(@alignCast(self));
    }
    /// Starts the request. This function takes ownership of `input` in every
    /// case, including when startup fails. On failure, retiring the request
    /// rolls it back.
    pub fn start(self: *Request, input: Input, method: std.http.Method, follow_redirects: bool, scope: *scheduler.TaskScope) !void {
        const cell = self.state();
        cell.phase = .{ .active = .{ .request = input } };
        cell.method = method;
        cell.follow_redirects = follow_redirects;
        try cell.group.start(.{scope}, Record.prepare, Record.run, Record.rollback);
    }
    pub fn target(self: *Request) []const u8 {
        return self.state().phase.joined.response.request.url;
    }
    pub fn pipe(self: *Request) *transport.Pipe {
        return self.state().pair.pipe;
    }
    pub fn source(self: *Request) external.ReadinessSource {
        return external.readinessSource(Record, self.state(), 0);
    }
    pub fn result(self: *Request) union(enum) { pending, complete, failed: Failure } {
        const cell = self.state();
        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        defer std.Io.Threaded.mutexUnlock(&cell.mutex);
        return switch (cell.phase) {
            .preparing, .active => .pending,
            .joined => |joined| if (joined.failure) |f| .{ .failed = f } else .complete,
            .taken => unreachable,
        };
    }
    /// Returns the response and transfers ownership of its storage to the
    /// caller. The request must be complete. Completion orders every write to
    /// the response before this read.
    pub fn take(self: *Request) Response {
        const cell = self.state();
        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        defer std.Io.Threaded.mutexUnlock(&cell.mutex);
        std.debug.assert(cell.phase == .joined);
        const response = cell.phase.joined.response;
        cell.phase = .taken;
        return response;
    }
    pub fn cancel(self: *Request) void {
        const cell = self.state();
        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        defer std.Io.Threaded.mutexUnlock(&cell.mutex);
        cell.cancelLocked();
    }
    /// Cancels the request, and then performs one step of cleanup: it returns
    /// false while the request is still active, and frees one owned field per
    /// call after that. When it returns true, the request handle has been
    /// released and must not be used. The request's admission lasts until its
    /// last borrower releases it.
    pub fn retire(self: *Request) bool {
        const cell = self.state();
        self.cancel();
        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        const active = cell.phase == .active;
        std.Io.Threaded.mutexUnlock(&cell.mutex);
        if (active) return false;
        if (cell.phase == .joined) {
            const response = &cell.phase.joined.response;
            if (!response.retire(cell.allocator)) return false;
            cell.phase = .taken;
        }
        cell.releaseReadiness();
        return true;
    }
};
const CountedReader = struct {
    upstream: *std.Io.Reader,
    count: *usize,
    limit: usize,
    exceeded: bool = false,
    reader: std.Io.Reader,
    fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *CountedReader = @fieldParentPtr("reader", reader);
        const remaining = self.limit - self.count.*;
        if (remaining == 0) {
            var probe: [1]u8 = undefined;
            if (try self.upstream.readSliceShort(&probe) == 0) return error.EndOfStream;
            self.exceeded = true;
            return error.ReadFailed;
        }
        const count = try self.upstream.stream(writer, limit.min(.limited(remaining)));
        self.count.* += count;
        return count;
    }
};
/// An allocator that runs every allocator call of the cancelable exchange
/// task with cancellation blocked, so an allocation is never a cancellation
/// point. This is necessary because of the following behaviour of Zig 0.17 on
/// macOS:
///
/// 1. A safety-checked allocator captures a stack trace, and the capture takes
///    a cancelable debug-info lock.
/// 2. The capture discards the `error.Canceled` that the lock may return.
///    Discarding it acknowledges the pending cancellation.
/// 3. As a result, every later syscall of the task is uncancelable, and a
///    request that is blocked on a stalled peer never returns.
///
/// With cancellation blocked during allocation, the cancellation stays
/// pending until the task's next real syscall, which then receives it.
const CancelShield = struct {
    parent: std.mem.Allocator,
    io: std.Io,
    fn allocator(self: *CancelShield) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CancelShield = @ptrCast(@alignCast(raw));
        const previous = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(previous);
        return self.parent.rawAlloc(len, alignment, ra);
    }
    fn resize(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *CancelShield = @ptrCast(@alignCast(raw));
        const previous = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(previous);
        return self.parent.rawResize(bytes, alignment, len, ra);
    }
    fn remap(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *CancelShield = @ptrCast(@alignCast(raw));
        const previous = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(previous);
        return self.parent.rawRemap(bytes, alignment, len, ra);
    }
    fn free(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *CancelShield = @ptrCast(@alignCast(raw));
        const previous = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(previous);
        self.parent.rawFree(bytes, alignment, ra);
    }
};
/// An allocator that counts the scratch bytes in use and refuses allocations
/// beyond `limit`. It records when the limit was the reason for a refusal, so
/// the caller can tell that case apart from the parent allocator running out
/// of memory. No two allocator operations on this state run concurrently.
const Accounting = struct {
    parent: std.mem.Allocator,
    limit: usize,
    used: usize = 0,
    exhausted: bool = false,
    fn allocator(self: *Accounting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn charge(self: *Accounting, old: usize, new: usize) bool {
        if (new > old and new - old > self.limit - self.used) {
            self.exhausted = true;
            return false;
        }
        return true;
    }
    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Accounting = @ptrCast(@alignCast(raw));
        self.exhausted = false;
        if (!self.charge(0, len)) return null;
        const result = self.parent.rawAlloc(len, alignment, ra) orelse return null;
        self.used += len;
        return result;
    }
    fn resize(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Accounting = @ptrCast(@alignCast(raw));
        self.exhausted = false;
        if (!self.charge(bytes.len, len) or !self.parent.rawResize(bytes, alignment, len, ra)) return false;
        self.used = self.used - bytes.len + len;
        return true;
    }
    fn remap(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Accounting = @ptrCast(@alignCast(raw));
        self.exhausted = false;
        if (!self.charge(bytes.len, len)) return null;
        const result = self.parent.rawRemap(bytes, alignment, len, ra) orelse return null;
        self.used = self.used - bytes.len + len;
        return result;
    }
    fn free(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Accounting = @ptrCast(@alignCast(raw));
        self.parent.rawFree(bytes, alignment, ra);
        self.used -= bytes.len;
    }
};

test "http: owner initialization and admission rollback survive allocation failure" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var cleanup = heap.testing.Cleanup.init(allocator);
            defer cleanup.deinit();
            const owner = try Owner.init(cleanup.capability(), std.testing.io, null, .{ .live_requests = 1 });
            defer owner.deinit();
            const request = try owner.access().admit();
            defer _ = request.retire();
            try std.testing.expectError(error.Overflow, owner.access().admit());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "http: independent admission budgets recover after provisional cancellation" {
    var cleanup = heap.testing.Cleanup.init(std.testing.allocator);
    defer cleanup.deinit();
    const first = try Owner.init(cleanup.capability(), std.testing.io, null, .{ .live_requests = 1 });
    defer first.deinit();
    const second = try Owner.init(cleanup.capability(), std.testing.io, null, .{ .live_requests = 1 });
    defer second.deinit();
    for (0..20) |_| {
        const a = try first.access().admit();
        const b = try second.access().admit();
        try std.testing.expectError(error.Overflow, first.access().admit());
        a.cancel();
        try std.testing.expect(a.retire());
        try std.testing.expect(b.retire());
    }
}

test "http: backend accounting distinguishes limits from allocator failure" {
    var failed = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var accounting: Accounting = .{ .parent = failed.allocator(), .limit = 16 };
    const alloc = accounting.allocator();
    const bytes = try alloc.alloc(u8, 16);
    try std.testing.expectError(error.OutOfMemory, alloc.alloc(u8, 1));
    try std.testing.expect(accounting.exhausted);
    alloc.free(bytes);
    failed.fail_index = failed.alloc_index;
    try std.testing.expectError(error.OutOfMemory, alloc.alloc(u8, 1));
    try std.testing.expect(!accounting.exhausted);
}
