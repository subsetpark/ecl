//! Shared typed code for monomorphic kernels over flat leaves.
//!
//! The file holds three main pieces:
//!
//!   * `FlatCursor`: an absolute logical position, and the rule for choosing
//!     the next half-open range. A range is bounded by the caller's remaining
//!     kernel budget and by the kernel quantum, and it is charged before it
//!     runs. As a result, an incomplete operation yields once at a range
//!     boundary rather than once per element.
//!   * `Block` and the fault protocol: a bounded staging block with one fault
//!     flag. A block that faults is replayed through the same scalar semantics
//!     that the generic path uses, so the reported index, kind, message, and
//!     data are the scalar path's. Nothing is stored until a block is known to
//!     be free of faults. This rule lets a result share an input's buffer
//!     without destroying the input values that the replay needs.
//!   * The loop families (`InfallibleFamily`, `CheckedFamily`, and
//!     `VectorFamily`): comptime loop generators. Each family is instantiated
//!     once per triple of left element, right element, and output element
//!     types, with the operation's body inlined. As a result, the loop that
//!     the CPU runs contains no switch on representation.
//!
//! This file deliberately imports only the heap capabilities and
//! `kernel_support`. `list.atUnchecked` and `OwnedValueBuffer` belong to the
//! boxed path, and a typed loop that could call them would not be a typed
//! loop.
const std = @import("std");
const heap = @import("heap.zig");
const support = @import("kernel_support.zig");

const MachineError = support.MachineError;
const Fiber = support.Fiber;

/// One half-open range of logical element positions.
pub const Chunk = struct {
    start: usize,
    end: usize,

    pub fn len(self: Chunk) usize {
        return self.end - self.start;
    }
};

/// The staging block size. The block is small enough to fit on the native
/// stack and to keep a faulting replay short. It is also large enough that the
/// per-block bookkeeping costs little compared with the loop body.
pub const block_size: usize = 256;

/// A character result of exact width, where the width is chosen after a
/// bounded profiling pass. Text kernels and arithmetic kernels share this type,
/// so that width selection and narrowing stores have one implementation. The
/// union switch happens once per block, and each copy loop is monomorphic.
pub const CodepointWriter = union(enum) {
    char1: heap.LeafWriter(.leaf_char1),
    char2: heap.LeafWriter(.leaf_char2),
    char4: heap.LeafWriter(.leaf_char4),

    pub const owned_disposal: heap.OwnedDisposal = .retire;

    pub fn init(
        allocator: std.mem.Allocator,
        length: usize,
        max_codepoint: u32,
    ) error{OutOfMemory}!CodepointWriter {
        if (max_codepoint <= std.math.maxInt(u8)) return .{ .char1 = try .init(allocator, length) };
        if (max_codepoint <= std.math.maxInt(u16)) return .{ .char2 = try .init(allocator, length) };
        return .{ .char4 = try .init(allocator, length) };
    }

    pub fn writeCodepoints(self: *CodepointWriter, offset: usize, source: []const u32) void {
        std.debug.assert(source.len <= block_size);
        switch (self.*) {
            .char1 => |*writer| {
                var block: [block_size]u8 = undefined;
                for (source, block[0..source.len]) |codepoint, *out| out.* = @intCast(codepoint);
                writer.writeRange(offset, block[0..source.len]);
            },
            .char2 => |*writer| {
                var block: [block_size]u16 = undefined;
                for (source, block[0..source.len]) |codepoint, *out| out.* = @intCast(codepoint);
                writer.writeRange(offset, block[0..source.len]);
            },
            .char4 => |*writer| writer.writeRange(offset, source),
        }
    }

    pub fn finish(self: *CodepointWriter) heap.Value {
        return switch (self.*) {
            inline else => |*writer| writer.finish(),
        };
    }

    pub fn retire(self: *CodepointWriter, releases: *heap.ReleaseDomain) void {
        switch (self.*) {
            inline else => |*writer| writer.retirePartial(releases),
        }
    }
};

/// Returns the next range without charging the budget, so that the rule can
/// be tested in isolation. Returns null exactly when the operation is complete.
///
/// The range always holds at least one element. A zero-length range would let
/// a cursor loop without progress when the interval is exhausted, because
/// charging a range is what resets the interval.
pub fn planRange(index: usize, length: usize, remaining: usize, quantum: usize) ?Chunk {
    std.debug.assert(index <= length);
    std.debug.assert(quantum != 0);
    if (index == length) return null;
    const available = length - index;
    const budget = @max(@min(remaining, quantum), 1);
    const count = @min(available, budget);
    return .{ .start = index, .end = index + count };
}

