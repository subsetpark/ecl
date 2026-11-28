//! The policy that decides how a fiber spends its work budget during a turn.
//! The functions in this module do not allocate.
//!
//! A fiber has one work budget per turn. This module does not depend on work
//! drivers, frames, or cancellation flags. Each function takes the budget and
//! one charge or one work driver outcome, and it returns what the fiber must
//! do next. The machine loop then performs that action. The tests below
//! enumerate every case.

const std = @import("std");
const poll = @import("poll.zig");

/// Why a driver ends its turn without finishing.
pub const Yield = enum {
    /// The driver installed a park request, so the fiber parks until it is
    /// woken.
    park,
    /// The driver waits on something outside its own work: another fiber, a
    /// contended load, or the host.
    wait,
    /// Work that must finish regardless of cancellation, such as a failure
    /// unwind or a completion's cleanup, spent the budget. Because that work
    /// must finish, ending the turn here must not check for cancellation.
    settle,
};

pub const Outcome = union(enum) {
    /// Unfinished work that charged the budget. The work may be cancelled
    /// between steps.
    stepped,
    yielded: Yield,
};

pub const Action = enum {
    resume_driver,
    /// The budget is spent and the work is still runnable.
    end_turn,
    /// The driver stopped for something outside its own work.
    surrender,
    park,
};

pub const Decision = struct {
    action: Action,
    /// Whether the step's charge reached the end of the turn. When it did, the
    /// fiber must check for cancellation before anything else runs.
    poll_cancellation: bool,
};

pub const InvalidTurn = error{InvalidTurn};

/// Charges `amount` units of work that is already committed. Returns true
/// when the charge reaches the end of the turn, and the caller must then check
/// for cancellation. In that case the budget is left exhausted rather than
/// refilled, so the turn ends.
pub fn charge(budget: *poll.WorkBudget, amount: usize) bool {
    if (amount == 0) return false;
    if (amount >= budget.remaining) {
        budget.remaining = 0;
        return true;
    }
    budget.remaining -= amount;
    return false;
}

/// Returns what the fiber does after a work driver reports that it has not
/// finished. A stepped driver is charged one unit for the step itself, so a
/// driver that charged nothing cannot keep the turn indefinitely.
pub fn afterDriver(
    outcome: Outcome,
    budget: *poll.WorkBudget,
    park_requested: bool,
) InvalidTurn!Decision {
    return switch (outcome) {
        .stepped => {
            if (park_requested) return error.InvalidTurn;
            const crossed = charge(budget, 1);
            return .{
                .action = if (budget.exhausted()) .end_turn else .resume_driver,
                .poll_cancellation = crossed,
            };
        },
        .yielded => |reason| switch (reason) {
            .park => if (park_requested)
                .{ .action = .park, .poll_cancellation = false }
            else
                error.InvalidTurn,
            .wait, .settle => if (park_requested)
                error.InvalidTurn
            else
                .{ .action = .surrender, .poll_cancellation = false },
        },
    };
}

/// Returns the budget that each turn begins with.
pub fn beginTurn(quantum: usize) poll.WorkBudget {
    return .init(quantum);
}

/// Whether another work driver, continuation, or Eval may start this turn. A
/// completion or a delivery can spend the last unit, and nothing may run
/// after it on an exhausted budget.
pub fn mayDispatch(budget: poll.WorkBudget) bool {
    return !budget.exhausted();
}

/// Whether a cancellable completion must check for cancellation before it
/// passes control to the next work. The check is required when the
/// completion's last charge ended the turn, because the next work may have no
/// later point at which cancellation is safe. Committed delivery and failure
/// cleanup never call this function.
pub fn completionPolls(budget: poll.WorkBudget) bool {
    return budget.exhausted();
}

const remainders = [_]usize{ 0, 1, 2, 3, 64, 65_535, 65_536 };
const outcomes = [_]Outcome{ .stepped, .{ .yielded = .park }, .{ .yielded = .wait }, .{ .yielded = .settle } };

test "a charge polls exactly when it reaches the end of the turn and never refills" {
    for (remainders) |remaining| {
        for ([_]usize{ 0, 1, 2, 3, 64, 65_536 }) |amount| {
            var budget: poll.WorkBudget = .{ .remaining = remaining };
            const crossed = charge(&budget, amount);
            try std.testing.expectEqual(amount != 0 and amount >= remaining, crossed);
            if (crossed) {
                try std.testing.expectEqual(@as(usize, 0), budget.remaining);
            } else {
                try std.testing.expectEqual(remaining - amount, budget.remaining);
            }
            try std.testing.expect(budget.remaining <= remaining);
        }
    }
}

