//! Code that every port backend uses: transfers of a port between task
//! scopes, resource allocation with a capacity quota, and bounded byte reads
//! and writes. In this file, the type parameter `Record` is a port's state
//! record.
const std = @import("std");
const heap = @import("heap.zig");
const list = @import("list.zig");
const machine = @import("machine.zig");
const storage = @import("kernel_storage.zig");
const Value = @import("value.zig").Value;
const external = @import("external.zig");
const scheduler = @import("scheduler.zig");

fn InitialPublication(comptime Record: type, comptime ownership: fn (*Record) *external.Ownership) type {
    return struct {
        cell: *Record,
        pub fn lock(self: *@This()) void {
            std.Io.Threaded.mutexLockUncancelable(&self.cell.mutex);
        }
        pub fn unlock(self: *@This()) void {
            std.Io.Threaded.mutexUnlock(&self.cell.mutex);
        }
        pub fn validate(self: *@This()) bool {
            return ownership(self.cell).* == .provisional;
        }
        pub fn publish(self: *@This(), tokens: [16]?external.ScopeMembership) void {
            ownership(self.cell).* = .{ .owned = tokens[0].? };
        }
    };
}

/// Adds the port record `cell` to `scope`, and records that ownership in the
/// record, in one atomic step. On failure, the caller still owns the record
/// and must roll back the backend.
pub fn publishScope(comptime Record: type, cell: *Record, scope: *scheduler.TaskScope, comptime ownership: fn (*Record) *external.Ownership) error{ OutOfMemory, ScopeClosing }!void {
    var publication: InitialPublication(Record, ownership) = .{ .cell = cell };
    var members: [16]?external.ScopeMember = @splat(null);
    members[0] = external.scopeMember(Record, cell);
    if (!try scope.scheduler.publishExternalBatch(scope, members, &publication)) return error.ScopeClosing;
}

/// Returns the functions that move a port from one task scope to another. The
/// backend supplies only `live`, which it evaluates under its lock, and
/// `ownership`, which locates the ownership field. This code handles the rest
/// for every kind of port: the lock order, the check that the origin scope
/// owns the port, the attachment to the destination, the second check under
/// the publication locks, and the rollback.
pub fn ScopeTransfer(
    comptime Record: type,
    comptime ownership: fn (*Record) *external.Ownership,
    comptime live: fn (*Record) bool,
) type {
    return struct {
        pub fn prepare(cell: *Record, from: *heap.ScopeIdentity, to: *heap.ScopeIdentity) heap.PortTransferError!void {
            const destination = scheduler.TaskScope.fromIdentity(to);
            std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
            const rejected: ?heap.PortTransferError = if (!live(cell)) error.Closed else switch (ownership(cell).*) {
                .none, .provisional => error.Closed,
                .transferring => error.Busy,
                .owned => |current| if (current.owningScope() == from) null else error.NotOwner,
            };
            std.Io.Threaded.mutexUnlock(&cell.mutex);
            if (rejected) |err| return err;

            // The storage prepared so far grants no authority to cancel the
            // port. The origin must be checked again under both publication
            // locks before the destination is linked, because a stale
            // membership, even briefly, could cancel a resource that has
            // already moved to another owner.
            var publication: Publication = .{ .cell = cell, .origin = from };
            var incoming: [16]?external.ScopeMember = @splat(null);
            incoming[0] = external.scopeMember(Record, cell);
            if (!try destination.scheduler.publishExternalBatch(destination, incoming, &publication)) return error.Closed;
        }

        const Publication = struct {
            cell: *Record,
            origin: *heap.ScopeIdentity,
            pub fn lock(self: *@This()) void {
                std.Io.Threaded.mutexLockUncancelable(&self.cell.mutex);
            }
            pub fn unlock(self: *@This()) void {
                std.Io.Threaded.mutexUnlock(&self.cell.mutex);
            }
            pub fn validate(self: *@This()) bool {
                return live(self.cell) and switch (ownership(self.cell).*) {
                    .owned => |current| current.owningScope() == self.origin,
                    .none, .provisional, .transferring => false,
                };
            }
            pub fn publish(self: *@This(), tokens: [16]?external.ScopeMembership) void {
                ownership(self.cell).beginTransfer(tokens[0].?);
            }
        };

        pub fn commit(cell: *Record) void {
            std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
            var detached = ownership(cell).commitTransfer();
            std.Io.Threaded.mutexUnlock(&cell.mutex);
            detached.detachAll();
        }

        pub fn abort(cell: *Record) void {
            std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
            var detached = ownership(cell).abortTransfer();
            std.Io.Threaded.mutexUnlock(&cell.mutex);
            detached.detachAll();
        }
    };
}

