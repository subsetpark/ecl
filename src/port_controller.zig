//! Runs port work on controller threads. A backend supplies typed work and a
//! retirement callback that runs after the work's thread has been joined. The
//! extension ABI is only one of the backends that submit work. No scheduler
//! worker ever joins a controller thread. A reaper thread joins finished jobs
//! and runs their retirement callbacks, so a blocked backend never delays
//! another resource's retirement, and closing a task scope never blocks a
//! scheduler worker. In this file, the type parameter `Record` is a port's
//! state record.
const std = @import("std");
const scheduler = @import("scheduler.zig");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}
const Job = struct {
    next: ?*Job = null,
    work: union(enum) {
        idle,
        active: struct { thread: std.Thread, retire: *const fn (*Job) void },
    } = .idle,
    payload: [128]u8 align(16),
};

test "native: internal executor retires an independent job while another waits" {
    const Probe = struct {
        started: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        retired: std.Io.Event = .unset,
        fn blocked(_: *Execution, self: *@This()) u32 {
            self.started.set(io());
            self.release.waitUncancelable(io());
            return 41;
        }
        fn independent(_: *Execution, self: *@This()) u32 {
            self.started.waitUncancelable(io());
            return 17;
        }
        fn unblock(args: struct { *@This() }, result: u32) void {
            std.debug.assert(result == 17);
            args[0].release.set(io());
        }
        fn finish(args: struct { *@This() }, result: u32) void {
            std.debug.assert(result == 41);
            args[0].retired.set(io());
        }
    };
    var probe: Probe = .{};
    const owner = try Owner.init(std.testing.allocator, 3);
    defer owner.deinit();
    const executor = owner.access();
    try executor.spawn(Probe.blocked, .{&probe}, Probe.finish);
    // Setting the event on exit also lets a failed second spawn roll back
    // without leaving the first job blocked.
    defer probe.release.set(io());
    try executor.spawn(Probe.independent, .{&probe}, Probe.unblock);
    probe.retired.waitUncancelable(io());
    try std.testing.expect(probe.release.isSet());
}
const State = struct {
    allocator: std.mem.Allocator,
    capacity: usize,
    jobs: []Job = &.{},
    unused: usize = 0,
    available: ?*Job = null,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    phase: enum { open, closing } = .open,
    live: usize = 0,
    reaper: ?std.Thread = null,
    first: ?*Job = null,
    last: ?*Job = null,

    fn enqueue(self: *State, job: *Job) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        if (self.last) |last| last.next = job else self.first = job;
        self.last = job;
        self.changed.broadcast(io());
    }
    fn reap(self: *State) void {
        while (true) {
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            while (self.first == null and !(self.phase == .closing and self.live == 0))
                self.changed.waitUncancelable(io(), &self.mutex);
            const job = self.first orelse {
                std.Io.Threaded.mutexUnlock(&self.mutex);
                return;
            };
            self.first = job.next;
            if (self.first == null) self.last = null;
            std.Io.Threaded.mutexUnlock(&self.mutex);
            // Only finished jobs enter this queue, so a backend that is blocked
            // never delays the retirement of another resource or of its child
            // executors.
            job.work.active.thread.join();
            job.work.active.retire(job);
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            job.work = .idle;
            job.next = self.available;
            self.available = job;
            self.live -= 1;
            self.changed.broadcast(io());
            std.Io.Threaded.mutexUnlock(&self.mutex);
        }
    }
};

pub const Owner = opaque {
    fn state(self: *Owner) *State {
        return @ptrCast(@alignCast(self));
    }
    pub fn init(allocator: std.mem.Allocator, capacity: usize) error{OutOfMemory}!*Owner {
        if (capacity == 0) @panic("executor requires capacity");
        const state_value = try allocator.create(State);
        state_value.* = .{ .allocator = allocator, .capacity = capacity };
        return @ptrCast(state_value);
    }
    /// Destroys the executor. Every resource that uses it must already have
    /// been asked to close. Before the executor is destroyed, this function
    /// waits for every accepted job and its retirement callback to finish.
    pub fn deinit(self: *Owner) void {
        const state_value = self.state();
        std.Io.Threaded.mutexLockUncancelable(&state_value.mutex);
        state_value.phase = .closing;
        state_value.changed.broadcast(io());
        std.Io.Threaded.mutexUnlock(&state_value.mutex);
        if (state_value.reaper) |thread| thread.join();
        state_value.allocator.free(state_value.jobs);
        state_value.allocator.destroy(state_value);
    }
    pub fn access(self: *Owner) *Executor {
        return @ptrCast(self);
    }
};

/// The interface for submitting jobs, which scheduler workers may use. It has
/// no operation that joins a thread or destroys the executor.
pub const Executor = opaque {
    fn state(self: *Executor) *State {
        return @ptrCast(@alignCast(self));
    }
    /// Allocates the reusable job storage. A resource calls this before it is
    /// published. After this call, submission never allocates, including the
    /// submission of a job that escalates cancellation.
    pub fn prepare(self: *Executor) error{ OutOfMemory, Closed }!void {
        const state_value = self.state();
        std.Io.Threaded.mutexLockUncancelable(&state_value.mutex);
        defer std.Io.Threaded.mutexUnlock(&state_value.mutex);
        if (state_value.phase == .closing) return error.Closed;
        if (state_value.jobs.len != 0) return;
        state_value.jobs = try state_value.allocator.alloc(Job, state_value.capacity);
    }
    /// Starts a thread that runs `run` with `args`, and later calls `finish`
    /// with the result. On success, the job takes ownership of the execution
    /// guards in `args`. On failure, the caller keeps them, and neither
    /// callback runs. `finish` runs after the thread that ran `run` has been
    /// joined, and it must not wait for other retirement callbacks. The owner
    /// reserves one job record for each concurrent job, plus one for the
    /// callback that returns capacity.
    pub fn spawn(self: *Executor, comptime run: anytype, args: anytype, comptime finish: anytype) error{ OutOfMemory, Io, Closed }!void {
        const Args = @TypeOf(args);
        const Result = @typeInfo(@TypeOf(run)).@"fn".return_type.?;
        const Payload = struct {
            args: Args,
            result: union(enum) { pending, finished: Result } = .pending,
            fn data(job: *Job) *@This() {
                return @ptrCast(@alignCast(&job.payload));
            }
            fn main(job: *Job, state_value: *State) void {
                const task = data(job);
                const execution: *Execution = @ptrCast(state_value);
                task.result = .{ .finished = @call(.auto, run, .{execution} ++ task.args) };
                state_value.enqueue(job);
            }
            fn retire(job: *Job) void {
                const task = data(job);
                @call(.auto, finish, .{ task.args, task.result.finished });
            }
        };
        comptime {
            if (@sizeOf(Payload) > 128 or @alignOf(Payload) > 16)
                @compileError("controller job payload exceeds reserved storage");
        }
        try self.prepare();
        const state_value = self.state();
        std.Io.Threaded.mutexLockUncancelable(&state_value.mutex);
        defer std.Io.Threaded.mutexUnlock(&state_value.mutex);
        if (state_value.phase == .closing) return error.Closed;
        const fresh = state_value.available == null;
        const job = state_value.available orelse if (state_value.unused < state_value.jobs.len)
            &state_value.jobs[state_value.unused]
        else
            return error.Io;
        // SAFETY: the size-checked typed payload is initialized below, before
        // the job becomes reachable by a thread or the retirement queue.
        if (fresh) job.* = .{ .payload = undefined };
        if (state_value.reaper == null)
            state_value.reaper = std.Thread.spawn(.{}, State.reap, .{state_value}) catch return error.Io;
        Payload.data(job).* = .{ .args = args };
        // The new thread can start running now, but it cannot add the job to
        // the retirement queue until this function releases the mutex.
        const thread = std.Thread.spawn(.{}, Payload.main, .{ job, state_value }) catch return error.Io;
        if (fresh) state_value.unused += 1 else state_value.available = job.next;
        job.next = null;
        job.work = .{ .active = .{ .thread = thread, .retire = Payload.retire } };
        state_value.live += 1;
    }
};

