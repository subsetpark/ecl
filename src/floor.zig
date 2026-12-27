//! The operand stack's floor, which is the lowest depth that a word may reach.
//! A boundary or an isolated application sets a hard floor. A measured
//! application sets a soft floor, which moves down on demand, and afterwards
//! the application restores the values that its quotation only read. All code
//! that reads or moves the floor is in this file.
//!
//! Floors nest. Code that sets a floor over another floor keeps the floor
//! beneath as one `Beneath` value and restores it when it closes. A boundary
//! or an isolated application sets a hard floor, so a soft floor beneath it
//! admits nothing while that boundary or application is open. Underflow
//! happens only at the lowest hard floor.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const poll_api = @import("poll.zig");
const machine = @import("machine.zig");
const Value = value.Value;
const Fiber = machine.Fiber;
const MachineError = machine.MachineError;

/// A fiber's current floor. `guard` is the depth that an operand check
/// compares against: either the base, or one past the highest returned
/// original of the innermost soft floor. `guard` is never above the stack
/// depth, and every change to the floor goes through `set`.
pub const StackFloor = struct {
    base: usize = 0,
    /// The innermost soft floor when the current floor is a soft floor, and
    /// null otherwise. When it is set, its `floor` equals `base`.
    soft: ?*SoftFloor = null,
    guard: usize = 0,

    /// Sets the floor that an application or boundary installs or restores,
    /// and whether that floor is soft. `guard` is updated to match.
    pub fn set(self: *StackFloor, base: usize, soft: ?*SoftFloor) void {
        self.base = base;
        self.soft = soft;
        self.guard = if (soft) |floor| floor.watermark() else base;
    }

    /// Returns the current floor in the form that `restore` accepts.
    pub fn beneath(self: *const StackFloor) Beneath {
        return if (self.soft) |outer| .{ .soft = outer } else .{ .hard = self.base };
    }

    /// Restores a floor that an application or boundary replaced with its own
    /// floor.
    pub fn restore(self: *StackFloor, saved: Beneath) void {
        switch (saved) {
            .hard => |base| self.set(base, null),
            .soft => |outer| self.set(outer.floor, outer),
        }
    }

    /// Makes `floor` the innermost soft floor at `base`, above the current
    /// floor. `restore(floor.beneath)` undoes this.
    pub fn enter(self: *StackFloor, floor: *SoftFloor, base: usize) void {
        floor.floor = base;
        floor.beneath = self.beneath();
        self.set(base, floor);
    }

    /// Records that the stack shrank to `depth` without an operand check. The
    /// shrink consumes every returned original at or above `depth`.
    pub fn noteShrink(self: *StackFloor, depth: usize) void {
        if (depth >= self.guard) return;
        const floor = self.soft.?;
        floor.dropReturnedFrom(depth);
        self.guard = floor.watermark();
    }

    /// Returns the hard floor beneath every soft floor, which is the depth at
    /// which underflow happens.
    fn hard(self: *const StackFloor) usize {
        var floor = self.soft orelse return self.base;
        while (true) switch (floor.beneath) {
            .hard => |base| return base,
            .soft => |outer| floor = outer,
        };
    }
};

/// The floor beneath the current one: either a hard floor at a depth, or a
/// soft floor. A soft floor's depth is read when the floor is restored,
/// because a soft floor moves. Any code that sets a floor above another floor
/// keeps one of these values.
pub const Beneath = union(enum) {
    hard: usize,
    soft: *SoftFloor,
};

