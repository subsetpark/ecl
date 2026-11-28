//! The standard streams, presented as port endpoints. A Session owns one input
//! device and two output devices for its whole life. `stream.in`,
//! `stream.out`, and `stream.err` return the same three endpoint values every
//! time. As a result, the console is a byte stream like any other, and
//! `stream.read` and `stream.write` do not need to know anything about it.
//!
//! The devices are not resources: no task scope owns them, nothing closes
//! them, and `@give` never moves them. However, they follow the same contract
//! as a resource's endpoints:
//!
//! - A read is one host read, and it returns what is available.
//! - After a stream reaches its end, every read returns `[]`.
//! - Only one reader may be pending at a time.
//! - Writers are served in FIFO order of their tickets, so each call's bytes
//!   stay contiguous however the scheduler interleaves the writers' chunks.
//!
//! Below the FIFO turns, the console serializes each whole write, and the
//! text words write at that same level. Therefore a text write can appear
//! between the chunks of a concurrent byte write, but never inside one chunk.
const std = @import("std");
const heap = @import("heap.zig");
const external = @import("external.zig");
const bytes = @import("port_bytes.zig");
const endpoints = @import("port_endpoint.zig");
const console_api = @import("console.zig");
const Value = @import("value.zig").Value;

pub const Availability = enum { data, program_source };

pub const Device = enum { input, output, diagnostics };

/// The three devices and their endpoint values. Each value is created on
/// first use, under the mutex. The Session releases the values once, after
/// every fiber has stopped.
pub const Devices = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    input: Input,
    output: Output,
    diagnostics: Output,
    values: [3]?Value = .{ null, null, null },

    pub fn init(
        allocator: std.mem.Allocator,
        host_io: std.Io,
        availability: Availability,
        console: *console_api.Console,
    ) Devices {
        return .{
            .allocator = allocator,
            .input = .{ .memory = allocator, .host_io = host_io, .availability = availability },
            .output = .{ .memory = allocator, .console = console, .stream = .output },
            .diagnostics = .{ .memory = allocator, .console = console, .stream = .diagnostics },
        };
    }

    /// Releases the endpoint values. No borrowed use of them may still be
    /// reachable. This holds because the Session calls this function after its
    /// scheduler has stopped and its operand stack has been released.
    pub fn deinit(self: *Devices, releases: *heap.ReleaseDomain) void {
        for (&self.values) |*entry| if (entry.*) |item| {
            releases.releaseValue(item);
            entry.* = null;
        };
    }

    pub const ValueError = error{ OutOfMemory, ProgramSource };

    /// Returns the endpoint value of `device`, without a new reference. Every
    /// call returns the same value.
    pub fn value(self: *Devices, device: Device) ValueError!Value {
        if (device == .input and self.input.availability == .program_source) return error.ProgramSource;
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        const entry = &self.values[@backingInt(device)];
        if (entry.* == null) entry.* = switch (device) {
            .input => try endpoints.Endpoint.create(Input, .reader, 0, &self.input),
            .output => try endpoints.Endpoint.create(Output, .writer, 1, &self.output),
            .diagnostics => try endpoints.Endpoint.create(Output, .writer, 2, &self.diagnostics),
        };
        return entry.*.?;
    }
};