/// An absolute position in one typed operation. A cursor holds the absolute
/// index rather than an index local to one range. As a result, a fault reports
/// a logical index, and a resumed operation cannot silently restart an
/// interval.
pub const FlatCursor = struct {
    index: usize = 0,
    length: usize,

    pub fn init(length: usize) FlatCursor {
        return .{ .length = length };
    }

    pub fn complete(self: *const FlatCursor) bool {
        return self.index == self.length;
    }

    /// Reserves and charges the next range, or returns null when the
    /// operation is complete. The charge goes to the fiber's single kernel
    /// budget. When that budget is refilled at the interval boundary, the
    /// refill checks for cancellation, so cancellation appears here as an
    /// error rather than as a missed check. Element accounting is deliberately
    /// conservative: a copied or gathered element is charged like a computed
    /// one.
    pub fn nextRange(self: *FlatCursor, fiber: *Fiber) MachineError!?Chunk {
        const plan = planRange(
            self.index,
            self.length,
            fiber.remainingKernelBudget(),
            support.poll_quantum,
        ) orelse return null;
        try fiber.advanceKernel(plan.len());
        self.index = plan.end;
        return plan;
    }
};

/// Returns a bounded block of staged results. A checked producer returns
/// whether it completed as a separate status (`CheckedStatus`), rather than
/// encoding that in this storage.
pub fn Block(comptime Element: type) type {
    return struct {
        const Self = @This();

        items: [block_size]Element,
        len: usize = 0,

        pub fn init() Self {
            // SAFETY: `len` starts at zero, and every producer initializes the
            // complete visible prefix before increasing it.
            return .{ .items = undefined };
        }
        pub fn reset(self: *Self) void {
            self.len = 0;
        }

        pub fn written(self: *const Self) []const Element {
            return self.items[0..self.len];
        }
    };
}

pub const CheckedStatus = enum { clean, faulted };

/// Where a checked vector loop writes. Nothing reads a fresh buffer until the
/// result is finished, so a block may be stored there before its faults are
/// known. A buffer that is also an operand holds the input value at every
/// position not yet stored.
pub const Placement = enum { fresh, over_operands };

/// How a checked vector range ended. `faulted` holds the first position that a
/// replay must scan, which is also the first position whose operands still
/// hold the input values. For a fresh output, that position is the range
/// start. For an output written over its operands, it is the start of the
/// first faulting vector.
pub const CheckedOutcome = union(enum) { clean, faulted: usize };

// The loop families below are `inline`. A numeric kernel and a scalar program
// block run the same instantiation, and each of them must have the loop
// compiled into its own range loop, as happens when it is the only caller.

/// Returns monomorphic loops for operations whose element types prove that
/// they cannot fault.
pub fn InfallibleFamily(comptime Left: type, comptime Right: type, comptime Out: type) type {
    return struct {
        pub const Staging = Block(Out);

        /// Computes leaf x leaf over one range. Both slices are indexed by the
        /// absolute logical position, so a resumed range reads the same
        /// elements that a fault replay would.
        pub inline fn binary(
            comptime body: fn (Left, Right) Out,
            left: []const Left,
            right: []const Right,
            range: Chunk,
            block: *Staging,
        ) void {
            block.reset();
            std.debug.assert(range.len() <= block_size);
            std.debug.assert(range.end <= left.len and range.end <= right.len);
            for (range.start..range.end) |index| {
                block.items[index - range.start] = body(left[index], right[index]);
            }
            block.len = range.len();
        }

        /// Computes leaf x scalar over one range. The scalar operand remains
        /// one value: the loop reads it from a register at stride zero and
        /// does not build a broadcast vector.
        pub inline fn binaryScalarRight(
            comptime body: fn (Left, Right) Out,
            left: []const Left,
            right: Right,
            range: Chunk,
            block: *Staging,
        ) void {
            block.reset();
            std.debug.assert(range.len() <= block_size);
            std.debug.assert(range.end <= left.len);
            for (range.start..range.end) |index| {
                block.items[index - range.start] = body(left[index], right);
            }
            block.len = range.len();
        }

        /// Computes scalar x leaf over one range. Operand order is preserved,
        /// because not all operations are commutative.
        pub inline fn binaryScalarLeft(
            comptime body: fn (Left, Right) Out,
            left: Left,
            right: []const Right,
            range: Chunk,
            block: *Staging,
        ) void {
            block.reset();
            std.debug.assert(range.len() <= block_size);
            std.debug.assert(range.end <= right.len);
            for (range.start..range.end) |index| {
                block.items[index - range.start] = body(left, right[index]);
            }
            block.len = range.len();
        }

        pub inline fn unary(
            comptime body: fn (Left) Out,
            operand: []const Left,
            range: Chunk,
            block: *Staging,
        ) void {
            block.reset();
            std.debug.assert(range.len() <= block_size);
            std.debug.assert(range.end <= operand.len);
            for (range.start..range.end) |index| {
                block.items[index - range.start] = body(operand[index]);
            }
            block.len = range.len();
        }
    };
}

