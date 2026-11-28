//! Kernels for sequences, searches, and rectangular shapes.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const dict = @import("dict.zig");
const equal = @import("equal.zig");
const env = @import("env.zig");
const machine = @import("machine.zig");
const support = @import("kernel_support.zig");
const kernel_dict = @import("kernel_dict.zig");
const kernel_flat = @import("kernel_flat.zig");
const poll = @import("poll.zig");

const Value = value.Value;
const Fiber = support.Fiber;
const MachineError = support.MachineError;

/// The operation family. Like the other families, it is declared in
/// `kernel_support`.
const Op = support.SequenceOp;

pub fn install(core: *env.BuildingEnv) error{OutOfMemory}!void {
    inline for (comptime std.meta.tags(Op)) |operation| {
        try core.installBuiltin(comptime definition(operation));
    }
}

fn definition(comptime operation: Op) env.BuiltinWord {
    return switch (operation) {
        .at => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "collection key -- value", .doc = "Index a list or look up a dict key. A list pervades over the selector; a dict takes it as one whole key." },
        .of => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "key collection -- value", .doc = "`at` with its operands reversed: index a list or look up a dict key. A list pervades over the selector; a dict takes it as one whole key." },
        .where => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "counts -- indices", .doc = "For each element `e` at index `i` of `counts`: collect `e` copies of `i` into a list." },
        .first_where => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "counts -- index", .doc = "For each element `e` at index `i` of `counts`: return the first `i` where `e 0 >`. Return the length of `counts` otherwise." },
        .in_word => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "needle haystack -- bool", .doc = "Return 1 if `needle` is in `haystack`. A list haystack pervades over `needle`; a dict haystack takes `needle` as one whole key." },
        .has_word => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "haystack needle -- bool", .doc = "`in?` with its operands reversed: return 1 if `haystack` contains `needle`. A list haystack pervades over `needle`; a dict haystack takes `needle` as one whole key." },
        .raze => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list -- list", .doc = "Flatten `list` one level." },
        .cat => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "left right -- list", .doc = "Concatenate `left` and `right`." },
        .take => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list count -- result", .doc = "Return a list containing the first `count` elements of `list`, or the last `count` elements if `count` is negative. If `list len 0 >`, cycle the elements of `list`." },
        .drop => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list count -- result", .doc = "Remove the first `count` elements of `list`, or the last `count` if `count` is negative." },
        .range => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "bound -- list", .doc = "Return the integer range from 0 to `bound`, exclusive." },
        .shape => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "vec -- shape", .doc = "Given a rectangular n-dimensional vector `vec`, return a list of `n` elements, where each element is the length of `vec` along the associated dimension." },
        .len => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list -- count", .doc = "Return the length of `list`." },
        .flip => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "vec -- flipped", .doc = "Transpose rectangular vector `vec` along the diagonal." },
        .reshape => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list new-shape -- vec", .doc = "Flatten `list` and reflow it such that `vec shape new-shape match?`" },
        .cut => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list indices -- pieces", .doc = "Split `list` into sublists starting at every element of `indices`." },
        .windows => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list width -- sublists", .doc = "Generate every contiguous subsequence of `list` of width `width`." },
        .rotate => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list count -- rotated", .doc = "Shift the elements of `list` to the left by `count` places, wrapping the first `count` elements to the end." },
        .first => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list -- value", .doc = "Return the first element of `list`." },
        .reverse => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list -- result", .doc = "Return `list` with its elements in reverse order." },
        .rest => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list -- result", .doc = "Return all but the first element of `list`." },
        .find => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "haystack needle -- index", .doc = "Return the index of the first element of `haystack` for which `needle match?` returns 1, or the list length when no element matches." },
        .cons => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "value list -- result", .doc = "Prepend `value` to the left end of `list`." },
    };
}

fn bind(comptime operation: Op) env.PrimitiveImpl {
    return support.headed(operation.spelling(), struct {
        fn run(fiber: *Fiber) MachineError!void {
            return primitive(fiber, operation);
        }
    }.run);
}

fn primitive(fiber: *Fiber, comptime operation: Op) MachineError!void {
    return switch (operation) {
        .at => atPrimitive(fiber),
        .of => ofPrimitive(fiber),
        .where => wherePrimitive(fiber),
        .first_where => firstWherePrimitive(fiber),
        .in_word => inPrimitive(fiber),
        .has_word => hasPrimitive(fiber),
        .raze => razePrimitive(fiber),
        .cat => catPrimitive(fiber),
        .take => takePrimitive(fiber),
        .drop => dropPrimitive(fiber),
        .reverse => reversePrimitive(fiber),
        .first => firstPrimitive(fiber),
        .rest => restPrimitive(fiber),
        .find => findPrimitive(fiber),
        .cons => consPrimitive(fiber),
        .range => rangePrimitive(fiber),
        .shape => shapePrimitive(fiber),
        .len => lenPrimitive(fiber),
        .flip => flipPrimitive(fiber),
        .reshape => reshapePrimitive(fiber),
        .cut => cutPrimitive(fiber),
        .windows => windowsPrimitive(fiber),
        .rotate => rotatePrimitive(fiber),
    };
}

fn atPrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var index = try fiber.popValue();
    defer index.deinit();
    var collection = try fiber.popValue();
    defer collection.deinit();
    return indexInto(fiber, &collection, &index);
}

fn ofPrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var collection = try fiber.popValue();
    defer collection.deinit();
    var index = try fiber.popValue();
    defer index.deinit();
    return indexInto(fiber, &collection, &index);
}

/// Implements `at` and `of`, which share one kernel. The caller owns both
/// operands, and it releases any operand that this function does not take.
fn indexInto(fiber: *Fiber, collection: *heap.OwnedValue, index: *heap.OwnedValue) MachineError!void {
    // A typed index vector over a typed source is one gather. The result's
    // representation is the source's, so it is known before the first read.
    if (index.borrow() == .list and
        (index.borrow().list.kind() == .leaf_u8 or index.borrow().list.kind() == .leaf_i64))
    {
        if (try startTypedGather(
            fiber,
            collection,
            index,
            @intCast(index.borrow().list.length()),
        )) return;
        if (collection.borrow() == .list and index.borrow().list.length() != 0) {
            const count: usize = @intCast(index.borrow().list.length());
            const values = try heap.OwnedValueBuffer.init(fiber.releases, count);
            return fiber.runDriver(FlatGatherDriver{
                .source = .init(collection.take()),
                .indices = .init(index.take()),
                .values = .init(values),
                .cursor = kernel_flat.FlatCursor.init(count),
            });
        }
    }
    // A scalar index into a list is the cursor's simplest leaf case: it
    // completes in one step and has no state to keep. `IndexCursor` would
    // allocate a frame stack and a driver to run exactly the four lines below.
    // Its checks are therefore reproduced here in full rather than
    // approximated, with the same order, the same error kinds, and the same
    // messages.
    if (collection.borrow() == .list and index.borrow() == .int) {
        if (index.borrow().int < 0) return fiber.fail(.domain, "at index is negative");
        const position = std.math.cast(usize, index.borrow().int) orelse
            return fiber.fail(.domain, "at index is out of bounds");
        if (position >= collection.borrow().list.length())
            return fiber.fail(.domain, "at index is out of bounds");
        return fiber.pushBorrowed(list.atUnchecked(collection.borrow(), position));
    }
    // A dictionary has one key to find and nothing to descend into, so it
    // needs the find cursor and not the index cursor's frame stack. That frame
    // stack is sized by its widest frame, and it would cost one chunk
    // allocation per lookup to hold one entry. `dict.FindCursor` allocates
    // nothing for a key without structure, and it uses its own worklists for a
    // key that has structure.
    if (collection.borrow() == .dict) {
        const find = dict.FindCursor.initHeader(
            fiber.allocator,
            collection.borrow().dict,
            index.borrow(),
        );
        return fiber.runDriver(DictAtDriver{
            .collection = .init(collection.take()),
            .key = .init(index.take()),
            .cursor = .init(find),
        });
    }
    const cursor = try IndexCursor.init(
        fiber.releases,
        fiber.allocator,
        collection.borrow(),
        index.borrow(),
    );
    try fiber.runDriver(IndexDriver{
        .collection = .init(collection.take()),
        .index = .init(index.take()),
        .cursor = .init(cursor),
    });
}

const IndexDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    collection: heap.Owned(Value),
    index: heap.Owned(Value),
    cursor: heap.Owned(IndexCursor),
    pub fn advance(fiber: *Fiber, self: *IndexDriver) MachineError!machine.WorkProgress {
        return switch (try self.cursor.borrowMut().advance(fiber, fiber.workBudget())) {
            .pending => .stepped,
            .complete => |result| .{ .output = result },
        };
    }
};

/// The driver that gathers a list through integer selectors. An integer
/// selector addresses a whole element, even when that element has structure.
/// Materialization keeps the narrowing semantics of the ordinary indexing
/// path.
const FlatGatherDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    source: heap.Owned(Value),
    indices: heap.Owned(Value),
    values: heap.Owned(heap.OwnedValueBuffer),
    cursor: kernel_flat.FlatCursor,
    materializer: ?heap.Owned(list.ValueMaterializer) = null,

    pub fn advance(fiber: *Fiber, self: *FlatGatherDriver) MachineError!machine.WorkProgress {
        if (try self.cursor.nextRange(fiber)) |range| {
            const source = self.source.borrow();
            for (range.start..range.end) |index| {
                const position = list.atUnchecked(self.indices.borrow(), index).int;
                if (position < 0) return fiber.fail(.domain, "at index is negative");
                const offset = std.math.cast(usize, position) orelse
                    return fiber.fail(.domain, "at index is out of bounds");
                if (offset >= source.list.length()) return fiber.fail(.domain, "at index is out of bounds");
                self.values.borrowMut().appendBorrowed(list.atUnchecked(source, offset));
            }
            return .stepped;
        }
        if (!self.cursor.complete()) return .stepped;
        if (self.materializer == null)
            self.materializer = .init(.initOwned(fiber.allocator, self.values.borrowMut().take()));
        return switch (try self.materializer.?.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |result| .{ .output = result },
        };
    }
};

/// The total of one block's counts, and the `or` of those counts.
const BlockSum = struct { sum: usize, bits: i64 };

const byte_lanes = std.simd.suggestVectorLength(u8) orelse 1;
comptime {
    // Each 16-bit lane of `byteBlockSum` accumulates at most one block of
    // byte counts. This check proves that even a block of maximal counts
    // cannot overflow the lane.
    if (kernel_flat.block_size * std.math.maxInt(u8) > std.math.maxInt(u16))
        @compileError("a block of byte counts can overflow a 16-bit lane");
}

/// Returns the total and the `or` of at most one block of byte counts. Byte
/// counts are never negative or too large, so every block can be summed.
/// Whole byte vectors are `or`ed as bytes and summed with a widening add,
/// rather than first widened to integer lanes. This matters because a
/// comparison produces its mask as a byte leaf, so byte counts are the common
/// case for `where` and `compress`.
fn byteBlockSum(counts: []const u8) BlockSum {
    std.debug.assert(counts.len <= kernel_flat.block_size);
    var bits: @Vector(byte_lanes, u8) = @splat(0);
    var sum: @Vector(byte_lanes, u16) = @splat(0);
    const vector_end = counts.len / byte_lanes * byte_lanes;
    var index: usize = 0;
    while (index != vector_end) : (index += byte_lanes) {
        const items: @Vector(byte_lanes, u8) = counts[index..][0..byte_lanes].*;
        bits |= items;
        sum += @as(@Vector(byte_lanes, u16), items);
    }
    var tail_bits: i64 = @reduce(.Or, bits);
    var tail_sum: usize = @reduce(.Add, @as(@Vector(byte_lanes, u32), sum));
    for (counts[vector_end..]) |item| {
        tail_bits |= item;
        tail_sum += item;
    }
    return .{ .sum = tail_sum, .bits = tail_bits };
}

/// Implements `mask where at` as one pass. The result holds the source's
/// elements at the positions that `where` would list, each repeated by its
/// count, and no index list is built. The idiom accepts a byte-leaf mask, or
/// an empty mask, over a typed leaf. A generic source keeps the separate words,
/// whose gather already handles it. A nonzero count at a position beyond the
/// source's end raises `at`'s out-of-bounds fault, as the separate words would.
/// Nothing else can fault. Counting charges one unit per mask position.
/// Filling charges one unit per position and one per element written, as
/// `where` charges its fill.
pub fn compress(fiber: *Fiber, source: *heap.OwnedValue, mask: *heap.OwnedValue) MachineError!void {
    const source_kind = source.borrow().list.kind();
    const length: usize = if (mask.borrow().list.kind() == .leaf_u8) @intCast(mask.borrow().list.length()) else 0;
    inline for (leaf_kinds) |candidate| if (candidate == source_kind) {
        return support.Kernel(CompressKernel(candidate)).run(fiber, .{ source, mask }, {}, length);
    };
    unreachable;
}

/// Whether `compress` accepts this source and mask. See `compress`.
pub fn compressCandidate(source: Value, mask: Value) bool {
    if (source != .list or mask != .list) return false;
    const typed = for (leaf_kinds) |candidate| {
        if (source.list.kind() == candidate) break true;
    } else false;
    return typed and (mask.list.kind() == .leaf_u8 or mask.list.length() == 0);
}

/// Returns the kernel for `compress`. Like `WhereKernel`, it counts and then
/// fills, but its fill copies the source's elements. A mask whose counts are
/// all 0 or 1 fills without a repetition loop. Every position stores its
/// element at the write cursor, and only a selected position advances that
/// cursor, so the store needs no branch.
fn CompressKernel(comptime kind: value.HeapKind) type {
    const Element = heap.LeafElement(kind);
    return struct {
        pub const arity = 2;
        pub const Params = void;
        pub const Output = struct {
            phase: enum { count, fill } = .count,
            /// The next mask position.
            index: usize = 0,
            total: usize = 0,
            written: usize = 0,
            /// Whether every count read so far is at most one.
            mask: bool = true,
            /// The mask's length, which is the number of positions that each
            /// phase reads.
            positions: usize = 0,
            writer: ?heap.LeafWriter(kind) = null,
            /// The empty list that `at` returns when no element is selected.
            empty: ?Value = null,

            pub fn retire(self: *Output, releases: *heap.ReleaseDomain) void {
                if (self.writer) |*writer| writer.retirePartial(releases);
                if (self.empty) |item| releases.releaseValue(item);
            }
        };

        pub fn prepare(_: *Fiber, _: [2]Value, _: void, length: usize) error{OutOfMemory}!Output {
            return .{ .positions = length };
        }

        fn counts(mask: Value) []const u8 {
            if (mask.list.kind() != .leaf_u8) return &.{};
            return heap.leafElements(.leaf_u8, mask.list)[0..@intCast(mask.list.length())];
        }

        pub fn chunk(_: void, operands: [2]Value, output: *Output, range: kernel_flat.Chunk, fiber: *Fiber) MachineError!void {
            const source = operands[0];
            const length: usize = @intCast(source.list.length());
            const all = counts(operands[1]);
            switch (output.phase) {
                .count => {
                    const block = all[range.start..range.end];
                    // A position inside the source contributes only its count
                    // to the sum. A nonzero count beyond the source's end is
                    // the gather's out-of-bounds fault.
                    const inside = @min(block.len, length -| range.start);
                    var offset: usize = 0;
                    while (offset != inside) {
                        const piece = @min(kernel_flat.block_size, inside - offset);
                        const summed = byteBlockSum(block[offset..][0..piece]);
                        output.total += summed.sum;
                        output.mask = output.mask and summed.bits <= 1;
                        offset += piece;
                    }
                    for (block[inside..]) |count| {
                        if (count != 0) return fiber.fail(.domain, "at index is out of bounds");
                    }
                    output.index = range.end;
                },
                .fill => {
                    const end = @min(output.index + range.len(), all.len);
                    const block = all[output.index..end];
                    const items = heap.leafElements(kind, source.list);
                    const out = output.writer.?.unpublishedRange(0, output.total);
                    if (output.mask) {
                        // Every position stores its element at the write
                        // cursor, and only a selected position advances the
                        // cursor. A stretch is no longer than the room left in
                        // the result, so each of its stores is in bounds
                        // without a test. Filling therefore ends at the last
                        // selected position, not at the end of the block.
                        var position = output.index;
                        var written = output.written;
                        while (position != end and written != output.total) {
                            const stretch = @min(end - position, output.total - written);
                            for (all[position..][0..stretch], items[position..][0..stretch]) |count, item| {
                                out[written] = item;
                                written += count;
                            }
                            position += stretch;
                        }
                        output.written = written;
                    } else for (block, output.index..) |count, position| {
                        if (output.written == output.total) break;
                        const element: Element = items[position];
                        @memset(out[output.written..][0..count], element);
                        output.written += count;
                    }
                    output.index = end;
                },
            }
        }

        pub fn next(fiber: *Fiber, output: *Output) MachineError!?usize {
            if (output.phase == .fill) return null;
            output.phase = .fill;
            output.index = 0;
            if (output.total == 0) {
                output.empty = try list.fromValues(fiber.allocator, &.{});
                return null;
            }
            output.writer = try .init(fiber.allocator, output.total);
            // This length is an upper bound on the fill's work. `done` ends
            // the fill once the result is full.
            return output.positions +| output.total;
        }

        pub fn done(output: *const Output) bool {
            return output.phase == .fill and (output.empty != null or output.written == output.total);
        }

        pub fn finish(output: *Output) Value {
            if (output.empty) |item| {
                output.empty = null;
                return item;
            }
            return output.writer.?.finish();
        }
    };
}

