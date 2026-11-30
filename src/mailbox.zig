//! A task's mailbox. A mailbox is the only object that an address refers to.
//!
//! Every task record owns one mailbox. The mailbox is created with the task
//! record, and it is closed when the task's fiber finishes. An address value
//! holds a reference to the mailbox and nothing else. Because the mailbox never
//! points back at the task record, at the task's result, or at any value that
//! could hold an address, an address can be sent through any mailbox without
//! creating a reference cycle.
//!
//! The mailbox is a readiness object in the sense of `external.WaitList`. A
//! receiver waits on `.receive`, and a sender waits on `.space` when the
//! mailbox is full. Closing the mailbox wakes both kinds of waiter, so no wait
//! outlives the task that it waits on.

const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const external = @import("external.zig");
const poll = @import("poll.zig");
const list = @import("list.zig");
const dict = @import("dict.zig");

const Value = value.Value;

/// The readiness conditions of one mailbox. Each condition is a distinct key
/// in the mailbox's one wait list. As a result, a sender and a receiver can
/// wait on the same mailbox at the same time, and a new message or the closing
/// of the mailbox wakes only the waits whose condition it satisfies.
pub const Key = enum(u64) {
    receive = 0,
    space = 1,
};

/// One queued message. The runtime does not record a sender. A caller that
/// wants a reply puts the address to reply to in the value that it sends.
pub const Message = struct {
    value: Value,
};

/// The maximum number of queued messages. A sender parks when the queue is
/// full, so this constant bounds the number of values that a mailbox holds for
/// a receiver that has not yet asked for them.
pub const capacity: usize = 16;

pub const EnqueueResult = enum { accepted, full, closed };

pub const Mailbox = struct {
    allocator: std.mem.Allocator,
    identity: u64,
    /// The reference count: one reference for the owning task record, one for
    /// each address value, and one for each registered readiness wait or
    /// readiness source.
    refs: std.atomic.Value(usize) = .init(1),
    mutex: std.Io.Mutex = .init,
    waits: external.WaitList(Mailbox) = .{},
    ring: [capacity]Message,
    head: usize = 0,
    length: usize = 0,
    phase: enum { open, closed } = .open,

    pub fn create(allocator: std.mem.Allocator, identity: u64) error{OutOfMemory}!*Mailbox {
        const self = try allocator.create(Mailbox);
        // SAFETY: `length` is zero, so no ring element is read before `enqueue` writes it.
        self.* = .{ .allocator = allocator, .identity = identity, .ring = undefined };
        return self;
    }

    pub fn retain(self: *Mailbox) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// Releases one reference, and destroys the mailbox when the last
    /// reference is released. At that point the mailbox holds no message,
    /// because its task closed and emptied it before the task record released
    /// its reference. An address may keep the empty mailbox alive after that.
    pub fn release(self: *Mailbox) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        std.debug.assert(self.length == 0);
        self.allocator.destroy(self);
    }

    /// Closes the mailbox. Every queued value is released, and every waiting
    /// receiver and sender is woken and then finds the mailbox closed.
    pub fn close(self: *Mailbox, releases: *heap.ReleaseDomain) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        if (self.phase == .closed) return;
        self.phase = .closed;
        while (self.length > 0) {
            const message = self.ring[self.head];
            self.head = (self.head + 1) % capacity;
            self.length -= 1;
            releases.releaseValue(message.value);
        }
        self.waits.notifyLocked(self);
    }

    /// Creates an address value that holds one reference to this mailbox.
    pub fn createAddress(self: *Mailbox, allocator: std.mem.Allocator) error{OutOfMemory}!Value {
        self.retain();
        errdefer self.release();
        return heap.createAddress(Mailbox, allocator, self.identity, self);
    }

    pub fn releaseAddress(self: *Mailbox) void {
        self.release();
    }

    /// Returns the mailbox that an address value refers to.
    pub fn fromAddress(address: Value) *Mailbox {
        return @ptrCast(@alignCast(heap.addressTarget(address.address)));
    }

    /// Queues a message that the caller owns. The mailbox takes ownership of the
    /// message only when the result is `accepted`. When the mailbox is full or
    /// closed, the caller still owns the message.
    pub fn enqueue(self: *Mailbox, message: Message) EnqueueResult {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        if (self.phase == .closed) return .closed;
        if (self.length == capacity) return .full;
        self.ring[(self.head + self.length) % capacity] = message;
        self.length += 1;
        self.waits.notifyLocked(self);
        return .accepted;
    }

    /// Removes and returns the oldest message, or null if the mailbox is empty.
    /// It wakes a sender that is parked waiting for space.
    pub fn dequeue(self: *Mailbox) ?Message {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        if (self.length == 0) return null;
        const message = self.ring[self.head];
        self.head = (self.head + 1) % capacity;
        self.length -= 1;
        self.waits.notifyLocked(self);
        return message;
    }

    pub fn readinessSource(self: *Mailbox, key: Key) external.ReadinessSource {
        return external.readinessSource(Mailbox, self, @backingInt(key));
    }

    // The functions below are the interface that `external.WaitList` requires
    // of a readiness object.

    pub fn retainReadiness(self: *Mailbox) void {
        self.retain();
    }

    pub fn releaseReadiness(self: *Mailbox) void {
        self.release();
    }

    pub fn registerReadiness(self: *Mailbox, key: u64, target: external.WakeTarget) external.RegisterError!external.RegisterResult {
        return external.WaitList(Mailbox).register(self, key, target);
    }

    pub fn readyLocked(self: *Mailbox, key: u64) bool {
        if (self.phase == .closed) return true;
        return switch (@as(Key, @fromBackingInt(@intCast(key)))) {
            .receive => self.length > 0,
            .space => self.length < capacity,
        };
    }

    pub fn wakeReasonLocked(_: *Mailbox, _: u64) external.Wake {
        return .ready;
    }
};

