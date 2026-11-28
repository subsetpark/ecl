//! Heap allocation, and precise reference counting with atomic counts.

const std = @import("std");
const builtin = @import("builtin");
const value = @import("value.zig");

pub const Value = value.Value;
pub const Header = value.Header;
pub const ListHandle = value.ListHandle;
pub const DictHandle = value.DictHandle;
pub const TaskHandle = value.TaskHandle;
pub const PortHandle = value.PortHandle;
pub const HeapKind = value.HeapKind;
/// A read capability for the unboxed elements of one list.
///
/// The reader holds a reference to the list for its whole lifetime. For this
/// reason a typed loop can keep a slice of the elements while its fiber
/// yields: the list cannot be retired while the reader exists, and no caller
/// has to keep a raw pointer, an allocator, and a release domain consistent
/// by hand. `slice` is limited to the list's length, unlike the payload
/// accessors that return the whole capacity.
pub fn LeafReader(comptime kind_value: HeapKind) type {
    requireLeafRepresentation(kind_value, "LeafReader");
    const Element = LeafElement(kind_value);
    return struct {
        const Self = @This();
        pub const Item = Element;

        /// The list that the reader holds a reference to. It is null only
        /// after `release`, which is the only operation that gives up this
        /// reference.
        root: ?*ListHandle,

        /// Creates a reader that takes a new reference to `handle`. The
        /// caller keeps its own reference. The reader owns its reference
        /// until `release`, on every path, including failure.
        pub fn acquire(handle: *ListHandle) Self {
            std.debug.assert(listKind(handle) == kind_value);
            incRef(handle);
            return .{ .root = handle };
        }

        /// Creates a reader that takes ownership of a reference that the
        /// caller owns, instead of taking a new reference.
        pub fn adopt(handle: *ListHandle) Self {
            std.debug.assert(listKind(handle) == kind_value);
            return .{ .root = handle };
        }

        pub fn slice(self: *const Self) []const Element {
            const root = self.root.?;
            const items = payloadItems(Element, mutableHeader(root));
            return items[0..@intCast(listLength(root))];
        }

        pub fn len(self: *const Self) usize {
            return @intCast(listLength(self.root.?));
        }

        /// Releases the reader's reference through the release domain, so
        /// that reclamation runs as bounded work outside any publication
        /// lock.
        pub fn release(self: *Self, releases: *ReleaseDomain) void {
            if (self.root) |root| releases.releaseHeader(root);
            self.root = null;
        }

        /// Implements the `heap.Owned` disposal protocol, so that a driver can
        /// hold a reader as an owned field, and cancellation retires the
        /// reader together with the driver's other fields.
        pub fn retire(self: *Self, releases: *ReleaseDomain) void {
            self.release(releases);
        }
    };
}

/// Returns the elements of a typed leaf, borrowed. The slice is valid only
/// while the caller holds a reference to `handle`. A kernel that finishes
/// within one call reads its operands through this function, instead of
/// acquiring a reader that it would release before returning.
pub fn leafElements(comptime kind_value: HeapKind, handle: *ListHandle) []const LeafElement(kind_value) {
    requireLeafRepresentation(kind_value, "leafElements");
    std.debug.assert(listKind(handle) == kind_value);
    const items = payloadItems(LeafElement(kind_value), mutableHeader(handle));
    return items[0..@intCast(listLength(handle))];
}

/// A write capability for one newly allocated typed output buffer.
///
/// The writer owns its allocation, gives access only to bounded ranges, and
/// publishes the buffer through exactly one call to `finish`, which consumes
/// the writer. The buffer shares no memory with any input, and nothing reads
/// it before it is published. Therefore a producer may write a range before
/// it knows whether that block faulted: an operation that faults retires the
/// writer without publishing it.
///
/// A reused input buffer uses `UniqueLeafAdoption` instead. In that buffer,
/// each position keeps its operand until the result is stored there, because
/// a replay after a fault reads those operands again.
pub fn LeafWriter(comptime kind_value: HeapKind) type {
    requireLeafRepresentation(kind_value, "LeafWriter");
    const Element = LeafElement(kind_value);
    return struct {
        const Self = @This();
        pub const Item = Element;

        builder: ?ListBuilder(kind_value),
        length: usize,

        /// Allocates exactly `len_value` elements, with the length already
        /// set to `len_value`, because a typed producer knows its result size
        /// before it fills anything. On failure, the writer owns nothing.
        pub fn init(allocator: std.mem.Allocator, len_value: usize) error{OutOfMemory}!Self {
            return .{
                .builder = try ListBuilder(kind_value).init(allocator, len_value, len_value),
                .length = len_value,
            };
        }

        pub fn len(self: *const Self) usize {
            return self.length;
        }

        /// Stores `source` at the half-open range that starts at `offset`. The
        /// function asserts that the range is inside the buffer instead of
        /// clamping it, because a store out of range is a bug in the loop that
        /// owns the writer.
        pub fn writeRange(self: *Self, offset: usize, source: []const Element) void {
            std.debug.assert(offset + source.len <= self.length);
            if (source.len == 0) return;
            @memcpy(self.builder.?.items()[offset..][0..source.len], source);
        }

        /// Returns one bounded range of the unpublished buffer, for a
        /// producer that computes a block in place. The function asserts
        /// that the range is inside the buffer, for the same reason as
        /// `writeRange`.
        pub fn unpublishedRange(self: *Self, offset: usize, count: usize) []Element {
            std.debug.assert(offset + count <= self.length);
            return self.builder.?.items()[offset..][0..count];
        }

        /// Fills a range with one element. A producer whose block is one
        /// repeated element uses this function, so it needs no staging
        /// buffer.
        pub fn fillRange(self: *Self, offset: usize, count: usize, element: Element) void {
            std.debug.assert(offset + count <= self.length);
            if (count == 0) return;
            @memset(self.builder.?.items()[offset..][0..count], element);
        }

        /// Publishes the buffer and consumes the writer. The caller owns the
        /// only reference to the returned value.
        pub fn finish(self: *Self) Value {
            var builder = self.builder.?;
            self.builder = null;
            return .{ .list = builder.finish() };
        }

        /// Abandons the writer. It consumes the writer and retires the
        /// partially written buffer through the release domain. Nothing is
        /// published.
        pub fn retirePartial(self: *Self, releases: *ReleaseDomain) void {
            if (self.builder) |*builder| {
                var owned = builder.*;
                owned.retirePartial(releases);
            }
            self.builder = null;
        }

        /// Implements the `heap.Owned` disposal protocol. An owner disposes
        /// of an unfinished writer by abandoning it.
        pub fn retire(self: *Self, releases: *ReleaseDomain) void {
            self.retirePartial(releases);
        }
    };
}

/// The authority to reuse an input list's buffer for the result.
///
/// A successful claim proves two things: the caller holds every reference to
/// the list, and the list's elements occupy the same number of bytes as the
/// result's elements. Therefore the result can take over the buffer by
/// changing the list's representation tag instead of allocating.
///
/// The authority is consumed exactly once, by one of two functions:
///
/// - `finish` publishes the same list as the result.
/// - `abandon` leaves the input's representation, its length, and the
///   caller's reference, but not necessarily its elements. Only that
///   reference can reach the input, and an abandoned operation has failed,
///   so the input is only ever released afterward.
///
/// Callers never see the header, so a claim is the only way to reuse a
/// buffer in place. A producer stores an element only after it has read
/// every operand at that position and knows that the result has no fault.
pub fn UniqueLeafAdoption(comptime result_kind: HeapKind) type {
    requireLeafRepresentation(result_kind, "UniqueLeafAdoption");
    const Element = LeafElement(result_kind);
    return struct {
        const Self = @This();
        pub const Item = Element;

        claimed: ?*UniqueList,
        handle: *ListHandle,
        length: usize,

        /// Claims the buffer of `handle`. Returns null if anyone except the
        /// caller holds a reference to the list, if its element width differs
        /// from the result's, or if it cannot hold `len_value` elements. A
        /// null claim takes no reference and leaves the caller's references
        /// unchanged.
        ///
        /// The caller owns `references` references to the list, because one
        /// call's operands can be the same list. When every reference to the
        /// list belongs to the call, the buffer still belongs to the call
        /// alone. After a successful claim, the caller keeps one reference
        /// for the result and releases the others.
        pub fn claimHeld(handle: *ListHandle, len_value: usize, references: u32) ?Self {
            const source_kind = listKind(handle);
            if (leafElementSize(source_kind) != leafElementSize(result_kind)) return null;
            if (source_kind == .generic_spine or result_kind == .generic_spine) return null;
            if (capacity(handle) < len_value) return null;
            const unique = claimHeldList(handle, references) orelse return null;
            return .{ .claimed = unique, .handle = handle, .length = len_value };
        }

        /// Returns one bounded range of the buffer in the result
        /// representation, for a producer that writes each position after it
        /// reads the operands at that position.
        pub fn inPlaceRange(self: *Self, offset: usize, count: usize) []Element {
            std.debug.assert(self.claimed != null);
            std.debug.assert(offset + count <= self.length);
            return payloadItems(Element, mutableHeader(self.handle))[offset..][0..count];
        }

        pub fn writeRange(self: *Self, offset: usize, source: []const Element) void {
            std.debug.assert(self.claimed != null);
            std.debug.assert(offset + source.len <= self.length);
            if (source.len == 0) return;
            const items = payloadItems(Element, mutableHeader(self.handle));
            // `source` may overlap later positions of this same buffer.
            std.mem.copyForwards(Element, items[offset..][0..source.len], source);
        }

        /// Consumes the authority and publishes the claimed list in the
        /// result representation. The caller's existing reference becomes the
        /// result's reference, so the caller must not also release the
        /// input.
        pub fn finish(self: *Self) Value {
            const claimed = self.claimed.?;
            self.claimed = null;
            setUniqueListKind(claimed, result_kind);
            setUniqueListLength(claimed, self.length);
            return .{ .list = self.handle };
        }

        /// Consumes the authority without publishing. The input keeps its
        /// representation, its length, and the caller's reference. The
        /// positions that a producer already stored hold results.
        pub fn abandon(self: *Self) void {
            self.claimed = null;
        }
    };
}

/// Changes the representation tag of a list that has only one owner. The
/// change is allowed only between representations whose elements occupy the
/// same number of bytes, because the list's block is freed with a length
/// that is computed again from the element size of the kind.
fn setUniqueListKind(list_header: *UniqueList, kind_value: HeapKind) void {
    const header: *UniqueHeader = @ptrCast(@alignCast(list_header));
    std.debug.assert(leafElementSize(uniqueImpl(header).kind()) == leafElementSize(kind_value));
    uniqueImpl(header).setKind(kind_value);
}

test "leaf capabilities keep roots alive publish once and reuse only unique buffers" {
    const allocator = std.testing.allocator;
    var cleanup = testing.Cleanup.init(allocator);
    defer cleanup.deinit();

    // The purpose of the reader is to outlive its caller's reference: the
    // reader keeps its reference to the list until it releases it.
    var source = try ListBuilder(.leaf_i64).init(allocator, 3, 3);
    @memcpy(source.items(), &[_]i64{ 7, 8, 9 });
    const numbers = source.finish();
    var reader = LeafReader(.leaf_i64).acquire(numbers);
    cleanup.domain().releaseHeader(numbers);
    try std.testing.expectEqual(@as(usize, 3), reader.len());
    try std.testing.expectEqualSlices(i64, &.{ 7, 8, 9 }, reader.slice());
    reader.release(cleanup.domain());

    // The writer publishes through finish and only through finish.
    var writer = try LeafWriter(.leaf_f64).init(allocator, 4);
    writer.writeRange(0, &.{ 1.5, 2.5 });
    writer.fillRange(2, 2, -0.5);
    const published = writer.finish();
    defer cleanup.releaseValue(published);
    try std.testing.expectEqual(HeapKind.leaf_f64, listKind(published.list));
    try std.testing.expectEqual(@as(u64, 4), listLength(published.list));
    var published_reader = LeafReader(.leaf_f64).acquire(published.list);
    defer published_reader.release(cleanup.domain());
    try std.testing.expectEqualSlices(f64, &.{ 1.5, 2.5, -0.5, -0.5 }, published_reader.slice());

    // An abandoned writer publishes nothing and leaks nothing.
    var abandoned = try LeafWriter(.leaf_i64).init(allocator, 2);
    abandoned.writeRange(0, &.{1});
    abandoned.retirePartial(cleanup.domain());

    // Reuse: a claim with the same element width succeeds on a list with
    // one owner, and changing the tag publishes that same list instead of
    // allocating a second one.
    var reusable = try ListBuilder(.leaf_i64).init(allocator, 2, 2);
    @memcpy(reusable.items(), &[_]i64{ 4, 5 });
    const reused_input = reusable.finish();
    var adoption = UniqueLeafAdoption(.leaf_f64).claimHeld(reused_input, 2, 1).?;
    adoption.writeRange(0, &.{ 4.25, 5.25 });
    const reused = adoption.finish();
    defer cleanup.releaseValue(reused);
    try std.testing.expectEqual(reused_input, reused.list);
    try std.testing.expectEqual(HeapKind.leaf_f64, listKind(reused.list));
    var reused_reader = LeafReader(.leaf_f64).acquire(reused.list);
    defer reused_reader.release(cleanup.domain());
    try std.testing.expectEqualSlices(f64, &.{ 4.25, 5.25 }, reused_reader.slice());

    // A claim on a shared list fails, and so does a claim that changes the
    // element width.
    var shared_builder = try ListBuilder(.leaf_i64).init(allocator, 1, 1);
    @memcpy(shared_builder.items(), &[_]i64{6});
    const shared = shared_builder.finish();
    defer cleanup.domain().releaseHeader(shared);
    incRef(shared);
    defer cleanup.domain().releaseHeader(shared);
    try std.testing.expect(UniqueLeafAdoption(.leaf_f64).claimHeld(shared, 1, 1) == null);
    var narrow_builder = try ListBuilder(.leaf_char1).init(allocator, 1, 1);
    narrow_builder.items()[0] = 'a';
    const narrow = narrow_builder.finish();
    defer cleanup.domain().releaseHeader(narrow);
    try std.testing.expect(UniqueLeafAdoption(.leaf_i64).claimHeld(narrow, 1, 1) == null);

    // An abandoned claim leaves the input exactly as it was.
    var keeper_builder = try ListBuilder(.leaf_i64).init(allocator, 1, 1);
    keeper_builder.items()[0] = 11;
    const keeper = keeper_builder.finish();
    defer cleanup.domain().releaseHeader(keeper);
    var keeper_claim = UniqueLeafAdoption(.leaf_f64).claimHeld(keeper, 1, 1).?;
    keeper_claim.abandon();
    try std.testing.expectEqual(HeapKind.leaf_i64, listKind(keeper));
}