/// The driver that finds one key in one dictionary. A dictionary lookup does
/// not descend, so the driver needs no frame stack. A missing key raises a
/// missing-key failure that reports the key.
const DictAtDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    pub const inline_driver = true;
    collection: heap.Owned(Value),
    key: heap.Owned(Value),
    cursor: heap.Owned(dict.FindCursor),
    pub fn advance(fiber: *Fiber, self: *DictAtDriver) MachineError!machine.WorkProgress {
        return switch (try self.cursor.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |maybe_result| result: {
                const found = maybe_result orelse
                    return fiber.failMissingKey("at could not find the dict key", self.key.borrow());
                heap.retainValue(found);
                break :result .{ .output = found };
            },
        };
    }
};

const IndexProgress = poll.Progress(Value);
const IndexCursor = struct {
    const Node = struct { collection: Value, index: Value, depth: usize };
    const Build = struct {
        collection: Value,
        indices: Value,
        depth: usize,
        values: heap.OwnedValueBuffer,
        index: usize = 0,
        waiting: bool = false,
        materializer: ?list.ValueMaterializer = null,
        result: ?Value = null,
    };
    /// A typed selector over a typed source is gathered as one leaf kernel.
    /// When that kernel does not finish within the turn, it continues in a
    /// `typed` frame.
    const Frame = union(enum) { node: Node, build: Build, typed: support.ErasedDriver };
    releases: *heap.ReleaseDomain,
    allocator: std.mem.Allocator,
    frames: @import("poll.zig").ChunkStack(Frame),
    last: ?Value = null,

    fn init(
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
        collection: Value,
        index: Value,
    ) error{OutOfMemory}!IndexCursor {
        var frames = @import("poll.zig").ChunkStack(Frame).init(allocator);
        errdefer frames.deinit();
        try frames.push(.{ .node = .{ .collection = collection, .index = index, .depth = 0 } });
        return .{ .releases = releases, .allocator = allocator, .frames = frames };
    }
    pub fn deinit(self: *IndexCursor) void {
        if (self.last) |last| self.releases.releaseValue(last);
        while (self.frames.pop()) |frame_value| self.deinitFrame(frame_value);
        self.frames.deinit();
        self.* = undefined;
    }
    fn deinitFrame(self: *IndexCursor, frame_value: Frame) void {
        switch (frame_value) {
            .node => {},
            .typed => |driver| {
                var typed = driver;
                typed.retire(self.releases, self.allocator);
            },
            .build => |build_value| {
                var build = build_value;
                if (build.materializer) |*materializer| materializer.retire(self.releases);
                build.values.deinit();
                if (build.result) |result| self.releases.releaseValue(result);
            },
        }
    }
    fn delegates(frame: *const Frame) bool {
        return switch (frame.*) {
            .build => |*build| build.result == null and !build.waiting and build.index == build.values.capacity(),
            .typed => true,
            .node => false,
        };
    }
    pub fn advance(self: *IndexCursor, fiber: *Fiber, work: *poll.WorkBudget) MachineError!IndexProgress {
        while (true) {
            // A frame that passes work to a nested cursor is charged by that
            // cursor. Charging the frame first would starve the nested cursor,
            // which would then receive only one unit at a time.
            if (self.frames.topPtr()) |top| {
                if (!delegates(top) and !work.spend()) return .pending;
            }

            var frame = self.frames.pop() orelse {
                const result = self.last.?;
                self.last = null;
                return .{ .complete = result };
            };
            errdefer self.deinitFrame(frame);
            switch (frame) {
                .node => |node| {
                    if (node.depth >= support.max_depth and node.index == .list)
                        return fiber.fail(.domain, "index nesting exceeds 256 levels");
                    // A dictionary never reaches this point. `at` handles a
                    // dictionary itself, and a nested node inherits its
                    // parent's collection, so the only collection that this
                    // cursor ever descends into is a list.
                    if (node.collection != .list) return fiber.typeError("a list or dict");
                    {
                        if (try startNestedGather(fiber, node.collection, node.index)) |outcome| switch (outcome) {
                            .value => |result| self.last = result,
                            .frame => |driver| {
                                var typed = driver;
                                errdefer typed.retire(self.releases, self.allocator);
                                try self.frames.reserve(1);
                                self.frames.pushReserved(.{ .typed = typed });
                            },
                        } else if (node.index == .list) {
                            var values = try heap.OwnedValueBuffer.init(
                                self.releases,
                                @intCast(node.index.list.length()),
                            );
                            errdefer values.deinit();
                            try self.frames.reserve(1);
                            self.frames.pushReserved(.{ .build = .{
                                .collection = node.collection,
                                .indices = node.index,
                                .depth = node.depth,
                                .values = values.take(),
                            } });
                        } else {
                            if (node.index != .int) return fiber.typeError("an integer index");
                            if (node.index.int < 0) return fiber.fail(.domain, "at index is negative");
                            const position = std.math.cast(usize, node.index.int) orelse
                                return fiber.fail(.domain, "at index is out of bounds");
                            if (position >= node.collection.list.length())
                                return fiber.fail(.domain, "at index is out of bounds");
                            const result = list.atUnchecked(node.collection, position);
                            heap.retainValue(result);
                            self.last = result;
                        }
                    }
                },
                .typed => |*typed| {
                    try self.frames.reserve(1);
                    if (try typed.advance(fiber)) |result| {
                        self.last = result;
                    } else {
                        self.frames.pushReserved(frame);
                        return .pending;
                    }
                },
                .build => |*build| {
                    if (build.result) |result| {
                        build.values.deinit();
                        build.result = null;
                        self.last = result;
                        continue;
                    }
                    if (build.waiting) {
                        build.values.appendOwned(self.last.?);
                        self.last = null;
                        build.index += 1;
                        build.waiting = false;
                    }
                    if (build.index != build.values.capacity()) {
                        const index = build.index;
                        build.waiting = true;
                        try self.frames.reserve(2);
                        self.frames.pushReserved(.{ .build = build.* });
                        self.frames.pushReserved(.{ .node = .{
                            .collection = build.collection,
                            .index = list.atUnchecked(build.indices, index),
                            .depth = build.depth + 1,
                        } });
                        continue;
                    }
                    if (build.materializer == null)
                        build.materializer = .init(self.allocator, build.values.values());
                    try self.frames.reserve(1);
                    switch (try build.materializer.?.advance(work)) {
                        .pending => {
                            self.frames.pushReserved(.{ .build = build.* });
                            return .pending;
                        },
                        .complete => |result| {
                            build.result = result;
                            self.frames.pushReserved(.{ .build = build.* });
                        },
                    }
                },
            }
        }
        return .pending;
    }
};

fn wherePrimitive(fiber: *Fiber) MachineError!void {
    var counts = try fiber.popValue();
    defer counts.deinit();
    if (counts.borrow() != .list) return fiber.typeError("a non-negative integer count list");
    const count: usize = @intCast(counts.borrow().list.length());
    // An integer leaf is read as a slice and validated one block at a time.
    // A boxed list keeps the per-element read.
    switch (counts.borrow().list.kind()) {
        inline .leaf_u8, .leaf_i64 => |kind| return support.Kernel(WhereKernel(kind)).run(fiber, .{&counts}, {}, count),
        else => return support.Kernel(WhereKernel(null)).run(fiber, .{&counts}, {}, count),
    }
}

/// Returns the kernel for `where`, which counts and then fills, in two
/// phases. The result is an index vector of exact size, and its element type
/// is known before the first store, so the fill writes `leaf_i64` storage
/// directly.
///
/// The counting phase has one position per count. Typed counts are validated
/// one block at a time, and only a block that fails is scanned again element
/// by element, to report the first failing position. The fill spends one unit
/// per count read, or one unit per element written when a count is above one.
/// The fill phase's length is the bound on that work, `count + total`. The
/// phase is done once the result is full, so counts after the last nonzero
/// count are not read. When every count is zero or one, the counts form a
/// mask, and the fill does not test for repetition.
fn WhereKernel(comptime kind: ?value.HeapKind) type {
    const typed = kind != null;
    const Count = if (kind) |leaf| heap.LeafElement(leaf) else void;
    return struct {
        pub const arity = 1;
        pub const Params = void;
        pub const Output = struct {
            phase: enum { count, fill } = .count,
            /// The position of the count that the next step reads.
            index: usize = 0,
            total: usize = 0,
            writer: ?heap.LeafWriter(.leaf_i64) = null,
            destination: usize = 0,
            /// The part of the run at `index` that is still to be written,
            /// when a range ended inside that run.
            repetition: usize = 0,
            /// Whether every count read so far is at most one.
            mask: bool = true,

            pub fn retire(self: *Output, releases: *heap.ReleaseDomain) void {
                if (self.writer) |*writer| writer.retire(releases);
            }
        };

        pub fn prepare(_: *Fiber, _: [1]Value, _: void, _: usize) error{OutOfMemory}!Output {
            return .{};
        }

        pub fn chunk(_: void, operands: [1]Value, output: *Output, range: kernel_flat.Chunk, fiber: *Fiber) MachineError!void {
            switch (output.phase) {
                .count => if (typed)
                    try countTyped(output, fiber, heap.leafElements(kind.?, operands[0].list)[range.start..range.end])
                else for (range.start..range.end) |index|
                    try countOne(output, fiber, list.atUnchecked(operands[0], index)),
                .fill => if (typed) {
                    const items = heap.leafElements(kind.?, operands[0].list);
                    if (output.mask) fillMask(output, range.len(), items) else fill(output, range.len(), TypedCounts{ .items = items });
                } else fill(output, range.len(), BoxedCounts{ .items = operands[0] }),
            }
        }

        pub fn next(fiber: *Fiber, output: *Output) MachineError!?usize {
            if (output.phase == .fill) return null;
            // Every index that the fill stores is below the number of counts,
            // so the largest index must fit in an integer.
            if (output.index != 0 and std.math.cast(i64, output.index - 1) == null)
                return fiber.fail(.overflow, "where index exceeds integer range");
            output.writer = try .init(fiber.allocator, output.total);
            // This length is an upper bound on the fill's work. `done` ends
            // the fill once the result is full.
            const units = output.index +| output.total;
            output.index = 0;
            output.phase = .fill;
            return units;
        }

        pub fn done(output: *const Output) bool {
            return output.phase == .fill and output.destination == output.total and output.repetition == 0;
        }

        pub fn finish(output: *Output) Value {
            return output.writer.?.finish();
        }

        /// Counts that the counting phase already validated, read without
        /// boxing.
        const TypedCounts = struct {
            items: []const Count,
            fn at(self: TypedCounts, index: usize) usize {
                return @intCast(self.items[index]);
            }
        };
        const BoxedCounts = struct {
            items: Value,
            fn at(self: BoxedCounts, index: usize) usize {
                return @intCast(list.atUnchecked(self.items, index).int);
            }
        };

        const lanes = std.simd.suggestVectorLength(i64) orelse 1;
        const unroll = 4;
        const Lanes = @Vector(lanes, i64);

        /// Returns the sum of one block of typed counts and the `or` of those
        /// counts, or null when the block holds a count that is negative or
        /// too large to sum without a checked add. When every count is below
        /// 2^55, a block's sum stays below 2^63, so the `or` alone decides both
        /// conditions. Byte counts can be neither negative nor too large, so a
        /// block of byte counts always sums.
        fn blockSum(counts: []const Count) ?BlockSum {
            std.debug.assert(counts.len <= kernel_flat.block_size);
            if (comptime @sizeOf(Count) == 1) return byteBlockSum(counts);
            // The loop uses independent accumulators and handles `unroll`
            // vectors per iteration, so it pays for loop control once per
            // group.
            var bits: [unroll]Lanes = @splat(@splat(0));
            var sum: [unroll]Lanes = @splat(@splat(0));
            const group_end = counts.len / (unroll * lanes) * (unroll * lanes);
            var index: usize = 0;
            while (index != group_end) : (index += unroll * lanes) {
                inline for (0..unroll) |member| {
                    const items: Lanes = @intCast(@as(@Vector(lanes, Count), counts[index + member * lanes ..][0..lanes].*));
                    bits[member] |= items;
                    sum[member] +%= items;
                }
            }
            inline for (1..unroll) |member| {
                bits[0] |= bits[member];
                sum[0] +%= sum[member];
            }
            var tail_bits: i64 = @reduce(.Or, bits[0]);
            var tail_sum: i64 = @reduce(.Add, sum[0]);
            for (counts[group_end..]) |item| {
                tail_bits |= item;
                tail_sum +%= item;
            }
            if (tail_bits >> 55 != 0) return null;
            return .{ .sum = @intCast(tail_sum), .bits = tail_bits };
        }

        /// Validates the count at `index` and adds it to the total. This is
        /// the exact per-element check, which reports the first failing
        /// position.
        fn countOne(output: *Output, fiber: *Fiber, item: Value) MachineError!void {
            if (item != .int) return fiber.failAtIndex(.type, "where expected integer counts", output.index);
            if (item.int < 0) return fiber.failAtIndex(.domain, "where counts must be non-negative", output.index);
            const repetitions = std.math.cast(usize, item.int) orelse
                return fiber.failAtIndex(.overflow, "where count exceeds addressable size", output.index);
            if (repetitions > 1) output.mask = false;
            output.total = std.math.add(usize, output.total, repetitions) catch
                return fiber.fail(.overflow, "where result is too large");
            output.index += 1;
        }

        /// Counts one range of a typed list, a block at a time.
        fn countTyped(output: *Output, fiber: *Fiber, counts: []const Count) MachineError!void {
            var offset: usize = 0;
            while (offset != counts.len) {
                const block = counts[offset..][0..@min(kernel_flat.block_size, counts.len - offset)];
                offset += block.len;
                if (blockSum(block)) |summed| {
                    if (std.math.add(usize, output.total, summed.sum)) |total| {
                        output.total = total;
                        output.index += block.len;
                        if (summed.bits >> 1 != 0) output.mask = false;
                        continue;
                    } else |_| {}
                }
                for (block) |item| try countOne(output, fiber, .{ .int = item });
            }
        }

        /// Spends up to `limit` units of a mask's fill, one unit per count
        /// read. Each count read stores its index and then advances the write
        /// position by its count. A stretch is no longer than the room left in
        /// the result, so no store goes past the result's end.
        fn fillMask(output: *Output, limit: usize, counts: []const Count) void {
            const out = output.writer.?.unpublishedRange(
                output.destination,
                output.total - output.destination,
            );
            const end = @min(counts.len, output.index + limit);
            var written: usize = 0;
            var index = output.index;
            while (index != end and written != out.len) {
                const stretch = @min(end - index, out.len - written);
                const stretch_end = index + stretch;
                const group_end = index + stretch / unroll * unroll;
                while (index != group_end) : (index += unroll) {
                    inline for (0..unroll) |member| {
                        out[written] = @intCast(index + member);
                        written += @intCast(counts[index + member]);
                    }
                }
                while (index != stretch_end) : (index += 1) {
                    out[written] = @intCast(index);
                    written += @intCast(counts[index]);
                }
            }
            output.index = index;
            output.destination += written;
        }

        /// Spends up to `limit` units of the fill: one unit per count read, or
        /// one unit per element written when a count is above one. A count of
        /// zero or one stores its index unconditionally and advances the write
        /// position by the count, so a mask fills without branching on its
        /// contents. The store that a zero count leaves behind lies inside the
        /// result, and the next index overwrites it.
        fn fill(output: *Output, limit: usize, counts: anytype) void {
            const out = output.writer.?.unpublishedRange(
                output.destination,
                output.total - output.destination,
            );
            var spent: usize = 0;
            var written: usize = 0;
            var index = output.index;
            if (output.repetition != 0) {
                const run = @min(output.repetition, limit);
                @memset(out[0..run], @intCast(index));
                written = run;
                spent = run;
                output.repetition -= run;
                if (output.repetition == 0) index += 1;
            }
            while (output.repetition == 0 and written != out.len and spent != limit) : (index += 1) {
                const repetitions = counts.at(index);
                out[written] = @intCast(index);
                if (repetitions <= 1) {
                    written += repetitions;
                    spent += 1;
                    continue;
                }
                const run = @min(repetitions, limit - spent);
                @memset(out[written..][0..run], @intCast(index));
                written += run;
                spent += run;
                if (run != repetitions) {
                    output.repetition = repetitions - run;
                    break;
                }
            }
            output.index = index;
            output.destination += written;
        }
    };
}

