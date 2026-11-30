//! Publishes immutable snapshots to concurrent readers, and decides when a
//! superseded snapshot can be reclaimed.
//!
//! A lease is the only public way to obtain a pointer to a snapshot that the
//! caller may traverse. The owner of the publisher (the registry) remains
//! responsible for keeping snapshot contents alive and for reclaiming them,
//! because that work must run through the owner's bounded cursors and its
//! release domain.
//!
//! Reclamation uses epochs. As a result, the delay before a snapshot is
//! reclaimed is bounded by the lengths of readers, and reclamation never
//! needs a moment when there are no readers at all. The readers that delay a
//! snapshot are all readers counted under its epoch, not only the readers
//! that hold it.
//!
//! What the structure holds: there are two epochs, and one of them is
//! current. Each epoch has a reader count. The owner keeps two lists of
//! superseded snapshots:
//!
//! - `pending` holds the snapshots superseded since the last epoch flip. The
//!   owner stores this list.
//! - `draining` holds the snapshots superseded before the last epoch flip.
//!   The publisher stores this list.
//!
//! Who writes and who reads: a reader increments the count of the epoch that
//! it loads as current, and decrements the same count when it leaves. The
//! owner publishes and calls `flipEpoch` only while it holds its writer lock.
//! `flipEpoch` flips the epoch only when the epoch it flips to has no
//! readers. When it flips, it returns `draining` for reclamation and stores
//! `pending` as the new `draining`.
//!
//! The invariant: a snapshot that was superseded while epoch E was current
//! is reclaimed only by the second epoch flip after it was superseded. The
//! first of those flips is away from E, and the second is back to E.
//!
//! Why no reader still holds a reclaimed snapshot: a reader performs these
//! operations in order.
//!
//! 1. The reader loads the current epoch, e.
//! 2. The reader increments the reader count of e.
//! 3. The reader loads the current snapshot pointer.
//!
//! Suppose that the reader holds snapshot S. The reader loaded the pointer
//! to S before S was superseded, so the reader's increment came before S was
//! superseded. Publication and epoch flips both happen under the owner's
//! writer lock. Therefore both of the flips that lead to the reclamation of
//! S load the reader counts after S was superseded, and so after the
//! reader's increment. Of any two consecutive flips, one is a flip to the
//! reader's epoch e. That flip loads the count of e and finds it nonzero
//! until the reader leaves, so the flip cannot happen while the reader holds
//! S.
//!
//! A reader may increment the count of an epoch that stopped being current
//! after step 1. This is safe, because the reader only delays the next flip
//! back to that epoch, as any reader of that epoch does.
//!
//! Why every atomic operation here is sequentially consistent: the proof
//! relies on two pairs of operations, and each pair is a store followed by a
//! load of a different atomic.
//!
//! 1. A reader increments its epoch's count, and then loads the snapshot
//!    pointer.
//! 2. A writer stores a new snapshot pointer, and then an epoch flip loads
//!    the reader counts.
//!
//! Sequential consistency places all four operations in one total order. In
//! that order, either the reader's load comes after the writer's store, so
//! the reader loads the new snapshot, or the flip's load comes after the
//! reader's increment, so the flip loads a nonzero count.
const std = @import("std");