/// Returns checked loops for operations that are classified as scalar. When
/// the body fails, the loop returns before the staged prefix can be stored,
/// and the caller replays the original inputs to produce the diagnostic.
pub fn CheckedFamily(comptime Left: type, comptime Right: type, comptime Out: type) type {
    return struct {
        pub const Staging = Block(Out);
        const Fault = error{Fault};

        pub inline fn binary(
            comptime body: fn (Left, Right) Fault!Out,
            left: []const Left,
            right: []const Right,
            range: Chunk,
            block: *Staging,
        ) CheckedStatus {
            block.reset();
            std.debug.assert(range.len() <= block_size);
            std.debug.assert(range.end <= left.len and range.end <= right.len);
            for (range.start..range.end) |index| {
                block.items[index - range.start] = body(left[index], right[index]) catch return .faulted;
            }
            block.len = range.len();
            return .clean;
        }

        pub inline fn binaryScalarRight(
            comptime body: fn (Left, Right) Fault!Out,
            left: []const Left,
            right: Right,
            range: Chunk,
            block: *Staging,
        ) CheckedStatus {
            block.reset();
            std.debug.assert(range.len() <= block_size);
            std.debug.assert(range.end <= left.len);
            for (range.start..range.end) |index| {
                block.items[index - range.start] = body(left[index], right) catch return .faulted;
            }
            block.len = range.len();
            return .clean;
        }

        pub inline fn binaryScalarLeft(
            comptime body: fn (Left, Right) Fault!Out,
            left: Left,
            right: []const Right,
            range: Chunk,
            block: *Staging,
        ) CheckedStatus {
            block.reset();
            std.debug.assert(range.len() <= block_size);
            std.debug.assert(range.end <= right.len);
            for (range.start..range.end) |index| {
                block.items[index - range.start] = body(left, right[index]) catch return .faulted;
            }
            block.len = range.len();
            return .clean;
        }

        pub inline fn unary(
            comptime body: fn (Left) Fault!Out,
            operand: []const Left,
            range: Chunk,
            block: *Staging,
        ) CheckedStatus {
            block.reset();
            std.debug.assert(range.len() <= block_size);
            std.debug.assert(range.end <= operand.len);
            for (range.start..range.end) |index| {
                block.items[index - range.start] = body(operand[index]) catch return .faulted;
            }
            block.len = range.len();
            return .clean;
        }
    };
}

/// One vector result, together with a mask of exactly the lanes that the
/// scalar body rejects. The hot loop can therefore test the mask once per
/// block, and the scalar replay of a flagged block is certain to find its
/// fault.
///
/// Each lane of the mask is all ones or zero, in an integer as wide as
/// `MaskLane`, which is the shape that a vector compare produces. A
/// `@Vector(lanes, bool)` passed across the body's boundary is lowered on x86
/// to a packed bitmask and then expanded again, which costs more than the
/// arithmetic it guards.
pub fn MaskedVector(comptime Element: type, comptime MaskLane: type, comptime lanes: comptime_int) type {
    return struct {
        values: @Vector(lanes, Element),
        faults: @Vector(lanes, MaskLane),
    };
}