fn leafCapabilityFailureProbe(allocator: std.mem.Allocator) !void {
    var cleanup = testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    var writer = try LeafWriter(.leaf_i64).init(allocator, 3);
    errdefer writer.retirePartial(cleanup.domain());
    writer.writeRange(0, &.{ 1, 2, 3 });
    const published = writer.finish();
    defer cleanup.releaseValue(published);
    var reader = LeafReader(.leaf_i64).acquire(published.list);
    defer reader.release(cleanup.domain());
    try std.testing.expectEqual(@as(usize, 3), reader.slice().len);
    var adoption = UniqueLeafAdoption(.leaf_f64).claimHeld(published.list, 3, 1) orelse return;
    adoption.abandon();
}

test "leaf capabilities exhaust allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        leafCapabilityFailureProbe,
        .{},
    );
}

/// A stand-in for one external resource object that the scheduler owns. The
/// heap only calls its release function when the last reference is
/// released. The heap cannot reach process state or OS handles.
const ProbePort = struct {
    releases: usize = 0,

    pub fn releasePort(self: *ProbePort) void {
        self.releases += 1;
    }

    // A probe is not a member of any task scope, so there is nothing to
    // move.
    pub fn prepareScopeTransfer(_: *ProbePort, _: *ScopeIdentity, _: *ScopeIdentity) PortTransferError!void {
        return error.Closed;
    }
    pub fn commitScopeTransfer(_: *ProbePort) void {}
    pub fn abortScopeTransfer(_: *ProbePort) void {}
};

fn portCapabilityFailureProbe(allocator: std.mem.Allocator) !void {
    var cleanup = testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    var external: ProbePort = .{};
    const item = try createOwnedPort(ProbePort, .resource, allocator, 41, &external);
    try std.testing.expectEqual(HeapKind.port, kind(item.heapHeader().?));
    try std.testing.expectEqual(@as(u64, 41), portIdentity(item.port));
    try std.testing.expectEqual(value.PortVariant.resource, portVariant(item.port));
    try std.testing.expectEqual(&external, portPayload(ProbePort, .resource, item.port).?);
    retainValue(item);
    cleanup.releaseValue(item);
    cleanup.capability().drain();
    try std.testing.expectEqual(@as(usize, 0), external.releases);
    cleanup.releaseValue(item);
    cleanup.capability().drain();
    try std.testing.expectEqual(@as(usize, 1), external.releases);
}

test "port payload projection rejects a foreign backend" {
    const ForeignPort = struct {
        pub fn releasePort(_: *@This()) void {}
        pub fn prepareScopeTransfer(_: *@This(), _: *anyopaque, _: *anyopaque) PortTransferError!void {
            return error.Closed;
        }
        pub fn commitScopeTransfer(_: *@This()) void {}
        pub fn abortScopeTransfer(_: *@This()) void {}
    };
    var cleanup = testing.Cleanup.init(std.testing.allocator);
    defer cleanup.deinit();
    var foreign: ForeignPort = .{};
    const item = try createOwnedPort(ForeignPort, .resource, std.testing.allocator, 1, &foreign);
    defer cleanup.releaseValue(item);
    try std.testing.expect(portPayload(ProbePort, .resource, item.port) == null);
}

test "port capability exhausts allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        portCapabilityFailureProbe,
        .{},
    );
}

const ProbeBorrowedPort = struct {
    releases: usize = 0,

    pub fn releasePort(self: *@This()) void {
        self.releases += 1;
    }
};

fn borrowedPortFailureProbe(allocator: std.mem.Allocator) !void {
    var cleanup = testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    inline for (comptime std.meta.tags(BorrowedPortVariant)) |variant| {
        var payload: ProbeBorrowedPort = .{};
        const item = try createBorrowedPort(ProbeBorrowedPort, variant, allocator, 42, &payload);
        const expected: value.PortVariant = comptime switch (variant) {
            .factory => .factory,
            .operation_selector => .operation_selector,
            .endpoint_selector => .endpoint_selector,
            .endpoint => .endpoint,
        };
        try std.testing.expectEqual(expected, portVariant(item.port));
        try std.testing.expectEqual(&payload, portPayload(ProbeBorrowedPort, expected, item.port).?);
        try std.testing.expect(portPayload(ProbeBorrowedPort, .resource, item.port) == null);
        try std.testing.expectError(error.NotOwner, preparePortTransfer(item.port, @ptrCast(&payload), @ptrCast(&payload)));
        retainValue(item);
        cleanup.releaseValue(item);
        cleanup.capability().drain();
        try std.testing.expectEqual(@as(usize, 0), payload.releases);
        cleanup.releaseValue(item);
        cleanup.capability().drain();
        try std.testing.expectEqual(@as(usize, 1), payload.releases);
    }
}

test "port borrowed roles retain identity without scope transfer authority" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, borrowedPortFailureProbe, .{});
}

test "port exchange transfer consumes its prepared authority once" {
    const Exchange = struct {
        owner: *ScopeIdentity,
        prepared: ?*ScopeIdentity = null,
        commits: usize = 0,
        aborts: usize = 0,

        pub fn releasePort(_: *@This()) void {}
        pub fn prepareScopeTransfer(self: *@This(), from: *ScopeIdentity, to: *ScopeIdentity) PortTransferError!void {
            if (self.owner != from) return error.NotOwner;
            if (self.prepared != null) return error.Busy;
            self.prepared = to;
        }
        pub fn commitScopeTransfer(self: *@This()) void {
            self.owner = self.prepared.?;
            self.prepared = null;
            self.commits += 1;
        }
        pub fn abortScopeTransfer(self: *@This()) void {
            self.prepared = null;
            self.aborts += 1;
        }
    };
    var origin_scope: u8 = 0;
    var destination_scope: u8 = 0;
    const origin: *ScopeIdentity = @ptrCast(&origin_scope);
    const destination: *ScopeIdentity = @ptrCast(&destination_scope);
    var payload: Exchange = .{ .owner = origin };
    var cleanup = testing.Cleanup.init(std.testing.allocator);
    defer cleanup.deinit();
    const item = try createOwnedPort(Exchange, .exchange, std.testing.allocator, 43, &payload);
    defer cleanup.releaseValue(item);
    try std.testing.expectEqual(value.PortVariant.exchange, portVariant(item.port));
    try std.testing.expect(portPayload(Exchange, .resource, item.port) == null);
    var abandoned = try preparePortTransfer(item.port, origin, destination);
    abandoned.abort();
    abandoned.commit();
    try std.testing.expectEqual(@as(usize, 1), payload.aborts);
    var moved = try preparePortTransfer(item.port, origin, destination);
    moved.commit();
    moved.commit();
    moved.abort();
    try std.testing.expectEqual(@as(usize, 1), payload.commits);
    try std.testing.expectError(error.NotOwner, preparePortTransfer(item.port, origin, destination));
    var returned = try preparePortTransfer(item.port, destination, origin);
    returned.commit();
}

pub const DictPayload = value.DictPayload;

/// Capabilities are distinct opaque pointer types with the same address as
/// the `Header`. Only this module can create them without an explicit unsafe
/// cast.
const InitializingList = opaque {};
const InitializingDict = opaque {};
const InitializingTask = opaque {};
const InitializingPort = opaque {};
const InitializingAddress = opaque {};
const UniqueHeader = opaque {};
pub const UniqueList = opaque {};

const HeaderImpl = extern struct {
    rc: std.atomic.Value(u32),
    meta: u32,
    len: u64,

    const kind_mask: u32 = 0xff;
    const identity_shift = 8;
    const identity_max = std.math.maxInt(u24);

    fn init(kind_value: HeapKind, len_value: u64) HeaderImpl {
        return .{
            .rc = .init(1),
            .meta = @backingInt(kind_value),
            .len = len_value,
        };
    }

    fn kind(self: *const HeaderImpl) HeapKind {
        return @fromBackingInt(@intCast(self.meta & kind_mask));
    }

    fn setKind(self: *HeaderImpl, new_kind: HeapKind) void {
        self.meta = (self.meta & ~kind_mask) | @backingInt(new_kind);
    }

    fn identity(self: *const HeaderImpl) ?CodeIdentity {
        const raw = self.meta >> identity_shift;
        return if (raw == 0) null else @fromBackingInt(@intCast(raw));
    }

    fn assignIdentity(self: *HeaderImpl, assigned: CodeIdentity) void {
        std.debug.assert(self.identity() == null);
        const raw = @backingInt(assigned);
        std.debug.assert(raw != 0 and raw <= identity_max);
        self.meta |= raw << identity_shift;
    }
};

comptime {
    if (@sizeOf(HeaderImpl) != 16) @compileError("heap header must remain exactly 16 bytes");
}

pub const DictStorage = union(enum) {
    initializing,
    ready: struct {
        payload: DictPayload,
        index: ?[]u32 = null,
    },

    pub fn payload(self: *const DictStorage) *const DictPayload {
        return switch (self.*) {
            .initializing => unreachable,
            .ready => |*ready| &ready.payload,
        };
    }

    pub fn index(self: *const DictStorage) ?[]const u32 {
        return switch (self.*) {
            .initializing => unreachable,
            .ready => |ready| ready.index,
        };
    }
};

pub const TaskStorage = struct {
    identity: u64,
    payload: *anyopaque,
    destroy: *const fn (std.mem.Allocator, *anyopaque) ?Value,
};

/// The reason that a port could not move to another task scope.
pub const PortTransferError = error{
    OutOfMemory,
    /// The destination task scope is closing, so it cannot accept the
    /// resource.
    ScopeClosing,
    /// The task scope given as the current owner does not hold this port.
    NotOwner,
    /// The port is already closed, so there is no live resource to move.
    Closed,
    /// A move of this port is already prepared and not yet finished. A
    /// second move would leave the first destination with a membership that
    /// is never finished or removed.
    Busy,
};

/// The authority to finish one prepared move of a port to another task
/// scope. Only `preparePortTransfer` creates it, and only after the
/// destination already holds the resource. This value is the only way to
/// commit or abandon the move, so no caller can commit a move that it did not
/// prepare. The first commit or abort consumes the value, so a second commit
/// or abort does nothing. Task scope pointers are opaque here, because the
/// heap does not know what a task scope is.
pub const PortTransfer = struct {
    context: ?*anyopaque,
    commit_fn: *const fn (*anyopaque) void,
    abort_fn: *const fn (*anyopaque) void,

    /// Makes the move permanent. The destination task scope owns the port,
    /// and the origin task scope no longer does.
    pub fn commit(self: *PortTransfer) void {
        const context = self.context orelse return;
        self.context = null;
        self.commit_fn(context);
    }

    /// Abandons the move, and leaves the origin task scope as the owner.
    pub fn abort(self: *PortTransfer) void {
        const context = self.context orelse return;
        self.context = null;
        self.abort_fn(context);
    }
};

/// The storage of a port value. A port value owns one reference to an opaque
/// external resource object. The object's owner supplies `releasePort`. The
/// heap never reads the backend state, and it keeps the lifetime of the
/// value's references separate from the lifetime of the live resource.
const PortStorage = struct {
    identity: u64,
    payload: *anyopaque,
    release: *const fn (*anyopaque) void,
    role: PortRole,
};

/// The storage of an address value. An address value owns one reference to
/// an opaque mailbox. The mailbox supplies `releaseAddress`. The heap never
/// reads the mailbox's queue or phase.
const AddressStorage = struct {
    identity: u64,
    payload: *anyopaque,
    release: *const fn (*anyopaque) void,
};

/// The identity of a task scope, used only to compare owners. Ports and
/// resources compare it, and none of them dereferences it.
pub const ScopeIdentity = opaque {};

const PreparePortTransfer = *const fn (*anyopaque, *ScopeIdentity, *ScopeIdentity) PortTransferError!PortTransfer;

/// The role of a port. Only the owning roles (`resource` and `exchange`) hold
/// a transfer callback. Therefore a port with another role cannot gain the
/// authority to move by supplying a backend transfer callback.
const PortRole = union(value.PortVariant) {
    factory,
    operation_selector,
    endpoint_selector,
    resource: PreparePortTransfer,
    exchange: PreparePortTransfer,
    endpoint,
};

pub const OwningPortVariant = enum { resource, exchange };
pub const BorrowedPortVariant = enum { factory, operation_selector, endpoint_selector, endpoint };

const Object = struct {
    header: HeaderImpl,
    capacity: usize,
    payload: ?*anyopaque,
    provenance_namespace: CodeProvenanceNamespace,
    next_destroy: ?*Header,
    destroy_index: usize,
};

fn object(header: *Header) *Object {
    return @fieldParentPtr("header", headerImpl(header));
}

fn objectConst(header: *const Header) *const Object {
    return @fieldParentPtr("header", headerImplConst(header));
}

fn headerImpl(header: *Header) *HeaderImpl {
    return @ptrCast(@alignCast(header));
}

fn headerImplConst(header: *const Header) *const HeaderImpl {
    return @ptrCast(@alignCast(header));
}

fn initializingImpl(header: anytype) *HeaderImpl {
    return @ptrCast(@alignCast(header));
}

fn initializingHeader(header: anytype) *Header {
    return @ptrCast(@alignCast(header));
}

fn uniqueImpl(header: *UniqueHeader) *HeaderImpl {
    return @ptrCast(@alignCast(header));
}

pub fn kind(header: *const Header) HeapKind {
    return headerImplConst(header).kind();
}

