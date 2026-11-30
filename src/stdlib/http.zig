//! The internal `http` module: an HTTP client built on `std.http.Client`.
//!
//! The module is implemented with builtin primitives because TLS and sockets
//! require host authority. No ECL program can express that authority, and
//! the native SDK does not provide it on purpose: an external module receives
//! no allocator, no network access, and no state that lasts across a yield.
//! The SDK does not expose this client to native extensions.
//!
//! Each request runs on a controller that the Session owns. Meanwhile, the
//! driver in this file prepares the request values and builds the response
//! values in bounded scheduler steps.
const std = @import("std");
const service = @import("../http_service.zig");
const scheduler = @import("../scheduler.zig");
const value = @import("../value.zig");
const heap = @import("../heap.zig");
const dict = @import("../dict.zig");
const intern = @import("../intern.zig");
const env = @import("../env.zig");
const machine = @import("../machine.zig");
const kernel_storage = @import("../kernel_storage.zig");
const list = @import("../list.zig");
const Value = value.Value;
const Fiber = machine.Fiber;
const MachineError = machine.MachineError;

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\A request yields while it waits for network I/O, even under cooperative scheduling with one
    \\worker. Each call has one 30-second deadline on the monotonic clock, and the deadline covers
    \\preparation, redirects, transfer, and building the response. When the deadline expires, the
    \\call raises `` `timeout ``, and when the task is cancelled, the call raises `` `cancelled ``.
    \\In neither case does it return a partial response.
    \\
    \\The session's internal configuration sets these defaults: 16 live requests; a 16 KiB target
    \\URL; a 16 MiB outbound body; 64 MiB for the encoded inbound body and 64 MiB for the decoded
    \\inbound body; and 64 KiB and 256 occurrences for the supplied request headers, and the same
    \\for the received response headers. Header byte counts include the framing of each field
    \\line. Received whitespace is counted before it is normalized, and repeated fields are counted
    \\before duplicates are removed. All responses in a redirect chain count against the same
    \\inbound limits, and the body limits also apply to chunked and compressed transfers. For each
    \\request, the response transport holds at most 64 KiB, and the backend uses at most 16 MiB of
    \\scratch memory. A request keeps its admission permit until its response has been built and its cleanup
    \\has finished. A request that exceeds a limit raises `` `overflow `` with the target URL in
    \\the error data, and an allocation failure raises `OutOfMemory`. The configuration is
    \\internal, so no request field or command-line option changes it.
;

pub const words = [_]env.BuiltinWord{
    .{
        .name = "send",
        .effect = "request -- response",
        .doc = "Send a complete `http.request` value, and return `{status int, headers dict, body bytes}`. The string fields `` `method `` and `` `target `` (a URL) are required. The optional fields are:\n\n-- `` `headers ``: each value is sent once, in list order.\n-- `` `body ``: sent exactly as given, and only for POST, PUT, or PATCH.\n-- `` `follow-redirects `` (default 1): when 1, `send` follows the `Location` of a 3xx response up to three times; when 0, it returns the 3xx response.\n\nThe request headers are sent only to the origin that the request names. A redirect to another scheme, host, or port drops them, and a redirect from HTTPS to HTTP fails. A POST, PUT, or PATCH request is never redirected, so its 3xx response is returned.",
        .primitive = send,
    },
};

fn send(fiber: *Fiber) MachineError!void {
    const access = fiber.inherited.runtime().http_access;
    const deadline = fiber.scheduling().scheduler.deadlineAfter(access.limits().deadline_ms) catch
        return fiber.fail(.overflow, "HTTP deadline lies beyond the clock's range");
    var request = try fiber.popValue();
    errdefer request.deinit();
    const fields = try requestFields(fiber, request.borrow());
    const requested_method = fields.method orelse return fiber.typeError("a request with a string `method");
    if (requested_method.list.length() > 7)
        return fiber.fail(.domain, "unsupported HTTP request method");
    _ = fields.target orelse return fiber.typeError("a request with a string `target URL");
    const follow_redirects = if (fields.follow_redirects) |flag| flag.int == 1 else true;
    const admitted = access.admit() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow => {
            const failure = fiber.fail(.overflow, "HTTP request capacity exhausted");
            fiber.addErrorPath(fields.target.?);
            return failure;
        },
    };
    errdefer _ = admitted.retire();
    try fiber.startDriver(RequestDriver{
        .admitted = admitted,
        .limits = access.limits(),
        .deadline = deadline,
        .allocator = fiber.allocator,
        // A placeholder. The request driver parses the required `method field
        // and replaces this value before it opens the URL.
        .method = .GET,
        .follow_redirects = follow_redirects,
        .request_value = .init(request.take()),
        .fields = fields,
        .state = .start,
    });
}

