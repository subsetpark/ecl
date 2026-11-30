//! Counter-based pseudorandom kernels, and the one word that reads host
//! entropy.
//!
//! A generator state is plain ECL data: a list of two integers,
//! `[key counter]`. Every word in this file except `rand.entropy` is a pure
//! function of that state, so identical states produce identical results. This
//! is why random draws are values rather than effects: a program is
//! reproducible unless it explicitly uses `rand.entropy`.
//!
//! The construction is counter-based rather than iterated. Draw `i` comes from
//! `SplitMix64.init(key +% ((counter + i) *% gamma))`, so element `i` of a
//! vector depends only on its own index. As a result, the elements can be
//! filled in any order, a bounded refill does not need to replay earlier draws,
//! and two tasks can split a stream without coordination by using distinct
//! keys.
//!
//! **This generator is not cryptographic.** SplitMix64 is a fast mixer with a
//! 64-bit period for each key. `rand.entropy` is the only word that reads the
//! host's cryptographically secure random number generator.
//!
//! The bounding and the float conversion below are written in this file rather
//! than taken from `std.Random`'s helpers. The documentation of std's
//! bounded-integer routine describes it as "Lemire's (with an extra tweak from
//! me)", so its exact output is only an implementation choice of std. The
//! sequences that these words produce are a stability guarantee of the
//! language, and the snapshot corpus records them.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const machine = @import("machine.zig");
const poll_api = @import("poll.zig");
const support = @import("kernel_support.zig");
const flat = @import("kernel_flat.zig");
const Value = value.Value;
const Fiber = machine.Fiber;
const MachineError = machine.MachineError;

/// The odd constant, derived from the golden ratio, by which SplitMix64
/// advances its state. This file also uses it as the stride between counters,
/// so that consecutive counters start unrelated sub-streams.
const gamma: u64 = 0x9E3779B97F4A7C15;

pub fn intForModule(fiber: *Fiber) MachineError!void {
    return randInt(fiber);
}

pub fn intsForModule(fiber: *Fiber) MachineError!void {
    return randInts(fiber);
}

pub fn floatForModule(fiber: *Fiber) MachineError!void {
    return randFloat(fiber);
}

pub fn entropyForModule(fiber: *Fiber) MachineError!void {
    return entropy(fiber);
}

pub fn dealForModule(fiber: *Fiber) MachineError!void {
    return randDeal(fiber);
}

pub fn shuffleForModule(fiber: *Fiber) MachineError!void {
    return randShuffle(fiber);
}

/// One decoded generator state. The ECL representation remains a plain list,
/// and this struct is only the interpreter's view of it.
const State = struct {
    key: u64,
    counter: u64,

    fn decode(item: Value) ?State {
        if (item != .list or item.list.length() != 2) return null;
        const key = list.atUnchecked(item, 0);
        const counter = list.atUnchecked(item, 1);
        if (key != .int or counter != .int) return null;
        return .{ .key = @bitCast(key.int), .counter = @bitCast(counter.int) };
    }

    fn advanced(self: State, draws: u64) State {
        return .{ .key = self.key, .counter = self.counter +% draws };
    }

    /// Returns the sub-stream for one absolute draw index.
    fn mixer(self: State, index: u64) std.Random.SplitMix64 {
        return .init(self.key +% ((self.counter +% index) *% gamma));
    }
};

/// Returns draw `index`, uniform in `[0, bound)`. The function uses rejection
/// sampling, so it does not favour the low residues the way a plain modulo
/// would. A rejected value is replaced by the next value from the *same*
/// sub-stream, so draw `i` still depends only on `i`.
fn boundedDraw(state: State, index: u64, bound: u64) u64 {
    var stream = state.mixer(index);
    const threshold = (0 -% bound) % bound;
    var drawn = stream.next();
    while (drawn < threshold) drawn = stream.next();
    return drawn % bound;
}

/// Returns draw `index` as a uniform float in [0, 1). The float has 53
/// significant bits, which is the most that an f64 represents exactly.
fn floatDraw(state: State, index: u64) f64 {
    var stream = state.mixer(index);
    return @as(f64, @floatFromInt(stream.next() >> 11)) * 0x1.0p-53;
}

fn stateValue(fiber: *Fiber, state: State) error{OutOfMemory}!Value {
    const items = [2]Value{
        .{ .int = @bitCast(state.key) },
        .{ .int = @bitCast(state.counter) },
    };
    var materializer = list.ValueMaterializer.init(fiber.allocator, &items);
    defer materializer.retire(fiber.releases);
    var work = poll_api.unbounded();
    return poll_api.driveFallible(Value, &materializer, .{&work});
}