/// The identity of one code list that a reader built. It is unique within a
/// Session and does not change during the list's lifetime. It is stored in
/// the header as a shared key, not as a private field of one user:
/// `spans.SpanArchive` uses it as the key of a list's source spans. Zero is
/// reserved for headers built at run time and for copy-on-write headers, so
/// those headers have no entry in the source archive. For example, a
/// quotation that `cons` or `cat` builds at run time has no identity, and
/// therefore no span.
pub const CodeIdentity = enum(u32) { _ };
pub const max_code_identity: u32 = std.math.maxInt(u24);
pub const CodeProvenanceNamespace = enum(u64) { none = 0, _ };

const CodeIdentityIssuerState = struct {
    allocator: std.mem.Allocator,
    namespace: CodeProvenanceNamespace,
};
var next_code_provenance_namespace: std.atomic.Value(u64) = .init(1);

/// The object that issues code identities for one provenance namespace. An
/// archive owns it. List construction receives only the numeric namespace,
/// and assigning an identity requires the opaque issuer itself.
pub const CodeIdentityIssuer = opaque {
    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!*CodeIdentityIssuer {
        var next = next_code_provenance_namespace.load(.monotonic);
        while (next != 0) {
            if (next_code_provenance_namespace.cmpxchgWeak(
                next,
                next +% 1,
                .monotonic,
                .monotonic,
            )) |observed| {
                next = observed;
            } else {
                const state = try allocator.create(CodeIdentityIssuerState);
                state.* = .{ .allocator = allocator, .namespace = @fromBackingInt(@intCast(next)) };
                return @ptrCast(state);
            }
        }
        return error.OutOfMemory;
    }

    pub fn deinit(self: *CodeIdentityIssuer) void {
        const state = codeIdentityIssuerState(self);
        const allocator = state.allocator;
        allocator.destroy(state);
    }

    pub fn constructionNamespace(self: *const CodeIdentityIssuer) CodeProvenanceNamespace {
        return codeIdentityIssuerStateConst(self).namespace;
    }
};

fn codeIdentityIssuerState(issuer: *CodeIdentityIssuer) *CodeIdentityIssuerState {
    return @ptrCast(@alignCast(issuer));
}

fn codeIdentityIssuerStateConst(issuer: *const CodeIdentityIssuer) *const CodeIdentityIssuerState {
    return @ptrCast(@alignCast(issuer));
}

pub const CodeIdentityInspection = union(enum) {
    unassigned,
    assigned: CodeIdentity,
    foreign_namespace,
};

pub fn inspectCodeIdentity(
    issuer: *const CodeIdentityIssuer,
    handle: *ListHandle,
) CodeIdentityInspection {
    const header = headerFromList(handle);
    if (objectConst(header).provenance_namespace != issuer.constructionNamespace())
        return .foreign_namespace;
    return if (headerImplConst(header).identity()) |identity|
        .{ .assigned = identity }
    else
        .unassigned;
}

pub fn codeIdentity(
    issuer: *const CodeIdentityIssuer,
    handle: *ListHandle,
) ?CodeIdentity {
    return switch (inspectCodeIdentity(issuer, handle)) {
        .assigned => |identity| identity,
        .unassigned, .foreign_namespace => null,
    };
}

/// Assigns `identity` to the header of `handle`. The caller must hold the
/// lock under which it found that `handle` had no identity in `issuer`'s
/// namespace, and under which it claimed `identity` from that issuer. If the
/// header cannot take the identity, the archive is broken, and this function
/// panics in every build mode.
pub fn assignCodeIdentity(
    issuer: *const CodeIdentityIssuer,
    handle: *ListHandle,
    identity: CodeIdentity,
) void {
    const raw_identity = @backingInt(identity);
    const header = headerFromList(handle);
    const implementation = headerImpl(header);
    if (raw_identity == 0 or raw_identity > max_code_identity or
        objectConst(header).provenance_namespace != issuer.constructionNamespace() or
        implementation.identity() != null)
        @panic("code identity assigned to a header that cannot take it");
    implementation.assignIdentity(identity);
}

pub fn headerFromList(handle: *ListHandle) *Header {
    return @ptrCast(@alignCast(handle));
}

pub fn headerFromDict(handle: *DictHandle) *Header {
    return @ptrCast(@alignCast(handle));
}

pub fn headerFromTask(handle: *TaskHandle) *Header {
    return @ptrCast(@alignCast(handle));
}

pub fn headerFromPort(handle: *PortHandle) *Header {
    return @ptrCast(@alignCast(handle));
}

pub fn headerFromAddress(handle: *value.AddressHandle) *Header {
    return @ptrCast(@alignCast(handle));
}

fn mutableHeader(handle: anytype) *Header {
    return @ptrCast(@alignCast(@constCast(handle)));
}

pub fn listKind(handle: *ListHandle) HeapKind {
    const result = kind(headerFromList(handle));
    std.debug.assert(switch (result) {
        .generic_spine, .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => true,
        .dict, .task, .port, .address => false,
    });
    return result;
}

pub fn listLength(handle: *ListHandle) u64 {
    return length(headerFromList(handle));
}

pub fn dictLength(handle: *DictHandle) u64 {
    return length(headerFromDict(handle));
}

pub fn length(header: *const Header) u64 {
    return headerImplConst(header).len;
}

fn publishList(header: *InitializingList) *ListHandle {
    return @ptrCast(@alignCast(header));
}

fn publishDict(header: *InitializingDict) *DictHandle {
    return @ptrCast(@alignCast(header));
}

fn publishTask(header: *InitializingTask) *TaskHandle {
    return @ptrCast(@alignCast(header));
}

fn publishPort(header: *InitializingPort) *PortHandle {
    return @ptrCast(@alignCast(header));
}

fn publishAddress(header: *InitializingAddress) *value.AddressHandle {
    return @ptrCast(@alignCast(header));
}

fn initializingLength(header: *const InitializingList) u64 {
    const impl: *const HeaderImpl = @ptrCast(@alignCast(header));
    return impl.len;
}

fn setInitializingLength(header: *InitializingList, new_len: usize) void {
    std.debug.assert(new_len <= object(initializingHeader(header)).capacity);
    initializingImpl(header).len = new_len;
}

/// Returns the header as a unique header if the caller owns all of the
/// object's references, and null otherwise. The caller owns `references` of
/// them, so if the count equals `references`, no other code can read the
/// object.
fn claimHeldHeader(header: *Header, references: u32) ?*UniqueHeader {
    std.debug.assert(references != 0);
    if (headerImpl(header).rc.load(.acquire) != references) return null;
    return @ptrCast(@alignCast(header));
}

fn claimHeldList(handle: *ListHandle, references: u32) ?*UniqueList {
    const unique = claimHeldHeader(mutableHeader(handle), references) orelse return null;
    return @ptrCast(@alignCast(unique));
}

/// Whether a reader built the list from source text. A list that a program
/// built while it ran has no source text, and it is usually not used a
/// second time.
pub fn readFromSource(handle: *ListHandle) bool {
    return objectConst(headerFromList(handle)).provenance_namespace != .none;
}

pub fn uniqueHeader(header: *UniqueHeader) *Header {
    return @ptrCast(@alignCast(header));
}

pub fn capacity(handle: anytype) usize {
    const header: *const Header = @ptrCast(@alignCast(handle));
    return objectConst(header).capacity;
}

fn allocObject(
    allocator: std.mem.Allocator,
    kind_value: HeapKind,
    len_value: usize,
    capacity_value: usize,
) error{OutOfMemory}!*Header {
    std.debug.assert(len_value <= capacity_value or kind_value == .dict);
    const obj: *Object = switch (kind_value) {
        inline .generic_spine,
        .leaf_u8,
        .leaf_i64,
        .leaf_f64,
        .leaf_char1,
        .leaf_char2,
        .leaf_char4,
        => |list_kind| try allocListObject(LeafElement(list_kind), allocator, capacity_value),
        .dict => try allocator.create(Object),
        .task, .port, .address => unreachable,
    };
    obj.* = .{
        .header = HeaderImpl.init(kind_value, len_value),
        .capacity = capacity_value,
        .payload = null,
        .provenance_namespace = .none,
        .next_destroy = null,
        .destroy_index = 0,
    };
    if (kind_value == .dict) obj.payload = @ptrCast(allocator.create(DictStorage) catch |err| {
        allocator.destroy(obj);
        return err;
    });
    return @ptrCast(@alignCast(&obj.header));
}

fn allocListHeader(
    allocator: std.mem.Allocator,
    kind_value: HeapKind,
    len_value: usize,
    capacity_value: usize,
    provenance_namespace: CodeProvenanceNamespace,
) error{OutOfMemory}!*InitializingList {
    std.debug.assert(switch (kind_value) {
        .generic_spine, .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => true,
        .dict, .task, .port, .address => false,
    });
    const header = try allocObject(allocator, kind_value, len_value, capacity_value);
    object(header).provenance_namespace = provenance_namespace;
    return @ptrCast(@alignCast(header));
}

/// Returns the unboxed element type that each list representation stores.
/// The builder, the typed read capability, and the typed write capabilities
/// all use this one mapping. Therefore a representation cannot have a second
/// element type when code reaches it through a different interface.
pub fn LeafElement(comptime kind_value: HeapKind) type {
    return switch (kind_value) {
        .generic_spine => Value,
        .leaf_u8 => u8,
        .leaf_i64 => i64,
        .leaf_f64 => f64,
        .leaf_char1 => u8,
        .leaf_char2 => u16,
        .leaf_char4 => u32,
        .dict, .task, .port, .address => @compileError("a list representation is required"),
    };
}

/// Returns the size in bytes of one element of a representation. Two
/// representations are compatible for reuse when their elements have the
/// same size: the compatible pairs are `leaf_u8` with `leaf_char1`, and
/// `leaf_i64` with `leaf_f64`. Exactly in that case, an input buffer with one
/// owner can hold a result of the other kind after its tag changes, without
/// a new allocation.
pub fn leafElementSize(kind_value: HeapKind) usize {
    return switch (kind_value) {
        .generic_spine => @sizeOf(Value),
        .leaf_u8 => @sizeOf(u8),
        .leaf_i64 => @sizeOf(i64),
        .leaf_f64 => @sizeOf(f64),
        .leaf_char1 => @sizeOf(u8),
        .leaf_char2 => @sizeOf(u16),
        .leaf_char4 => @sizeOf(u32),
        .dict, .task, .port, .address => 0,
    };
}

fn requireLeafRepresentation(comptime kind_value: HeapKind, comptime capability: []const u8) void {
    if (kind_value == .generic_spine) @compileError(
        capability ++ " is a typed leaf capability; a generic spine holds boxed cells and " ++
            "must go through ListBuilder, which owns the retain discipline those cells need",
    );
}

pub fn ListBuilder(comptime kind_value: HeapKind) type {
    const Element = LeafElement(kind_value);
    return struct {
        const Self = @This();
        pub const Item = Element;

        header: ?*InitializingList,

        pub fn init(
            allocator: std.mem.Allocator,
            len_value: usize,
            capacity_value: usize,
        ) error{OutOfMemory}!Self {
            return initCode(allocator, len_value, capacity_value, .none);
        }

        pub fn initCode(
            allocator: std.mem.Allocator,
            len_value: usize,
            capacity_value: usize,
            provenance_namespace: CodeProvenanceNamespace,
        ) error{OutOfMemory}!Self {
            return .{ .header = try allocListHeader(
                allocator,
                kind_value,
                len_value,
                capacity_value,
                provenance_namespace,
            ) };
        }

        pub fn items(self: *const Self) []Element {
            return payloadItems(Element, initializingHeader(self.header.?));
        }

        pub fn len(self: *const Self) usize {
            return @intCast(initializingLength(self.header.?));
        }

        pub fn capacity(self: *const Self) usize {
            return object(initializingHeader(self.header.?)).capacity;
        }

        pub fn setLen(self: *Self, new_len: usize) void {
            setInitializingLength(self.header.?, new_len);
        }

        pub fn finish(self: *Self) *ListHandle {
            const header = self.header.?;
            self.header = null;
            return publishList(header);
        }

        pub fn retirePartial(self: *Self, releases: *ReleaseDomain) void {
            if (self.header) |header| releases.releaseHeader(publishList(header));
            self.header = null;
        }

        pub fn retire(self: *Self, releases: *ReleaseDomain) void {
            self.retirePartial(releases);
        }
    };
}