test "every driver outcome has one decision, and inconsistent ones are refused" {
    for (outcomes) |outcome| {
        for (remainders) |remaining| {
            for ([_]bool{ false, true }) |park_requested| {
                var budget: poll.WorkBudget = .{ .remaining = remaining };
                const result = afterDriver(outcome, &budget, park_requested);
                const consistent = switch (outcome) {
                    .stepped => !park_requested,
                    .yielded => |reason| (reason == .park) == park_requested,
                };
                if (!consistent) {
                    try std.testing.expectError(error.InvalidTurn, result);
                    try std.testing.expectEqual(remaining, budget.remaining);
                    continue;
                }
                const decision = try result;
                switch (outcome) {
                    .stepped => {
                        // The step costs one unit. The turn continues only
                        // while budget remains, and the fiber checks for
                        // cancellation exactly when this charge ends the turn.
                        try std.testing.expectEqual(remaining -| 1, budget.remaining);
                        try std.testing.expectEqual(remaining <= 1, decision.action == .end_turn);
                        try std.testing.expectEqual(remaining > 1, decision.action == .resume_driver);
                        try std.testing.expectEqual(remaining <= 1, decision.poll_cancellation);
                    },
                    .yielded => |reason| {
                        // Surrender spends nothing and never checks for
                        // cancellation, because an unwind or a cleanup relies
                        // on finishing.
                        try std.testing.expectEqual(remaining, budget.remaining);
                        try std.testing.expect(!decision.poll_cancellation);
                        try std.testing.expectEqual(
                            @as(Action, if (reason == .park) .park else .surrender),
                            decision.action,
                        );
                    },
                }
            }
        }
    }
}

test "a stepped driver cannot keep the turn past one quantum" {
    for ([_]usize{ 1, 2, 7, 64 }) |quantum| {
        var budget = beginTurn(quantum);
        var steps: usize = 0;
        while (true) {
            steps += 1;
            const decision = try afterDriver(.stepped, &budget, false);
            if (decision.action == .end_turn) {
                try std.testing.expect(decision.poll_cancellation);
                break;
            }
            try std.testing.expect(steps < quantum);
        }
        try std.testing.expectEqual(quantum, steps);
    }
}

/// One unit of driver work in the turn model below.
const Event = struct {
    kind: enum { stepped, cancellable_completion, committed_completion },
    charge: usize,
};

/// Runs one turn by combining these decisions the way the machine loop does,
/// and checks the turn against two rules. First, nothing starts on an
/// exhausted budget. Second, the fiber checks for cancellation exactly when
/// cancellable work ends the turn.
fn checkTurn(quantum: usize, events: []const Event) !void {
    var budget = beginTurn(quantum);
    for (events) |event| {
        if (!mayDispatch(budget)) {
            try std.testing.expectEqual(@as(usize, 0), budget.remaining);
            return;
        }
        const before = budget.remaining;
        const charged = charge(&budget, event.charge);
        const ends_turn = event.charge != 0 and event.charge >= before;
        switch (event.kind) {
            .stepped => {
                const decision = try afterDriver(.stepped, &budget, false);
                const step_ends = ends_turn or before -| event.charge <= 1;
                try std.testing.expectEqual(step_ends, charged or decision.poll_cancellation);
                if (decision.action == .end_turn) return;
            },
            .cancellable_completion => {
                try std.testing.expectEqual(ends_turn, charged);
                try std.testing.expectEqual(ends_turn, completionPolls(budget));
            },
            // Committed work never calls `completionPolls`. However, its
            // charge still exhausts the budget, which ends the turn below.
            .committed_completion => try std.testing.expectEqual(ends_turn, budget.exhausted()),
        }
    }
}

test "turn decisions compose: no work starts on an exhausted budget" {
    const kinds = [_]@FieldType(Event, "kind"){ .stepped, .cancellable_completion, .committed_completion };
    const charges = [_]usize{ 0, 1, 2 };
    const per_event = kinds.len * charges.len;
    for ([_]usize{ 1, 2, 3 }) |quantum| {
        var code: usize = 0;
        const total = per_event * per_event * per_event * per_event;
        while (code < total) : (code += 1) {
            var events: [4]Event = undefined;
            var rest = code;
            for (&events) |*event| {
                const choice = rest % per_event;
                rest /= per_event;
                event.* = .{ .kind = kinds[choice / charges.len], .charge = charges[choice % charges.len] };
            }
            try checkTurn(quantum, &events);
        }
    }
}