fn popState(fiber: *Fiber) MachineError!State {
    var item = try fiber.popValue();
    defer item.deinit();
    return State.decode(item.borrow()) orelse
        fiber.typeError("a generator state of two integers");
}

/// Pops a count, which must be an integer no less than `minimum`. The two
/// failures differ. A non-integer raises a type error, because it could never
/// have been a count. An integer below `minimum` raises a domain error, because
/// it is a count that is out of range.
fn popCount(fiber: *Fiber, minimum: i64, what: []const u8) MachineError!u64 {
    var item = try fiber.popValue();
    defer item.deinit();
    if (item.borrow() != .int) return fiber.typeError(what);
    if (item.borrow().int < minimum) return fiber.failFmt(
        .domain,
        "{s} expected {s}, not {d}",
        .{ fiber.activeWordName(), what, item.borrow().int },
    );
    return @intCast(item.borrow().int);
}

fn randInt(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    const bound = try popCount(fiber, 1, "a positive bound");
    const state = try popState(fiber);
    try fiber.pushOwned(try stateValue(fiber, state.advanced(1)));
    try fiber.pushOwned(.{ .int = @bitCast(boundedDraw(state, 0, bound)) });
}

fn randFloat(fiber: *Fiber) MachineError!void {
    try fiber.require(1);
    const state = try popState(fiber);
    try fiber.pushOwned(try stateValue(fiber, state.advanced(1)));
    try fiber.pushOwned(.{ .float = floatDraw(state, 0) });
}

fn randInts(fiber: *Fiber) MachineError!void {
    try fiber.require(3);
    const bound = try popCount(fiber, 1, "a positive bound");
    const count = try popCount(fiber, 0, "a nonnegative draw count");
    const state = try popState(fiber);
    // The advanced state is pushed before the vector, so that the kernel's
    // result lands on top as the effect ( state n m -- state' list ) requires.
    try fiber.pushOwned(try stateValue(fiber, state.advanced(count)));
    // A zero-length draw has no element whose type could choose a
    // representation, so the empty result is the value layer's generic empty
    // list.
    if (count == 0) {
        return fiber.pushOwned(try list.fromValues(fiber.allocator, &.{}));
    }
    // Every element of a draw vector is an integer, so the output
    // representation is known before the first draw. The fill therefore writes
    // the typed buffer directly, and nothing scans the elements afterwards to
    // choose a representation.
    try support.Kernel(DrawKernel).run(fiber, .{}, .{ .state = state, .bound = bound }, @intCast(count));
}

/// A kernel that fills a typed draw vector of exact size under the ordinary
/// kernel budget. Element `i` comes from counter `+ i`, so a resumed fill does
/// not need to replay the earlier ranges. Every element is an integer, so the
/// fill writes `leaf_i64` storage directly instead of boxing each draw and
/// choosing the representation afterwards.
const DrawKernel = struct {
    pub const arity = 0;
    pub const Params = struct { state: State, bound: u64 };
    pub const Output = support.LeafResult(.leaf_i64);
    pub const result: ?support.ResultShape = .{ .kind = .leaf_i64, .overwritable = &.{} };

    pub fn chunk(params: Params, _: [0]Value, output: *Output, range: flat.Chunk, _: *Fiber) MachineError!void {
        for (output.range(range.start, range.len()), range.start..) |*target, index|
            target.* = @bitCast(boundedDraw(params.state, index, params.bound));
    }

    pub const finish = Output.finish;
};

/// The displaced indices of a partial Fisher-Yates shuffle over a virtual
/// range. The table uses open addressing, and it is sized once from the number
/// of positions dealt. As a result, a deal never allocates memory in proportion
/// to its pool, and the table never rehashes.
const Displacements = struct {
    allocator: std.mem.Allocator,
    /// `std.math.maxInt(u64)` marks an empty bucket. A virtual index can
    /// never be that large, because a pool size fits in `i64`.
    keys: []u64,
    values: []u64,

    const empty_key = std.math.maxInt(u64);

    fn init(allocator: std.mem.Allocator, count: usize) error{OutOfMemory}!Displacements {
        // Each dealt position displaces at most one index, and a table that is
        // at most a quarter full keeps probe sequences short.
        const wanted = std.math.mul(usize, count, 4) catch return error.OutOfMemory;
        const capacity = std.math.ceilPowerOfTwo(usize, @max(wanted, 8)) catch return error.OutOfMemory;
        const keys = try allocator.alloc(u64, capacity);
        errdefer allocator.free(keys);
        const values = try allocator.alloc(u64, capacity);
        @memset(keys, empty_key);
        return .{ .allocator = allocator, .keys = keys, .values = values };
    }

    fn bucket(self: *const Displacements, key: u64) usize {
        var position: usize = @intCast(std.hash.Wyhash.hash(0, std.mem.asBytes(&key)) & (self.keys.len - 1));
        while (self.keys[position] != empty_key and self.keys[position] != key)
            position = (position + 1) & (self.keys.len - 1);
        return position;
    }

    fn lookup(self: *const Displacements, index: u64) u64 {
        const position = self.bucket(index);
        return if (self.keys[position] == empty_key) index else self.values[position];
    }

    fn record(self: *Displacements, index: u64, displaced: u64) void {
        const position = self.bucket(index);
        self.keys[position] = index;
        self.values[position] = displaced;
    }

    fn deinit(self: *Displacements) void {
        self.allocator.free(self.keys);
        self.allocator.free(self.values);
    }
};

