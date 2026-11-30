//! Type-erased capabilities, each with its own distinct type, for the
//! external resources that the scheduler owns.
//!
//! This file holds the only types that the scheduler and a concrete backend
//! share. It deliberately contains no process, file-descriptor, or PID
//! types. As a result, an external resource can expose its readiness and its
//! task scope membership without giving either side access to the other's
//! representation.

const std = @import("std");
const scheduler = @import("scheduler.zig");

/// Returns a list of registered readiness waits, keyed by a `u64`, for one
/// type of readiness object. The type parameter
/// `Readiness` is that readiness object.
///
/// The readiness object supplies a mutex, this wait list, reference counting
/// (`retainReadiness` and `releaseReadiness`), and two functions that the
/// list calls under the mutex: `readyLocked`, which reports whether a key is
/// ready, and `wakeReasonLocked`, which returns the reason to deliver. The
/// backend therefore decides the wake reason.
///
/// A registered wait holds a reference to the readiness object and to its
/// wake target until the wait is cancelled. A wake runs while the wait is
/// still linked and the object's mutex is held, so cancellation cannot release
/// either reference until the wake has returned. Delivering a wake never
/// cancels the registration on the waking thread.
pub fn WaitList(comptime Readiness: type) type {
    return struct {
        const Self = @This();

        const Wait = struct {
            allocator: std.mem.Allocator,
            cell: *Readiness,
            key: u64,
            target: WakeTarget,
            previous: ?*Wait = null,
            next: ?*Wait = null,
            linked: std.atomic.Value(bool) = .init(false),

            pub fn cancelReadiness(self: *Wait) void {
                const cell = self.cell;
                if (self.linked.load(.acquire)) {
                    std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                    if (self.linked.load(.monotonic)) cell.waits.unlinkLocked(self);
                    std.Io.Threaded.mutexUnlock(&cell.mutex);
                }
                self.target.release();
                cell.releaseReadiness();
                self.allocator.destroy(self);
            }
        };

        first: ?*Wait = null,
        last: ?*Wait = null,

        /// A wait that is not yet registered. It holds a reference to the
        /// readiness object and to the wake target. Both `register` and
        /// `discard` consume it on every path, and neither allocates.
        pub const Prepared = opaque {
            fn state(self: *Prepared) *Wait {
                return @ptrCast(@alignCast(self));
            }
            pub fn discard(self: *Prepared) void {
                self.state().cancelReadiness();
            }
            pub fn register(self: *Prepared) RegisterResult {
                const wait = self.state();
                const cell = wait.cell;
                std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
                if (cell.readyLocked(wait.key)) {
                    const reason = cell.wakeReasonLocked(wait.key);
                    std.Io.Threaded.mutexUnlock(&cell.mutex);
                    self.discard();
                    return .{ .ready = reason };
                }
                cell.waits.linkLocked(wait);
                std.Io.Threaded.mutexUnlock(&cell.mutex);
                return .{ .registered = readinessRegistration(Wait, wait) };
            }
        };

        pub fn register(
            cell: *Readiness,
            key: u64,
            target: WakeTarget,
        ) RegisterError!RegisterResult {
            return (try prepare(cell, key, target)).register();
        }

        /// Allocates a wait for `key` and takes references to `cell` and
        /// `target`. A caller reserves the wait before it publishes work that
        /// will need the wait. On failure, nothing is published and the caller
        /// keeps both of its inputs.
        pub fn prepare(cell: *Readiness, key: u64, target: WakeTarget) RegisterError!*Prepared {
            const wait = try cell.allocator.create(Wait);
            wait.* = .{
                .allocator = cell.allocator,
                .cell = cell,
                .key = key,
                .target = target,
            };
            target.retain();
            cell.retainReadiness();
            return @ptrCast(wait);
        }

        fn linkLocked(self: *Self, wait: *Wait) void {
            std.debug.assert(!wait.linked.load(.monotonic));
            if (self.last) |last| {
                last.next = wait;
                wait.previous = last;
            } else self.first = wait;
            self.last = wait;
            wait.linked.store(true, .release);
        }

        fn unlinkLocked(self: *Self, wait: *Wait) void {
            std.debug.assert(wait.linked.load(.monotonic));
            if (wait.previous) |previous| previous.next = wait.next else self.first = wait.next;
            if (wait.next) |next| next.previous = wait.previous else self.last = wait.previous;
            wait.previous = null;
            wait.next = null;
            wait.linked.store(false, .release);
        }

        /// Wakes and unlinks every wait whose key is now ready. The caller must
        /// hold the readiness object's mutex.
        ///
        /// 1. What this protects: the wait and its wake target, which a
        ///    concurrent `cancelReadiness` may destroy.
        /// 2. Who acts: this function runs under the mutex, and
        ///    `cancelReadiness` takes the mutex whenever it finds the wait
        ///    linked.
        /// 3. Why it is safe:
        ///    1. This function calls `wake` while the wait is still linked.
        ///    2. A concurrent `cancelReadiness` loads `linked`, finds it true,
        ///       and must take the mutex before it destroys the wait.
        ///    3. Therefore the target cannot be freed during the `wake` call.
        ///
        /// Delivering a wake never cancels the registration on the waking
        /// thread, so holding the mutex across the wake cannot deadlock.
        pub fn notifyLocked(self: *Self, cell: *Readiness) void {
            var wait = self.first;
            while (wait) |candidate| {
                const next = candidate.next;
                if (cell.readyLocked(candidate.key)) {
                    candidate.target.wake(cell.wakeReasonLocked(candidate.key));
                    self.unlinkLocked(candidate);
                }
                wait = next;
            }
        }
    };
}