const RequestFields = struct {
    method: ?Value = null,
    target: ?Value = null,
    headers: ?Value = null,
    body: ?Value = null,
    params: ?Value = null,
    follow_redirects: ?Value = null,
};

fn requestFields(fiber: *Fiber, request: Value) MachineError!RequestFields {
    if (request != .dict) return fiber.typeError("a request dict");
    if (request.dict.length() > 9)
        return fiber.typeError("a request dict with only recognized fields");
    var fields: RequestFields = .{};
    for (0..@as(usize, @intCast(request.dict.length()))) |index| {
        const key = dict.keyAt(request.dict, index);
        if (key != .symbol) return fiber.typeError("symbol request field names");
        const item = dict.valueAt(request.dict, index);
        const name = intern.get(key.symbol.name);
        if (std.mem.eql(u8, name, "method")) {
            if (!item.isString()) return fiber.typeError("a string request `method");
            fields.method = item;
        } else if (std.mem.eql(u8, name, "target")) {
            if (!item.isString()) return fiber.typeError("a string request `target");
            fields.target = item;
        } else if (std.mem.eql(u8, name, "path") or
            std.mem.eql(u8, name, "query") or
            std.mem.eql(u8, name, "peer"))
        {
            if (!item.isString()) return fiber.typeError("string request `path, `query, and `peer fields");
        } else if (std.mem.eql(u8, name, "headers")) {
            if (item != .dict) return fiber.typeError("a request `headers dict");
            fields.headers = item;
        } else if (std.mem.eql(u8, name, "body")) {
            if (item != .list or item.isString()) return fiber.typeError("a request `body byte list");
            fields.body = item;
        } else if (std.mem.eql(u8, name, "follow-redirects")) {
            if (item != .int or (item.int != 0 and item.int != 1)) return fiber.typeError("a 0 or 1 request `follow-redirects");
            fields.follow_redirects = item;
        } else if (std.mem.eql(u8, name, "params")) {
            if (item != .dict) return fiber.typeError("a request `params dict");
            fields.params = item;
        } else return fiber.typeError("a request dict with only recognized fields");
    }
    return fields;
}

