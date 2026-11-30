//! The scheduler: a fixed pool of workers (or a cooperative executor), task
//! records whose result is written once, and structured task scopes.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const machine = @import("machine.zig");
const env = @import("env.zig");
const modules = @import("modules.zig");
const core = @import("scheduler_core.zig");
const external = @import("external.zig");
const poll = @import("poll.zig");
const mailbox = @import("mailbox.zig");
const task_prims = @import("task_prims.zig");

// The work budget of the cooperative executor's current turn. A callback uses
// only this budget, and only during the turn. No pointer to a budget that
// lives on the stack crosses a suspension or enters an extension descriptor.
threadlocal var cooperative_turn: ?struct {
    worker: *const WorkerScheduler,
    budget: *poll.WorkBudget,
} = null;

const Value = value.Value;
const ListHandle = value.ListHandle;
const TaskHandle = value.TaskHandle;

fn blockingIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn fiberDecision(before: core.Fiber, event: core.FiberEvent) core.FiberDecision {
    return core.decideFiber(before, event) catch @panic("invalid scheduler fiber transition");
}

fn waitDecision(before: core.Wait, event: core.WaitEvent) core.WaitDecision {
    return core.decideWait(before, event) catch @panic("invalid scheduler wait transition");
}

fn registrationDecision(
    before: core.Registration,
    event: core.RegistrationEvent,
) core.RegistrationDecision {
    return core.decideRegistration(before, event) catch
        @panic("invalid scheduler registration transition");
}

fn scopeDecision(before: core.Scope, event: core.ScopeEvent) core.ScopeDecision {
    return core.decideScope(before, event) catch @panic("invalid scheduler scope transition");
}

/// Where the scheduler reads monotonic time. `host` samples the process's
/// awake clock. `manual` starts at zero and moves only through
/// `Scheduler.advanceManualClock`, so a deterministic test drives every
/// deadline, sleep, and `clock.now` sample without a real wait anywhere.
pub const ClockSource = enum { host, manual };

/// An absolute instant on the scheduler clock that the clock can reach.
/// `MonotonicClock.deadlineAfter` is the only constructor, and timer state
/// holds deadlines rather than raw timestamps, so an instant the clock could
/// never report cannot be registered and left waiting forever.
pub const Deadline = enum(i96) {
    _,

    pub fn reachedBy(self: Deadline, now: std.Io.Timestamp) bool {
        return now.nanoseconds >= @backingInt(self);
    }

    fn before(self: Deadline, other: Deadline) bool {
        return @backingInt(self) < @backingInt(other);
    }

    /// Returns the same instant as a host wait target. The result is
    /// meaningful only for the `host` clock.
    fn hostInstant(self: Deadline) std.Io.Clock.Timestamp {
        return .{ .raw = .{ .nanoseconds = @backingInt(self) }, .clock = .awake };
    }
};

/// Manual monotonic time. The reading is whole nonnegative milliseconds, the
/// language's own unit, and the only mutation is a checked advance: a step
/// whose sum would leave the range is refused and the stored reading is
/// unchanged, so the clock can neither wrap nor run backwards.
const ManualClock = struct {
    milliseconds: std.atomic.Value(i64),

    fn init() ManualClock {
        return .{ .milliseconds = .init(0) };
    }

    fn reading(self: *const ManualClock) i64 {
        return self.milliseconds.load(.acquire);
    }

    fn now(self: *const ManualClock) std.Io.Timestamp {
        return .{ .nanoseconds = @as(i96, self.reading()) * std.time.ns_per_ms };
    }

    fn advance(self: *ManualClock, milliseconds: u64) error{Overflow}!void {
        const step = std.math.cast(i64, milliseconds) orelse return error.Overflow;
        var current = self.reading();
        while (true) {
            const next = std.math.add(i64, current, step) catch return error.Overflow;
            current = self.milliseconds.cmpxchgWeak(current, next, .acq_rel, .acquire) orelse return;
        }
    }
};

/// The scheduler's monotonic clock. It has one variant per source, so that
/// neither variant holds state that would be meaningless for the other. The
/// tag is fixed at construction, and only the manual reading ever changes.
const MonotonicClock = union(enum) {
    /// The process's awake clock, together with the instant that this
    /// scheduler started, so that the monotonic times given to programs count
    /// from zero.
    host: struct { origin: std.Io.Timestamp },
    /// Moves only through `Scheduler.advanceManualClock`.
    manual: ManualClock,

    fn init(source: ClockSource) MonotonicClock {
        return switch (source) {
            .host => .{ .host = .{ .origin = std.Io.Clock.awake.now(blockingIo()) } },
            .manual => .{ .manual = .init() },
        };
    }

    fn now(self: *const MonotonicClock) std.Io.Timestamp {
        return switch (self.*) {
            .host => std.Io.Clock.awake.now(blockingIo()),
            .manual => |*clock| clock.now(),
        };
    }

    fn origin(self: *const MonotonicClock) std.Io.Timestamp {
        return switch (self.*) {
            .host => |host| host.origin,
            .manual => .zero,
        };
    }

    /// Returns the instant `milliseconds` from now, or `Overflow` when that
    /// instant is later than this clock can ever represent: past the i96
    /// nanoseconds of a host timestamp, or past i64 milliseconds for the
    /// manual clock.
    fn deadlineAfter(self: *const MonotonicClock, milliseconds: u63) error{Overflow}!Deadline {
        return switch (self.*) {
            .host => {
                const current = std.Io.Clock.awake.now(blockingIo());
                const step = std.math.mul(i96, milliseconds, std.time.ns_per_ms) catch
                    return error.Overflow;
                const instant = std.math.add(i96, current.nanoseconds, step) catch
                    return error.Overflow;
                return @fromBackingInt(@intCast(instant));
            },
            .manual => |*clock| {
                const total = std.math.add(i64, clock.reading(), milliseconds) catch
                    return error.Overflow;
                return @fromBackingInt(@intCast(@as(i96, total) * std.time.ns_per_ms));
            },
        };
    }
};

pub const Config = union(enum) {
    cooperative,
    /// A cooperative executor in which the seed chooses which ready entry runs
    /// next, and whether the next step serves ready work or retirement. The
    /// scheduler promises no order among ready work, and this executor lets
    /// tests check that no code depends on one. Admission stays first-come,
    /// because that order is promised.
    cooperative_explored: u64,
    worker_pool: usize,

    pub fn validate(self: Config) error{InvalidWorkerCount}!void {
        switch (self) {
            .cooperative, .cooperative_explored => {},
            .worker_pool => |count| if (count == 0) return error.InvalidWorkerCount,
        }
    }

    fn isCooperative(self: Config) bool {
        return self != .worker_pool;
    }
};

/// How far into the ready queue an explored executor looks for its next
/// entry. A small window keeps the choice cheap, and it can still reorder any
/// pair of entries.
const explored_ready_window = 8;

const TerminalState = union(enum) {
    outcome: Value,
    oom,
};

const WaitKind = enum { one, any, deadline, sleep, external, mailbox };

const FinishingWork = union(enum) {
    out_of_memory,
    language_error,
    success_unstarted,
    success_materializing: list.ValueMaterializer,
    ready: TerminalState,
};

const ExecutionPhase = union(enum) {
    evaluating,
    finishing: FinishingWork,
};

const TaskExecution = struct {
    fiber: machine.Fiber,
    phase: ExecutionPhase = .evaluating,
};

/// The publication state of a task, which owns either an unpublished
/// execution or a final result. The execution's phase is private to its
/// worker, so it may advance without changing the publication tag, which
/// waiters read under the task record's lock.
const TaskPublication = union(enum) {
    constructing,
    active: *TaskExecution,
    published: TerminalState,
};

const TaskHeaderState = union(enum) {
    unpublished,
    published: *TaskHandle,
};

const ParentMembership = union(enum) {
    detached: *TaskScope,
    linked: struct {
        scope: *TaskScope,
        previous: ?*TaskRecord = null,
        next: ?*TaskRecord = null,
    },
};

/// The completion object of one parked root unit. A worker-pool root blocks
/// on it without competing for the worker queue. A cooperative root instead
/// keeps running other fibers (`runNextCooperative`) until its own wait
/// completes, because no other thread would run the fiber that completes it,
/// and a cooperative Session would otherwise deadlock.
const RootWaiter = struct {
    fiber: *machine.Fiber,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    ready: bool = false,

    // Completion has exactly one waiter, so the root waiter has its own
    // condition. If it shared the worker queue's condition, an idle worker
    // could consume a notification meant for this parked root unit. Holding
    // the mutex also keeps the waiter, which lives on the stack, alive until
    // publication finishes.
    fn publish(self: *RootWaiter, result: machine.ParkResume) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        self.fiber.installParkResume(result);
        self.ready = true;
        self.changed.signal(blockingIo());
    }

    fn completed(self: *RootWaiter) bool {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        return self.ready;
    }

    fn awaitCompletion(self: *RootWaiter) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        while (!self.ready) self.changed.waitUncancelable(blockingIo(), &self.mutex);
    }
};

const WaitOwner = union(enum) {
    task: *TaskRecord,
    root: *RootWaiter,
};

const QueueItem = union(enum) {
    task: *TaskRecord,
    cancellation: *TaskRecord,
    wait: *WaitSet,
    external_group: *ExternalGroupState,
    cooperative: *Cooperative,
};

const QueueEntry = struct {
    item: QueueItem,
    membership: union(enum) { detached, linked: ?*QueueEntry } = .detached,
};

/// The admission state of one evaluation. A waiting evaluation holds its FIFO
/// position, and a grant reserves one admission permit until the slice returns.
/// Every transition happens under the scheduler queue lock.
const Admission = struct {
    owner: union(enum) { root, task: *TaskRecord },
    state: union(enum) {
        idle,
        waiting: struct { previous: ?*Admission, next: ?*Admission = null },
        granted,
    } = .idle,

    fn coreState(self: *const Admission) core.AdmissionNode {
        return switch (self.state) {
            .idle => .idle,
            .waiting => .waiting,
            .granted => .granted,
        };
    }
};

const ExecutorArbitration = struct {
    // Destroying an object involves the allocator and typed retirement work,
    // so it costs more than one iteration of a scalar kernel. The executor
    // returns to execution and control between batches, even when running
    // tasks keep adding to the retirement queue.
    const retirement_quantum = 256;
    next: core.ExecutorTurn = .ready,
    explored_due: ?core.ExecutorTurn = null,

    fn chooseExplored(self: *ExecutorArbitration, ready: bool, retirement: bool, random: std.Random) ?core.ExecutorTurn {
        const preferred: core.ExecutorTurn = if (random.boolean()) .ready else .retirement;
        const decision = core.chooseExploredExecutorTurn(self.explored_due, preferred, ready, retirement) orelse return null;
        self.explored_due = decision.next;
        return decision.turn;
    }

    fn choose(self: *ExecutorArbitration, ready: bool, retirement: bool) ?core.ExecutorTurn {
        const chosen = core.chooseExecutorTurn(self.next, ready, retirement) orelse return null;
        self.next = chosen.next;
        return chosen.turn;
    }
};

const WaitRegistration = struct {
    wait: *WaitSet,
    refs: std.atomic.Value(usize) = .init(1),
    cell: ?*TaskRecord = null,
    index: u32 = 0,
    previous: ?*WaitRegistration = null,
    next: ?*WaitRegistration = null,
    phase: core.Registration = .directory,

    fn retain(self: *WaitRegistration) void {
        const old = self.refs.fetchAdd(1, .monotonic);
        std.debug.assert(old != 0 and old != std.math.maxInt(usize));
    }

    fn release(self: *WaitRegistration) void {
        const old = self.refs.fetchSub(1, .release);
        std.debug.assert(old != 0);
        if (old != 1) return;
        _ = self.refs.load(.acquire);
        std.debug.assert(self.phase == .retired);
        self.wait.registrationRetired();
    }
};

/// A wait's entry in the timer heap. A node holds a deadline only while it is
/// linked, so no detached node can hold a stale deadline that code might read
/// by mistake.
const TimerNode = struct {
    target: union(enum) { wait: *WaitSet, cooperative: *Cooperative },
    membership: union(enum) {
        detached,
        linked: struct { index: usize, deadline: Deadline },
    } = .detached,

    fn deadline(self: *const TimerNode) Deadline {
        return switch (self.membership) {
            .linked => |linked| linked.deadline,
            .detached => unreachable,
        };
    }

    fn relink(self: *TimerNode, index: usize) void {
        self.membership = .{ .linked = .{ .index = index, .deadline = self.deadline() } };
    }
};

const timer_chunk_capacity = 64;
const TimerChunk = [timer_chunk_capacity]?*TimerNode;

const TimerHeap = struct {
    chunks: std.ArrayList(*TimerChunk) = .empty,
    len: usize = 0,
    reservations: usize = 0,

    fn deinit(self: *TimerHeap, allocator: std.mem.Allocator) void {
        std.debug.assert(self.len == 0);
        for (self.chunks.items) |chunk| allocator.destroy(chunk);
        self.chunks.deinit(allocator);
        self.* = .{};
    }

    fn peek(self: *const TimerHeap) ?*TimerNode {
        if (self.len == 0) return null;
        return self.get(0);
    }

    fn ensureCapacity(self: *TimerHeap, allocator: std.mem.Allocator, count: usize) error{OutOfMemory}!void {
        if (count <= self.chunks.items.len * timer_chunk_capacity) return;
        const chunk = try allocator.create(TimerChunk);
        errdefer allocator.destroy(chunk);
        chunk.* = @as([timer_chunk_capacity]?*TimerNode, @splat(null));
        try self.chunks.append(allocator, chunk);
    }

    fn reserve(self: *TimerHeap, allocator: std.mem.Allocator) error{OutOfMemory}!void {
        try self.ensureCapacity(allocator, self.len + self.reservations + 1);
        self.reservations += 1;
    }

    fn insert(self: *TimerHeap, allocator: std.mem.Allocator, node: *TimerNode, deadline: Deadline) error{OutOfMemory}!void {
        // An ordinary wait must not use capacity that was reserved for other
        // work, so the reservations are counted here too.
        try self.ensureCapacity(allocator, self.len + self.reservations + 1);
        self.insertPrepared(node, deadline);
    }

    fn insertReserved(self: *TimerHeap, node: *TimerNode, deadline: Deadline) void {
        self.reservations -= 1;
        self.insertPrepared(node, deadline);
    }

    fn insertPrepared(self: *TimerHeap, node: *TimerNode, deadline: Deadline) void {
        std.debug.assert(node.membership == .detached);
        const index = self.len;
        self.len += 1;
        self.set(index, node);
        node.membership = .{ .linked = .{ .index = index, .deadline = deadline } };
        self.siftUp(index);
    }

    fn remove(self: *TimerHeap, node: *TimerNode) void {
        const index = switch (node.membership) {
            .linked => |linked| linked.index,
            .detached => unreachable,
        };
        std.debug.assert(index < self.len and self.get(index) == node);
        const last_index = self.len - 1;
        const last = self.get(last_index);
        self.set(last_index, null);
        self.len = last_index;
        node.membership = .detached;
        switch (node.target) {
            .wait => {},
            .cooperative => self.reservations += 1,
        }
        if (index == last_index) return;
        self.set(index, last);
        last.relink(index);
        if (index > 0 and earlier(last, self.get((index - 1) / 2)))
            self.siftUp(index)
        else
            self.siftDown(index);
    }

    fn siftUp(self: *TimerHeap, initial: usize) void {
        var index = initial;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (!earlier(self.get(index), self.get(parent))) return;
            self.swap(index, parent);
            index = parent;
        }
    }

    fn siftDown(self: *TimerHeap, initial: usize) void {
        var index = initial;
        while (true) {
            const left = index * 2 + 1;
            if (left >= self.len) return;
            const right = left + 1;
            const child = if (right < self.len and earlier(self.get(right), self.get(left)))
                right
            else
                left;
            if (!earlier(self.get(child), self.get(index))) return;
            self.swap(index, child);
            index = child;
        }
    }

    fn swap(self: *TimerHeap, left: usize, right: usize) void {
        const left_node = self.get(left);
        const right_node = self.get(right);
        self.set(left, right_node);
        self.set(right, left_node);
        left_node.relink(right);
        right_node.relink(left);
    }

    fn get(self: *const TimerHeap, index: usize) *TimerNode {
        return self.chunks.items[index / timer_chunk_capacity].*[index % timer_chunk_capacity].?;
    }

    fn set(self: *TimerHeap, index: usize, node: ?*TimerNode) void {
        self.chunks.items[index / timer_chunk_capacity].*[index % timer_chunk_capacity] = node;
    }

    fn earlier(left: *const TimerNode, right: *const TimerNode) bool {
        return left.deadline().before(right.deadline());
    }
};

