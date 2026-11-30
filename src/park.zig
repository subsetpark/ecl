//! The request that a fiber gives the scheduler when it parks
//! (`ParkRequest`), and the result that the scheduler delivers when the wait
//! ends (`ParkResume`). Each kind of request has its own kind of result.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const external = @import("external.zig");
const scheduler_api = @import("scheduler.zig");
const Value = value.Value;

pub const ParkRequest = union(enum) {
    task: Value,
    any: Value,
    deadline: struct { task: Value, milliseconds: u63 },
    /// Parks for a number of milliseconds, waiting only for the clock. This
    /// request uses the same timer registration and arbitration as a deadline
    /// wait. It resumes with a `sleep` result, never with a task result.
    sleep: u63,
    close_scope: u8,
    external: external.ReadinessSource,
    external_until: struct { source: external.ReadinessSource, deadline: scheduler_api.Deadline },
    /// Parks on a task mailbox until it holds a message, or until it has space
    /// to queue one. When the deadline passes, the scheduler resumes the driver
    /// in the same way as it does on readiness. Therefore a timed receive
    /// returns a value instead of raising an error.
    mailbox: struct { source: external.ReadinessSource, deadline: ?scheduler_api.Deadline },

    /// Returns the value that the request owns, or null if it owns none. A
    /// request owns at most one value. Scheduler setup, abandonment, and
    /// `deinit` all use this function to find it.
    fn ownedValue(self: ParkRequest) ?Value {
        return switch (self) {
            .task, .any => |item| item,
            .deadline => |deadline| deadline.task,
            .close_scope, .external, .external_until, .mailbox, .sleep => null,
        };
    }

    pub fn taskCount(self: ParkRequest) usize {
        return switch (self) {
            .task, .deadline => 1,
            .any => |tasks| @intCast(tasks.list.length()),
            .close_scope, .external, .external_until, .mailbox, .sleep => 0,
        };
    }

    pub fn taskAt(self: ParkRequest, index: usize) Value {
        return switch (self) {
            .task => |task| single: {
                std.debug.assert(index == 0);
                break :single task;
            },
            .deadline => |deadline| single: {
                std.debug.assert(index == 0);
                break :single deadline.task;
            },
            .any => |tasks| list.atUnchecked(tasks, index),
            .close_scope, .external, .external_until, .mailbox, .sleep => unreachable,
        };
    }

    pub fn deinit(self: ParkRequest, releases: *heap.ReleaseDomain) void {
        if (self.ownedValue()) |item| releases.releaseValue(item);
        switch (self) {
            .external_until => |timed| {
                var owned = timed.source;
                owned.deinit();
            },
            .external => |source| {
                var owned = source;
                owned.deinit();
            },
            .mailbox => |waiting| {
                var owned = waiting.source;
                owned.deinit();
            },
            else => {},
        }
    }
};

/// How a wait on one or more tasks ended.
pub const TaskWaitResume = union(enum) {
    outcome: Value,
    indexed: struct { index: u32, outcome: Value },
    timeout,
    cancelled,
    io,
    /// The deadline was later than any time that the scheduler clock can
    /// represent.
    overflow,
    out_of_memory,

    fn ownedValue(self: TaskWaitResume) ?Value {
        return switch (self) {
            .outcome => |outcome| outcome,
            .indexed => |indexed| indexed.outcome,
            .timeout, .cancelled, .io, .overflow, .out_of_memory => null,
        };
    }
};

/// How a `clock.sleep` ended. Nothing is ever pushed.
const SleepResume = enum { elapsed, cancelled, io, overflow, out_of_memory };

/// How a wait on host readiness ended.
const ExternalResume = union(enum) {
    timeout,
    /// The source reported readiness or its own failure. The driver then polls
    /// the source.
    wake: external.Wake,
    cancelled,
    io,
    out_of_memory,
};

/// How a wait on a task mailbox ended. Both readiness and the deadline resume
/// the driver with `ready`. The driver then polls the mailbox and reads the
/// clock itself.
const MailboxResume = enum { ready, cancelled, io, out_of_memory };

/// The result of a park. Each kind of park request has its own variant, so a
/// sleep cannot deliver a task outcome and a task wait cannot report that it
/// slept. Each variant's failure message also describes what the fiber was
/// actually doing.
pub const ParkResume = union(enum) {
    task_wait: TaskWaitResume,
    sleep: SleepResume,
    external: ExternalResume,
    mailbox: MailboxResume,
    scope_closed: u8,

    fn ownedValue(self: ParkResume) ?Value {
        return switch (self) {
            .task_wait => |wait| wait.ownedValue(),
            .sleep, .external, .mailbox, .scope_closed => null,
        };
    }

    /// Returns the result for `request` when no wait service could start.
    pub fn serviceUnavailable(request: ParkRequest) ParkResume {
        return switch (request) {
            .sleep => .{ .sleep = .io },
            .external, .external_until => .{ .external = .io },
            .mailbox => .{ .mailbox = .io },
            .task, .any, .deadline => .{ .task_wait = .io },
            .close_scope => unreachable,
        };
    }

    /// Returns the result for `request` when its fiber was cancelled before
    /// the wait was registered.
    pub fn cancelledFor(request: ParkRequest) ParkResume {
        return switch (request) {
            .sleep => .{ .sleep = .cancelled },
            .external, .external_until => .{ .external = .cancelled },
            .mailbox => .{ .mailbox = .cancelled },
            .task, .any, .deadline => .{ .task_wait = .cancelled },
            .close_scope => unreachable,
        };
    }

    pub fn deinit(self: ParkResume, releases: *heap.ReleaseDomain) void {
        if (self.ownedValue()) |item| releases.releaseValue(item);
    }
};