/// A list builder whose representation is chosen at run time. It is still a
/// closed union of typed builders. Each variant provides only the element
/// operations that are valid for its representation, and no caller receives
/// a raw header that is still being initialized.
pub const AnyListBuilder = union(enum) {
    generic: ListBuilder(.generic_spine),
    u8: ListBuilder(.leaf_u8),
    i64: ListBuilder(.leaf_i64),
    f64: ListBuilder(.leaf_f64),
    char1: ListBuilder(.leaf_char1),
    char2: ListBuilder(.leaf_char2),
    char4: ListBuilder(.leaf_char4),

    pub fn init(
        allocator: std.mem.Allocator,
        kind_value: HeapKind,
        len_value: usize,
        capacity_value: usize,
    ) error{OutOfMemory}!AnyListBuilder {
        return initCode(allocator, kind_value, len_value, capacity_value, .none);
    }

    pub fn initCode(
        allocator: std.mem.Allocator,
        kind_value: HeapKind,
        len_value: usize,
        capacity_value: usize,
        provenance_namespace: CodeProvenanceNamespace,
    ) error{OutOfMemory}!AnyListBuilder {
        return switch (kind_value) {
            .generic_spine => .{ .generic = try .initCode(allocator, len_value, capacity_value, provenance_namespace) },
            .leaf_u8 => .{ .u8 = try .initCode(allocator, len_value, capacity_value, provenance_namespace) },
            .leaf_i64 => .{ .i64 = try .initCode(allocator, len_value, capacity_value, provenance_namespace) },
            .leaf_f64 => .{ .f64 = try .initCode(allocator, len_value, capacity_value, provenance_namespace) },
            .leaf_char1 => .{ .char1 = try .initCode(allocator, len_value, capacity_value, provenance_namespace) },
            .leaf_char2 => .{ .char2 = try .initCode(allocator, len_value, capacity_value, provenance_namespace) },
            .leaf_char4 => .{ .char4 = try .initCode(allocator, len_value, capacity_value, provenance_namespace) },
            .dict, .task, .port, .address => unreachable,
        };
    }

    pub fn finish(self: *AnyListBuilder) *ListHandle {
        return switch (self.*) {
            inline else => |*builder| builder.finish(),
        };
    }

    pub fn retirePartial(self: *AnyListBuilder, releases: *ReleaseDomain) void {
        switch (self.*) {
            inline else => |*builder| builder.retirePartial(releases),
        }
    }

    pub fn writeCodepoint(self: *AnyListBuilder, index: usize, codepoint: u32) void {
        switch (self.*) {
            .char1 => |*builder| builder.items()[index] = @intCast(codepoint),
            .char2 => |*builder| builder.items()[index] = @intCast(codepoint),
            .char4 => |*builder| builder.items()[index] = codepoint,
            else => unreachable,
        }
    }

    /// Stores a run of ASCII bytes as characters, with one dispatch for the
    /// whole run.
    pub fn writeAscii(self: *AnyListBuilder, index: usize, bytes: []const u8) void {
        switch (self.*) {
            .char1 => |*builder| @memcpy(builder.items()[index..][0..bytes.len], bytes),
            .char2 => |*builder| for (bytes, builder.items()[index..][0..bytes.len]) |byte, *target| {
                target.* = byte;
            },
            .char4 => |*builder| for (bytes, builder.items()[index..][0..bytes.len]) |byte, *target| {
                target.* = byte;
            },
            else => unreachable,
        }
    }

    pub fn writeValue(self: *AnyListBuilder, index: usize, item: Value) void {
        self.writeValues(index, &.{item});
    }

    /// Stores a run of values that the caller has already checked to be of
    /// this builder's kind, with one dispatch for the whole run. A generic
    /// spine takes a reference to each value, and it adds the run to its
    /// length only after it has taken a reference to every element in the
    /// run.
    pub fn writeValues(self: *AnyListBuilder, index: usize, items: []const Value) void {
        switch (self.*) {
            .generic => |*builder| {
                for (items, builder.items()[index..][0..items.len]) |item, *target| {
                    retainValue(item);
                    target.* = item;
                }
                builder.setLen(index + items.len);
            },
            .u8 => |*builder| for (items, builder.items()[index..][0..items.len]) |item, *target| {
                target.* = @intCast(item.int);
            },
            .i64 => |*builder| for (items, builder.items()[index..][0..items.len]) |item, *target| {
                target.* = item.int;
            },
            .f64 => |*builder| for (items, builder.items()[index..][0..items.len]) |item, *target| {
                target.* = item.float;
            },
            .char1 => |*builder| for (items, builder.items()[index..][0..items.len]) |item, *target| {
                target.* = @intCast(item.char);
            },
            .char2 => |*builder| for (items, builder.items()[index..][0..items.len]) |item, *target| {
                target.* = @intCast(item.char);
            },
            .char4 => |*builder| for (items, builder.items()[index..][0..items.len]) |item, *target| {
                target.* = item.char;
            },
        }
    }
};

fn allocDictHeader(
    allocator: std.mem.Allocator,
    len_value: usize,
) error{OutOfMemory}!*InitializingDict {
    const object_header = try allocObject(allocator, .dict, len_value, len_value);
    const initializing: *InitializingDict = @ptrCast(@alignCast(object_header));
    initDictStorage(initializing).* = .initializing;
    return initializing;
}

/// The capability to construct the storage of a dict. Only `finish` can
/// return a `DictHandle`, and it requires the complete payload and the
/// optional index in one call.
pub const DictBuilder = struct {
    header: ?*InitializingDict,

    pub fn init(allocator: std.mem.Allocator, len_value: usize) error{OutOfMemory}!DictBuilder {
        return .{ .header = try allocDictHeader(allocator, len_value) };
    }

    pub fn finish(self: *DictBuilder, payload: DictPayload, index: ?[]u32) *DictHandle {
        const header = self.header.?;
        initDictStorage(header).* = .{ .ready = .{ .payload = payload, .index = index } };
        self.header = null;
        return publishDict(header);
    }

    pub fn retirePartial(self: *DictBuilder, releases: *ReleaseDomain) void {
        if (self.header) |header| releases.releaseHeader(publishDict(header));
        self.header = null;
    }

    pub fn retire(self: *DictBuilder, releases: *ReleaseDomain) void {
        self.retirePartial(releases);
    }
};

fn allocTaskHeader(
    allocator: std.mem.Allocator,
    identity: u64,
    payload: *anyopaque,
    destroy: *const fn (std.mem.Allocator, *anyopaque) ?Value,
) error{OutOfMemory}!*InitializingTask {
    const obj = try allocator.create(Object);
    errdefer allocator.destroy(obj);
    const storage = try allocator.create(TaskStorage);
    storage.* = .{ .identity = identity, .payload = payload, .destroy = destroy };
    obj.* = .{
        .header = HeaderImpl.init(.task, identity),
        .capacity = 0,
        .payload = @ptrCast(storage),
        .provenance_namespace = .none,
        .next_destroy = null,
        .destroy_index = 0,
    };
    return @ptrCast(@alignCast(&obj.header));
}

fn TaskDestroyAdapter(comptime Payload: type) type {
    return struct {
        fn destroy(allocator: std.mem.Allocator, raw: *anyopaque) ?Value {
            const payload: *Payload = @ptrCast(@alignCast(raw));
            return Payload.destroy(allocator, payload);
        }
    };
}

/// Allocates and publishes the storage of a task, with a destructor derived
/// from the concrete payload type. Because the destructor is derived here,
/// a call site cannot pair a payload with the wrong destructor through a raw
/// cast.
pub fn createTask(
    comptime Payload: type,
    allocator: std.mem.Allocator,
    identity: u64,
    payload: *Payload,
) error{OutOfMemory}!*TaskHandle {
    const initializing = try allocTaskHeader(
        allocator,
        identity,
        @ptrCast(payload),
        TaskDestroyAdapter(Payload).destroy,
    );
    return publishTask(initializing);
}

pub fn taskStorage(header: *const TaskHandle) *const TaskStorage {
    return @ptrCast(@alignCast(objectConst(headerFromTask(@constCast(header))).payload.?));
}

fn allocPortHeader(
    allocator: std.mem.Allocator,
    identity: u64,
    payload: *anyopaque,
    release: *const fn (*anyopaque) void,
    role: PortRole,
) error{OutOfMemory}!*InitializingPort {
    const obj = try allocator.create(Object);
    errdefer allocator.destroy(obj);
    const storage = try allocator.create(PortStorage);
    storage.* = .{
        .identity = identity,
        .payload = payload,
        .release = release,
        .role = role,
    };
    obj.* = .{
        .header = HeaderImpl.init(.port, identity),
        .capacity = 0,
        .payload = @ptrCast(storage),
        .provenance_namespace = .none,
        .next_destroy = null,
        .destroy_index = 0,
    };
    return @ptrCast(@alignCast(&obj.header));
}

fn PortReleaseAdapter(comptime Payload: type) type {
    return struct {
        fn release(raw: *anyopaque) void {
            const payload: *Payload = @ptrCast(@alignCast(raw));
            Payload.releasePort(payload);
        }
    };
}

fn PortTransferAdapter(comptime Payload: type) type {
    return struct {
        fn prepare(raw: *anyopaque, from: *ScopeIdentity, to: *ScopeIdentity) PortTransferError!PortTransfer {
            const payload: *Payload = @ptrCast(@alignCast(raw));
            try Payload.prepareScopeTransfer(payload, from, to);
            return .{ .context = raw, .commit_fn = commit, .abort_fn = abort };
        }
        fn commit(raw: *anyopaque) void {
            const payload: *Payload = @ptrCast(@alignCast(raw));
            Payload.commitScopeTransfer(payload);
        }
        fn abort(raw: *anyopaque) void {
            const payload: *Payload = @ptrCast(@alignCast(raw));
            Payload.abortScopeTransfer(payload);
        }
    };
}

/// Returns the prepare function of the transfer protocol for `Payload`.
/// Every owning port kind must implement the complete transfer protocol.
fn portPrepareTransfer(
    comptime Payload: type,
) *const fn (*anyopaque, *ScopeIdentity, *ScopeIdentity) PortTransferError!PortTransfer {
    inline for (.{ "prepareScopeTransfer", "commitScopeTransfer", "abortScopeTransfer" }) |step| {
        if (!@hasDecl(Payload, step))
            @compileError(@typeName(Payload) ++ " is a port payload and must declare " ++ step ++
                "; every port kind has to answer whether it can change owning unit");
    }
    // The adapter that takes each step's address checks the step's signature.
    // If a payload's step does not match, compilation fails there, and the
    // error identifies the step.
    return PortTransferAdapter(Payload).prepare;
}

/// Wraps one reference to an external resource object, which the caller
/// owns, in an opaque port value. On failure, the caller keeps the reference.
/// On success, the release of the value's last reference calls `releasePort`
/// exactly once.
pub fn createOwnedPort(
    comptime Payload: type,
    comptime variant: OwningPortVariant,
    allocator: std.mem.Allocator,
    identity: u64,
    payload: *Payload,
) error{OutOfMemory}!Value {
    const initializing = try allocPortHeader(
        allocator,
        identity,
        @ptrCast(payload),
        PortReleaseAdapter(Payload).release,
        switch (variant) {
            .resource => .{ .resource = portPrepareTransfer(Payload) },
            .exchange => .{ .exchange = portPrepareTransfer(Payload) },
        },
    );
    return .{ .port = publishPort(initializing) };
}

/// Wraps one backend reference, which the caller owns, in a port value that
/// no task scope owns. On failure, the caller keeps the reference. On
/// success, the release of the value's last reference releases the backend
/// reference exactly once. The backend keeps the object that issued it, or
/// its owner, alive for as long as the reference exists.
pub fn createBorrowedPort(
    comptime Payload: type,
    comptime variant: BorrowedPortVariant,
    allocator: std.mem.Allocator,
    identity: u64,
    payload: *Payload,
) error{OutOfMemory}!Value {
    const initializing = try allocPortHeader(
        allocator,
        identity,
        @ptrCast(payload),
        PortReleaseAdapter(Payload).release,
        switch (variant) {
            .factory => .factory,
            .operation_selector => .operation_selector,
            .endpoint_selector => .endpoint_selector,
            .endpoint => .endpoint,
        },
    );
    return .{ .port = publishPort(initializing) };
}

/// Attaches the port to task scope `to` while `from` remains its owner, and
/// returns the authority to finish or abandon the move. The payload never
/// leaves the heap, so callers move ports without ever holding a pointer to
/// the backend.
pub fn preparePortTransfer(
    header: *const PortHandle,
    from: *ScopeIdentity,
    to: *ScopeIdentity,
) PortTransferError!PortTransfer {
    const storage = portStorage(header);
    return switch (storage.role) {
        .resource, .exchange => |prepare| prepare(storage.payload, from, to),
        .factory, .operation_selector, .endpoint_selector, .endpoint => error.NotOwner,
    };
}

fn portStorage(header: *const PortHandle) *const PortStorage {
    return @ptrCast(@alignCast(objectConst(headerFromPort(@constCast(header))).payload.?));
}

pub fn portIdentity(header: *const PortHandle) u64 {
    return portStorage(header).identity;
}

fn addressStorage(header: *const value.AddressHandle) *const AddressStorage {
    return @ptrCast(@alignCast(objectConst(headerFromAddress(@constCast(header))).payload.?));
}

pub fn addressIdentity(header: *const value.AddressHandle) u64 {
    return addressStorage(header).identity;
}

/// Returns the mailbox that an address refers to, as an identity only. Two
/// addresses of one mailbox return the same pointer, and nothing else about
/// the mailbox is visible here.
pub fn addressTarget(header: *const value.AddressHandle) *anyopaque {
    return addressStorage(header).payload;
}

fn allocAddressHeader(
    allocator: std.mem.Allocator,
    identity: u64,
    payload: *anyopaque,
    release: *const fn (*anyopaque) void,
) error{OutOfMemory}!*InitializingAddress {
    const obj = try allocator.create(Object);
    errdefer allocator.destroy(obj);
    const storage = try allocator.create(AddressStorage);
    storage.* = .{ .identity = identity, .payload = payload, .release = release };
    obj.* = .{
        .header = HeaderImpl.init(.address, identity),
        .capacity = 0,
        .payload = @ptrCast(storage),
        .provenance_namespace = .none,
        .next_destroy = null,
        .destroy_index = 0,
    };
    return @ptrCast(@alignCast(&obj.header));
}

fn AddressReleaseAdapter(comptime Payload: type) type {
    return struct {
        fn release(raw: *anyopaque) void {
            const payload: *Payload = @ptrCast(@alignCast(raw));
            Payload.releaseAddress(payload);
        }
    };
}

/// Wraps one mailbox reference, which the caller owns, in an opaque address
/// value. On failure, the caller keeps the reference. On success, the
/// release of the value's last reference calls `releaseAddress` exactly
/// once.
pub fn createAddress(
    comptime Payload: type,
    allocator: std.mem.Allocator,
    identity: u64,
    payload: *Payload,
) error{OutOfMemory}!Value {
    const initializing = try allocAddressHeader(
        allocator,
        identity,
        @ptrCast(payload),
        AddressReleaseAdapter(Payload).release,
    );
    return .{ .address = publishAddress(initializing) };
}

pub fn portVariant(header: *const PortHandle) value.PortVariant {
    return std.meta.activeTag(portStorage(header).role);
}

/// Returns the port's payload as the backend type that created it, or null
/// if the port has a different role or backend. The function compares the
/// release adapter, so that a port of an unrelated kind is not reinterpreted
/// just because both payloads are stored as `anyopaque`.
pub fn portPayload(comptime Payload: type, comptime variant: value.PortVariant, header: *const PortHandle) ?*Payload {
    const storage = portStorage(header);
    if (storage.role != variant or storage.release != PortReleaseAdapter(Payload).release) return null;
    return @ptrCast(@alignCast(storage.payload));
}