/// One parked fiber's wait, on tasks, a deadline, a sleep, external
/// readiness, or a mailbox. `advanceSetup` creates the registrations in
/// bounded steps, and the wait becomes active only after every registration
/// and its timer are in place. Every possible result (a task completion,
/// cancellation, a timeout, readiness, or a failure) is a candidate for the
/// one `core.Wait` state. The first candidate is selected, later candidates
/// are ignored, and only the selected result is delivered and runs cleanup.
const WaitSet = struct {
    allocator: std.mem.Allocator,
    scheduler: *const WorkerScheduler,
    owner: WaitOwner,
    kind: WaitKind,
    refs: std.atomic.Value(usize) = .init(1),
    mutex: std.Io.Mutex = .init,
    policy: core.Wait = .registering,
    queue: QueueEntry,
    registrations: []WaitRegistration,
    canonical: []CanonicalEntry,
    wake_handles: usize = 0,
    external_registration: ?external.ReadinessRegistration = null,
    state: State,
    timer: TimerNode,
    absolute_deadline: ?Deadline = null,

    const State = union(enum) {
        initializing: struct {
            request: machine.ParkRequest,
            registrations: usize = 0,
            canonical: usize = 0,
        },
        finding_duplicate: struct {
            request: machine.ParkRequest,
            index: usize = 0,
            probe: usize = 0,
        },
        registering: struct {
            request: machine.ParkRequest,
            index: usize,
        },
        registering_external: machine.ParkRequest,
        timer: machine.ParkRequest,
        release_request: machine.ParkRequest,
        activating,
        ready,
        delivering: struct {
            result: machine.ParkResume,
            cleanup_index: usize = 0,
            cell_release_index: usize = 0,
            awaiting_handles: bool = false,
        },
        discard: machine.ParkRequest,
        complete,
    };

    const CanonicalEntry = struct {
        cell: ?*TaskRecord = null,
        index: u32 = 0,
    };

    const DeliveryProgress = enum { yielded, waiting, complete };

    fn create(
        scheduler: *const WorkerScheduler,
        owner: WaitOwner,
        request: machine.ParkRequest,
    ) error{OutOfMemory}!*WaitSet {
        const kind = requestKind(request);
        const count = request.taskCount();
        const self = try scheduler.allocator().create(WaitSet);
        errdefer scheduler.allocator().destroy(self);
        const registrations = try scheduler.allocator().alloc(WaitRegistration, count);
        errdefer scheduler.allocator().free(registrations);
        const canonical_capacity = if (kind == .any) capacity: {
            const doubled = std.math.mul(usize, count, 2) catch return error.OutOfMemory;
            break :capacity std.math.ceilPowerOfTwo(usize, @max(doubled, 2)) catch
                return error.OutOfMemory;
        } else 0;
        const canonical = try scheduler.allocator().alloc(CanonicalEntry, canonical_capacity);
        errdefer scheduler.allocator().free(canonical);
        self.* = .{
            .allocator = scheduler.allocator(),
            .scheduler = scheduler,
            .owner = owner,
            .kind = kind,
            .registrations = registrations,
            .canonical = canonical,
            .state = .{ .initializing = .{ .request = request } },
            .timer = .{ .target = .{ .wait = self } },
            .queue = .{ .item = .{ .wait = self } },
        };
        return self;
    }

    fn retain(self: *WaitSet) void {
        const old = self.refs.fetchAdd(1, .monotonic);
        std.debug.assert(old != 0 and old != std.math.maxInt(usize));
    }

    fn release(self: *WaitSet) void {
        const old = self.refs.fetchSub(1, .release);
        std.debug.assert(old != 0);
        if (old != 1) return;
        _ = self.refs.load(.acquire);
        std.debug.assert(self.wake_handles == 0);
        std.debug.assert(self.timer.membership == .detached);
        std.debug.assert(self.registrations.len == 0);
        std.debug.assert(self.canonical.len == 0);
        std.debug.assert(self.state == .complete);
        self.allocator.destroy(self);
    }

    fn registrationRetired(self: *WaitSet) void {
        var enqueue = false;
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        std.debug.assert(self.wake_handles != 0);
        self.wake_handles -= 1;
        if (self.wake_handles == 0) switch (self.state) {
            .delivering => |*delivery| if (delivery.awaiting_handles) {
                delivery.awaiting_handles = false;
                enqueue = true;
            },
            else => {},
        };
        std.Io.Threaded.mutexUnlock(&self.mutex);
        if (enqueue) self.scheduler.enqueueWait(self);
    }

    fn select(self: *WaitSet, candidate: core.WakeReason) void {
        // Delivery releases the owner's reference and the registrations'
        // references. A selector therefore takes its own reference, because a
        // competing selector can perform that delivery while this call is
        // still reading the winner.
        self.retain();
        defer self.release();
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        const arbitrated = self.arbitrateDeadlineLocked(candidate);
        const decision = waitDecision(
            self.policy,
            .{ .candidate = arbitrated },
        );
        self.policy = decision.next;
        std.Io.Threaded.mutexUnlock(&self.mutex);
        self.performWaitCommand(decision.command);
    }

    fn arbitrateDeadlineLocked(
        self: *WaitSet,
        candidate: core.WakeReason,
    ) core.WakeReason {
        const deadline = self.absolute_deadline orelse return candidate;
        return switch (self.policy) {
            .registering, .active => if (deadline.reachedBy(self.scheduler.now()))
                .timeout
            else
                candidate,
            .selected, .delivered => candidate,
        };
    }

    fn addTimer(self: *WaitSet, milliseconds: u63) error{ Io, OutOfMemory, Overflow }!void {
        // The wait's deadline is computed before the timer thread is created
        // on first use. A deadline that expires while the thread is being
        // created is resolved here, while selectors are excluded, so the
        // startup delay can neither extend the timeout nor let a later
        // completion win over it. `deadlineAfter` refuses an instant that the
        // clock can never reach, so no unreachable deadline enters the heap.
        return self.addAbsoluteTimer(try self.scheduler.deadlineAfter(milliseconds));
    }

    fn addAbsoluteTimer(self: *WaitSet, deadline: Deadline) error{ Io, OutOfMemory }!void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        if (self.policy != .registering) {
            std.Io.Threaded.mutexUnlock(&self.mutex);
            return;
        }
        self.absolute_deadline = deadline;
        if (deadline.reachedBy(self.scheduler.now())) {
            const decision = waitDecision(self.policy, .{ .candidate = .timeout });
            self.policy = decision.next;
            std.Io.Threaded.mutexUnlock(&self.mutex);
            self.performWaitCommand(decision.command);
            return;
        }
        self.scheduler.ensureTimer() catch |err| {
            std.Io.Threaded.mutexUnlock(&self.mutex);
            return err;
        };
        if (deadline.reachedBy(self.scheduler.now())) {
            const decision = waitDecision(self.policy, .{ .candidate = .timeout });
            self.policy = decision.next;
            std.Io.Threaded.mutexUnlock(&self.mutex);
            self.performWaitCommand(decision.command);
            return;
        }
        const scheduler_state = self.scheduler.privateState();
        std.Io.Threaded.mutexLockUncancelable(&scheduler_state.timer_mutex);
        scheduler_state.timer_heap.insert(self.scheduler.allocator(), &self.timer, deadline) catch {
            std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
            std.Io.Threaded.mutexUnlock(&self.mutex);
            return error.OutOfMemory;
        };
        if (deadline.reachedBy(self.scheduler.now())) {
            scheduler_state.timer_heap.remove(&self.timer);
            const decision = waitDecision(self.policy, .{ .candidate = .timeout });
            self.policy = decision.next;
            std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
            std.Io.Threaded.mutexUnlock(&self.mutex);
            self.performWaitCommand(decision.command);
            return;
        }
        self.retain();
        std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
        std.Io.Threaded.mutexUnlock(&self.mutex);
        scheduler_state.timer_wake.set(blockingIo());
    }

    fn activate(self: *WaitSet) void {
        // Publishing `active` lets another selector deliver the wait and
        // release the wait set's owner reference. This call therefore keeps
        // its own reference until its own delivery attempt has returned.
        self.retain();
        defer self.release();
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        const decision = waitDecision(self.policy, .activate);
        self.policy = decision.next;
        std.Io.Threaded.mutexUnlock(&self.mutex);
        self.performWaitCommand(decision.command);
    }

    fn performWaitCommand(self: *WaitSet, command: core.WaitCommand) void {
        switch (command) {
            .none => return,
            .deliver => {},
        }
        self.scheduler.enqueueWait(self);
    }

    fn discard(self: *WaitSet) void {
        std.debug.assert(self.policy == .registering);
        const request = switch (self.state) {
            .initializing => |initializing| request: {
                std.debug.assert(initializing.registrations == 0);
                std.debug.assert(initializing.canonical == 0);
                break :request initializing.request;
            },
            else => unreachable,
        };
        self.state = .{ .discard = request };
        self.scheduler.enqueueWait(self);
    }

    /// Returns the park result for `reason`. The wait kind selects the kind of
    /// result, so a sleep can produce only a sleep result and a task wait can
    /// produce only a task result. The wake reason then selects the variant
    /// within that kind of result.
    fn materializeResume(self: *WaitSet, reason: core.WakeReason) machine.ParkResume {
        return switch (self.kind) {
            .sleep => .{ .sleep = switch (reason) {
                .timeout => .elapsed,
                .cancellation => .cancelled,
                .io => .io,
                .overflow => .overflow,
                .out_of_memory => .out_of_memory,
                .task, .external_ready, .external_io => unreachable,
            } },
            .external => .{ .external = switch (reason) {
                .external_ready => .{ .wake = .ready },
                .external_io => .{ .wake = .io },
                .cancellation => .cancelled,
                .io => .io,
                .out_of_memory => .out_of_memory,
                .timeout => .timeout,
                .task, .overflow => unreachable,
            } },
            // A mailbox reports only readiness, never its own failure. Its
            // deadline is an ordinary wake, because the driver reads the
            // clock itself.
            .mailbox => .{ .mailbox = switch (reason) {
                .external_ready, .timeout => .ready,
                .cancellation => .cancelled,
                .io => .io,
                .out_of_memory => .out_of_memory,
                .task, .overflow, .external_io => unreachable,
            } },
            .one, .any, .deadline => .{ .task_wait = switch (reason) {
                .task => |index| outcome: {
                    const cell = self.registrations[index].cell.?;
                    const terminal_value = cell.terminalOwned() catch break :outcome .out_of_memory;
                    const outcome_value = terminal_value orelse unreachable;
                    break :outcome if (self.kind == .any)
                        .{ .indexed = .{ .index = index, .outcome = outcome_value } }
                    else
                        .{ .outcome = outcome_value };
                },
                .timeout => .timeout,
                .cancellation => .cancelled,
                .io => .io,
                .overflow => .overflow,
                .out_of_memory => .out_of_memory,
                .external_ready, .external_io => unreachable,
            } },
        };
    }

    /// Performs setup work, and returns whether setup is finished. Setup
    /// charges the work budget that the scheduler gives this step.
    fn advanceSetup(self: *WaitSet, work: *poll.WorkBudget) bool {
        while (!work.exhausted()) switch (self.state) {
            .initializing => |*initializing| {
                if (initializing.registrations != self.registrations.len) {
                    self.registrations[initializing.registrations] = .{ .wait = self };
                    initializing.registrations += 1;
                    self.wake_handles += 1;
                    _ = work.spend();
                    continue;
                }
                if (initializing.canonical != self.canonical.len) {
                    self.canonical[initializing.canonical] = .{};
                    initializing.canonical += 1;
                    _ = work.spend();
                    continue;
                }
                const request = initializing.request;
                self.state = switch (request) {
                    .external, .external_until, .mailbox => .{ .registering_external = request },
                    else => .{ .finding_duplicate = .{ .request = request } },
                };
            },
            .finding_duplicate => |*finding| {
                if (finding.index == self.registrations.len) {
                    const request = finding.request;
                    self.state = .{ .timer = request };
                    continue;
                }
                if (self.kind != .any) {
                    const registering = finding.*;
                    self.state = .{ .registering = .{
                        .request = registering.request,
                        .index = registering.index,
                    } };
                    continue;
                }
                const cell = requestRecord(finding.request, finding.index);
                if (finding.probe == 0) finding.probe = canonicalStart(
                    cell,
                    self.canonical.len,
                );
                const entry = &self.canonical[finding.probe - 1];
                if (entry.cell == null) {
                    entry.* = .{ .cell = cell, .index = @intCast(finding.index) };
                    const registering = finding.*;
                    self.state = .{ .registering = .{
                        .request = registering.request,
                        .index = registering.index,
                    } };
                } else if (entry.cell == cell) {
                    const terminal = self.registerCell(
                        finding.index,
                        cell,
                        entry.index,
                        false,
                    );
                    if (terminal) self.select(.{ .task = entry.index });
                    finding.index += 1;
                    finding.probe = 0;
                } else finding.probe = finding.probe % self.canonical.len + 1;
                _ = work.spend();
            },
            .registering => |registering| {
                const cell = requestRecord(registering.request, registering.index);
                const terminal = self.registerCell(
                    registering.index,
                    cell,
                    @intCast(registering.index),
                    true,
                );
                if (terminal) self.select(.{ .task = @intCast(registering.index) });
                self.state = .{ .finding_duplicate = .{
                    .request = registering.request,
                    .index = registering.index + 1,
                } };
                _ = work.spend();
            },
            .registering_external => |request| {
                const source = switch (request) {
                    .external => |source| source,
                    .external_until => |timed| blk: {
                        self.addAbsoluteTimer(timed.deadline) catch |err| {
                            self.select(switch (err) {
                                error.Io => .io,
                                error.OutOfMemory => .out_of_memory,
                            });
                        };
                        break :blk timed.source;
                    },
                    .mailbox => |waiting| blk: {
                        if (waiting.deadline) |deadline| self.addAbsoluteTimer(deadline) catch |err| {
                            self.select(switch (err) {
                                error.Io => .io,
                                error.OutOfMemory => .out_of_memory,
                            });
                        };
                        break :blk waiting.source;
                    },
                    else => unreachable,
                };
                std.Io.Threaded.mutexLockUncancelable(&self.mutex);
                const terminal = self.policy != .registering;
                std.Io.Threaded.mutexUnlock(&self.mutex);
                if (terminal) {
                    self.state = .{ .release_request = request };
                    continue;
                }
                const target = external.wakeTarget(WaitSet, self);
                const registered = source.register(target) catch {
                    self.select(.out_of_memory);
                    self.state = .{ .release_request = request };
                    _ = work.spend();
                    continue;
                };
                switch (registered) {
                    .ready => |reason| self.select(switch (reason) {
                        .ready => .external_ready,
                        .io => .external_io,
                    }),
                    .registered => |registration| self.external_registration = registration,
                }
                self.state = .{ .release_request = request };
                _ = work.spend();
            },
            .timer => |request| {
                const milliseconds: ?u63 = switch (request) {
                    .deadline => |deadline| deadline.milliseconds,
                    .sleep => |duration| duration,
                    .task, .any, .external, .external_until, .mailbox => null,
                    .close_scope => unreachable,
                };
                if (milliseconds) |duration| {
                    self.addTimer(duration) catch |err| switch (err) {
                        error.Io => self.select(.io),
                        error.OutOfMemory => self.select(.out_of_memory),
                        error.Overflow => self.select(.overflow),
                    };
                }
                self.state = .{ .release_request = request };
            },
            .release_request => |request| {
                request.deinit(self.scheduler.releaseDomain());
                self.state = .activating;
                _ = work.spend();
            },
            .activating => {
                // `activate` publishes the wait set, and publication lets
                // another selector deliver the wait and release the last
                // reference. As a result, `self` may be freed as soon as
                // `activate` returns. The phase therefore advances before the
                // publication, and this branch touches nothing afterward.
                self.state = .ready;
                self.activate();
                return true;
            },
            .ready => return true,
            .delivering, .discard, .complete => unreachable,
        };
        return false;
    }

    fn requestRecord(request: machine.ParkRequest, index: usize) *TaskRecord {
        return taskRecord(request.taskAt(index)).?;
    }

    fn registerCell(
        self: *WaitSet,
        index: usize,
        cell: *TaskRecord,
        wake_index: u32,
        link: bool,
    ) bool {
        const registration = &self.registrations[index];
        std.debug.assert(registration.cell == null);
        registration.cell = cell;
        registration.index = wake_index;
        heap.incRef(cell.handle());
        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        const terminal = switch (cell.publication) {
            .constructing => unreachable,
            .active => false,
            .published => true,
        };
        if (!terminal and link) {
            const linked = registrationDecision(registration.phase, .link);
            registration.phase = linked.next;
            if (linked.command.retain_external) registration.retain();
            linkRegistrationLocked(cell, registration);
        }
        std.Io.Threaded.mutexUnlock(&cell.mutex);
        return terminal;
    }

    /// Performs delivery work. Registration cleanup and the release of task
    /// record references both charge the one work budget that the scheduler
    /// gives this delivery step.
    fn advanceDelivery(self: *WaitSet, work: *poll.WorkBudget) DeliveryProgress {
        switch (self.state) {
            .discard => |request| return self.advanceDiscard(request),
            .ready => {
                const reason = self.deliveredReason();
                const result = self.materializeResume(reason);
                std.Io.Threaded.mutexLockUncancelable(&self.mutex);
                std.debug.assert(self.state == .ready);
                self.state = .{ .delivering = .{ .result = result } };
                std.Io.Threaded.mutexUnlock(&self.mutex);
            },
            .delivering => {},
            .initializing,
            .finding_duplicate,
            .registering,
            .registering_external,
            .timer,
            .release_request,
            .activating,
            .complete,
            => unreachable,
        }
        const reason = self.deliveredReason();
        const delivery = &self.state.delivering;
        if (self.external_registration) |registration| {
            var owned = registration;
            self.external_registration = null;
            owned.cancel();
            _ = work.spend();
        }
        while (delivery.cleanup_index != self.registrations.len and work.spend()) {
            const registration = &self.registrations[delivery.cleanup_index];
            const command = if (registration.cell) |cell| command: {
                std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                const cleanup = registrationDecision(registration.phase, .cleanup);
                registration.phase = cleanup.next;
                if (cleanup.command.unlink) unlinkRegistrationLocked(registration);
                std.Io.Threaded.mutexUnlock(&cell.mutex);
                break :command cleanup.command;
            } else command: {
                const cleanup = registrationDecision(registration.phase, .cleanup);
                registration.phase = cleanup.next;
                break :command cleanup.command;
            };
            if (command.release_external) registration.release();
            if (command.release_directory) registration.release();
            delivery.cleanup_index += 1;
        }
        if (delivery.cleanup_index != self.registrations.len) return .yielded;
        self.removeTimer();
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        if (self.wake_handles != 0) {
            delivery.awaiting_handles = true;
            std.Io.Threaded.mutexUnlock(&self.mutex);
            return .waiting;
        }
        std.Io.Threaded.mutexUnlock(&self.mutex);

        while (delivery.cell_release_index != self.registrations.len and work.spend()) {
            const registration = &self.registrations[delivery.cell_release_index];
            if (registration.cell) |cell| self.scheduler.releaseDomain().releaseHeader(cell.handle());
            registration.cell = null;
            delivery.cell_release_index += 1;
        }
        if (delivery.cell_release_index != self.registrations.len) return .yielded;
        self.allocator.free(self.registrations);
        self.registrations = &.{};
        self.allocator.free(self.canonical);
        self.canonical = &.{};
        const result = delivery.result;
        self.state = .complete;
        self.wakeOwner(reason, result);
        self.release();
        return .complete;
    }

    fn deliveredReason(self: *WaitSet) core.WakeReason {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        return switch (self.policy) {
            .delivered => |reason| reason,
            .registering, .selected, .active => unreachable,
        };
    }

    fn advanceDiscard(self: *WaitSet, request: machine.ParkRequest) DeliveryProgress {
        request.deinit(self.scheduler.releaseDomain());
        self.allocator.free(self.registrations);
        self.registrations = &.{};
        self.allocator.free(self.canonical);
        self.canonical = &.{};
        self.state = .complete;
        self.release();
        return .complete;
    }

    fn removeTimer(self: *WaitSet) void {
        const scheduler_state = self.scheduler.privateState();
        std.Io.Threaded.mutexLockUncancelable(&scheduler_state.timer_mutex);
        const owned = self.timer.membership == .linked;
        if (owned) scheduler_state.timer_heap.remove(&self.timer);
        std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
        if (owned) {
            scheduler_state.timer_wake.set(blockingIo());
            self.release();
        }
    }

    fn wakeOwner(
        self: *WaitSet,
        reason: core.WakeReason,
        park_result: machine.ParkResume,
    ) void {
        switch (self.owner) {
            .task => |cell| {
                std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                const fiber = cell.evaluatingFiber();
                std.debug.assert(cell.waitset == self);
                const decision = fiberDecision(cell.policy, .{ .wake = reason });
                cell.policy = decision.next;
                cell.waitset = null;
                fiber.installParkResume(park_result);
                std.Io.Threaded.mutexUnlock(&cell.mutex);
                std.debug.assert(decision.command == .enqueue);
                self.scheduler.enqueueTask(cell);
            },
            .root => |root| root.publish(park_result),
        }
    }

    pub fn retainExternalWake(self: *WaitSet) void {
        self.retain();
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        self.wake_handles += 1;
        std.Io.Threaded.mutexUnlock(&self.mutex);
    }

    pub fn releaseExternalWake(self: *WaitSet) void {
        var enqueue = false;
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        std.debug.assert(self.wake_handles != 0);
        self.wake_handles -= 1;
        if (self.wake_handles == 0) switch (self.state) {
            .delivering => |*delivery| if (delivery.awaiting_handles) {
                delivery.awaiting_handles = false;
                enqueue = true;
            },
            else => {},
        };
        std.Io.Threaded.mutexUnlock(&self.mutex);
        if (enqueue) self.scheduler.enqueueWait(self);
        self.release();
    }

    pub fn wakeExternal(self: *WaitSet, reason: external.Wake) void {
        self.select(switch (reason) {
            .ready => .external_ready,
            .io => .external_io,
        });
    }
};