fn firstWherePrimitive(fiber: *Fiber) MachineError!void {
    var counts = try fiber.popValue();
    defer counts.deinit();
    if (counts.borrow() != .list) return fiber.typeError("a non-negative integer count list");
    const count: usize = @intCast(counts.borrow().list.length());
    const kind = counts.borrow().list.kind();
    inline for ([_]value.HeapKind{ .leaf_u8, .leaf_i64 }) |candidate| {
        if (kind == candidate) return support.Kernel(FirstWhereKernel(candidate)).run(fiber, .{&counts}, {}, count);
    }
    try support.Kernel(FirstWhereKernel(null)).run(fiber, .{&counts}, {}, count);
}

/// Returns the kernel for `first-where`. The kernel finds the first index
/// whose count is positive, or returns the input length when no count is
/// positive. It is a search rather than a validating transform: once it finds
/// a positive count, the rest of the input cannot affect the result, so the
/// kernel does not read it. `kind` is the typed count representation, or null
/// for a boxed list.
fn FirstWhereKernel(comptime kind: ?value.HeapKind) type {
    return struct {
        pub const arity = 1;
        pub const Params = void;
        pub const Output = struct {
            /// The input length, until a positive count is found. After that,
            /// the index of that count.
            index: usize,
            found: bool = false,

            fn find(self: *Output, index: usize) void {
                self.index = index;
                self.found = true;
            }

            pub fn retire(_: *Output, _: *heap.ReleaseDomain) void {}
        };

        pub fn prepare(_: *Fiber, _: [1]Value, _: void, length: usize) error{OutOfMemory}!Output {
            return .{ .index = length };
        }

        pub fn chunk(_: void, operands: [1]Value, output: *Output, range: kernel_flat.Chunk, fiber: *Fiber) MachineError!void {
            if (kind) |typed| {
                for (heap.leafElements(typed, operands[0].list)[range.start..range.end], range.start..) |item, index| {
                    if (typed == .leaf_i64 and item < 0)
                        return fiber.failAtIndex(.domain, "first-where counts must be non-negative", index);
                    if (item != 0) return output.find(index);
                }
            } else for (range.start..range.end) |index| {
                const item = list.atUnchecked(operands[0], index);
                if (item != .int) return fiber.failAtIndex(.type, "first-where expected integer counts", index);
                if (item.int < 0) return fiber.failAtIndex(.domain, "first-where counts must be non-negative", index);
                if (item.int != 0) return output.find(index);
            }
        }

        pub fn done(output: *const Output) bool {
            return output.found;
        }

        pub fn finish(output: *Output) Value {
            return .{ .int = @intCast(output.index) };
        }
    };
}

fn inPrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var collection = try fiber.popValue();
    defer collection.deinit();
    var needle = try fiber.popValue();
    defer needle.deinit();
    return membership(fiber, &needle, &collection);
}

fn hasPrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var needle = try fiber.popValue();
    defer needle.deinit();
    var collection = try fiber.popValue();
    defer collection.deinit();
    return membership(fiber, &needle, &collection);
}

/// Implements `in?` and `has?`, which share one kernel. The caller owns both
/// operands, and it releases any operand that this function does not take.
/// With a list haystack, membership pervades over the needle. With a
/// dictionary haystack, the needle is one whole key, as it is for `at`.
fn membership(fiber: *Fiber, needle: *heap.OwnedValue, collection: *heap.OwnedValue) MachineError!void {
    if (collection.borrow() == .dict) return kernel_dict.hasKey(fiber, collection, needle);
    if (collection.borrow() != .list) return fiber.typeError("a list or dict haystack");
    if (try startTypedMembership(fiber, needle, collection)) return;
    const cursor = try MembershipCursor.init(
        fiber.releases,
        fiber.allocator,
        needle.borrow(),
        collection.borrow(),
    );
    try fiber.runDriver(MembershipDriver{
        .needle = .init(needle.take()),
        .collection = .init(collection.take()),
        .cursor = .init(cursor),
    });
}

fn findPrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var needle = try fiber.popValue();
    defer needle.deinit();
    var collection = try fiber.popValue();
    defer collection.deinit();
    if (collection.borrow() != .list) return fiber.typeError("a list and a needle");
    try fiber.runDriver(FindDriver{
        .collection = .init(collection.take()),
        .needle = .init(needle.take()),
    });
}

/// The driver for `find`. It compares elements until the first match, and
/// when there is no match it returns the list's length directly. A pair
/// without structure uses the same scalar comparison as `match?`. A
/// structured pair uses the same bounded match cursor as `match?`, whose
/// creation can fail on allocation.
const FindDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    pub const inline_driver = true;
    collection: heap.Owned(Value),
    needle: heap.Owned(Value),
    index: usize = 0,
    cursor: ?heap.Owned(equal.MatchCursor) = null,

    fn finish(self: *FindDriver, fiber: *Fiber, index: usize) machine.WorkProgress {
        if (self.cursor) |*cursor| cursor.deinit(fiber.releases, fiber.allocator);
        self.cursor = null;
        return .{ .output = .{ .int = @intCast(index) } };
    }

    pub fn advance(fiber: *Fiber, self: *FindDriver) MachineError!machine.WorkProgress {
        const input = self.collection.borrow();
        const needle = self.needle.borrow();
        const count: usize = @intCast(input.list.length());
        const work = fiber.workBudget();
        while (self.index != count and work.spend()) {
            const item = list.atUnchecked(input, self.index);
            if (self.cursor == null) {
                if (equal.matchWithoutStructure(item, needle)) |matches| {
                    if (matches) return self.finish(fiber, self.index);
                    self.index += 1;
                    continue;
                }
                self.cursor = .init(try .init(fiber.allocator, item, needle));
            }
            switch (try self.cursor.?.borrowMut().advance(work)) {
                .pending => return .stepped,
                .complete => |matches| {
                    self.cursor.?.deinit(fiber.releases, fiber.allocator);
                    self.cursor = null;
                    if (matches) return self.finish(fiber, self.index);
                    self.index += 1;
                    // The comparison charged the same budget, so the next
                    // element continues in this turn while budget remains.
                    continue;
                },
            }
        }
        if (self.index != count) return .stepped;
        return self.finish(fiber, count);
    }
};

fn membershipKindsCompatible(comptime needle_kind: value.HeapKind, comptime haystack_kind: value.HeapKind) bool {
    const needle_numeric = needle_kind == .leaf_u8 or needle_kind == .leaf_i64 or needle_kind == .leaf_f64;
    const haystack_numeric = haystack_kind == .leaf_u8 or haystack_kind == .leaf_i64 or haystack_kind == .leaf_f64;
    const needle_char = needle_kind == .leaf_char1 or needle_kind == .leaf_char2 or needle_kind == .leaf_char4;
    const haystack_char = haystack_kind == .leaf_char1 or haystack_kind == .leaf_char2 or haystack_kind == .leaf_char4;
    return (needle_numeric and haystack_numeric) or
        (needle_char and haystack_char);
}

fn scalarMatchesElement(
    comptime haystack_kind: value.HeapKind,
    needle: Value,
    candidate: heap.LeafElement(haystack_kind),
) bool {
    return switch (haystack_kind) {
        .leaf_u8 => switch (needle) {
            .int => |integer| integer == candidate,
            .float => |floating| equal.intFloatEqual(candidate, floating),
            else => false,
        },
        .leaf_i64 => switch (needle) {
            .int => |integer| integer == candidate,
            .float => |floating| equal.intFloatEqual(candidate, floating),
            else => false,
        },
        .leaf_f64 => switch (needle) {
            .int => |integer| equal.intFloatEqual(integer, candidate),
            .float => |floating| floating == candidate,
            else => false,
        },
        .leaf_char1, .leaf_char2, .leaf_char4 => switch (needle) {
            .char => |codepoint| codepoint == @as(u32, candidate),
            else => false,
        },
        .generic_spine, .dict, .task, .port, .address => unreachable,
    };
}

fn scalarCanMatchKind(needle: Value, haystack_kind: value.HeapKind) bool {
    return switch (needle) {
        .int, .float => haystack_kind == .leaf_u8 or haystack_kind == .leaf_i64 or haystack_kind == .leaf_f64,
        .char => haystack_kind == .leaf_char1 or haystack_kind == .leaf_char2 or haystack_kind == .leaf_char4,
        .symbol, .list, .dict, .task, .port, .address => false,
    };
}

/// Returns the kernel that tests whether a scalar needle occurs in a leaf
/// haystack. The search stops at the first match.
fn ScalarMembershipKernel(comptime haystack_kind: value.HeapKind) type {
    return struct {
        pub const arity = 1;
        /// The needle. It is a scalar, so it holds no reference.
        pub const Params = Value;
        pub const Output = struct {
            found: bool = false,

            pub fn retire(_: *Output, _: *heap.ReleaseDomain) void {}
        };

        pub fn prepare(_: *Fiber, _: [1]Value, _: Value, _: usize) error{OutOfMemory}!Output {
            return .{};
        }

        pub fn chunk(needle: Value, operands: [1]Value, output: *Output, range: kernel_flat.Chunk, _: *Fiber) MachineError!void {
            for (heap.leafElements(haystack_kind, operands[0].list)[range.start..range.end]) |candidate| {
                if (scalarMatchesElement(haystack_kind, needle, candidate)) {
                    output.found = true;
                    return;
                }
            }
        }

        pub fn done(output: *const Output) bool {
            return output.found;
        }

        pub fn finish(output: *Output) Value {
            return .{ .int = @intFromBool(output.found) };
        }
    };
}

/// The distinct needles of a membership test, in an open-addressing table.
/// Each needle is marked once the scan of the haystack finds it.
const NeedleTable = struct {
    const Bucket = struct { key: equal.LeafMatchKey, found: bool };
    buckets: []Bucket,
    unfound: usize = 0,

    fn init(allocator: std.mem.Allocator, needles: usize) error{OutOfMemory}!NeedleTable {
        const capacity = std.math.ceilPowerOfTwo(usize, @max(8, needles * 2)) catch return error.OutOfMemory;
        const buckets = try allocator.alloc(Bucket, capacity);
        for (buckets) |*bucket| bucket.* = .{ .key = .{ .class = .empty, .bits = 0 }, .found = false };
        return .{ .buckets = buckets };
    }

    pub fn retire(self: *NeedleTable, _: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        allocator.free(self.buckets);
    }

    /// Returns the bucket that holds `key`, or the empty bucket where `key`
    /// belongs.
    fn find(self: *const NeedleTable, key: equal.LeafMatchKey) *Bucket {
        const mask = self.buckets.len - 1;
        var index: usize = @intCast(key.hash() >> 32 & mask);
        while (self.buckets[index].key.class != .empty and !self.buckets[index].key.eql(key)) index = (index + 1) & mask;
        return &self.buckets[index];
    }

    fn insert(self: *NeedleTable, key: equal.LeafMatchKey) void {
        const bucket = self.find(key);
        if (bucket.key.class != .empty) return;
        bucket.key = key;
        self.unfound += 1;
    }

    fn mark(self: *NeedleTable, key: equal.LeafMatchKey) void {
        const bucket = self.find(key);
        if (bucket.key.class == .empty or bucket.found) return;
        bucket.found = true;
        self.unfound -= 1;
    }
};

/// Returns the kernel that tests membership of every needle of a flat leaf
/// in a flat haystack, in O(needles + haystack) time. The kernel runs in three
/// phases:
///
/// 1. The table phase records the needles' distinct keys in a table.
/// 2. The scan phase makes one pass over the haystack, marks the keys that the
///    haystack holds, and stops once every key is marked.
/// 3. The write phase writes the result mask from the table.
///
/// When the two leaves hold disjoint element classes, or the haystack is
/// empty, the kernel starts at the write phase, which then writes zeros.
/// Operand 0 is the needles, and operand 1 is the haystack.
fn LeafMembershipKernel(
    comptime needle_kind: value.HeapKind,
    comptime haystack_kind: value.HeapKind,
) type {
    const compatible = membershipKindsCompatible(needle_kind, haystack_kind);
    return struct {
        pub const arity = 2;
        pub const Params = void;
        pub const Output = struct {
            phase: enum { table, scan, write },
            /// Whether there is anything to search for. When there is not, the
            /// kernel starts at the write phase.
            searching: bool,
            needles: usize,
            candidates: usize,
            writer: heap.LeafWriter(.leaf_i64),
            table: NeedleTable,
            allocator: std.mem.Allocator,

            pub fn retire(self: *Output, releases: *heap.ReleaseDomain) void {
                self.writer.retire(releases);
                self.table.retire(releases, self.allocator);
            }
        };

        pub fn prepare(fiber: *Fiber, operands: [2]Value, _: void, length: usize) error{OutOfMemory}!Output {
            var writer = try heap.LeafWriter(.leaf_i64).init(fiber.allocator, length);
            errdefer writer.retirePartial(fiber.releases);
            const candidates: usize = @intCast(operands[1].list.length());
            const searching = compatible and candidates != 0;
            return .{
                .phase = if (searching) .table else .write,
                .searching = searching,
                .needles = length,
                .candidates = candidates,
                .writer = writer,
                .table = try NeedleTable.init(fiber.allocator, length),
                .allocator = fiber.allocator,
            };
        }

        pub fn chunk(_: void, operands: [2]Value, output: *Output, range: kernel_flat.Chunk, _: *Fiber) MachineError!void {
            const needles = heap.leafElements(needle_kind, operands[0].list);
            switch (output.phase) {
                .table => for (needles[range.start..range.end]) |needle| output.table.insert(equal.LeafMatchKey.of(needle_kind, needle)),
                .scan => for (heap.leafElements(haystack_kind, operands[1].list)[range.start..range.end]) |candidate| {
                    output.table.mark(equal.LeafMatchKey.of(haystack_kind, candidate));
                    if (output.table.unfound == 0) return;
                },
                .write => {
                    const out = output.writer.unpublishedRange(range.start, range.len());
                    if (!output.searching) return @memset(out, 0);
                    for (out, needles[range.start..range.end]) |*bucket, needle| {
                        bucket.* = @intFromBool(output.table.find(equal.LeafMatchKey.of(needle_kind, needle)).found);
                    }
                },
            }
        }

        pub fn done(output: *const Output) bool {
            return output.phase == .scan and output.table.unfound == 0;
        }

        pub fn next(_: *Fiber, output: *Output) MachineError!?usize {
            switch (output.phase) {
                .table => {
                    output.phase = .scan;
                    return output.candidates;
                },
                .scan => {
                    output.phase = .write;
                    return output.needles;
                },
                .write => return null,
            }
        }

        pub fn finish(output: *Output) Value {
            output.allocator.free(output.table.buckets);
            return output.writer.finish();
        }
    };
}

/// Starts membership through a typed kernel, chosen once from the two leaf
/// representations, and returns whether it did. A scalar needle is held in a
/// register at stride zero. A flat needle list writes its final i64 mask
/// directly. Needles in a generic list keep the recursive structural cursor,
/// because their result shape is itself recursive.
fn startTypedMembership(fiber: *Fiber, needle: *heap.OwnedValue, haystack: *heap.OwnedValue) MachineError!bool {
    const haystack_kind = haystack.borrow().list.kind();
    if (haystack_kind == .generic_spine) return false;
    const candidates: usize = @intCast(haystack.borrow().list.length());

    if (needle.borrow() != .list) {
        if (!scalarCanMatchKind(needle.borrow(), haystack_kind)) {
            try fiber.pushOwned(.{ .int = 0 });
            return true;
        }
        inline for (leaf_kinds) |candidate_haystack| {
            if (haystack_kind == candidate_haystack) {
                try support.Kernel(ScalarMembershipKernel(candidate_haystack)).run(fiber, .{haystack}, needle.borrow(), candidates);
                return true;
            }
        }
        unreachable;
    }

    const needle_kind = needle.borrow().list.kind();
    const needles: usize = @intCast(needle.borrow().list.length());
    if (needle_kind == .generic_spine or needles == 0) return false;
    inline for (leaf_kinds) |candidate_needle| {
        if (needle_kind == candidate_needle) inline for (leaf_kinds) |candidate_haystack| {
            if (haystack_kind == candidate_haystack) {
                try support.Kernel(LeafMembershipKernel(candidate_needle, candidate_haystack)).run(fiber, .{ needle, haystack }, {}, needles);
                return true;
            }
        };
    }
    unreachable;
}

const MembershipDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    /// The driver uses the fiber's inline driver storage, for the same reason as
    /// `kernel_dict`'s `HasDriver`: the walk is bounded work, but creating its
    /// driver need not allocate. The cursor's frame stack holds its first
    /// frame inline, so a walk that needs only one frame allocates nothing.
    /// The allocation budget test records what membership over a generic list
    /// costs.
    pub const inline_driver = true;
    needle: heap.Owned(Value),
    collection: heap.Owned(Value),
    cursor: heap.Owned(MembershipCursor),
    pub fn advance(fiber: *Fiber, self: *MembershipDriver) MachineError!machine.WorkProgress {
        return switch (try self.cursor.borrowMut().advance(fiber, fiber.workBudget())) {
            .pending => .stepped,
            .complete => |result| .{ .output = result },
        };
    }
};

const MembershipCursor = struct {
    const Node = struct { needle: Value, depth: usize };
    const Search = struct {
        needle: Value,
        candidate: usize = 0,
        match: ?equal.MatchCursor = null,
    };
    const Build = struct {
        needle: Value,
        depth: usize,
        values: heap.OwnedValueBuffer,
        index: usize = 0,
        waiting: bool = false,
        materializer: ?list.ValueMaterializer = null,
        result: ?Value = null,
    };
    const Frame = union(enum) { node: Node, search: Search, build: Build };
    releases: *heap.ReleaseDomain,
    allocator: std.mem.Allocator,
    collection: Value,
    frames: @import("poll.zig").ChunkStack(Frame),
    last: ?Value = null,

    fn init(
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
        needle: Value,
        collection: Value,
    ) error{OutOfMemory}!MembershipCursor {
        var frames = @import("poll.zig").ChunkStack(Frame).init(allocator);
        errdefer frames.deinit();
        try frames.push(.{ .node = .{ .needle = needle, .depth = 0 } });
        return .{ .releases = releases, .allocator = allocator, .collection = collection, .frames = frames };
    }
    pub fn deinit(self: *MembershipCursor) void {
        if (self.last) |last| self.releases.releaseValue(last);
        while (self.frames.pop()) |frame_value| self.deinitFrame(frame_value);
        self.frames.deinit();
        self.* = undefined;
    }
    fn deinitFrame(self: *MembershipCursor, frame_value: Frame) void {
        switch (frame_value) {
            .node => {},
            .search => |search_value| if (search_value.match) |cursor_value| {
                var cursor = cursor_value;
                cursor.deinit();
            },
            .build => |build_value| {
                var build = build_value;
                if (build.materializer) |*materializer| materializer.retire(self.releases);
                build.values.deinit();
                if (build.result) |result| self.releases.releaseValue(result);
            },
        }
    }
    fn delegates(frame: *const Frame) bool {
        return switch (frame.*) {
            .build => |*build| build.result == null and !build.waiting and build.index == build.values.capacity(),
            .search => |*search| search.match != null,
            .node => false,
        };
    }
    pub fn advance(self: *MembershipCursor, fiber: *Fiber, work: *poll.WorkBudget) MachineError!IndexProgress {
        while (true) {
            // A frame that passes work to a nested cursor is charged by that
            // cursor. Charging the frame first would starve the nested cursor,
            // which would then receive only one unit at a time.
            if (self.frames.topPtr()) |top| {
                if (!delegates(top) and !work.spend()) return .pending;
            }

            var frame = self.frames.pop() orelse {
                const result = self.last.?;
                self.last = null;
                return .{ .complete = result };
            };
            errdefer self.deinitFrame(frame);
            switch (frame) {
                .node => |node| {
                    if (node.depth >= support.max_depth and node.needle == .list)
                        return fiber.fail(.domain, "membership nesting exceeds 256 levels");
                    if (node.needle != .list) {
                        try self.frames.push(.{ .search = .{ .needle = node.needle } });
                    } else {
                        var values = try heap.OwnedValueBuffer.init(
                            self.releases,
                            @intCast(node.needle.list.length()),
                        );
                        errdefer values.deinit();
                        try self.frames.reserve(1);
                        self.frames.pushReserved(.{ .build = .{
                            .needle = node.needle,
                            .depth = node.depth,
                            .values = values.take(),
                        } });
                    }
                },
                .search => |*search| {
                    const count: usize = @intCast(self.collection.list.length());
                    if (search.candidate == count) {
                        self.last = .{ .int = 0 };
                        continue;
                    }
                    // A candidate without structure, compared with a needle
                    // without structure, needs one comparison. Only a
                    // structured pair needs the nested comparison cursor and
                    // its shared budget.
                    const candidate_value = list.atUnchecked(self.collection, search.candidate);
                    if (equal.matchWithoutStructure(search.needle, candidate_value)) |matches| {
                        if (matches) {
                            self.last = .{ .int = 1 };
                            continue;
                        }
                        search.candidate += 1;
                        try self.frames.push(.{ .search = search.* });
                        continue;
                    }
                    if (search.match == null) search.match = try .init(
                        self.allocator,
                        search.needle,
                        candidate_value,
                    );
                    switch (try search.match.?.advance(work)) {
                        .pending => {
                            try self.frames.push(.{ .search = search.* });
                            return .pending;
                        },
                        .complete => |matches| {
                            search.match.?.deinit();
                            search.match = null;
                            if (matches) {
                                self.last = .{ .int = 1 };
                            } else {
                                search.candidate += 1;
                                try self.frames.push(.{ .search = search.* });
                            }
                            continue;
                        },
                    }
                },
                .build => |*build| {
                    if (build.result) |result| {
                        build.values.deinit();
                        build.result = null;
                        self.last = result;
                        continue;
                    }
                    if (build.waiting) {
                        build.values.appendOwned(self.last.?);
                        self.last = null;
                        build.index += 1;
                        build.waiting = false;
                    }
                    if (build.index != build.values.capacity()) {
                        const index = build.index;
                        build.waiting = true;
                        try self.frames.reserve(2);
                        self.frames.pushReserved(.{ .build = build.* });
                        self.frames.pushReserved(.{ .node = .{
                            .needle = list.atUnchecked(build.needle, index),
                            .depth = build.depth + 1,
                        } });
                        continue;
                    }
                    if (build.materializer == null)
                        build.materializer = .init(self.allocator, build.values.values());
                    try self.frames.reserve(1);
                    if (work.exhausted()) {
                        self.frames.pushReserved(.{ .build = build.* });
                        return .pending;
                    }
                    switch (try build.materializer.?.advance(work)) {
                        .pending => {
                            self.frames.pushReserved(.{ .build = build.* });
                            return .pending;
                        },
                        .complete => |result| {
                            build.result = result;
                            self.frames.pushReserved(.{ .build = build.* });
                            continue;
                        },
                    }
                },
            }
        }
        return .pending;
    }
};

fn razePrimitive(fiber: *Fiber) MachineError!void {
    var collection = try fiber.popList();
    defer collection.deinit();
    try fiber.runDriver(RazeDriver{ .collection = .init(collection.take()) });
}

/// The typed result buffer of `raze`, held in a type that retires it if the
/// raze is cancelled.
const RazeOutput = struct {
    builder: heap.AnyListBuilder,
    pub fn retire(self: *RazeOutput, releases: *heap.ReleaseDomain) void {
        self.builder.retirePartial(releases);
    }
};

/// The driver for `raze`, which flattens one level. When `list.ListProfile`
/// joins the representations of the non-empty children into one leaf
/// representation (one element class, widened to the widest child), each
/// child's slice is copied directly into the result. Otherwise the children
/// are read into boxed values, and the result is profiled.
const RazeDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    collection: heap.Owned(Value),
    phase: enum { count, fill, typed_fill, materialize } = .count,
    index: usize = 0,
    child_index: usize = 0,
    total: usize = 0,
    /// The join of the children's representations. Any element that is not a
    /// typed leaf makes the join mixed.
    profile: list.ListProfile = .{},
    /// The last child representation that was joined. The next child usually
    /// has the same representation.
    joined_kind: ?value.HeapKind = null,
    values: ?heap.Owned([]Value) = null,
    output: ?heap.Owned(RazeOutput) = null,
    destination: usize = 0,
    materializer: ?heap.Owned(list.ValueMaterializer) = null,

    fn classify(self: *RazeDriver, item: Value) void {
        if (item != .list) {
            self.profile = .{ .kind = .mixed };
            return;
        }
        if (item.list.length() == 0) return;
        const kind = item.list.kind();
        if (self.joined_kind == kind) return;
        self.joined_kind = kind;
        self.profile = self.profile.join(list.ListProfile.ofKind(kind));
    }

    /// Copies `out.len` elements of `child`, starting at `from`, into `out`.
    /// The profile joined `child`'s representation into `out`'s. The
    /// collection that this driver owns keeps `child` alive, so the copy reads
    /// `child` in place.
    fn copyChild(comptime out_kind: value.HeapKind, out: []heap.LeafElement(out_kind), child: *heap.ListHandle, from: usize) void {
        switch (child.kind()) {
            inline .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => |kind| {
                if (comptime list.ListProfile.joinKinds(kind, out_kind) != out_kind) unreachable else {
                    copyWidened(heap.LeafElement(out_kind), out, heap.leafElements(kind, child)[from..][0..out.len]);
                }
            },
            .generic_spine, .dict, .task, .port, .address => unreachable,
        }
    }

    pub fn advance(fiber: *Fiber, self: *RazeDriver) MachineError!machine.WorkProgress {
        const count: usize = @intCast(self.collection.borrow().list.length());
        const work = fiber.workBudget();
        while (!work.exhausted()) switch (self.phase) {
            .count => {
                if (self.index == count) {
                    self.index = 0;
                    const kind = self.profile.heapKind();
                    if (kind != .generic_spine) {
                        self.output = .init(.{ .builder = try heap.AnyListBuilder.init(
                            fiber.allocator,
                            kind,
                            self.total,
                            self.total,
                        ) });
                        self.phase = .typed_fill;
                        continue;
                    }
                    self.values = .init(try fiber.allocator.alloc(Value, self.total));
                    self.phase = .fill;
                    continue;
                }
                // Each child costs one unit, and the loop counts a run of
                // children that the turn can pay for.
                const end = self.index + work.take(count - self.index);
                var total = self.total;
                defer self.total = total;
                while (self.index != end) : (self.index += 1) {
                    const item = list.atUnchecked(self.collection.borrow(), self.index);
                    self.classify(item);
                    const contribution: usize = if (item == .list) @intCast(item.list.length()) else 1;
                    total = std.math.add(usize, total, contribution) catch
                        return fiber.fail(.overflow, "raze result is too large");
                }
            },
            .typed_fill => {
                // One loop per result representation processes the children
                // in order while the turn lasts. A child costs one unit plus
                // one unit per element, and a child that the budget cannot
                // finish resumes here.
                switch (self.output.?.borrowMut().builder) {
                    .generic => unreachable,
                    inline else => |*builder, tag| {
                        const out = builder.items();
                        // A typed result means that every element is a list,
                        // so the collection is a `generic_spine` of lists.
                        const children = heap.valuesConst(self.collection.borrow().list);
                        var index = self.index;
                        var destination = self.destination;
                        var child_index = self.child_index;
                        defer {
                            self.index = index;
                            self.destination = destination;
                            self.child_index = child_index;
                        }
                        while (index != count and !work.exhausted()) {
                            const child = children[index].list;
                            const length: usize = @intCast(child.length());
                            if (child_index == length) {
                                // An empty child copies nothing, and its
                                // storage may have a kind that `copyChild`
                                // does not handle.
                                child_index = 0;
                                index += 1;
                                _ = work.spend();
                                continue;
                            }
                            const run = work.take(length - child_index);
                            copyChild(comptime builderKind(tag), out[destination..][0..run], child, child_index);
                            destination += run;
                            child_index += run;
                            if (child_index != length) break;
                            child_index = 0;
                            index += 1;
                            _ = work.spend();
                        }
                    },
                }
                if (self.index == count) {
                    var output = self.output.?.take();
                    self.output = null;
                    return .{ .output = .{ .list = output.builder.finish() } };
                }
            },
            .fill => {
                if (self.index == count) {
                    self.materializer = .init(list.ValueMaterializer.init(
                        fiber.allocator,
                        self.values.?.borrow(),
                    ));
                    self.phase = .materialize;
                    continue;
                }
                const item = list.atUnchecked(self.collection.borrow(), self.index);
                if (item != .list) {
                    self.values.?.borrow()[self.destination] = item;
                    self.destination += 1;
                    self.index += 1;
                } else if (self.child_index == item.list.length()) {
                    self.child_index = 0;
                    self.index += 1;
                    _ = work.spend();
                    continue;
                } else {
                    self.values.?.borrow()[self.destination] = list.atUnchecked(item, self.child_index);
                    self.destination += 1;
                    self.child_index += 1;
                }
                _ = work.spend();
            },
            .materialize => return switch (try self.materializer.?.borrowMut().advance(work)) {
                .pending => .stepped,
                .complete => |result| .{ .output = result },
            },
        };
        return .stepped;
    }
};

fn catPrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var right = try fiber.popValue();
    defer right.deinit();
    var left = try fiber.popValue();
    defer left.deinit();
    if (left.borrow() != .list or right.borrow() != .list) return fiber.typeError("two lists");
    const left_count: usize = @intCast(left.borrow().list.length());
    const right_count: usize = @intCast(right.borrow().list.length());
    if (left_count == 0 and right_count == 0 and (left.borrow().isString() or right.borrow().isString())) {
        return fiber.pushOwned(try emptyLike(
            fiber.allocator,
            if (left.borrow().isString()) left.borrow() else right.borrow(),
        ));
    }
    try ListCopyDriver.installCat(fiber, &left, &right, left_count, right_count);
}

fn firstPrimitive(fiber: *Fiber) MachineError!void {
    var collection = try fiber.popList();
    defer collection.deinit();
    if (collection.borrow().list.length() == 0) return fiber.fail(.domain, "first requires a non-empty list");
    try fiber.pushBorrowed(list.atUnchecked(collection.borrow(), 0));
}

fn restPrimitive(fiber: *Fiber) MachineError!void {
    var collection = try fiber.popList();
    defer collection.deinit();
    const count: usize = @intCast(collection.borrow().list.length());
    if (count == 0) return fiber.fail(.domain, "rest requires a non-empty list");
    if (count == 1) return fiber.pushOwned(try emptyLike(fiber.allocator, collection.borrow()));
    try ListCopyDriver.installOne(fiber, &collection, 1, count, false);
}

fn takePrimitive(fiber: *Fiber) MachineError!void {
    var collection, var count_value = try fiber.popPair();
    defer count_value.deinit();
    defer collection.deinit();
    if (collection.borrow() != .list or count_value.borrow() != .int) {
        return fiber.typeError("a list and an integer count");
    }
    const source_count: usize = @intCast(collection.borrow().list.length());
    const result_count = std.math.cast(usize, unsignedMagnitude(count_value.borrow().int)) orelse
        return fiber.fail(.overflow, "take length exceeds addressable size");
    if (result_count == 0) {
        return fiber.pushOwned(try emptyLike(fiber.allocator, collection.borrow()));
    }
    if (result_count != 0 and source_count == 0) {
        return fiber.fail(.domain, "take cannot cycle an empty list");
    }
    const start = if (result_count == 0 or count_value.borrow().int >= 0)
        0
    else
        (source_count - (result_count % source_count)) % source_count;
    if (try startTypedSlice(
        fiber,
        &collection,
        .{ .cyclic = .{ .start = start } },
        result_count,
    )) return;
    const values = try fiber.allocator.alloc(Value, result_count);
    try fiber.runDriver(TakeDriver{
        .collection = .init(collection.take()),
        .values = .init(values),
        .source_index = start,
        .source_count = source_count,
        .materializer = .init(list.ValueMaterializer.init(fiber.allocator, values)),
    });
}