pub fn Publisher(comptime T: type) type {
    return struct {
        const Self = @This();

        current: std.atomic.Value(?*T),
        /// The current epoch: the epoch whose count a new reader increments.
        /// Only `flipEpoch` writes it, under the owner's writer lock.
        epoch: std.atomic.Value(u8) = .init(0),
        readers: [2]std.atomic.Value(u32) = .{ .init(0), .init(0) },
        /// The snapshots superseded before the last flip, while the epoch
        /// that is now not current was current. Only `flipEpoch` and
        /// teardown write it, and it is read only under the owner's writer
        /// lock or during teardown.
        draining_list: ?*T = null,

        /// A registered reader that holds no snapshot. No snapshot that is
        /// superseded after the reader enters is reclaimed before the reader
        /// leaves.
        pub const Reader = struct {
            epoch: u8,
        };

        pub const Lease = struct {
            publisher: *const Self,
            snapshot: ?*const T,
            reader: Reader,
            active: bool = true,

            /// Ends the lease. Returns true if this reader was the last
            /// reader of its epoch. In that case, the caller must flip the
            /// epoch under its writer lock, and then, after it releases that
            /// lock, reclaim the list that `flipEpoch` returned.
            pub fn deinit(self: *Lease) bool {
                std.debug.assert(self.active);
                self.active = false;
                const emptied = self.publisher.leave(self.reader);
                self.* = undefined;
                return emptied;
            }
        };

        pub fn init(initial: ?*T) Self {
            return .{ .current = .init(initial) };
        }

        /// Registers a reader by incrementing the count of the epoch that it
        /// loads as current. The epoch is not loaded a second time, because
        /// the proof at the top of this file does not need it.
        pub fn enter(self: *const Self) Reader {
            const mutable = @constCast(self);
            const epoch = mutable.epoch.load(.seq_cst);
            const old = mutable.readers[epoch].fetchAdd(1, .seq_cst);
            std.debug.assert(old != std.math.maxInt(u32));
            return .{ .epoch = epoch };
        }

        /// Ends a reader. Returns true if this reader was the last reader of
        /// its epoch. In that case, the caller has the same duties as after
        /// `Lease.deinit` returns true.
        pub fn leave(self: *const Self, reader: Reader) bool {
            const old = @constCast(self).readers[reader.epoch].fetchSub(1, .seq_cst);
            std.debug.assert(old != 0);
            return old == 1;
        }

        pub fn acquire(self: *const Self) Lease {
            const reader = self.enter();
            return .{
                .publisher = self,
                .reader = reader,
                .snapshot = self.current.load(.seq_cst),
            };
        }

        /// Makes `next` the current snapshot. The caller must hold the
        /// owner's writer lock, and must have checked that the current
        /// snapshot is the one it expected.
        pub fn publish(self: *Self, next: ?*T) void {
            self.current.store(next, .seq_cst);
        }

        pub fn isCurrent(self: *const Self, expected: ?*const T) bool {
            return self.current.load(.seq_cst) == @constCast(expected);
        }

        /// Returns the current snapshot without registering a reader. Only
        /// the owner may call it, for reclamation under its writer lock and
        /// for final teardown.
        pub fn currentOwned(self: *const Self) ?*T {
            return self.current.load(.seq_cst);
        }

        /// Whether the epoch that `flipEpoch` would flip to has no readers.
        /// The caller must hold the owner's writer lock.
        pub fn mayFlipEpoch(self: *const Self) bool {
            const other = 1 - self.epoch.load(.seq_cst);
            return self.readers[other].load(.seq_cst) == 0;
        }

        /// Flips the epoch, stores `pending` as the draining list, and
        /// returns the previous draining list, which no reader holds any
        /// more. `pending` holds what the owner has superseded since the last
        /// flip. The caller must hold the owner's writer lock, and
        /// `mayFlipEpoch` must have returned true under the same lock.
        ///
        /// This function does not load the reader count a second time. A
        /// reader that loaded the epoch before the last flip may increment
        /// the count of the epoch flipped to at any moment, and the proof at
        /// the top of this file allows that.
        pub fn flipEpoch(self: *Self, pending: ?*T) ?*T {
            const epoch = self.epoch.load(.seq_cst);
            const reclaimable = self.draining_list;
            self.draining_list = pending;
            self.epoch.store(1 - epoch, .seq_cst);
            return reclaimable;
        }

        /// Whether the draining list is nonempty. The caller must hold the
        /// owner's writer lock.
        pub fn draining(self: *const Self) bool {
            return self.draining_list != null;
        }

        /// Removes and returns the draining list. Only final teardown calls
        /// it, after no reader remains.
        pub fn takeDraining(self: *Self) ?*T {
            defer self.draining_list = null;
            return self.draining_list;
        }

        pub fn quiescent(self: *const Self) bool {
            return self.readers[0].load(.seq_cst) == 0 and self.readers[1].load(.seq_cst) == 0;
        }
    };
}
