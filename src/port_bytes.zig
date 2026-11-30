//! A bounded byte transport that every port endpoint adapter uses.
const std = @import("std");
const heap = @import("heap.zig");
const external = @import("external.zig");
const controllers = @import("port_controller.zig");
const Ring = @import("byte_ring.zig").Ring;
const ErrorKind = @import("machine.zig").ErrorKind;
const max_chunk = 64 * 1024;

pub const Failure = @import("port_failure.zig").Failure(ErrorKind);
pub const Read = union(enum) { pending, eof, data: usize, failed: Failure };
pub const Write = union(enum) { pending, written: usize, failed: Failure };
pub const ControllerRead = union(enum) { eof, data: usize, cancelled, failed: Failure };
pub const ControllerWrite = union(enum) { complete, cancelled, out_of_memory, failed: Failure };
const Writers = controllers.Lane(State, .writer, .{ .retain = State.retainReadiness, .release = State.releaseReadiness, .write = State.writeLocked, .notify = State.notifyLocked, .source = State.source });
pub const WritePermit = Writers.Writer;

/// The phase of a byte stream. The phase moves only forward, from open to
/// finishing and then to end of file or failure; it may skip finishing. Once
/// the stream reaches end of file or failure, a later resource failure or
/// cleanup cannot change that result. The transport holds the lock and decides when the writers it has
/// accepted have finished. Every adapter uses these same transitions.
pub fn StreamPhase(comptime Fault: type) type {
    return union(enum) {
        open,
        finishing,
        eof,
        failed: Fault,

        pub fn terminal(self: @This()) bool {
            return switch (self) {
                .open, .finishing => false,
                .eof, .failed => true,
            };
        }
        pub fn finish(self: *@This()) void {
            if (self.* == .open) self.* = .finishing;
        }
        pub fn complete(self: *@This()) void {
            if (!self.terminal()) self.* = .eof;
        }
        pub fn fail(self: *@This(), failure: Fault) void {
            if (!self.terminal()) self.* = .{ .failed = failure };
        }
    };
}

const State = struct {
    host: *const heap.HostCleanup,
    allocator: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    waits: external.WaitList(State) = .{},
    ring: Ring,
    writers: Writers,
    reader: bool = false,
    epoch: u64 = 0,
    phase: StreamPhase(Failure) = .open,

    fn capabilities(self: *State) Pair {
        return .{ .pipe = @ptrCast(self), .controller = @ptrCast(self) };
    }

    pub fn retainReadiness(self: *State) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    pub fn releaseReadiness(self: *State) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.host.allocator();
        allocator.free(self.ring.bytes);
        allocator.destroy(self);
    }
    fn writeLocked(self: *State, turn: bool, bytes: []const u8) Write {
        switch (self.phase) {
            .failed => |failure| return .{ .failed = failure },
            .eof => return .{ .failed = Failure.init(.io, "port input is finished") },
            .open, .finishing => {},
        }
        if (!turn or self.ring.free() == 0) return .pending;
        const count = @min(bytes.len, self.ring.free(), max_chunk);
        self.ring.push(bytes[0..count]);
        self.notifyLocked();
        return .{ .written = count };
    }
    fn notifyLocked(self: *State) void {
        self.epoch +%= 1;
        if (self.phase == .finishing and self.writers.empty()) self.phase.complete();
        self.changed.broadcast(std.Io.Threaded.global_single_threaded.io());
        self.waits.notifyLocked(self);
    }
    fn source(self: *State, key: u64) external.ReadinessSource {
        return external.readinessSource(State, self, key);
    }
    pub fn registerReadiness(self: *State, key: u64, target: external.WakeTarget) external.RegisterError!external.RegisterResult {
        return external.WaitList(State).register(self, key, target);
    }
    pub fn readyLocked(self: *State, key: u64) bool {
        if (key == 0) return self.ring.len != 0 or self.phase == .eof or self.phase == .failed;
        const writer: *const WritePermit = @ptrFromInt(key);
        return self.phase == .eof or self.phase == .failed or !writer.linked() or (writer.active() and self.ring.free() != 0);
    }
    pub fn wakeReasonLocked(_: *State, _: u64) external.Wake {
        return .ready;
    }
};

/// The transport that fibers use. After `finish`, the pipe refuses new
/// writers, but the writers that it already accepted keep their places in the
/// FIFO queue. A reader receives all buffered output before it receives a
/// failure.
pub const Pipe = opaque {
    fn state(self: *Pipe) *State {
        return @ptrCast(@alignCast(self));
    }
    pub fn release(self: *Pipe) void {
        self.state().releaseReadiness();
    }
    pub fn readCapacity(self: *Pipe) usize {
        return @min(self.state().ring.bytes.len, max_chunk);
    }
    pub fn beginRead(self: *Pipe) error{ConcurrentRead}!void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (owned.reader) return error.ConcurrentRead;
        owned.reader = true;
    }
    pub fn endRead(self: *Pipe) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        owned.reader = false;
        std.Io.Threaded.mutexUnlock(&owned.mutex);
    }
    pub fn read(self: *Pipe, bytes: []u8) Read {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (owned.ring.len != 0) {
            const count = owned.ring.pop(bytes[0..@min(bytes.len, max_chunk)]);
            owned.notifyLocked();
            return .{ .data = count };
        }
        return switch (owned.phase) {
            .open, .finishing => .pending,
            .eof => .eof,
            .failed => |failure| .{ .failed = failure },
        };
    }
    pub fn readSource(self: *Pipe) external.ReadinessSource {
        return self.state().source(0);
    }
    pub fn beginWrite(self: *Pipe) error{ OutOfMemory, Finished }!*WritePermit {
        const owned = self.state();
        const prepared = try owned.writers.prepare(owned.host.allocator());
        errdefer prepared.discard();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (owned.phase != .open) return error.Finished;
        return prepared.admitWriter(owned, std.math.maxInt(usize)).?;
    }
    pub fn finish(self: *Pipe) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        owned.phase.finish();
        owned.notifyLocked();
    }
    /// Stops every producer, including an admitted write that is blocked, and
    /// keeps the bytes already accepted for readers. If the stream has already
    /// failed, it stays failed.
    pub fn stopProduction(self: *Pipe) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        owned.phase.complete();
        owned.notifyLocked();
    }
    pub fn fail(self: *Pipe, failure: Failure, discard: bool) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (discard) owned.ring.discard();
        owned.phase.fail(failure);
        owned.notifyLocked();
    }
    pub fn interrupt(self: *Pipe) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        owned.notifyLocked();
        std.Io.Threaded.mutexUnlock(&owned.mutex);
    }
};

