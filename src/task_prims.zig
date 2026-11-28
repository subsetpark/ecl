//! The builtin words for structured tasks and mailboxes: `@spawn`, `@give`,
//! and the task module's words.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const env = @import("env.zig");
const machine = @import("machine.zig");
const poll = @import("poll.zig");
const scheduler_api = @import("scheduler.zig");
const mailbox = @import("mailbox.zig");
const intern = @import("intern.zig");

const Value = value.Value;
const Fiber = machine.Fiber;
const MachineError = machine.MachineError;

/// Whether `primitive` starts a task. A task's code is not visible to the
/// caller, and that code may change definitions.
pub fn starts(primitive: env.PrimitiveImpl) bool {
    return primitive == &spawn or primitive == &give;
}

pub fn install(core: *env.BuildingEnv) error{OutOfMemory}!void {
    const definitions = comptime [_]env.BuiltinWord{
        .{ .name = "@spawn", .primitive = spawn, .effect = "quotation -- task", .doc = "Create a new task and evaluate `quotation`." },
        .{ .name = "@give", .primitive = give, .effect = "ports quotation -- task", .doc = "Create a new task and evaluate `quotation`. The task's stack will be seeded with the contents of `ports`. Every port in `ports` additionally has its ownership transferred to the new task; the port's lifetime is determined by the lifetime of the task that owns it." },
    };
    try core.installBuiltins(&definitions);
}

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\Task handles are created by the core unit constructors `@spawn` and `@give`. A handle
    \\observes a task's lifetime and result. `task.address` derives the task's address, which
    \\reaches only its mailbox, and `task.self` is the executing task's own. Use `(task.await) each`
    \\to collect results in input order without cancelling siblings or re-raising task errors.
    \\
    \\Request and reply is a composition over `send` and `receive`: spawn a helper task, send its
    \\address with the request, and await the helper, whose result is the reply. `task.await-for`
    \\bounds the exchange.
;

pub const words = [_]env.BuiltinWord{
    .{ .name = "await", .primitive = await, .effect = "task -- result", .doc = "Park until `task` completes; return a result value containing the completed task's stack." },
    .{ .name = "cancel", .primitive = cancel, .effect = "task --", .doc = "Request cancellation of `task`; its result becomes `{err {kind cancelled …}}`." },
    .{ .name = "cancel-self", .primitive = cancelSelf, .effect = "--", .doc = "Request cancellation of the current task." },
    .{ .name = "pending", .primitive = tasks, .effect = "-- tasks", .doc = "Push all pending descendant tasks." },
    .{ .name = "await-any", .primitive = awaitAny, .effect = "tasks -- index result", .doc = "Park until the first task in `tasks` completes and return its result." },
    .{ .name = "await-for", .primitive = awaitFor, .effect = "task milliseconds -- result", .doc = "Await a task with a nonnegative int deadline; expiry returns `{err {kind timeout}}` without cancelling the task." },
    .{ .name = "address", .primitive = address, .effect = "task -- address", .doc = "The address of `task`'s mailbox." },
    .{ .name = "self", .primitive = selfAddress, .effect = "-- address", .doc = "The address of the current task's mailbox." },
    .{ .name = "send", .primitive = send, .effect = "address value --", .doc = "Push a value to the mailbox at `address`. Any value may be sent except one containing a task handle, which is `` `type ``. If the mailbox is full, park until a message is received from it." },
    .{ .name = "receive", .primitive = receive, .effect = "-- value", .doc = "Pop the oldest message from the current task's mailbox, parking if the mailbox is empty." },
    .{ .name = "receive-for", .primitive = receiveFor, .effect = "milliseconds -- result", .doc = "`task.receive` with a nonnegative int deadline: `{ok value}`, or `{err {kind timeout}}`. " },
};