/// The offset of a list's elements from the start of its `Object`. A list is
/// one allocation, and its elements follow its `Object` directly. Every list
/// element type fits the object's alignment, so the offset is the same for
/// every kind. The capacity is fixed at allocation, so the block's length is
/// computed again from the kind and the capacity when the block is freed. A
/// tag change between kinds of the same element width keeps that length,
/// because the element sizes are equal.
const list_payload_offset = @sizeOf(Object);

comptime {
    for ([_]type{ Value, u8, u16, u32, i64, f64 }) |Element| {
        std.debug.assert(@alignOf(Element) <= @alignOf(Object));
        std.debug.assert(list_payload_offset % @alignOf(Element) == 0);
    }
}

fn listBlockLength(comptime Element: type, capacity_value: usize) error{OutOfMemory}!usize {
    const bytes = std.math.mul(usize, capacity_value, @sizeOf(Element)) catch return error.OutOfMemory;
    return std.math.add(usize, list_payload_offset, bytes) catch return error.OutOfMemory;
}

fn allocListObject(comptime Element: type, allocator: std.mem.Allocator, capacity_value: usize) error{OutOfMemory}!*Object {
    const block = try allocator.alignedAlloc(u8, .of(Object), try listBlockLength(Element, capacity_value));
    return @ptrCast(block.ptr);
}

fn freeListObject(comptime Element: type, allocator: std.mem.Allocator, obj: *Object) void {
    // Allocation already checked that this length does not overflow.
    const block_length = list_payload_offset + obj.capacity * @sizeOf(Element);
    const base: [*]align(@alignOf(Object)) u8 = @ptrCast(obj);
    allocator.free(base[0..block_length]);
}

fn payloadItems(comptime T: type, header: *Header) []T {
    const base: [*]u8 = @ptrCast(object(header));
    const items: [*]T = @ptrCast(@alignCast(base + list_payload_offset));
    return items[0..capacity(header)];
}

pub fn valuesConst(header: *ListHandle) []const Value {
    std.debug.assert(listKind(header) == .generic_spine);
    return payloadItems(Value, mutableHeader(header));
}

pub fn i64s(header: *ListHandle) []const i64 {
    std.debug.assert(listKind(header) == .leaf_i64);
    return payloadItems(i64, mutableHeader(header));
}

pub fn u8s(header: *ListHandle) []const u8 {
    std.debug.assert(listKind(header) == .leaf_u8);
    return payloadItems(u8, mutableHeader(header));
}

pub fn f64s(header: *ListHandle) []const f64 {
    std.debug.assert(listKind(header) == .leaf_f64);
    return payloadItems(f64, mutableHeader(header));
}

pub fn chars8(header: *ListHandle) []const u8 {
    std.debug.assert(listKind(header) == .leaf_char1);
    return payloadItems(u8, mutableHeader(header));
}

pub fn chars16(header: *ListHandle) []const u16 {
    std.debug.assert(listKind(header) == .leaf_char2);
    return payloadItems(u16, mutableHeader(header));
}

pub fn chars32(header: *ListHandle) []const u32 {
    std.debug.assert(listKind(header) == .leaf_char4);
    return payloadItems(u32, mutableHeader(header));
}

pub fn setUniqueListLength(list_header: *UniqueList, new_len: usize) void {
    const header: *UniqueHeader = @ptrCast(@alignCast(list_header));
    std.debug.assert(new_len <= capacity(uniqueHeader(header)));
    uniqueImpl(header).len = new_len;
}

fn initDictStorage(header: *InitializingDict) *DictStorage {
    return @ptrCast(@alignCast(object(initializingHeader(header)).payload.?));
}

pub fn dictStorageConst(header: *const DictHandle) *const DictStorage {
    return @ptrCast(@alignCast(objectConst(headerFromDict(@constCast(header))).payload.?));
}

pub fn incRef(handle: anytype) void {
    const old = headerImpl(mutableHeader(handle)).rc.fetchAdd(1, .monotonic);
    std.debug.assert(old != 0 and old != std.math.maxInt(u32));
}

pub fn retainValue(item: Value) void {
    switch (item) {
        .int, .float, .char, .symbol => {},
        .list => |header| incRef(header),
        .dict => |header| incRef(header),
        .task => |header| incRef(header),
        .port => |header| incRef(header),
        .address => |header| incRef(header),
    }
}

/// Test helpers. Tests use the same explicit release authority as
/// production owners.
pub const testing = if (builtin.is_test) struct {
    pub const Cleanup = struct {
        owner: HostOwner,

        pub fn init(allocator: std.mem.Allocator) Cleanup {
            return .{ .owner = HostOwner.init(allocator) };
        }

        pub fn domain(self: *Cleanup) *ReleaseDomain {
            return self.owner.domain();
        }

        pub fn capability(self: *const Cleanup) *const HostCleanup {
            return self.owner.cleanup();
        }

        pub fn releaseValue(self: *Cleanup, item: Value) void {
            self.domain().releaseValue(item);
        }

        pub fn deinit(self: *Cleanup) void {
            self.capability().drain();
        }
    };
} else struct {};

/// The opaque host cleanup capability. Exactly one `HostOwner` issues it.
/// Top-level runtime owners derive allocation and retirement from this
/// capability. Only host-side owners that hold it can drain with blocking.
pub const HostCleanup = opaque {
    /// Drains only the release domain that issued this capability.
    pub fn drain(self: *const HostCleanup) void {
        hostDomain(self).drainOwned();
    }

    pub fn allocator(self: *const HostCleanup) std.mem.Allocator {
        return hostDomain(self).allocator;
    }
};

/// Checks at compile time that a top-level runtime owner stores exactly one
/// opaque host capability, and derives its resources from it. If the owner
/// also stored an allocator or a release domain, the struct could pair
/// resources from different owners again.
pub fn requireSingleHostCapability(comptime Root: type) void {
    if (!@hasField(Root, "host") or @FieldType(Root, "host") != *const HostCleanup)
        @compileError(@typeName(Root) ++ " must store exactly its opaque HostCleanup capability");
    const root_info = @typeInfo(Root).@"struct";
    inline for (root_info.field_types) |field_type| {
        if (field_type == std.mem.Allocator or field_type == *ReleaseDomain)
            @compileError(@typeName(Root) ++ " must derive allocator and domain from HostCleanup");
    }
}

pub fn requireOpaqueHostRoot(comptime Handle: type, comptime State: type) void {
    const handle_info = switch (@typeInfo(Handle)) {
        .@"enum" => |info| info,
        else => @compileError(@typeName(Handle) ++ " must be an opaque pointer-sized handle"),
    };
    if (handle_info.tag_type != usize or @sizeOf(Handle) != @sizeOf(usize))
        @compileError(@typeName(Handle) ++ " must be an opaque pointer-sized handle");
    if (handle_info.mode == .exhaustive or
        handle_info.field_names.len != 1 or
        !std.mem.eql(u8, handle_info.field_names[0], "consumed") or
        handle_info.field_values[0] != 0)
    {
        @compileError(@typeName(Handle) ++ " must expose only its consumed state");
    }
    requireSingleHostCapability(State);
}

/// Checks at compile time that `Handle` is an opaque host-side owner, whose
/// private state holds the one `HostOwner` that construction-time
/// registration and final teardown need. Unlike a worker facade, this handle
/// may provide lifecycle operations. The owner pointer is never passed
/// through a cleanup capability.
pub fn requireOpaqueHostOwnerRoot(comptime Handle: type, comptime State: type) void {
    const handle_info = switch (@typeInfo(Handle)) {
        .@"enum" => |info| info,
        else => @compileError(@typeName(Handle) ++ " must be an opaque pointer-sized host owner"),
    };
    if (handle_info.tag_type != usize or @sizeOf(Handle) != @sizeOf(usize))
        @compileError(@typeName(Handle) ++ " must be an opaque pointer-sized host owner");
    if (handle_info.mode == .exhaustive or
        handle_info.field_names.len != 1 or
        !std.mem.eql(u8, handle_info.field_names[0], "consumed") or
        handle_info.field_values[0] != 0)
    {
        @compileError(@typeName(Handle) ++ " must expose only its consumed state");
    }
    requireSingleHostOwner(State);
}

/// Checks at compile time that `Handle` is a non-owning facade, which is the
/// form of the scheduler authority that workers can use. Its state may hold
/// a private allocator and release domain for execution, but it cannot hold
/// host cleanup authority or provide lifecycle operations.
pub fn requireOpaqueWorkerFacade(comptime Handle: type, comptime State: type) void {
    const handle_info = switch (@typeInfo(Handle)) {
        .@"enum" => |info| info,
        else => @compileError(@typeName(Handle) ++ " must be an opaque pointer-sized facade"),
    };
    if (handle_info.tag_type != usize or @sizeOf(Handle) != @sizeOf(usize))
        @compileError(@typeName(Handle) ++ " must be an opaque pointer-sized facade");
    if (handle_info.mode == .exhaustive or
        handle_info.field_names.len != 1 or
        !std.mem.eql(u8, handle_info.field_names[0], "invalid") or
        handle_info.field_values[0] != 0)
    {
        @compileError(@typeName(Handle) ++ " must expose only its invalid state");
    }
    if (@hasDecl(Handle, "settleRootRetirement") or @hasDecl(Handle, "deinit"))
        @compileError(@typeName(Handle) ++ " must not expose host lifecycle control");
    const state_info = switch (@typeInfo(State)) {
        .@"struct" => |info| info,
        else => @compileError(@typeName(State) ++ " must be private worker state"),
    };
    inline for (state_info.field_types) |field_type| {
        if (field_type == *const HostCleanup or
            field_type == *HostCleanup or
            field_type == *const HostOwner or
            field_type == *HostOwner)
        {
            @compileError(@typeName(State) ++ " must not retain host cleanup authority");
        }
    }
}

/// Checks at compile time that `Handle` is an opaque mutation handle. A
/// mutation handle has the same form as a read-only handle: pointer-sized,
/// opaque, and owning nothing. It differs only in the operations it
/// provides. It has its own check, so that a capability that publishes is
/// never documented as one that only reads.
pub fn requireOpaqueMutation(comptime Handle: type) void {
    requireOpaqueHandle(Handle, "mutation");
}

fn requireOpaqueHandle(comptime Handle: type, comptime role: []const u8) void {
    const handle_info = switch (@typeInfo(Handle)) {
        .@"enum" => |info| info,
        else => @compileError(@typeName(Handle) ++ " must be an opaque pointer-sized " ++ role ++ " handle"),
    };
    if (handle_info.tag_type != usize or @sizeOf(Handle) != @sizeOf(usize))
        @compileError(@typeName(Handle) ++ " must be an opaque pointer-sized " ++ role ++ " handle");
    if (handle_info.mode == .exhaustive or
        handle_info.field_names.len != 1 or
        !std.mem.eql(u8, handle_info.field_names[0], "invalid") or
        handle_info.field_values[0] != 0)
    {
        @compileError(@typeName(Handle) ++ " must expose only its invalid state");
    }
    if (@hasDecl(Handle, "deinit"))
        @compileError(@typeName(Handle) ++ " must not own or retire its target");
}

/// Checks at compile time that a session-level state stores only its
/// `HostOwner`. The allocator and the release domain must be obtained through
/// methods of the owner, so that the two cannot come from different
/// owners.
pub fn requireSingleHostOwner(comptime State: type) void {
    if (!@hasField(State, "host_owner") or @FieldType(State, "host_owner") != *HostOwner)
        @compileError(@typeName(State) ++ " must store exactly one HostOwner pointer");
    const state_info = @typeInfo(State).@"struct";
    inline for (state_info.field_types) |field_type| {
        if (field_type == std.mem.Allocator or
            field_type == *ReleaseDomain or
            field_type == *const HostCleanup or
            field_type == *HostCleanup)
        {
            @compileError(@typeName(State) ++ " must derive allocator and domain from HostOwner");
        }
    }
}