pub fn Outcome(comptime Result: type) type {
    return union(enum) { aborted, completed: Result };
}

/// Returns the execution group of one resource. The group holds one reference
/// to the resource across startup, across the controller jobs, and across the
/// synchronous setup of cancellation. Callers borrow activities from the
/// group, and only the group retires them. The final callback runs after the
/// root job has returned, every thread has been joined, and every borrow has
/// ended.
pub fn Group(comptime Record: type, comptime Result: type, comptime lifetime: anytype) type {
    return opaque {
        const Self = @This();
        const Terminal = Outcome(Result);
        const Data = struct {
            allocator: std.mem.Allocator,
            execution: union(enum) {
                controller: *Executor,
                cooperative: struct { work: *scheduler.Cooperative, advance: *const fn (*Record) scheduler.Cooperative.Progress },
            },
            cell: *Record,
            mutex: std.Io.Mutex = .init,
            phase: union(enum) { provisional, open: usize, draining: struct { count: usize, outcome: Terminal }, retired } = .provisional,
            pub fn retainReadiness(self: *Data) void {
                lifetime.retain(self.cell);
            }
            pub fn releaseReadiness(self: *Data) void {
                lifetime.release(self.cell);
            }
            pub fn advanceCooperative(self: *Data) scheduler.Cooperative.Progress {
                return self.execution.cooperative.advance(self.cell);
            }
            pub fn finishCooperative(self: *Data) void {
                const group: *Self = @ptrCast(self);
                group.dropRoot(.{ .completed = {} });
            }
        };
        fn data(self: *Self) *Data {
            return @ptrCast(@alignCast(self));
        }
        pub fn init(allocator: std.mem.Allocator, executor: *Executor, cell: *Record) error{OutOfMemory}!*Self {
            const state = try allocator.create(Data);
            state.* = .{ .allocator = allocator, .execution = .{ .controller = executor }, .cell = cell };
            return @ptrCast(state);
        }
        pub fn initCooperative(worker: *const scheduler.WorkerScheduler, cell: *Record, comptime advance: *const fn (*Record) scheduler.Cooperative.Progress) error{ OutOfMemory, Io }!*Self {
            if (Result != void) @compileError("cooperative resource groups complete through their resource state");
            const allocator = worker.resourceCleanup().allocator();
            const state = try allocator.create(Data);
            errdefer allocator.destroy(state);
            // The reservation only stores this address. Every payload field is
            // initialized before `start` can allow the callback to run.
            const work = try scheduler.Cooperative.create(worker, Data, state);
            state.* = .{ .allocator = allocator, .execution = .{ .cooperative = .{ .work = work, .advance = advance } }, .cell = cell };
            return @ptrCast(state);
        }
        pub fn wake(self: *Self) void {
            switch (self.data().execution) {
                .controller => {},
                .cooperative => |cooperative| cooperative.work.wake(),
            }
        }
        /// Destroys the group's storage. The resource's final destructor calls
        /// this after the group has drained.
        pub fn deinit(self: *Self) void {
            const state = self.data();
            switch (state.phase) {
                .provisional, .retired => {
                    switch (state.execution) {
                        .controller => {},
                        .cooperative => |cooperative| cooperative.work.deinit(),
                    }
                    state.allocator.destroy(state);
                },
                .open, .draining => @panic("destroying a live controller group"),
            }
        }
        /// Starts the group's root job. `prepare` may make cancellation
        /// available. On failure, the function always runs `rollback` before it
        /// releases the root reference. On success, the executor takes over the
        /// root reference. No backend receives the authority to release it.
        pub fn start(self: *Self, args: anytype, comptime prepare: anytype, comptime run: anytype, comptime rollback: fn (*Record) void) (@typeInfo(@typeInfo(@TypeOf(prepare)).@"fn".return_type.?).error_union.error_set || error{ OutOfMemory, Io, Closed })!void {
            const state = self.data();
            lifetime.retain(state.cell);
            std.Io.Threaded.mutexLockUncancelable(&state.mutex);
            switch (state.phase) {
                .provisional => state.phase = .{ .open = 1 },
                .open, .draining, .retired => @panic("controller group already started"),
            }
            std.Io.Threaded.mutexUnlock(&state.mutex);
            errdefer {
                rollback(state.cell);
                switch (state.execution) {
                    .controller => {},
                    .cooperative => |cooperative| cooperative.work.abandon(),
                }
                self.dropRoot(.aborted);
            }
            try @call(.auto, prepare, .{state.cell} ++ args);
            const Root = struct {
                fn main(execution: *Execution, group: *Self) Result {
                    return run(execution, group.data().cell);
                }
                fn retire(values: struct { *Self }, result: Result) void {
                    values[0].dropRoot(.{ .completed = result });
                }
            };
            switch (state.execution) {
                .controller => |executor| try executor.spawn(Root.main, .{self}, Root.retire),
                .cooperative => |cooperative| cooperative.work.start(),
            }
        }
        fn acquire(self: *Self) bool {
            const state = self.data();
            std.Io.Threaded.mutexLockUncancelable(&state.mutex);
            defer std.Io.Threaded.mutexUnlock(&state.mutex);
            switch (state.phase) {
                .open => |*count| count.* += 1,
                .provisional, .draining, .retired => return false,
            }
            return true;
        }
        fn dropRoot(self: *Self, outcome: Terminal) void {
            const state = self.data();
            std.Io.Threaded.mutexLockUncancelable(&state.mutex);
            const outstanding = state.phase.open;
            state.phase = .{ .draining = .{ .count = outstanding, .outcome = outcome } };
            std.Io.Threaded.mutexUnlock(&state.mutex);
            self.release();
        }
        fn release(self: *Self) void {
            const state = self.data();
            std.Io.Threaded.mutexLockUncancelable(&state.mutex);
            const outcome: ?Terminal = switch (state.phase) {
                .open => |*count| blk: {
                    count.* -= 1;
                    break :blk null;
                },
                .draining => |*draining| blk: {
                    draining.count -= 1;
                    break :blk if (draining.count == 0) draining.outcome else null;
                },
                .provisional, .retired => unreachable,
            };
            if (outcome != null) state.phase = .retired;
            std.Io.Threaded.mutexUnlock(&state.mutex);
            if (outcome) |terminal| {
                const cell = state.cell;
                std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                lifetime.retireLocked(cell, terminal);
                var detached = lifetime.ownership(cell).release();
                std.Io.Threaded.mutexUnlock(&cell.mutex);
                if (@hasField(@TypeOf(lifetime), "retireAfterUnlock")) lifetime.retireAfterUnlock(cell);
                lifetime.release(cell);
                detached.detachAll();
            }
            // Releasing the execution reference may destroy the resource record
            // and this group.
        }
        /// Starts an extra job in the group. On failure, the function releases
        /// the reference it took on the group, and the caller still owns
        /// `args`. On success, the job owns `args` until the shared executor
        /// joins its thread.
        pub fn spawn(self: *Self, args: anytype, comptime run: anytype) error{ OutOfMemory, Io, Closed }!void {
            if (!self.acquire()) return error.Closed;
            errdefer self.release();
            const Args = @TypeOf(args);
            const JobWork = struct {
                fn main(execution: *Execution, group: *Self, values: Args) void {
                    @call(.auto, run, .{ execution, group.data().cell } ++ values);
                }
                fn retire(values: struct { *Self, Args }, _: void) void {
                    values[0].release();
                }
            };
            const executor = switch (self.data().execution) {
                .controller => |executor| executor,
                .cooperative => return error.Closed,
            };
            try executor.spawn(JobWork.main, .{ self, args }, JobWork.retire);
        }
    };
}