/// A partial Fisher-Yates shuffle over the virtual range `0..pool`, one
/// position per step. Position `i` swaps with position `i + draw(i)`. The
/// dealer records only the displaced indices, so its work and memory grow with
/// the number of positions dealt and not with the pool size. As in every other
/// kernel in this file, draw `i` comes from counter `+ i`, so the state
/// advances by the count.
const Dealer = struct {
    displaced: Displacements,

    fn init(allocator: std.mem.Allocator, count: usize) error{OutOfMemory}!Dealer {
        return .{ .displaced = try Displacements.init(allocator, count) };
    }

    /// Deals positions `range.start..range.end` into `out`. The caller passes
    /// the ranges in increasing order.
    fn deal(self: *Dealer, state: State, pool: u64, range: flat.Chunk, out: []i64) void {
        for (out, range.start..) |*target, position| {
            const index: u64 = @intCast(position);
            const chosen = index + boundedDraw(state, index, pool - index);
            const drawn = self.displaced.lookup(chosen);
            if (chosen != index) self.displaced.record(chosen, self.displaced.lookup(index));
            target.* = @bitCast(drawn);
        }
    }

    fn deinit(self: *Dealer) void {
        self.displaced.deinit();
    }
};

/// The output of `DealKernel`: the dealer, and the typed result into which
/// the dealer writes the permutation directly.
const DealOutput = struct {
    dealer: Dealer,
    writer: heap.LeafWriter(.leaf_i64),

    pub fn retire(self: *DealOutput, releases: *heap.ReleaseDomain) void {
        self.dealer.deinit();
        self.writer.retire(releases);
    }
};

/// Implements `( state count pool -- state results )`: draws `count` distinct
/// integers below `pool`.
fn randDeal(fiber: *Fiber) MachineError!void {
    try fiber.require(3);
    const pool = try popCount(fiber, 0, "a nonnegative pool size");
    const count = try popCount(fiber, 0, "a nonnegative draw count");
    if (count > pool) return fiber.fail(.domain, "rand.deal cannot draw more values than the pool holds");
    const state = try popState(fiber);
    try fiber.pushOwned(try stateValue(fiber, state.advanced(count)));
    if (count == 0) {
        return fiber.pushOwned(try list.fromValues(fiber.allocator, &.{}));
    }
    try support.Kernel(DealKernel).run(fiber, .{}, .{ .state = state, .pool = pool }, @intCast(count));
}

/// The dealer as a kernel. Its ranges are charged to the budget in order, and
/// the table of displaced indices stays in the output between ranges.
const DealKernel = struct {
    pub const arity = 0;
    pub const Params = struct { state: State, pool: u64 };
    pub const Output = DealOutput;

    pub fn prepare(fiber: *Fiber, _: [0]Value, _: Params, length: usize) error{OutOfMemory}!Output {
        var dealer = try Dealer.init(fiber.allocator, length);
        errdefer dealer.deinit();
        return .{ .dealer = dealer, .writer = try heap.LeafWriter(.leaf_i64).init(fiber.allocator, length) };
    }

    pub fn chunk(params: Params, _: [0]Value, output: *Output, range: flat.Chunk, _: *Fiber) MachineError!void {
        output.dealer.deal(params.state, params.pool, range, output.writer.unpublishedRange(range.start, range.len()));
    }

    pub fn finish(output: *Output) Value {
        output.dealer.deinit();
        return output.writer.finish();
    }
};