/// The blocking interface to a pipe, which a controller thread uses. A host
/// owner receives it only when it constructs the pipe. A controller holds it
/// without a reference, so it must not outlive the pipe reference that owns
/// the state.
pub const Controller = opaque {
    fn state(self: *Controller) *State {
        return @ptrCast(@alignCast(self));
    }
    pub fn readChunk(self: *Controller, bytes: []u8, cancelled: *const std.atomic.Value(bool)) ControllerRead {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        while (!cancelled.load(.acquire) and owned.ring.len == 0 and (owned.phase == .open or owned.phase == .finishing))
            owned.changed.waitUncancelable(std.Io.Threaded.global_single_threaded.io(), &owned.mutex);
        if (cancelled.load(.acquire)) return .cancelled;
        if (owned.ring.len == 0) return switch (owned.phase) {
            .failed => |failure| .{ .failed = failure },
            .eof => .eof,
            .open, .finishing => unreachable,
        };
        const count = owned.ring.pop(bytes[0..@min(bytes.len, max_chunk)]);
        owned.notifyLocked();
        return .{ .data = count };
    }
    /// Writes all of `bytes` under one admission to the writers' FIFO queue,
    /// and blocks until it finishes. On success, the pipe has accepted every
    /// byte. On cancellation or failure, the pipe may have accepted a prefix,
    /// and the caller is not expected to retry. The caller's pipe reference
    /// keeps the pipe alive during this call.
    pub fn writeAll(self: *Controller, bytes: []const u8, cancelled: *const std.atomic.Value(bool)) ControllerWrite {
        const owned = self.state();
        const permit = owned.capabilities().pipe.beginWrite() catch |err| return switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.Finished => .{ .failed = Failure.init(.io, "port output is finished") },
        };
        // Finishing the permit wakes the next writer, whether this write
        // succeeded or was interrupted.
        defer permit.finish();
        var offset: usize = 0;
        while (offset < bytes.len) {
            std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
            const epoch = owned.epoch;
            std.Io.Threaded.mutexUnlock(&owned.mutex);
            if (cancelled.load(.acquire)) return .cancelled;
            switch (permit.write(bytes[offset..])) {
                .written => |count| offset += count,
                .failed => |failure| return .{ .failed = failure },
                .pending => {
                    std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
                    while (epoch == owned.epoch and !cancelled.load(.acquire))
                        owned.changed.waitUncancelable(std.Io.Threaded.global_single_threaded.io(), &owned.mutex);
                    std.Io.Threaded.mutexUnlock(&owned.mutex);
                },
            }
        }
        return .complete;
    }
};

pub const Pair = struct { pipe: *Pipe, controller: *Controller };
pub fn create(host: *const heap.HostCleanup, capacity: usize) error{ OutOfMemory, InvalidCapacity }!Pair {
    if (capacity == 0) return error.InvalidCapacity;
    const owned = try host.allocator().create(State);
    errdefer host.allocator().destroy(owned);
    const bytes = try host.allocator().alloc(u8, capacity);
    owned.* = .{ .host = host, .allocator = host.allocator(), .ring = .{ .bytes = bytes }, .writers = Writers.init(&owned.mutex) };
    return owned.capabilities();
}

test "byte producer stop interrupts admitted writes and preserves accepted bytes" {
    var owner = heap.HostOwner.init(std.testing.allocator);
    defer owner.cleanup().drain();
    const pair = try create(owner.cleanup(), 2);
    defer pair.pipe.release();
    const writer = try pair.pipe.beginWrite();
    defer writer.finish();
    try std.testing.expectEqual(Write{ .written = 2 }, writer.write(&.{ 1, 2 }));
    try std.testing.expectEqual(Write.pending, writer.write(&.{3}));
    pair.pipe.stopProduction();
    try std.testing.expect(writer.write(&.{3}) == .failed);
    var bytes: [2]u8 = undefined;
    try std.testing.expectEqual(Read{ .data = 2 }, pair.pipe.read(&bytes));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, &bytes);
    try std.testing.expectEqual(Read.eof, pair.pipe.read(&bytes));
    try std.testing.expectError(error.Finished, pair.pipe.beginWrite());
    pair.pipe.fail(Failure.init(.io, "late failure"), false);
    try std.testing.expectEqual(Read.eof, pair.pipe.read(&bytes));
}