/// The execution context of a controller job, which is created only inside
/// the job. The executor that workers use cannot obtain this authority, so a
/// worker can never wait for child execution.
pub const Execution = opaque {
    /// Runs lane zero on this thread and every other lane on its own thread.
    /// If a lane cannot be started, the function calls `failed`, which starts
    /// the backend's shutdown, and then drains every lane that did start. It
    /// returns only after every child thread and retirement callback has
    /// finished.
    pub fn runLanes(self: *Execution, count: usize, context: anytype, comptime run: anytype, comptime failed: anytype, comptime ready: anytype) void {
        if (count == 0) @panic("controller requires an execution lane");
        const Context = @TypeOf(context);
        const Children = struct {
            mutex: std.Io.Mutex = .init,
            changed: std.Io.Condition = .init,
            live: usize = 0,
            fn start(_: *Execution, ctx: Context, lane: usize, _: *@This()) void {
                run(ctx, lane);
            }
            fn retire(args: struct { Context, usize, *@This() }, _: void) void {
                const group = args[2];
                std.Io.Threaded.mutexLockUncancelable(&group.mutex);
                group.live -= 1;
                group.changed.broadcast(io());
                std.Io.Threaded.mutexUnlock(&group.mutex);
            }
        };
        var children: Children = .{};
        const executor: *Executor = @ptrCast(self);
        for (1..count) |lane| {
            std.Io.Threaded.mutexLockUncancelable(&children.mutex);
            children.live += 1;
            executor.spawn(Children.start, .{ context, lane, &children }, Children.retire) catch {
                children.live -= 1;
                std.Io.Threaded.mutexUnlock(&children.mutex);
                failed(context);
                break;
            };
            std.Io.Threaded.mutexUnlock(&children.mutex);
        }
        ready(context);
        run(context, 0);
        std.Io.Threaded.mutexLockUncancelable(&children.mutex);
        while (children.live != 0) children.changed.waitUncancelable(io(), &children.mutex);
        std.Io.Threaded.mutexUnlock(&children.mutex);
    }
};

/// How an operation responds to cancellation. A stream writer stops queueing
/// synchronously (`release`). A callback either restores reusable state and
/// acknowledges it (`acknowledge`), or requires the whole resource to shut
/// down (`close_resource`).
const CancellationPolicy = enum { release, acknowledge, close_resource };
pub const CancelAction = enum { retired, interrupt, close_resource, settled };
pub const Completion = enum { retired, close_resource };
/// The result of one bounded callback slice. After every result except
/// `completed`, the operation keeps its place in the queue.
pub const Progress = union(enum) { yielded, waiting, parked: scheduler.Deadline, completed };
pub const Dispatch = union(enum) { idle, yielded, waiting, parked: scheduler.Deadline, completed };
pub const ExecutionState = enum { preparing, queued, active, cancelling, reusable, cancelled, done };

/// The execution authority of one callback invocation, which exists only
/// while the callback runs.
pub const Running = opaque {
    const Invocation = struct { context: *anyopaque, acknowledge: *const fn (*anyopaque) bool, cancelled: *const fn (*anyopaque) bool, commit: *const fn (*anyopaque) bool };
    /// Orders the start of irreversible work against cancellation, and returns
    /// whether the commit began before any cancellation. A successful commit
    /// stays in effect across a yield during retirement, and it never releases
    /// ownership of the execution.
    pub fn beginCommit(self: *Running) bool {
        const state: *Invocation = @ptrCast(@alignCast(self));
        return state.commit(state.context);
    }
    pub fn acknowledgeCancellation(self: *Running) bool {
        const state: *Invocation = @ptrCast(@alignCast(self));
        return state.acknowledge(state.context);
    }
    /// Whether the invocation has been cancelled, read under the lock of the
    /// invocation's owner. Holding this borrowed handle also shows that the
    /// bounded host work runs on a live controller.
    pub fn cancelled(self: *Running) bool {
        const state: *Invocation = @ptrCast(@alignCast(self));
        return state.cancelled(state.context);
    }
};

pub const CallbackCancellation = enum { acknowledge, close_resource };