/// Opaque access to the named filesystem roots. The directory handles, the
/// limits, and the accounting of operations stay private to
/// `filesystem_port.zig`.
pub const FilesystemAccess = opaque {};

pub const Wake = enum {
    ready,
    io,
};

pub const RegisterError = error{OutOfMemory};

/// A callback target, at a stable address, that `ReadinessSource.register`
/// borrows. A source that stores the target must take a reference to it
/// before `register` returns, and may release that reference only after
/// cancellation has made every future `wake` impossible.
pub const WakeTarget = struct {
    context: *anyopaque,
    retain_fn: *const fn (*anyopaque) void,
    release_fn: *const fn (*anyopaque) void,
    wake_fn: *const fn (*anyopaque, Wake) void,

    pub fn retain(self: WakeTarget) void {
        self.retain_fn(self.context);
    }

    pub fn release(self: WakeTarget) void {
        self.release_fn(self.context);
    }

    pub fn wake(self: WakeTarget, reason: Wake) void {
        self.wake_fn(self.context, reason);
    }
};

fn WakeTargetAdapters(comptime Payload: type) type {
    return struct {
        fn retain(raw: *anyopaque) void {
            Payload.retainExternalWake(@ptrCast(@alignCast(raw)));
        }

        fn release(raw: *anyopaque) void {
            Payload.releaseExternalWake(@ptrCast(@alignCast(raw)));
        }

        fn wake(raw: *anyopaque, reason: Wake) void {
            Payload.wakeExternal(@ptrCast(@alignCast(raw)), reason);
        }
    };
}

pub fn wakeTarget(comptime Payload: type, payload: *Payload) WakeTarget {
    const adapters = WakeTargetAdapters(Payload);
    return .{
        .context = @ptrCast(payload),
        .retain_fn = adapters.retain,
        .release_fn = adapters.release,
        .wake_fn = adapters.wake,
    };
}

/// The authority to cancel one registered external wait. `cancel` consumes
/// it; a second call does nothing.
pub const ReadinessRegistration = struct {
    context: ?*anyopaque,
    cancel_fn: *const fn (*anyopaque) void,

    pub fn cancel(self: *ReadinessRegistration) void {
        const context = self.context orelse return;
        self.context = null;
        self.cancel_fn(context);
    }
};

fn ReadinessRegistrationAdapters(comptime Payload: type) type {
    return struct {
        fn cancel(raw: *anyopaque) void {
            Payload.cancelReadiness(@ptrCast(@alignCast(raw)));
        }
    };
}

pub fn readinessRegistration(
    comptime Payload: type,
    payload: *Payload,
) ReadinessRegistration {
    return .{
        .context = @ptrCast(payload),
        .cancel_fn = ReadinessRegistrationAdapters(Payload).cancel,
    };
}

pub const RegisterResult = union(enum) {
    ready: Wake,
    registered: ReadinessRegistration,
};

/// A single-use description of one external readiness condition, which holds
/// a reference to its backend. The source owns that reference until `deinit`.
/// Registering does not transfer the reference. Instead, a successful
/// registration takes its own reference, which it holds until it is
/// cancelled.
pub const ReadinessSource = struct {
    context: ?*anyopaque,
    key: u64,
    register_fn: *const fn (*anyopaque, u64, WakeTarget) RegisterError!RegisterResult,
    release_fn: *const fn (*anyopaque) void,

    pub fn register(
        self: *const ReadinessSource,
        target: WakeTarget,
    ) RegisterError!RegisterResult {
        return self.register_fn(self.context.?, self.key, target);
    }

    pub fn deinit(self: *ReadinessSource) void {
        const context = self.context orelse return;
        self.context = null;
        self.release_fn(context);
    }
};

