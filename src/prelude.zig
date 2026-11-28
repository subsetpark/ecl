//! Loads the embedded prelude, the ECL source that defines part of core,
//! during bootstrap.
const std = @import("std");
const print = @import("print.zig");
const heap = @import("heap.zig");
const reader = @import("reader.zig");
const spans = @import("spans.zig");
const env = @import("env.zig");
const modules = @import("modules.zig");
const machine = @import("machine.zig");
const poll = @import("poll.zig");

pub const Error = error{ OutOfMemory, InvalidPrelude };

pub fn install(
    host: *const heap.HostCleanup,
    building: *env.BuildingEnv,
    registry: *modules.Registry,
    archive_owner: *spans.SpanArchiveOwner,
    cancelled: *const std.atomic.Value(bool),
) Error!void {
    return installSource(
        host,
        building,
        registry,
        archive_owner,
        cancelled,
        "prelude.ecl",
        @embedFile("prelude.ecl"),
    );
}

pub fn installSource(
    host: *const heap.HostCleanup,
    building: *env.BuildingEnv,
    registry: *modules.Registry,
    archive_owner: *spans.SpanArchiveOwner,
    cancelled: *const std.atomic.Value(bool),
    source_name: []const u8,
    source: []const u8,
) Error!void {
    const allocator = host.allocator();
    const release_domain = heap.hostDomain(host);
    var environment = building.runtime();
    var archive = archive_owner.view();
    var diag: reader.Diag = .{};
    // A primitive or an embedded prelude definition resolves its words only
    // in core. Therefore the linker links every word in this text to the cell
    // of a core place.
    var ingestion = try archive.sourceIngestCursor(
        source_name,
        source,
        &diag,
        environment.linker(environment.coreRootId()),
    );
    defer {
        while (!ingestion.advanceRetirement())
            _ = release_domain.advance(machine.kernel_poll_quantum);
        host.drain();
    }
    // The embedded prelude is a fixed, bounded input. The installing thread
    // reads it before any fiber exists, so no turn's work budget limits it.
    var work = poll.unbounded();
    const root_header = while (true) {
        switch (ingestion.advance(&work) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Parse => return error.InvalidPrelude,
            error.InvalidProvenance => @panic("archive-bound prelude reader produced foreign provenance"),
        }) {
            .pending => _ = release_domain.advance(machine.kernel_poll_quantum),
            .complete => |result| switch (result) {
                .complete => |header| break header,
                .incomplete => return error.InvalidPrelude,
            },
        }
    };
    var fiber = machine.Fiber.init(
        allocator,
        release_domain,
        .empty,
        &environment,
        &archive,
        // Idioms are recognized only after core is sealed and the session
        // runs. Therefore the bootstrap fiber evaluates the prelude without
        // idiom recognition.
        .{ .registry = registry, .idiom_mode = .generic_only, .phase = .bootstrap },
        cancelled,
        .{ .bootstrap = building.corePublisher() },
        .{ .root = environment.coreRootId() },
    );
    defer fiber.deinit();
    machine.run(&fiber, root_header) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Ecl => {
            // The prelude is fixed at build time, so a failure here is a
            // defect in its source. The failure is logged so that the
            // cause is visible, instead of a panic without a message.
            if (fiber.terminal == .failed) {
                const rendered = try print.toOwnedString(allocator, fiber.terminal.failed);
                defer allocator.free(rendered);
                if (!@import("builtin").is_test) std.log.err("embedded prelude failed: {s}", .{rendered});
            }
            return error.InvalidPrelude;
        },
    };
    if (fiber.stack.items.len != 0) return error.InvalidPrelude;
    building.finish();
}