/// Returns a FIFO lane of operations or writers for one resource. Admission
/// binds a node to its owner and lane before it publishes a handle to the
/// node. The callback payload and the ticket share one allocation, which the
/// queue's reference and the observers' references keep alive. A writer's
/// allocation holds a reference to its resource until it is released. Only
/// this code unlinks nodes or completes callback execution.
pub fn Lane(comptime Record: type, comptime mode: enum { operation, writer }, comptime callbacks: anytype) type {
    return struct {
        const Self = @This();
        const owns_cell = mode == .operation;
        const Node = struct {
            allocator: std.mem.Allocator,
            cell: if (owns_cell) Record else *Record,
            lane: *Self,
            refs: std.atomic.Value(usize) = .init(2),
            previous: ?*Node = null,
            next: ?*Node = null,
            phase: enum { queued, active, retired },
            execution: ExecutionState = .queued,
            invocation: union(enum) {
                unstarted,
                active: struct {
                    progress: enum { running, suspended, returned },
                    commitment: enum { reversible, committed } = .reversible,
                },
            } = .unstarted,

            fn suspended(self: *Node) bool {
                return self.invocation == .active and self.invocation.active.progress == .suspended;
            }
            fn settledInvocation(self: *Node) bool {
                return self.invocation == .active and (self.invocation.active.progress == .returned or self.invocation.active.commitment == .committed);
            }
            fn commitErased(raw: *anyopaque) bool {
                const self: *Node = @ptrCast(@alignCast(raw));
                const cell = self.owner();
                std.Io.Threaded.mutexLockUncancelable(self.lane.mutex);
                defer std.Io.Threaded.mutexUnlock(self.lane.mutex);
                std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                defer std.Io.Threaded.mutexUnlock(&cell.mutex);
                if (!owns_cell or self.execution != .active or self.invocation != .active or self.invocation.active.progress != .running) return false;
                self.invocation.active.commitment = .committed;
                return true;
            }

            fn owner(self: *Node) *Record {
                return if (owns_cell) &self.cell else self.cell;
            }
            fn retain(self: *Node) void {
                _ = self.refs.fetchAdd(1, .monotonic);
            }
            fn release(self: *Node) void {
                if (self.refs.fetchSub(1, .acq_rel) != 1) return;
                const allocator = self.allocator;
                if (owns_cell) {
                    callbacks.deinit(&self.cell);
                    allocator.destroy(self);
                } else {
                    const cell = self.cell;
                    allocator.destroy(self);
                    callbacks.release(cell);
                }
            }
            fn begin(self: *Node) bool {
                if (self.phase != .active) return false;
                switch (self.execution) {
                    .queued => self.execution = .active,
                    .active => {},
                    .cancelling, .reusable => if (!self.suspended()) return false,
                    .preparing, .cancelled, .done => return false,
                }
                return true;
            }
            fn requestCancellation(self: *Node) void {
                if (owns_cell and self.execution == .active and self.settledInvocation()) return;
                switch (self.execution) {
                    .preparing, .queued, .active => self.execution = .cancelling,
                    .cancelling, .reusable, .cancelled, .done => {},
                }
            }
            fn acknowledgeErased(raw: *anyopaque) bool {
                const self: *Node = @ptrCast(@alignCast(raw));
                return self.acknowledge();
            }
            fn cancelledErased(raw: *anyopaque) bool {
                const self: *Node = @ptrCast(@alignCast(raw));
                const cell = self.owner();
                std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                defer std.Io.Threaded.mutexUnlock(&cell.mutex);
                return switch (self.execution) {
                    .cancelling, .reusable, .cancelled => true,
                    .preparing, .queued, .active, .done => false,
                };
            }
            fn acknowledge(self: *Node) bool {
                if (self.execution != .cancelling) return false;
                self.execution = .reusable;
                return true;
            }
        };
        /// A reference to an operation in the lane, held by a reader of the
        /// operation's state. A ticket keeps the node's storage alive, but it
        /// cannot begin or complete backend execution or remove queue entries.
        /// Releasing a ticket cannot destroy an operation that the queue still
        /// owns.
        pub const Ticket = opaque {
            fn entry(self: *const Ticket) *Node {
                return @ptrCast(@alignCast(@constCast(self)));
            }
            pub fn retain(self: *Ticket) void {
                self.entry().retain();
            }
            /// Releases one ticket reference. The queue's own reference is
            /// separate and is not affected.
            pub fn release(self: *Ticket) void {
                self.entry().release();
            }
            pub fn owner(self: *const Ticket) *Record {
                return self.entry().owner();
            }
            pub fn successor(self: *const Ticket) ?*Ticket {
                return if (self.entry().next) |next| @ptrCast(next) else null;
            }
            pub fn status(self: *const Ticket) ExecutionState {
                return self.entry().execution;
            }
            /// Makes the admitted operation runnable, and returns whether it
            /// did. The caller must hold the resource lock and the operation
            /// lock, and must call this only after the operation was attached
            /// to its task scope. When the operation was already cancelled,
            /// this function returns false, because cancellation cannot be
            /// reversed.
            pub fn publish(self: *Ticket) bool {
                const node = self.entry();
                if (node.execution != .preparing) return false;
                node.execution = .queued;
                return true;
            }
            /// Whether the operation's invocation has committed. As with the
            /// final execution state, the caller must read this under the
            /// operation lock.
            pub fn committed(self: *const Ticket) bool {
                const node = self.entry();
                return node.invocation == .active and node.invocation.active.commitment == .committed;
            }
            pub fn isCancelled(self: *const Ticket) bool {
                return switch (self.status()) {
                    .cancelling, .reusable, .cancelled => true,
                    .preparing, .queued, .active, .done => false,
                };
            }
            /// Marks the operation for cancellation. Resource shutdown calls
            /// this function while it holds the operation's state lock.
            pub fn requestCancellation(self: *Ticket) void {
                self.entry().requestCancellation();
            }
            /// Returns whether the running callback must stop, where
            /// `resource_closed` states whether its resource has closed. A
            /// resource sets its closed flag before it cancels each of its
            /// operations. A callback that reads the flag in between returns
            /// early, and a callback that has returned can no longer be
            /// cancelled. Therefore this function cancels the operation itself
            /// before it returns true, so an operation that stopped early never
            /// completes as a success. The caller must hold the operation lock.
            pub fn observeCancellation(self: *Ticket, resource_closed: bool) bool {
                if (resource_closed) self.requestCancellation();
                return self.isCancelled();
            }
            pub fn cancel(self: *Ticket) void {
                const node = self.entry();
                const cell = node.owner();
                const mutex = node.lane.mutex;
                std.Io.Threaded.mutexLockUncancelable(mutex);
                std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                const policy: CallbackCancellation = callbacks.cancelPolicy(cell);
                const action = node.lane.cancelNode(node, switch (policy) {
                    .acknowledge => .acknowledge,
                    .close_resource => .close_resource,
                });
                callbacks.notifyOperation(cell);
                std.Io.Threaded.mutexUnlock(&cell.mutex);
                callbacks.cancelResource(cell, action);
                std.Io.Threaded.mutexUnlock(mutex);
                if (action == .retired) {
                    callbacks.retireOperation(cell);
                    node.release();
                }
            }
        };
        /// A writer's place in the lane, which it keeps across incremental
        /// write calls. Every writer operation finds the resource through the
        /// writer's admission, so no operation takes the resource as a separate
        /// argument.
        pub const Writer = opaque {
            fn entry(self: *const Writer) *Node {
                return @ptrCast(@alignCast(@constCast(self)));
            }
            pub fn linked(self: *const Writer) bool {
                return self.entry().phase != .retired;
            }
            pub fn active(self: *const Writer) bool {
                return self.entry().phase == .active;
            }
            pub fn write(self: *Writer, bytes: []const u8) @typeInfo(@TypeOf(callbacks.write)).@"fn".return_type.? {
                const node = self.entry();
                const cell = node.owner();
                std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                defer std.Io.Threaded.mutexUnlock(&cell.mutex);
                return callbacks.write(cell, node.begin(), bytes);
            }
            pub fn source(self: *Writer) @typeInfo(@TypeOf(callbacks.source)).@"fn".return_type.? {
                return callbacks.source(self.entry().owner(), @intFromPtr(self));
            }
            pub fn finish(self: *Writer) void {
                self.end(false);
            }
            pub fn cancel(self: *Writer) void {
                self.end(true);
            }
            fn end(self: *Writer, cancelled: bool) void {
                const node = self.entry();
                const cell = node.owner();
                std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                if (cancelled) {
                    _ = node.lane.cancelNode(node, .release);
                } else {
                    _ = node.lane.finishAndRemove(node);
                }
                callbacks.notify(cell);
                std.Io.Threaded.mutexUnlock(&cell.mutex);
                node.release(); // queue ownership
                node.release(); // writer ownership
            }
        };
        mutex: *std.Io.Mutex,
        count: usize = 0,
        first: ?*Node = null,
        last: ?*Node = null,

        pub fn init(mutex: *std.Io.Mutex) Self {
            return .{ .mutex = mutex };
        }
        pub fn front(self: *const Self) ?*Ticket {
            return if (self.first) |node| @ptrCast(node) else null;
        }
        pub fn empty(self: *const Self) bool {
            return self.first == null;
        }
        /// Whether the operation at the head of the lane may run. The caller
        /// must hold the resource lock. An admitted operation that has not
        /// been published keeps its FIFO position, but it cannot be given to
        /// a controller to run.
        pub fn dispatchable(self: *const Self) bool {
            const node = self.first orelse return false;
            const cell = node.owner();
            std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
            defer std.Io.Threaded.mutexUnlock(&cell.mutex);
            return node.execution != .preparing;
        }
        pub fn hasCapacity(self: *const Self, limit: usize) bool {
            return self.count < limit;
        }
        /// Whether the writer that issued `key` is at the head of the lane. The
        /// caller must hold the resource lock. Because the check only compares
        /// the key with the queue head, type-erased readiness checks never
        /// leave the lane that owns them.
        pub fn writerReady(self: *const Self, key: u64) bool {
            if (owns_cell) @compileError("writer readiness requires a writer lane");
            return if (self.first) |node| @intFromPtr(node) == key else true;
        }
        fn append(self: *Self, node: *Node) void {
            if (self.last) |last| last.next = node else self.first = node;
            self.last = node;
            self.count += 1;
        }
        /// Uninitialized storage for one admission, allocated before the
        /// publication locks are taken. It owns no operation payload until
        /// admission succeeds.
        pub const Prepared = opaque {
            fn entry(self: *Prepared) *Node {
                return @ptrCast(@alignCast(self));
            }
            pub fn discard(self: *Prepared) void {
                const node = self.entry();
                node.allocator.destroy(node);
            }
            /// Admits an operation, and returns its ticket, or null when the
            /// lane is full. The caller must hold the issuing resource's lock.
            /// On success, the lane takes ownership of this storage. On
            /// rejection, the caller keeps the storage, and `args` are neither
            /// used nor consumed. `initialize` must not allocate or fail.
            pub fn admit(self: *Prepared, limit: usize, args: anytype, comptime initialize: anytype) ?*Ticket {
                if (!owns_cell) @compileError("stream lanes admit writer permits");
                const node = self.entry();
                const lane = node.lane;
                if (!lane.hasCapacity(limit)) return null;
                node.refs = .init(2);
                node.previous = lane.last;
                node.next = null;
                node.phase = if (lane.first == null) .active else .queued;
                node.execution = .preparing;
                node.invocation = .unstarted;
                const ticket: *Ticket = @ptrCast(node);
                @call(.auto, initialize, .{ &node.cell, ticket } ++ args);
                lane.append(node);
                return ticket;
            }
            /// Admits a writer, and returns it, or null when the lane is full.
            /// The caller must hold the issuing resource's lock. On success,
            /// the lane takes ownership of this storage, and the writer takes
            /// a reference to `cell`. On rejection, the caller keeps the
            /// storage, and no reference to `cell` is taken. Neither outcome
            /// allocates.
            pub fn admitWriter(self: *Prepared, cell: *Record, limit: usize) ?*Writer {
                if (owns_cell) @compileError("callback lanes admit operation observers");
                const node = self.entry();
                const lane = node.lane;
                if (!lane.hasCapacity(limit)) return null;
                node.refs = .init(2);
                node.previous = lane.last;
                node.next = null;
                node.phase = if (lane.first == null) .active else .queued;
                node.execution = .queued;
                node.invocation = .unstarted;
                node.cell = cell;
                callbacks.retain(cell);
                lane.append(node);
                return @ptrCast(node);
            }
        };
        pub fn prepare(self: *Self, allocator: std.mem.Allocator) error{OutOfMemory}!*Prepared {
            const node = try allocator.create(Node);
            node.allocator = allocator;
            node.lane = self;
            return @ptrCast(node);
        }
        fn executeToCompletion(cell: *Record, running: *Running) Progress {
            callbacks.execute(cell, running);
            return .completed;
        }
        /// Runs the next operation to completion on a controller, and returns
        /// whether there was one. Controller execution uses the same dispatch
        /// and retirement protocol as resumable execution, with one callback
        /// slice that always completes.
        pub fn runNext(self: *Self) bool {
            return switch (self.advanceNext(executeToCompletion)) {
                .idle => false,
                .yielded, .waiting, .parked, .completed => true,
            };
        }
        /// Runs one callback slice of the operation at the head of the lane.
        /// Only one executor dispatches a lane. A callback that yields keeps
        /// its FIFO position and the queue's reference, even after its last
        /// ticket is released. Cancelling suspended work resumes it, so that
        /// its unwinding can finish.
        pub fn advanceNext(self: *Self, comptime advance: *const fn (*Record, *Running) Progress) Dispatch {
            const mutex = self.mutex;
            std.Io.Threaded.mutexLockUncancelable(mutex);
            const node = self.first orelse {
                std.Io.Threaded.mutexUnlock(mutex);
                return .idle;
            };
            const cell = node.owner();
            std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
            if (node.execution == .preparing) {
                std.Io.Threaded.mutexUnlock(&cell.mutex);
                std.Io.Threaded.mutexUnlock(mutex);
                return .idle;
            }
            const execute = (node.suspended() or callbacks.runnable(cell)) and node.begin();
            if (execute) {
                switch (node.invocation) {
                    .unstarted => node.invocation = .{ .active = .{ .progress = .running } },
                    .active => |*active| active.progress = .running,
                }
            } else node.requestCancellation();
            std.Io.Threaded.mutexUnlock(&cell.mutex);
            std.Io.Threaded.mutexUnlock(mutex);
            const progress = if (execute) blk: {
                var execution: Running.Invocation = .{ .context = node, .acknowledge = Node.acknowledgeErased, .cancelled = Node.cancelledErased, .commit = Node.commitErased };
                break :blk advance(cell, @as(*Running, @ptrCast(&execution)));
            } else @as(Progress, .completed);
            std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
            if (node.invocation == .active) node.invocation.active.progress = switch (progress) {
                .yielded, .waiting, .parked => .suspended,
                .completed => .returned,
            };
            std.Io.Threaded.mutexUnlock(&cell.mutex);
            std.Io.Threaded.mutexLockUncancelable(mutex);
            std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
            switch (progress) {
                .yielded, .waiting, .parked => {
                    std.Io.Threaded.mutexUnlock(&cell.mutex);
                    std.Io.Threaded.mutexUnlock(mutex);
                    return switch (progress) {
                        .yielded => .yielded,
                        .waiting => .waiting,
                        .parked => |deadline| .{ .parked = deadline },
                        .completed => unreachable,
                    };
                },
                .completed => {},
            }
            const completion = self.finishAndRemove(node);
            callbacks.notifyOperation(cell);
            std.Io.Threaded.mutexUnlock(&cell.mutex);
            callbacks.completeResource(cell, completion);
            std.Io.Threaded.mutexUnlock(mutex);
            callbacks.retireOperation(cell);
            node.release();
            return .completed;
        }
        fn cancelNode(self: *Self, node: *Node, policy: CancellationPolicy) CancelAction {
            switch (node.execution) {
                .preparing, .queued => {
                    node.requestCancellation();
                    _ = node.acknowledge();
                    _ = self.finishAndRemove(node);
                    return .retired;
                },
                .active => {
                    if (owns_cell and node.settledInvocation()) return .settled;
                    node.requestCancellation();
                    return switch (policy) {
                        .close_resource => .close_resource,
                        .acknowledge => .interrupt,
                        .release => blk: {
                            _ = node.acknowledge();
                            _ = self.finishAndRemove(node);
                            break :blk .retired;
                        },
                    };
                },
                .cancelling, .reusable, .cancelled, .done => return .settled,
            }
        }
        fn finishAndRemove(self: *Self, node: *Node) Completion {
            const result: Completion = if (node.execution == .cancelling) .close_resource else .retired;
            node.execution = switch (node.execution) {
                .preparing, .queued, .active, .done => .done,
                .cancelling, .reusable, .cancelled => .cancelled,
            };
            const was_active = node.phase == .active;
            if (node.previous) |previous| previous.next = node.next else self.first = node.next;
            if (node.next) |next| {
                next.previous = node.previous;
                if (was_active) next.phase = .active;
            } else self.last = node.previous;
            self.count -= 1;
            node.phase = .retired;
            node.previous = null;
            node.next = null;
            return result;
        }
    };
}