/// The floor of a measured application. The application's quotation runs on
/// a substack that starts empty and takes operands from beneath on demand.
/// When a word needs more operands than the substack holds, the fiber
/// retains a copy of each missing value in `originals` and lowers the floor
/// to include it. These copies are called originals, and lowering the floor
/// over a value is called admitting it. As a result, the quotation consumes
/// exactly the values that its words required, which is the stack effect
/// that the quotation has when it is treated as a black box. Underflow still
/// happens only at the hard floor beneath.
///
/// An implicit restore does not produce values. A guard test or a cleave
/// quotation consumes nothing on behalf of its combinator. Therefore, when
/// such a quotation admitted a value that this floor also holds as an
/// original, the restore puts the value back as the same original, and this
/// floor records its position until a later word requires it. Such a value
/// is called a returned original. A finalize removes the recorded values
/// before it restores its own copies. By contrast, a word that puts values
/// back, such as `dip`, `above`, or `below`, is an ordinary stack operation,
/// and it produces the values that it puts back.
pub const SoftFloor = struct {
    /// This application's floor. While this is the innermost soft floor, it
    /// equals the fiber's floor base.
    floor: usize = 0,
    /// The floor that was current when this floor was entered.
    beneath: Beneath = .{ .hard = 0 },
    /// Retained copies of the admitted values, with the value nearest the
    /// entry first. A few copies are stored inline, so a small quotation admits
    /// values without allocating.
    originals: heap.InlineList(Original, 4, .{ .value = .{ .int = 0 }, .shared = false }) = .empty,
    /// The positions of returned originals in the substack, in ascending
    /// order.
    returned: std.ArrayList(u32) = .empty,

    const Original = struct {
        value: Value,
        /// Whether the floor beneath also holds this value as an original. When
        /// it does, a restore puts the value back as that floor's returned
        /// original.
        shared: bool,
    };

    fn beneathFloor(self: *const SoftFloor) usize {
        return switch (self.beneath) {
            .hard => |base| base,
            .soft => |outer| outer.floor,
        };
    }
    /// Returns the depth that an operand check compares against while this
    /// floor is innermost: one past the highest returned original, or the
    /// floor itself when there is none.
    fn watermark(self: *const SoftFloor) usize {
        if (self.returned.items.len == 0) return self.floor;
        return @as(usize, self.returned.items[self.returned.items.len - 1]) + 1;
    }
    /// Consumes every returned original at or above `position` by removing
    /// its record.
    fn dropReturnedFrom(self: *SoftFloor, position: usize) void {
        while (self.returned.items.len != 0 and self.returned.items[self.returned.items.len - 1] >= position)
            _ = self.returned.pop();
    }
    /// Whether `position` is a returned original. When it is, this function
    /// consumes the original's record.
    fn takeReturnedAt(self: *SoftFloor, position: usize) bool {
        if (self.returned.items.len == 0) return false;
        if (self.returned.items[self.returned.items.len - 1] != position) return false;
        _ = self.returned.pop();
        return true;
    }
    fn retire(self: *SoftFloor, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        for (self.originals.items()) |original| releases.releaseValue(original.value);
        self.originals.deinit(allocator);
        self.returned.deinit(allocator);
    }
};

/// Makes `count` operands available across the innermost soft floor, when
/// there is one. Any returned original that the count reaches is consumed,
/// and values that the substack lacks are admitted from beneath. Returns
/// false when a hard floor leaves fewer than `count` values, and the caller
/// then reports the failure.
pub fn cover(fiber: *Fiber, count: usize) error{OutOfMemory}!bool {
    const floor = fiber.floor.soft orelse return false;
    std.debug.assert(floor.floor == fiber.floor.base);
    const held = fiber.stack.items.len - fiber.floor.base;
    if (count <= held) {
        floor.dropReturnedFrom(fiber.stack.items.len - count);
        fiber.floor.guard = floor.watermark();
        return true;
    }
    return admit(fiber, floor, count - held);
}