/// Returns explicit vector loops for a pair of inputs of the same width. Full
/// vectors use the target's suggested width, and the scalar body handles the
/// bounded tail.
///
/// Each loop writes one range into `dest`, exactly `range.len()` elements.
/// `dest` is the output's own range, which may also be an operand's storage.
/// A loop therefore reads every operand at a position before it stores that
/// position.
pub fn VectorFamily(
    comptime Left: type,
    comptime Right: type,
    comptime Out: type,
    comptime lanes: comptime_int,
) type {
    return struct {
        pub const Staging = Block(Out);
        const LeftVector = @Vector(lanes, Left);
        const RightVector = @Vector(lanes, Right);
        const OutVector = @Vector(lanes, Out);
        const FaultMask = @Vector(lanes, bool);
        const MaskLane = @Int(.unsigned, @bitSizeOf(Left));
        const LaneMask = @Vector(lanes, MaskLane);
        pub const Masked = MaskedVector(Out, MaskLane, lanes);

        /// Returns a lane condition in the mask shape that `Masked` holds.
        pub fn mask(condition: FaultMask) LaneMask {
            const none: LaneMask = @splat(0);
            const all: LaneMask = @splat(std.math.maxInt(MaskLane));
            return @select(MaskLane, condition, all, none);
        }
        const Fault = error{Fault};

        /// The two bodies of a checked operation. `vector` masks exactly the
        /// lanes that `scalar` rejects. This is required because a block
        /// marked as faulted is replayed through `scalar`, which defines the
        /// correct result and must then find the fault. In a unary family,
        /// the bodies take one operand.
        pub const Checked = if (Right == void) struct {
            vector: fn (LeftVector) Masked,
            scalar: fn (Left) Fault!Out,
        } else struct {
            vector: fn (LeftVector, RightVector) Masked,
            scalar: fn (Left, Right) Fault!Out,
        };

        inline fn storeVector(dest: []Out, offset: usize, values: OutVector) void {
            dest[offset..][0..lanes].* = values;
        }

        /// The number of vectors that a loop handles per iteration. Writing out
        /// a group lets the target pair its loads and stores and pay for loop
        /// control once per group. With one vector per iteration, the loop ran
        /// at about half the bandwidth.
        const unroll = 4;

        /// Calls `step.visit` with the offset of each of `vectors` whole
        /// vectors, in order, `unroll` at a time and then the rest.
        inline fn forEachVector(vectors: usize, step: anytype) void {
            const grouped = vectors / unroll * unroll;
            var vector: usize = 0;
            while (vector != grouped) : (vector += unroll) {
                inline for (0..unroll) |member| step.visit((vector + member) * lanes);
            }
            while (vector != vectors) : (vector += 1) step.visit(vector * lanes);
        }

        const LeafLeaf = struct {
            left: []const Left,
            right: []const Right,

            fn vectors(self: LeafLeaf, index: usize) struct { LeftVector, RightVector } {
                return .{ self.left[index..][0..lanes].*, self.right[index..][0..lanes].* };
            }

            fn scalars(self: LeafLeaf, index: usize) struct { Left, Right } {
                return .{ self.left[index], self.right[index] };
            }
        };

        const LeafOnly = struct {
            operand: []const Left,

            fn vectors(self: LeafOnly, index: usize) struct { LeftVector } {
                return .{self.operand[index..][0..lanes].*};
            }

            fn scalars(self: LeafOnly, index: usize) struct { Left } {
                return .{self.operand[index]};
            }
        };

        const LeafScalar = struct {
            left: []const Left,
            right: Right,
            broadcast: RightVector,

            fn vectors(self: LeafScalar, index: usize) struct { LeftVector, RightVector } {
                return .{ self.left[index..][0..lanes].*, self.broadcast };
            }

            fn scalars(self: LeafScalar, index: usize) struct { Left, Right } {
                return .{ self.left[index], self.right };
            }
        };

        const ScalarLeaf = struct {
            left: Left,
            right: []const Right,
            broadcast: LeftVector,

            fn vectors(self: ScalarLeaf, index: usize) struct { LeftVector, RightVector } {
                return .{ self.broadcast, self.right[index..][0..lanes].* };
            }

            fn scalars(self: ScalarLeaf, index: usize) struct { Left, Right } {
                return .{ self.left, self.right[index] };
            }
        };

        inline fn infallibleRange(
            comptime vector_body: anytype,
            comptime scalar_body: anytype,
            source: anytype,
            range: Chunk,
            dest: []Out,
        ) void {
            std.debug.assert(dest.len == range.len());
            const vector_end = range.start + range.len() / lanes * lanes;
            const Step = struct {
                source: @TypeOf(source),
                start: usize,
                dest: []Out,
                inline fn visit(self: @This(), offset: usize) void {
                    storeVector(self.dest, offset, @call(.auto, vector_body, self.source.vectors(self.start + offset)));
                }
            };
            forEachVector(range.len() / lanes, Step{ .source = source, .start = range.start, .dest = dest });
            for (vector_end..range.end) |index| {
                dest[index - range.start] = @call(.auto, scalar_body, source.scalars(index));
            }
        }

        /// Runs a checked operation over one range. For a fresh output, the
        /// function accumulates the fault masks across the whole range and
        /// reduces them once, instead of reducing and branching on every
        /// vector. For an output over its operands, a vector is stored only
        /// after it is known to be free of faults, so a fault leaves the input
        /// intact from that vector onward.
        inline fn checkedRange(
            comptime placement: Placement,
            comptime body: Checked,
            source: anytype,
            range: Chunk,
            dest: []Out,
        ) CheckedOutcome {
            std.debug.assert(dest.len == range.len());
            if (placement == .over_operands) return checkedOverOperands(body, source, range, dest);
            // Counting whole vectors keeps one induction variable. Stepping an
            // index by `lanes` against `index + lanes <= end` kept two, and the
            // loop control then cost more than the arithmetic.
            const vectors = range.len() / lanes;
            const vector_end = range.start + vectors * lanes;
            var suspect: LaneMask = @splat(0);
            const Step = struct {
                source: @TypeOf(source),
                start: usize,
                dest: []Out,
                suspect: *LaneMask,
                inline fn visit(self: @This(), offset: usize) void {
                    const result = @call(.auto, body.vector, self.source.vectors(self.start + offset));
                    self.suspect.* |= result.faults;
                    storeVector(self.dest, offset, result.values);
                }
            };
            forEachVector(vectors, Step{ .source = source, .start = range.start, .dest = dest, .suspect = &suspect });
            for (vector_end..range.end) |index| {
                dest[index - range.start] = @call(.auto, body.scalar, source.scalars(index)) catch return .{ .faulted = range.start };
            }
            return if (@reduce(.Or, suspect) == 0) .clean else .{ .faulted = range.start };
        }

        /// The number of vectors computed before one mask test, for a buffer
        /// written in place. The vectors stay in registers until the group is
        /// known to be free of faults. Testing every vector separately cost
        /// more than its arithmetic.
        const over_operands_group = 8;

        inline fn checkedOverOperands(comptime body: Checked, source: anytype, range: Chunk, dest: []Out) CheckedOutcome {
            const group_width = over_operands_group * lanes;
            const groups = range.len() / group_width;
            const vectors = range.len() / lanes;
            const vector_end = range.start + vectors * lanes;
            for (0..groups) |group| {
                const base = group * group_width;
                var values: [over_operands_group]OutVector = undefined;
                var faults: [over_operands_group]LaneMask = undefined;
                var suspect: LaneMask = @splat(0);
                inline for (0..over_operands_group) |member| {
                    const result = @call(.auto, body.vector, source.vectors(range.start + base + member * lanes));
                    values[member] = result.values;
                    faults[member] = result.faults;
                    suspect |= result.faults;
                }
                if (@reduce(.Or, suspect) != 0) {
                    for (0..over_operands_group) |member| {
                        const offset = base + member * lanes;
                        if (@reduce(.Or, faults[member]) != 0) return .{ .faulted = range.start + offset };
                        storeVector(dest, offset, values[member]);
                    }
                    continue;
                }
                inline for (0..over_operands_group) |member| storeVector(dest, base + member * lanes, values[member]);
            }
            for (groups * over_operands_group..vectors) |vector| {
                const offset = vector * lanes;
                const result = @call(.auto, body.vector, source.vectors(range.start + offset));
                if (@reduce(.Or, result.faults) != 0) return .{ .faulted = range.start + offset };
                storeVector(dest, offset, result.values);
            }
            for (vector_end..range.end) |index| {
                dest[index - range.start] = @call(.auto, body.scalar, source.scalars(index)) catch return .{ .faulted = index };
            }
            return .clean;
        }

        pub inline fn binary(
            comptime vector_body: fn (LeftVector, RightVector) OutVector,
            comptime scalar_body: fn (Left, Right) Out,
            left: []const Left,
            right: []const Right,
            range: Chunk,
            dest: []Out,
        ) void {
            std.debug.assert(range.end <= left.len and range.end <= right.len);
            infallibleRange(vector_body, scalar_body, LeafLeaf{ .left = left, .right = right }, range, dest);
        }

        pub inline fn binaryScalarRight(
            comptime vector_body: fn (LeftVector, RightVector) OutVector,
            comptime scalar_body: fn (Left, Right) Out,
            left: []const Left,
            right: Right,
            range: Chunk,
            dest: []Out,
        ) void {
            std.debug.assert(range.end <= left.len);
            const source: LeafScalar = .{ .left = left, .right = right, .broadcast = @splat(right) };
            infallibleRange(vector_body, scalar_body, source, range, dest);
        }

        pub inline fn binaryScalarLeft(
            comptime vector_body: fn (LeftVector, RightVector) OutVector,
            comptime scalar_body: fn (Left, Right) Out,
            left: Left,
            right: []const Right,
            range: Chunk,
            dest: []Out,
        ) void {
            std.debug.assert(range.end <= right.len);
            const source: ScalarLeaf = .{ .left = left, .right = right, .broadcast = @splat(left) };
            infallibleRange(vector_body, scalar_body, source, range, dest);
        }

        pub inline fn checkedBinary(
            comptime body: Checked,
            placement: Placement,
            left: []const Left,
            right: []const Right,
            range: Chunk,
            dest: []Out,
        ) CheckedOutcome {
            std.debug.assert(range.end <= left.len and range.end <= right.len);
            const source: LeafLeaf = .{ .left = left, .right = right };
            return switch (placement) {
                inline else => |selected| checkedRange(selected, body, source, range, dest),
            };
        }

        pub inline fn checkedBinaryScalarRight(
            comptime body: Checked,
            placement: Placement,
            left: []const Left,
            right: Right,
            range: Chunk,
            dest: []Out,
        ) CheckedOutcome {
            std.debug.assert(range.end <= left.len);
            const source: LeafScalar = .{ .left = left, .right = right, .broadcast = @splat(right) };
            return switch (placement) {
                inline else => |selected| checkedRange(selected, body, source, range, dest),
            };
        }

        pub inline fn checkedBinaryScalarLeft(
            comptime body: Checked,
            placement: Placement,
            left: Left,
            right: []const Right,
            range: Chunk,
            dest: []Out,
        ) CheckedOutcome {
            std.debug.assert(range.end <= right.len);
            const source: ScalarLeaf = .{ .left = left, .right = right, .broadcast = @splat(left) };
            return switch (placement) {
                inline else => |selected| checkedRange(selected, body, source, range, dest),
            };
        }

        pub inline fn unary(
            comptime vector_body: fn (LeftVector) OutVector,
            comptime scalar_body: fn (Left) Out,
            operand: []const Left,
            range: Chunk,
            dest: []Out,
        ) void {
            std.debug.assert(range.end <= operand.len);
            infallibleRange(vector_body, scalar_body, LeafOnly{ .operand = operand }, range, dest);
        }

        pub inline fn checkedUnary(
            comptime body: Checked,
            placement: Placement,
            operand: []const Left,
            range: Chunk,
            dest: []Out,
        ) CheckedOutcome {
            std.debug.assert(range.end <= operand.len);
            const source: LeafOnly = .{ .operand = operand };
            return switch (placement) {
                inline else => |selected| checkedRange(selected, body, source, range, dest),
            };
        }
    };
}

