//! Immutable diagnostic data attached to a port failure. A resource or an
//! exchange owns its diagnostics until its final reference is released.
const heap = @import("heap.zig");
const message = @import("port_message.zig");
const messages = @import("port_messages.zig");
const dict = @import("dict.zig");
const Value = @import("value.zig").Value;

pub const max_entries = 4;
pub const Observation = struct {
    report: @import("port_bytes.zig").Failure,
    details: ?*const View = null,
};

/// A borrowed view of diagnostics. A reader of a failed operation's result
/// uses this view while it holds a reference to the resource or exchange that
/// issued it. Closing that resource or exchange does not retire the
/// diagnostics; only the release of its final reference does.
pub const View = opaque {
    fn envelope(self: *const View) *messages.Envelope {
        return @ptrCast(@constCast(self));
    }
    /// Takes a new reference to the diagnostics and returns it as an owner that
    /// does not depend on the issuing resource or exchange. The diagnostics are
    /// still released in the issuing domain. A diagnostic envelope never enters
    /// a queue and never holds a mutable reservation.
    pub fn retain(self: *const View) *Owned {
        _ = self.envelope().borrow();
        return @ptrCast(@constCast(self));
    }
    pub fn len(self: *const View) usize {
        return @intCast(self.envelope().value().dict.length());
    }
    pub fn key(self: *const View, index: usize) u32 {
        return dict.keyAt(self.envelope().value().dict, index).symbol.name;
    }
    pub fn value(self: *const View, index: usize) Value {
        return dict.valueAt(self.envelope().value().dict, index);
    }
};

/// An owning reference to diagnostics. Diagnostics must be a validated
/// dictionary that holds no ports, has at most `max_entries` entries, and
/// has only symbol keys. `create` does not consume `input`: the caller keeps
/// its reference to the input on success and on failure.
pub const Owned = opaque {
    pub fn create(host: *const heap.HostCleanup, input: *const message.Validated) error{ OutOfMemory, InvalidValue }!*Owned {
        const value = input.value();
        if (value != .dict or value.dict.length() > max_entries or input.footprint().capabilities != 0) return error.InvalidValue;
        for (0..@intCast(value.dict.length())) |index| {
            if (dict.keyAt(value.dict, index) != .symbol) return error.InvalidValue;
        }
        return adopt(try messages.Envelope.create(host, input));
    }
    fn adopt(envelope: *messages.Envelope) *Owned {
        return @ptrCast(envelope);
    }
    pub fn view(self: *const Owned) *const View {
        return @ptrCast(self);
    }
    pub fn release(self: *Owned) void {
        const envelope: *messages.Envelope = @ptrCast(self);
        envelope.release();
    }
};