/// Admits `needed` values across `innermost`, and across each enclosing
/// soft floor whose region does not hold enough of them, so that every
/// floor that the values cross records them. Nothing changes when a hard
/// floor leaves fewer than `needed` values. The number of copies is bounded
/// by the arity of the word that requires them.
fn admit(fiber: *Fiber, innermost: *SoftFloor, needed: usize) error{OutOfMemory}!bool {
    var floor = innermost;
    var deficit = needed;
    while (true) {
        try floor.originals.ensureUnusedCapacity(fiber.allocator, deficit);
        const held = floor.floor - floor.beneathFloor();
        if (deficit <= held) break;
        switch (floor.beneath) {
            .hard => return false,
            .soft => |outer| {
                deficit -= held;
                floor = outer;
            },
        }
    }
    floor = innermost;
    deficit = needed;
    while (true) {
        const held = floor.floor - floor.beneathFloor();
        // The floor beneath also holds a value as an original in two cases:
        // when the value lies beneath that floor, because the next iteration
        // admits it across that floor, or when the value is one of that
        // floor's returned originals.
        const outer: ?*SoftFloor = switch (floor.beneath) {
            .hard => null,
            .soft => |outer| outer,
        };
        var records: usize = if (outer) |enclosing| enclosing.returned.items.len else 0;
        for (1..deficit + 1) |offset| {
            const position = floor.floor - offset;
            const item = fiber.stack.items[position];
            heap.retainValue(item);
            var shared = false;
            if (outer) |enclosing| {
                if (position < enclosing.floor) {
                    shared = true;
                } else {
                    while (records != 0 and enclosing.returned.items[records - 1] > position) records -= 1;
                    shared = records != 0 and enclosing.returned.items[records - 1] == position;
                }
            }
            floor.originals.appendAssumeCapacity(.{ .value = item, .shared = shared });
        }
        floor.floor -= deficit;
        floor.dropReturnedFrom(innermost.floor);
        if (deficit <= held) break;
        deficit -= held;
        floor = floor.beneath.soft;
    }
    // Enclosing floors that admitted nothing may still hold returned originals
    // inside the region that the innermost floor now covers.
    while (floor.beneath == .soft) {
        floor = floor.beneath.soft;
        floor.dropReturnedFrom(innermost.floor);
    }
    fiber.floor.set(innermost.floor, innermost);
    return true;
}

/// A value taken from the top of the stack, and whether it is an original of
/// the innermost soft floor.
const Taken = struct { item: heap.OwnedValue, original: bool };

/// Pops the top operand, and reports whether it is an original of the
/// innermost soft floor. The operand is an original when this call admits
/// it, or when an implicit restore returned it.
fn takeOriginal(fiber: *Fiber) MachineError!Taken {
    var original = false;
    if (fiber.floor.soft) |floor| {
        const depth = fiber.stack.items.len;
        if (depth == fiber.floor.base) {
            if (!try cover(fiber, 1)) return fiber.failShort(1);
            original = true;
        } else if (floor.takeReturnedAt(depth - 1)) {
            fiber.floor.guard = floor.watermark();
            original = true;
        }
    }
    return .{ .item = try fiber.popValue(), .original = original };
}

/// Records the value at `position` as a returned original of the innermost
/// soft floor, when there is one. The value was put back, and the floor also
/// holds it as an original. Because of the record, the first operand check
/// that reaches the value consumes it, and a restore removes it. Positions
/// are recorded in ascending order, above every record that the floor
/// already holds.
fn noteReturned(fiber: *Fiber, position: usize) error{OutOfMemory}!void {
    const floor = fiber.floor.soft orelse return;
    std.debug.assert(position >= floor.watermark());
    try floor.returned.append(fiber.allocator, @intCast(position));
    fiber.floor.guard = position + 1;
}

/// Fails the way an operand check would, unless `count` values lie above the
/// hard floor. This function admits none of the values, so a word that takes
/// a user-sized count can then take them one at a time.
pub fn requireReachable(fiber: *Fiber, count: usize) MachineError!void {
    if (count > fiber.stack.items.len - fiber.floor.hard()) return fiber.failShort(count);
}

/// Whether `count` values lie above the hard floor.
pub fn reachable(fiber: *const Fiber, count: usize) bool {
    return count <= fiber.stack.items.len - fiber.floor.hard();
}

/// Pushes copies of the `count` values beneath stack depth `top`, in order.
/// These copies are the inputs that a counted quotation is about to
/// consume.
pub fn copyInputs(fiber: *Fiber, top: usize, count: usize) error{OutOfMemory}!void {
    for (top - count..top) |position| try fiber.pushBorrowed(fiber.stack.items[position]);
}