fn spawnTask(
    fiber: *Fiber,
    quotation: *value.ListHandle,
) MachineError!Value {
    return fiber.scheduling().scheduler.spawn(fiber.scheduling().scope, .{
        .parent_fiber = fiber,
        .site = .{ .inherited = fiber.currentRoot() },
        .quotation = quotation,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Io => fiber.fail(.io, "could not start scheduler worker threads"),
        // Only a request that includes a transfer can be refused, and those
        // callers replace this message with the reason they recorded.
        error.Transfer => fiber.fail(.domain, "could not give a port to the new unit"),
    };
}

/// Fails if the fiber is constructing a module. A module body defines words
/// and starts no tasks. The constructor refuses before it consumes any
/// operand, so every task is owned by a task or by the root task scope, and
/// never by a module image under construction.
fn refuseDuringConstruction(fiber: *Fiber, comptime constructor: []const u8) MachineError!void {
    if (fiber.inModuleConstruction()) return fiber.fail(
        .domain,
        constructor ++ " is legal only outside module construction: a module body defines words and starts no tasks",
    );
}

fn spawn(fiber: *Fiber) MachineError!void {
    try refuseDuringConstruction(fiber, "@spawn");
    var body = try fiber.popQuotation();
    defer body.deinit();
    const task = try spawnTask(fiber, body.borrow().list);
    try fiber.pushOwned(task);
}

/// The complete state of one `@give`: which ports it must move, how far each
/// phase has progressed, and what must be undone if a later port is refused.
/// The storage has a fixed size, so the cursor's work is bounded by that size
/// rather than by the caller's input, and every phase advances in slices of a
/// shared work budget. Two drivers use the same cursor:
///
/// - The primitive's bounded driver advances validation, and yields between
///   slices.
/// - `spawn` runs preparation, rollback, and commit synchronously, because at
///   that point the child's task scope already exists, and a yield would
///   expose ports whose ownership has only partly moved.
pub const GiveCursor = struct {
    const Phase = enum { validating, preparing, rolling_back, committing, done };

    /// The reason the cursor stopped, which the primitive turns into a
    /// language error.
    const Refusal = union(enum) {
        none,
        not_a_port,
        transfer: heap.PortTransferError,
    };

    origin: *heap.ScopeIdentity,
    moved: Value,
    count: usize,
    /// The ports to move. Validation fills this array, and preparation reads
    /// it. An unused entry is `null` rather than uninitialized, so the cursor
    /// never holds undefined state.
    ports: [max_given_ports]?Value = @splat(null),
    prepared: [max_given_ports]?heap.PortTransfer = @splat(null),
    destination: ?*scheduler_api.TaskScope = null,
    /// Space on the child's stack for every port. Preparation reserves it and
    /// commit fills it, so the child holds a port only after it owns it.
    child_stack: ?machine.StackReservation = null,
    phase: Phase = .validating,
    index: usize = 0,
    ready: usize = 0,
    refusal: Refusal = .none,

    pub fn advance(self: *GiveCursor, budget: *poll.WorkBudget) poll.Progress(void) {
        return switch (self.phase) {
            .validating => self.advanceValidating(budget),
            .preparing => self.advancePreparing(budget),
            .rolling_back => self.advanceRollingBack(budget),
            .committing => self.advanceCommitting(budget),
            .done => .complete,
        };
    }

    fn advanceValidating(self: *GiveCursor, budget: *poll.WorkBudget) poll.Progress(void) {
        while (self.index < self.count) {
            if (!budget.spend()) return .pending;
            const item = list.atUnchecked(self.moved, self.index);
            if (item != .port) {
                self.refusal = .not_a_port;
                return .complete;
            }
            self.ports[self.index] = item;
            self.index += 1;
        }
        return .complete;
    }

    fn advancePreparing(self: *GiveCursor, budget: *poll.WorkBudget) poll.Progress(void) {
        while (self.ready < self.count) {
            if (!budget.spend()) return .pending;
            self.prepared[self.ready] = heap.preparePortTransfer(
                self.ports[self.ready].?.port,
                self.origin,
                self.destination.?.identity(),
            ) catch |err| {
                self.refusal = .{ .transfer = err };
                return .complete;
            };
            self.ready += 1;
        }
        return .complete;
    }

    fn advanceRollingBack(self: *GiveCursor, budget: *poll.WorkBudget) poll.Progress(void) {
        while (self.ready != 0) {
            if (!budget.spend()) return .pending;
            self.ready -= 1;
            if (self.prepared[self.ready]) |*transfer| transfer.abort();
            self.prepared[self.ready] = null;
        }
        return .complete;
    }

    fn advanceCommitting(self: *GiveCursor, budget: *poll.WorkBudget) poll.Progress(void) {
        while (self.ready != 0) {
            if (!budget.spend()) return .pending;
            self.ready -= 1;
            if (self.prepared[self.ready]) |*transfer| transfer.commit();
            self.prepared[self.ready] = null;
        }
        return .complete;
    }

    /// Runs one phase to its end without yielding. The phases that must not be
    /// interrupted use this function. Their work is bounded by the cursor's
    /// fixed storage, not by the caller's input.
    fn run(self: *GiveCursor, phase: Phase) void {
        self.phase = phase;
        var budget = poll.unbounded();
        poll.driveVoid(self, .{&budget});
        self.phase = .done;
    }

    /// `SpawnRequest.transfer` hooks. Preparation reserves the child's stack
    /// before it touches a membership, and leaves every origin membership in
    /// place, so a refusal rolls back to exactly the state before the give.
    pub fn prepareScopeTransfer(
        self: *GiveCursor,
        destination: *scheduler_api.TaskScope,
        child: *machine.Fiber,
    ) scheduler_api.ScopeTransferError!void {
        self.child_stack = try child.reserveStack(self.count);
        self.destination = destination;
        self.ready = 0;
        self.run(.preparing);
        switch (self.refusal) {
            .none => {},
            .not_a_port => unreachable,
            .transfer => |err| {
                self.child_stack = null;
                self.run(.rolling_back);
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.Transfer,
                };
            },
        }
    }

    pub fn commitScopeTransfer(self: *GiveCursor) void {
        self.run(.committing);
        var stack = self.child_stack.?;
        self.child_stack = null;
        for (self.ports[0..self.count]) |port| stack.pushBorrowed(port.?);
        std.debug.assert(stack.complete());
    }

    /// Aborts the transfer. The stack reservation needs no undo, because the
    /// failed spawn discards the child, and the child's stack is still empty.
    pub fn abortScopeTransfer(self: *GiveCursor) void {
        self.child_stack = null;
        self.run(.rolling_back);
    }
};

