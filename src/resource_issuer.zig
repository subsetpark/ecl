//! The identity of the issuer of filesystem and archive resources. It holds the
//! allocator for those resources and a counter that gives each resource a
//! distinct identity. Every resource that the issuer created holds a reference
//! to it.
const std = @import("std");

const IdentityState = struct {
    allocator: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    next_identity: std.atomic.Value(u64) = .init(1),
};

/// A reference-counted issuer identity. Because each resource holds a
/// reference, the identity stays valid after the issuing service has been torn
/// down. It holds the identity counter and the allocator, but it grants no
/// authority to perform operations.
pub const Identity = opaque {
    fn state(self: *Identity) *IdentityState {
        return @ptrCast(@alignCast(self));
    }
    pub fn create(memory: std.mem.Allocator) error{OutOfMemory}!*Identity {
        const owned = try memory.create(IdentityState);
        owned.* = .{ .allocator = memory };
        return @ptrCast(owned);
    }
    pub fn allocator(self: *Identity) std.mem.Allocator {
        return self.state().allocator;
    }
    pub fn next(self: *Identity) u64 {
        return self.state().next_identity.fetchAdd(1, .monotonic);
    }
    pub fn retain(self: *Identity) void {
        _ = self.state().refs.fetchAdd(1, .monotonic);
    }
    pub fn release(self: *Identity) void {
        const owned = self.state();
        if (owned.refs.fetchSub(1, .acq_rel) == 1) owned.allocator.destroy(owned);
    }
};
