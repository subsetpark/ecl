//! Factory ports, which open resources for a registered native port. Each
//! factory is a distinct port type that refers to its issuer's registration.
const poll = @import("poll.zig");
const heap = @import("heap.zig");
const native = @import("native_port.zig");
const scheduler = @import("scheduler.zig");
const external = @import("external.zig");
const message = @import("port_message.zig");
const Value = @import("value.zig").Value;
pub const Failure = @import("port_error_data.zig").Observation;

pub const Context = struct { scope: *scheduler.TaskScope };
pub const Start = union(enum) { resource: Value, opening: *Opening, failed: Failure };
pub const Progress = union(enum) { yielded, pending: external.ReadinessSource, resource: Value, failed: Failure };

pub const Factory = opaque {
    fn capability(self: *Factory) *native.RegisteredCapability {
        return @ptrCast(self);
    }
    /// Creates a factory port value for `registration`. On success, the port
    /// takes ownership of the caller's registration reference. On failure, the
    /// caller still holds that reference. The registration stores the issuer
    /// and the index of its descriptor, which never changes.
    pub fn create(identity: u64, registration: *native.RegisteredCapability) error{OutOfMemory}!Value {
        return heap.createBorrowedPort(Factory, .factory, registration.allocator(), identity, @ptrCast(registration));
    }
    pub fn messageLimits(self: *Factory) message.Limits {
        return self.capability().messageLimits();
    }
    pub fn fromValue(item: Value) ?*Factory {
        if (item != .port) return null;
        return heap.portPayload(Factory, .factory, item.port);
    }
    /// Starts opening a resource. The opening holds pointers to `config` and to
    /// this factory without taking references, so both must stay alive for as
    /// long as the returned opening does.
    pub fn open(self: *Factory, context: Context, config: *const message.Validated) error{OutOfMemory}!Start {
        return self.capability().openResource(context, config);
    }
    pub fn releasePort(self: *Factory) void {
        self.capability().releasePort();
    }
};

/// An opening that is still in progress. It owns the work of building the
/// diagnostic for a rejected opening. `release` hands that work to retirement.
pub const Opening = opaque {
    pub fn advance(self: *Opening, work: *poll.WorkBudget) error{OutOfMemory}!Progress {
        return native.advanceOpening(self, work);
    }
    pub fn release(self: *Opening) void {
        native.retireOpening(self);
    }
};