pub const TaskScope = struct {
    scheduler: *const WorkerScheduler,
    mutex: std.Io.Mutex = .init,
    quiescent: std.Io.Condition = .init,
    first: ?*TaskRecord = null,
    last: ?*TaskRecord = null,
    external_first: ?*ExternalNode = null,
    external_last: ?*ExternalNode = null,
    external_cancel_next: ?*ExternalNode = null,
    policy: core.Scope = .{ .open = 0 },
    closing_owner: ?union(enum) { task: *TaskRecord, external_group: *ExternalGroupState } = null,
    cancellation_walk_active: bool = false,
    owner: ?*TaskRecord = null,

    pub fn init(scheduler: *const WorkerScheduler) TaskScope {
        return .{ .scheduler = scheduler };
    }

    /// Returns this task scope's identity, which ports and resources compare
    /// to check ownership without referring to the `TaskScope` type.
    pub fn identity(self: *TaskScope) *external.ScopeIdentity {
        return @ptrCast(self);
    }

    /// Returns the task scope that an identity denotes. Every identity is
    /// created by `identity`, so this function is its exact inverse.
    pub fn fromIdentity(scope: *external.ScopeIdentity) *TaskScope {
        return @ptrCast(@alignCast(scope));
    }

    pub fn pending(self: *TaskScope) usize {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        return self.policy.childCount();
    }
};

const ExternalGroupState = struct {
    allocator: std.mem.Allocator,
    scope: TaskScope,
    refs: std.atomic.Value(usize) = .init(1),
    queue: QueueEntry,
    parent: *anyopaque,
    retain_parent: *const fn (*anyopaque) void,
    release_parent: *const fn (*anyopaque) void,
    complete_parent: *const fn (*anyopaque) void,
    phase: union(enum) { open, cancelling: ScopeCancellationCursor, waiting, closed } = .open,

    fn retain(self: *@This()) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    fn release(self: *@This()) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        switch (self.phase) {
            .open => if (self.scope.policy.childCount() != 0) @panic("destroying a populated external group"),
            .closed => {},
            .cancelling, .waiting => @panic("destroying a closing external group"),
        }
        // A closed group can outlive the scheduler, because a controller's
        // retirement callback may release the final reference to the parent
        // after teardown. Destruction therefore uses the allocator stored in
        // the allocation, never the scheduler, which may already be gone.
        self.allocator.destroy(self);
    }
    fn advance(self: *@This()) void {
        if (!self.phase.cancelling.advance()) {
            self.scope.scheduler.enqueue(&self.queue);
            return;
        }
        self.phase.cancelling.deinit();
        std.Io.Threaded.mutexLockUncancelable(&self.scope.mutex);
        self.scope.cancellation_walk_active = false;
        const closed = self.scope.policy.childCount() == 0;
        self.phase = if (closed) .closed else .waiting;
        if (closed) self.scope.quiescent.broadcast(blockingIo()) else self.scope.closing_owner = .{ .external_group = self };
        std.Io.Threaded.mutexUnlock(&self.scope.mutex);
        if (closed) self.complete();
    }
    fn quiescent(self: *@This()) void {
        std.Io.Threaded.mutexLockUncancelable(&self.scope.mutex);
        self.phase = .closed;
        self.scope.quiescent.broadcast(blockingIo());
        std.Io.Threaded.mutexUnlock(&self.scope.mutex);
        self.complete();
    }
    fn complete(self: *@This()) void {
        self.complete_parent(self.parent);
        self.release_parent(self.parent);
        self.release();
    }
};

/// An external group: a group, created by an owner, that holds only external
/// children and closes in the same way as a task scope.
/// Closing the group queues the same bounded cancellation work that tasks use,
/// so it never enters the interpreter on a controller thread. The parent owns
/// this handle and outlives the group's open phase. While the group closes,
/// it holds references to itself and to the parent until every child has
/// finished its final retirement.
pub const ExternalGroup = opaque {
    fn state(self: *@This()) *ExternalGroupState {
        return @ptrCast(@alignCast(self));
    }
    pub fn create(scheduler: *const WorkerScheduler, comptime Parent: type, parent: *Parent) error{OutOfMemory}!*ExternalGroup {
        const Callbacks = struct {
            fn retain(raw: *anyopaque) void {
                const owner: *Parent = @ptrCast(@alignCast(raw));
                owner.retainReadiness();
            }
            fn release(raw: *anyopaque) void {
                const owner: *Parent = @ptrCast(@alignCast(raw));
                owner.releaseReadiness();
            }
            fn complete(raw: *anyopaque) void {
                const owner: *Parent = @ptrCast(@alignCast(raw));
                owner.childrenClosed();
            }
        };
        const owned = try scheduler.allocator().create(ExternalGroupState);
        owned.* = .{
            .allocator = scheduler.allocator(),
            .scope = TaskScope.init(scheduler),
            .queue = .{ .item = .{ .external_group = owned } },
            .parent = parent,
            .retain_parent = Callbacks.retain,
            .release_parent = Callbacks.release,
            .complete_parent = Callbacks.complete,
        };
        return @ptrCast(owned);
    }
    pub fn retain(self: *@This()) void {
        self.state().retain();
    }
    pub fn release(self: *@This()) void {
        self.state().release();
    }
    /// Publishes `incoming` into the group's task scope, and returns whether
    /// the group accepted them. This function takes ownership of the incoming
    /// references on every outcome. A closed group accepts no members.
    pub fn publish(self: *@This(), incoming: [16]?external.ScopeMember, guard: anytype) ExternalAttachError!bool {
        const owned = self.state();
        return owned.scope.scheduler.publishExternalBatch(&owned.scope, incoming, guard);
    }
    pub fn lockPublication(self: *@This()) void {
        std.Io.Threaded.mutexLockUncancelable(&self.state().scope.mutex);
    }
    pub fn unlockPublication(self: *@This()) void {
        std.Io.Threaded.mutexUnlock(&self.state().scope.mutex);
    }
    pub fn acceptsPublicationLocked(self: *@This()) bool {
        return self.state().phase == .open;
    }
    pub fn ownsMembership(self: *@This(), token: external.ScopeMembership) bool {
        return token.owningScope() == self.state().scope.identity();
    }
    pub fn close(self: *@This()) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.scope.mutex);
        if (owned.phase != .open) {
            std.Io.Threaded.mutexUnlock(&owned.scope.mutex);
            return;
        }
        owned.scope.policy = scopeDecision(owned.scope.policy, .close).next;
        beginExternalCancellationLocked(&owned.scope);
        owned.scope.cancellation_walk_active = true;
        owned.phase = .{ .cancelling = .{ .scope = &owned.scope, .tasks = null } };
        owned.retain();
        owned.retain_parent(owned.parent);
        std.Io.Threaded.mutexUnlock(&owned.scope.mutex);
        owned.scope.scheduler.enqueue(&owned.queue);
    }
    pub fn closed(self: *@This()) bool {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.scope.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.scope.mutex);
        return owned.phase == .closed;
    }
    /// Blocks until the group has closed. Only a controller can block on the
    /// retirement of children, which is why this function requires an
    /// `Execution`. A worker instead waits for its parent's completion
    /// notification and continues ordinary scheduling.
    pub fn join(self: *@This(), _: *@import("port_controller.zig").Execution) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.scope.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.scope.mutex);
        while (owned.phase != .closed) owned.scope.quiescent.waitUncancelable(blockingIo(), &owned.scope.mutex);
    }
};

/// The scheduler's record of one external resource that is attached to a task
/// scope.
///
/// 1. What it holds: a reference to the backend's member, and one count in the
///    task scope's children. It starts with two references: one for the task
///    scope's external list and one for the `external.ScopeMembership` token
///    that the backend receives after the node is linked.
/// 2. Who changes it: the backend calls `detachExternalMembership` after its
///    own final cleanup. A scope cancellation cursor may hold a third
///    reference while it walks the list.
/// 3. Why the task scope cannot quiesce while cleanup is still running:
///    1. `detachExternal` unlinks the node under the task scope's mutex and
///       releases the list's reference, moving any cursor past the node.
///    2. The cursor's reference and the membership token's reference are
///       released, in either order.
///    3. Only the release that drops the last reference destroys the member
///       and calls `finishExternalDetach`, which decrements the child count
///       and publishes quiescence.
///
///    Therefore scheduler and allocator teardown, which wait for quiescence,
///    cannot run before the backend's cleanup has finished.
pub const ExternalNode = struct {
    allocator: std.mem.Allocator,
    scope: *TaskScope,
    member: external.ScopeMember,
    refs: std.atomic.Value(usize) = .init(2),
    previous: ?*ExternalNode = null,
    next: ?*ExternalNode = null,
    linked: bool = true,
    cancellation_sent: bool = false,

    fn retain(self: *ExternalNode) void {
        const old = self.refs.fetchAdd(1, .monotonic);
        std.debug.assert(old != 0 and old != std.math.maxInt(usize));
    }

    fn release(self: *ExternalNode) void {
        const old = self.refs.fetchSub(1, .release);
        std.debug.assert(old != 0);
        if (old != 1) return;
        _ = self.refs.load(.acquire);
        std.debug.assert(!self.linked);
        const scheduler = self.scope.scheduler;
        const scope = self.scope;
        const allocator = self.allocator;
        self.member.deinit();
        allocator.destroy(self);
        scheduler.finishExternalDetach(scope);
    }

    pub fn detachExternalMembership(self: *ExternalNode) void {
        self.scope.scheduler.detachExternal(self);
        // The node is created with two references. Unlinking it from the list
        // released the first, and the membership token owns the second.
        self.release();
    }

    pub fn scopeIdentity(self: *ExternalNode) *external.ScopeIdentity {
        return self.scope.identity();
    }
};

const CancellationWork = union(enum) {
    none,
    task: ScopeCancellationCursor,
    external: ScopeCancellationCursor,
};

const TaskRecord = struct {
    allocator: std.mem.Allocator,
    scheduler: *const WorkerScheduler,
    header_state: TaskHeaderState = .unpublished,
    mutex: std.Io.Mutex = .init,
    policy: core.Fiber = .constructing,
    cancelled: std.atomic.Value(bool) = .init(false),
    publication: TaskPublication = .constructing,
    scope: TaskScope,
    parent_membership: ParentMembership,
    queue: QueueEntry,
    cancellation_queue: QueueEntry,
    admission: Admission,
    waiter_first: ?*WaitRegistration = null,
    waiter_last: ?*WaitRegistration = null,
    waitset: ?*WaitSet = null,
    cancellation: CancellationWork = .none,
    /// The task's mailbox, which is created with the task record and closed
    /// when the fiber finishes. The task record's reference is one of
    /// several: every address value holds its own reference, which is why an
    /// address can outlive the task that it refers to.
    mailbox: *mailbox.Mailbox,

    pub fn destroy(allocator: std.mem.Allocator, self: *TaskRecord) ?Value {
        std.debug.assert(self.parent_membership == .detached);
        std.debug.assert(self.cancellation == .none);
        self.mailbox.release();
        const child = switch (self.publication) {
            .constructing, .active => unreachable,
            .published => |terminal| switch (terminal) {
                .outcome => |outcome| outcome,
                .oom => null,
            },
        };
        allocator.destroy(self);
        return child;
    }

    fn terminalOwned(self: *TaskRecord) error{OutOfMemory}!?Value {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        return switch (self.publication) {
            .constructing, .active => null,
            .published => |terminal| switch (terminal) {
                .outcome => |outcome| owned: {
                    heap.retainValue(outcome);
                    break :owned outcome;
                },
                .oom => error.OutOfMemory,
            },
        };
    }

    fn evaluatingFiber(self: *TaskRecord) *machine.Fiber {
        const execution = switch (self.publication) {
            .active => |execution| execution,
            .constructing, .published => unreachable,
        };
        std.debug.assert(execution.phase == .evaluating);
        return &execution.fiber;
    }

    fn handle(self: *const TaskRecord) *TaskHandle {
        return switch (self.header_state) {
            .unpublished => unreachable,
            .published => |header| header,
        };
    }
};

const cancellation_tree_quantum = 256;
const task_waiter_quantum = 256;

/// A resumable pre-order traversal of a closing task scope, which stays at one
/// address. The cursor reads the tree links only while it holds `tree_mutex`.
/// Between slices, the cursor holds a reference to the next task record, which
/// keeps that record alive. A change to the tree invalidates the saved path,
/// and the cancellation walk then restarts from the root. Restarting is safe
/// because cancelling a task twice has the same effect as cancelling it once.
const CancellationCursor = struct {
    root: *TaskScope,
    retained_next: ?*TaskRecord = null,
    observed_epoch: u64 = 0,
    started: bool = false,

    pub fn advance(self: *CancellationCursor) bool {
        const scheduler = self.root.scheduler;
        const scheduler_state = scheduler.privateState();
        const old_retained = self.retained_next;
        std.Io.Threaded.mutexLockUncancelable(&scheduler_state.tree_mutex);
        var current = if (self.started and self.observed_epoch == scheduler_state.tree_epoch)
            old_retained
        else
            self.root.first;
        var visited: usize = 0;
        while (current != null and visited < cancellation_tree_quantum) : (visited += 1) {
            const cell = current.?;
            const following = nextDescendant(self.root, cell);
            _ = cancelOne(cell);
            current = following;
        }
        if (current) |next| heap.incRef(next.handle());
        self.retained_next = current;
        self.observed_epoch = scheduler_state.tree_epoch;
        self.started = true;
        std.Io.Threaded.mutexUnlock(&scheduler_state.tree_mutex);
        if (old_retained) |old| scheduler.releaseDomain().releaseHeader(old.handle());
        notifyCancellation(scheduler);
        return current == null;
    }

    fn deinit(self: *CancellationCursor) void {
        if (self.retained_next) |cell| cell.scheduler.releaseDomain().releaseHeader(cell.handle());
        self.* = undefined;
    }
};