/// The release domain of one allocator: the queue of objects waiting for
/// retirement. Releasing the last reference to a value performs only the
/// atomic decrement and an insertion into an intrusive queue. The scheduler
/// and the host owner then release the object's children and free its
/// storage in bounded steps.
///
/// At most one thread destroys queued owners at a time: the holder of the
/// drain claim (`ExecutionClaim`, recorded in `execution`). A claim owns
/// every queued descendant until its bounded step ends, so no other thread
/// takes that work. A thread that finds no available claim returns to
/// execution instead of waiting behind the drainer. The domain changes
/// `execution` under `queue_mutex` and calls the wake callback after it
/// releases that mutex. A scheduler worker checks `hasAvailable` under the
/// scheduler's queue mutex before it waits, so new work either precedes that
/// check or wakes the worker.
pub const ReleaseDomain = struct {
    /// An intrusive queue node for the retirement of a runtime object that
    /// is not a `Value`. An owner embeds one node and declares
    /// `advanceRetirement(domain, allocator) bool`. The typed adapter is the
    /// only place where the callback's type is erased. If
    /// `advanceRetirement` returns false, the domain queues the same owner
    /// again for a later bounded step.
    pub const Retirement = struct {
        next: ?*Retirement = null,
        context: ?*anyopaque = null,
        advance_fn: ?*const fn (*ReleaseDomain, std.mem.Allocator, *anyopaque) bool = null,
    };

    const Wake = struct {
        context: *anyopaque,
        wake_fn: *const fn (*anyopaque, WakeReason) void,
    };

    pub const WakeReason = enum { retirement_available, backpressure_relieved };

    /// The callback that tells an archive, in constant time, that a code
    /// header it indexed is being destroyed. The archive then clears the
    /// entry that holds that header's spans and reuses its identity.
    ///
    /// The callback is stored in the release domain, not in the header,
    /// because the archive and the header belong to the same host owner, and
    /// a header stores only its numeric namespace, not a pointer back to the
    /// issuer. The namespace is passed with the call, so that an archive can
    /// ignore any header that is not its own.
    const CodeRetirement = struct {
        context: *anyopaque,
        retire_fn: *const fn (*anyopaque, CodeProvenanceNamespace, CodeIdentity, *ListHandle) void,
    };

    allocator: std.mem.Allocator,
    queue_mutex: std.Io.Mutex = .init,
    claim_released: std.Io.Condition = .init,
    execution: enum { empty, available, claimed } = .empty,
    first: ?*Header = null,
    last: ?*Header = null,
    retirement_first: ?*Retirement = null,
    retirement_last: ?*Retirement = null,
    // The number of owners waiting for retirement. It includes the owner
    // that a claim is currently retiring, not only the queued nodes. An owner
    // that is queued again as a continuation stays counted until it
    // finishes.
    pending_owners: std.atomic.Value(usize) = .init(0),
    prefer_retirement: bool = false,
    wake: ?Wake = null,
    /// The registration of the code retirement callback, as one tagged
    /// state. A callback can exist only together with the nonzero issuance
    /// that owns it. When nothing is attached, the state stores the last
    /// issuance, without separate fields that would have to be kept
    /// consistent.
    code_retirement: union(enum) {
        vacant: u64,
        attached: struct {
            issuance: u64,
            callback: CodeRetirement,
        },
    } = .{ .vacant = 0 },

    pub fn init(allocator: std.mem.Allocator) ReleaseDomain {
        return .{ .allocator = allocator };
    }

    /// Releases one reference to `item`. The function is inline because most
    /// released values are immediates, and for an immediate the whole
    /// release is the tag test.
    pub inline fn releaseValue(self: *ReleaseDomain, item: Value) void {
        if (item.heapHeader()) |header| self.releaseHeader(header);
    }

    pub fn attachWake(self: *ReleaseDomain, owner: anytype) void {
        const Pointer = @TypeOf(owner);
        const pointer = switch (@typeInfo(Pointer)) {
            .pointer => |info| info,
            else => @compileError("retirement wake owner must be a pointer"),
        };
        if (pointer.size != .one) @compileError("retirement wake owner must be a single-item pointer");
        const adapters = RetirementWakeAdapters(pointer.child);
        std.debug.assert(self.wake == null);
        self.wake = .{ .context = @ptrCast(owner), .wake_fn = adapters.wake };
    }

    pub fn detachWake(self: *ReleaseDomain) void {
        self.wake = null;
    }

    /// Tells the archive that one code header is being destroyed. It takes
    /// constant time. The only caller is the one place where objects are
    /// destroyed, immediately before the header's storage is freed.
    fn retireCodeIdentity(self: *ReleaseDomain, header: *Header) void {
        const hook = switch (self.code_retirement) {
            .vacant => return,
            .attached => |attached| attached.callback,
        };
        const obj = objectConst(header);
        if (obj.provenance_namespace == .none) return;
        const identity = headerImplConst(header).identity() orelse return;
        hook.retire_fn(
            hook.context,
            obj.provenance_namespace,
            identity,
            @ptrCast(@alignCast(header)),
        );
    }

    pub fn retire(self: *ReleaseDomain, owner: anytype, node: *Retirement) void {
        const Pointer = @TypeOf(owner);
        const pointer = switch (@typeInfo(Pointer)) {
            .pointer => |info| info,
            else => @compileError("retirement owner must be a pointer"),
        };
        if (pointer.size != .one) @compileError("retirement owner must be a single-item pointer");
        const adapters = RetirementAdapters(pointer.child);
        std.debug.assert(node.context == null and node.advance_fn == null and node.next == null);
        node.context = @ptrCast(owner);
        node.advance_fn = adapters.advance;
        self.enqueueRetirement(node, .new);
    }

    pub fn releaseHeader(self: *ReleaseDomain, handle: anytype) void {
        const header = mutableHeader(handle);
        const old = headerImpl(header).rc.fetchSub(1, .release);
        std.debug.assert(old != 0);
        if (old != 1) return;
        _ = headerImpl(header).rc.load(.acquire);
        // Destruction is deferred, so that a single release never walks a
        // whole object graph. An object that owns no references has no
        // graph, and destroying it is one constant-time step. Therefore the
        // release of its last reference destroys it directly. Such an object
        // never enters the queue, so no access to its queue node needs to be
        // serialized.
        if (ownsNoReferences(header)) {
            destroyObject(self.allocator, header);
            return;
        }
        self.enqueueZero(header, .new);
    }

    const Admission = enum { new, continuation };

    fn enqueueZero(self: *ReleaseDomain, header: *Header, admission: Admission) void {
        std.Io.Threaded.mutexLockUncancelable(&self.queue_mutex);
        if (admission == .new) _ = self.pending_owners.fetchAdd(1, .release);
        std.debug.assert(object(header).next_destroy == null);
        if (self.last) |last| object(last).next_destroy = header else self.first = header;
        self.last = header;
        const notify = self.execution == .empty;
        if (notify) self.execution = .available;
        std.Io.Threaded.mutexUnlock(&self.queue_mutex);
        if (notify) self.notifyWork(.retirement_available);
    }

    fn enqueueRetirement(self: *ReleaseDomain, node: *Retirement, admission: Admission) void {
        std.Io.Threaded.mutexLockUncancelable(&self.queue_mutex);
        if (admission == .new) _ = self.pending_owners.fetchAdd(1, .release);
        std.debug.assert(node.next == null);
        if (self.retirement_last) |last| last.next = node else self.retirement_first = node;
        self.retirement_last = node;
        const notify = self.execution == .empty;
        if (notify) self.execution = .available;
        std.Io.Threaded.mutexUnlock(&self.queue_mutex);
        if (notify) self.notifyWork(.retirement_available);
    }

    fn notifyWork(self: *ReleaseDomain, reason: WakeReason) void {
        if (self.wake) |wake| wake.wake_fn(wake.context, reason);
    }

    fn popZero(self: *ReleaseDomain) ?*Header {
        std.Io.Threaded.mutexLockUncancelable(&self.queue_mutex);
        const header = self.first orelse {
            std.Io.Threaded.mutexUnlock(&self.queue_mutex);
            return null;
        };
        self.first = object(header).next_destroy;
        if (self.first == null) self.last = null;
        object(header).next_destroy = null;
        std.Io.Threaded.mutexUnlock(&self.queue_mutex);
        return header;
    }

    fn popRetirement(self: *ReleaseDomain) ?*Retirement {
        std.Io.Threaded.mutexLockUncancelable(&self.queue_mutex);
        const node = self.retirement_first orelse {
            std.Io.Threaded.mutexUnlock(&self.queue_mutex);
            return null;
        };
        self.retirement_first = node.next;
        if (self.retirement_first == null) self.retirement_last = null;
        node.next = null;
        std.Io.Threaded.mutexUnlock(&self.queue_mutex);
        return node;
    }

    pub fn hasPending(self: *ReleaseDomain) bool {
        std.Io.Threaded.mutexLockUncancelable(&self.queue_mutex);
        defer std.Io.Threaded.mutexUnlock(&self.queue_mutex);
        return self.first != null or self.retirement_first != null;
    }

    /// Whether queued work is available to claim. Available work is not the
    /// same as queued work, because an active claim owns all queued
    /// descendants until its bounded step ends.
    pub fn hasAvailable(self: *ReleaseDomain) bool {
        std.Io.Threaded.mutexLockUncancelable(&self.queue_mutex);
        defer std.Io.Threaded.mutexUnlock(&self.queue_mutex);
        return self.execution == .available;
    }

    pub const ExecutionClaim = opaque {
        /// Advances retirement by at most `budget` steps, and consumes the
        /// claim, even when work remains after the budget runs out. Returns
        /// true if the queue is empty afterward.
        pub fn advance(self: *ExecutionClaim, budget: usize) bool {
            const domain: *ReleaseDomain = @ptrCast(@alignCast(self));
            std.debug.assert(budget != 0);
            const empty = domain.advanceLocked(budget);
            std.Io.Threaded.mutexLockUncancelable(&domain.queue_mutex);
            const notify = domain.first != null or domain.retirement_first != null;
            domain.execution = if (notify) .available else .empty;
            domain.claim_released.broadcast(std.Io.Threaded.global_single_threaded.io());
            std.Io.Threaded.mutexUnlock(&domain.queue_mutex);
            if (notify) domain.notifyWork(.retirement_available);
            return empty;
        }
    };

    pub fn claim(self: *ReleaseDomain) ?*ExecutionClaim {
        std.Io.Threaded.mutexLockUncancelable(&self.queue_mutex);
        defer std.Io.Threaded.mutexUnlock(&self.queue_mutex);
        if (self.execution != .available) return null;
        self.execution = .claimed;
        return @ptrCast(self);
    }

    /// The backlog at which ordinary evaluation yields to reclamation. It is
    /// a threshold for admitting new work, not a limit on live heap bytes:
    /// steps that are already running, and descendants of objects being
    /// retired, may add their bounded work after the threshold is reached.
    /// Cancellation and terminal work must still be allowed to run while
    /// the threshold is exceeded.
    const backlog_watermark = 256;

    pub fn evaluationBackpressured(self: *ReleaseDomain) bool {
        return self.pending_owners.load(.acquire) >= backlog_watermark;
    }

    fn completeOwner(self: *ReleaseDomain) void {
        const previous = self.pending_owners.fetchSub(1, .acq_rel);
        if (previous == backlog_watermark) self.notifyWork(.backpressure_relieved);
    }

    /// Advances retirement by at most `budget` steps, where each step
    /// releases one child of an object. Returns true if the queue is empty
    /// afterward. Several workers may call this function, but they destroy
    /// payloads one at a time, so that every intrusive node has one active
    /// owner. A caller waits while another caller holds the claim.
    pub fn advance(self: *ReleaseDomain, budget: usize) bool {
        std.debug.assert(budget != 0);
        std.Io.Threaded.mutexLockUncancelable(&self.queue_mutex);
        while (self.execution == .claimed)
            self.claim_released.waitUncancelable(std.Io.Threaded.global_single_threaded.io(), &self.queue_mutex);
        // Nothing is queued, so there is nothing to claim. Every enqueue
        // changes `.empty` to `.available` under this mutex. Therefore a
        // check of an idle domain costs one lock, instead of a claim, a
        // second lock, and a wake.
        if (self.execution == .empty) {
            std.Io.Threaded.mutexUnlock(&self.queue_mutex);
            return true;
        }
        self.execution = .claimed;
        std.Io.Threaded.mutexUnlock(&self.queue_mutex);
        const owned: *ExecutionClaim = @ptrCast(self);
        return owned.advance(budget);
    }

    /// Advances retirement without blocking, for the scheduler. Returns null
    /// if another worker holds the claim and work is pending. A second worker
    /// never waits for the worker that holds the claim, so it remains
    /// available for fibers that are ready to run.
    pub fn tryAdvance(self: *ReleaseDomain, budget: usize) ?bool {
        std.debug.assert(budget != 0);
        const owned = self.claim() orelse return if (self.pending_owners.load(.acquire) == 0) true else null;
        return owned.advance(budget);
    }

    /// Advances retirement while the caller holds the claim. Each release of
    /// one child spends one unit of `budget`. An object taken from the queue
    /// stays with this claim until it is destroyed or the budget runs out,
    /// instead of being queued again after each child. The two queues take
    /// turns, one object at a time.
    fn advanceLocked(self: *ReleaseDomain, budget: usize) bool {
        var remaining = budget;
        while (remaining != 0) {
            if (self.prefer_retirement) {
                if (self.popRetirement()) |node| {
                    self.prefer_retirement = false;
                    remaining -= 1;
                    self.advanceRetirementNode(node);
                    continue;
                }
            }
            if (self.popZero()) |header| {
                self.prefer_retirement = true;
                while (true) {
                    remaining -= 1;
                    if (!self.releaseNextChild(header)) {
                        self.retireCodeIdentity(header);
                        destroyObject(self.allocator, header);
                        self.completeOwner();
                        break;
                    }
                    if (remaining == 0) {
                        self.enqueueZero(header, .continuation);
                        break;
                    }
                }
                continue;
            }
            if (self.popRetirement()) |node| {
                self.prefer_retirement = false;
                remaining -= 1;
                self.advanceRetirementNode(node);
                continue;
            }
            return true;
        }
        return !self.hasPending();
    }

    fn advanceRetirementNode(self: *ReleaseDomain, node: *Retirement) void {
        const advance_fn = node.advance_fn.?;
        const context = node.context.?;
        if (!advance_fn(self, self.allocator, context)) {
            self.enqueueRetirement(node, .continuation);
        } else self.completeOwner();
    }

    fn drainOwned(self: *ReleaseDomain) void {
        while (!self.advance(65_536)) {}
    }

    fn releaseNextChild(self: *ReleaseDomain, header: *Header) bool {
        const obj = object(header);
        switch (kind(header)) {
            .generic_spine => {
                const used: usize = @intCast(length(header));
                if (obj.destroy_index == used) return false;
                const child = valuesConst(@ptrCast(@alignCast(header)))[obj.destroy_index];
                obj.destroy_index += 1;
                self.releaseValue(child);
                return true;
            },
            .dict => {
                const storage = dictStorageConst(@ptrCast(@alignCast(header)));
                const payload = switch (storage.*) {
                    .initializing => return false,
                    .ready => |ready| ready.payload,
                };
                const child = switch (obj.destroy_index) {
                    0 => payload.keys,
                    1 => payload.vals,
                    2 => payload.hashes,
                    else => return false,
                };
                obj.destroy_index += 1;
                self.releaseHeader(child);
                return true;
            },
            .task => {
                if (obj.destroy_index != 0) return false;
                obj.destroy_index = 1;
                const storage: *TaskStorage = @constCast(taskStorage(@ptrCast(@alignCast(header))));
                if (storage.destroy(self.allocator, storage.payload)) |child| self.releaseValue(child);
                return true;
            },
            .port => {
                if (obj.destroy_index != 0) return false;
                obj.destroy_index = 1;
                const storage: *PortStorage = @constCast(portStorage(@ptrCast(@alignCast(header))));
                storage.release(storage.payload);
                return true;
            },
            .address => {
                if (obj.destroy_index != 0) return false;
                obj.destroy_index = 1;
                const storage: *AddressStorage = @constCast(addressStorage(@ptrCast(@alignCast(header))));
                storage.release(storage.payload);
                return true;
            },
            .leaf_u8,
            .leaf_i64,
            .leaf_f64,
            .leaf_char1,
            .leaf_char2,
            .leaf_char4,
            => return false,
        }
    }
};