/// Returns the part of `range` that starts at `offset` and holds at most one
/// block. Staging is bounded by the block size, so a range longer than one
/// block runs one block at a time within the same charged range.
pub fn blockRange(range: Chunk, offset: usize) Chunk {
    std.debug.assert(offset <= range.len());
    const start = range.start + offset;
    const end = @min(start + block_size, range.end);
    return .{ .start = start, .end = end };
}

/// The reason an index cannot select from a collection, and the index's
/// position.
pub const IndexFault = struct {
    kind: enum { negative, out_of_bounds },
    position: usize,
};

/// Copies `items` into `out`, which may overlap `items` in either direction.
/// The function copies 64 bytes per iteration, and it performs every load of
/// an iteration before that iteration's stores. A plain `@memmove` of a long
/// run calls compiler_rt, whose loop LLVM 22 (Zig 0.17.1) compiles to one
/// 16-byte vector per iteration. The function therefore copies long runs
/// itself, and it uses `@memmove` only for short runs and for the tail.
pub fn moveBytes(out: []u8, items: []const u8) void {
    std.debug.assert(out.len == items.len);
    const len = items.len;
    const Lane = @Vector(16, u8);
    const trip = 64;
    if (len < trip) return @memmove(out, items);
    const destination = @intFromPtr(out.ptr);
    const source = @intFromPtr(items.ptr);
    if (destination == source) return;
    if (destination < source or destination >= source + len) {
        // Forward copy: each iteration stores only below the source bytes
        // that are still to be read.
        var at: usize = 0;
        while (at + trip <= len) : (at += trip) {
            var lanes: [4]Lane = undefined;
            inline for (0..4) |member| lanes[member] = items[at + member * 16 ..][0..16].*;
            inline for (0..4) |member| out[at + member * 16 ..][0..16].* = lanes[member];
        }
        @memmove(out[at..], items[at..]);
    } else {
        // Backward copy: the destination lies above the source, so the copy
        // starts from the end.
        var end = len;
        while (end >= trip) : (end -= trip) {
            const at = end - trip;
            var lanes: [4]Lane = undefined;
            inline for (0..4) |member| lanes[member] = items[at + member * 16 ..][0..16].*;
            inline for (0..4) |member| out[at + member * 16 ..][0..16].* = lanes[member];
        }
        @memmove(out[0..end], items[0..end]);
    }
}