test "native: shared lane owns admission and writer retirement" {
    const Probe = struct {
        mutex: std.Io.Mutex = .init,
        pins: usize = 0,
        bytes: usize = 0,
        fn retain(self: *@This()) void {
            self.pins += 1;
        }
        fn release(self: *@This()) void {
            self.pins -= 1;
        }
        fn write(self: *@This(), turn: bool, bytes: []const u8) ?usize {
            if (!turn) return null;
            self.bytes += bytes.len;
            return bytes.len;
        }
        fn notify(_: *@This()) void {}
        fn source(_: *@This(), _: u64) u64 {
            return 7;
        }
    };
    const Queue = Lane(Probe, .writer, .{ .retain = Probe.retain, .release = Probe.release, .write = Probe.write, .notify = Probe.notify, .source = Probe.source });
    var probe: Probe = .{};
    var lane = Queue.init(&probe.mutex);
    var owned: [3]?*Queue.Writer = @splat(null);
    defer for (owned) |entry| {
        if (entry) |writer| writer.cancel();
    };
    const first_prepared = try lane.prepare(std.testing.allocator);
    owned[0] = first_prepared.admitWriter(&probe, 2);
    const second_prepared = try lane.prepare(std.testing.allocator);
    owned[1] = second_prepared.admitWriter(&probe, 2);
    var pending: ?*Queue.Prepared = try lane.prepare(std.testing.allocator);
    defer if (pending) |prepared| prepared.discard();
    try std.testing.expect(pending.?.admitWriter(&probe, 2) == null);
    try std.testing.expectEqual(@as(usize, 2), probe.pins);
    const first = owned[0].?;
    const second = owned[1].?;
    try std.testing.expectEqual(@as(?usize, 2), first.write("ab"));
    try std.testing.expect(second.write("x") == null);
    owned[1] = null;
    second.cancel();
    owned[2] = pending.?.admitWriter(&probe, 2);
    pending = null;
    const third = owned[2].?;
    try std.testing.expect(!third.active());
    owned[0] = null;
    first.finish();
    try std.testing.expect(third.active());
    try std.testing.expectEqual(@as(u64, 7), third.source());
    try std.testing.expectEqual(@as(?usize, 1), third.write("c"));
    owned[2] = null;
    third.finish();
    try std.testing.expectEqual(@as(usize, 3), probe.bytes);
    try std.testing.expectEqual(@as(usize, 0), probe.pins);
}