test "env: retirement claims coalesce descendant wakes and republish availability" {
    const Probe = struct {
        node: ReleaseDomain.Retirement = .{},
        calls: usize = 0,
        wakes: usize = 0,
        pause: bool = false,
        entered: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,

        pub fn wakeRetirement(self: *@This(), _: ReleaseDomain.WakeReason) void {
            self.wakes += 1;
        }

        pub fn advanceRetirement(_: *ReleaseDomain, _: std.mem.Allocator, self: *@This()) bool {
            self.calls += 1;
            if (self.pause and self.calls == 1) {
                self.entered.set(std.testing.io);
                self.proceed.waitUncancelable(std.testing.io);
            }
            return self.calls == 2;
        }

        fn run(domain: *ReleaseDomain) void {
            _ = domain.claim().?.advance(1);
        }
    };
    var owner = HostOwner.init(std.testing.allocator);
    const domain = owner.domain();
    var first = Probe{ .pause = true };
    var second = Probe{};
    domain.attachWake(&first);
    defer domain.detachWake();
    defer owner.cleanup().drain();
    try std.testing.expect(domain.claim() == null);
    domain.retire(&first, &first.node);
    errdefer first.proceed.set(std.testing.io);
    try std.testing.expectEqual(@as(usize, 1), first.wakes);
    const worker = try std.Thread.spawn(.{}, Probe.run, .{domain});
    first.entered.waitUncancelable(std.testing.io);
    const unavailable = !domain.hasAvailable() and domain.claim() == null;
    domain.retire(&second, &second.node);
    const coalesced = first.wakes == 1;
    first.proceed.set(std.testing.io);
    worker.join();
    try std.testing.expect(unavailable and coalesced);
    try std.testing.expect(domain.hasAvailable());
    try std.testing.expectEqual(@as(usize, 2), first.wakes);
    owner.cleanup().drain();
    try std.testing.expectEqual(@as(usize, 2), first.calls);
    try std.testing.expectEqual(@as(usize, 2), second.calls);
    try std.testing.expect(!domain.hasAvailable());
}

test "retirement pressure charges active owners and continuations across quanta" {
    const Probe = struct {
        node: ReleaseDomain.Retirement = .{},
        remaining: usize = 3,
        calls: *usize,
        first_pressure: *?bool,

        pub fn advanceRetirement(domain: *ReleaseDomain, _: std.mem.Allocator, self: *@This()) bool {
            if (self.first_pressure.* == null)
                self.first_pressure.* = domain.evaluationBackpressured();
            self.calls.* += 1;
            self.remaining -= 1;
            return self.remaining == 0;
        }
    };
    for ([_]usize{ 1, 7, 256 }) |quantum| {
        var owner = HostOwner.init(std.testing.allocator);
        const domain = owner.domain();
        var calls: usize = 0;
        var first_pressure: ?bool = null;
        const probes = try std.testing.allocator.alloc(Probe, 4096);
        defer std.testing.allocator.free(probes);
        // The owner's storage must stay alive through every way that
        // retirement can end, including a failed assertion.
        defer owner.cleanup().drain();
        var admitted: usize = 0;
        while (!domain.evaluationBackpressured() and admitted < probes.len) : (admitted += 1) {
            probes[admitted] = .{ .calls = &calls, .first_pressure = &first_pressure };
            domain.retire(&probes[admitted], &probes[admitted].node);
        }
        try std.testing.expect(domain.evaluationBackpressured());
        _ = domain.tryAdvance(1);
        try std.testing.expectEqual(true, first_pressure.?);
        try std.testing.expect(domain.evaluationBackpressured());
        while (!(domain.tryAdvance(quantum) orelse false)) {}
        try std.testing.expect(!domain.evaluationBackpressured());
        try std.testing.expectEqual(admitted * 3, calls);
    }
}

/// The host-side owner of a release domain and of the capability to drain it
/// with blocking. No type that the scheduler holds contains the owner.
/// Workers receive only `domain()`, while shutdown code may also use
/// `cleanup()`.
pub const HostOwner = struct {
    cleanup_seal: u8 = 0,
    releases: ReleaseDomain,

    pub fn init(allocator: std.mem.Allocator) HostOwner {
        return .{ .releases = .init(allocator) };
    }

    pub fn domain(self: *HostOwner) *ReleaseDomain {
        return &self.releases;
    }

    pub fn cleanup(self: *const HostOwner) *const HostCleanup {
        return @ptrCast(&self.cleanup_seal);
    }

    /// The receipt for the registration of the archive that owns this host
    /// owner's code provenance. The receipt is required to unregister the
    /// archive.
    ///
    /// A receipt identifies one *issuance*, independently of any owner
    /// address, so a copied or stale receipt cannot detach a later
    /// registration. The operations are on the host owner deliberately:
    /// workers hold a `ReleaseDomain`, which has no registration operations
    /// at all, and both operations run only during construction and
    /// teardown, when the host owner is the only code running.
    pub const CodeRetirementRegistration = enum(u64) {
        released = 0,
        _,
    };

    /// Attaches the archive `owner` as this host owner's code provenance
    /// owner. Attaching makes the archive's storage proportional to the live
    /// code lists instead of to every list ever created. Without it, every
    /// identity ever issued would keep its archive entry for the archive's
    /// whole life. Returns null if this host owner already has a code
    /// provenance owner, in every build mode.
    pub fn attachCodeRetirement(
        self: *HostOwner,
        owner: anytype,
    ) ?CodeRetirementRegistration {
        const Pointer = @TypeOf(owner);
        const pointer = switch (@typeInfo(Pointer)) {
            .pointer => |info| info,
            else => @compileError("code retirement owner must be a pointer"),
        };
        if (pointer.size != .one) @compileError("code retirement owner must be a single-item pointer");
        const last_issuance = switch (self.releases.code_retirement) {
            .vacant => |issuance| issuance,
            .attached => return null,
        };
        const issuance = std.math.add(u64, last_issuance, 1) catch return null;
        if (issuance == 0) return null;
        const adapters = CodeRetirementAdapters(pointer.child);
        self.releases.code_retirement = .{ .attached = .{
            .issuance = issuance,
            .callback = .{
                .context = @ptrCast(owner),
                .retire_fn = adapters.retire,
            },
        } };
        return @fromBackingInt(@intCast(issuance));
    }

    /// Detaches the archive. The archive calls this before it frees its
    /// entries. Headers retired after this point keep their entries, which
    /// are about to be freed all at once. Consumes the receipt, and does
    /// nothing if the receipt does not identify the current issuance.
    pub fn detachCodeRetirement(
        self: *HostOwner,
        registration: *CodeRetirementRegistration,
    ) void {
        const claimed = registration.*;
        registration.* = .released;
        if (claimed == .released) return;
        const attached = switch (self.releases.code_retirement) {
            .vacant => return,
            .attached => |attached| attached,
        };
        if (@backingInt(claimed) != attached.issuance) return;
        self.releases.code_retirement = .{ .vacant = attached.issuance };
    }
};

fn cleanupOwner(host: *const HostCleanup) *const HostOwner {
    const seal: *const u8 = @ptrCast(host);
    return @alignCast(@fieldParentPtr("cleanup_seal", seal));
}

pub fn hostDomain(host: *const HostCleanup) *ReleaseDomain {
    return &@constCast(cleanupOwner(host)).releases;
}

fn RetirementAdapters(comptime Owner: type) type {
    return struct {
        fn advance(
            domain: *ReleaseDomain,
            allocator: std.mem.Allocator,
            raw: *anyopaque,
        ) bool {
            const owner: *Owner = @ptrCast(@alignCast(raw));
            return Owner.advanceRetirement(domain, allocator, owner);
        }
    };
}

fn CodeRetirementAdapters(comptime Owner: type) type {
    return struct {
        fn retire(
            raw: *anyopaque,
            namespace: CodeProvenanceNamespace,
            identity: CodeIdentity,
            header: *ListHandle,
        ) void {
            const owner: *Owner = @ptrCast(@alignCast(raw));
            Owner.retireCodeIdentity(owner, namespace, identity, header);
        }
    };
}

fn RetirementWakeAdapters(comptime Owner: type) type {
    return struct {
        fn wake(raw: *anyopaque, reason: ReleaseDomain.WakeReason) void {
            const owner: *Owner = @ptrCast(@alignCast(raw));
            Owner.wakeRetirement(owner, reason);
        }
    };
}

/// A movable owned value. The optional payload is the state: an empty
/// `OwnedValue` has already moved or retired its value, so it cannot release
/// the value a second time.
pub const OwnedValue = struct {
    domain: *ReleaseDomain,
    item: ?Value,

    pub fn init(domain: *ReleaseDomain, item: Value) OwnedValue {
        return .{ .domain = domain, .item = item };
    }

    pub fn borrow(self: *const OwnedValue) Value {
        return self.item.?;
    }

    pub fn take(self: *OwnedValue) Value {
        const item = self.item.?;
        self.item = null;
        return item;
    }

    pub fn deinit(self: *OwnedValue) void {
        if (self.item) |item| self.domain.releaseValue(item);
        self.item = null;
    }
};

/// The destruction policy of a driver that the scheduler owns. Every driver
/// declares exactly one policy, because cancellation must be able to release
/// any continuation by walking its owned fields, without reconstructing which
/// phase the continuation had reached.
///
/// - `fields`: the driver has no destructor. Its `Owned` fields declare
///   everything it owns.
/// - `bounded_retirement`: the shared adapter queues the driver for
///   retirement in the release domain.
/// - `self_owned`: the driver must not move after it is constructed. Its
///   teardown must release the borrowed pointers between its parts before
///   its allocation is freed.
pub const DriverOwnership = enum {
    fields,
    bounded_retirement,
    self_owned,
};

/// The disposal protocol that the payload type of an `Owned(T)` selects. A
/// type that has both methods must choose one, so that adding a second
/// teardown method cannot silently change how cancellation disposes of the
/// type.
pub const OwnedDisposal = enum {
    retire,
    deinit,
};

/// A field-level ownership marker for the state of continuations. Unlike
/// `OwnedValue`, this marker does not store a release domain. The enclosing
/// owner supplies the release domain when it retires its fields.
pub fn Owned(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const owned_payload = T;

        // The marker uses a flag next to the payload instead of `?T`,
        // because assigning `null` to an optional of a large `T` compiles to
        // a memset of the whole payload, and cursors that work per element
        // are emptied once per element.
        // SAFETY: `item` is read only while `present` is set.
        item: T,
        present: bool,

        /// An empty marker, for an owner whose payload arrives later.
        // SAFETY: `present` is false, so no accessor reads `item` until
        // `init` replaces the whole marker.
        pub const none: Self = .{ .item = undefined, .present = false };

        pub fn init(item: T) Self {
            return .{ .item = item, .present = true };
        }

        pub fn isPresent(self: *const Self) bool {
            return self.present;
        }

        pub fn borrow(self: *const Self) T {
            std.debug.assert(self.present);
            return self.item;
        }

        pub fn borrowMut(self: *Self) *T {
            std.debug.assert(self.present);
            return &self.item;
        }

        pub fn take(self: *Self) T {
            std.debug.assert(self.present);
            self.present = false;
            return self.item;
        }

        pub fn deinit(
            self: *Self,
            releases: *ReleaseDomain,
            allocator: std.mem.Allocator,
        ) void {
            if (self.present) disposeOwned(T, releases, allocator, &self.item);
            self.present = false;
        }
    };
}

fn disposeOwned(
    comptime T: type,
    releases: *ReleaseDomain,
    allocator: std.mem.Allocator,
    item: *T,
) void {
    if (T == Value) {
        releases.releaseValue(item.*);
        return;
    }
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            if (pointer.size == .slice) {
                allocator.free(item.*);
                return;
            }
            if (pointer.size == .one and
                (pointer.child == Header or pointer.child == ListHandle or pointer.child == DictHandle))
            {
                releases.releaseHeader(item.*);
                return;
            }
            if (pointer.size == .one and @hasDecl(pointer.child, "ownership")) {
                destroyDriver(releases, allocator, item.*);
                return;
            }
            if (pointer.size == .one and @hasDecl(pointer.child, "releasePin")) {
                item.*.releasePin();
                return;
            }
        },
        .@"struct", .@"union", .@"enum" => {
            const has_retire = @hasDecl(T, "retire");
            const has_deinit = @hasDecl(T, "deinit");
            const disposal: OwnedDisposal = if (@hasDecl(T, "owned_disposal"))
                T.owned_disposal
            else if (has_retire and has_deinit)
                @compileError(@typeName(T) ++ " must choose retire or deinit explicitly")
            else if (has_retire)
                .retire
            else if (has_deinit)
                .deinit
            else
                @compileError("heap.Owned has no disposal protocol for " ++ @typeName(T));
            switch (disposal) {
                .retire => {
                    if (!has_retire)
                        @compileError(@typeName(T) ++ " selects retirement without a retire method");
                    const retire_info = @typeInfo(@TypeOf(T.retire)).@"fn";
                    if (retire_info.param_types.len == 2)
                        item.retire(releases)
                    else if (retire_info.param_types.len == 3 and
                        retire_info.param_types[2].? == std.mem.Allocator)
                        item.retire(releases, allocator)
                    else
                        @compileError("unsupported retire protocol for " ++ @typeName(T));
                    return;
                },
                .deinit => {
                    if (!has_deinit)
                        @compileError(@typeName(T) ++ " selects deinit without a deinit method");
                    const deinit_info = @typeInfo(@TypeOf(T.deinit)).@"fn";
                    if (deinit_info.param_types.len == 1)
                        item.deinit()
                    else if (deinit_info.param_types.len == 2 and
                        deinit_info.param_types[1].? == std.mem.Allocator)
                        item.deinit(allocator)
                    else if (deinit_info.param_types.len == 2 and
                        deinit_info.param_types[1].? == *ReleaseDomain)
                        item.deinit(releases)
                    else if (deinit_info.param_types.len == 3 and
                        deinit_info.param_types[1].? == *ReleaseDomain and
                        deinit_info.param_types[2].? == std.mem.Allocator)
                        item.deinit(releases, allocator)
                    else
                        @compileError("unsupported deinit protocol for " ++ @typeName(T));
                    return;
                },
            }
        },
        else => {},
    }
    @compileError("heap.Owned has no disposal protocol for " ++ @typeName(T));
}