/// Returns the functions that allocate a port record together with one unit
/// of its issuer's capacity quota. The factory owns the storage and the
/// capacity. Backend initialization cannot take the capacity out or copy it,
/// and a rollback returns the capacity together with the allocation.
pub fn Resource(
    comptime Record: type,
    comptime Issuer: type,
    comptime allocatorOf: fn (*Issuer) std.mem.Allocator,
    comptime reserve: anytype,
    comptime release: fn (*Issuer) void,
) type {
    return struct {
        // The capacity is recorded in the allocation, never in a value that
        // can be passed around. As a result, copying a pointer to the record
        // cannot duplicate the obligation to return the capacity.
        const Allocation = struct {
            issuer: *Issuer,
            allocator: std.mem.Allocator,
            capacity: enum { held, returned } = .held,
            cell: Record,
        };
        fn allocation(cell: *Record) *Allocation {
            return @alignCast(@fieldParentPtr("cell", cell));
        }
        pub fn create(issuer: *Issuer, args: anytype, comptime initialize: anytype) (error{OutOfMemory} ||
            @typeInfo(@typeInfo(@TypeOf(reserve)).@"fn".return_type.?).error_union.error_set ||
            @typeInfo(@typeInfo(@TypeOf(initialize)).@"fn".return_type.?).error_union.error_set)!*Record {
            try reserve(issuer);
            errdefer release(issuer);
            const allocator = allocatorOf(issuer);
            const owned = try allocator.create(Allocation);
            errdefer allocator.destroy(owned);
            owned.issuer = issuer;
            owned.allocator = allocator;
            owned.capacity = .held;
            // If initialization fails, it releases the backend resources it
            // created. This function releases the storage and the capacity on
            // every failure path.
            try @call(.auto, initialize, .{ &owned.cell, issuer } ++ args);
            return &owned.cell;
        }
        /// Returns the capacity to the issuer, if it has not already been
        /// returned. Final retirement calls this function while it holds the
        /// resource's lifetime lock. Afterward, the record keeps its allocation
        /// but no longer holds any capacity.
        pub fn retire(cell: *Record) void {
            const owned = allocation(cell);
            switch (owned.capacity) {
                .held => {
                    owned.capacity = .returned;
                    release(owned.issuer);
                },
                .returned => {},
            }
        }
        /// Returns any remaining capacity and frees the allocation. The caller
        /// must have destroyed the backend first.
        pub fn destroy(cell: *Record) void {
            const owned = allocation(cell);
            const allocator = owned.allocator;
            retire(cell);
            allocator.destroy(owned);
        }
    };
}

pub const ReadProgress = union(enum) { pending, eof, data: usize };
pub const WriteProgress = union(enum) { pending, written: usize };

/// Returns a work driver that reads one chunk of bytes from a port. The
/// backend supplies `read`, `readSource`, and `endRead`. The caller hands over
/// its active read and its port value only after the driver has been
/// allocated.
pub fn ReadDriver(comptime Backend: type) type {
    return struct {
        const Self = @This();
        pub const address_stable_driver = {};
        pub const ownership: heap.DriverOwnership = .self_owned;
        allocator: std.mem.Allocator,
        port: Value,
        backend: Backend,
        buffer: []u8,
        state: union(enum) {
            reading,
            materializing: list.ByteListMaterializer,
            complete,
        } = .reading,

        pub fn deinit(self: *Self, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
            switch (self.state) {
                .materializing => |*materializer| materializer.retire(releases),
                .reading, .complete => {},
            }
            self.backend.endRead();
            allocator.free(self.buffer);
            releases.releaseValue(self.port);
        }

        pub fn advance(fiber: *machine.Fiber, self: *Self) machine.MachineError!machine.WorkProgress {
            if (self.state == .reading) {
                const count = switch (try self.backend.read(fiber, self.buffer)) {
                    .pending => {
                        try fiber.park(.{ .external = self.backend.readSource() });
                        return .{ .yielded = .park };
                    },
                    .eof => @as(usize, 0),
                    .data => |count| count,
                };
                self.state = .{ .materializing = .init(self.allocator, self.buffer[0..count]) };
            }
            return switch (try self.state.materializing.advance(fiber.workBudget())) {
                .pending => .stepped,
                .complete => |item| complete: {
                    self.state.materializing.deinit();
                    self.state = .complete;
                    break :complete .{ .output = item };
                },
            };
        }
    };
}