const max_given_ports = machine.max_given_ports;

/// The driver for `@give`. It validates the port list in bounded slices and
/// then performs the spawn that moves the ports, so a long list cannot fill
/// one scheduler step.
const GiveDriver = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .self_owned;
    moved: Value,
    body: Value,
    cursor: GiveCursor,

    pub fn deinit(self: *GiveDriver, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        _ = allocator;
        releases.releaseValue(self.body);
        releases.releaseValue(self.moved);
    }

    pub fn advance(fiber: *Fiber, self: *GiveDriver) MachineError!machine.WorkProgress {
        if (self.cursor.phase == .validating) {
            if (self.cursor.advance(fiber.workBudget()) == .pending) return .stepped;
            if (self.cursor.refusal == .not_a_port)
                return fiber.typeError("a list of ports to give");
            self.cursor.phase = .done;
        }
        const task = try self.spawn(fiber);
        return .{ .output = task };
    }

    fn spawn(self: *GiveDriver, fiber: *Fiber) MachineError!Value {
        return fiber.scheduling().scheduler.spawn(fiber.scheduling().scope, .{
            .parent_fiber = fiber,
            .site = .{ .inherited = fiber.currentRoot() },
            .quotation = self.body.list,
            .transfer = &self.cursor,
        }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io => fiber.fail(.io, "could not start scheduler worker threads"),
            error.Transfer => switch (self.cursor.refusal.transfer) {
                error.NotOwner => fiber.fail(
                    .domain,
                    "@give can only give a port owned by the calling unit",
                ),
                error.ScopeClosing => fiber.fail(.cancelled, "the new unit's scope is closing"),
                error.Closed => fiber.fail(.domain, "@give cannot give a closed port"),
                error.Busy => fiber.fail(.domain, "@give cannot give the same port twice"),
                error.OutOfMemory => error.OutOfMemory,
            },
        };
    }
};

/// Implements `@give`. The driver takes the body only after the driver
/// exists. If creating the driver fails, the local owner in this function
/// still releases the body.
fn give(fiber: *Fiber) MachineError!void {
    try refuseDuringConstruction(fiber, "@give");
    try fiber.require(2);
    var body = try fiber.popQuotation();
    defer body.deinit();
    var moved = try fiber.popList();
    errdefer moved.deinit();

    const moved_count: usize = @intCast(moved.borrow().list.length());
    if (moved_count > max_given_ports)
        return fiber.fail(.domain, "@give accepts at most 16 ports at once");

    const driver = try fiber.allocator.create(GiveDriver);
    // Take the list before building the driver, because reading
    // `driver.moved` inside the literal that initializes it would depend on
    // field order.
    const moved_list = moved.take();
    driver.* = .{
        .moved = moved_list,
        .body = body.take(),
        .cursor = .{
            .origin = fiber.scheduling().scope.identity(),
            .moved = moved_list,
            .count = moved_count,
        },
    };
    fiber.adoptDriver(driver);
}