/// Implements `rotate`. A rotation is a cyclic copy of the whole list,
/// starting from the element that the count selects, so it shares `take`'s
/// typed and boxed copy paths.
fn rotatePrimitive(fiber: *Fiber) MachineError!void {
    var collection, var count_value = try fiber.popPair();
    defer count_value.deinit();
    defer collection.deinit();
    if (collection.borrow() != .list or count_value.borrow() != .int) {
        return fiber.typeError("a list and an integer count");
    }
    const count: usize = @intCast(collection.borrow().list.length());
    if (count == 0) return fiber.pushOwned(collection.take());
    const start: usize = @intCast(@mod(count_value.borrow().int, @as(i64, @intCast(count))));
    if (try startTypedSlice(
        fiber,
        &collection,
        .{ .cyclic = .{ .start = start } },
        count,
    )) return;
    const values = try fiber.allocator.alloc(Value, count);
    try fiber.runDriver(TakeDriver{
        .collection = .init(collection.take()),
        .values = .init(values),
        .source_index = start,
        .source_count = count,
        .materializer = .init(list.ValueMaterializer.init(fiber.allocator, values)),
    });
}

const TakeDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    collection: heap.Owned(Value),
    values: heap.Owned([]Value),
    result_index: usize = 0,
    source_index: usize,
    source_count: usize,
    materializing: bool = false,
    materializer: heap.Owned(list.ValueMaterializer),

    pub fn advance(
        fiber: *Fiber,
        self: *TakeDriver,
    ) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        const values = self.values.borrow();
        while (!self.materializing and !work.exhausted() and self.result_index < values.len) {
            values[self.result_index] = list.atUnchecked(self.collection.borrow(), self.source_index);
            self.result_index += 1;
            self.source_index += 1;
            if (self.source_index == self.source_count) self.source_index = 0;
            _ = work.spend();
        }
        if (self.result_index != values.len) return .stepped;
        self.materializing = true;
        if (work.exhausted()) return .stepped;
        return switch (try self.materializer.borrowMut().advance(work)) {
            .pending => .stepped,
            .complete => |result| .{ .output = result },
        };
    }
};

fn dropPrimitive(fiber: *Fiber) MachineError!void {
    var collection, var count_value = try fiber.popPair();
    defer count_value.deinit();
    defer collection.deinit();
    if (collection.borrow() != .list or count_value.borrow() != .int) {
        return fiber.typeError("a list and an integer count");
    }
    const count: usize = @intCast(collection.borrow().list.length());
    const magnitude: usize = @intCast(@min(unsignedMagnitude(count_value.borrow().int), count));
    const bounds: struct { start: usize, end: usize } = if (count_value.borrow().int >= 0)
        .{ .start = magnitude, .end = count }
    else
        .{ .start = 0, .end = count - magnitude };
    if (bounds.start == bounds.end)
        return fiber.pushOwned(try emptyLike(fiber.allocator, collection.borrow()));
    try ListCopyDriver.installOne(fiber, &collection, bounds.start, bounds.end, false);
}

fn reversePrimitive(fiber: *Fiber) MachineError!void {
    var collection = try fiber.popList();
    defer collection.deinit();
    const count: usize = @intCast(collection.borrow().list.length());
    if (count == 0) return fiber.pushOwned(try emptyLike(fiber.allocator, collection.borrow()));
    try ListCopyDriver.installOne(fiber, &collection, 0, count, true);
}

const ListCopyDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    left: heap.Owned(Value),
    right: ?heap.Owned(Value) = null,
    /// An atom placed before `left`'s elements, for `cons`.
    head: ?heap.Owned(Value) = null,
    start: usize,
    end: usize,
    left_count: usize = 0,
    reverse: bool = false,
    values: heap.Owned([]Value),
    index: usize = 0,
    materializer: heap.Owned(list.ValueMaterializer),

    fn installOne(
        fiber: *Fiber,
        collection: *heap.OwnedValue,
        start: usize,
        end: usize,
        reverse: bool,
    ) MachineError!void {
        if (try startTypedSlice(
            fiber,
            collection,
            if (reverse) .{ .reversed = .{ .end = end } } else .{ .contiguous = .{ .start = start } },
            end - start,
        )) return;
        const values = try fiber.allocator.alloc(Value, end - start);
        try fiber.runDriver(ListCopyDriver{
            .left = .init(collection.take()),
            .start = start,
            .end = end,
            .reverse = reverse,
            .values = .init(values),
            .materializer = .init(.init(fiber.allocator, values)),
        });
    }

    fn installCons(fiber: *Fiber, item: *heap.OwnedValue, collection: *heap.OwnedValue) MachineError!void {
        const count: usize = @intCast(collection.borrow().list.length());
        const values = try fiber.allocator.alloc(Value, count + 1);
        try fiber.runDriver(ListCopyDriver{
            .left = .init(collection.take()),
            .head = .init(item.take()),
            .start = 0,
            .end = count + 1,
            .values = .init(values),
            .materializer = .init(.init(fiber.allocator, values)),
        });
    }

    fn installCat(
        fiber: *Fiber,
        left: *heap.OwnedValue,
        right: *heap.OwnedValue,
        left_count: usize,
        right_count: usize,
    ) MachineError!void {
        if (try startTypedConcat(
            fiber,
            left,
            right,
            left_count,
            left_count + right_count,
        )) return;
        const values = try fiber.allocator.alloc(Value, left_count + right_count);
        try fiber.runDriver(ListCopyDriver{
            .left = .init(left.take()),
            .right = .init(right.take()),
            .start = 0,
            .end = left_count + right_count,
            .left_count = left_count,
            .values = .init(values),
            .materializer = .init(.init(fiber.allocator, values)),
        });
    }

    pub fn advance(fiber: *Fiber, self: *ListCopyDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        const values = self.values.borrow();
        while (self.index != values.len and work.spend()) {
            if (self.head) |*head| {
                values[self.index] = if (self.index == 0)
                    head.borrow()
                else
                    list.atUnchecked(self.left.borrow(), self.index - 1);
            } else if (self.right) |*right| {
                values[self.index] = if (self.index < self.left_count)
                    list.atUnchecked(self.left.borrow(), self.index)
                else
                    list.atUnchecked(right.borrow(), self.index - self.left_count);
            } else {
                const source = if (self.reverse) self.end - self.index - 1 else self.start + self.index;
                values[self.index] = list.atUnchecked(self.left.borrow(), source);
            }
            self.index += 1;
        }
        if (self.index != values.len or work.exhausted()) return .stepped;
        return switch (try self.materializer.borrowMut().advance(work)) {
            .pending => .stepped,
            .complete => |result| .{ .output = result },
        };
    }
};

fn emptyLike(allocator: std.mem.Allocator, collection: Value) MachineError!Value {
    return list.emptyLike(allocator, collection) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotAList => unreachable,
    };
}

fn rangePrimitive(fiber: *Fiber) MachineError!void {
    var count_value = try fiber.popValue();
    defer count_value.deinit();
    if (count_value.borrow() != .int) return fiber.typeError("a non-negative integer");
    if (count_value.borrow().int < 0) return fiber.fail(.domain, "range requires a non-negative integer");
    const count = std.math.cast(usize, count_value.borrow().int) orelse
        return fiber.fail(.overflow, "range length exceeds addressable size");
    // `range` knows its element width before it fills, so it chooses its
    // builder first and never needs a boxed intermediate.
    try support.Kernel(RangeKernel).run(fiber, .{}, {}, count);
}

/// The kernel that fills the typed result buffer of `range` in place. There
/// is no intermediate, because the element type is known before the first
/// store.
const RangeKernel = struct {
    pub const arity = 0;
    pub const Params = void;
    pub const Output = support.LeafResult(.leaf_i64);
    pub const result: ?support.ResultShape = .{ .kind = .leaf_i64, .overwritable = &.{} };

    pub fn chunk(_: void, _: [0]Value, output: *Output, range: kernel_flat.Chunk, _: *Fiber) MachineError!void {
        for (output.range(range.start, range.len()), range.start..) |*target, index| target.* = @intCast(index);
    }

    pub const finish = Output.finish;
};

fn lenPrimitive(fiber: *Fiber) MachineError!void {
    var collection = try fiber.popList();
    defer collection.deinit();
    try fiber.pushOwned(.{ .int = @intCast(collection.borrow().list.length()) });
}

const ShapeProgress = union(enum) { pending, complete: []usize, ragged, too_deep };

const ShapeCursor = struct {
    const Action = union(enum) {
        visit: struct { item: Value, depth: usize },
        children: struct { collection: Value, depth: usize, index: usize },
    };
    allocator: std.mem.Allocator,
    actions: @import("poll.zig").ChunkStack(Action),
    dimensions: [support.max_depth]usize = @splat(0),
    rank: usize = 0,
    leaf_depth: ?usize = null,

    fn init(allocator: std.mem.Allocator, collection: Value) error{OutOfMemory}!ShapeCursor {
        var actions = @import("poll.zig").ChunkStack(Action).init(allocator);
        errdefer actions.deinit();
        try actions.push(.{ .visit = .{ .item = collection, .depth = 0 } });
        return .{ .allocator = allocator, .actions = actions };
    }

    pub fn deinit(self: *ShapeCursor) void {
        self.actions.deinit();
        self.* = undefined;
    }

    pub fn advance(self: *ShapeCursor, work: *poll.WorkBudget) error{OutOfMemory}!ShapeProgress {
        while (work.spend()) {
            const action = self.actions.pop() orelse {
                const result = try self.allocator.alloc(usize, self.rank);
                @memcpy(result, self.dimensions[0..self.rank]);
                return .{ .complete = result };
            };
            switch (action) {
                .visit => |visit| {
                    if (visit.item != .list) {
                        if (self.leaf_depth) |depth| {
                            if (depth != visit.depth) return .ragged;
                        } else self.leaf_depth = visit.depth;
                        continue;
                    }
                    if (visit.depth == support.max_depth) return .too_deep;
                    const count: usize = @intCast(visit.item.list.length());
                    if (visit.depth < self.rank) {
                        if (self.dimensions[visit.depth] != count) return .ragged;
                    } else {
                        if (self.leaf_depth != null) return .ragged;
                        self.dimensions[visit.depth] = count;
                        self.rank = visit.depth + 1;
                    }
                    if (count == 0) {
                        const depth = visit.depth + 1;
                        if (self.leaf_depth) |expected| {
                            if (expected != depth) return .ragged;
                        } else self.leaf_depth = depth;
                    } else try self.actions.push(.{ .children = .{
                        .collection = visit.item,
                        .depth = visit.depth + 1,
                        .index = 0,
                    } });
                },
                .children => |children| {
                    const count: usize = @intCast(children.collection.list.length());
                    if (children.index + 1 != count) try self.actions.push(.{ .children = .{
                        .collection = children.collection,
                        .depth = children.depth,
                        .index = children.index + 1,
                    } });
                    try self.actions.push(.{ .visit = .{
                        .item = list.atUnchecked(children.collection, children.index),
                        .depth = children.depth,
                    } });
                },
            }
        }
        return .pending;
    }
};

fn shapePrimitive(fiber: *Fiber) MachineError!void {
    var collection = try fiber.popList();
    defer collection.deinit();
    const cursor = try ShapeCursor.init(fiber.allocator, collection.borrow());
    try fiber.runDriver(ShapeDriver{
        .collection = .init(collection.take()),
        .cursor = .init(cursor),
    });
}

const ShapeDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    collection: heap.Owned(Value),
    cursor: heap.Owned(ShapeCursor),
    dimensions: ?heap.Owned([]usize) = null,

    pub fn advance(fiber: *Fiber, self: *ShapeDriver) MachineError!machine.WorkProgress {
        if (self.dimensions == null) switch (try self.cursor.borrowMut().advance(fiber.workBudget())) {
            .pending => return .stepped,
            .ragged => return fiber.fail(.shape, "shape requires a rectangular list"),
            .too_deep => return fiber.fail(.shape, "shape nesting exceeds 256 levels"),
            .complete => |dimensions| self.dimensions = .init(dimensions),
        };
        const dimensions = self.dimensions.?.borrow();
        var writer = try heap.LeafWriter(.leaf_i64).init(fiber.allocator, dimensions.len);
        errdefer writer.retirePartial(fiber.releases);
        var values: [support.max_depth]i64 = undefined;
        for (dimensions, values[0..dimensions.len]) |dimension, *destination| destination.* = @intCast(dimension);
        writer.writeRange(0, values[0..dimensions.len]);
        return .{ .output = writer.finish() };
    }
};

fn flipPrimitive(fiber: *Fiber) MachineError!void {
    var collection = try fiber.popValue();
    defer collection.deinit();
    if (collection.borrow() != .list) return fiber.typeError("a rectangular list");
    const source = collection.borrow();
    const validation: FlipDriver.Validation = if (source.list.length() == 0)
        .{ .flat = 0 }
    else switch (list.atUnchecked(source, 0)) {
        .list => |row| .{ .rows = .{ .columns = @intCast(row.length()), .next = 1 } },
        else => .{ .flat = 1 },
    };
    const leaf_kind: ?value.HeapKind = if (validation == .rows)
        FlipDriver.leafKind(list.atUnchecked(source, 0).list.kind())
    else
        null;
    try fiber.runDriver(FlipDriver{
        .collection = .init(collection.take()),
        .validation = validation,
        .leaf_kind = leaf_kind,
    });
}

