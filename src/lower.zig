//! The walker that reads a quotation's forms before they run. One walk tracks
//! what the forms do to the stack: which values are quotation literals that
//! the code pushed, what each local holds, and what each combinator does when
//! it is applied to literals. Beyond that, the reader decides what it records
//! for each value. For example, a stack summary records nothing, and a scalar
//! program records a register.
const std = @import("std");
const value = @import("value.zig");
const list = @import("list.zig");
const env = @import("env.zig");
const machine = @import("machine.zig");
const combinators = @import("combinators.zig");
const prims = @import("prims.zig");

const Header = value.ListHandle;
const Fiber = machine.Fiber;

/// What code does to the stack: how many values it takes from beneath the
/// depth where it starts, and how many it leaves there.
pub const Counts = struct {
    consumed: u32,
    produced: u32,
};

/// The reasons that a walk has no result. `Unread` means that the walk met a
/// form it cannot read. `Exhausted` means that the walk reached a bound
/// before it could decide.
pub const Stop = error{ Unread, Exhausted };

/// The location of a form: the code list that holds it and its index.
pub const At = struct { code: *Header, index: u32 };

pub const Policy = struct {
    /// The largest number of values that the walk tracks at once.
    capacity: usize,
    /// The longest quotation, in forms, that the walk reads when a
    /// combinator applies it.
    max_operand_forms: usize,
    /// The number of forms that one walk may visit across everything it
    /// descends into. This limit bounds the walk by a constant rather than
    /// by the size of the program.
    max_visited: usize,
    /// The greatest depth to which a walk descends through quotation
    /// literals.
    max_depth: usize,
    /// Whether the walk reads `branch` and `if` applied to literals. When this
    /// is enabled, the walk accepts them only when both branches have the
    /// same counts, and the values that they leave are then known only by
    /// count.
    branches: bool,
};

/// The largest number of locals that one walk holds bound at once.
pub const max_locals = 16;

/// The walk's record of one value on the stack: the quotation literal that
/// the code pushed, when the value is one, and whatever the reader records
/// for the value.
pub fn StackValue(comptime Payload: type) type {
    return struct {
        literal: ?*Header = null,
        payload: ?Payload = null,
    };
}