test "moveBytes copies disjoint and overlapping runs in both directions" {
    var buffer: [1000]u8 = undefined;
    var expected: [1000]u8 = undefined;
    for ([_]usize{ 0, 1, 15, 63, 64, 65, 127, 128, 500, 900 }) |len| {
        for ([_][2]usize{ .{ 0, 100 }, .{ 100, 0 }, .{ 0, 1 }, .{ 1, 0 }, .{ 10, 47 }, .{ 47, 10 }, .{ 30, 30 } }) |pair| {
            if (pair[0] + len > buffer.len or pair[1] + len > buffer.len) continue;
            for (&buffer, 0..) |*byte, index| byte.* = @truncate(index *% 7 +% 3);
            expected = buffer;
            var shifted: [1000]u8 = undefined;
            @memcpy(shifted[0..len], buffer[pair[1]..][0..len]);
            @memcpy(expected[pair[0]..][0..len], shifted[0..len]);
            moveBytes(buffer[pair[0]..][0..len], buffer[pair[1]..][0..len]);
            try std.testing.expectEqualSlices(u8, &expected, &buffer);
        }
    }
}

/// Returns the fault of the first index in `indices` that is negative or not
/// below `count`, with its position in `indices`, or null when every index
/// selects an element. Read as an unsigned number, a negative index is also at
/// or above `count`. The common case therefore needs one vector compare per
/// lane group, folded into one flag. Only when the flag is set does the
/// function scan the indices again in order, so the reported fault is the
/// first one that a sequential check would find. A byte index cannot be out of
/// bounds for a collection longer than a byte's range, so the function then
/// returns null at once.
pub fn firstIndexFault(comptime Index: type, indices: []const Index, count: usize) ?IndexFault {
    comptime std.debug.assert(Index == u8 or Index == i64);
    if (Index == u8 and count > std.math.maxInt(u8)) return null;
    const Lane = if (Index == u8) u8 else u64;
    const limit: Lane = @intCast(count);
    const lanes = comptime std.simd.suggestVectorLength(Lane) orelse 1;
    const group = lanes * 4;
    const LaneVector = @Vector(lanes, Lane);
    const none: LaneVector = @splat(0);
    const all: LaneVector = @splat(std.math.maxInt(Lane));
    const bound: LaneVector = @splat(limit);
    var outside = none;
    var offset: usize = 0;
    while (offset + group <= indices.len) : (offset += group) {
        inline for (0..4) |member| {
            const lane_values: LaneVector = @bitCast(indices[offset + member * lanes ..][0..lanes].*);
            outside |= @select(Lane, lane_values >= bound, all, none);
        }
    }
    var flagged = @reduce(.Or, outside) != 0;
    for (indices[offset..]) |index| flagged = flagged or @as(Lane, @bitCast(index)) >= limit;
    if (!flagged) return null;
    for (indices, 0..) |index, position| {
        if (index < 0) return .{ .kind = .negative, .position = position };
        if (@as(Lane, @bitCast(index)) >= limit) return .{ .kind = .out_of_bounds, .position = position };
    }
    unreachable;
}