/// Implements `( state values -- state values )`: returns a uniformly selected
/// permutation of a list. One kernel runs in two phases. First, it deals a full
/// permutation of the list's indices. Second, it gathers the elements through
/// that permutation. As a result, a list of any element kind can be permuted,
/// and a typed leaf keeps its representation. The state advances by the
/// length.
fn randShuffle(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var values = try fiber.popValue();
    defer values.deinit();
    if (values.borrow() != .list) return fiber.typeError("a list to shuffle");
    const state = try popState(fiber);
    const length: usize = @intCast(values.borrow().list.length());
    try fiber.pushOwned(try stateValue(fiber, state.advanced(@intCast(length))));
    if (length == 0) return fiber.pushOwned(values.take());
    const source_kind = values.borrow().list.kind();
    inline for (leaf_kinds) |candidate| {
        if (candidate == source_kind)
            return support.Kernel(ShuffleKernel(candidate)).run(fiber, .{&values}, state, length);
    }
    return support.Kernel(ShuffleKernel(null)).run(fiber, .{&values}, state, length);
}

const leaf_kinds = [_]value.HeapKind{
    .leaf_u8,
    .leaf_i64,
    .leaf_f64,
    .leaf_char1,
    .leaf_char2,
    .leaf_char4,
};

/// Returns the shuffle kernel for one source representation. `kind` is the
/// source's leaf representation, which the result shares, or null for a boxed
/// source, whose elements are retained into a new list.
fn ShuffleKernel(comptime kind: ?value.HeapKind) type {
    return struct {
        pub const arity = 1;
        pub const Params = State;
        pub const Output = struct {
            allocator: std.mem.Allocator,
            dealer: Dealer,
            permutation: []i64,
            phase: enum { deal, gather },
            result: if (kind) |leaf| heap.LeafWriter(leaf) else heap.OwnedValueBuffer,

            pub fn retire(self: *Output, releases: *heap.ReleaseDomain) void {
                self.dealer.deinit();
                self.allocator.free(self.permutation);
                if (kind != null) self.result.retire(releases) else self.result.deinit();
            }
        };

        pub fn prepare(fiber: *Fiber, _: [1]Value, _: State, length: usize) error{OutOfMemory}!Output {
            var dealer = try Dealer.init(fiber.allocator, length);
            errdefer dealer.deinit();
            const permutation = try fiber.allocator.alloc(i64, length);
            errdefer fiber.allocator.free(permutation);
            return .{
                .allocator = fiber.allocator,
                .dealer = dealer,
                .permutation = permutation,
                .phase = .deal,
                .result = if (kind) |leaf|
                    try heap.LeafWriter(leaf).init(fiber.allocator, length)
                else
                    try heap.OwnedValueBuffer.init(fiber.releases, length),
            };
        }

        pub fn chunk(state: State, operands: [1]Value, output: *Output, range: flat.Chunk, _: *Fiber) MachineError!void {
            const source = operands[0];
            switch (output.phase) {
                .deal => output.dealer.deal(state, @intCast(source.list.length()), range, output.permutation[range.start..range.end]),
                .gather => {
                    const permutation = output.permutation[range.start..range.end];
                    if (kind) |leaf| {
                        const elements = heap.leafElements(leaf, source.list);
                        for (output.result.unpublishedRange(range.start, range.len()), permutation) |*target, position|
                            target.* = elements[@intCast(position)];
                    } else {
                        for (permutation) |position|
                            output.result.appendBorrowed(list.atUnchecked(source, @intCast(position)));
                    }
                },
            }
        }

        /// Returns the length of the next phase. After the deal phase, the
        /// gather phase runs over the same length. After the gather phase, the
        /// function returns null because the result is ready.
        pub fn next(_: *Fiber, output: *Output) MachineError!?usize {
            switch (output.phase) {
                .deal => {
                    output.phase = .gather;
                    return output.permutation.len;
                },
                .gather => return null,
            }
        }

        pub fn finish(output: *Output) Value {
            output.dealer.deinit();
            output.allocator.free(output.permutation);
            return if (kind != null) output.result.finish() else output.result.takeList();
        }
    };
}

/// Pushes a random integer from the process's cryptographically secure random
/// number generator, which it reads through the runtime's I/O interface. This
/// is the only impure word in this file.
fn entropy(fiber: *Fiber) MachineError!void {
    const io = fiber.inherited.runtime().host_io;
    var bytes: [8]u8 = undefined;
    std.Io.randomSecure(io, &bytes) catch
        return fiber.fail(.io, "entropy is unavailable");
    try fiber.pushOwned(.{ .int = @bitCast(std.mem.readInt(u64, &bytes, .little)) });
}