/// Begins a test that the running evaluation runs itself, over copies of its
/// `consumed` inputs. A hard floor beneath the copies protects the caller's
/// values. Returns the base of the floor that `endTest` restores, which must
/// be a hard floor.
pub fn beginTest(fiber: *Fiber, consumed: usize) error{OutOfMemory}!usize {
    std.debug.assert(fiber.floor.soft == null);
    const depth = fiber.stack.items.len;
    try copyInputs(fiber, depth, consumed);
    const beneath = fiber.floor.base;
    fiber.floor.set(depth, null);
    return beneath;
}

/// Ends the test that `beginTest` began, and returns the number of values
/// that the test left.
pub fn endTest(fiber: *Fiber, beneath: usize) usize {
    const left = fiber.stack.items.len - fiber.floor.base;
    fiber.floor.set(beneath, null);
    return left;
}

/// Removes the `count` values beneath the top `kept` values, and closes the
/// gap. Both counts come from a quotation's summary, which a constant
/// bounds, so this is not user-sized work.
pub fn dropBeneath(fiber: *Fiber, count: usize, kept: usize) void {
    const items = fiber.stack.items;
    const start = items.len - kept - count;
    fiber.floor.noteShrink(start);
    for (items[start..][0..count]) |item| fiber.releases.releaseValue(item);
    std.mem.copyForwards(Value, items[start..][0..kept], items[start + count ..][0..kept]);
    fiber.stack.items.len -= count;
}

/// One in-place reversal of the stack span `[lo, hi)`, advanced under a
/// work budget. The reversal swaps values inward from both ends, which keeps
/// every stack position live between steps. Therefore a fiber that is torn
/// down during a reversal releases each value exactly once.
const StackReversal = struct {
    lo: usize,
    hi: usize,

    const none: StackReversal = .{ .lo = 0, .hi = 0 };

    fn of(lo: usize, hi: usize) StackReversal {
        std.debug.assert(lo <= hi);
        return .{ .lo = lo, .hi = hi };
    }

    /// Advances as far as `work` allows. Returns true once the span is
    /// reversed.
    fn advance(self: *StackReversal, items: []Value, work: *poll_api.WorkBudget) bool {
        std.debug.assert(self.hi <= items.len);
        const granted = work.take((self.hi - self.lo) / 2);
        for (0..granted) |_| {
            self.hi -= 1;
            std.mem.swap(Value, &items[self.lo], &items[self.hi]);
            self.lo += 1;
        }
        return self.hi - self.lo < 2;
    }
};

/// One in-place sweep, advanced under a work budget, that moves the values at
/// ascending stack positions to the top of the stack and closes the gaps
/// beneath them in order. Every step swaps values rather than moving them,
/// so each stack position stays live until the caller discards the swept
/// values at the top.
const StackSweep = struct {
    read: usize,
    write: usize,
    /// The index in `positions` of the next value to move to the top.
    next: usize = 0,

    fn from(position: usize) StackSweep {
        return .{ .read = position, .write = position };
    }

    /// Advances over the stack above the read position as far as `work`
    /// allows. Returns true once the values at `positions` occupy the top of
    /// the stack, with the values between them packed beneath in their
    /// original order.
    fn advance(self: *StackSweep, items: []Value, positions: []const u32, work: *poll_api.WorkBudget) bool {
        const granted = work.take(items.len - self.read);
        for (0..granted) |_| {
            if (self.next < positions.len and positions[self.next] == self.read) {
                self.next += 1;
            } else {
                std.mem.swap(Value, &items[self.write], &items[self.read]);
                self.write += 1;
            }
            self.read += 1;
        }
        return self.read == items.len;
    }
};