test "native: lane ownership outlives released operation observers" {
    const Probe = struct {
        mutex: std.Io.Mutex = .init,
        executed: usize = 0,
        destroyed: usize = 0,
    };
    const Operation = struct {
        mutex: std.Io.Mutex = .init,
        probe: *Probe,
        value: usize,
        fn initialize(self: *@This(), _: anytype, probe: *Probe, value: usize) void {
            self.* = .{ .probe = probe, .value = value };
        }
        fn deinit(self: *@This()) void {
            self.probe.destroyed += 1;
        }
        fn runnable(_: *@This()) bool {
            return true;
        }
        fn execute(self: *@This(), _: *Running) void {
            self.probe.executed += self.value;
        }
        fn notify(_: *@This()) void {}
        fn complete(_: *@This(), _: Completion) void {}
        fn cancellation(_: *@This()) CallbackCancellation {
            return .acknowledge;
        }
        fn cancelResource(_: *@This(), _: CancelAction) void {}
    };
    const Queue = Lane(Operation, .operation, .{ .deinit = Operation.deinit, .runnable = Operation.runnable, .execute = Operation.execute, .notifyOperation = Operation.notify, .completeResource = Operation.complete, .cancelPolicy = Operation.cancellation, .cancelResource = Operation.cancelResource, .retireOperation = struct {
        fn retire(_: *Operation) void {}
    }.retire });
    var probe: Probe = .{};
    var lane = Queue.init(&probe.mutex);
    var observers: [2]?*Queue.Ticket = @splat(null);
    defer {
        for (observers) |observer| if (observer) |ticket| {
            ticket.cancel();
            ticket.release();
        };
        while (lane.runNext()) {}
    }
    observers[0] = (try lane.prepare(std.testing.allocator)).admit(2, .{ &probe, @as(usize, 17) }, Operation.initialize);
    observers[1] = (try lane.prepare(std.testing.allocator)).admit(2, .{ &probe, @as(usize, 23) }, Operation.initialize);
    const rejected = try lane.prepare(std.testing.allocator);
    try std.testing.expect(rejected.admit(2, .{ &probe, @as(usize, 99) }, Operation.initialize) == null);
    rejected.discard();
    const first = observers[0].?;
    try std.testing.expect(!lane.runNext());
    try std.testing.expectEqual(@as(usize, 0), probe.executed);
    try std.testing.expect(observers[1].?.publish());
    try std.testing.expect(!lane.runNext());
    try std.testing.expect(first.publish());
    observers[0] = null;
    first.release();
    try std.testing.expectEqual(@as(usize, 0), probe.destroyed);
    try std.testing.expect(lane.runNext());
    try std.testing.expectEqual(@as(usize, 17), probe.executed);
    try std.testing.expectEqual(@as(usize, 1), probe.destroyed);
    const retained = observers[1].?;
    retained.retain();
    retained.release();
    try std.testing.expect(lane.runNext());
    try std.testing.expectEqual(ExecutionState.done, retained.status());
    try std.testing.expectEqual(@as(usize, 40), probe.executed);
    try std.testing.expectEqual(@as(usize, 1), probe.destroyed);
    observers[1] = null;
    retained.release();
    try std.testing.expectEqual(@as(usize, 2), probe.destroyed);
    const unpublished = (try lane.prepare(std.testing.allocator)).admit(2, .{ &probe, @as(usize, 99) }, Operation.initialize).?;
    defer unpublished.release();
    unpublished.cancel();
    try std.testing.expect(!unpublished.publish());
    try std.testing.expect(!lane.runNext());
    try std.testing.expectEqual(ExecutionState.cancelled, unpublished.status());
    try std.testing.expectEqual(@as(usize, 40), probe.executed);
}