const ScopeCancellationCursor = struct {
    tasks: ?CancellationCursor,
    scope: *TaskScope,

    fn initLocked(scope: *TaskScope) ScopeCancellationCursor {
        beginExternalCancellationLocked(scope);
        return .{ .tasks = .{ .root = scope }, .scope = scope };
    }

    fn advance(self: *ScopeCancellationCursor) bool {
        if (self.tasks) |*tasks| {
            if (!tasks.advance()) return false;
            tasks.deinit();
            self.tasks = null;
        }
        var visited: usize = 0;
        while (visited != cancellation_tree_quantum) : (visited += 1) {
            const node = takeExternalCancellationNode(self.scope) orelse return true;
            if (!node.cancellation_sent) {
                node.cancellation_sent = true;
                node.member.cancel(node.scope.identity());
            }
            node.release();
        }
        return false;
    }

    fn deinit(self: *ScopeCancellationCursor) void {
        if (self.tasks) |*tasks| tasks.deinit();
        self.tasks = null;
        clearExternalCancellationCursor(self.scope);
    }
};

pub const SpawnSite = union(enum) {
    /// The child applies its quotation in the spawner's current root.
    inherited: env.RootId,
    /// The child runs one registered module's own code.
    module: modules.ModuleRoot,
};

/// The errors of a task scope transfer. The scheduler learns only that a
/// transfer was refused. The caller records which resource refused, and why,
/// in its own transfer context, so that the language-level error can report
/// the port and the reason.
pub const ScopeTransferError = error{ OutOfMemory, Transfer };

pub const SpawnRequest = struct {
    parent_fiber: *machine.Fiber,
    site: SpawnSite,
    quotation: *ListHandle,
    /// The transfer that moves external resources from the spawning task
    /// scope into the child's task scope while the child is constructed. As a
    /// result, a resource is never unowned, and the child never sees a
    /// resource before the child's task scope owns it. The transfer has three
    /// operations:
    ///
    /// 1. Prepare attaches each resource to the new task scope, leaves the
    ///    original memberships in place, and reserves space on the child's
    ///    stack.
    /// 2. Commit makes the new memberships the owners, releases the originals,
    ///    and puts the ports on the child's stack.
    /// 3. Abort undoes a prepare when a later step of the spawn fails.
    ///
    /// A transfer is the only way that a new unit starts with a nonempty
    /// stack.
    transfer: ?*task_prims.GiveCursor = null,
};

pub const SpawnError = error{ OutOfMemory, Io };
/// The errors of a spawn with a transfer. `spawn` also fails when a requested
/// resource transfer is refused.
pub const SpawnTransferError = SpawnError || error{Transfer};
pub const ExternalAttachError = error{ OutOfMemory, ScopeClosing };

const WorkerState = struct {
    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    config: Config,
    clock: MonotonicClock,
    start_mutex: std.Io.Mutex = .init,
    queue_mutex: std.Io.Mutex = .init,
    tree_mutex: std.Io.Mutex = .init,
    tree_epoch: u64 = 0,
    queue_condition: std.Io.Condition = .init,
    queue_first: ?*QueueEntry = null,
    queue_last: ?*QueueEntry = null,
    admission_first: ?*Admission = null,
    admission_last: ?*Admission = null,
    admitted: usize = 0,
    /// The seeded chooser of an explored cooperative executor.
    explorer: ?std.Random.DefaultPrng = null,
    stopping: bool = false,
    started: bool = false,
    threads: []std.Thread = &.{},
    timer_thread: ?std.Thread = null,
    timer_mutex: std.Io.Mutex = .init,
    timer_wake: std.Io.Event = .unset,
    timer_stopping: bool = false,
    timer_heap: TimerHeap = .{},
    next_identity: std.atomic.Value(u64) = .init(1),
    cooperative_arbitration: ExecutorArbitration = .{},
};

/// Bounded work that runs in slices on the ordinary scheduler queue. Its owner
/// controls admission and cancellation, and this handle only schedules slices
/// and waits for them. `create` reserves a timer heap entry and starts the
/// executor before the work is published. As a result, neither a wake nor the
/// retirement of a suspended callback allocates or starts a thread.
pub const Cooperative = opaque {
    pub const Progress = union(enum) { yielded, waiting, parked: Deadline, completed };
    const State = struct {
        allocator: std.mem.Allocator,
        worker: *const WorkerScheduler,
        parent: *anyopaque,
        retain: *const fn (*anyopaque) void,
        release: *const fn (*anyopaque) void,
        advance: *const fn (*anyopaque) Progress,
        finish: *const fn (*anyopaque) void,
        mutex: std.Io.Mutex = .init,
        phase: union(enum) { reserved, queued, running: bool, waiting: enum { event, timer }, finished } = .reserved,
        queue: QueueEntry,
        timer: TimerNode,
    };
    fn state(self: *Cooperative) *State {
        return @ptrCast(@alignCast(self));
    }
    /// Creates the reservation for `parent`. On failure, the function has
    /// taken nothing from the parent. On success, the reservation owns its
    /// storage, and `start` later takes the reference that execution holds on
    /// the parent. A reservation that is never started must be destroyed with
    /// `deinit`.
    pub fn create(worker: *const WorkerScheduler, comptime Parent: type, parent: *Parent) error{ OutOfMemory, Io }!*Cooperative {
        const Callbacks = struct {
            fn retain(raw: *anyopaque) void {
                const owner: *Parent = @ptrCast(@alignCast(raw));
                owner.retainReadiness();
            }
            fn release(raw: *anyopaque) void {
                const owner: *Parent = @ptrCast(@alignCast(raw));
                owner.releaseReadiness();
            }
            fn advance(raw: *anyopaque) Progress {
                const owner: *Parent = @ptrCast(@alignCast(raw));
                return owner.advanceCooperative();
            }
            fn finish(raw: *anyopaque) void {
                const owner: *Parent = @ptrCast(@alignCast(raw));
                owner.finishCooperative();
            }
        };
        const owned = try worker.allocator().create(State);
        errdefer worker.allocator().destroy(owned);
        try worker.ensureStarted();
        try worker.ensureTimer();
        const scheduler_state = worker.privateState();
        std.Io.Threaded.mutexLockUncancelable(&scheduler_state.timer_mutex);
        defer std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
        try scheduler_state.timer_heap.reserve(worker.allocator());
        const self: *Cooperative = @ptrCast(owned);
        owned.* = .{
            .allocator = worker.allocator(),
            .worker = worker,
            .parent = parent,
            .retain = Callbacks.retain,
            .release = Callbacks.release,
            .advance = Callbacks.advance,
            .finish = Callbacks.finish,
            .queue = .{ .item = .{ .cooperative = self } },
            .timer = .{ .target = .{ .cooperative = self } },
        };
        return self;
    }
    fn releaseReservation(self: *Cooperative) void {
        const scheduler_state = self.state().worker.privateState();
        std.Io.Threaded.mutexLockUncancelable(&scheduler_state.timer_mutex);
        scheduler_state.timer_heap.reservations -= 1;
        std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
    }
    /// Destroys a reservation that was never started, or work that has fully
    /// finished. Finished work may outlive the scheduler, because it no longer
    /// holds a timer reservation.
    pub fn deinit(self: *Cooperative) void {
        const owned = self.state();
        switch (owned.phase) {
            .reserved => self.releaseReservation(),
            .finished => {},
            .queued, .running, .waiting => @panic("destroying live cooperative work"),
        }
        owned.allocator.destroy(owned);
    }
    /// Releases the timer reservation of a reservation that was never started,
    /// and marks it as finished, without calling the parent's callbacks. Startup rollback calls this before it releases
    /// the reference that publication took.
    pub fn abandon(self: *Cooperative) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        switch (owned.phase) {
            .reserved => {
                self.releaseReservation();
                owned.phase = .finished;
            },
            .queued, .running, .waiting, .finished => @panic("abandoning started cooperative work"),
        }
    }
    pub fn start(self: *Cooperative) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        switch (owned.phase) {
            .reserved => {},
            .queued, .running, .waiting, .finished => @panic("cooperative work already started"),
        }
        owned.retain(owned.parent);
        owned.phase = .queued;
        owned.worker.enqueue(&owned.queue);
    }
    /// Wakes the work. Several notifications combine into one, including a
    /// notification that arrives during a slice that is about to park. Waking
    /// parked work removes its timer before the work is scheduled again.
    pub fn wake(self: *Cooperative) void {
        self.wakeInternal(false);
    }
    fn wakeInternal(self: *Cooperative, timer_delivery: bool) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        var timer_pin = false;
        if (timer_delivery) {
            const scheduler_state = owned.worker.privateState();
            std.Io.Threaded.mutexLockUncancelable(&scheduler_state.timer_mutex);
            const current = owned.phase == .waiting and owned.phase.waiting == .timer and owned.timer.membership == .detached;
            std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
            if (!current) {
                std.Io.Threaded.mutexUnlock(&owned.mutex);
                return;
            }
        }
        switch (owned.phase) {
            .reserved, .queued, .finished => {},
            .running => |*notified| notified.* = true,
            .waiting => {
                const scheduler_state = owned.worker.privateState();
                std.Io.Threaded.mutexLockUncancelable(&scheduler_state.timer_mutex);
                timer_pin = owned.timer.membership == .linked;
                if (timer_pin) scheduler_state.timer_heap.remove(&owned.timer);
                std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
                owned.phase = .queued;
                owned.worker.enqueue(&owned.queue);
            },
        }
        // Copy the parent and its release function before unlocking, because
        // execution can finish as soon as the lock is released, and then only
        // the detached timer's reference keeps the parent alive.
        const parent = owned.parent;
        const release = owned.release;
        std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (timer_pin) release(parent);
    }
    fn run(self: *Cooperative) void {
        var budget = poll.WorkBudget.init(machine.kernel_poll_quantum);
        self.runWithBudget(&budget);
    }
    fn runWithBudget(self: *Cooperative, budget: *poll.WorkBudget) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        owned.phase = .{ .running = false };
        std.Io.Threaded.mutexUnlock(&owned.mutex);
        const previous_turn = cooperative_turn;
        cooperative_turn = .{ .worker = owned.worker, .budget = budget };
        const progress = owned.advance(owned.parent);
        cooperative_turn = previous_turn;
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        const notified = owned.phase.running;
        switch (progress) {
            .completed => {
                self.releaseReservation();
                owned.phase = .finished;
                const parent = owned.parent;
                const finish = owned.finish;
                const release = owned.release;
                std.Io.Threaded.mutexUnlock(&owned.mutex);
                finish(parent);
                release(parent);
                return;
            },
            .yielded => owned.phase = .queued,
            .waiting => owned.phase = if (notified) .queued else .{ .waiting = .event },
            .parked => |deadline| {
                if (notified or deadline.reachedBy(owned.worker.now())) {
                    owned.phase = .queued;
                } else {
                    const scheduler_state = owned.worker.privateState();
                    std.Io.Threaded.mutexLockUncancelable(&scheduler_state.timer_mutex);
                    owned.retain(owned.parent);
                    scheduler_state.timer_heap.insertReserved(&owned.timer, deadline);
                    std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
                    owned.phase = .{ .waiting = .timer };
                    scheduler_state.timer_wake.set(blockingIo());
                }
            },
        }
        if (owned.phase == .queued) owned.worker.enqueue(&owned.queue);
        std.Io.Threaded.mutexUnlock(&owned.mutex);
    }
    fn timerExpired(self: *Cooperative) void {
        const owned = self.state();
        const parent = owned.parent;
        const release = owned.release;
        self.wakeInternal(true);
        release(parent);
    }
};

/// The allocator and release domain that resources owned by a task scope use.
/// Both come from the scheduler. Each resource's task scope membership must
/// end before the scheduler is destroyed. A closed resource value holds only
/// issuer metadata that it owns separately.
pub const ResourceCleanup = opaque {
    fn worker(self: *ResourceCleanup) *const WorkerScheduler {
        return @ptrCast(@alignCast(self));
    }
    pub fn allocator(self: *ResourceCleanup) std.mem.Allocator {
        return self.worker().allocator();
    }
    pub fn retire(self: *ResourceCleanup, owner: anytype, node: *heap.ReleaseDomain.Retirement) void {
        self.worker().releaseDomain().retire(owner, node);
    }
    pub fn releaseValue(self: *ResourceCleanup, item: Value) void {
        self.worker().releaseDomain().releaseValue(item);
    }
};