/// A cursor that rejects a message value if it contains a task handle at any
/// depth. It works in bounded steps against the caller's work budget. It
/// descends only into generic lists and dicts. A flat specialized list can
/// hold only scalars, so the cursor accepts it in one step, whatever its
/// length. Addresses and ports are allowed. A task handle is rejected because
/// it would let the receiver reach the task's stored result, which could
/// create a reference cycle.
pub const HandleCheck = struct {
    pub const owned_disposal: heap.OwnedDisposal = .retire;
    const Frame = union(enum) {
        item: Value,
        sequence: struct { item: Value, next: usize, count: usize },
    };
    frames: poll.ChunkStack(Frame),

    pub fn init(allocator: std.mem.Allocator, root: Value) error{OutOfMemory}!HandleCheck {
        var frames = poll.ChunkStack(Frame).init(allocator);
        errdefer frames.deinit();
        try frames.push(.{ .item = root });
        return .{ .frames = frames };
    }

    pub fn retire(self: *HandleCheck, releases: *heap.ReleaseDomain) void {
        self.frames.retire(releases);
    }

    fn visit(self: *HandleCheck, item: Value) error{ Handle, OutOfMemory }!void {
        switch (item) {
            .task => return error.Handle,
            .int, .float, .char, .symbol, .port, .address => {},
            .list => |header| {
                if (header.kind() != .generic_spine) return;
                const count: usize = @intCast(header.length());
                if (count != 0) try self.frames.push(.{ .sequence = .{ .item = item, .next = 0, .count = count } });
            },
            .dict => |header| {
                const count: usize = @as(usize, @intCast(header.length())) * 2;
                if (count != 0) try self.frames.push(.{ .sequence = .{ .item = item, .next = 0, .count = count } });
            },
        }
    }

    pub fn advance(self: *HandleCheck, budget: *poll.WorkBudget) error{ Handle, OutOfMemory }!poll.Progress(void) {
        while (budget.spend()) {
            const frame = self.frames.pop() orelse return .complete;
            switch (frame) {
                .item => |item| try self.visit(item),
                .sequence => |sequence| {
                    const item = if (sequence.item == .list)
                        list.atUnchecked(sequence.item, sequence.next)
                    else if (sequence.next % 2 == 0)
                        dict.keyAt(sequence.item.dict, sequence.next / 2)
                    else
                        dict.valueAt(sequence.item.dict, sequence.next / 2);
                    if (sequence.next + 1 < sequence.count) try self.frames.push(.{ .sequence = .{
                        .item = sequence.item,
                        .next = sequence.next + 1,
                        .count = sequence.count,
                    } });
                    try self.visit(item);
                },
            }
        }
        return .pending;
    }
};