/// Returns a work driver that writes a byte list to a port. The driver first
/// encodes the list, then writes it. In both phases, the phase owns the
/// writer's permit. On completion, the driver finishes the permit and keeps
/// only the encoded buffer, for cleanup. On failure, the driver still owns
/// every resource, and `deinit` releases them.
///
/// `Backend.WritePermit` is an owning value: `write` uses it without taking
/// ownership, and `finish` and `cancel` take ownership of it. Because the
/// permit is a typed value, a backend's tagged union of permits needs no extra
/// allocation to use this common driver.
pub fn WriteDriver(comptime Backend: type) type {
    return struct {
        const Self = @This();
        pub const address_stable_driver = {};
        pub const ownership: heap.DriverOwnership = .self_owned;
        port: Value,
        bytes_value: Value,
        backend: Backend,
        state: union(enum) {
            encoding: struct { encoder: storage.ByteVectorEncoder, permit: Backend.WritePermit },
            writing: struct { bytes: storage.ByteVector, permit: Backend.WritePermit, offset: usize = 0 },
            complete: storage.ByteVector,
        },

        pub fn init(allocator: std.mem.Allocator, port: Value, bytes: Value, backend: Backend, permit: Backend.WritePermit) Self {
            return .{
                .port = port,
                .bytes_value = bytes,
                .backend = backend,
                .state = .{ .encoding = .{ .encoder = .init(allocator, bytes), .permit = permit } },
            };
        }

        pub fn deinit(self: *Self, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
            switch (self.state) {
                .encoding => |*state| {
                    state.permit.cancel();
                    state.encoder.deinit();
                },
                .writing => |*state| {
                    state.permit.cancel();
                    state.bytes.retire(releases, allocator);
                },
                .complete => |*bytes| bytes.retire(releases, allocator),
            }
            releases.releaseValue(self.bytes_value);
            releases.releaseValue(self.port);
        }

        pub fn advance(fiber: *machine.Fiber, self: *Self) machine.MachineError!machine.WorkProgress {
            if (self.state == .encoding) {
                const progress = self.state.encoding.encoder.advance(fiber.workBudget()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidByte => return fiber.fail(.domain, Backend.invalid_byte_message),
                };
                switch (progress) {
                    .pending => return .stepped,
                    .complete => |bytes| {
                        const permit = self.state.encoding.permit;
                        self.state.encoding.encoder.deinit();
                        self.state = .{ .writing = .{ .bytes = bytes, .permit = permit } };
                    },
                }
            }
            const state = &self.state.writing;
            const source = state.bytes.bytes();
            if (state.offset == source.len) {
                state.permit.finish();
                const bytes = state.bytes;
                self.state = .{ .complete = bytes };
                return .completed;
            }
            // Encoding and the write share the work budget of this turn, so
            // the backend is given no more bytes than the remaining budget
            // can pay for.
            const limit = @min(source.len - state.offset, fiber.workBudget().remaining);
            if (limit == 0) return .stepped;
            return switch (try self.backend.write(fiber, state.permit, source[state.offset..][0..limit])) {
                .written => |count| progressed: {
                    state.offset += count;
                    // A write is charged one unit for each byte it moved.
                    _ = fiber.workBudget().take(count);
                    break :progressed .stepped;
                },
                .pending => parked: {
                    try fiber.park(.{ .external = state.permit.source() });
                    break :parked .{ .yielded = .park };
                },
            };
        }
    };
}