pub const WorkerScheduler = enum(usize) {
    invalid = 0,
    _,

    fn privateState(self: *const WorkerScheduler) *WorkerState {
        std.debug.assert(self.* != .invalid);
        return @ptrFromInt(@backingInt(self.*));
    }

    fn allocator(self: *const WorkerScheduler) std.mem.Allocator {
        return self.privateState().allocator;
    }

    fn releaseDomain(self: *const WorkerScheduler) *heap.ReleaseDomain {
        return self.privateState().releases;
    }

    pub fn resourceCleanup(self: *const WorkerScheduler) *ResourceCleanup {
        return @ptrCast(@constCast(self));
    }

    /// Returns the current time on the scheduler's monotonic clock. Every
    /// deadline computation, timer wake, arbitration check, and `clock.now`
    /// reading uses this function, so one source decides what "now" means for
    /// the whole Session.
    pub fn now(self: *const WorkerScheduler) std.Io.Timestamp {
        return self.privateState().clock.now();
    }

    pub fn deadlineAfter(self: *const WorkerScheduler, milliseconds: u63) error{Overflow}!Deadline {
        return self.privateState().clock.deadlineAfter(milliseconds);
    }

    /// Checks whether a wait of this length could be registered now, and
    /// returns `Overflow` if it could not. The clock only moves forward, so a
    /// duration that this check refuses would also be refused at registration.
    /// A primitive uses this check to fail with `'overflow` before it parks.
    pub fn checkDeadline(self: *const WorkerScheduler, milliseconds: u63) error{Overflow}!void {
        _ = try self.deadlineAfter(milliseconds);
    }

    /// Returns the whole milliseconds that have elapsed on the scheduler clock
    /// since this scheduler's origin. The origin is the Session's start, so
    /// the value is never a portable timestamp.
    pub fn monotonicMilliseconds(self: *const WorkerScheduler) i64 {
        const clock = &self.privateState().clock;
        const elapsed = clock.now().nanoseconds - clock.origin().nanoseconds;
        return @intCast(@divFloor(elapsed, std.time.ns_per_ms));
    }

    pub fn wakeRetirement(self: *const WorkerScheduler, reason: heap.ReleaseDomain.WakeReason) void {
        const state_ = self.privateState();
        std.Io.Threaded.mutexLockUncancelable(&state_.queue_mutex);
        switch (reason) {
            .retirement_available => state_.queue_condition.signal(blockingIo()),
            .backpressure_relieved => state_.queue_condition.broadcast(blockingIo()),
        }
        std.Io.Threaded.mutexUnlock(&state_.queue_mutex);
    }

    pub fn remainingCooperativeWork(self: *const WorkerScheduler) usize {
        const turn = cooperative_turn orelse return 0;
        return if (turn.worker == self) turn.budget.remaining else 0;
    }

    pub fn consumeCooperativeWork(self: *const WorkerScheduler, units: usize) bool {
        const turn = cooperative_turn orelse return false;
        if (turn.worker != self or units == 0 or units > turn.budget.remaining) return false;
        _ = turn.budget.take(units);
        return true;
    }

    fn shutdown(self: *const WorkerScheduler, root_scope: *TaskScope) void {
        const state_ = self.privateState();
        self.closeRootScope(root_scope);
        std.Io.Threaded.mutexLockUncancelable(&state_.timer_mutex);
        state_.timer_stopping = true;
        std.Io.Threaded.mutexUnlock(&state_.timer_mutex);
        state_.timer_wake.set(blockingIo());
        if (state_.timer_thread) |thread| thread.join();
        state_.timer_thread = null;
        state_.timer_heap.deinit(self.allocator());

        std.Io.Threaded.mutexLockUncancelable(&state_.queue_mutex);
        state_.stopping = true;
        state_.queue_condition.broadcast(blockingIo());
        std.Io.Threaded.mutexUnlock(&state_.queue_mutex);
        for (state_.threads) |thread| thread.join();
        if (state_.threads.len > 0) self.allocator().free(state_.threads);
        state_.threads = &.{};
        if (state_.config.isCooperative()) {
            while (self.runNextCooperative()) {}
        }
        std.debug.assert(state_.queue_first == null);
    }

    fn ensureStarted(self: *const WorkerScheduler) SpawnError!void {
        const state_ = self.privateState();
        std.Io.Threaded.mutexLockUncancelable(&state_.start_mutex);
        defer std.Io.Threaded.mutexUnlock(&state_.start_mutex);
        if (state_.started) return;
        if (state_.config.isCooperative()) {
            state_.started = true;
            return;
        }
        const threads = try self.allocator().alloc(std.Thread, state_.config.worker_pool);
        var started: usize = 0;
        errdefer {
            std.Io.Threaded.mutexLockUncancelable(&state_.queue_mutex);
            state_.stopping = true;
            state_.queue_condition.broadcast(blockingIo());
            std.Io.Threaded.mutexUnlock(&state_.queue_mutex);
            for (threads[0..started]) |thread| thread.join();
            state_.stopping = false;
            self.allocator().free(threads);
        }
        while (started < threads.len) : (started += 1) {
            threads[started] = std.Thread.spawn(.{}, workerMain, .{self}) catch return error.Io;
        }
        state_.threads = threads;
        state_.started = true;
    }

    fn ensureTimer(self: *const WorkerScheduler) error{Io}!void {
        const state_ = self.privateState();
        std.Io.Threaded.mutexLockUncancelable(&state_.start_mutex);
        defer std.Io.Threaded.mutexUnlock(&state_.start_mutex);
        if (state_.timer_thread != null) return;
        state_.timer_thread = std.Thread.spawn(.{}, timerMain, .{self}) catch return error.Io;
    }

    pub fn spawn(self: *const WorkerScheduler, parent: *TaskScope, request: SpawnRequest) SpawnTransferError!Value {
        try self.ensureStarted();
        const state_ = self.privateState();
        const cell = try self.allocator().create(TaskRecord);
        errdefer self.allocator().destroy(cell);
        const identity = state_.next_identity.fetchAdd(1, .monotonic);
        const cell_mailbox = try mailbox.Mailbox.create(self.allocator(), identity);
        errdefer cell_mailbox.release();
        cell.* = .{
            .allocator = self.allocator(),
            .scheduler = self,
            .scope = TaskScope.init(self),
            .parent_membership = .{ .detached = parent },
            .queue = .{ .item = .{ .task = cell } },
            .cancellation_queue = .{ .item = .{ .cancellation = cell } },
            .admission = .{ .owner = .{ .task = cell } },
            .mailbox = cell_mailbox,
        };
        cell.scope.owner = cell;

        const execution = try self.allocator().create(TaskExecution);
        errdefer self.allocator().destroy(execution);
        execution.* = .{
            .fiber = machine.Fiber.init(
                self.allocator(),
                self.releaseDomain(),
                .empty,
                request.parent_fiber.environment,
                request.parent_fiber.archive,
                request.parent_fiber.inherited,
                &cell.cancelled,
                .{ .task = .{ .scheduler = self, .scope = &cell.scope } },
                // A task runs in its spawner's root, which is the session root
                // or a module root. Either root outlives every task that runs
                // in it. A task may not define words in that root.
                switch (request.site) {
                    .inherited => |root| .{ .root = root },
                    .module => |root| .{ .module = root },
                },
            ),
        };
        const fiber = &execution.fiber;
        errdefer fiber.deinit();
        machine.initialize(fiber, request.quotation);
        // Attach the moved resources to the child's task scope while that
        // scope is still private. Nothing else can reach it, so a failure here
        // unwinds by dropping the new memberships, and the original
        // memberships never move.
        if (request.transfer) |transfer| try transfer.prepareScopeTransfer(&cell.scope, fiber);
        errdefer if (request.transfer) |transfer| transfer.abortScopeTransfer();
        const header = try heap.createTask(TaskRecord, self.allocator(), identity, cell);
        cell.header_state = .{ .published = header };
        cell.publication = .{ .active = execution };
        // After this point the spawn cannot fail, so the transfer can be made
        // permanent: the child's task scope owns the resources, the spawning
        // task scope no longer does, and the child's stack starts with them.
        if (request.transfer) |transfer| transfer.commitScopeTransfer();

        std.Io.Threaded.mutexLockUncancelable(&state_.tree_mutex);
        std.Io.Threaded.mutexLockUncancelable(&parent.mutex);
        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        const publish = fiberDecision(cell.policy, .publish);
        cell.policy = publish.next;
        std.Io.Threaded.mutexUnlock(&cell.mutex);
        std.debug.assert(publish.command == .enqueue);
        const scope_decision = scopeDecision(parent.policy, .register_child);
        parent.policy = scope_decision.next;
        if (parent.last) |last| {
            switch (last.parent_membership) {
                .linked => |*membership| membership.next = cell,
                .detached => unreachable,
            }
            cell.parent_membership = .{ .linked = .{ .scope = parent, .previous = last } };
        } else parent.first = cell;
        if (parent.last == null)
            cell.parent_membership = .{ .linked = .{ .scope = parent } };
        parent.last = cell;
        state_.tree_epoch +%= 1;
        heap.incRef(header);
        const kill_on_arrival = scope_decision.command == .cancel_arriving_child;
        if (kill_on_arrival) _ = cancelOne(cell);
        std.Io.Threaded.mutexUnlock(&parent.mutex);
        std.Io.Threaded.mutexUnlock(&state_.tree_mutex);

        heap.incRef(header);
        if (kill_on_arrival) notifyCancellation(self);
        self.enqueueTask(cell);
        return .{ .task = header };
    }

    /// Publishes the `incoming` members into `scope` together with the
    /// delivery that `guard` performs, as one atomic step, and returns whether
    /// it published them. The function takes ownership of every incoming
    /// member reference on every outcome. It allocates the fixed batch before
    /// it takes the publication locks, so cancellation of the task scope sees
    /// either the complete publication or none of it.
    ///
    /// The guard locks the resources that its owner issued, after the task
    /// scope's lock. It then validates the delivery, and its `publish`, which
    /// cannot fail, takes every supplied membership. Guard methods must not
    /// allocate, release references, detach memberships, or take task scope
    /// locks. A guard that rejects the delivery may detach an envelope that can
    /// never be delivered, in constant time, and its owner must retire that
    /// envelope after this call has released the locks. The caller keeps
    /// `scope` and `guard` alive for this call, which is synchronous and
    /// bounded.
    pub fn publishExternalBatch(
        self: *const WorkerScheduler,
        scope: *TaskScope,
        incoming: [16]?external.ScopeMember,
        guard: anytype,
    ) ExternalAttachError!bool {
        var members = incoming;
        defer for (&members) |*maybe_member| if (maybe_member.*) |*member| member.deinit();
        var nodes: [16]?*ExternalNode = @splat(null);
        var published = false;
        defer if (!published) {
            for (nodes) |entry| if (entry) |node| {
                node.member.deinit();
                self.allocator().destroy(node);
            };
        };
        for (&members, &nodes) |*maybe_member, *entry| if (maybe_member.*) |*member| {
            const node = try self.allocator().create(ExternalNode);
            node.* = .{ .allocator = self.allocator(), .scope = scope, .member = member.take(), .linked = false };
            entry.* = node;
        };
        std.Io.Threaded.mutexLockUncancelable(&scope.mutex);
        defer std.Io.Threaded.mutexUnlock(&scope.mutex);
        if (scope.policy != .open) return error.ScopeClosing;
        guard.lock();
        defer guard.unlock();
        if (!guard.validate()) return false;
        var tokens: [16]?external.ScopeMembership = @splat(null);
        for (nodes, &tokens) |entry, *token| if (entry) |node| {
            const decision = scopeDecision(scope.policy, .register_child);
            scope.policy = decision.next;
            if (scope.external_last) |last| {
                last.next = node;
                node.previous = last;
            } else scope.external_first = node;
            scope.external_last = node;
            node.linked = true;
            token.* = .{ .node = node };
        };
        guard.publish(tokens);
        published = true;
        return true;
    }

    fn detachExternal(self: *const WorkerScheduler, node: *ExternalNode) void {
        const scope = node.scope;
        std.debug.assert(scope.scheduler == self);
        var cursor_release: ?*ExternalNode = null;
        std.Io.Threaded.mutexLockUncancelable(&scope.mutex);
        if (node.linked) {
            if (scope.external_cancel_next == node) {
                if (node.next) |next| next.retain();
                scope.external_cancel_next = node.next;
                cursor_release = node;
            }
            if (node.previous) |previous| previous.next = node.next else scope.external_first = node.next;
            if (node.next) |next| next.previous = node.previous else scope.external_last = node.previous;
            node.previous = null;
            node.next = null;
            node.linked = false;
        }
        std.Io.Threaded.mutexUnlock(&scope.mutex);
        if (cursor_release) |cursor| cursor.release();
        // Release the list's reference. `ExternalNode.detachExternalMembership`
        // releases the membership token's reference after this function
        // returns.
        node.release();
    }

    fn finishExternalDetach(self: *const WorkerScheduler, scope: *TaskScope) void {
        var closing_owner: @FieldType(TaskScope, "closing_owner") = null;
        std.Io.Threaded.mutexLockUncancelable(&scope.mutex);
        const decision = scopeDecision(scope.policy, .child_terminal);
        scope.policy = decision.next;
        if (decision.command == .notify_quiescent) {
            scope.quiescent.broadcast(blockingIo());
            if (!scope.cancellation_walk_active) {
                closing_owner = scope.closing_owner;
                scope.closing_owner = null;
            }
        }
        std.Io.Threaded.mutexUnlock(&scope.mutex);
        if (closing_owner) |owner| switch (owner) {
            .task => |task| self.enqueueTask(task),
            .external_group => |group| group.quiescent(),
        };
    }

    /// Runs a root unit whose caller has already installed its initial
    /// machine work. The Session uses this to load a module automatically,
    /// without creating a public word call and without importing the module
    /// into the session root.
    pub fn runInitializedRoot(
        self: *const WorkerScheduler,
        fiber: *machine.Fiber,
    ) machine.MachineError!void {
        const state_ = self.privateState();
        var admission = Admission{ .owner = .root };
        while (true) {
            if (!self.acquireAdmission(&admission, fiber.cancelled.load(.acquire))) {
                if (state_.config.isCooperative()) _ = self.runNextCooperative();
                if (!self.reclaimRootTurn())
                    std.Thread.yield() catch @panic("root reclamation pressure yield failed");
                continue;
            }
            const result = machine.runSlice(fiber);
            self.releaseAdmission(&admission);
            const status = result catch |err| {
                if (err == error.OutOfMemory) self.drainAbandonedRootWork(fiber);
                return err;
            };
            const reclaiming = self.reclaimRootTurn();
            switch (status) {
                .completed => {
                    if (fiber.hasRequestedExit())
                        while (!fiber.advanceSchedulerTeardown(machine.kernel_poll_quantum).complete) {
                            _ = self.releaseDomain().tryAdvance(ExecutorArbitration.retirement_quantum);
                        };
                    return;
                },
                // A root unit whose fuel ran out continues without a host
                // yield. Another executor still gets to run, because admission
                // is released and acquired again in FIFO order. A cooperative
                // root unit also runs one queued entry. Only a root unit that
                // stopped for something outside itself yields the processor,
                // and it does not yield while it is itself working through
                // retirement.
                .exhausted => if (state_.config.isCooperative()) {
                    _ = self.runNextCooperative();
                },
                .yielded => {
                    const served = state_.config.isCooperative() and self.runNextCooperative();
                    if (!served and !reclaiming)
                        std.Thread.yield() catch @panic("scheduler root yield failed");
                },
                .parked => self.handleRootPark(fiber) catch |err| {
                    self.drainAbandonedRootWork(fiber);
                    return err;
                },
            }
        }
    }

    /// Runs one quantum of retirement on the root unit's thread. Returns true
    /// when the quantum was spent and work remains; the root unit is then
    /// working through the backlog itself, and yielding its thread would only
    /// delay that. Returns false when the queue is empty or another executor
    /// holds the claim.
    fn reclaimRootTurn(self: *const WorkerScheduler) bool {
        return self.releaseDomain().tryAdvance(ExecutorArbitration.retirement_quantum) == false;
    }

    fn drainAbandonedRootWork(self: *const WorkerScheduler, fiber: *machine.Fiber) void {
        while (!fiber.advanceSchedulerTeardown(machine.kernel_poll_quantum).complete) {
            _ = self.releaseDomain().tryAdvance(ExecutorArbitration.retirement_quantum);
            std.Thread.yield() catch @panic("root teardown yield failed");
        }
    }

    fn handleRootPark(self: *const WorkerScheduler, fiber: *machine.Fiber) error{OutOfMemory}!void {
        const state_ = self.privateState();
        const request = fiber.parkRequest().?;
        if (request == .close_scope) {
            const status = request.close_scope;
            _ = fiber.takeParkRequest();
            self.closeRootScope(fiber.scheduling().scope);
            fiber.installParkResume(.{ .scope_closed = status });
            return;
        }
        // A wait on external readiness can be the first operation that needs
        // a queue executor, because, unlike a task wait, it does not imply that
        // `spawn` has already started the worker pool. The pool is started
        // before the WaitSet is published. Otherwise a root unit's process
        // wait, with no tasks, could queue its wake with no thread able to
        // deliver it.
        self.ensureStarted() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Io => {
                _ = fiber.takeParkRequest();
                fiber.installParkResume(machine.ParkResume.serviceUnavailable(request));
                request.deinit(self.releaseDomain());
                return;
            },
        };
        var root = RootWaiter{ .fiber = fiber };
        const wait = try WaitSet.create(
            self,
            .{ .root = &root },
            request,
        );
        _ = fiber.takeParkRequest();
        while (true) {
            var work = poll.WorkBudget.init(machine.kernel_poll_quantum);
            if (wait.advanceSetup(&work)) break;
            std.Thread.yield() catch @panic("scheduler root wait setup yield failed");
        }
        if (state_.config.isCooperative()) {
            while (!root.completed()) {
                if (!self.runNextCooperative())
                    std.Thread.yield() catch @panic("cooperative scheduler yield failed");
            }
        } else root.awaitCompletion();
    }

    pub fn cancelOwned(
        self: *const WorkerScheduler,
        task: Value,
    ) void {
        const cell = taskRecord(task).?;
        std.debug.assert(cell.scheduler == self);
        const enqueue_cancellation = beginExternalCancellation(cell);
        self.releaseDomain().releaseValue(task);
        if (enqueue_cancellation) self.enqueueCancellation(cell);
        notifyCancellation(self);
    }

    /// Returns the mailbox of the task that owns `scope`, or null for the root
    /// task scope, which no task owns and which therefore has no mailbox.
    pub fn currentMailbox(_: *const WorkerScheduler, scope: *TaskScope) ?*mailbox.Mailbox {
        const cell = scope.owner orelse return null;
        return cell.mailbox;
    }

    /// Creates an address for `task`'s mailbox.
    pub fn taskAddress(self: *const WorkerScheduler, task: Value) error{OutOfMemory}!Value {
        const cell = taskRecord(task).?;
        return cell.mailbox.createAddress(self.allocator());
    }

    /// Requests cancellation of the task that owns `scope`, in the same way as
    /// cancelling its handle. Returns false for the root task scope, which no
    /// task owns.
    pub fn cancelScopeOwner(self: *const WorkerScheduler, scope: *TaskScope) bool {
        const cell = scope.owner orelse return false;
        std.debug.assert(cell.scheduler == self);
        if (beginExternalCancellation(cell)) self.enqueueCancellation(cell);
        notifyCancellation(self);
        return true;
    }

    pub fn installTasksDriver(
        self: *const WorkerScheduler,
        fiber: *machine.Fiber,
        scope: *TaskScope,
    ) error{OutOfMemory}!void {
        try fiber.startDriver(TasksDriver{ .scheduler = self, .scope = scope });
    }

    fn closeRootScope(self: *const WorkerScheduler, scope: *TaskScope) void {
        const state_ = self.privateState();
        // Filesystem work that only the root unit performs does not need to
        // start the pool. Closing the scope can be the first queued work, and
        // cleanup must not create worker threads in order to make progress,
        // especially when initialization has failed.
        std.Io.Threaded.mutexLockUncancelable(&state_.start_mutex);
        const host_executor = state_.config.isCooperative() or !state_.started;
        std.Io.Threaded.mutexUnlock(&state_.start_mutex);
        var closure_arbitration: ExecutorArbitration = .{};
        std.debug.assert(scope.owner == null);
        std.Io.Threaded.mutexLockUncancelable(&scope.mutex);
        const decision = scopeDecision(scope.policy, .close);
        scope.policy = decision.next;
        const cancel_children = decision.command == .cancel_children;
        std.Io.Threaded.mutexUnlock(&scope.mutex);
        if (cancel_children) cancelScopeTree(scope);
        std.Io.Threaded.mutexLockUncancelable(&scope.mutex);
        while (scope.policy.childCount() != 0) {
            if (host_executor) {
                std.Io.Threaded.mutexUnlock(&scope.mutex);
                if (!self.runArbitrated(&closure_arbitration))
                    std.Thread.yield() catch @panic("cooperative scope-close yield failed");
                std.Io.Threaded.mutexLockUncancelable(&scope.mutex);
            } else scope.quiescent.waitUncancelable(blockingIo(), &scope.mutex);
        }
        std.Io.Threaded.mutexUnlock(&scope.mutex);
    }

    fn enqueueTask(self: *const WorkerScheduler, cell: *TaskRecord) void {
        self.enqueue(&cell.queue);
    }

    fn enqueueCancellation(self: *const WorkerScheduler, cell: *TaskRecord) void {
        self.enqueue(&cell.cancellation_queue);
    }

    fn enqueueWait(self: *const WorkerScheduler, wait: *WaitSet) void {
        self.enqueue(&wait.queue);
    }

    fn enqueue(self: *const WorkerScheduler, entry: *QueueEntry) void {
        const state_ = self.privateState();
        std.Io.Threaded.mutexLockUncancelable(&state_.queue_mutex);
        self.enqueueLocked(entry);
        std.Io.Threaded.mutexUnlock(&state_.queue_mutex);
    }

    fn enqueueLocked(self: *const WorkerScheduler, entry: *QueueEntry) void {
        const state_ = self.privateState();
        std.debug.assert(entry.membership == .detached);
        if (state_.queue_last) |last| switch (last.membership) {
            .linked => |*next| next.* = entry,
            .detached => unreachable,
        } else state_.queue_first = entry;
        entry.membership = .{ .linked = null };
        state_.queue_last = entry;
        state_.queue_condition.signal(blockingIo());
    }

    fn unlinkAdmissionLocked(self: *const WorkerScheduler, node: *Admission) void {
        const state_ = self.privateState();
        const links = node.state.waiting;
        if (links.previous) |previous| previous.state.waiting.next = links.next else state_.admission_first = links.next;
        if (links.next) |next| next.state.waiting.previous = links.previous else state_.admission_last = links.previous;
        node.state = .idle;
    }

    fn admissionLimit(self: *const WorkerScheduler) usize {
        return switch (self.privateState().config) {
            .cooperative, .cooperative_explored => 1,
            .worker_pool => |workers| workers +| 1,
        };
    }

    fn admissionPoolLocked(self: *const WorkerScheduler) core.AdmissionPool {
        const state_ = self.privateState();
        return .{
            .admitted = state_.admitted,
            .limit = self.admissionLimit(),
            .queue_empty = state_.admission_first == null,
            .backpressured = self.releaseDomain().evaluationBackpressured(),
        };
    }

    /// Grants a permit to the head of the admission queue, if one is free. Each
    /// call issues at most one grant, and the grant happens before any new
    /// evaluation can take capacity. Waking the granted evaluation hands it
    /// the reserved permit; it does not have to compete for one.
    fn grantAdmissionLocked(self: *const WorkerScheduler) void {
        const state_ = self.privateState();
        if (!core.decideGrant(self.admissionPoolLocked())) return;
        const node = state_.admission_first.?;
        self.unlinkAdmissionLocked(node);
        node.state = .granted;
        state_.admitted += 1;
        switch (node.owner) {
            .root => {},
            .task => |cell| self.enqueueLocked(&cell.queue),
        }
    }

    fn acquireAdmission(self: *const WorkerScheduler, node: *Admission, cancelled: bool) bool {
        const state_ = self.privateState();
        std.Io.Threaded.mutexLockUncancelable(&state_.queue_mutex);
        defer std.Io.Threaded.mutexUnlock(&state_.queue_mutex);
        const cancelling = switch (node.owner) {
            .root => cancelled,
            .task => |cell| cell.cancelled.load(.acquire),
        };
        const decision = core.decideAcquire(self.admissionPoolLocked(), node.coreState(), cancelling);
        switch (decision.queue) {
            .none => {},
            .leave => self.unlinkAdmissionLocked(node),
            // A task that arrives here is running its queue entry. Only a later
            // grant may queue it again, and a direct admission stays on this
            // thread.
            .join => {
                node.state = .{ .waiting = .{ .previous = state_.admission_last } };
                if (state_.admission_last) |last| last.state.waiting.next = node else state_.admission_first = node;
                state_.admission_last = node;
            },
        }
        switch (decision.node) {
            .idle => node.state = .idle,
            .granted => node.state = .granted,
            .waiting => std.debug.assert(node.state == .waiting),
        }
        state_.admitted = decision.admitted;
        if (decision.run) return true;
        // The root unit has no ready-queue entry, so it must also perform
        // grants when it is the only executor, including before the workers
        // have started.
        if (node.owner == .root) self.grantAdmissionLocked();
        return node.state == .granted;
    }

    fn releaseAdmission(self: *const WorkerScheduler, node: *Admission) void {
        const state_ = self.privateState();
        std.Io.Threaded.mutexLockUncancelable(&state_.queue_mutex);
        defer std.Io.Threaded.mutexUnlock(&state_.queue_mutex);
        // Cancellation bypasses ordinary admission, so an idle node holds no
        // permit, and a waiting node never runs a slice that it would release.
        const decision = core.decideRelease(self.admissionPoolLocked(), node.coreState()) catch
            @panic("a waiting evaluation released a permit it never held");
        node.state = .idle;
        state_.admitted = decision.admitted;
        self.grantAdmissionLocked();
    }

    fn cancelAdmission(self: *const WorkerScheduler, cell: *TaskRecord) void {
        const state_ = self.privateState();
        std.Io.Threaded.mutexLockUncancelable(&state_.queue_mutex);
        defer std.Io.Threaded.mutexUnlock(&state_.queue_mutex);
        if (core.decideCancel(cell.admission.coreState()).leave_and_run) {
            self.unlinkAdmissionLocked(&cell.admission);
            self.enqueueLocked(&cell.queue);
        }
    }

    fn popLocked(self: *const WorkerScheduler) ?*QueueEntry {
        const state_ = self.privateState();
        if (state_.explorer) |*explorer| return popExploredLocked(state_, explorer.random());
        const entry = state_.queue_first orelse return null;
        state_.queue_first = switch (entry.membership) {
            .linked => |next| next,
            .detached => unreachable,
        };
        if (state_.queue_first == null) state_.queue_last = null;
        entry.membership = .detached;
        return entry;
    }

    fn popExploredLocked(state_: *WorkerState, random: std.Random) ?*QueueEntry {
        var available: usize = 0;
        var cursor = state_.queue_first;
        while (cursor) |entry| : (cursor = entry.membership.linked) {
            available += 1;
            if (available == explored_ready_window) break;
        }
        if (available == 0) return null;
        var previous: ?*QueueEntry = null;
        var chosen = state_.queue_first.?;
        for (0..random.uintLessThan(usize, available)) |_| {
            previous = chosen;
            chosen = chosen.membership.linked.?;
        }
        const following = chosen.membership.linked;
        if (previous) |before| before.membership = .{ .linked = following } else state_.queue_first = following;
        if (following == null) state_.queue_last = previous;
        chosen.membership = .detached;
        return chosen;
    }

    fn runNextCooperative(self: *const WorkerScheduler) bool {
        const state_ = self.privateState();
        std.debug.assert(state_.config.isCooperative());
        return self.runArbitrated(&state_.cooperative_arbitration);
    }

    fn runArbitrated(self: *const WorkerScheduler, arbitration: *ExecutorArbitration) bool {
        const state_ = self.privateState();
        std.Io.Threaded.mutexLockUncancelable(&state_.queue_mutex);
        self.grantAdmissionLocked();
        const has_ready = state_.queue_first != null;
        const has_retirement = self.releaseDomain().hasAvailable();
        const turn = (if (state_.explorer) |*explorer|
            arbitration.chooseExplored(has_ready, has_retirement, explorer.random())
        else
            arbitration.choose(has_ready, has_retirement)) orelse {
            std.Io.Threaded.mutexUnlock(&state_.queue_mutex);
            return false;
        };
        const claim = if (turn == .retirement) self.releaseDomain().claim() else null;
        const entry = if (claim == null) self.popLocked() else null;
        std.Io.Threaded.mutexUnlock(&state_.queue_mutex);
        if (entry) |ready| {
            self.runEntry(ready);
            return true;
        }
        if (claim) |owned| {
            _ = owned.advance(ExecutorArbitration.retirement_quantum);
            return true;
        }
        return false;
    }

    fn runEntry(self: *const WorkerScheduler, entry: *QueueEntry) void {
        switch (entry.item) {
            .task => |cell| self.runQueued(cell),
            .cancellation => |cell| self.runCancellation(cell),
            .wait => |wait| self.runWait(wait),
            .external_group => |group| group.advance(),
            .cooperative => |work| work.run(),
        }
    }

    fn execute(self: *const WorkerScheduler, cell: *TaskRecord) void {
        const fiber = cell.evaluatingFiber();
        const result = machine.runSlice(fiber);
        self.releaseAdmission(&cell.admission);
        if (result) |status| switch (status) {
            .exhausted, .yielded => {
                std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                const decision = fiberDecision(cell.policy, .yield);
                cell.policy = decision.next;
                std.Io.Threaded.mutexUnlock(&cell.mutex);
                std.debug.assert(decision.command == .enqueue);
                self.enqueueTask(cell);
                return;
            },
            .parked => self.parkTask(cell),
            .completed => self.finish(cell, .success),
        } else |err| switch (err) {
            error.Ecl => self.finish(cell, .language_error),
            error.OutOfMemory => self.finish(cell, .out_of_memory),
        }
    }

    fn parkTask(self: *const WorkerScheduler, cell: *TaskRecord) void {
        const fiber = cell.evaluatingFiber();
        const request = fiber.parkRequest().?;
        const wait = WaitSet.create(
            self,
            .{ .task = cell },
            request,
        ) catch return self.finish(cell, .out_of_memory);
        _ = fiber.takeParkRequest();

        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        const parking = fiberDecision(cell.policy, .park);
        cell.policy = parking.next;
        if (parking.command == .register_wait) cell.waitset = wait;
        std.Io.Threaded.mutexUnlock(&cell.mutex);

        if (parking.command == .enqueue) {
            fiber.installParkResume(machine.ParkResume.cancelledFor(request));
            wait.discard();
            self.enqueueTask(cell);
            return;
        }
        std.debug.assert(parking.command == .register_wait);
        var work = poll.WorkBudget.init(machine.kernel_poll_quantum);
        if (!wait.advanceSetup(&work)) self.enqueueTask(cell);
    }

    fn advanceParkSetup(self: *const WorkerScheduler, cell: *TaskRecord) void {
        const wait = cell.waitset.?;
        var work = poll.WorkBudget.init(machine.kernel_poll_quantum);
        if (!wait.advanceSetup(&work)) self.enqueueTask(cell);
    }

    fn finish(self: *const WorkerScheduler, cell: *TaskRecord, completion: core.Completion) void {
        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        const finishing = fiberDecision(cell.policy, .{ .body_finished = completion });
        cell.policy = finishing.next;
        const execution = switch (cell.publication) {
            .active => |execution| execution,
            .constructing, .published => unreachable,
        };
        std.debug.assert(execution.phase == .evaluating);
        execution.phase = .{ .finishing = switch (completion) {
            .success => .success_unstarted,
            .language_error => .language_error,
            .out_of_memory => .out_of_memory,
        } };
        std.Io.Threaded.mutexUnlock(&cell.mutex);
        std.debug.assert(finishing.command == .close_scope);
        self.beginTaskClose(cell);
    }

    fn beginTaskClose(self: *const WorkerScheduler, cell: *TaskRecord) void {
        const state_ = self.privateState();
        std.Io.Threaded.mutexLockUncancelable(&state_.tree_mutex);
        std.Io.Threaded.mutexLockUncancelable(&cell.scope.mutex);
        const decision = scopeDecision(cell.scope.policy, .close);
        cell.scope.policy = decision.next;
        const ready = decision.command == .notify_quiescent;
        if (!ready) {
            std.debug.assert(cell.scope.closing_owner == null);
            cell.scope.closing_owner = .{ .task = cell };
        }
        const start_cancellation = !ready and
            cell.scope.policy == .closing and
            !cell.scope.cancellation_walk_active;
        if (start_cancellation) {
            std.debug.assert(!cell.scope.cancellation_walk_active);
            cell.scope.cancellation_walk_active = true;
            std.debug.assert(cell.cancellation == .none);
            cell.cancellation = .{ .task = ScopeCancellationCursor.initLocked(&cell.scope) };
        }
        std.Io.Threaded.mutexUnlock(&cell.scope.mutex);
        std.Io.Threaded.mutexUnlock(&state_.tree_mutex);
        if (start_cancellation) {
            self.enqueueTask(cell);
            return;
        }
        if (ready) self.publishFinished(cell);
    }

    fn advanceTaskClose(self: *const WorkerScheduler, cell: *TaskRecord) void {
        const state_ = self.privateState();
        std.debug.assert(cell.cancellation == .task);
        const cursor = &cell.cancellation.task;
        if (!cursor.advance()) {
            self.enqueueTask(cell);
            return;
        }
        cursor.deinit();
        cell.cancellation = .none;
        std.Io.Threaded.mutexLockUncancelable(&state_.tree_mutex);
        std.Io.Threaded.mutexLockUncancelable(&cell.scope.mutex);
        cell.scope.cancellation_walk_active = false;
        const closing_owner = if (cell.scope.policy == .closed)
            cell.scope.closing_owner
        else
            null;
        if (closing_owner != null) cell.scope.closing_owner = null;
        std.Io.Threaded.mutexUnlock(&cell.scope.mutex);
        std.Io.Threaded.mutexUnlock(&state_.tree_mutex);
        if (closing_owner) |owner| self.publishFinished(owner.task);
    }

    fn publishFinished(self: *const WorkerScheduler, cell: *TaskRecord) void {
        const execution = switch (cell.publication) {
            .constructing => unreachable,
            .active => |execution| execution,
            .published => return self.advancePublication(cell),
        };
        const finishing = switch (execution.phase) {
            .evaluating => unreachable,
            .finishing => |*work| work,
        };
        if (!self.advanceTerminalMaterialization(execution)) {
            self.enqueueTask(cell);
            return;
        }
        if (!self.advanceFinishedFiberCleanup(&execution.fiber)) {
            self.enqueueTask(cell);
            return;
        }
        const terminal = switch (finishing.*) {
            .ready => |ready| ready,
            else => unreachable,
        };
        // The mailbox closes when the fiber finishes, before the result is
        // published. After that, a send fails with `'closed`, and a parked
        // receiver wakes.
        cell.mailbox.close(self.releaseDomain());
        execution.fiber.deinit();
        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        const completed = fiberDecision(cell.policy, .scope_quiescent);
        cell.policy = completed.next;
        std.debug.assert(completed.command == .publish);
        cell.publication = .{ .published = terminal };
        std.Io.Threaded.mutexUnlock(&cell.mutex);
        self.allocator().destroy(execution);
        self.advancePublication(cell);
    }

    fn advanceFinishedFiberCleanup(_: *const WorkerScheduler, fiber: *machine.Fiber) bool {
        return fiber.advanceSchedulerTeardown(machine.kernel_poll_quantum).complete;
    }

    fn advanceTerminalMaterialization(
        self: *const WorkerScheduler,
        execution: *TaskExecution,
    ) bool {
        const work = switch (execution.phase) {
            .evaluating => unreachable,
            .finishing => |*pending| pending,
        };
        while (true) switch (work.*) {
            .out_of_memory => {
                work.* = .{ .ready = .oom };
                return true;
            },
            .language_error => {
                const failure = execution.fiber.takeError().?;
                const wrapped = machine.outcomeDict(self.allocator(), self.releaseDomain(), "err", failure) catch {
                    work.* = .{ .ready = .oom };
                    return true;
                };
                work.* = .{ .ready = .{ .outcome = wrapped } };
                return true;
            },
            .success_unstarted => {
                // The unit's final stack becomes the outcome's list, so each
                // value is converted to data (`value.datum`). This is safe
                // because the fiber has finished.
                for (execution.fiber.stack.items) |*item| item.* = value.datum(item.*);
                work.* = .{
                    .success_materializing = list.ValueMaterializer.init(
                        self.allocator(),
                        execution.fiber.stack.items,
                    ),
                };
            },
            .success_materializing => |*materializer| {
                var work_budget: poll.WorkBudget = .init(machine.kernel_poll_quantum);
                const materialized = materializer.advance(&work_budget) catch {
                    materializer.retire(self.releaseDomain());
                    work.* = .{ .ready = .oom };
                    return true;
                };
                const results = switch (materialized) {
                    .pending => return false,
                    .complete => |complete| complete,
                };
                materializer.retire(self.releaseDomain());
                const wrapped = machine.outcomeDict(self.allocator(), self.releaseDomain(), "ok", results) catch {
                    work.* = .{ .ready = .oom };
                    return true;
                };
                work.* = .{ .ready = .{ .outcome = wrapped } };
                return true;
            },
            .ready => return true,
        };
    }

    fn advancePublication(self: *const WorkerScheduler, cell: *TaskRecord) void {
        const state_ = self.privateState();
        var delivered: usize = 0;
        while (delivered != task_waiter_quantum) : (delivered += 1) {
            std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
            const registration = cell.waiter_first orelse {
                std.Io.Threaded.mutexUnlock(&cell.mutex);
                break;
            };
            cell.waiter_first = registration.next;
            if (registration.next) |next| next.previous = null else cell.waiter_last = null;
            registration.previous = null;
            registration.next = null;
            const detached = registrationDecision(registration.phase, .detach);
            registration.phase = detached.next;
            std.Io.Threaded.mutexUnlock(&cell.mutex);

            registration.wait.select(.{ .task = registration.index });
            std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
            const returned = registrationDecision(registration.phase, .delivery_returned);
            registration.phase = returned.next;
            std.Io.Threaded.mutexUnlock(&cell.mutex);
            if (returned.command.release_external) registration.release();
        }
        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        const has_waiters = cell.waiter_first != null;
        std.Io.Threaded.mutexUnlock(&cell.mutex);
        if (has_waiters) {
            self.enqueueTask(cell);
            return;
        }

        std.Io.Threaded.mutexLockUncancelable(&state_.tree_mutex);
        const closing_parent = unlinkParent(cell);
        std.Io.Threaded.mutexUnlock(&state_.tree_mutex);
        std.Io.Threaded.mutexLockUncancelable(&state_.queue_mutex);
        state_.queue_condition.broadcast(blockingIo());
        std.Io.Threaded.mutexUnlock(&state_.queue_mutex);
        const header = cell.handle();
        if (closing_parent) |parent| self.enqueueTask(parent);
        self.releaseDomain().releaseHeader(header);
    }

    fn runQueued(self: *const WorkerScheduler, cell: *TaskRecord) void {
        std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
        const phase = cell.policy.phase();
        std.Io.Threaded.mutexUnlock(&cell.mutex);
        switch (phase) {
            .ready => {
                if (!self.acquireAdmission(&cell.admission, cell.cancelled.load(.acquire))) return;
                const command = dispatch(cell);
                if (command == .cancel_before_dispatch)
                    machine.armCancellationBeforeDispatch(cell.evaluatingFiber());
                self.execute(cell);
            },
            .closing => switch (cell.cancellation) {
                .task => self.advanceTaskClose(cell),
                .external => {},
                .none => self.publishFinished(cell),
            },
            .parked => self.advanceParkSetup(cell),
            .done => self.advancePublication(cell),
            .constructing, .running => unreachable,
        }
    }

    fn runWait(self: *const WorkerScheduler, wait: *WaitSet) void {
        var work = poll.WorkBudget.init(machine.kernel_poll_quantum);
        switch (wait.advanceDelivery(&work)) {
            .yielded => self.enqueueWait(wait),
            .waiting, .complete => {},
        }
    }

    fn runCancellation(self: *const WorkerScheduler, cell: *TaskRecord) void {
        const state_ = self.privateState();
        std.debug.assert(cell.cancellation == .external);
        const cursor = &cell.cancellation.external;
        if (!cursor.advance()) {
            self.enqueueCancellation(cell);
            return;
        }
        cursor.deinit();
        cell.cancellation = .none;
        std.Io.Threaded.mutexLockUncancelable(&state_.tree_mutex);
        std.Io.Threaded.mutexLockUncancelable(&cell.scope.mutex);
        cell.scope.cancellation_walk_active = false;
        const closing_owner = if (cell.scope.policy == .closed)
            cell.scope.closing_owner
        else
            null;
        if (closing_owner != null) cell.scope.closing_owner = null;
        std.Io.Threaded.mutexUnlock(&cell.scope.mutex);
        std.Io.Threaded.mutexUnlock(&state_.tree_mutex);
        if (closing_owner) |owner| self.publishFinished(owner.task);
        self.releaseDomain().releaseHeader(cell.handle());
    }
};