fn isOwnedMarker(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "owned_payload"),
        else => false,
    };
}

/// Retires every field that is explicitly marked as owned. The disposal of
/// each payload must be self-contained: it may read its own state, but it
/// must never dereference another field of the enclosing owner. Therefore
/// the order of declaration does not affect lifetimes, and the reverse order
/// below only makes cleanup deterministic. A field without an `Owned`
/// marker is not owned. Ownership is never inferred from a field's name or
/// from a destructor's body.
fn deinitOwnedFields(
    releases: *ReleaseDomain,
    allocator: std.mem.Allocator,
    owner: anytype,
) void {
    const Owner = @typeInfo(@TypeOf(owner)).pointer.child;
    const info = @typeInfo(Owner).@"struct";
    inline for (0..info.field_names.len) |offset| {
        const position = info.field_names.len - 1 - offset;
        const field_name = info.field_names[position];
        const Field = info.field_types[position];
        if (comptime isOwnedMarker(Field)) {
            @field(owner, field_name).deinit(releases, allocator);
        } else switch (@typeInfo(Field)) {
            .optional => |optional| if (comptime isOwnedMarker(optional.child)) {
                if (@field(owner, field_name)) |*owned| owned.deinit(releases, allocator);
                @field(owner, field_name) = null;
            },
            else => {},
        }
    }
}

fn destroyOwned(
    releases: *ReleaseDomain,
    allocator: std.mem.Allocator,
    owner: anytype,
) void {
    deinitOwnedFields(releases, allocator, owner);
    allocator.destroy(owner);
}

pub fn validateDriverOwnership(comptime Driver: type) DriverOwnership {
    if (!@hasDecl(Driver, "ownership"))
        @compileError(@typeName(Driver) ++ " must declare heap.DriverOwnership");
    if (@hasDecl(Driver, "destroy"))
        @compileError(@typeName(Driver) ++ " must use its declared driver ownership policy");
    const ownership: DriverOwnership = Driver.ownership;
    switch (ownership) {
        .fields => {
            if (@hasDecl(Driver, "deinit"))
                @compileError(@typeName(Driver) ++ " field ownership forbids a destructor hook");
        },
        .bounded_retirement => {
            if (!@hasField(Driver, "retirement"))
                @compileError(@typeName(Driver) ++ " bounded retirement requires a retirement node");
            if (@FieldType(Driver, "retirement") != ReleaseDomain.Retirement)
                @compileError(@typeName(Driver) ++ " has the wrong retirement node type");
            if (!@hasDecl(Driver, "advanceRetirement"))
                @compileError(@typeName(Driver) ++ " bounded retirement requires advanceRetirement");
            if (@hasDecl(Driver, "deinit"))
                @compileError(@typeName(Driver) ++ " bounded retirement forbids a destructor hook");
        },
        .self_owned => {
            if (!@hasDecl(Driver, "address_stable_driver"))
                @compileError(@typeName(Driver) ++ " self-owned destruction requires address-stable construction");
            if (!@hasDecl(Driver, "deinit"))
                @compileError(@typeName(Driver) ++ " self-owned destruction requires deinit");
        },
    }
    return ownership;
}

/// Retires the owned fields of a fully initialized driver without freeing the
/// storage that holds them. This happens in two cases: the allocation that
/// would have held the driver failed, or the driver never had an allocation
/// and is stored inline in the unit. Self-owned drivers are deliberately
/// excluded, because their representation is valid only after they are
/// constructed at their final address.
pub fn deinitDriverFields(
    releases: *ReleaseDomain,
    allocator: std.mem.Allocator,
    driver: anytype,
) void {
    const Driver = @typeInfo(@TypeOf(driver)).pointer.child;
    switch (comptime validateDriverOwnership(Driver)) {
        .fields, .bounded_retirement => deinitOwnedFields(releases, allocator, driver),
        .self_owned => @compileError("self-owned drivers cannot be destroyed before installation"),
    }
}

/// Destroys a driver that the scheduler owns, through the policy that its
/// type declares. No adapter chooses a destructor from a method's name.
pub fn destroyDriver(
    releases: *ReleaseDomain,
    allocator: std.mem.Allocator,
    driver: anytype,
) void {
    const Driver = @typeInfo(@TypeOf(driver)).pointer.child;
    switch (comptime validateDriverOwnership(Driver)) {
        .fields => destroyOwned(releases, allocator, driver),
        .bounded_retirement => releases.retire(driver, &driver.retirement),
        .self_owned => {
            driver.deinit(releases, allocator);
            allocator.destroy(driver);
        },
    }
}

/// A list that stores up to `inline_capacity` items inline, so that the
/// common small case allocates nothing. A list that grows larger moves to the
/// heap once, and stays there until it is deinitialized. `filler` keeps the
/// unused inline positions defined. The holder owns the items, because this
/// type is only storage.
pub fn InlineList(comptime T: type, comptime inline_capacity: usize, comptime filler: T) type {
    return struct {
        const Self = @This();

        near: [inline_capacity]T = @splat(filler),
        near_len: usize = 0,
        far: ?std.ArrayList(T) = null,

        pub const empty: Self = .{};

        pub fn items(self: *Self) []T {
            if (self.far) |*far| return far.items;
            return self.near[0..self.near_len];
        }
        pub fn len(self: *const Self) usize {
            if (self.far) |far| return far.items.len;
            return self.near_len;
        }
        pub fn ensureUnusedCapacity(self: *Self, allocator: std.mem.Allocator, extra: usize) error{OutOfMemory}!void {
            if (self.far) |*far| return far.ensureUnusedCapacity(allocator, extra);
            if (self.near_len + extra <= inline_capacity) return;
            var far: std.ArrayList(T) = .empty;
            try far.ensureTotalCapacity(allocator, self.near_len + extra);
            far.appendSliceAssumeCapacity(self.near[0..self.near_len]);
            self.near_len = 0;
            self.far = far;
        }
        pub fn appendAssumeCapacity(self: *Self, item: T) void {
            if (self.far) |*far| return far.appendAssumeCapacity(item);
            std.debug.assert(self.near_len < inline_capacity);
            self.near[self.near_len] = item;
            self.near_len += 1;
        }
        pub fn pop(self: *Self) ?T {
            if (self.far) |*far| return far.pop();
            if (self.near_len == 0) return null;
            self.near_len -= 1;
            return self.near[self.near_len];
        }
        pub fn clearRetainingCapacity(self: *Self) void {
            if (self.far) |*far| far.clearRetainingCapacity() else self.near_len = 0;
        }
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            if (self.far) |*far| far.deinit(allocator);
            self.* = .empty;
        }
    };
}

/// Owned storage for a sequence of values that is partly initialized. Its
/// capacity is exact, and its values never move. Abandoning the buffer
/// retires one heap list. It never loops over the initialized values on the
/// caller's stack.
pub const OwnedValueBuffer = union(enum) {
    building: struct {
        domain: *ReleaseDomain,
        builder: ListBuilder(.generic_spine),
    },
    moved,

    pub fn init(domain: *ReleaseDomain, capacity_value: usize) error{OutOfMemory}!OwnedValueBuffer {
        return .{ .building = .{
            .domain = domain,
            .builder = try ListBuilder(.generic_spine).init(domain.allocator, 0, capacity_value),
        } };
    }

    pub fn len(self: *const OwnedValueBuffer) usize {
        return switch (self.*) {
            .building => |building| building.builder.len(),
            .moved => unreachable,
        };
    }

    pub fn capacity(self: *const OwnedValueBuffer) usize {
        return switch (self.*) {
            .building => |building| building.builder.capacity(),
            .moved => unreachable,
        };
    }

    pub fn values(self: *const OwnedValueBuffer) []const Value {
        return switch (self.*) {
            .building => |building| building.builder.items()[0..self.len()],
            .moved => unreachable,
        };
    }

    pub fn appendOwned(self: *OwnedValueBuffer, item: Value) void {
        switch (self.*) {
            .building => |*building| {
                const index = building.builder.len();
                std.debug.assert(index < building.builder.capacity());
                building.builder.items()[index] = item;
                building.builder.setLen(index + 1);
            },
            .moved => unreachable,
        }
    }

    pub fn appendBorrowed(self: *OwnedValueBuffer, item: Value) void {
        retainValue(item);
        self.appendOwned(item);
    }

    /// Replaces one initialized position. The buffer takes ownership of
    /// `item`, and releases the former value through the buffer's release
    /// domain.
    pub fn replaceOwned(self: *OwnedValueBuffer, index: usize, item: Value) void {
        switch (self.*) {
            .building => |*building| {
                std.debug.assert(index < building.builder.len());
                const previous = building.builder.items()[index];
                building.builder.items()[index] = item;
                building.domain.releaseValue(previous);
            },
            .moved => unreachable,
        }
    }

    pub fn takeList(self: *OwnedValueBuffer) Value {
        return switch (self.*) {
            .building => |*building| result: {
                const result: Value = .{ .list = building.builder.finish() };
                self.* = .moved;
                break :result result;
            },
            .moved => unreachable,
        };
    }

    pub fn take(self: *OwnedValueBuffer) OwnedValueBuffer {
        return switch (self.*) {
            .building => |building| result: {
                self.* = .moved;
                break :result .{ .building = building };
            },
            .moved => unreachable,
        };
    }

    pub fn deinit(self: *OwnedValueBuffer) void {
        switch (self.*) {
            .building => |*building| building.builder.retirePartial(building.domain),
            .moved => {},
        }
        self.* = .moved;
    }
};

/// Owned storage for an unknown number of values, which never move. The
/// values are stored in fixed-size heap chunks, and each chunk is a generic
/// spine that refers to the previous chunk. Therefore abandoning the chain
/// retires one list, and the release domain then walks every earlier chunk
/// within its normal budget. Other metadata may keep borrowed copies of the
/// values.
pub const OwnedValueChain = union(enum) {
    building: struct {
        domain: *ReleaseDomain,
        builder: ListBuilder(.generic_spine),
    },
    moved,

    const chunk_capacity = 257;

    pub fn init(domain: *ReleaseDomain) error{OutOfMemory}!OwnedValueChain {
        return .{ .building = .{
            .domain = domain,
            .builder = try ListBuilder(.generic_spine).init(domain.allocator, 0, chunk_capacity),
        } };
    }

    /// Appends `item`. Takes ownership of `item` on success and on
    /// allocation failure.
    pub fn appendOwned(self: *OwnedValueChain, item: Value) error{OutOfMemory}!void {
        switch (self.*) {
            .building => |*building| {
                var index = building.builder.len();
                if (index == chunk_capacity) {
                    var next = ListBuilder(.generic_spine).init(
                        building.domain.allocator,
                        1,
                        chunk_capacity,
                    ) catch {
                        building.domain.releaseValue(item);
                        return error.OutOfMemory;
                    };
                    next.items()[0] = .{ .list = building.builder.finish() };
                    building.builder = next;
                    index = 1;
                }
                building.builder.items()[index] = item;
                building.builder.setLen(index + 1);
            },
            .moved => unreachable,
        }
    }

    pub fn appendBorrowed(self: *OwnedValueChain, item: Value) error{OutOfMemory}!void {
        retainValue(item);
        return self.appendOwned(item);
    }

    pub fn deinit(self: *OwnedValueChain) void {
        switch (self.*) {
            .building => |*building| building.builder.retirePartial(building.domain),
            .moved => {},
        }
        self.* = .moved;
    }
};

/// Whether the object holds no references and needs no retirement hook. A
/// leaf list holds unboxed elements and no references, and a leaf list
/// without code provenance has no retirement hook. Therefore destroying such
/// a list is a single step.
fn ownsNoReferences(header: *const Header) bool {
    return switch (kind(header)) {
        .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => objectConst(header).provenance_namespace == .none,
        .generic_spine, .dict, .task, .port, .address => false,
    };
}

/// Frees an object and what it owns directly. A list is one block; the other
/// kinds keep their storage in a separate allocation behind `payload`.
fn destroyObject(allocator: std.mem.Allocator, header: *Header) void {
    switch (kind(header)) {
        inline .generic_spine,
        .leaf_u8,
        .leaf_i64,
        .leaf_f64,
        .leaf_char1,
        .leaf_char2,
        .leaf_char4,
        => |list_kind| freeListObject(LeafElement(list_kind), allocator, object(header)),
        .dict, .task, .port, .address => {
            freeStorage(allocator, header);
            allocator.destroy(object(header));
        },
    }
}

fn freeStorage(allocator: std.mem.Allocator, header: *Header) void {
    const obj = object(header);
    switch (kind(header)) {
        .generic_spine, .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => unreachable,
        .dict => {
            const storage: *DictStorage = @constCast(dictStorageConst(@ptrCast(@alignCast(header))));
            switch (storage.*) {
                .initializing => {},
                .ready => |ready| if (ready.index) |index| allocator.free(index),
            }
            allocator.destroy(storage);
        },
        .task => {
            const storage: *TaskStorage = @constCast(taskStorage(@ptrCast(@alignCast(header))));
            allocator.destroy(storage);
        },
        .port => {
            const storage: *PortStorage = @constCast(portStorage(@ptrCast(@alignCast(header))));
            allocator.destroy(storage);
        },
        .address => {
            const storage: *AddressStorage = @constCast(addressStorage(@ptrCast(@alignCast(header))));
            allocator.destroy(storage);
        },
    }
    obj.payload = null;
    obj.capacity = 0;
}