const FlipDriver = struct {
    // Only the two transposed axes belong to `flip`, and the elements are
    // opaque values to it. `ShapeCursor`'s recursive rectangularity contract
    // belongs to `shape`.
    const Validation = union(enum) {
        flat: usize,
        rows: struct { columns: usize, next: usize },
        ready: usize,
    };

    collection: heap.Owned(Value),
    validation: Validation,
    /// The one leaf representation that every row shares, or null once any
    /// row differs. Rows of one representation transpose without boxing any
    /// element.
    leaf_kind: ?value.HeapKind = null,
    /// The typed path: every column is scattered into one flat buffer, which
    /// is then split into the result rows.
    typed: ?heap.Owned(RazeOutput) = null,
    flat: ?heap.Owned(Value) = null,
    result_rows: ?heap.Owned(heap.OwnedValueBuffer) = null,
    cells: ?heap.Owned([]Value) = null,
    column: usize = 0,
    row: usize = 0,
    inner: ?heap.Owned(list.ValueMaterializer) = null,
    outer: ?heap.Owned(list.ValueMaterializer) = null,

    pub fn advance(fiber: *Fiber, self: *FlipDriver) MachineError!machine.WorkProgress {
        const rows: usize = @intCast(self.collection.borrow().list.length());
        const columns = switch (self.validation) {
            .flat => |*next| {
                while (next.* != rows and fiber.workBudget().spend()) : (next.* += 1) {
                    if (list.atUnchecked(self.collection.borrow(), next.*) == .list)
                        return fiber.fail(.shape, "flip requires rows of the same length");
                }
                if (next.* != rows) return .stepped;
                try fiber.pushBorrowed(self.collection.borrow());
                return .completed;
            },
            .rows => |*validation| {
                while (validation.next != rows and fiber.workBudget().spend()) : (validation.next += 1) {
                    const row = list.atUnchecked(self.collection.borrow(), validation.next);
                    if (row != .list or row.list.length() != validation.columns)
                        return fiber.fail(.shape, "flip requires rows of the same length");
                    if (self.leaf_kind != null and row.list.kind() != self.leaf_kind.?) self.leaf_kind = null;
                }
                if (validation.next != rows) return .stepped;
                // Zero-width rows transpose to zero rows. As in K, the empty
                // result has no element that could hold the old row count.
                if (validation.columns == 0)
                    return .{ .output = try emptyLike(fiber.allocator, self.collection.borrow()) };
                self.validation = .{ .ready = validation.columns };
                return .stepped;
            },
            .ready => |columns| columns,
        };
        if (self.leaf_kind) |kind| return self.advanceTyped(fiber, kind, rows, columns);
        if (self.result_rows == null) {
            self.result_rows = .init(try .init(fiber.releases, columns));
            self.cells = .init(try fiber.allocator.alloc(Value, rows));
            return .stepped;
        }
        if (self.outer) |*outer| return switch (try outer.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |result| .{ .output = result },
        };
        if (self.inner) |*inner| switch (try inner.borrowMut().advance(fiber.workBudget())) {
            .pending => return .stepped,
            .complete => |row_value| {
                inner.deinit(fiber.releases, fiber.allocator);
                self.inner = null;
                self.result_rows.?.borrowMut().appendOwned(row_value);
                self.column += 1;
                self.row = 0;
                if (self.column == columns) {
                    self.outer = .init(.init(
                        fiber.allocator,
                        self.result_rows.?.borrow().values(),
                    ));
                }
                return .stepped;
            },
        };
        while (self.row != rows and fiber.workBudget().spend()) : (self.row += 1) {
            const source_row = list.atUnchecked(self.collection.borrow(), self.row);
            self.cells.?.borrow()[self.row] = list.atUnchecked(source_row, self.column);
        }
        if (self.row == rows) self.inner = .init(.init(
            fiber.allocator,
            self.cells.?.borrow(),
        ));
        return .stepped;
    }

    fn leafKind(kind: value.HeapKind) ?value.HeapKind {
        return switch (kind) {
            .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => kind,
            .generic_spine, .dict, .task, .port, .address => null,
        };
    }

    /// Scatters every row into the column-major flat buffer, and then splits
    /// that buffer into one typed row per column. During the scatter, `row`
    /// and `column` index the source. During the split, they index the current
    /// result row and the position within it.
    fn advanceTyped(
        self: *FlipDriver,
        fiber: *Fiber,
        kind: value.HeapKind,
        rows: usize,
        columns: usize,
    ) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        if (self.flat == null) {
            if (self.typed == null) {
                const total = std.math.mul(usize, rows, columns) catch
                    return fiber.fail(.overflow, "flip result is too large");
                self.typed = .init(.{ .builder = try heap.AnyListBuilder.init(fiber.allocator, kind, total, total) });
                self.result_rows = .init(try .init(fiber.releases, columns));
                return .stepped;
            }
            while (self.row != rows and !work.exhausted()) {
                // A group of consecutive rows writes consecutive elements of
                // each column, so every cache line that the scatter touches is
                // filled.
                const group = @min(scatter_group, rows - self.row);
                var children: [scatter_group]*heap.ListHandle = undefined;
                for (children[0..group], self.row..) |*child, index|
                    child.* = list.atUnchecked(self.collection.borrow(), index).list;
                const run = @max(1, work.take((columns - self.column) * group) / group);
                switch (self.typed.?.borrowMut().builder) {
                    .generic => unreachable,
                    inline else => |*builder| scatterRows(
                        @TypeOf(builder.items()[0]),
                        builder.items(),
                        children[0..group],
                        self.row,
                        rows,
                        self.column,
                        @min(run, columns - self.column),
                        fiber.releases,
                    ),
                }
                self.column += @min(run, columns - self.column);
                if (self.column == columns) {
                    self.column = 0;
                    self.row += group;
                }
            }
            if (self.row != rows) return .stepped;
            var output = self.typed.?.take();
            self.typed = null;
            self.flat = .init(.{ .list = output.builder.finish() });
            self.row = 0;
            return .stepped;
        }
        const spine = self.result_rows.?.borrowMut();
        while (!work.exhausted()) {
            if (self.typed == null) {
                if (spine.len() == columns) return .{ .output = spine.takeList() };
                self.typed = .init(.{ .builder = try heap.AnyListBuilder.init(fiber.allocator, kind, rows, rows) });
                self.row = 0;
            }
            const run = work.take(rows - self.row);
            switch (self.typed.?.borrowMut().builder) {
                .generic => unreachable,
                inline else => |*builder, tag| RazeDriver.copyChild(
                    comptime builderKind(tag),
                    builder.items()[self.row..][0..run],
                    self.flat.?.borrow().list,
                    spine.len() * rows + self.row,
                ),
            }
            self.row += run;
            if (self.row == rows) {
                var output = self.typed.?.take();
                self.typed = null;
                spine.appendOwned(.{ .list = output.builder.finish() });
            }
        }
        return .stepped;
    }

    const scatter_group = 8;

    /// Writes `count` elements of each of the consecutive rows that start at
    /// `first`, beginning at column `from`, to their transposed positions
    /// `column * rows + row` in the flat buffer. The readers that the function
    /// acquires live only for this call.
    fn scatterRows(
        comptime Out: type,
        out: []Out,
        children: []const *heap.ListHandle,
        first: usize,
        rows: usize,
        from: usize,
        count: usize,
        releases: *heap.ReleaseDomain,
    ) void {
        switch (children[0].kind()) {
            inline .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => |kind| {
                if (comptime heap.LeafElement(kind) != Out) unreachable;
                var readers: [scatter_group]heap.LeafReader(kind) = undefined;
                var sources: [scatter_group][]const Out = undefined;
                for (children, readers[0..children.len], sources[0..children.len]) |child, *reader, *source| {
                    reader.* = heap.LeafReader(kind).acquire(child);
                    source.* = reader.slice();
                }
                defer for (readers[0..children.len]) |*reader| reader.release(releases);
                for (from..from + count) |column| {
                    const line = out[column * rows + first ..][0..children.len];
                    for (line, sources[0..children.len]) |*target, source| target.* = source[column];
                }
            },
            .generic_spine, .dict, .task, .port, .address => unreachable,
        }
    }

    pub const ownership: heap.DriverOwnership = .fields;
};

fn reshapePrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var shape_value = try fiber.popValue();
    defer shape_value.deinit();
    var collection = try fiber.popValue();
    defer collection.deinit();
    if (collection.borrow() != .list or shape_value.borrow() != .list) {
        return fiber.typeError("a list and a non-empty integer shape");
    }
    const rank: usize = @intCast(shape_value.borrow().list.length());
    if (rank == 0) return fiber.fail(.shape, "reshape requires a non-empty shape");
    if (rank > support.max_depth) return fiber.fail(.shape, "reshape rank exceeds 256");
    // Reshaping a flat source to rank one is exactly a typed cyclic copy. The
    // higher-rank builder still constructs nested lists. A zero-length result
    // also stays on that path, so that its empty representation does not
    // change only because the source is a leaf.
    if (collection.borrow().list.kind() != .generic_spine) {
        const dimension = list.atUnchecked(shape_value.borrow(), 0);
        if (dimension != .int) return fiber.typeError("an integer shape");
        if (dimension.int < 0) return fiber.failAtIndex(
            .shape,
            "reshape dimensions must be non-negative",
            0,
        );
        const count = std.math.cast(usize, dimension.int) orelse
            return fiber.failAtIndex(.overflow, "reshape dimension exceeds addressable size", 0);
        const source_count: usize = @intCast(collection.borrow().list.length());
        if (rank == 1 and count != 0) {
            if (source_count == 0) return fiber.fail(
                .domain,
                "reshape cannot fill a non-empty shape from empty data",
            );
            if (try startTypedSlice(
                fiber,
                &collection,
                .{ .cyclic = .{ .start = 0 } },
                count,
            )) return;
        }
        if (rank == 2 and source_count != 0 and try startTypedMatrix(
            fiber,
            &collection,
            count,
            list.atUnchecked(shape_value.borrow(), 1),
        )) return;
    }
    const dimensions = try fiber.allocator.alloc(usize, rank);
    var dimensions_owner: ?[]usize = dimensions;
    errdefer if (dimensions_owner) |owned| fiber.allocator.free(owned);
    const ravel = try RavelCursor.init(fiber.allocator, collection.borrow(), null);
    dimensions_owner = null;
    try fiber.runDriver(ReshapeDriver{
        .collection = .init(collection.take()),
        .shape_value = .init(shape_value.take()),
        .dimensions = .init(dimensions),
        .ravel = .init(ravel),
    });
}

/// Starts a rank-two reshape of a non-empty typed leaf and returns true.
/// Every row is a cyclic typed copy, and the result is one generic list of
/// those rows, which is exactly what the generic builder produces from the
/// same elements. The function returns false without consuming anything when
/// the column dimension is not a positive integer or the volume is zero. The
/// generic driver then performs the validation and reports its errors.
fn startTypedMatrix(
    fiber: *Fiber,
    source: *heap.OwnedValue,
    rows: usize,
    columns_value: Value,
) MachineError!bool {
    if (columns_value != .int or columns_value.int <= 0 or rows == 0) return false;
    const columns = std.math.cast(usize, columns_value.int) orelse return false;
    const volume = std.math.mul(usize, rows, columns) catch return false;
    const source_kind = source.borrow().list.kind();
    inline for (leaf_kinds) |candidate| {
        if (candidate == source_kind) {
            try support.Kernel(MatrixKernel(candidate)).run(fiber, .{source}, .{ .rows = rows, .columns = columns }, volume);
            return true;
        }
    }
    return false;
}

/// Returns the kernel that builds the rows of a typed matrix reshape, with one
/// position per element. Each range fills the current row, and it starts the
/// next row when the current one is complete.
fn MatrixKernel(comptime kind: value.HeapKind) type {
    return struct {
        pub const arity = 1;
        pub const Params = struct { rows: usize, columns: usize };
        pub const Output = struct {
            spine: heap.OwnedValueBuffer,
            row: ?heap.LeafWriter(kind) = null,

            pub fn retire(self: *Output, releases: *heap.ReleaseDomain) void {
                if (self.row) |*row| row.retire(releases);
                self.spine.deinit();
            }
        };

        pub fn prepare(fiber: *Fiber, _: [1]Value, shape: Params, _: usize) error{OutOfMemory}!Output {
            return .{ .spine = try heap.OwnedValueBuffer.init(fiber.releases, shape.rows) };
        }

        pub fn chunk(shape: Params, operands: [1]Value, output: *Output, range: kernel_flat.Chunk, fiber: *Fiber) MachineError!void {
            const source = heap.leafElements(kind, operands[0].list);
            var position = range.start;
            while (position != range.end) {
                const column = position % shape.columns;
                if (output.row == null) output.row = try heap.LeafWriter(kind).init(fiber.allocator, shape.columns);
                const out = output.row.?.unpublishedRange(column, @min(shape.columns - column, range.end - position));
                var from = position % source.len;
                var written: usize = 0;
                while (written != out.len) {
                    const run = @min(source.len - from, out.len - written);
                    @memcpy(out[written..][0..run], source[from..][0..run]);
                    written += run;
                    from = 0;
                }
                position += out.len;
                if (column + out.len == shape.columns) {
                    var row = output.row.?;
                    output.row = null;
                    output.spine.appendOwned(row.finish());
                }
            }
        }

        pub fn finish(output: *Output) Value {
            return output.spine.takeList();
        }
    };
}

const RavelProgress = union(enum) { pending, complete: usize, too_deep };
const RavelCursor = struct {
    const Action = union(enum) {
        visit: struct { item: Value, depth: usize },
        children: struct { collection: Value, depth: usize, index: usize },
    };
    allocator: std.mem.Allocator,
    actions: @import("poll.zig").ChunkStack(Action),
    output: ?[]Value,
    count: usize = 0,

    fn init(allocator: std.mem.Allocator, item: Value, output: ?[]Value) error{OutOfMemory}!RavelCursor {
        var actions = @import("poll.zig").ChunkStack(Action).init(allocator);
        errdefer actions.deinit();
        try actions.push(.{ .visit = .{ .item = item, .depth = 0 } });
        return .{ .allocator = allocator, .actions = actions, .output = output };
    }
    pub fn deinit(self: *RavelCursor) void {
        self.actions.deinit();
        self.* = undefined;
    }
    pub fn advance(self: *RavelCursor, work: *poll.WorkBudget) error{OutOfMemory}!RavelProgress {
        while (work.spend()) {
            const action = self.actions.pop() orelse return .{ .complete = self.count };
            switch (action) {
                .visit => |visit| {
                    if (visit.item != .list) {
                        if (self.output) |output| output[self.count] = visit.item;
                        self.count = std.math.add(usize, self.count, 1) catch return error.OutOfMemory;
                    } else {
                        if (visit.depth == support.max_depth) return .too_deep;
                        if (visit.item.list.length() != 0) try self.actions.push(.{ .children = .{
                            .collection = visit.item,
                            .depth = visit.depth + 1,
                            .index = 0,
                        } });
                    }
                },
                .children => |children| {
                    const count: usize = @intCast(children.collection.list.length());
                    if (children.index + 1 != count) try self.actions.push(.{ .children = .{
                        .collection = children.collection,
                        .depth = children.depth,
                        .index = children.index + 1,
                    } });
                    try self.actions.push(.{ .visit = .{
                        .item = list.atUnchecked(children.collection, children.index),
                        .depth = children.depth,
                    } });
                },
            }
        }
        return .pending;
    }
};

const ReshapeBuildCursor = struct {
    const Frame = struct {
        axis: usize,
        values: heap.OwnedValueBuffer,
        index: usize = 0,
        waiting: bool = false,
        materializer: ?list.ValueMaterializer = null,
        result: ?Value = null,
    };
    releases: *heap.ReleaseDomain,
    allocator: std.mem.Allocator,
    dimensions: []const usize,
    flat: []const Value,
    frames: @import("poll.zig").ChunkStack(Frame),
    flat_index: usize = 0,
    last: ?Value = null,

    fn init(
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
        dimensions: []const usize,
        flat: []const Value,
    ) error{OutOfMemory}!ReshapeBuildCursor {
        var frames = @import("poll.zig").ChunkStack(Frame).init(allocator);
        errdefer frames.deinit();
        var values = try heap.OwnedValueBuffer.init(releases, dimensions[0]);
        errdefer values.deinit();
        try frames.reserve(1);
        frames.pushReserved(.{ .axis = 0, .values = values.take() });
        return .{
            .releases = releases,
            .allocator = allocator,
            .dimensions = dimensions,
            .flat = flat,
            .frames = frames,
        };
    }
    pub fn deinit(self: *ReshapeBuildCursor) void {
        if (self.last) |last| self.releases.releaseValue(last);
        while (self.frames.pop()) |frame| self.deinitFrame(frame);
        self.frames.deinit();
        self.* = undefined;
    }
    fn deinitFrame(self: *ReshapeBuildCursor, frame_value: Frame) void {
        var frame = frame_value;
        if (frame.materializer) |*materializer| materializer.retire(self.releases);
        frame.values.deinit();
        if (frame.result) |result| self.releases.releaseValue(result);
    }
    fn delegates(frame: *const Frame) bool {
        return frame.result == null and !frame.waiting and frame.index == frame.values.capacity();
    }
    pub fn advance(self: *ReshapeBuildCursor, work: *poll.WorkBudget) error{OutOfMemory}!PervadeResult {
        while (true) {
            // A frame that passes work to a nested cursor is charged by that
            // cursor. Charging the frame first would starve the nested cursor,
            // which would then receive only one unit at a time.
            if (self.frames.topPtr()) |top| {
                if (!delegates(top) and !work.spend()) return .pending;
            }

            var frame = self.frames.pop() orelse {
                const result = self.last.?;
                self.last = null;
                return .{ .complete = result };
            };
            errdefer self.deinitFrame(frame);
            const owns_children = frame.axis + 1 < self.dimensions.len;
            if (frame.result) |result| {
                frame.values.deinit();
                frame.result = null;
                self.last = result;
                continue;
            }
            if (frame.waiting) {
                frame.values.appendOwned(self.last.?);
                self.last = null;
                frame.index += 1;
                frame.waiting = false;
            }
            if (frame.index != frame.values.capacity()) {
                if (!owns_children) {
                    frame.values.appendBorrowed(self.flat[self.flat_index % self.flat.len]);
                    self.flat_index += 1;
                    frame.index += 1;
                    try self.frames.reserve(1);
                    self.frames.pushReserved(frame);
                    continue;
                }
                frame.waiting = true;
                var child_values = try heap.OwnedValueBuffer.init(
                    self.releases,
                    self.dimensions[frame.axis + 1],
                );
                errdefer child_values.deinit();
                try self.frames.reserve(2);
                self.frames.pushReserved(frame);
                self.frames.pushReserved(.{ .axis = frame.axis + 1, .values = child_values.take() });
                continue;
            }
            if (frame.materializer == null)
                frame.materializer = .init(self.allocator, frame.values.values());
            try self.frames.reserve(1);
            switch (try frame.materializer.?.advance(work)) {
                .pending => {
                    self.frames.pushReserved(frame);
                    return .pending;
                },
                .complete => |result| {
                    frame.result = result;
                    self.frames.pushReserved(frame);
                },
            }
        }
        return .pending;
    }
};

const PervadeResult = union(enum) { pending, complete: Value };

