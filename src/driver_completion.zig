//! Holds the final result of a work driver until the driver's cleanup has
//! finished, so that the driver's admission is released only after cleanup.
//! Both normal completion and abandonment run the same bounded cleanup cursor.
const std = @import("std");
const heap = @import("heap.zig");
const machine = @import("machine.zig");
const Value = @import("value.zig").Value;

// The progress of one driver step. After `stepped`, the fiber may keep its
// turn. After `yielded`, the turn ends even when there is no park request; a
// bounded host I/O transfer is an example.
pub const Progress = union(enum) { stepped, yielded, completed, output: Value };

pub const Completion = struct {
    phase: union(enum) { running, success: ?Value, failure: machine.MachineError, abandoned, settled } = .running,

    pub fn advance(self: *Completion, fiber: *machine.Fiber, driver: anytype) machine.MachineError!machine.WorkProgress {
        if (self.phase == .running) {
            const progress: Progress = driver.advanceOperation(fiber) catch |err| {
                self.phase = .{ .failure = err };
                return .{ .yielded = .settle };
            };
            switch (progress) {
                .stepped => return .stepped,
                // An explicit yield ends the turn: it parks when the operation
                // waits on the host, and otherwise waits for its next turn.
                .yielded => return if (fiber.hasParkRequest()) .{ .yielded = .park } else .{ .yielded = .wait },
                .completed => self.phase = .{ .success = null },
                .output => |value| self.phase = .{ .success = value },
            }
        }
        // Cleanup charges the fiber's work budget. When the budget is spent,
        // cleanup yields instead of returning `stepped`, because cleanup must
        // finish whether or not the fiber is cancelled.
        const work = fiber.workBudget();
        while (work.spend()) {
            if (!driver.advanceCleanup(fiber.releases, fiber.allocator)) continue;
            const outcome = self.phase;
            self.phase = .settled;
            return switch (outcome) {
                .success => |value| result: {
                    fiber.pollKernel() catch |err| {
                        if (value) |owned| fiber.releases.releaseValue(owned);
                        return err;
                    };
                    break :result if (value) |owned| .{ .output = owned } else .completed;
                },
                .failure => |err| err,
                .running, .abandoned, .settled => unreachable,
            };
        }
        return .{ .yielded = .settle };
    }

    /// Abandons the result and performs one cleanup step, and returns whether
    /// cleanup is complete. The first call releases any pending output value.
    /// Later calls continue the cleanup.
    pub fn retire(self: *Completion, driver: anytype, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) bool {
        if (self.phase == .settled) return true;
        if (self.phase == .success) if (self.phase.success) |value| releases.releaseValue(value);
        self.phase = .abandoned;
        return driver.advanceCleanup(releases, allocator);
    }
};