test "range planning bounds by budget quantum and remaining length" {
    // A complete operation plans nothing.
    try std.testing.expect(planRange(4, 4, 100, 100) == null);
    // The range length is the smallest of the remaining length, the budget,
    // and the quantum.
    try std.testing.expectEqual(Chunk{ .start = 0, .end = 3 }, planRange(0, 3, 100, 100).?);
    try std.testing.expectEqual(Chunk{ .start = 0, .end = 8 }, planRange(0, 100, 8, 100).?);
    try std.testing.expectEqual(Chunk{ .start = 0, .end = 5 }, planRange(0, 100, 8, 5).?);
    // Positions are absolute across the full input.
    try std.testing.expectEqual(Chunk{ .start = 90, .end = 100 }, planRange(90, 100, 32, 32).?);
    // An exhausted interval still produces a range of one element, because
    // charging that range resets the interval.
    try std.testing.expectEqual(Chunk{ .start = 0, .end = 1 }, planRange(0, 100, 0, 32).?);
    // The number of advances is ceil(n / budget), not O(n): 100 elements at
    // budget 8 take 13 advances.
    var cursor = FlatCursor.init(100);
    var advances: usize = 0;
    while (planRange(cursor.index, cursor.length, 8, 32)) |plan| : (advances += 1) {
        cursor.index = plan.end;
    }
    try std.testing.expectEqual(@as(usize, 13), advances);
    try std.testing.expect(cursor.complete());
}