const ReshapeDriver = struct {
    collection: heap.Owned(Value),
    shape_value: heap.Owned(Value),
    dimensions: heap.Owned([]usize),
    dimension_index: usize = 0,
    volume: usize = 1,
    ravel: heap.Owned(RavelCursor),
    flat: ?heap.Owned([]Value) = null,
    ravel_filling: bool = false,
    builder: ?heap.Owned(ReshapeBuildCursor) = null,

    pub fn advance(fiber: *Fiber, self: *ReshapeDriver) MachineError!machine.WorkProgress {
        if (self.dimension_index != self.dimensions.borrow().len) {
            while (self.dimension_index != self.dimensions.borrow().len and fiber.workBudget().spend()) : (self.dimension_index += 1) {
                const dimension = list.atUnchecked(self.shape_value.borrow(), self.dimension_index);
                if (dimension != .int) return fiber.typeError("an integer shape");
                if (dimension.int < 0) return fiber.failAtIndex(
                    .shape,
                    "reshape dimensions must be non-negative",
                    self.dimension_index,
                );
                self.dimensions.borrow()[self.dimension_index] = std.math.cast(usize, dimension.int) orelse
                    return fiber.failAtIndex(
                        .overflow,
                        "reshape dimension exceeds addressable size",
                        self.dimension_index,
                    );
                // Axes after a zero dimension are still validated, but a
                // nested list has no element that could hold them. The builder
                // therefore ends each zero-length frame as an empty list.
                self.volume = std.math.mul(usize, self.volume, self.dimensions.borrow()[self.dimension_index]) catch
                    return fiber.fail(.overflow, "reshape volume overflows addressable size");
            }
            return .stepped;
        }
        if (self.builder) |*builder| return switch (try builder.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |result| .{ .output = result },
        };
        switch (try self.ravel.borrowMut().advance(fiber.workBudget())) {
            .pending => return .stepped,
            .too_deep => return fiber.fail(.shape, "reshape data nesting exceeds 256 levels"),
            .complete => |count| if (!self.ravel_filling) {
                self.flat = .init(try fiber.allocator.alloc(Value, count));
                const next = try RavelCursor.init(
                    fiber.allocator,
                    self.collection.borrow(),
                    self.flat.?.borrow(),
                );
                self.ravel.deinit(fiber.releases, fiber.allocator);
                self.ravel = .init(next);
                self.ravel_filling = true;
                return .stepped;
            } else {
                std.debug.assert(count == self.flat.?.borrow().len);
                if (self.volume > 0 and count == 0) return fiber.fail(
                    .domain,
                    "reshape cannot fill a non-empty shape from empty data",
                );
                self.builder = .init(try .init(
                    fiber.releases,
                    fiber.allocator,
                    self.dimensions.borrow(),
                    self.flat.?.borrow(),
                ));
                return .stepped;
            },
        }
    }

    pub const ownership: heap.DriverOwnership = .fields;
};

fn cutPrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var starts = try fiber.popValue();
    defer starts.deinit();
    var collection = try fiber.popValue();
    defer collection.deinit();
    if (collection.borrow() != .list or starts.borrow() != .list)
        return fiber.typeError("a list and a list of integer start indices");
    const count: usize = @intCast(starts.borrow().list.length());
    try fiber.runDriver(CutDriver{
        .collection = .init(collection.take()),
        .ranges = .init(.{ .starts = .init(starts.take()) }),
        .count = count,
    });
}

fn windowsPrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var width_value = try fiber.popValue();
    defer width_value.deinit();
    var collection = try fiber.popValue();
    defer collection.deinit();
    if (collection.borrow() != .list or width_value.borrow() != .int)
        return fiber.typeError("a list and a positive int width");
    if (width_value.borrow().int <= 0)
        return fiber.fail(.domain, "windows requires a positive width");
    const width = std.math.cast(usize, width_value.borrow().int) orelse
        return fiber.fail(.domain, "windows width is too large");
    const length: usize = @intCast(collection.borrow().list.length());
    if (width > length)
        return fiber.pushOwned(try list.fromValuesGeneric(fiber.allocator, &.{}));
    try fiber.runDriver(CutDriver{
        .collection = .init(collection.take()),
        .ranges = .init(.{ .windows = width }),
        .count = length - width + 1,
    });
}

/// How `(constant match?) stencil` decides each window without building it.
/// No window matches a constant that is not a list of the window width.
/// Otherwise each window is compared element by element: typed against typed,
/// or boxed against typed, in which case the typed side holds only scalars.
const WindowsMatchPlan = union(enum) {
    none,
    typed: struct { source: value.HeapKind, constant: value.HeapKind },
    boxed_source: value.HeapKind,
    boxed_constant: value.HeapKind,
};

fn listRepresentation(item: Value) ?enum { typed, boxed } {
    if (item != .list) return null;
    if (equal.isFlatLeaf(item.list.kind())) return .typed;
    return if (item.list.kind() == .generic_spine) .boxed else null;
}

fn windowsMatchPlan(source: Value, constant: Value, width: usize) ?WindowsMatchPlan {
    const source_form = listRepresentation(source) orelse return null;
    if (constant != .list or constant.list.length() != width) return .none;
    const constant_form = listRepresentation(constant) orelse return null;
    return switch (source_form) {
        .typed => switch (constant_form) {
            .typed => .{ .typed = .{ .source = source.list.kind(), .constant = constant.list.kind() } },
            .boxed => .{ .boxed_constant = source.list.kind() },
        },
        .boxed => switch (constant_form) {
            .typed => .{ .boxed_source = constant.list.kind() },
            // Two boxed elements may both be lists, and comparing two lists
            // needs the match cursor.
            .boxed => null,
        },
    };
}

/// Returns the width at which `source width (constant match?) stencil` can
/// run as one pass over `source`, or null when the quotation must be applied
/// to each window. The single pass needs at least one window, a width no
/// larger than one comparison grain, and a constant against which every window
/// can be decided by a flat comparison (see `WindowsMatchPlan`). Every
/// rejected shape keeps the generic path, including each shape on which
/// `stencil` faults or applies nothing.
pub fn windowsMatchWidth(source: Value, width_value: Value, constant: Value) ?usize {
    if (source != .list) return null;
    if (width_value != .int or width_value.int < 1 or width_value.int > equal.flat_leaf_grain) return null;
    const width: usize = @intCast(width_value.int);
    if (width > source.list.length()) return null;
    _ = windowsMatchPlan(source, constant, width) orelse return null;
    return width;
}

/// Implements `(constant match?) stencil` without building the windows.
/// Position `i` of the mask is whether `source[i..i+width]` matches the
/// constant, decided by the same element rules as `match?`. Each window costs
/// one unit, which is the grain at which a whole-leaf comparison is charged.
/// `windowsMatchWidth` must have accepted the operands.
pub fn windowsMatch(fiber: *Fiber, source: *heap.OwnedValue, constant: *heap.OwnedValue, width: usize) MachineError!void {
    const count: usize = @as(usize, @intCast(source.borrow().list.length())) - width + 1;
    const owners = .{ source, constant };
    switch (windowsMatchPlan(source.borrow(), constant.borrow(), width).?) {
        .none => return support.Kernel(NoWindowMatchKernel).run(fiber, .{}, {}, count),
        .typed => |kinds| inline for (equal.flat_leaf_kinds) |left| if (left == kinds.source) {
            inline for (equal.flat_leaf_kinds) |right| if (right == kinds.constant)
                return support.Kernel(WindowMatchKernel(.{ .typed = .{ left, right } })).run(fiber, owners, width, count);
        },
        .boxed_source => |kind| inline for (equal.flat_leaf_kinds) |typed| if (typed == kind)
            return support.Kernel(WindowMatchKernel(.{ .boxed_source = typed })).run(fiber, owners, width, count),
        .boxed_constant => |kind| inline for (equal.flat_leaf_kinds) |typed| if (typed == kind)
            return support.Kernel(WindowMatchKernel(.{ .boxed_constant = typed })).run(fiber, owners, width, count),
    }
    unreachable;
}

const WindowMatchForm = union(enum) {
    typed: [2]value.HeapKind,
    boxed_source: value.HeapKind,
    boxed_constant: value.HeapKind,
};

fn WindowMatchKernel(comptime form: WindowMatchForm) type {
    return struct {
        pub const arity = 2;
        /// The window width, which is the constant's length.
        pub const Params = usize;
        pub const Output = support.LeafResult(.leaf_u8);
        pub const result: ?support.ResultShape = .{ .kind = .leaf_u8, .overwritable = &.{} };

        pub fn chunk(width: usize, operands: [2]Value, output: *Output, range: kernel_flat.Chunk, _: *Fiber) MachineError!void {
            const source = operands[0].list;
            const constant = operands[1].list;
            const targets = output.range(range.start, range.len());
            switch (form) {
                .typed => |kinds| {
                    const items = heap.leafElements(kinds[0], source);
                    const needle = heap.leafElements(kinds[1], constant);
                    for (targets, range.start..) |*target, start|
                        target.* = @intFromBool(equal.leafElementsMatch(kinds[0], kinds[1], items[start..][0..width], needle));
                },
                .boxed_source => |kind| {
                    const items = heap.valuesConst(source);
                    const needle = heap.leafElements(kind, constant);
                    for (targets, range.start..) |*target, start|
                        target.* = @intFromBool(equal.valuesMatchLeafElements(kind, items[start..][0..width], needle));
                },
                .boxed_constant => |kind| {
                    const items = heap.leafElements(kind, source);
                    const needle = heap.valuesConst(constant)[0..width];
                    for (targets, range.start..) |*target, start|
                        target.* = @intFromBool(equal.valuesMatchLeafElements(kind, needle, items[start..][0..width]));
                },
            }
        }

        pub const finish = Output.finish;
    };
}

/// The kernel that writes the mask when the constant is not a list of the
/// window width, so that no window matches it.
const NoWindowMatchKernel = struct {
    pub const arity = 0;
    pub const Params = void;
    pub const Output = support.LeafResult(.leaf_u8);
    pub const result: ?support.ResultShape = .{ .kind = .leaf_u8, .overwritable = &.{} };

    pub fn chunk(_: void, _: [0]Value, output: *Output, range: kernel_flat.Chunk, _: *Fiber) MachineError!void {
        @memset(output.range(range.start, range.len()), 0);
    }

    pub const finish = Output.finish;
};

/// Where each piece of a `CutDriver` lies in its collection.
const PieceRanges = union(enum) {
    /// `cut`: piece `i` runs from `starts[i]` up to the next start, and the
    /// last piece runs to the end. The starts are validated before any piece
    /// is built.
    starts: heap.Owned(Value),
    /// `windows`: piece `i` runs from `i` to `i + width`, which is always in
    /// range.
    windows: usize,

    pub fn retire(self: *PieceRanges, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .starts => |*starts| starts.deinit(releases, allocator),
            .windows => {},
        }
    }
};

/// The driver for `cut` and `windows`. It validates every start, then
/// materializes each piece, and finally materializes the list of pieces. A
/// piece of a typed leaf is one range copy into a leaf of the same kind. A
/// piece of a generic list is materialized from a slice of the source's own
/// elements. `windows` uses the same driver, with overlapping fixed-width
/// ranges and nothing to validate.
const CutDriver = struct {
    collection: heap.Owned(Value),
    ranges: heap.Owned(PieceRanges),
    count: usize,
    validated: usize = 0,
    previous: usize = 0,
    pieces: ?heap.Owned(heap.OwnedValueBuffer) = null,
    piece: usize = 0,
    typed: ?heap.Owned(list.LeafRangeMaterializer) = null,
    inner: ?heap.Owned(list.ValueMaterializer) = null,
    outer: ?heap.Owned(list.ValueMaterializer) = null,
    /// The empty list that every empty piece shares, created when the first
    /// empty piece needs it.
    empty: ?heap.Owned(Value) = null,

    fn start(self: *const CutDriver, index: usize) usize {
        return switch (self.ranges.borrow()) {
            .starts => |starts| @intCast(list.atUnchecked(starts.borrow(), index).int),
            .windows => index,
        };
    }

    fn end(self: *const CutDriver, index: usize) usize {
        return switch (self.ranges.borrow()) {
            .starts => if (index + 1 == self.count)
                @intCast(self.collection.borrow().list.length())
            else
                self.start(index + 1),
            .windows => |width| index + width,
        };
    }

    pub fn advance(fiber: *Fiber, self: *CutDriver) MachineError!machine.WorkProgress {
        const count = self.count;
        const length: usize = @intCast(self.collection.borrow().list.length());
        if (self.ranges.borrow() == .starts and self.validated != count) {
            const starts = self.ranges.borrow().starts.borrow();
            while (self.validated != count and fiber.workBudget().spend()) : (self.validated += 1) {
                const item = list.atUnchecked(starts, self.validated);
                if (item != .int) return fiber.typeError("a list of integer start indices");
                if (item.int < 0 or item.int > length) return fiber.failAtIndex(
                    .domain,
                    "cut starts must lie within the list",
                    self.validated,
                );
                const position: usize = @intCast(item.int);
                if (self.validated != 0 and position < self.previous) return fiber.failAtIndex(
                    .domain,
                    "cut starts must be nondecreasing",
                    self.validated,
                );
                self.previous = position;
            }
            return .stepped;
        }
        const header = self.collection.borrow().list;
        if (self.pieces == null) {
            self.pieces = .init(try .init(fiber.releases, count));
            if (count == 0) self.outer = .init(.init(fiber.allocator, self.pieces.?.borrow().values()));
            return .stepped;
        }
        if (self.outer) |*outer| return switch (try outer.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |result| .{ .output = result },
        };
        // Pieces are built one after another within the turn until its budget
        // is spent. A copy charges its elements, and an empty piece charges one
        // unit.
        const work = fiber.workBudget();
        while (self.outer == null) {
            if (self.typed) |*typed| switch (try typed.borrowMut().advance(work)) {
                .pending => return .stepped,
                .complete => |piece_value| {
                    typed.deinit(fiber.releases, fiber.allocator);
                    self.typed = null;
                    self.finishPiece(fiber, piece_value);
                    continue;
                },
            };
            if (self.inner) |*inner| switch (try inner.borrowMut().advance(work)) {
                .pending => return .stepped,
                .complete => |piece_value| {
                    inner.deinit(fiber.releases, fiber.allocator);
                    self.inner = null;
                    self.finishPiece(fiber, piece_value);
                    continue;
                },
            };
            if (work.exhausted()) return .stepped;
            const first = self.start(self.piece);
            const size = self.end(self.piece) - first;
            if (size == 0) {
                // Every empty piece is the same empty list.
                _ = work.spend();
                if (self.empty == null) self.empty = .init(try emptyLike(fiber.allocator, self.collection.borrow()));
                heap.retainValue(self.empty.?.borrow());
                self.finishPiece(fiber, self.empty.?.borrow());
                continue;
            }
            if (list.LeafRangeMaterializer.init(fiber.allocator, header, first, first + size)) |copy| {
                self.typed = .init(copy);
                continue;
            }
            // A generic piece is profiled from the source's own elements,
            // which the driver holds.
            self.inner = .init(.init(fiber.allocator, heap.valuesConst(header)[first..][0..size]));
        }
        return .stepped;
    }

    fn finishPiece(self: *CutDriver, fiber: *Fiber, piece_value: Value) void {
        self.pieces.?.borrowMut().appendOwned(piece_value);
        self.piece += 1;
        if (self.piece == self.count)
            self.outer = .init(.init(fiber.allocator, self.pieces.?.borrow().values()));
    }

    pub const ownership: heap.DriverOwnership = .fields;
};

fn unsignedMagnitude(integer: i64) u64 {
    if (integer >= 0) return @intCast(integer);
    return @as(u64, @intCast(-(integer + 1))) + 1;
}

// ===========================================================================
// Typed copies
//
// `cat`, `take`, `drop`, `rest`, and `reverse` move elements without inspecting
// them. When every operand and the result share one leaf representation, the
// move is a typed range copy: one reader that holds each source, one typed
// writer of exact size, and a bounded block per charged range. Mixed
// representations keep the boxed path, because the profiling pass decides
// their result kind, not the dispatch.
// ===========================================================================

/// Which source position each result position reads. The shape is chosen once
/// per operation, and the copy switches on it once per block, never once per
/// element.
const CopyShape = union(enum) {
    /// `result[i] = source[start + i]`
    contiguous: struct { start: usize },
    /// `result[i] = source[end - 1 - i]`
    reversed: struct { end: usize },
    /// `result[i] = source[(start + i) % source.len]`
    cyclic: struct { start: usize },
    /// `result[i] = i < left_count ? left[i] : right[i - left_count]`
    concat: struct { left_count: usize },
    /// `result[i] = source[indices[i]]`, with the same bounds and sign checks
    /// as the scalar index path, reported with the same errors.
    gather,
    /// `result[0] = head`, then `result[i] = source[i - 1]`
    cons: struct { head: Value },
};

/// Copies `items` into `out`. When the result's representation, which
/// `list.ListProfile` chose, is wider than the source's, the function widens
/// each element. When the representations match, it makes a plain copy. Every
/// typed list move widens through this function.
fn copyWidened(comptime Out: type, out: []Out, items: anytype) void {
    // A result may move within its own source, and `@memcpy` does not allow
    // overlap.
    if (comptime std.meta.Elem(@TypeOf(items)) != Out) {
        for (out, items) |*target, item| target.* = item;
        return;
    }
    if (comptime @sizeOf(Out) == 1) if (copyShortBytes(std.mem.sliceAsBytes(out), std.mem.sliceAsBytes(items))) return;
    // A short run costs one `@memmove` call. `moveBytes` is faster only for a
    // run of more than a few iterations.
    if (out.len * @sizeOf(Out) < 256) return @memmove(out, items);
    kernel_flat.moveBytes(std.mem.sliceAsBytes(out), std.mem.sliceAsBytes(items));
}