/// What happens to the region that a measured quotation leaves.
pub const Placement = enum {
    /// The restored originals go on top of the region.
    above,
    /// The restored originals go beneath the region.
    below,
    /// The region is dropped. A test's result was read from the region, and
    /// the test has no lasting effect on the stack.
    discarded,
    /// The region moves into `results`, in stack order, and a cleave puts it
    /// back once every quotation has run.
    collected,
    /// The region moves into `results` from its top down, and the originals
    /// are released rather than restored. This is because a spread's quotation
    /// keeps what it consumed, and the quotation before it takes from what
    /// remains.
    taken,

    /// Whether the restore is the combinator's own bookkeeping rather than a
    /// word that puts values back. An implicit restore's originals were not
    /// consumed, so they are not produced either.
    fn implicit(self: Placement) bool {
        return switch (self) {
            .above, .below => false,
            .discarded, .collected, .taken => true,
        };
    }
};

/// A quotation that runs over a soft floor, together with the bounded phases
/// that restore the stack after the quotation returns. The phases run in
/// this order:
///
/// 1. Originals that an inner implicit restore returned are moved to the top
///    of the region and dropped.
/// 2. The region is placed according to `placement`: `above` leaves it in
///    place, `discarded` drops it, and `below`, `collected`, and `taken`
///    gather it into `results`.
/// 3. The admitted originals are put back in their original order (or
///    released for `taken`).
/// 4. For `below`, the gathered results are pushed back above the restored
///    originals.
///
/// Each phase does user-sized work, and it advances only as far as the
/// turn's work budget allows. No phase takes a live value off the stack
/// except to release it or to collect it.
///
/// When the restore is implicit, a restored original that the floor beneath
/// also holds goes back as that floor's returned original. Therefore a guard
/// test or a cleave quotation that only read a value beneath the floor did
/// not produce it. `above` and `below` produce the values that they
/// restore.
/// Storage for values gathered from a measured region. Up to four values stay
/// inline, so the common case allocates nothing. A region that outgrows four
/// values moves once into a heap-allocated `Spill` that carries its own
/// retirement node, so abandoning a large region hands retirement to the
/// release domain in O(1) without allocating during teardown.
const ResultBuffer = struct {
    const inline_capacity = 4;

    const Spill = struct {
        retirement: heap.ReleaseDomain.Retirement = .{},
        list: std.ArrayList(Value) = .empty,
        pushed: usize = 0,

        pub fn advanceRetirement(
            releases: *heap.ReleaseDomain,
            allocator: std.mem.Allocator,
            self: *Spill,
        ) bool {
            if (self.pushed < self.list.items.len) {
                releases.releaseValue(self.list.items[self.pushed]);
                self.pushed += 1;
                if (self.pushed < self.list.items.len) return false;
            }
            self.list.deinit(allocator);
            allocator.destroy(self);
            return true;
        }
    };

    near: [inline_capacity]Value = @splat(.{ .int = 0 }),
    near_len: usize = 0,
    near_pushed: usize = 0,
    far: ?*Spill = null,

    const empty: ResultBuffer = .{};

    fn isReset(self: *const ResultBuffer) bool {
        return if (self.far) |spill| spill.pushed == 0 else self.near_pushed == 0;
    }

    fn ensureUnusedCapacity(self: *ResultBuffer, allocator: std.mem.Allocator, extra: usize) error{OutOfMemory}!void {
        if (self.far) |spill| return spill.list.ensureUnusedCapacity(allocator, extra);
        if (self.near_len + extra <= inline_capacity) return;
        const spill = try allocator.create(Spill);
        errdefer allocator.destroy(spill);
        spill.* = .{ .pushed = self.near_pushed };
        try spill.list.ensureTotalCapacity(allocator, self.near_len + extra);
        spill.list.appendSliceAssumeCapacity(self.near[0..self.near_len]);
        self.near_len = 0;
        self.near_pushed = 0;
        self.far = spill;
    }

    fn appendAssumeCapacity(self: *ResultBuffer, item: Value) void {
        if (self.far) |spill| return spill.list.appendAssumeCapacity(item);
        std.debug.assert(self.near_len < inline_capacity);
        self.near[self.near_len] = item;
        self.near_len += 1;
    }

    fn pushReverse(self: *ResultBuffer, fiber: *Fiber, work: *poll_api.WorkBudget) error{OutOfMemory}!bool {
        if (self.far) |spill| {
            const granted = work.take(spill.list.items.len - spill.pushed);
            for (0..granted) |_| try fiber.pushOwned(spill.list.pop().?);
            return spill.list.items.len == spill.pushed;
        }
        const granted = work.take(self.near_len - self.near_pushed);
        for (0..granted) |_| {
            self.near_len -= 1;
            try fiber.pushOwned(self.near[self.near_len]);
        }
        return self.near_len == self.near_pushed;
    }

    fn pushForward(self: *ResultBuffer, fiber: *Fiber, work: *poll_api.WorkBudget) error{OutOfMemory}!bool {
        if (self.far) |spill| {
            const items = spill.list.items;
            const end = spill.pushed + work.take(items.len - spill.pushed);
            while (spill.pushed != end) {
                const item = items[spill.pushed];
                spill.pushed += 1;
                try fiber.pushOwned(item);
            }
            if (spill.pushed != items.len) return false;
            spill.list.clearRetainingCapacity();
            spill.pushed = 0;
            return true;
        }
        const end = self.near_pushed + work.take(self.near_len - self.near_pushed);
        while (self.near_pushed != end) {
            const item = self.near[self.near_pushed];
            self.near_pushed += 1;
            try fiber.pushOwned(item);
        }
        if (self.near_pushed != self.near_len) return false;
        self.near_len = 0;
        self.near_pushed = 0;
        return true;
    }

    fn retire(self: *ResultBuffer, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        if (self.far) |spill| {
            self.far = null;
            if (spill.pushed == spill.list.items.len) {
                spill.list.deinit(allocator);
                allocator.destroy(spill);
                return;
            }
            releases.retire(spill, &spill.retirement);
            return;
        }
        for (self.near[self.near_pushed..self.near_len]) |item| releases.releaseValue(item);
        self.* = .empty;
    }
};