test "native: prepared controller jobs reuse storage without allocator access" {
    const Probe = struct {
        done: std.Io.Event = .unset,
        value: usize = 0,
        fn run(_: *Execution, _: *@This(), value: usize) usize {
            return value;
        }
        fn finish(args: struct { *@This(), usize }, value: usize) void {
            args[0].value = value;
            args[0].done.set(io());
        }
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const owner = try Owner.init(failing.allocator(), 2);
    defer owner.deinit();
    const executor = owner.access();
    try executor.prepare();
    failing.fail_index = failing.alloc_index;
    var probe: Probe = .{};
    for (0..3) |index| {
        probe.done.reset();
        try executor.spawn(Probe.run, .{ &probe, index }, Probe.finish);
        probe.done.waitUncancelable(io());
        try std.testing.expectEqual(index, probe.value);
    }
    try std.testing.expect(!failing.has_induced_failure);
}

test "native: resumable lanes join cancellation without allocating or losing FIFO ownership" {
    const Probe = struct {
        mutex: std.Io.Mutex = .init,
        calls: usize = 0,
        unwound: usize = 0,
        destroyed: usize = 0,
        completed: usize = 0,
    };
    const Operation = struct {
        mutex: std.Io.Mutex = .init,
        probe: *Probe,
        remaining: usize = 2,
        fn initialize(self: *@This(), _: anytype, probe: *Probe) void {
            self.* = .{ .probe = probe };
        }
        fn deinit(self: *@This()) void {
            self.probe.destroyed += 1;
        }
        fn runnable(_: *@This()) bool {
            return true;
        }
        fn execute(_: *@This(), _: *Running) void {
            unreachable;
        }
        fn advance(self: *@This(), running: *Running) Progress {
            self.probe.calls += 1;
            if (running.cancelled()) {
                self.probe.unwound += 1;
                if (self.remaining > 0) {
                    self.remaining -= 1;
                    return .yielded;
                }
                _ = running.acknowledgeCancellation();
                return .completed;
            }
            if (self.remaining > 0) {
                self.remaining -= 1;
                return .yielded;
            }
            self.probe.completed += 1;
            return .completed;
        }
        fn notify(_: *@This()) void {}
        fn complete(_: *@This(), _: Completion) void {}
        fn cancellation(_: *@This()) CallbackCancellation {
            return .acknowledge;
        }
        fn cancelResource(_: *@This(), _: CancelAction) void {}
        fn retire(_: *@This()) void {}
    };
    const Queue = Lane(Operation, .operation, .{ .deinit = Operation.deinit, .runnable = Operation.runnable, .execute = Operation.execute, .notifyOperation = Operation.notify, .completeResource = Operation.complete, .cancelPolicy = Operation.cancellation, .cancelResource = Operation.cancelResource, .retireOperation = Operation.retire });
    var probe: Probe = .{};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var lane = Queue.init(&probe.mutex);
    const first = (try lane.prepare(failing.allocator())).admit(2, .{&probe}, Operation.initialize).?;
    defer first.release();
    const second = (try lane.prepare(failing.allocator())).admit(2, .{&probe}, Operation.initialize).?;
    defer {
        while (lane.advanceNext(Operation.advance) != .idle) {}
    }
    try std.testing.expectEqual(@as(Dispatch, .idle), lane.advanceNext(Operation.advance));
    try std.testing.expect(first.publish());
    try std.testing.expect(second.publish());
    // Queue ownership alone keeps the second operation and its continuation.
    second.release();
    failing.fail_index = failing.alloc_index;
    try std.testing.expectEqual(@as(Dispatch, .yielded), lane.advanceNext(Operation.advance));
    first.cancel();
    try std.testing.expectEqual(@as(Dispatch, .yielded), lane.advanceNext(Operation.advance));
    try std.testing.expectEqual(@as(usize, 0), probe.completed);
    try std.testing.expectEqual(@as(Dispatch, .completed), lane.advanceNext(Operation.advance));
    try std.testing.expectEqual(ExecutionState.cancelled, first.status());
    try std.testing.expectEqual(@as(usize, 2), probe.unwound);
    try std.testing.expectEqual(@as(Dispatch, .yielded), lane.advanceNext(Operation.advance));
    try std.testing.expectEqual(@as(Dispatch, .yielded), lane.advanceNext(Operation.advance));
    try std.testing.expectEqual(@as(Dispatch, .completed), lane.advanceNext(Operation.advance));
    try std.testing.expectEqual(@as(usize, 1), probe.completed);
    try std.testing.expectEqual(@as(usize, 1), probe.destroyed);
    try std.testing.expectEqual(@as(Dispatch, .idle), lane.advanceNext(Operation.advance));
    try std.testing.expect(!failing.has_induced_failure);
}

test "native: cooperative groups join scope cancellation and unwind failed publication" {
    const heap = @import("heap.zig");
    const external = @import("external.zig");
    const transfers = @import("port_transfer.zig");
    const Probe = struct {
        const TestRecord = struct {
            const Activity = Group(@This(), void, .{ .retain = retainReadiness, .release = releaseReadiness, .retireLocked = retire, .ownership = ownershipOf });
            group: *Activity,
            mutex: std.Io.Mutex = .init,
            refs: std.atomic.Value(usize) = .init(0),
            cancelled: std.atomic.Value(bool) = .init(false),
            ready: std.Io.Event = .unset,
            ownership: external.Ownership = .provisional,
            retired: bool = false,
            cleaned: bool = false,
            reject: bool,
            pub fn retainReadiness(self: *@This()) void {
                _ = self.refs.fetchAdd(1, .monotonic);
            }
            pub fn releaseReadiness(self: *@This()) void {
                _ = self.refs.fetchSub(1, .acq_rel);
            }
            pub fn retainExternalMember(self: *@This()) void {
                self.retainReadiness();
            }
            pub fn releaseExternalMember(self: *@This()) void {
                self.releaseReadiness();
            }
            pub fn cancelExternalMember(self: *@This(), _: *external.ScopeIdentity) void {
                self.cancelled.store(true, .release);
                self.group.wake();
            }
            fn ownershipOf(self: *@This()) *external.Ownership {
                return &self.ownership;
            }
            fn prepare(self: *@This(), scope: *scheduler.TaskScope) error{ OutOfMemory, ScopeClosing }!void {
                if (self.reject) return error.ScopeClosing;
                try transfers.publishScope(@This(), self, scope, ownershipOf);
            }
            fn rollback(self: *@This()) void {
                self.cancelled.store(true, .release);
            }
            fn runController(_: *Execution, _: *@This()) void {
                unreachable;
            }
            fn advance(self: *@This()) scheduler.Cooperative.Progress {
                if (self.cancelled.load(.acquire)) {
                    self.cleaned = true;
                    return .completed;
                }
                self.ready.set(io());
                return .waiting;
            }
            fn retire(self: *@This(), _: Outcome(void)) void {
                self.retired = true;
            }
        };
        fn run(allocator: std.mem.Allocator, reject: bool) !void {
            var cleanup = heap.testing.Cleanup.init(allocator);
            defer cleanup.deinit();
            var runtime = try scheduler.Scheduler.init(cleanup.capability(), .{ .worker_pool = 1 }, .manual);
            var scope = scheduler.TaskScope.init(runtime.worker());
            var live = true;
            defer if (live) runtime.deinit(&scope);
            // SAFETY: group is assigned before publication can invoke callbacks.
            var cell: TestRecord = .{ .reject = reject, .group = undefined };
            cell.group = try TestRecord.Activity.initCooperative(runtime.worker(), &cell, TestRecord.advance);
            defer cell.group.deinit();
            if (reject) {
                try std.testing.expectError(error.ScopeClosing, cell.group.start(.{&scope}, TestRecord.prepare, TestRecord.runController, TestRecord.rollback));
            } else {
                try cell.group.start(.{&scope}, TestRecord.prepare, TestRecord.runController, TestRecord.rollback);
                cell.ready.waitUncancelable(io());
            }
            runtime.deinit(&scope);
            live = false;
            try std.testing.expect(cell.retired);
            try std.testing.expectEqual(!reject, cell.cleaned);
            try std.testing.expectEqual(@as(usize, 0), cell.refs.load(.acquire));
            // Group destruction above runs after the scheduler has gone away.
        }
    };
    for ([_]bool{ false, true }) |reject|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{reject});
}