test "infallible and checked blocks have distinct publication outcomes" {
    const Ints = InfallibleFamily(i64, i64, i64);
    const add = struct {
        fn body(left: i64, right: i64) i64 {
            return left + right;
        }
    }.body;
    var block = Ints.Staging.init();
    const left = [_]i64{ 1, 2, 3, 4 };
    const right = [_]i64{ 10, 20, 30, 40 };
    Ints.binary(add, &left, &right, .{ .start = 1, .end = 4 }, &block);
    try std.testing.expectEqualSlices(i64, &.{ 22, 33, 44 }, block.written());

    // A scalar operand is read without a broadcast buffer.
    Ints.binaryScalarRight(add, &left, 100, .{ .start = 0, .end = 2 }, &block);
    try std.testing.expectEqualSlices(i64, &.{ 101, 102 }, block.written());
    Ints.binaryScalarLeft(add, 1000, &right, .{ .start = 2, .end = 4 }, &block);
    try std.testing.expectEqualSlices(i64, &.{ 1030, 1040 }, block.written());

    // One overflow marks the whole block as faulted, whatever its position,
    // and no clean element of a faulted block is stored.
    const CheckedInts = CheckedFamily(i64, i64, i64);
    const checked_add = struct {
        fn body(a: i64, b: i64) error{Fault}!i64 {
            return std.math.add(i64, a, b) catch error.Fault;
        }
    }.body;
    var checked_block = CheckedInts.Staging.init();
    const overflowing = [_]i64{ std.math.maxInt(i64), 1 };
    try std.testing.expectEqual(
        CheckedStatus.faulted,
        CheckedInts.binary(checked_add, &overflowing, &[_]i64{ 1, 1 }, .{ .start = 0, .end = 2 }, &checked_block),
    );
    try std.testing.expectEqual(
        CheckedStatus.clean,
        CheckedInts.binary(checked_add, &overflowing, &[_]i64{ 0, 1 }, .{ .start = 0, .end = 2 }, &checked_block),
    );

    const Negate = CheckedFamily(i64, void, i64);
    const negate = struct {
        fn body(operand: i64) error{Fault}!i64 {
            return std.math.sub(i64, 0, operand) catch error.Fault;
        }
    }.body;
    var unary_block = Negate.Staging.init();
    try std.testing.expectEqual(
        CheckedStatus.clean,
        Negate.unary(negate, &[_]i64{ 1, -2, 3 }, .{ .start = 0, .end = 3 }, &unary_block),
    );
    try std.testing.expectEqualSlices(i64, &.{ -1, 2, -3 }, unary_block.written());
    try std.testing.expectEqual(
        CheckedStatus.faulted,
        Negate.unary(negate, &[_]i64{std.math.minInt(i64)}, .{ .start = 0, .end = 1 }, &unary_block),
    );
}

test "a long range is executed one bounded block at a time" {
    const range = Chunk{ .start = 0, .end = block_size * 2 + 7 };
    var offset: usize = 0;
    var blocks: usize = 0;
    while (offset != range.len()) : (blocks += 1) {
        const block = blockRange(range, offset);
        try std.testing.expect(block.len() <= block_size);
        offset += block.len();
    }
    try std.testing.expectEqual(@as(usize, 3), blocks);
}

fn typedWriteFailureProbe(allocator: std.mem.Allocator) !void {
    // This probe exercises the typed output path that a flat loop uses: one
    // writer of exact size, one store per block, and one `finish` that
    // consumes the writer. The staging block itself never allocates.
    var cleanup = heap.testing.Cleanup.init(allocator);
    defer cleanup.deinit();
    var writer = try heap.LeafWriter(.leaf_i64).init(allocator, block_size + 1);
    errdefer writer.retirePartial(cleanup.domain());
    const Ints = InfallibleFamily(i64, i64, i64);
    var block = Ints.Staging.init();
    var source: [block_size + 1]i64 = undefined;
    for (&source, 0..) |*item, index| item.* = @intCast(index);
    const range = Chunk{ .start = 0, .end = source.len };
    var offset: usize = 0;
    while (offset != range.len()) {
        const piece = blockRange(range, offset);
        Ints.binaryScalarRight(
            struct {
                fn body(left: i64, right: i64) i64 {
                    return left + right;
                }
            }.body,
            &source,
            1,
            piece,
            &block,
        );
        writer.writeRange(piece.start, block.written());
        offset += piece.len();
    }
    const published = writer.finish();
    cleanup.releaseValue(published);
}

test "typed flat writes exhaust allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        typedWriteFailureProbe,
        .{},
    );
}