/// Copies up to sixteen bytes with two loads and two stores that may overlap,
/// and returns true. Every load happens before any store, so the source and
/// destination runs may also overlap. Joining short strings consists mostly of
/// this copy, and calling a function per string cost more than the copy
/// itself. Returns false when the run is longer than sixteen bytes.
inline fn copyShortBytes(out: []u8, items: []const u8) bool {
    const len = items.len;
    if (len > 16) return false;
    if (len >= 8) {
        const head = std.mem.readInt(u64, items[0..8], .little);
        const tail = std.mem.readInt(u64, items[len - 8 ..][0..8], .little);
        std.mem.writeInt(u64, out[0..8], head, .little);
        std.mem.writeInt(u64, out[len - 8 ..][0..8], tail, .little);
    } else if (len >= 4) {
        const head = std.mem.readInt(u32, items[0..4], .little);
        const tail = std.mem.readInt(u32, items[len - 4 ..][0..4], .little);
        std.mem.writeInt(u32, out[0..4], head, .little);
        std.mem.writeInt(u32, out[len - 4 ..][0..4], tail, .little);
    } else if (len >= 2) {
        const head = std.mem.readInt(u16, items[0..2], .little);
        const tail = std.mem.readInt(u16, items[len - 2 ..][0..2], .little);
        std.mem.writeInt(u16, out[0..2], head, .little);
        std.mem.writeInt(u16, out[len - 2 ..][0..2], tail, .little);
    } else if (len == 1) out[0] = items[0];
    return true;
}

/// Returns the representation that an `AnyListBuilder` variant writes.
fn builderKind(comptime tag: std.meta.Tag(heap.AnyListBuilder)) value.HeapKind {
    return switch (tag) {
        .generic => .generic_spine,
        .u8 => .leaf_u8,
        .i64 => .leaf_i64,
        .f64 => .leaf_f64,
        .char1 => .leaf_char1,
        .char2 => .leaf_char2,
        .char4 => .leaf_char4,
    };
}

const leaf_kinds = [_]value.HeapKind{
    .leaf_u8,
    .leaf_i64,
    .leaf_f64,
    .leaf_char1,
    .leaf_char2,
    .leaf_char4,
};

/// Returns the typed copy kernels. The result's representation is the one
/// into which `list.ListProfile` joins the sources' representations. When the
/// sources share one representation, the result has it. When they differ only
/// in width, such as bytes and integers or narrower and wider characters, the
/// result has the wider one, and each element is widened as it is copied.
/// Each kernel declares exactly its own operands:
///
/// - one source for a contiguous, reversed, or cyclic copy, or for a copy with
///   an atom placed before it;
/// - two sources for a concatenation, where the second has `other_kind`;
/// - a source and its index vector for a gather.
///
/// For a `cons`, `other_kind` is the atom's representation.
fn CopyKernels(comptime kind: value.HeapKind, comptime other_kind: value.HeapKind, comptime index_kind: value.HeapKind) type {
    const out_kind = comptime list.ListProfile.joinKinds(kind, other_kind);
    comptime std.debug.assert(out_kind != .generic_spine);
    const Element = heap.LeafElement(kind);
    const Other = heap.LeafElement(other_kind);
    const Out = heap.LeafElement(out_kind);
    const Index = heap.LeafElement(index_kind);
    return struct {
        const Result = support.LeafResult(out_kind);

        const Single = struct {
            pub const arity = 1;
            pub const Params = CopyShape;
            pub const Output = Result;
            /// A contiguous copy reads each source position at or after the
            /// result position it lands on, so it may move within its source.
            /// A reversed or cyclic copy would read positions that it has
            /// already overwritten, so `mayOverwrite` allows reuse only for a
            /// contiguous copy.
            pub const result: ?support.ResultShape = .{ .kind = out_kind, .overwritable = &.{0} };

            pub fn mayOverwrite(shape: CopyShape) bool {
                return shape == .contiguous;
            }
            pub fn chunk(shape: CopyShape, operands: [1]Value, output: *Output, range: kernel_flat.Chunk, fiber: *Fiber) MachineError!void {
                return copyRange(fiber, shape, heap.leafElements(kind, operands[0].list), null, null, output.range(range.start, range.len()), range);
            }
            pub const finish = Result.finish;
        };

        const Concat = struct {
            pub const arity = 2;
            pub const Params = CopyShape;
            pub const Output = Result;
            /// The left operand's elements keep their positions, so a left
            /// list with room for the right list's elements becomes the
            /// result.
            pub const result: ?support.ResultShape = .{ .kind = out_kind, .overwritable = &.{0} };

            pub fn chunk(shape: CopyShape, operands: [2]Value, output: *Output, range: kernel_flat.Chunk, fiber: *Fiber) MachineError!void {
                return copyRange(fiber, shape, heap.leafElements(kind, operands[0].list), heap.leafElements(other_kind, operands[1].list), null, output.range(range.start, range.len()), range);
            }
            pub const finish = Result.finish;
        };

        const Gather = struct {
            pub const arity = 2;
            pub const Params = CopyShape;
            pub const Output = Result;
            /// Each result position is stored after its own index is read,
            /// so the index list may become the result.
            pub const result: ?support.ResultShape = .{ .kind = out_kind, .overwritable = &.{1} };

            pub fn chunk(shape: CopyShape, operands: [2]Value, output: *Output, range: kernel_flat.Chunk, fiber: *Fiber) MachineError!void {
                return copyRange(fiber, shape, heap.leafElements(kind, operands[0].list), null, heap.leafElements(index_kind, operands[1].list), output.range(range.start, range.len()), range);
            }
            pub const finish = Result.finish;
        };

        /// The kernel that places an atom before a source's elements. An
        /// empty source is never read, whatever its representation.
        const Cons = struct {
            pub const arity = 1;
            pub const Params = CopyShape;
            pub const Output = Result;
            /// The source shifts right past the head, so it never becomes
            /// the result.
            pub const result: ?support.ResultShape = .{ .kind = out_kind, .overwritable = &.{} };

            pub fn chunk(shape: CopyShape, operands: [1]Value, output: *Output, range: kernel_flat.Chunk, fiber: *Fiber) MachineError!void {
                const source: []const Element = if (range.end > 1) heap.leafElements(kind, operands[0].list) else &.{};
                return copyRange(fiber, shape, source, null, null, output.range(range.start, range.len()), range);
            }
            pub const finish = Result.finish;
        };

        /// Returns an atom as an element of the result. `ListProfile` already
        /// accepted the atom's class.
        fn element(item: Value) Out {
            return switch (comptime out_kind) {
                .leaf_f64 => item.float,
                .leaf_char1, .leaf_char2, .leaf_char4 => @intCast(item.char),
                else => @intCast(item.int),
            };
        }

        /// Copies `range` of the result into `out`. For the shapes that
        /// `Single` and `Concat` allow, `out` may be the source's own buffer.
        /// Each shape writes its range in place, without a staging block.
        fn copyRange(
            fiber: *Fiber,
            shape: CopyShape,
            source: []const Element,
            other: ?[]const Other,
            gather_indices: ?[]const Index,
            out: []Out,
            range: kernel_flat.Chunk,
        ) MachineError!void {
            switch (shape) {
                .contiguous => |contiguous| copyWidened(Out, out, source[contiguous.start + range.start ..][0..out.len]),
                .reversed => |reversed| for (out, range.start..) |*target, index| {
                    target.* = source[reversed.end - index - 1];
                },
                .cyclic => |cyclic| {
                    // First, one period is copied from the source. Then the
                    // result repeats itself: each copy doubles what has been
                    // written, so a short source fills a long result in a few
                    // large copies instead of one small copy per period.
                    const period = source.len;
                    const from = (cyclic.start + range.start) % period;
                    const head = @min(period, out.len);
                    const first = @min(period - from, head);
                    copyWidened(Out, out[0..first], source[from..][0..first]);
                    copyWidened(Out, out[first..head], source[0 .. head - first]);
                    var written = head;
                    while (written != out.len) {
                        const run = @min(written, out.len - written);
                        @memcpy(out[written..][0..run], out[0..run]);
                        written += run;
                    }
                },
                .concat => |concat| {
                    const right = other.?;
                    const split = @min(out.len, concat.left_count -| range.start);
                    if (split != 0) copyWidened(Out, out[0..split], source[range.start..][0..split]);
                    const right_start = (range.start + split) -| concat.left_count;
                    copyWidened(Out, out[split..], right[right_start..][0 .. out.len - split]);
                },
                .gather => {
                    const indices = gather_indices.?[range.start..range.end];
                    if (kernel_flat.firstIndexFault(Index, indices, source.len)) |fault| return switch (fault.kind) {
                        .negative => fiber.fail(.domain, "at index is negative"),
                        .out_of_bounds => fiber.fail(.domain, "at index is out of bounds"),
                    };
                    // The loop writes out eight loads per iteration, because
                    // LLVM 22 (Zig 0.17.1) does not unroll it and would run
                    // one load per iteration.
                    var at: usize = 0;
                    while (at + 8 <= out.len) : (at += 8) {
                        inline for (0..8) |lane| out[at + lane] = source[@intCast(indices[at + lane])];
                    }
                    for (out[at..], indices[at..]) |*target, position| target.* = source[@intCast(position)];
                },
                .cons => |cons| {
                    var from = range.start;
                    var written: usize = 0;
                    if (from == 0) {
                        out[0] = element(cons.head);
                        from = 1;
                        written = 1;
                    }
                    copyWidened(Out, out[written..], source[from - 1 .. range.end - 1]);
                },
            }
        }
    };
}

/// Starts a typed copy of one source and returns true. A typed copy starts,
/// through the kernel executor (`support.Kernel`), only when every operand
/// shares one leaf representation. When the operands do not, each start
/// function returns false without consuming anything, and the generic path
/// performs the mixed-representation move. The caller knows the shape of its
/// copy, so each shape has its own start function, which takes exactly that
/// shape's operands.
fn startTypedSlice(fiber: *Fiber, source_owner: *heap.OwnedValue, shape: CopyShape, length: usize) MachineError!bool {
    if (length == 0) return false;
    const source = source_owner.borrow();
    if (source != .list) return false;
    const source_kind = source.list.kind();
    inline for (leaf_kinds) |candidate| {
        if (candidate == source_kind) {
            try support.Kernel(CopyKernels(candidate, candidate, .leaf_i64).Single).run(fiber, .{source_owner}, shape, length);
            return true;
        }
    }
    return false;
}

fn startTypedConcat(
    fiber: *Fiber,
    left_owner: *heap.OwnedValue,
    right_owner: *heap.OwnedValue,
    left_count: usize,
    length: usize,
) MachineError!bool {
    if (length == 0) return false;
    const left = left_owner.borrow();
    const right = right_owner.borrow();
    if (left != .list or right != .list) return false;
    const left_kind = left.list.kind();
    const right_kind = right.list.kind();
    inline for (leaf_kinds) |candidate_left| if (candidate_left == left_kind) inline for (leaf_kinds) |candidate_right| if (candidate_right == right_kind) {
        if (comptime list.ListProfile.joinKinds(candidate_left, candidate_right) == .generic_spine) return false else {
            try support.Kernel(CopyKernels(candidate_left, candidate_right, .leaf_i64).Concat).run(
                fiber,
                .{ left_owner, right_owner },
                .{ .concat = .{ .left_count = left_count } },
                length,
            );
            return true;
        }
    };
    return false;
}

/// Starts `cons` of an atom onto a list as a typed copy and returns true, when
/// the atom and the list's elements join into one leaf representation (see
/// `CopyKernels`). Onto an empty list, the result is the leaf that the atom
/// alone determines. Otherwise the function returns false, and the caller
/// takes the generic path.
fn startTypedCons(fiber: *Fiber, item: Value, collection: *heap.OwnedValue) MachineError!bool {
    const atom_kind = list.ListProfile.of(item).heapKind();
    const count: usize = @intCast(collection.borrow().list.length());
    const list_kind = if (count == 0) atom_kind else collection.borrow().list.kind();
    inline for (leaf_kinds) |candidate_list| if (candidate_list == list_kind) inline for (leaf_kinds) |candidate_atom| if (candidate_atom == atom_kind) {
        if (comptime list.ListProfile.joinKinds(candidate_list, candidate_atom) == .generic_spine) return false else {
            try support.Kernel(CopyKernels(candidate_list, candidate_atom, .leaf_i64).Cons).run(
                fiber,
                .{collection},
                .{ .cons = .{ .head = item } },
                count + 1,
            );
            return true;
        }
    };
    return false;
}

/// Implements `cons`. The function uses a typed copy when the atom and the
/// list join into one leaf. Otherwise it builds a short generic list in place
/// when it can, and in the remaining cases it takes the boxed copy that every
/// mixed move takes, profiled into its result. The head is popped as data
/// (`popDatum`), so evaluating the built list pushes the head, whatever it
/// is.
fn consPrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var collection = try fiber.popList();
    defer collection.deinit();
    var item = try fiber.popDatum();
    defer item.deinit();
    try consValues(fiber, &item, &collection);
}

fn consValues(fiber: *Fiber, item: *heap.OwnedValue, collection: *heap.OwnedValue) MachineError!void {
    if (try startTypedCons(fiber, item.borrow(), collection)) return;
    if (try consSmallSpine(fiber, item, collection)) return;
    try ListCopyDriver.installCons(fiber, item, collection);
}

/// The longest tail that a generic-list `cons` copies directly in the
/// primitive. Up to this length, the copy is a few element writes, so it needs
/// neither the copy driver nor the materializer's profiling pass.
const small_spine_cons = 16;

/// Places `item` onto a short list and returns true, when the result is a
/// generic list whatever the tail holds. This happens when no leaf can hold
/// the head, as for a list, a symbol, or a dictionary, because the head then
/// decides the representation by itself. The function makes one allocation:
/// the head takes the first element, and each tail element is retained into
/// the next. The common case is a quotation built by partial application,
/// `x (q) cons`.
fn consSmallSpine(fiber: *Fiber, item: *heap.OwnedValue, collection: *heap.OwnedValue) error{OutOfMemory}!bool {
    if (list.ListProfile.of(item.borrow()).kind != .mixed) return false;
    const tail = collection.borrow();
    const count: usize = @intCast(tail.list.length());
    if (count > small_spine_cons) return false;
    var builder = try heap.ListBuilder(.generic_spine).initCode(fiber.allocator, count + 1, count + 1, .none);
    const filled = builder.items()[0 .. count + 1];
    filled[0] = item.take();
    for (filled[1..], 0..) |*target, index| {
        const element = list.atUnchecked(tail, index);
        heap.retainValue(element);
        target.* = element;
    }
    const header = builder.finish();
    fiber.pushOwned(.{ .list = header }) catch |err| {
        fiber.releases.releaseHeader(header);
        return err;
    };
    return true;
}

/// Gathers a nested typed index list from a typed source as one leaf kernel
/// inside the index cursor. Returns null when either list is not a typed leaf.
/// The kernel checks each index in order, as the per-element walk would.
fn startNestedGather(fiber: *Fiber, source: Value, indices: Value) MachineError!?support.NestedOutcome {
    if (source != .list or indices != .list) return null;
    const length: usize = @intCast(indices.list.length());
    if (length == 0) return null;
    const source_kind = source.list.kind();
    const index_kind = indices.list.kind();
    inline for (leaf_kinds) |candidate| {
        inline for ([_]value.HeapKind{ .leaf_u8, .leaf_i64 }) |candidate_index| {
            if (candidate == source_kind and candidate_index == index_kind) {
                return try support.Kernel(CopyKernels(candidate, candidate, candidate_index).Gather).nested(
                    fiber,
                    .{ source, indices },
                    null,
                    .gather,
                    length,
                );
            }
        }
    }
    return null;
}

fn startTypedGather(
    fiber: *Fiber,
    source_owner: *heap.OwnedValue,
    indices_owner: *heap.OwnedValue,
    length: usize,
) MachineError!bool {
    if (length == 0) return false;
    const source = source_owner.borrow();
    const indices = indices_owner.borrow();
    if (source != .list or indices != .list) return false;
    const source_kind = source.list.kind();
    const index_kind = indices.list.kind();
    if (index_kind != .leaf_u8 and index_kind != .leaf_i64) return false;
    inline for (leaf_kinds) |candidate| {
        inline for ([_]value.HeapKind{ .leaf_u8, .leaf_i64 }) |candidate_index| {
            if (candidate == source_kind and candidate_index == index_kind) {
                try support.Kernel(CopyKernels(candidate, candidate, candidate_index).Gather).run(
                    fiber,
                    .{ source_owner, indices_owner },
                    .gather,
                    length,
                );
                return true;
            }
        }
    }
    return false;
}