fn await(fiber: *Fiber) MachineError!void {
    var task = try fiber.popValue();
    defer task.deinit();
    if (task.borrow() != .task) return fiber.typeError("a task");
    try fiber.park(.{ .task = task.take() });
}

fn cancel(fiber: *Fiber) MachineError!void {
    var task = try fiber.popValue();
    defer task.deinit();
    if (task.borrow() != .task) return fiber.typeError("a task");
    fiber.scheduling().scheduler.cancelOwned(task.take());
}

fn cancelSelf(fiber: *Fiber) MachineError!void {
    if (!fiber.scheduling().scheduler.cancelScopeOwner(fiber.scheduling().scope))
        return fiber.fail(.domain, "task.cancel-self is legal only inside a task");
}

fn address(fiber: *Fiber) MachineError!void {
    var task = try fiber.popValue();
    defer task.deinit();
    if (task.borrow() != .task) return fiber.typeError("a task");
    try fiber.pushOwned(try fiber.scheduling().scheduler.taskAddress(task.borrow()));
}

fn selfAddress(fiber: *Fiber) MachineError!void {
    const own = try ownMailbox(fiber, "task.self");
    try fiber.pushOwned(try own.createAddress(fiber.allocator));
}

/// Returns the executing task's mailbox, or fails with a domain error. A root
/// unit has no mailbox, because it owns tasks but is not one, so nothing could
/// ever send to it.
fn ownMailbox(fiber: *Fiber, comptime word: []const u8) MachineError!*mailbox.Mailbox {
    return fiber.scheduling().scheduler.currentMailbox(fiber.scheduling().scope) orelse
        fiber.fail(.domain, word ++ " is legal only inside a task");
}

fn send(fiber: *Fiber) MachineError!void {
    const pair = try fiber.popPair();
    var target = pair[0];
    defer target.deinit();
    var payload = pair[1];
    defer payload.deinit();
    if (target.borrow() != .address) return fiber.typeError("an address followed by a value");
    const check = try mailbox.HandleCheck.init(fiber.allocator, payload.borrow());
    try fiber.startDriver(SendDriver{
        .payload = .init(payload.take()),
        .target = .init(target.take()),
        .check = .init(check),
    });
}

/// The driver for sending. It first checks the payload for task handles,
/// within the work budget, and then queues it. While the target mailbox is
/// full, the driver parks until there is space. The address value keeps the
/// mailbox alive while the driver is parked.
const SendDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    payload: heap.Owned(Value),
    target: heap.Owned(Value),
    check: heap.Owned(mailbox.HandleCheck),
    checked: bool = false,

    pub fn advance(fiber: *Fiber, self: *SendDriver) MachineError!machine.WorkProgress {
        if (!self.checked) {
            const progress = self.check.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Handle => return fiber.fail(.type, "task.send cannot carry a task handle"),
            };
            if (progress == .pending) return .stepped;
            self.checked = true;
        }
        const target = mailbox.Mailbox.fromAddress(self.target.borrow());
        switch (target.enqueue(.{ .value = self.payload.borrow() })) {
            .accepted => {
                _ = self.payload.take();
                return .completed;
            },
            .closed => {
                const reason = try intern.intern("closed");
                const failure = fiber.fail(.io, "task.send target has ended and its mailbox is closed");
                fiber.addErrorReason(.{ .symbol = .{ .name = reason } });
                return failure;
            },
            .full => {
                try fiber.park(.{ .mailbox = .{ .source = target.readinessSource(.space), .deadline = null } });
                return .{ .yielded = .park };
            },
        }
    }
};

fn receive(fiber: *Fiber) MachineError!void {
    _ = try ownMailbox(fiber, "task.receive");
    try fiber.startDriver(ReceiveDriver{ .deadline = null });
}