test "native: a callback that stops because its resource closed completes as cancelled" {
    const Operation = struct {
        mutex: std.Io.Mutex = .init,
        ticket: *anyopaque,
        commit_first: bool,
        stopped: *bool,
        fn initialize(self: *@This(), ticket: anytype, commit_first: bool, stopped: *bool) void {
            self.* = .{ .ticket = @ptrCast(ticket), .commit_first = commit_first, .stopped = stopped };
        }
        fn deinit(_: *@This()) void {}
        fn runnable(_: *@This()) bool {
            return true;
        }
        // The resource has set its closed flag and has not yet cancelled this
        // operation when the callback asks whether to stop.
        fn execute(self: *@This(), running: *Running) void {
            if (self.commit_first) std.debug.assert(running.beginCommit());
            const ticket: *Queue.Ticket = @ptrCast(self.ticket);
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            defer std.Io.Threaded.mutexUnlock(&self.mutex);
            self.stopped.* = ticket.observeCancellation(true);
        }
        fn notify(_: *@This()) void {}
        fn complete(_: *@This(), _: Completion) void {}
        fn cancellation(_: *@This()) CallbackCancellation {
            return .acknowledge;
        }
        fn cancelResource(_: *@This(), _: CancelAction) void {}
        fn retire(_: *@This()) void {}
        const Queue = Lane(@This(), .operation, .{ .deinit = deinit, .runnable = runnable, .execute = execute, .notifyOperation = notify, .completeResource = complete, .cancelPolicy = cancellation, .cancelResource = cancelResource, .retireOperation = retire });
    };
    for ([_]bool{ true, false }) |commit_first| {
        var mutex: std.Io.Mutex = .init;
        var stopped = false;
        var lane = Operation.Queue.init(&mutex);
        const ticket = (try lane.prepare(std.testing.allocator)).admit(1, .{ commit_first, &stopped }, Operation.initialize).?;
        defer ticket.release();
        try std.testing.expect(ticket.publish());
        try std.testing.expect(lane.runNext());
        try std.testing.expectEqual(!commit_first, stopped);
        try std.testing.expectEqual(if (commit_first) ExecutionState.done else ExecutionState.cancelled, ticket.status());
    }
}

test "native: committed lane invocation joins yielded retirement without cancellation relabeling" {
    const Probe = struct {
        mutex: std.Io.Mutex = .init,
        committed: usize = 0,
        cancelled: usize = 0,
        destroyed: usize = 0,
    };
    const Operation = struct {
        mutex: std.Io.Mutex = .init,
        probe: *Probe,
        commit_first: bool,
        slice: usize = 0,
        fn initialize(self: *@This(), _: anytype, probe: *Probe, commit_first: bool) void {
            self.* = .{ .probe = probe, .commit_first = commit_first };
        }
        fn deinit(self: *@This()) void {
            self.probe.destroyed += 1;
        }
        fn runnable(_: *@This()) bool {
            return true;
        }
        fn execute(_: *@This(), _: *Running) void {
            unreachable;
        }
        fn advance(self: *@This(), running: *Running) Progress {
            defer self.slice += 1;
            if (self.slice == 0 and !self.commit_first) return .yielded;
            if (running.beginCommit()) {
                self.probe.committed += 1;
                if (running.cancelled()) self.probe.cancelled += 1;
            } else if (running.cancelled()) {
                self.probe.cancelled += 1;
                _ = running.acknowledgeCancellation();
            }
            return if (self.slice < 2) .yielded else .completed;
        }
        fn notify(_: *@This()) void {}
        fn complete(_: *@This(), _: Completion) void {}
        fn cancellation(_: *@This()) CallbackCancellation {
            return .close_resource;
        }
        fn cancelResource(_: *@This(), _: CancelAction) void {}
        fn retire(_: *@This()) void {}
    };
    const Queue = Lane(Operation, .operation, .{ .deinit = Operation.deinit, .runnable = Operation.runnable, .execute = Operation.execute, .notifyOperation = Operation.notify, .completeResource = Operation.complete, .cancelPolicy = Operation.cancellation, .cancelResource = Operation.cancelResource, .retireOperation = Operation.retire });
    for ([_]bool{ true, false }) |commit_first| {
        var probe: Probe = .{};
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var lane = Queue.init(&probe.mutex);
        const ticket = (try lane.prepare(failing.allocator())).admit(1, .{ &probe, commit_first }, Operation.initialize).?;
        defer ticket.release();
        defer while (lane.advanceNext(Operation.advance) != .idle) {};
        try std.testing.expect(ticket.publish());
        failing.fail_index = failing.alloc_index;
        try std.testing.expectEqual(@as(Dispatch, .yielded), lane.advanceNext(Operation.advance));
        ticket.cancel();
        try std.testing.expectEqual(@as(usize, 0), probe.destroyed);
        try std.testing.expectEqual(@as(Dispatch, .yielded), lane.advanceNext(Operation.advance));
        ticket.cancel();
        try std.testing.expectEqual(@as(Dispatch, .completed), lane.advanceNext(Operation.advance));
        try std.testing.expectEqual(if (commit_first) ExecutionState.done else ExecutionState.cancelled, ticket.status());
        try std.testing.expectEqual(commit_first, ticket.committed());
        try std.testing.expectEqual(@as(usize, if (commit_first) 3 else 0), probe.committed);
        try std.testing.expectEqual(@as(usize, if (commit_first) 0 else 2), probe.cancelled);
        try std.testing.expect(!failing.has_induced_failure);
    }
}
