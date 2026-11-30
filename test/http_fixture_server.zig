//! Loopback HTTP fixture for the `http` module's tests.
//!
//! The 0.16 `std.Io` network API provides no way to read back an ephemeral
//! port. Therefore the fixture takes a starting port, tries each higher port
//! until one binds, and prints `port <n>` to signal that it is ready. This is
//! the same sentinel pattern that `test/repl.exp` uses. The fixture serves
//! 127.0.0.1 only, and it runs until it is killed.
const std = @import("std");

const attempts: u16 = 64;

pub fn main(init: std.process.Init) !void {
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len < 2) return error.MissingPort;
    const start = try std.fmt.parseInt(u16, arguments[1], 10);

    // SAFETY: assigned by the bind loop below before any use.
    var server: std.Io.net.Server = undefined;
    var port = start;
    while (true) {
        const address = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch
            return error.BadAddress;
        server = std.Io.net.IpAddress.listen(&address, init.io, .{ .reuse_address = true }) catch |err| switch (err) {
            error.AddressInUse => {
                if (port - start + 1 == attempts) return error.NoFreePort;
                port += 1;
                continue;
            },
            else => return err,
        };
        break;
    }
    defer server.deinit(init.io);

    var announcement: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&announcement, "port {d}\n", .{port});
    var out_buffer: [64]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    try out.interface.writeAll(line);
    try out.interface.flush();

    while (true) {
        const stream = server.accept(init.io) catch continue;
        defer stream.close(init.io);
        var in_buffer: [8192]u8 = undefined;
        var response_buffer: [8192]u8 = undefined;
        var reader = stream.reader(init.io, &in_buffer);
        var writer = stream.writer(init.io, &response_buffer);
        var http_server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http_server.receiveHead() catch continue;
        if (std.mem.startsWith(u8, request.head.target, "/stall")) {
            if (std.mem.eql(u8, request.head.target, "/stall-body")) {
                writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n") catch continue;
                writer.interface.flush() catch continue;
            }
            out.interface.writeAll("stage\n") catch continue;
            out.interface.flush() catch continue;
            var probe: [1]u8 = undefined;
            _ = reader.interface.readSliceShort(&probe) catch continue;
            continue;
        }
        if (std.mem.eql(u8, request.head.target, "/gzip")) {
            const compressed = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x4b\x4c\x04\x02\x00\xb9\x93\xac\xee\x05\x00\x00\x00";
            writer.interface.print("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{compressed.len}) catch continue;
            writer.interface.writeAll(compressed) catch continue;
            writer.interface.flush() catch continue;
            continue;
        }
        if (std.mem.startsWith(u8, request.head.target, "/headers/")) {
            const count = std.fmt.parseInt(usize, request.head.target[9..], 10) catch continue;
            writer.interface.writeAll("HTTP/1.0 200 OK\r\n") catch continue;
            for (0..count) |_| writer.interface.writeAll("x: y\r\n") catch break;
            writer.interface.writeAll("\r\n") catch continue;
            writer.interface.flush() catch continue;
            continue;
        }
        if (std.mem.startsWith(u8, request.head.target, "/size/")) {
            const count = std.fmt.parseInt(usize, request.head.target[6..], 10) catch continue;
            writer.interface.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{count}) catch continue;
            writer.interface.splatByteAll('a', count) catch continue;
            writer.interface.flush() catch continue;
            continue;
        }
        if (std.mem.eql(u8, request.head.target, "/chunked")) {
            writer.interface.writeAll("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n") catch continue;
            writer.interface.flush() catch continue;
            continue;
        }
        serve(&request, init.arena.allocator()) catch continue;
    }
}

fn serve(request: *std.http.Server.Request, allocator: std.mem.Allocator) !void {
    const target = request.head.target;
    if (std.mem.eql(u8, target, "/redirect-see-other")) {
        return request.respond("", .{ .keep_alive = false, .status = .see_other, .extra_headers = &.{.{ .name = "location", .value = "/echo" }} });
    }
    if (std.mem.eql(u8, target, "/redirect-body")) {
        return request.respond("abc", .{ .keep_alive = false, .status = .temporary_redirect, .extra_headers = &.{.{ .name = "location", .value = "/hello" }} });
    }
    if (std.mem.eql(u8, target, "/hello")) {
        return request.respond("hello, world\n", .{
            .extra_headers = &.{.{ .name = "x-fixture", .value = "hello" }},
        });
    }
    if (std.mem.eql(u8, target, "/duplicate")) {
        return request.respond("repeated headers\n", .{
            .extra_headers = &.{
                .{ .name = "X-Repeated", .value = "first" },
                .{ .name = "x-repeated", .value = "last" },
            },
        });
    }
    if (std.mem.eql(u8, target, "/redirect-echo")) {
        return request.respond("", .{
            .status = .temporary_redirect,
            .extra_headers = &.{.{ .name = "location", .value = "/echo" }},
        });
    }
    if (std.mem.eql(u8, target, "/echo")) {
        // Echo the request body and one caller header, so that a POST test can
        // check that the server received both.
        // The headers must be read before the body reader is initialized.
        // In the other order, initializing the body reader invalidates the
        // request head, and the same assertion fails that the client side
        // documents.
        var echoed: std.ArrayList(u8) = .empty;
        var probe_count: usize = 0;
        var iterator = request.iterateHeaders();
        while (iterator.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "x-probe")) {
                probe_count += 1;
                if (echoed.items.len != 0) try echoed.append(allocator, ',');
                try echoed.appendSlice(allocator, header.value);
            }
        }
        var body_buffer: [8192]u8 = undefined;
        const reader = request.readerExpectNone(&body_buffer);
        const body = try reader.allocRemaining(allocator, .limited(1 << 20));
        const payload = try std.fmt.allocPrint(
            allocator,
            "{s}|{d}|{s}|{s}",
            .{ @tagName(request.head.method), probe_count, echoed.items, body },
        );
        return request.respond(payload, .{
            .extra_headers = &.{.{ .name = "x-fixture", .value = "echo" }},
        });
    }
    if (std.mem.eql(u8, target, "/echo-bytes")) {
        var body_buffer: [8192]u8 = undefined;
        const reader = request.readerExpectNone(&body_buffer);
        const body = try reader.allocRemaining(allocator, .limited(1 << 20));
        return request.respond(body, .{});
    }
    return request.respond("not found\n", .{ .status = .not_found });
}