fn receiveFor(fiber: *Fiber) MachineError!void {
    var duration = try fiber.popValue();
    defer duration.deinit();
    if (duration.borrow() != .int) return fiber.typeError("an integer millisecond duration");
    if (duration.borrow().int < 0) return fiber.fail(.domain, "task.receive-for duration must be nonnegative");
    _ = try ownMailbox(fiber, "task.receive-for");
    const milliseconds: u63 = @intCast(duration.borrow().int);
    const deadline = fiber.scheduling().scheduler.deadlineAfter(milliseconds) catch
        return fiber.fail(.overflow, "task.receive-for deadline lies beyond the clock's range");
    try fiber.startDriver(ReceiveDriver{ .deadline = deadline });
}

/// The driver for receiving. It polls the executing task's own mailbox, and
/// parks until a message or the deadline wakes it. After every wake, it polls
/// the mailbox before it compares the deadline with the scheduler clock, so a
/// message that arrives late is still received instead of a timeout.
const ReceiveDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    deadline: ?scheduler_api.Deadline,

    pub fn advance(fiber: *Fiber, self: *ReceiveDriver) MachineError!machine.WorkProgress {
        const own = fiber.scheduling().scheduler.currentMailbox(fiber.scheduling().scope).?;
        if (own.dequeue()) |message| {
            if (self.deadline == null) return .{ .output = message.value };
            return .{ .output = try machine.outcomeDict(
                fiber.allocator,
                fiber.releases,
                "ok",
                message.value,
            ) };
        }
        if (self.deadline) |deadline| {
            if (deadline.reachedBy(fiber.scheduling().scheduler.now())) {
                var timeout = machine.EclErr.init(.timeout, "task.receive-for timed out");
                defer timeout.retire(fiber.releases);
                const failure = try machine.errorValue(
                    fiber.allocator,
                    fiber.releases,
                    &timeout,
                    .{},
                    null,
                );
                return .{ .output = try machine.outcomeDict(
                    fiber.allocator,
                    fiber.releases,
                    "err",
                    failure,
                ) };
            }
        }
        try fiber.park(.{ .mailbox = .{ .source = own.readinessSource(.receive), .deadline = self.deadline } });
        return .{ .yielded = .park };
    }
};

fn tasks(fiber: *Fiber) MachineError!void {
    try fiber.scheduling().scheduler.installTasksDriver(fiber, fiber.scheduling().scope);
}

fn awaitAny(fiber: *Fiber) MachineError!void {
    var tasks_value = try fiber.popValue();
    defer tasks_value.deinit();
    const task_list = tasks_value.borrow();
    if (task_list != .list) {
        return fiber.typeError("a nonempty list of tasks");
    }
    const count: usize = @intCast(task_list.list.length());
    if (count == 0) {
        return fiber.fail(.domain, "task.await-any requires a nonempty list");
    }
    try fiber.startDriver(AwaitAnyDriver{ .tasks = .init(tasks_value.take()) });
}

fn awaitFor(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var duration = try fiber.popValue();
    defer duration.deinit();
    var task = try fiber.popValue();
    defer task.deinit();
    if (task.borrow() != .task) return fiber.typeError("a task followed by milliseconds");
    if (duration.borrow() != .int) return fiber.typeError("an integer millisecond duration");
    if (duration.borrow().int < 0) return fiber.fail(.domain, "task.await-for duration must be nonnegative");
    const milliseconds: u63 = @intCast(duration.borrow().int);
    fiber.scheduling().scheduler.checkDeadline(milliseconds) catch
        return fiber.fail(.overflow, "task.await-for deadline lies beyond the clock's range");
    try fiber.park(.{ .deadline = .{
        .task = task.take(),
        .milliseconds = milliseconds,
    } });
}

const AwaitAnyDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    tasks: ?heap.Owned(Value),
    index: usize = 0,

    pub fn advance(
        fiber: *Fiber,
        self: *AwaitAnyDriver,
    ) MachineError!machine.WorkProgress {
        const task_values = self.tasks.?.borrow();
        const count: usize = @intCast(task_values.list.length());
        const end = self.index + fiber.workBudget().take(count - self.index);
        while (self.index != end) : (self.index += 1) {
            if (list.atUnchecked(task_values, self.index) != .task) {
                return fiber.failAtIndex(
                    .type,
                    "task.await-any expected only tasks",
                    self.index,
                );
            }
        }
        if (self.index != count) return .stepped;
        _ = self.tasks.?.take();
        self.tasks = null;
        fiber.retireDriver(self);
        try fiber.park(.{ .any = task_values });
        return .detached;
    }
};