fn ReadinessSourceAdapters(comptime Payload: type) type {
    return struct {
        fn register(
            raw: *anyopaque,
            key: u64,
            target: WakeTarget,
        ) RegisterError!RegisterResult {
            return Payload.registerReadiness(@ptrCast(@alignCast(raw)), key, target);
        }

        fn release(raw: *anyopaque) void {
            Payload.releaseReadiness(@ptrCast(@alignCast(raw)));
        }
    };
}

/// Takes a reference to `payload` and returns a source for `key`. The caller
/// must call `deinit` on the source exactly once, whether registration
/// succeeds, loses a race, or is abandoned.
pub fn readinessSource(comptime Payload: type, payload: *Payload, key: u64) ReadinessSource {
    Payload.retainReadiness(payload);
    const adapters = ReadinessSourceAdapters(Payload);
    return .{
        .context = @ptrCast(payload),
        .key = key,
        .register_fn = adapters.register,
        .release_fn = adapters.release,
    };
}

pub const ScopeIdentity = @import("heap.zig").ScopeIdentity;

/// One reference, owned by the scheduler, to an external resource that is
/// attached to a task scope. Cancelling more than once has the same effect as
/// cancelling once. `deinit` releases the reference.
pub const ScopeMember = struct {
    context: ?*anyopaque,
    retain_fn: *const fn (*anyopaque) void,
    release_fn: *const fn (*anyopaque) void,
    cancel_fn: *const fn (*anyopaque, *ScopeIdentity) void,

    pub fn retain(self: *const ScopeMember) void {
        self.retain_fn(self.context.?);
    }

    pub fn cancel(self: *const ScopeMember, scope: *ScopeIdentity) void {
        self.cancel_fn(self.context.?, scope);
    }

    pub fn deinit(self: *ScopeMember) void {
        const context = self.context orelse return;
        self.context = null;
        self.release_fn(context);
    }

    pub fn take(self: *ScopeMember) ScopeMember {
        const result = self.*;
        self.context = null;
        return result;
    }
};

fn ScopeMemberAdapters(comptime Payload: type) type {
    return struct {
        fn retain(raw: *anyopaque) void {
            Payload.retainExternalMember(@ptrCast(@alignCast(raw)));
        }

        fn release(raw: *anyopaque) void {
            Payload.releaseExternalMember(@ptrCast(@alignCast(raw)));
        }

        fn cancel(raw: *anyopaque, scope: *ScopeIdentity) void {
            Payload.cancelExternalMember(@ptrCast(@alignCast(raw)), scope);
        }
    };
}

/// Takes a reference to `payload` and returns a member that owns that
/// reference on every path.
pub fn scopeMember(comptime Payload: type, payload: *Payload) ScopeMember {
    Payload.retainExternalMember(payload);
    const adapters = ScopeMemberAdapters(Payload);
    return .{
        .context = @ptrCast(payload),
        .retain_fn = adapters.retain,
        .release_fn = adapters.release,
        .cancel_fn = adapters.cancel,
    };
}

/// The authority to detach an external member from its task scope. The
/// scheduler returns it only after it has linked the member. The backend
/// stores this token, and calls `detach` after its final cleanup is complete.
pub const ScopeMembership = struct {
    node: ?*scheduler.ExternalNode,

    pub fn detach(self: *ScopeMembership) void {
        const node = self.node orelse return;
        self.node = null;
        node.detachExternalMembership();
    }

    /// Returns the task scope that this membership is linked into, or null
    /// after it is detached. A backend that transfers a resource to another
    /// task scope compares this scope with the scope that the caller claims
    /// owns the resource, so a caller cannot give away a resource that another
    /// task scope holds.
    pub fn owningScope(self: *const ScopeMembership) ?*ScopeIdentity {
        const node = self.node orelse return null;
        return node.scopeIdentity();
    }
    pub fn authorizesCancellation(self: ScopeMembership, scope: *ScopeIdentity) bool {
        return self.owningScope() == scope;
    }
};