const SchedulerState = struct {
    host: *const heap.HostCleanup,
    worker_facade: WorkerScheduler,
    worker: WorkerState,
};

/// The host's authority over the scheduler's lifecycle. Executing fibers
/// receive only the `WorkerScheduler` facade, which can neither drain nor
/// destroy the host's release domain.
pub const Scheduler = enum(usize) {
    consumed = 0,
    _,

    fn privateState(self: *const Scheduler) *SchedulerState {
        std.debug.assert(self.* != .consumed);
        return @ptrFromInt(@backingInt(self.*));
    }

    pub fn init(
        host: *const heap.HostCleanup,
        config: Config,
        clock: ClockSource,
    ) error{OutOfMemory}!Scheduler {
        config.validate() catch @panic("scheduler worker count must be positive when using a pool");
        const backing = try host.allocator().create(SchedulerState);
        backing.* = .{
            .host = host,
            .worker_facade = .invalid,
            .worker = .{
                .allocator = host.allocator(),
                .releases = heap.hostDomain(host),
                .config = config,
                .clock = .init(clock),
                .explorer = switch (config) {
                    .cooperative_explored => |seed| .init(seed),
                    .cooperative, .worker_pool => null,
                },
            },
        };
        backing.worker_facade = @fromBackingInt(@intCast(@intFromPtr(&backing.worker)));
        return @fromBackingInt(@intCast(@intFromPtr(backing)));
    }

    fn workerMutable(self: *Scheduler) *WorkerScheduler {
        return &self.privateState().worker_facade;
    }

    pub fn worker(self: *const Scheduler) *const WorkerScheduler {
        return &self.privateState().worker_facade;
    }

    /// Installs the release domain's wake callback. The caller must call this
    /// only after the scheduler has reached its final address in
    /// `SessionCore`.
    pub fn attachRetirement(self: *Scheduler) void {
        const facade = self.workerMutable();
        facade.releaseDomain().attachWake(facade);
    }

    pub fn deinit(self: *Scheduler, root_scope: *TaskScope) void {
        const backing = self.privateState();
        const owner_allocator = backing.host.allocator();
        const facade = self.workerMutable();
        facade.shutdown(root_scope);
        backing.host.drain();
        facade.releaseDomain().detachWake();
        owner_allocator.destroy(backing);
        self.* = .consumed;
    }

    pub fn runInitializedRoot(
        self: *Scheduler,
        fiber: *machine.Fiber,
    ) machine.MachineError!void {
        return self.worker().runInitializedRoot(fiber);
    }

    /// Drains the release domain and blocks until it is empty, which is a
    /// stronger guarantee than a wake. The function waits for an active worker
    /// retirement slice to finish, and then retires every object that was
    /// queued as a consequence, before it returns to the host.
    pub fn settleRootRetirement(self: *Scheduler) void {
        self.privateState().host.drain();
    }

    /// Moves the manual clock forward by whole milliseconds, and makes the
    /// timer thread check its heap again. Only the host may call this. An
    /// executing fiber cannot reach this function, so evaluated code never
    /// decides what time it is. Returns `HostClock` when the scheduler reads
    /// the host clock. Returns `Overflow`, and leaves the reading unchanged,
    /// when the sum would leave the clock's range.
    pub fn advanceManualClock(
        self: *Scheduler,
        milliseconds: u64,
    ) error{ HostClock, Overflow }!void {
        const execution = &self.privateState().worker;
        switch (execution.clock) {
            .host => return error.HostClock,
            .manual => |*clock| try clock.advance(milliseconds),
        }
        // The timer thread reads the clock again after every wake. If this
        // store happens before the thread's `reset`, the thread's next peek
        // reads it. If the store happens after the `reset`, this `set` wakes
        // the thread. Setting an event that nobody waits on is harmless,
        // because the loop resets it before each check.
        execution.timer_wake.set(blockingIo());
    }

    /// Returns the number of registered deadlines. A test that drives a manual
    /// clock has no other way to learn that the wait it is about to wake has
    /// parked, and advancing the clock before then would leave that wait
    /// asleep forever.
    pub fn timerEntryCount(self: *Scheduler) usize {
        const execution = &self.privateState().worker;
        std.Io.Threaded.mutexLockUncancelable(&execution.timer_mutex);
        defer std.Io.Threaded.mutexUnlock(&execution.timer_mutex);
        return execution.timer_heap.len;
    }
};