/// Standard input. A read is a host read on the calling worker thread. The
/// stream is a pipe or a file, never a socket, so a reader never parks, and
/// the readiness source below is never registered.
pub const Input = struct {
    memory: std.mem.Allocator,
    host_io: std.Io,
    availability: Availability,
    busy: std.atomic.Value(bool) = .init(false),
    eof: std.atomic.Value(bool) = .init(false),

    const capacity: usize = 1024 * 1024;

    pub fn allocator(self: *Input) std.mem.Allocator {
        return self.memory;
    }
    pub fn releasePort(_: *Input) void {}

    pub fn beginRead(self: *Input) error{Busy}!void {
        if (self.busy.swap(true, .acq_rel)) return error.Busy;
    }
    pub fn endRead(self: *Input) void {
        self.busy.store(false, .release);
    }
    pub fn readCapacity(_: *Input) usize {
        return capacity;
    }
    pub fn read(self: *Input, destination: []u8) bytes.Read {
        if (self.eof.load(.acquire)) return .eof;
        const count = std.Io.File.stdin().readStreaming(self.host_io, &.{destination}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return .{ .failed = bytes.Failure.init(.io, @errorName(err)) },
        };
        if (count == 0) {
            self.eof.store(true, .release);
            return .eof;
        }
        return .{ .data = count };
    }
    pub fn readSource(self: *Input) external.ReadinessSource {
        return external.readinessSource(Input, self, 0);
    }
    pub fn retainReadiness(_: *Input) void {}
    pub fn releaseReadiness(_: *Input) void {}
    pub fn registerReadiness(_: *Input, _: u64, _: external.WakeTarget) external.RegisterError!external.RegisterResult {
        return .{ .ready = .ready };
    }
};