/// Which task scope owns one external resource. A live resource is a member
/// of exactly one task scope, and a closed resource is a member of none. The
/// only exception is `transferring`, which is the period inside a `@give`
/// when the destination is already attached and the origin is not yet
/// detached. States such as "closed, with a move pending" or "live, with no
/// owner" cannot be represented.
pub const Ownership = union(enum) {
    /// The initial attachment has not yet happened. `release` records a
    /// cancellation by moving to `none`, so a membership that arrives late
    /// cannot restore ownership.
    provisional,
    none,
    owned: ScopeMembership,
    transferring: struct { origin: ScopeMembership, destination: ScopeMembership },

    /// Whether `scope` may cancel the resource. The caller must hold the
    /// resource's lifetime lock. A cancellation cursor may still hold a
    /// reference to a detached origin node, but that node no longer
    /// authorizes cancellation after ownership has moved to another task
    /// scope.
    pub fn authorizesCancellation(self: Ownership, scope: *ScopeIdentity) bool {
        return switch (self) {
            .provisional, .none => false,
            .owned => |member| member.authorizesCancellation(scope),
            .transferring => |both| both.origin.authorizesCancellation(scope) or both.destination.authorizesCancellation(scope),
        };
    }

    /// The memberships that a caller must detach after it releases its lock.
    pub const Detached = struct {
        first: ?ScopeMembership = null,
        second: ?ScopeMembership = null,

        pub fn detachAll(self: *Detached) void {
            if (self.first) |token| {
                var owned = token;
                owned.detach();
                self.first = null;
            }
            if (self.second) |token| {
                var owned = token;
                owned.detach();
                self.second = null;
            }
        }
    };

    /// Records the initial membership. The caller must hold the resource lock.
    /// When a release happened before the attachment, the function returns
    /// the membership so that the caller detaches it outside the lock.
    pub fn publish(self: *Ownership, membership: ScopeMembership) Detached {
        switch (self.*) {
            .provisional => {
                self.* = .{ .owned = membership };
                return .{};
            },
            .none => return .{ .first = membership },
            .owned, .transferring => @panic("external resource already published"),
        }
    }

    /// Returns the task scope that owns the resource now, or null when none
    /// does. During a transfer, this is still the origin, because the move has
    /// not yet taken effect.
    pub fn owningScope(self: Ownership) ?*ScopeIdentity {
        return switch (self) {
            .none, .provisional => null,
            .owned => |current| current.owningScope(),
            .transferring => |both| both.origin.owningScope(),
        };
    }

    pub fn live(self: Ownership) bool {
        return switch (self) {
            .owned, .transferring => true,
            .none, .provisional => false,
        };
    }

    /// Gives up every membership and returns them for detachment. A resource
    /// that closes during a transfer also detaches the destination, because
    /// that membership never took effect.
    pub fn release(self: *Ownership) Detached {
        defer self.* = .none;
        return switch (self.*) {
            .none, .provisional => .{},
            .owned => |current| .{ .first = current },
            .transferring => |both| .{ .first = both.origin, .second = both.destination },
        };
    }

    /// Attaches a prepared destination. Only an owned resource may begin a
    /// transfer.
    pub fn beginTransfer(self: *Ownership, destination: ScopeMembership) void {
        // Read the origin before assigning, because the assignment writes into
        // `self` in place, and the tag would change while a payload expression
        // still referred to the old field.
        const origin = self.owned;
        self.* = .{ .transferring = .{ .origin = origin, .destination = destination } };
    }

    /// Makes the destination the owner, and returns the origin's membership
    /// for the caller to detach. Any state other than a transfer is unchanged.
    pub fn commitTransfer(self: *Ownership) Detached {
        switch (self.*) {
            .transferring => |both| {
                self.* = .{ .owned = both.destination };
                return .{ .first = both.origin };
            },
            else => return .{},
        }
    }

    /// Keeps the origin as the owner, and returns the destination's membership
    /// for the caller to detach.
    pub fn abortTransfer(self: *Ownership) Detached {
        switch (self.*) {
            .transferring => |both| {
                self.* = .{ .owned = both.origin };
                return .{ .first = both.destination };
            },
            else => return .{},
        }
    }
};

comptime {
    if (@sizeOf(ReadinessSource) > 4 * @sizeOf(usize))
        @compileError("external readiness source exceeds its fixed capability budget");
    if (@sizeOf(ScopeMember) > 4 * @sizeOf(usize))
        @compileError("external scope member exceeds its fixed capability budget");
}

test "external capabilities have consuming release surfaces" {
    const Probe = struct {
        refs: usize = 0,
        cancellations: usize = 0,

        fn retainExternalMember(self: *@This()) void {
            self.refs += 1;
        }
        fn releaseExternalMember(self: *@This()) void {
            self.refs -= 1;
        }
        fn cancelExternalMember(self: *@This(), _: *ScopeIdentity) void {
            self.cancellations += 1;
        }
    };
    var probe: Probe = .{};
    var member = scopeMember(Probe, &probe);
    try std.testing.expectEqual(@as(usize, 1), probe.refs);
    member.cancel(@ptrCast(&probe));
    member.deinit();
    member.deinit();
    try std.testing.expectEqual(@as(usize, 1), probe.cancellations);
    try std.testing.expectEqual(@as(usize, 0), probe.refs);
}