comptime {
    heap.requireOpaqueWorkerFacade(WorkerScheduler, WorkerState);
    heap.requireOpaqueHostRoot(Scheduler, SchedulerState);
}

fn requestKind(request: machine.ParkRequest) WaitKind {
    return switch (request) {
        .task => .one,
        .any => .any,
        .deadline => .deadline,
        .sleep => .sleep,
        .external, .external_until => .external,
        .mailbox => .mailbox,
        .close_scope => unreachable,
    };
}

fn canonicalStart(cell: *TaskRecord, capacity: usize) usize {
    std.debug.assert(capacity != 0 and std.math.isPowerOfTwo(capacity));
    var address = @intFromPtr(cell);
    const hash = std.hash.Wyhash.hash(0, std.mem.asBytes(&address));
    return (@as(usize, @truncate(hash)) & (capacity - 1)) + 1;
}

fn taskRecord(task: Value) ?*TaskRecord {
    if (task != .task) return null;
    return @ptrCast(@alignCast(heap.taskStorage(task.task).payload));
}

/// The number of descendants that one hold of the tree mutex visits. This
/// bounds a critical section that every worker contends for. It does not bound
/// the fiber's turn: the visits are charged to the fiber's work budget, and the
/// pass resumes after it releases the lock.
const task_snapshot_quantum = 256;

const TaskSnapshotPass = struct {
    tree_epoch: u64,
    position: union(enum) {
        start,
        retained: *TaskRecord,
    } = .start,

    fn releaseRetained(self: TaskSnapshotPass, releases: *heap.ReleaseDomain) void {
        switch (self.position) {
            .start => {},
            .retained => |next| releases.releaseHeader(next.handle()),
        }
    }

    pub fn retire(self: *TaskSnapshotPass, releases: *heap.ReleaseDomain) void {
        self.releaseRetained(releases);
    }
};

/// The driver that builds a generic list of the pending descendant tasks, in
/// two passes: the first counts them, and the second collects them. Between
/// slices, the cursor holds a reference only to the next task record. The
/// references to collected tasks move directly into the result list, which
/// has exact capacity.
const TasksDriver = struct {
    scheduler: *const WorkerScheduler,
    scope: *TaskScope,
    pass: ?heap.Owned(TaskSnapshotPass) = null,
    phase: enum { count, collect } = .count,
    count: usize = 0,
    result: ?heap.Owned(heap.ListBuilder(.generic_spine)) = null,
    filled: usize = 0,

    pub fn advance(
        fiber: *machine.Fiber,
        self: *TasksDriver,
    ) machine.MachineError!machine.WorkProgress {
        const old_pass = if (self.pass) |*pass| pass.take() else null;
        self.pass = null;
        const scheduler_state = self.scheduler.privateState();
        std.Io.Threaded.mutexLockUncancelable(&scheduler_state.tree_mutex);
        if (old_pass) |pass| if (pass.tree_epoch != scheduler_state.tree_epoch) {
            self.pass = null;
            self.count = 0;
            self.filled = 0;
            self.phase = .count;
            if (self.result) |*result| {
                result.deinit(self.scheduler.releaseDomain(), self.scheduler.allocator());
                self.result = null;
            }
            std.Io.Threaded.mutexUnlock(&scheduler_state.tree_mutex);
            pass.releaseRetained(self.scheduler.releaseDomain());
            return .{ .yielded = .wait };
        };
        const pass_epoch = if (old_pass) |pass| pass.tree_epoch else scheduler_state.tree_epoch;
        var current = if (old_pass) |pass| switch (pass.position) {
            .start => self.scope.first,
            .retained => |next| next,
        } else self.scope.first;
        const work = fiber.workBudget();
        var visited: usize = 0;
        while (current != null and visited < task_snapshot_quantum and work.spend()) : (visited += 1) {
            const cell = current.?;
            current = nextDescendant(self.scope, cell);
            std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
            const pending = switch (cell.publication) {
                .constructing => unreachable,
                .active => true,
                .published => false,
            };
            std.Io.Threaded.mutexUnlock(&cell.mutex);
            if (!pending) continue;
            switch (self.phase) {
                .count => self.count = std.math.add(usize, self.count, 1) catch {
                    std.Io.Threaded.mutexUnlock(&scheduler_state.tree_mutex);
                    return error.OutOfMemory;
                },
                .collect => if (self.filled != self.count) {
                    heap.incRef(cell.handle());
                    self.result.?.borrowMut().items()[self.filled] = .{ .task = cell.handle() };
                    self.filled += 1;
                    self.result.?.borrowMut().setLen(self.filled);
                },
            }
        }
        self.pass = .init(.{ .tree_epoch = pass_epoch });
        if (current) |following| {
            heap.incRef(following.handle());
            self.pass.?.borrowMut().position = .{ .retained = following };
        }
        std.Io.Threaded.mutexUnlock(&scheduler_state.tree_mutex);
        if (old_pass) |pass| pass.releaseRetained(self.scheduler.releaseDomain());
        if (current != null) return .stepped;
        switch (self.phase) {
            .count => {
                if (self.count >= std.math.maxInt(u32)) return error.OutOfMemory;
                self.result = .init(try heap.ListBuilder(.generic_spine).init(
                    self.scheduler.allocator(),
                    0,
                    self.count,
                ));
                self.phase = .collect;
                return .stepped;
            },
            .collect => {
                var result_builder = self.result.?.take();
                self.result = null;
                if (self.pass) |*pass| pass.deinit(
                    self.scheduler.releaseDomain(),
                    self.scheduler.allocator(),
                );
                self.pass = null;
                const result: Value = .{ .list = result_builder.finish() };
                return .{ .output = result };
            },
        }
    }

    pub const ownership: heap.DriverOwnership = .fields;
};

fn nextDescendant(root: *const TaskScope, cell: *TaskRecord) ?*TaskRecord {
    if (cell.scope.first) |child| return child;
    var current = cell;
    while (true) {
        const membership = switch (current.parent_membership) {
            .linked => |membership| membership,
            .detached => unreachable,
        };
        if (membership.next) |sibling| return sibling;
        if (membership.scope == root) return null;
        current = membership.scope.owner.?;
    }
}

fn linkRegistrationLocked(cell: *TaskRecord, registration: *WaitRegistration) void {
    std.debug.assert(registration.phase == .linked);
    std.debug.assert(registration.previous == null and registration.next == null);
    if (cell.waiter_last) |last| {
        last.next = registration;
        registration.previous = last;
    } else cell.waiter_first = registration;
    cell.waiter_last = registration;
}

fn unlinkRegistrationLocked(registration: *WaitRegistration) void {
    std.debug.assert(registration.phase == .retired);
    const cell = registration.cell.?;
    if (registration.previous) |previous| previous.next = registration.next else cell.waiter_first = registration.next;
    if (registration.next) |next| next.previous = registration.previous else cell.waiter_last = registration.previous;
    registration.previous = null;
    registration.next = null;
}

fn beginExternalCancellation(cell: *TaskRecord) bool {
    const scheduler = cell.scheduler;
    const scheduler_state = scheduler.privateState();
    std.Io.Threaded.mutexLockUncancelable(&scheduler_state.tree_mutex);
    const close_command = cancelOne(cell);
    var enqueue = false;
    if (close_command == .cancel_children) {
        std.Io.Threaded.mutexLockUncancelable(&cell.scope.mutex);
        if (!cell.scope.cancellation_walk_active) {
            cell.scope.cancellation_walk_active = true;
            std.debug.assert(cell.cancellation == .none);
            cell.cancellation = .{ .external = ScopeCancellationCursor.initLocked(&cell.scope) };
            heap.incRef(cell.handle());
            enqueue = true;
        }
        std.Io.Threaded.mutexUnlock(&cell.scope.mutex);
    }
    std.Io.Threaded.mutexUnlock(&scheduler_state.tree_mutex);
    return enqueue;
}

fn cancelScopeTree(scope: *TaskScope) void {
    std.Io.Threaded.mutexLockUncancelable(&scope.mutex);
    var cursor = ScopeCancellationCursor.initLocked(scope);
    std.Io.Threaded.mutexUnlock(&scope.mutex);
    defer cursor.deinit();
    while (!cursor.advance()) std.Thread.yield() catch
        @panic("scheduler cancellation yield failed");
}

fn beginExternalCancellationLocked(scope: *TaskScope) void {
    std.debug.assert(scope.external_cancel_next == null);
    if (scope.external_first) |first| first.retain();
    scope.external_cancel_next = scope.external_first;
}

fn takeExternalCancellationNode(scope: *TaskScope) ?*ExternalNode {
    std.Io.Threaded.mutexLockUncancelable(&scope.mutex);
    defer std.Io.Threaded.mutexUnlock(&scope.mutex);
    const node = scope.external_cancel_next orelse return null;
    std.debug.assert(node.linked);
    if (node.next) |next| next.retain();
    scope.external_cancel_next = node.next;
    return node;
}

fn clearExternalCancellationCursor(scope: *TaskScope) void {
    std.Io.Threaded.mutexLockUncancelable(&scope.mutex);
    const node = scope.external_cancel_next;
    scope.external_cancel_next = null;
    std.Io.Threaded.mutexUnlock(&scope.mutex);
    if (node) |pending| pending.release();
}

fn cancelOne(cell: *TaskRecord) core.ScopeCommand {
    _ = cell.cancelled.swap(true, .release);
    cell.scheduler.cancelAdmission(cell);
    std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
    const decision = fiberDecision(cell.policy, .cancel);
    cell.policy = decision.next;
    const wait = if (decision.command == .race_cancellation) cell.waitset.? else null;
    if (wait) |pending| pending.retain();
    std.Io.Threaded.mutexUnlock(&cell.mutex);
    std.debug.assert(decision.command == .none or decision.command == .race_cancellation);
    if (wait) |pending| {
        pending.select(.cancellation);
        pending.release();
    }
    std.Io.Threaded.mutexLockUncancelable(&cell.scope.mutex);
    const closing = scopeDecision(cell.scope.policy, .close);
    cell.scope.policy = closing.next;
    std.Io.Threaded.mutexUnlock(&cell.scope.mutex);
    return closing.command;
}

fn notifyCancellation(scheduler: *const WorkerScheduler) void {
    const scheduler_state = scheduler.privateState();
    std.Io.Threaded.mutexLockUncancelable(&scheduler_state.queue_mutex);
    scheduler_state.queue_condition.broadcast(blockingIo());
    std.Io.Threaded.mutexUnlock(&scheduler_state.queue_mutex);
}

fn unlinkParent(cell: *TaskRecord) ?*TaskRecord {
    const membership = switch (cell.parent_membership) {
        .linked => |membership| membership,
        .detached => unreachable,
    };
    const parent = membership.scope;
    std.Io.Threaded.mutexLockUncancelable(&parent.mutex);
    if (membership.previous) |previous| switch (previous.parent_membership) {
        .linked => |*previous_link| previous_link.next = membership.next,
        .detached => unreachable,
    } else parent.first = membership.next;
    if (membership.next) |next| switch (next.parent_membership) {
        .linked => |*next_link| next_link.previous = membership.previous,
        .detached => unreachable,
    } else parent.last = membership.previous;
    cell.parent_membership = .{ .detached = parent };
    cell.scheduler.privateState().tree_epoch +%= 1;
    const decision = scopeDecision(parent.policy, .child_terminal);
    parent.policy = decision.next;
    const closing_owner = if (decision.command == .notify_quiescent and !parent.cancellation_walk_active)
        parent.closing_owner
    else
        null;
    if (closing_owner != null) parent.closing_owner = null;
    if (decision.command == .notify_quiescent) parent.quiescent.broadcast(blockingIo());
    std.Io.Threaded.mutexUnlock(&parent.mutex);
    cell.scheduler.releaseDomain().releaseHeader(cell.handle());
    return if (closing_owner) |owner| owner.task else null;
}