/// Returns a walk for one reader. `Mode` supplies these declarations:
///
/// - `Payload`: what the reader records for a value.
/// - `policy`: the walk's bounds.
/// - `constant(form) ?Payload`: called for a form that pushes itself. It
///   returns null when the reader cannot use the form.
/// - `builtin(primitive, word, at, inputs, outputs) bool`: called for a
///   builtin whose declared effect is exact. It returns false when the
///   reader cannot use the builtin.
/// - `source(fiber, visited, source) !Counts`: called for a source word, and
///   it reads the word's body.
pub fn Walker(comptime Mode: type) type {
    return struct {
        const Self = @This();
        const policy: Policy = Mode.policy;
        pub const Item = StackValue(Mode.Payload);
        const Items = [policy.capacity]Item;

        fiber: *Fiber,
        mode: *Mode,
        /// The number of forms visited so far. The count is shared with the
        /// walks that this walk starts for word bodies.
        visited: *usize,
        // SAFETY: only the first `height` entries are read.
        stack: Items = undefined,
        height: usize = 0,
        /// The lowest height that any form has needed since a combinator last
        /// set this field. The values that the quotation being read consumes
        /// lie above this height.
        low: usize = 0,
        // SAFETY: only the first `bound` entries are read.
        locals: [max_locals]Item = undefined,
        bound: usize = 0,

        /// Starts the walk with `count` values on the stack, and returns their
        /// records for the caller to fill in.
        pub fn open(self: *Self, count: usize) []Item {
            std.debug.assert(count <= policy.capacity);
            self.height = count;
            self.low = count;
            return self.stack[0..count];
        }

        fn push(self: *Self, item: Item) Stop!void {
            if (self.height == policy.capacity) return error.Unread;
            self.stack[self.height] = item;
            self.height += 1;
        }

        fn pushAll(self: *Self, items: []const Item) Stop!void {
            if (items.len > policy.capacity - self.height) return error.Unread;
            @memcpy(self.stack[self.height..][0..items.len], items);
            self.height += items.len;
        }

        fn pop(self: *Self) Stop!Item {
            if (self.height == 0) return error.Unread;
            self.height -= 1;
            self.low = @min(self.low, self.height);
            return self.stack[self.height];
        }

        /// Records that the top `count` values were needed.
        fn need(self: *Self, count: usize) Stop!void {
            if (self.height < count) return error.Unread;
            self.low = @min(self.low, self.height - count);
        }

        /// Pops the quotation that a combinator is about to apply. The walk
        /// knows the quotation only when it is a literal that the code pushed.
        fn operand(self: *Self) Stop!*Header {
            const literal = (try self.pop()).literal orelse return error.Unread;
            if (literal.length() > policy.max_operand_forms) return error.Unread;
            return literal;
        }

        /// Returns what the forms read so far consumed from beneath `floor`,
        /// which is the height that the walk started at, and what they left
        /// there.
        pub fn counts(self: *const Self, floor: usize) Counts {
            return .{ .consumed = @intCast(floor - self.low), .produced = @intCast(self.height - self.low) };
        }

        /// Reads `code` from the current stack state. The code's locals are
        /// its own, so the code reads none of its caller's locals and leaves
        /// none bound.
        pub fn run(self: *Self, code: *Header, depth: usize) (Stop || error{OutOfMemory})!void {
            const length: usize = @intCast(code.length());
            if (depth > policy.max_depth) return error.Exhausted;
            self.visited.* += length;
            if (self.visited.* > policy.max_visited) return error.Exhausted;
            const outer = self.bound;
            for (0..length) |index| {
                const form = list.atUnchecked(.{ .list = code }, index);
                const word = switch (form) {
                    .symbol => |reference| reference,
                    .list => |literal| {
                        try self.push(.{ .literal = literal });
                        continue;
                    },
                    else => {
                        try self.push(.{ .payload = self.mode.constant(form) orelse return error.Unread });
                        continue;
                    },
                };
                // A quoted occurrence pushes its symbol.
                if (env.isQuoted(word.link)) {
                    try self.push(.{ .payload = self.mode.constant(form) orelse return error.Unread });
                    continue;
                }
                if (env.localOperand(word.link)) |count_or_index| {
                    try self.local(word.name, count_or_index, outer);
                    continue;
                }
                try self.call(word, .{ .code = code, .index = @intCast(index) }, depth);
            }
            // A local left bound would stay visible to the caller, and no
            // reader can describe that.
            if (self.bound != outer) return error.Unread;
        }

        /// Reads one lowered locals operation of the code whose locals start at
        /// `outer`. The operation either binds the top `count_or_index` values,
        /// pushes the local at that index, or drops that many locals. The walk
        /// stores locals the way the runtime does, with the top value first, so
        /// a read counts back from the end.
        fn local(self: *Self, name: u32, count_or_index: u32, outer: usize) Stop!void {
            const words = self.fiber.environment.localsWords();
            if (name == words.load) {
                if (count_or_index > max_locals - self.bound) return error.Unread;
                for (0..count_or_index) |index| self.locals[self.bound + index] = try self.pop();
                self.bound += count_or_index;
            } else if (name == words.get) {
                if (count_or_index >= self.bound - outer) return error.Unread;
                try self.push(self.locals[self.bound - 1 - count_or_index]);
            } else if (name == words.drop) {
                if (count_or_index > self.bound - outer) return error.Unread;
                self.bound -= count_or_index;
            } else return error.Unread;
        }

        fn call(self: *Self, word: value.Symbol, at: At, depth: usize) (Stop || error{OutOfMemory})!void {
            switch (try self.fiber.summaryTarget(word)) {
                .none => return error.Unread,
                .source => |source| {
                    const read = try self.mode.source(self.fiber, self.visited, source);
                    for (0..read.consumed) |_| _ = try self.pop();
                    for (0..read.produced) |_| try self.push(.{});
                },
                .builtin => |builtin| {
                    if (prims.shuffle(builtin.primitive)) |moved| return self.shuffle(moved);
                    if (prims.unsummarizable(builtin.primitive)) return error.Unread;
                    const declared = exact(builtin.effect) orelse return self.combinator(builtin.primitive, depth);
                    // An exact declared effect describes the word completely,
                    // unless the word runs a quotation that no walk reads.
                    if (takesQuotation(builtin.effect.?)) return error.Unread;
                    try self.need(declared.consumed);
                    // SAFETY: only the first `produced` entries are read, and
                    // the reader writes each of them.
                    var outputs: Items = undefined;
                    if (declared.produced > outputs.len) return error.Unread;
                    const inputs = self.stack[self.height - declared.consumed .. self.height];
                    if (!self.mode.builtin(builtin.primitive, word, at, inputs, outputs[0..declared.produced])) return error.Unread;
                    self.height -= declared.consumed;
                    try self.pushAll(outputs[0..declared.produced]);
                },
            }
        }

        /// Reads a word that only moves values. The records move the same way
        /// that the values will move.
        fn shuffle(self: *Self, moved: prims.Shuffle) Stop!void {
            switch (moved) {
                .dup => {
                    try self.need(1);
                    try self.push(self.stack[self.height - 1]);
                },
                .swap => {
                    try self.need(2);
                    std.mem.swap(Item, &self.stack[self.height - 1], &self.stack[self.height - 2]);
                },
                .over => {
                    try self.need(2);
                    try self.push(self.stack[self.height - 2]);
                },
                .pop => _ = try self.pop(),
            }
        }

        /// Reads two quotations of which one will run.
        fn branches(self: *Self, then: *Header, otherwise: *Header, depth: usize) (Stop || error{OutOfMemory})!void {
            const before = self.stack;
            const start = self.height;
            const beneath = self.low;
            self.low = start;
            try self.run(otherwise, depth + 1);
            const left = self.counts(start);
            self.stack = before;
            self.height = start;
            self.low = start;
            try self.run(then, depth + 1);
            // Which branch runs depends on data. Therefore the counts are
            // known only when the branches agree, and the values are not known
            // at all.
            if (!std.meta.eql(left, self.counts(start))) return error.Unread;
            @memset(self.stack[self.low..self.height], .{});
            self.low = @min(beneath, self.low);
        }

        /// Reads a combinator applied to quotation literals by reading the
        /// quotations that it would run. A quotation consumes what it needed
        /// from beneath the height where it started, and it leaves the values
        /// above that height.
        fn combinator(self: *Self, primitive: env.PrimitiveImpl, depth: usize) (Stop || error{OutOfMemory})!void {
            // SAFETY: the first `count` are written before they are read.
            var quotations: [combinators.max_counted]*Header = undefined;
            switch (combinators.flow(primitive)) {
                .declared => {
                    const sharing = combinators.listSharing(primitive) orelse return error.Unread;
                    const held = (try self.pop()).literal orelse return error.Unread;
                    const count: usize = @intCast(held.length());
                    if (count == 0 or count > quotations.len) return error.Unread;
                    for (0..count) |index| switch (list.atUnchecked(.{ .list = held }, index)) {
                        .list => |quotation| {
                            if (quotation.length() > policy.max_operand_forms) return error.Unread;
                            quotations[index] = quotation;
                        },
                        else => return error.Unread,
                    };
                    return switch (sharing) {
                        .cleave => self.cleave(quotations[0..count], depth),
                        .spread => self.spread(quotations[0..count], depth),
                    };
                },
                .apply => return self.run(try self.operand(), depth + 1),
                .dip => {
                    const applied = try self.operand();
                    const protected = try self.pop();
                    try self.run(applied, depth + 1);
                    return self.push(protected);
                },
                .branch => {
                    if (!policy.branches) return error.Unread;
                    const otherwise = try self.operand();
                    const then = try self.operand();
                    _ = try self.pop();
                    return self.branches(then, otherwise, depth);
                },
                .tested_branch => {
                    if (!policy.branches) return error.Unread;
                    const otherwise = try self.operand();
                    const then = try self.operand();
                    const predicate = try self.operand();
                    const before = self.stack;
                    const start = self.height;
                    const beneath = self.low;
                    self.low = start;
                    try self.run(predicate, depth + 1);
                    const reached = self.low;
                    // A test that leaves nothing takes its result from
                    // beneath, which the counts do not describe.
                    if (self.height == reached) return error.Unread;
                    self.stack = before;
                    self.height = start;
                    self.low = beneath;
                    try self.branches(then, otherwise, depth);
                    // A test does not consume what it reads. Counts cannot
                    // describe a value that the quotation reads from beneath
                    // but never consumes.
                    if (reached < self.low) return error.Unread;
                },
                // A measured word leaves its quotation's results and the
                // inputs that the quotation consumed.
                .measured => |placement| {
                    const applied = try self.operand();
                    const before = self.stack;
                    const start = self.height;
                    const beneath = self.low;
                    self.low = start;
                    try self.run(applied, depth + 1);
                    const reached = self.low;
                    // SAFETY: only the first `count` are read.
                    var results: Items = undefined;
                    const count = self.height - reached;
                    @memcpy(results[0..count], self.stack[reached..self.height]);
                    self.height = reached;
                    self.low = @min(beneath, reached);
                    const consumed = before[reached..start];
                    switch (placement) {
                        .above => {
                            try self.pushAll(results[0..count]);
                            try self.pushAll(consumed);
                        },
                        .below => {
                            try self.pushAll(consumed);
                            try self.pushAll(results[0..count]);
                        },
                    }
                },
                .cleave => |count| {
                    if (count > quotations.len) return error.Unread;
                    for (0..count) |index| quotations[count - 1 - index] = try self.operand();
                    return self.cleave(quotations[0..count], depth);
                },
                .spread => |count| {
                    if (count > quotations.len) return error.Unread;
                    for (0..count) |index| quotations[count - 1 - index] = try self.operand();
                    return self.spread(quotations[0..count], depth);
                },
            }
        }

        /// Reads a cleave. Every quotation runs on the same inputs, and their
        /// results follow one another in the quotations' order.
        fn cleave(self: *Self, quotations: []const *Header, depth: usize) (Stop || error{OutOfMemory})!void {
            const before = self.stack;
            const start = self.height;
            const beneath = self.low;
            // SAFETY: only the first `count` are read.
            var results: Items = undefined;
            var count: usize = 0;
            var reached = start;
            for (quotations) |each| {
                self.stack = before;
                self.height = start;
                self.low = start;
                try self.run(each, depth + 1);
                const left = self.height - self.low;
                if (left > results.len - count) return error.Unread;
                @memcpy(results[count..][0..left], self.stack[self.low..self.height]);
                count += left;
                reached = @min(reached, self.low);
            }
            self.stack = before;
            self.height = reached;
            self.low = @min(beneath, reached);
            return self.pushAll(results[0..count]);
        }

        /// Reads a spread. Each quotation runs on its own inputs, and the last
        /// quotation runs on the top of the stack. Their results follow one
        /// another in the quotations' order.
        fn spread(self: *Self, quotations: []const *Header, depth: usize) (Stop || error{OutOfMemory})!void {
            const beneath = self.low;
            // SAFETY: only the entries from `first` on are read.
            var results: Items = undefined;
            var first = results.len;
            var index = quotations.len;
            while (index != 0) {
                index -= 1;
                self.low = self.height;
                try self.run(quotations[index], depth + 1);
                const left = self.height - self.low;
                if (left > first) return error.Unread;
                first -= left;
                @memcpy(results[first..][0..left], self.stack[self.low..self.height]);
                // The previous quotation takes from the values that this
                // quotation left beneath.
                self.height = self.low;
            }
            self.low = @min(beneath, self.low);
            return self.pushAll(results[first..]);
        }
    };
}

/// Returns the counts of a declared effect that states exactly what its
/// word consumes and leaves, or null when the effect is not exact.
pub fn exact(declared: ?env.ValidatedEffect) ?Counts {
    const effect = declared orelse return null;
    if (effect.result_depth != .exact) return null;
    return .{ .consumed = effect.inputs, .produced = effect.outputs };
}

/// Whether a word's declared inputs include a quotation. Such a word runs
/// the quotation where no walk reads it, and that code may publish a
/// definition that the walk depends on. The walk reads only the
/// combinators that have their own rule, and those combinators do not
/// reach this function.
pub fn takesQuotation(effect: env.ValidatedEffect) bool {
    const header = effect.header();
    for (0..effect.inputs) |index| {
        if (list.atUnchecked(.{ .list = header }, index) == .list) return true;
    }
    return false;
}