/// Standard output or standard error. Each permit holds one ticket, and
/// tickets are served in the order they were issued. A write through a permit
/// whose ticket is not at the head returns `pending`, and the permit's waiter
/// is woken when its ticket reaches the head.
pub const Output = struct {
    memory: std.mem.Allocator,
    console: *console_api.Console,
    stream: enum { output, diagnostics },
    mutex: std.Io.Mutex = .init,
    next_ticket: u64 = 0,
    head: u64 = 0,
    finished: bool = false,
    waiting: ?*Permit = null,
    /// The permits that were retired before their tickets reached the head.
    /// The device keeps them until the head passes their tickets.
    retired: ?*Permit = null,

    pub fn allocator(self: *Output) std.mem.Allocator {
        return self.memory;
    }
    pub fn releasePort(_: *Output) void {}

    pub fn beginWrite(self: *Output) error{ OutOfMemory, Finished }!*Permit {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        if (self.finished) return error.Finished;
        const permit = try self.memory.create(Permit);
        permit.* = .{ .device = self, .ticket = self.next_ticket };
        self.next_ticket += 1;
        return permit;
    }

    /// Stops issuing new permits. Permits that were already issued can still
    /// complete, as they can for a resource's output.
    pub fn finish(self: *Output) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        self.finished = true;
    }

    pub fn writeBytes(permit: *Permit, source: []const u8) bytes.Write {
        const device = permit.device;
        std.Io.Threaded.mutexLockUncancelable(&device.mutex);
        const at_head = permit.ticket == device.head;
        std.Io.Threaded.mutexUnlock(&device.mutex);
        if (!at_head) return .pending;
        const result = switch (device.stream) {
            .output => device.console.writeOutput(source, false),
            .diagnostics => device.console.writeDiagnostics(source, false),
        };
        result catch return .{ .failed = bytes.Failure.init(.io, "standard stream write failed") };
        return .{ .written = source.len };
    }

    /// Retires `permit`, and returns whether the device took over the
    /// driver's reference to it.
    ///
    /// 1. If the permit's ticket is not at the head, the device adds the
    ///    permit to `retired` and returns true. The device releases the
    ///    reference later, when the head passes the ticket.
    /// 2. Otherwise, the head advances past the permit's ticket, and then past
    ///    every later ticket whose permit was already retired.
    /// 3. Finally, the function wakes the waiter whose ticket is the new head,
    ///    releases the skipped permits, and returns false.
    fn retire(self: *Output, permit: *Permit) bool {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        if (permit.ticket != self.head) {
            permit.retired_next = self.retired;
            self.retired = permit;
            std.Io.Threaded.mutexUnlock(&self.mutex);
            return true;
        }
        var wake: ?external.WakeTarget = null;
        var passed: ?*Permit = null;
        self.head += 1;
        while (self.takeRetired(self.head)) |skipped| {
            self.head += 1;
            skipped.retired_next = passed;
            passed = skipped;
        }
        var cursor = self.waiting;
        while (cursor) |waiter| : (cursor = waiter.next) {
            if (waiter.ticket == self.head) {
                wake = waiter.target;
                waiter.target = null;
                break;
            }
        }
        std.Io.Threaded.mutexUnlock(&self.mutex);
        if (wake) |target| {
            target.wake(.ready);
            target.release();
        }
        while (passed) |skipped| {
            passed = skipped.retired_next;
            skipped.release();
        }
        return false;
    }

    fn takeRetired(self: *Output, ticket: u64) ?*Permit {
        var link = &self.retired;
        while (link.*) |candidate| : (link = &candidate.retired_next) {
            if (candidate.ticket == ticket) {
                link.* = candidate.retired_next;
                candidate.retired_next = null;
                return candidate;
            }
        }
        return null;
    }

    pub const Permit = struct {
        device: *Output,
        ticket: u64,
        /// The reference count: one reference for the write driver and one for
        /// each outstanding readiness source. The permit is freed when the last
        /// reference is released.
        references: u32 = 1,
        target: ?external.WakeTarget = null,
        next: ?*Permit = null,
        retired: bool = false,
        retired_next: ?*Permit = null,

        pub fn source(self: *Permit) external.ReadinessSource {
            return external.readinessSource(Permit, self, self.ticket);
        }
        pub fn finish(self: *Permit) void {
            self.complete();
        }
        pub fn cancel(self: *Permit) void {
            self.complete();
        }
        fn complete(self: *Permit) void {
            const device = self.device;
            std.Io.Threaded.mutexLockUncancelable(&device.mutex);
            self.retired = true;
            std.Io.Threaded.mutexUnlock(&device.mutex);
            if (!device.retire(self)) self.release();
        }

        pub fn retainReadiness(self: *Permit) void {
            const device = self.device;
            std.Io.Threaded.mutexLockUncancelable(&device.mutex);
            defer std.Io.Threaded.mutexUnlock(&device.mutex);
            self.references += 1;
        }
        pub fn releaseReadiness(self: *Permit) void {
            self.release();
        }
        fn release(self: *Permit) void {
            const device = self.device;
            std.Io.Threaded.mutexLockUncancelable(&device.mutex);
            self.references -= 1;
            const last = self.references == 0;
            if (last) unlink(device, self);
            std.Io.Threaded.mutexUnlock(&device.mutex);
            if (last) {
                std.debug.assert(self.target == null);
                device.memory.destroy(self);
            }
        }
        /// Registers `target` to be woken when this permit's ticket reaches the
        /// head. The function reports ready at once when the ticket is already
        /// at the head or the permit is retired. Otherwise, the permit holds a
        /// reference to `target` until the head reaches its ticket or the
        /// registration is cancelled.
        pub fn registerReadiness(self: *Permit, _: u64, target: external.WakeTarget) external.RegisterError!external.RegisterResult {
            const device = self.device;
            std.Io.Threaded.mutexLockUncancelable(&device.mutex);
            defer std.Io.Threaded.mutexUnlock(&device.mutex);
            if (self.ticket == device.head or self.retired) return .{ .ready = .ready };
            std.debug.assert(self.target == null);
            target.retain();
            self.target = target;
            self.next = device.waiting;
            device.waiting = self;
            return .{ .registered = external.readinessRegistration(Permit, self) };
        }
        pub fn cancelReadiness(self: *Permit) void {
            const device = self.device;
            std.Io.Threaded.mutexLockUncancelable(&device.mutex);
            const target = self.target;
            self.target = null;
            unlink(device, self);
            std.Io.Threaded.mutexUnlock(&device.mutex);
            if (target) |retained| retained.release();
        }
        fn unlink(device: *Output, permit: *Permit) void {
            var link = &device.waiting;
            while (link.*) |waiter| : (link = &waiter.next) {
                if (waiter == permit) {
                    link.* = waiter.next;
                    waiter.next = null;
                    return;
                }
            }
        }
    };
};