const RequestDriver = struct {
    pub const ownership: heap.DriverOwnership = .bounded_retirement;
    retirement: heap.ReleaseDomain.Retirement = .{},
    allocator: std.mem.Allocator,
    method: std.http.Method,
    follow_redirects: bool,
    admitted: *service.Request,
    limits: service.Limits,
    deadline: scheduler.Deadline,
    request_header_bytes: usize = 0,
    chunks: Chunks = .{},
    request_value: heap.Owned(Value),
    fields: RequestFields,
    state: State,

    const RequestData = service.Input;
    const ExchangeData = service.Response;
    const HeaderBuild = struct {
        exchange: ExchangeData,
        pairs: std.ArrayList(dict.Pair) = .empty,
        index: usize = 0,
    };
    const Results = struct {
        exchange: ExchangeData,
        headers: Value,
        body: Value,
    };
    const State = union(enum) {
        start,
        params: usize,
        method: kernel_storage.StringEncoder,
        url: kernel_storage.StringEncoder,
        request_headers: struct { request: RequestData, index: usize = 0 },
        request_header_name: struct {
            request: RequestData,
            index: usize,
            value_index: usize,
            encoder: kernel_storage.StringEncoder,
        },
        request_header_value: struct {
            request: RequestData,
            index: usize,
            value_index: usize,
            name: []u8,
            encoder: kernel_storage.StringEncoder,
        },
        request_header_append: struct {
            request: RequestData,
            index: usize,
            value_index: usize,
            name: []u8,
            value: []u8,
        },
        request_body: struct {
            request: RequestData,
            index: usize = 0,
        },
        exchange: ExchangeData,
        running,
        body_allocate: ExchangeData,
        body_flatten: struct { exchange: ExchangeData, offset: usize = 0 },
        response_headers: HeaderBuild,
        response_header_name: struct {
            build: HeaderBuild,
            text: kernel_storage.TextMaterializer,
        },
        response_header_value: struct {
            build: HeaderBuild,
            key: Value,
            text: kernel_storage.TextMaterializer,
        },
        response_header_append: struct {
            build: HeaderBuild,
            key: Value,
            value: Value,
        },
        headers_dictionary_prepare: HeaderBuild,
        headers_dictionary: struct {
            build: HeaderBuild,
            dictionary: dict.Materializer,
        },
        release_header_pairs: struct { build: HeaderBuild, headers: Value },
        response_body_bytes: struct {
            exchange: ExchangeData,
            headers: Value,
            bytes: list.ByteListMaterializer,
        },
        finish_response: Results,
        finish_dictionary: struct {
            results: Results,
            dictionary: dict.Materializer,
        },
        output: Results,
        cleanup_pairs: HeaderBuild,
        cleanup_headers: struct { exchange: ExchangeData, headers: Value },
        cleanup_results_headers: Results,
        cleanup_results_body: struct { exchange: ExchangeData, body: Value },
        cleanup_exchange: ExchangeData,
        cleanup_request: RequestData,
        cleanup_request_value,
        cleanup_destroy,
    };

    pub fn advance(fiber: *Fiber, self: *RequestDriver) MachineError!machine.WorkProgress {
        if (self.deadline.reachedBy(fiber.scheduling().scheduler.now())) {
            self.admitted.cancel();
            const failure = fiber.fail(.timeout, "HTTP request deadline expired");
            fiber.addErrorPath(self.fields.target.?);
            return failure;
        }
        switch (self.state) {
            .start => if (self.fields.params != null) {
                self.state = .{ .params = 0 };
            } else self.beginMethod(),
            .params => |*index| {
                const params = self.fields.params.?.dict;
                const count: usize = @intCast(params.length());
                if (index.* == count) {
                    self.beginMethod();
                } else {
                    if (!dict.keyAt(params, index.*).isString() or
                        !dict.valueAt(params, index.*).isString())
                        return fiber.typeError("request `params string names and values");
                    index.* += 1;
                }
            },
            .method => |*encoder| switch (try self.advanceEncoder(fiber, encoder)) {
                .pending => {},
                .complete => |bytes| {
                    encoder.deinit();
                    defer self.allocator.free(bytes);
                    self.method = std.meta.stringToEnum(std.http.Method, bytes) orelse {
                        self.state = .cleanup_request_value;
                        return fiber.fail(.domain, "unsupported HTTP request method");
                    };
                    self.beginUrl();
                },
            },
            .url => |*encoder| switch (try self.advanceEncoder(fiber, encoder)) {
                .pending => {},
                .complete => |bytes| {
                    encoder.deinit();
                    self.state = .{ .request_headers = .{
                        .request = .{ .url = bytes },
                    } };
                },
            },
            .request_headers => |*headers| {
                if (headers.request.fields.capacity == 0)
                    try headers.request.fields.ensureTotalCapacityPrecise(self.allocator, self.limits.header_fields);
                const header_value = self.fields.headers orelse {
                    const request = headers.request;
                    try self.beginBody(fiber, request);
                    return .stepped;
                };
                const header_dict = header_value.dict;
                const count: usize = @intCast(dict.keysOf(header_dict).list.length());
                if (headers.index == count) {
                    const request = headers.request;
                    try self.beginBody(fiber, request);
                } else {
                    const key = dict.keyAt(header_dict, headers.index);
                    if (!key.isString())
                        return fiber.typeError("request header names to be strings");
                    const values = dict.valueAt(header_dict, headers.index);
                    if (values != .list)
                        return fiber.typeError("request header values to be lists of strings");
                    if (values.list.length() == 0) {
                        headers.index += 1;
                        return .stepped;
                    }
                    if (@as(usize, @intCast(values.list.length())) > self.limits.header_fields - headers.request.fields.items.len)
                        return self.overflow(fiber);
                    const request = headers.request;
                    const index = headers.index;
                    self.state = .{ .request_header_name = .{
                        .request = request,
                        .index = index,
                        .value_index = 0,
                        .encoder = .init(self.allocator, key),
                    } };
                }
            },
            .request_header_name => |*header| switch (try self.advanceEncoder(fiber, &header.encoder)) {
                .pending => {},
                .complete => |name| {
                    for (name) |char| if (std.ascii.isUpper(char)) {
                        self.allocator.free(name);
                        return fiber.typeError("lowercased request header names");
                    };
                    const values = dict.valueAt(self.fields.headers.?.dict, header.index).list;
                    const item = list.atUnchecked(.{ .list = values }, header.value_index);
                    if (!item.isString()) {
                        self.allocator.free(name);
                        return fiber.typeError("request header values to be lists of strings");
                    }
                    header.encoder.deinit();
                    const request = header.request;
                    const index = header.index;
                    const value_index = header.value_index;
                    self.state = .{ .request_header_value = .{
                        .request = request,
                        .index = index,
                        .value_index = value_index,
                        .name = name,
                        .encoder = .init(self.allocator, item),
                    } };
                },
            },
            .request_header_value => |*header| switch (try self.advanceEncoder(fiber, &header.encoder)) {
                .pending => {},
                .complete => |value_bytes| {
                    header.encoder.deinit();
                    const request = header.request;
                    const index = header.index;
                    const value_index = header.value_index;
                    const name = header.name;
                    self.state = .{ .request_header_append = .{
                        .request = request,
                        .index = index,
                        .value_index = value_index,
                        .name = name,
                        .value = value_bytes,
                    } };
                },
            },
            .request_header_append => |*header| {
                const count = header.name.len + header.value.len + 4;
                if (count > self.limits.header_bytes - self.request_header_bytes) return self.overflow(fiber);
                self.request_header_bytes += count;
                header.request.fields.appendAssumeCapacity(.{
                    .name = header.name,
                    .value = header.value,
                });
                const request = header.request;
                const values = dict.valueAt(self.fields.headers.?.dict, header.index).list;
                const next_value = header.value_index + 1;
                if (next_value == @as(usize, @intCast(values.length()))) {
                    self.state = .{ .request_headers = .{
                        .request = request,
                        .index = header.index + 1,
                    } };
                } else {
                    const key = dict.keyAt(self.fields.headers.?.dict, header.index);
                    self.state = .{ .request_header_name = .{
                        .request = request,
                        .index = header.index,
                        .value_index = next_value,
                        .encoder = .init(self.allocator, key),
                    } };
                }
            },
            .request_body => |*body| {
                const output = body.request.body.?;
                const end = body.index + fiber.workBudget().take(output.len - body.index);
                while (body.index < end) : (body.index += 1) {
                    const item = list.atUnchecked(self.fields.body.?, body.index);
                    if (item != .int or item.int < 0 or item.int > 255)
                        return fiber.typeError("request `body values to be integers from 0 through 255");
                    output[body.index] = @intCast(item.int);
                }
                if (body.index == output.len) {
                    const request = body.request;
                    self.state = .{ .exchange = .{ .request = request } };
                }
            },
            .exchange => |*exchange_state| {
                const input = exchange_state.request;
                self.state = .running;
                self.admitted.start(input, self.method, self.follow_redirects, fiber.scheduling().scope) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.ScopeClosing => fiber.fail(.cancelled, "HTTP scope is closing"),
                    else => self.failIo(fiber, input.url, @errorName(err)),
                };
            },
            .running => {
                // The driver drains the pipe before it waits for completion. A
                // full pipe only makes the host wait, so it is never a reason
                // to wait for the producer to finish.
                const chunk = try self.chunks.writable(self.allocator);
                switch (self.admitted.pipe().read(chunk.bytes[chunk.len..])) {
                    .data => |count| {
                        chunk.len += count;
                        self.chunks.len += count;
                    },
                    .failed => |failure| return self.failResult(fiber, failure),
                    .pending => try fiber.park(.{ .external_until = .{
                        .source = self.admitted.pipe().readSource(),
                        .deadline = self.deadline,
                    } }),
                    .eof => switch (self.admitted.result()) {
                        .pending => try fiber.park(.{ .external_until = .{ .source = self.admitted.source(), .deadline = self.deadline } }),
                        .failed => |failure| return self.failResult(fiber, failure),
                        .complete => {
                            const response = self.admitted.take();
                            self.state = .{ .body_allocate = response };
                        },
                    },
                }
            },
            .body_allocate => |*exchange_data| {
                const bytes = try self.allocator.alloc(u8, self.chunks.len);
                exchange_data.body = .fromOwnedSlice(bytes);
                const exchange = exchange_data.*;
                self.state = .{ .body_flatten = .{ .exchange = exchange } };
            },
            .body_flatten => |*flatten| {
                if (self.chunks.first) |chunk| {
                    @memcpy(flatten.exchange.body.items[flatten.offset..][0..chunk.len], chunk.bytes[0..chunk.len]);
                    flatten.offset += chunk.len;
                    self.chunks.pop(self.allocator);
                } else {
                    const exchange = flatten.exchange;
                    self.state = .{ .response_headers = .{ .exchange = exchange } };
                }
            },
            .response_headers => |*headers| {
                if (headers.pairs.capacity == 0)
                    try headers.pairs.ensureTotalCapacityPrecise(self.allocator, headers.exchange.fields.items.len);
                if (headers.index == headers.exchange.fields.items.len) {
                    const moved = headers.*;
                    self.state = .{ .headers_dictionary_prepare = moved };
                } else {
                    const fields = headers.exchange.fields.items;
                    // The limit on total encoded header bytes bounds this
                    // comparison pass, even when every occurrence repeats the
                    // same name.
                    for (fields[headers.index + 1 ..]) |later| {
                        if (std.ascii.eqlIgnoreCase(fields[headers.index].name, later.name)) {
                            headers.index += 1;
                            return .stepped;
                        }
                    }
                    const moved = headers.*;
                    self.state = .{ .response_header_name = .{
                        .build = moved,
                        .text = .init(self.allocator, moved.exchange.fields.items[moved.index].name),
                    } };
                }
            },
            .response_header_name => |*header| switch (try header.text.advance(fiber.workBudget())) {
                .pending => {},
                .complete => |key| {
                    header.text.deinit();
                    const build = header.build;
                    self.state = .{ .response_header_value = .{
                        .build = build,
                        .key = key,
                        .text = .init(self.allocator, build.exchange.fields.items[build.index].value),
                    } };
                },
            },
            .response_header_value => |*header| switch (try header.text.advance(fiber.workBudget())) {
                .pending => {},
                .complete => |value_text| {
                    header.text.deinit();
                    const build = header.build;
                    const key = header.key;
                    self.state = .{ .response_header_append = .{
                        .build = build,
                        .key = key,
                        .value = value_text,
                    } };
                },
            },
            .response_header_append => |*header| {
                header.build.pairs.appendAssumeCapacity(.{ header.key, header.value });
                var build = header.build;
                build.index += 1;
                self.state = .{ .response_headers = build };
            },
            .headers_dictionary_prepare => |*headers| {
                const dictionary = try dict.Materializer.init(
                    self.allocator,
                    headers.pairs.items,
                    true,
                );
                const build = headers.*;
                self.state = .{ .headers_dictionary = .{
                    .build = build,
                    .dictionary = dictionary,
                } };
            },
            .headers_dictionary => |*headers| switch (try headers.dictionary.advance(fiber.workBudget())) {
                .pending => {},
                .duplicate_key => unreachable,
                .complete => |built| {
                    headers.dictionary.deinit();
                    const build = headers.build;
                    self.state = .{ .release_header_pairs = .{
                        .build = build,
                        .headers = built,
                    } };
                },
            },
            .release_header_pairs => |*release| {
                if (release.build.pairs.pop()) |pair| {
                    fiber.releases.releaseValue(pair[0]);
                    fiber.releases.releaseValue(pair[1]);
                    return .stepped;
                }
                release.build.pairs.deinit(self.allocator);
                const exchange_data = release.build.exchange;
                const built = release.headers;
                self.state = .{ .response_body_bytes = .{
                    .exchange = exchange_data,
                    .headers = built,
                    .bytes = .init(self.allocator, exchange_data.body.items),
                } };
            },
            .response_body_bytes => |*body| switch (try body.bytes.advance(fiber.workBudget())) {
                .pending => {},
                .complete => |built| {
                    body.bytes.deinit();
                    const exchange_data = body.exchange;
                    const headers = body.headers;
                    self.state = .{ .finish_response = .{
                        .exchange = exchange_data,
                        .headers = headers,
                        .body = built,
                    } };
                },
            },
            .finish_response => |*results| {
                const status_key = try intern.intern("status");
                const headers_key = try intern.intern("headers");
                const body_key = try intern.intern("body");
                const pairs = [_]dict.Pair{
                    .{ .{ .symbol = .{ .name = status_key } }, .{ .int = @intCast(results.exchange.status) } },
                    .{ .{ .symbol = .{ .name = headers_key } }, results.headers },
                    .{ .{ .symbol = .{ .name = body_key } }, results.body },
                };
                const dictionary = try dict.Materializer.init(self.allocator, &pairs, true);
                const moved = results.*;
                self.state = .{ .finish_dictionary = .{
                    .results = moved,
                    .dictionary = dictionary,
                } };
            },
            .finish_dictionary => |*finish| switch (try finish.dictionary.advance(fiber.workBudget())) {
                .pending => {},
                .duplicate_key => return fiber.fail(.domain, "http response keys collided"),
                .complete => |built| {
                    finish.dictionary.deinit();
                    const results = finish.results;
                    self.state = .{ .output = results };
                    if (self.deadline.reachedBy(fiber.scheduling().scheduler.now())) {
                        fiber.releases.releaseValue(built);
                        return fiber.fail(.timeout, "HTTP request deadline expired");
                    }
                    return .{ .output = built };
                },
            },
            .output,
            .cleanup_pairs,
            .cleanup_headers,
            .cleanup_results_headers,
            .cleanup_results_body,
            .cleanup_exchange,
            .cleanup_request,
            .cleanup_request_value,
            .cleanup_destroy,
            => unreachable,
        }
        return fiber.afterStep();
    }

    fn beginMethod(self: *RequestDriver) void {
        if (self.fields.method) |method| {
            self.state = .{ .method = .init(self.allocator, method) };
        } else self.beginUrl();
    }

    fn beginUrl(self: *RequestDriver) void {
        self.state = .{ .url = .init(self.allocator, self.fields.target.?) };
    }

    fn beginBody(self: *RequestDriver, fiber: *Fiber, input: RequestData) MachineError!void {
        var request = input;
        if (self.fields.body) |body| {
            const count: usize = @intCast(body.list.length());
            if (count > self.limits.outbound_bytes) return self.overflow(fiber);
            if (count != 0 and !self.method.requestHasBody())
                return fiber.fail(.domain, "HTTP request method does not admit a body");
            request.body = try self.allocator.alloc(u8, count);
            self.state = .{ .request_body = .{ .request = request } };
        } else self.state = .{ .exchange = .{ .request = request } };
    }

    fn overflow(self: *RequestDriver, fiber: *Fiber) MachineError {
        const failure = fiber.fail(.overflow, "HTTP transfer limit exceeded");
        fiber.addErrorPath(self.fields.target.?);
        return failure;
    }

    fn failResult(self: *RequestDriver, fiber: *Fiber, failure: service.Failure) MachineError {
        return switch (failure) {
            .out_of_memory => error.OutOfMemory,
            .report => |report| blk: {
                if (report.kind == .io) break :blk self.failIo(fiber, self.admitted.target(), report.message[0..report.len]);
                const result = fiber.fail(report.kind, report.message[0..report.len]);
                fiber.addErrorPath(self.fields.target.?);
                break :blk result;
            },
        };
    }

    fn advanceEncoder(
        self: *RequestDriver,
        fiber: *Fiber,
        encoder: *kernel_storage.StringEncoder,
    ) MachineError!kernel_storage.StringEncodeResult {
        const limit = switch (self.state) {
            .method => 28,
            .url => self.limits.target_bytes,
            else => self.limits.header_bytes - self.request_header_bytes,
        };
        return encoder.advanceLimited(fiber.workBudget(), limit) catch |err| switch (err) {
            error.Overflow => return self.overflow(fiber),
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCodepoint => return fiber.fail(
                .domain,
                "a request string contains an invalid Unicode scalar",
            ),
        };
    }

    fn failIo(
        self: *RequestDriver,
        fiber: *Fiber,
        url: []const u8,
        name: []const u8,
    ) MachineError {
        const failure = fiber.failFmt(
            .io,
            "cannot reach `{s}`: {s}",
            .{ url, name },
        );
        fiber.addErrorPath(self.fields.target.?);
        return failure;
    }

    fn beginRetirement(self: *RequestDriver, releases: *heap.ReleaseDomain) void {
        switch (self.state) {
            .start, .params => self.state = .cleanup_request_value,
            .method => |*encoder| {
                encoder.deinit();
                self.state = .cleanup_request_value;
            },
            .url => |*encoder| {
                encoder.deinit();
                self.state = .cleanup_request_value;
            },
            .request_headers => |*headers| {
                const request = headers.request;
                self.state = .{ .cleanup_request = request };
            },
            .request_header_name => |*header| {
                header.encoder.deinit();
                const request = header.request;
                self.state = .{ .cleanup_request = request };
            },
            .request_header_value => |*header| {
                header.encoder.deinit();
                self.allocator.free(header.name);
                const request = header.request;
                self.state = .{ .cleanup_request = request };
            },
            .request_header_append => |*header| {
                self.allocator.free(header.value);
                self.allocator.free(header.name);
                const request = header.request;
                self.state = .{ .cleanup_request = request };
            },
            .request_body => |*body| {
                const request = body.request;
                self.state = .{ .cleanup_request = request };
            },
            .running => self.state = .cleanup_request_value,
            .body_flatten => |*flatten| {
                const exchange = flatten.exchange;
                self.state = .{ .cleanup_exchange = exchange };
            },
            .exchange, .body_allocate => |*exchange_data| {
                const moved = exchange_data.*;
                self.state = .{ .cleanup_exchange = moved };
            },
            .response_headers => |*headers| self.beginHeaderCleanup(headers),
            .response_header_name => |*header| {
                header.text.retire(releases);
                self.beginHeaderCleanup(&header.build);
            },
            .response_header_value => |*header| {
                header.text.retire(releases);
                releases.releaseValue(header.key);
                self.beginHeaderCleanup(&header.build);
            },
            .response_header_append => |*header| {
                releases.releaseValue(header.key);
                releases.releaseValue(header.value);
                self.beginHeaderCleanup(&header.build);
            },
            .headers_dictionary_prepare => |*headers| self.beginHeaderCleanup(headers),
            .headers_dictionary => |*headers| {
                headers.dictionary.retire(releases);
                self.beginHeaderCleanup(&headers.build);
            },
            .release_header_pairs => |*release| {
                releases.releaseValue(release.headers);
                self.beginHeaderCleanup(&release.build);
            },
            .response_body_bytes => |*body| {
                body.bytes.retire(releases);
                const exchange_data = body.exchange;
                const headers = body.headers;
                self.state = .{ .cleanup_headers = .{
                    .exchange = exchange_data,
                    .headers = headers,
                } };
            },
            .finish_response => |*results| self.beginResultsCleanup(results),
            .finish_dictionary => |*finish| {
                finish.dictionary.retire(releases);
                self.beginResultsCleanup(&finish.results);
            },
            .output => |*results| self.beginResultsCleanup(results),
            .cleanup_pairs,
            .cleanup_headers,
            .cleanup_results_headers,
            .cleanup_results_body,
            .cleanup_exchange,
            .cleanup_request,
            .cleanup_request_value,
            .cleanup_destroy,
            => unreachable,
        }
    }

    fn beginHeaderCleanup(self: *RequestDriver, build: *HeaderBuild) void {
        const moved = build.*;
        self.state = .{ .cleanup_pairs = moved };
    }

    fn beginResultsCleanup(self: *RequestDriver, results: *Results) void {
        const moved = results.*;
        self.state = .{ .cleanup_results_headers = moved };
    }

    pub fn advanceRetirement(
        releases: *heap.ReleaseDomain,
        storage_allocator: std.mem.Allocator,
        self: *RequestDriver,
    ) bool {
        self.admitted.cancel();
        return switch (self.state) {
            .start,
            .params,
            .method,
            .url,
            .request_headers,
            .request_header_name,
            .request_header_value,
            .request_header_append,
            .request_body,
            .exchange,
            .running,
            .body_allocate,
            .body_flatten,
            .response_headers,
            .response_header_name,
            .response_header_value,
            .response_header_append,
            .headers_dictionary_prepare,
            .headers_dictionary,
            .release_header_pairs,
            .response_body_bytes,
            .finish_response,
            .finish_dictionary,
            .output,
            => result: {
                self.beginRetirement(releases);
                break :result false;
            },
            .cleanup_pairs => |*cleanup| result: {
                if (cleanup.pairs.pop()) |pair| {
                    releases.releaseValue(pair[0]);
                    releases.releaseValue(pair[1]);
                    break :result false;
                }
                cleanup.pairs.deinit(self.allocator);
                const exchange_data = cleanup.exchange;
                self.state = .{ .cleanup_exchange = exchange_data };
                break :result false;
            },
            .cleanup_headers => |*cleanup| result: {
                releases.releaseValue(cleanup.headers);
                const exchange_data = cleanup.exchange;
                self.state = .{ .cleanup_exchange = exchange_data };
                break :result false;
            },
            .cleanup_results_headers => |*cleanup| result: {
                releases.releaseValue(cleanup.headers);
                const exchange_data = cleanup.exchange;
                const body = cleanup.body;
                self.state = .{ .cleanup_results_body = .{
                    .exchange = exchange_data,
                    .body = body,
                } };
                break :result false;
            },
            .cleanup_results_body => |*cleanup| result: {
                releases.releaseValue(cleanup.body);
                const exchange_data = cleanup.exchange;
                self.state = .{ .cleanup_exchange = exchange_data };
                break :result false;
            },
            .cleanup_exchange => |*cleanup| result: {
                if (!cleanup.retire(self.allocator)) break :result false;
                self.state = .cleanup_request_value;
                break :result false;
            },
            .cleanup_request => |*cleanup| result: {
                if (!cleanup.retire(self.allocator)) break :result false;
                self.state = .cleanup_request_value;
                break :result false;
            },
            .cleanup_request_value => result: {
                self.request_value.deinit(releases, storage_allocator);
                self.state = .cleanup_destroy;
                break :result false;
            },
            .cleanup_destroy => {
                if (self.chunks.first != null) {
                    self.chunks.pop(self.allocator);
                    return false;
                }
                if (!self.admitted.retire()) return false;
                storage_allocator.destroy(self);
                return true;
            },
        };
    }
};

/// The received body of unknown length, held as a list of fixed-size chunks.
/// The chunks are kept until the driver copies them, in polled steps, into
/// one buffer of the exact size. Removing one chunk is one bounded retirement
/// step.
const Chunks = struct {
    const Chunk = struct { next: ?*Chunk = null, len: usize = 0, bytes: [16 * 1024]u8 };
    first: ?*Chunk = null,
    last: ?*Chunk = null,
    len: usize = 0,
    fn writable(self: *Chunks, allocator: std.mem.Allocator) !*Chunk {
        if (self.last) |last| if (last.len < last.bytes.len) return last;
        const chunk = try allocator.create(Chunk);
        // SAFETY: readers see only bytes below len, initialized by pipe.read.
        chunk.* = .{ .bytes = undefined };
        if (self.last) |last| last.next = chunk else self.first = chunk;
        self.last = chunk;
        return chunk;
    }
    fn pop(self: *Chunks, allocator: std.mem.Allocator) void {
        const chunk = self.first.?;
        self.first = chunk.next;
        if (self.first == null) self.last = null;
        allocator.destroy(chunk);
    }
};