fn workerMain(scheduler: *const WorkerScheduler) void {
    const scheduler_state = scheduler.privateState();
    var arbitration = ExecutorArbitration{};
    while (true) {
        if (scheduler.runArbitrated(&arbitration)) continue;
        std.Io.Threaded.mutexLockUncancelable(&scheduler_state.queue_mutex);
        while (scheduler_state.queue_first == null and
            !scheduler.releaseDomain().hasAvailable() and
            !scheduler_state.stopping)
        {
            scheduler.grantAdmissionLocked();
            if (scheduler_state.queue_first != null) break;
            scheduler_state.queue_condition.waitUncancelable(blockingIo(), &scheduler_state.queue_mutex);
        }
        if (scheduler_state.stopping and scheduler_state.queue_first == null) {
            std.Io.Threaded.mutexUnlock(&scheduler_state.queue_mutex);
            return;
        }
        std.Io.Threaded.mutexUnlock(&scheduler_state.queue_mutex);
    }
}

fn dispatch(cell: *TaskRecord) core.FiberCommand {
    std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
    const decision = fiberDecision(cell.policy, .dispatch);
    cell.policy = decision.next;
    std.Io.Threaded.mutexUnlock(&cell.mutex);
    std.debug.assert(decision.command == .none or decision.command == .cancel_before_dispatch);
    return decision.command;
}

fn timerMain(scheduler: *const WorkerScheduler) void {
    const io = blockingIo();
    const scheduler_state = scheduler.privateState();
    while (true) {
        scheduler_state.timer_wake.reset();
        std.Io.Threaded.mutexLockUncancelable(&scheduler_state.timer_mutex);
        if (scheduler_state.timer_stopping) {
            std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
            return;
        }
        const first = scheduler_state.timer_heap.peek();
        var next_deadline: ?Deadline = null;
        if (first) |node| {
            const deadline = node.deadline();
            if (deadline.reachedBy(scheduler.now())) {
                scheduler_state.timer_heap.remove(node);
                std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
                switch (node.target) {
                    .wait => |wait| {
                        wait.select(.timeout);
                        wait.release();
                    },
                    .cooperative => |work| work.timerExpired(),
                }
                continue;
            }
            next_deadline = deadline;
        }
        std.Io.Threaded.mutexUnlock(&scheduler_state.timer_mutex);
        if (next_deadline) |deadline| switch (scheduler_state.clock) {
            .host => scheduler_state.timer_wake.waitTimeout(io, .{ .deadline = deadline.hostInstant() }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => @panic("uncancelable scheduler timer wait was canceled"),
            },
            // A manual clock moves only through `advanceManualClock`, which
            // sets this event; there is no host instant worth waiting for.
            .manual => scheduler_state.timer_wake.waitUncancelable(io),
        } else scheduler_state.timer_wake.waitUncancelable(io);
    }
}

test "native: external publication batches preserve ownership on rejection and allocation failure" {
    const Probe = struct {
        const Member = struct {
            refs: usize = 0,
            pub fn retainExternalMember(self: *@This()) void {
                self.refs += 1;
            }
            pub fn releaseExternalMember(self: *@This()) void {
                self.refs -= 1;
            }
            pub fn cancelExternalMember(_: *@This(), _: *external.ScopeIdentity) void {}
        };
        const Publication = struct {
            mutex: std.Io.Mutex = .init,
            accept: bool = false,
            tokens: [16]?external.ScopeMembership = @splat(null),
            published: bool = false,
            pub fn lock(self: *@This()) void {
                std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            }
            pub fn unlock(self: *@This()) void {
                std.Io.Threaded.mutexUnlock(&self.mutex);
            }
            pub fn validate(self: *@This()) bool {
                return self.accept;
            }
            pub fn publish(self: *@This(), tokens: [16]?external.ScopeMembership) void {
                self.tokens = tokens;
                self.published = true;
            }
            fn detach(self: *@This()) void {
                for (&self.tokens) |*maybe_token| if (maybe_token.*) |*token| token.detach();
            }
        };
        fn incoming(members: *[3]Member) [16]?external.ScopeMember {
            var result: [16]?external.ScopeMember = @splat(null);
            for (members, [_]usize{ 0, 7, 15 }) |*member, index| result[index] = external.scopeMember(Member, member);
            return result;
        }
        fn run(allocator: std.mem.Allocator) !void {
            var cleanup = heap.testing.Cleanup.init(allocator);
            defer cleanup.deinit();
            var runtime = try Scheduler.init(cleanup.capability(), .cooperative, .manual);
            var scope = TaskScope.init(runtime.worker());
            defer runtime.deinit(&scope);
            var members: [3]Member = @splat(Member{});
            defer for (members) |member| std.debug.assert(member.refs == 0);
            var publication: Publication = .{};
            defer publication.detach();
            try std.testing.expect(!try runtime.worker().publishExternalBatch(&scope, incoming(&members), &publication));
            try std.testing.expect(!publication.published);
            try std.testing.expectEqual(@as(usize, 0), scope.pending());
            for (members) |member| try std.testing.expectEqual(@as(usize, 0), member.refs);
            publication.accept = true;
            try std.testing.expect(try runtime.worker().publishExternalBatch(&scope, incoming(&members), &publication));
            try std.testing.expect(publication.published);
            try std.testing.expectEqual(@as(usize, 3), scope.pending());
            for (members) |member| try std.testing.expectEqual(@as(usize, 1), member.refs);
            publication.detach();
            try std.testing.expectEqual(@as(usize, 0), scope.pending());
            runtime.worker().closeRootScope(&scope);
            if (runtime.worker().publishExternalBatch(&scope, incoming(&members), &publication)) |_| {
                return error.TestUnexpectedResult;
            } else |err| if (err != error.ScopeClosing) return err;
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "native: scope transfers preserve their owner through rollback and allocation failure" {
    const Probe = struct {
        const Member = struct {
            mutex: std.Io.Mutex = .init,
            ownership: external.Ownership = .provisional,
            refs: usize = 0,
            cancellations: usize = 0,
            const Transfer = @import("port_transfer.zig").ScopeTransfer(@This(), owner, live);
            fn owner(self: *@This()) *external.Ownership {
                return &self.ownership;
            }
            fn live(self: *@This()) bool {
                return self.cancellations == 0;
            }
            pub fn retainExternalMember(self: *@This()) void {
                self.refs += 1;
            }
            pub fn releaseExternalMember(self: *@This()) void {
                self.refs -= 1;
            }
            pub fn cancelExternalMember(self: *@This(), scope: *external.ScopeIdentity) void {
                if (!self.ownership.authorizesCancellation(scope)) return;
                self.cancellations += 1;
                var detached = self.ownership.release();
                detached.detachAll();
            }
        };
        fn run(allocator: std.mem.Allocator) !void {
            var cleanup = heap.testing.Cleanup.init(allocator);
            defer cleanup.deinit();
            var runtime = try Scheduler.init(cleanup.capability(), .cooperative, .manual);
            var origin = TaskScope.init(runtime.worker());
            defer runtime.deinit(&origin);
            var destination = TaskScope.init(runtime.worker());
            var stranger = TaskScope.init(runtime.worker());
            var member: Member = .{};
            defer std.debug.assert(member.refs == 0);
            defer {
                var detached = member.ownership.release();
                detached.detachAll();
            }
            try @import("port_transfer.zig").publishScope(Member, &member, &origin, Member.owner);
            try std.testing.expectError(error.NotOwner, Member.Transfer.prepare(&member, stranger.identity(), destination.identity()));
            try std.testing.expectEqual(@as(usize, 0), destination.pending());
            try Member.Transfer.prepare(&member, origin.identity(), destination.identity());
            try std.testing.expectError(error.Busy, Member.Transfer.prepare(&member, origin.identity(), stranger.identity()));
            Member.Transfer.abort(&member);
            try std.testing.expectEqual(@as(usize, 0), destination.pending());
            try std.testing.expectEqual(@as(usize, 1), origin.pending());
            try Member.Transfer.prepare(&member, origin.identity(), destination.identity());
            Member.Transfer.commit(&member);
            try std.testing.expectError(error.NotOwner, Member.Transfer.prepare(&member, origin.identity(), stranger.identity()));
            runtime.worker().closeRootScope(&origin);
            runtime.worker().closeRootScope(&stranger);
            try std.testing.expectEqual(@as(usize, 0), member.cancellations);
            try std.testing.expectEqual(@as(usize, 1), destination.pending());
            runtime.worker().closeRootScope(&destination);
            try std.testing.expectEqual(@as(usize, 1), member.cancellations);
            try std.testing.expectEqual(@as(usize, 0), member.refs);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "native: stale scope cancellation cannot close a published resource before deferred detach" {
    const Probe = struct {
        mutex: std.Io.Mutex = .init,
        ownership: external.Ownership = .provisional,
        refs: std.atomic.Value(usize) = .init(0),
        cancellations: std.atomic.Value(usize) = .init(0),
        attempted: std.Io.Event = .unset,
        fn owner(self: *@This()) *external.Ownership {
            return &self.ownership;
        }
        pub fn retainExternalMember(self: *@This()) void {
            _ = self.refs.fetchAdd(1, .monotonic);
        }
        pub fn releaseExternalMember(self: *@This()) void {
            _ = self.refs.fetchSub(1, .release);
        }
        pub fn cancelExternalMember(self: *@This(), scope: *external.ScopeIdentity) void {
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            var detached: external.Ownership.Detached = .{};
            if (self.ownership.authorizesCancellation(scope)) {
                _ = self.cancellations.fetchAdd(1, .release);
                detached = self.ownership.release();
            }
            std.Io.Threaded.mutexUnlock(&self.mutex);
            detached.detachAll();
            self.attempted.set(blockingIo());
        }
        fn close(scope: *TaskScope) void {
            scope.scheduler.closeRootScope(scope);
        }
    };
    const Publication = struct {
        member: *Probe,
        previous: external.Ownership.Detached = .{},
        pub fn lock(self: *@This()) void {
            std.Io.Threaded.mutexLockUncancelable(&self.member.mutex);
        }
        pub fn unlock(self: *@This()) void {
            std.Io.Threaded.mutexUnlock(&self.member.mutex);
        }
        pub fn validate(self: *@This()) bool {
            return self.member.ownership == .owned;
        }
        pub fn publish(self: *@This(), tokens: [16]?external.ScopeMembership) void {
            self.previous = self.member.ownership.release();
            self.member.ownership = .{ .owned = tokens[0].? };
        }
    };
    var cleanup = heap.testing.Cleanup.init(std.testing.allocator);
    defer cleanup.deinit();
    var runtime = try Scheduler.init(cleanup.capability(), .cooperative, .manual);
    var origin = TaskScope.init(runtime.worker());
    defer runtime.deinit(&origin);
    var destination = TaskScope.init(runtime.worker());
    var member: Probe = .{};
    defer {
        var detached = member.ownership.release();
        detached.detachAll();
    }
    try @import("port_transfer.zig").publishScope(Probe, &member, &origin, Probe.owner);
    var publication: Publication = .{ .member = &member };
    defer publication.previous.detachAll();
    var incoming: [16]?external.ScopeMember = @splat(null);
    incoming[0] = external.scopeMember(Probe, &member);
    try std.testing.expect(try runtime.worker().publishExternalBatch(&destination, incoming, &publication));
    const closer = try std.Thread.spawn(.{}, Probe.close, .{&origin});
    {
        defer {
            publication.previous.detachAll();
            closer.join();
        }
        member.attempted.waitUncancelable(blockingIo());
        try std.testing.expectEqual(@as(usize, 0), member.cancellations.load(.acquire));
    }
    runtime.worker().closeRootScope(&destination);
    try std.testing.expectEqual(@as(usize, 1), member.cancellations.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), member.refs.load(.acquire));
}

test "native: scope cancellation observes an entire external publication batch" {
    const Publication = struct {
        const Self = @This();
        const Member = struct {
            publication: *Self,
            token: ?external.ScopeMembership = null,
            refs: std.atomic.Value(usize) = .init(0),
            cancellations: usize = 0,
            pub fn retainExternalMember(self: *@This()) void {
                _ = self.refs.fetchAdd(1, .monotonic);
            }
            pub fn releaseExternalMember(self: *@This()) void {
                _ = self.refs.fetchSub(1, .release);
            }
            pub fn cancelExternalMember(self: *@This(), _: *external.ScopeIdentity) void {
                if (!self.publication.published.load(.acquire)) self.publication.partial.store(true, .release);
                self.cancellations += 1;
                if (self.token) |*token| token.detach();
            }
        };
        scope: *TaskScope,
        members: [16]Member,
        entered: std.Io.Event = .unset,
        closing: std.Io.Event = .unset,
        published: std.atomic.Value(bool) = .init(false),
        partial: std.atomic.Value(bool) = .init(false),
        pub fn lock(_: *@This()) void {}
        pub fn unlock(_: *@This()) void {}
        pub fn validate(self: *@This()) bool {
            self.entered.set(blockingIo());
            self.closing.waitUncancelable(blockingIo());
            return true;
        }
        pub fn publish(self: *@This(), tokens: [16]?external.ScopeMembership) void {
            for (&self.members, tokens) |*member, token| member.token = token;
            self.published.store(true, .release);
        }
        fn close(self: *@This()) void {
            self.entered.waitUncancelable(blockingIo());
            self.closing.set(blockingIo());
            self.scope.scheduler.closeRootScope(self.scope);
        }
    };
    var cleanup = heap.testing.Cleanup.init(std.testing.allocator);
    defer cleanup.deinit();
    var runtime = try Scheduler.init(cleanup.capability(), .cooperative, .manual);
    var scope = TaskScope.init(runtime.worker());
    defer runtime.deinit(&scope);
    var publication: Publication = .{ .scope = &scope, .members = undefined };
    for (&publication.members) |*member| member.* = .{ .publication = &publication };
    const closer = try std.Thread.spawn(.{}, Publication.close, .{&publication});
    {
        defer {
            publication.entered.set(blockingIo());
            closer.join();
        }
        var incoming: [16]?external.ScopeMember = @splat(null);
        for (&incoming, &publication.members) |*target, *member| target.* = external.scopeMember(Publication.Member, member);
        try std.testing.expect(try runtime.worker().publishExternalBatch(&scope, incoming, &publication));
    }
    try std.testing.expect(!publication.partial.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), scope.pending());
    for (&publication.members) |*member| {
        try std.testing.expectEqual(@as(usize, 1), member.cancellations);
        try std.testing.expectEqual(@as(usize, 0), member.refs.load(.acquire));
    }
}

test "native: cooperative work reserves timer and execution before allocation-free wake and completion" {
    const Probe = struct {
        work: *Cooperative,
        worker: *const WorkerScheduler,
        refs: std.atomic.Value(usize) = .init(0),
        finished: std.atomic.Value(bool) = .init(false),
        parked: std.Io.Event = .unset,
        waiting: std.Io.Event = .unset,
        joined: std.Io.Event = .unset,
        step: usize = 0,
        pub fn retainReadiness(self: *@This()) void {
            _ = self.refs.fetchAdd(1, .monotonic);
        }
        pub fn releaseReadiness(self: *@This()) void {
            if (self.refs.fetchSub(1, .acq_rel) == 1) self.joined.set(blockingIo());
        }
        pub fn advanceCooperative(self: *@This()) Cooperative.Progress {
            self.step += 1;
            switch (self.step) {
                1 => {
                    // A notification issued inside the callback must survive
                    // its subsequent transition to waiting.
                    self.work.wake();
                    return .waiting;
                },
                2 => {
                    const deadline = self.worker.deadlineAfter(1000) catch unreachable;
                    self.parked.set(blockingIo());
                    return .{ .parked = deadline };
                },
                3 => {
                    const deadline = self.worker.deadlineAfter(1000) catch unreachable;
                    self.waiting.set(blockingIo());
                    return .{ .parked = deadline };
                },
                4 => return .completed,
                else => unreachable,
            }
        }
        pub fn finishCooperative(self: *@This()) void {
            self.finished.store(true, .release);
        }
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var cleanup = heap.testing.Cleanup.init(failing.allocator());
    defer cleanup.deinit();
    var runtime = try Scheduler.init(cleanup.capability(), .{ .worker_pool = 2 }, .manual);
    var scope = TaskScope.init(runtime.worker());
    defer runtime.deinit(&scope);
    // SAFETY: work is assigned before starting the cooperative callbacks.
    var probe: Probe = .{ .worker = runtime.worker(), .work = undefined };
    const work = try Cooperative.create(runtime.worker(), Probe, &probe);
    defer work.deinit();
    probe.work = work;
    failing.fail_index = failing.alloc_index;
    work.start();
    probe.parked.waitUncancelable(blockingIo());
    while (runtime.timerEntryCount() == 0) std.Thread.yield() catch unreachable;
    try runtime.advanceManualClock(1000);
    probe.waiting.waitUncancelable(blockingIo());
    while (runtime.timerEntryCount() == 0) std.Thread.yield() catch unreachable;
    work.wake();
    probe.joined.waitUncancelable(blockingIo());
    try std.testing.expect(probe.finished.load(.acquire));
    try std.testing.expectEqual(@as(usize, 4), probe.step);
    try std.testing.expect(!failing.has_induced_failure);
}

test "native: cooperative reservations unwind every construction allocation failure" {
    const Probe = struct {
        pub fn retainReadiness(_: *@This()) void {
            unreachable;
        }
        pub fn releaseReadiness(_: *@This()) void {
            unreachable;
        }
        pub fn advanceCooperative(_: *@This()) Cooperative.Progress {
            unreachable;
        }
        pub fn finishCooperative(_: *@This()) void {
            unreachable;
        }
        fn run(allocator: std.mem.Allocator) !void {
            var cleanup = heap.testing.Cleanup.init(allocator);
            defer cleanup.deinit();
            var runtime = try Scheduler.init(cleanup.capability(), .cooperative, .manual);
            var scope = TaskScope.init(runtime.worker());
            defer runtime.deinit(&scope);
            var probe: @This() = .{};
            const work = try Cooperative.create(runtime.worker(), @This(), &probe);
            defer work.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}