pub const Region = struct {
    placement: Placement,
    /// The soft floor that `Fiber.beginApplication` runs the quotation over.
    floor: SoftFloor = .{},
    /// The values that a gathered region held, in stack order for `collected`
    /// and top-down for `below` and `taken`.
    results: ResultBuffer = .empty,
    /// The region's base, which is the floor as the quotation left it.
    base: usize = 0,
    /// The number of originals that are put back, which is the floor's count of
    /// originals before the restore starts.
    restored: usize = 0,
    sweep: StackSweep = .from(0),
    /// The reversal that orders a `collected` region before it is gathered.
    reversal: StackReversal = .none,
    phase: Phase = .begin,

    const Phase = enum { begin, sweep, drop, clear, reverse, gather, surface, push, finished };

    /// The order in which `pushResults` pushes gathered values back onto the
    /// stack: `forward` pushes in gathered order (for `cleave`), and `reverse`
    /// pops them back to front (for `below` and `spread`).
    pub const ResultOrder = enum { forward, reverse };

    pub fn init(placement: Placement) Region {
        return .{ .placement = placement };
    }

    /// Prepares the floor for another quotation after a restore has finished.
    pub fn reset(self: *Region) void {
        std.debug.assert(self.floor.originals.len() == 0 and self.floor.returned.items.len == 0 and self.results.isReset());
        self.phase = .begin;
    }

    /// Pushes the gathered results back onto the stack as far as the turn's
    /// work budget allows, transferring ownership of each value before pushing
    /// it so that failure or cancellation retires every value exactly once.
    /// Returns true once every result has been pushed.
    pub fn pushResults(self: *Region, fiber: *Fiber, order: ResultOrder) error{OutOfMemory}!bool {
        const work = fiber.workBudget();
        return switch (order) {
            .reverse => self.results.pushReverse(fiber, work),
            .forward => self.results.pushForward(fiber, work),
        };
    }

    /// Returns the value that a test left on top of its region. A test that
    /// left nothing took its result from beneath, like any operand that its
    /// words required. In that case the value is admitted now, so the restore
    /// puts it back.
    pub fn takeTestResult(self: *Region, fiber: *Fiber) MachineError!heap.OwnedValue {
        if (fiber.stack.items.len != self.base) return fiber.popValue();
        try self.floor.originals.ensureUnusedCapacity(fiber.allocator, 1);
        const taken = try takeOriginal(fiber);
        heap.retainValue(taken.item.borrow());
        self.floor.originals.appendAssumeCapacity(.{ .value = taken.item.borrow(), .shared = taken.original });
        self.base -= 1;
        return taken.item;
    }

    /// Restores the stack as far as the turn's work budget allows. Returns true
    /// once the region is placed and every original is back.
    pub fn advance(self: *Region, fiber: *Fiber) MachineError!bool {
        const work = fiber.workBudget();
        while (true) switch (self.phase) {
            .begin => {
                self.restored = self.floor.originals.len();
                const returned = self.floor.returned.items;
                if (self.placement == .discarded) {
                    self.phase = .clear;
                } else if (returned.len == 0) {
                    try self.placeRegion(fiber);
                } else {
                    // The region lies above the floor beneath, and that floor's
                    // returned originals all lie below the region. Therefore only
                    // this floor's records refer to positions in the region.
                    self.sweep = .from(returned[0]);
                    self.phase = .sweep;
                }
            },
            .sweep => {
                if (!self.sweep.advance(fiber.stack.items, self.floor.returned.items, work)) return false;
                self.phase = .drop;
            },
            .drop => {
                const returned = &self.floor.returned;
                const granted = work.take(returned.items.len);
                fiber.discard(granted);
                returned.shrinkRetainingCapacity(returned.items.len - granted);
                if (returned.items.len != 0) return false;
                try self.placeRegion(fiber);
            },
            .clear => {
                const granted = work.take(fiber.stack.items.len - self.base);
                fiber.discard(granted);
                if (fiber.stack.items.len != self.base) return false;
                self.floor.returned.clearRetainingCapacity();
                self.phase = .surface;
            },
            .reverse => {
                if (!self.reversal.advance(fiber.stack.items, work)) return false;
                try self.results.ensureUnusedCapacity(fiber.allocator, fiber.stack.items.len - self.base);
                self.phase = .gather;
            },
            .gather => {
                const granted = work.take(fiber.stack.items.len - self.base);
                for (0..granted) |_| {
                    var item = try fiber.popValue();
                    self.results.appendAssumeCapacity(item.take());
                }
                if (fiber.stack.items.len != self.base) return false;
                self.phase = .surface;
            },
            .surface => {
                const originals = &self.floor.originals;
                const granted = work.take(originals.len());
                if (self.placement == .taken) {
                    for (0..granted) |_| fiber.releases.releaseValue(originals.pop().?.value);
                    if (originals.len() != 0) return false;
                    self.phase = .finished;
                    continue;
                }
                for (0..granted) |_| {
                    const original = originals.pop().?;
                    try fiber.pushOwned(original.value);
                    if (original.shared and self.placement.implicit())
                        try noteReturned(fiber, fiber.stack.items.len - 1);
                }
                if (originals.len() != 0) return false;
                self.phase = if (self.placement == .below) .push else .finished;
            },
            .push => {
                if (!try self.pushResults(fiber, .reverse)) return false;
                self.phase = .finished;
            },
            .finished => return true,
        };
    }

    /// Chooses the next phase from the placement. When this is called, the
    /// region holds only results.
    fn placeRegion(self: *Region, fiber: *const Fiber) error{OutOfMemory}!void {
        switch (self.placement) {
            .above => self.phase = .surface,
            .collected => {
                self.reversal = .of(self.base, fiber.stack.items.len);
                self.phase = .reverse;
            },
            // `below` pops `results` back onto the stack and `spread` reads
            // them back to front, so neither reverses the region first.
            .below, .taken => {
                try self.results.ensureUnusedCapacity(fiber.allocator, fiber.stack.items.len - self.base);
                self.phase = .gather;
            },
            .discarded => unreachable,
        }
    }

    pub fn retire(self: *Region, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        self.results.retire(releases, allocator);
        self.floor.retire(releases, allocator);
    }
};
