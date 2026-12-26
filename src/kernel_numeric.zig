//! Checked arithmetic on scalars and flat leaves, and the pervasive descent
//! through nested lists and dictionaries.
//!
//! A typed operation is selected as an opaque plan (`NumericBinaryPlan`,
//! `NumericUnaryPlan`, or `NumericReducePlan`), which binds the operand
//! classes, the result storage, and the range loop. The `support.Kernel`
//! executor for a plan depends only on the form of its result
//! (`BinaryKernel`, `ReduceKernel`), so it is compiled once per result form,
//! and each plan adds only its loop. A class pair with no result class has no
//! plan and takes the generic path. An operation that does not depend on
//! operand order compiles one loop per unordered pair, and the other order
//! runs that loop with its operands exchanged (`mirrorsOnto`).
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const dict = @import("dict.zig");
const equal = @import("equal.zig");
const env = @import("env.zig");
const machine = @import("machine.zig");
const poll = @import("poll.zig");
const support = @import("kernel_support.zig");
const flat = @import("kernel_flat.zig");

const Value = value.Value;
const Fiber = support.Fiber;
const MachineError = support.MachineError;
pub const BinaryOp = support.BinaryOp;
pub const UnaryOp = support.UnaryOp;

const ScalarError = error{ Type, Overflow, Domain, ShiftCount };
const ScalarBinary = *const fn (Value, Value) ScalarError!Value;
const ScalarUnary = *const fn (Value) ScalarError!Value;
pub fn install(core: *env.BuildingEnv) error{OutOfMemory}!void {
    inline for (comptime std.meta.tags(BinaryOp)) |operation| {
        try core.installBuiltin(comptime binaryDefinition(operation));
    }
    inline for (comptime std.meta.tags(UnaryOp)) |operation| {
        try core.installBuiltin(comptime unaryDefinition(operation));
    }
    try core.installBuiltin(.{ .name = "sum", .primitive = totalPrimitive(.add, 0), .effect = "list -- total", .doc = "Add every element of a numeric list; 0 when the list is empty. A nonempty list's total starts from its first element: a list of rows sums to a row, and a sum of negative zeros is `-0.0`." });
    try core.installBuiltin(.{ .name = "product", .primitive = totalPrimitive(.mul, 1), .effect = "list -- product", .doc = "Multiply every element of a numeric list; 1 when the list is empty. A nonempty list's product starts from its first element, so a list of rows multiplies to a row." });
}

/// Returns the primitive for `sum` or `product`. An empty list returns the
/// empty seed. A nonempty list is reduced from its first element, so that the
/// seed is never combined with a first row, and a -0.0 total does not become
/// 0.0.
fn totalPrimitive(comptime operation: BinaryOp, comptime empty: i64) env.PrimitiveImpl {
    return struct {
        fn run(fiber: *Fiber) MachineError!void {
            try fiber.require(1);
            const input = fiber.stack.items[fiber.stack.items.len - 1];
            if (input != .list) {
                var item = try fiber.popValue();
                defer item.deinit();
                return fiber.typeError("a list");
            }
            if (input.list.length() == 0) {
                fiber.discard(1);
                return fiber.pushOwned(.{ .int = empty });
            }
            return startReduction(fiber, operation, false, input, list.atUnchecked(input, 0), 1, 1);
        }
    }.run;
}

fn binaryDefinition(comptime operation: BinaryOp) env.BuiltinWord {
    return switch (operation) {
        .add => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Evaluate `x` + `y`." },
        .sub => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Evaluate `x` - `y`." },
        .mul => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Evaluate `x` * `y`." },
        .div => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Evaluate `x` / `y`. Any nonzero number / 0 is signed inf; 0 / 0 is `` `domain ``" },
        .int_div => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Evaluate `x` / `y`, with a floored integer result." },
        .atan2 => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "y x -- z", .doc = "Two-argument arctangent." },
        .pow => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Exponentiation." },
        .min => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Evaluate the numeric minimum of `x` and `y`." },
        .max => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Evaluate the numeric maximum of `x` and `y`." },
        .eq => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- bool", .doc = "Pervasively evaluate `x` = `y`." },
        .lt => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- bool", .doc = "Evaluate `x` < `y`." },
        .gt => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- bool", .doc = "Evaluate `x` > `y`." },
        .band => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Bitwise and." },
        .bor => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Bitwise or." },
        .bxor => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Bitwise exclusive or." },
        .bsl => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x count -- y", .doc = "Shift the bit pattern left by `count` places, truncating bits shifted off the top." },
        .bsr => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x count -- y", .doc = "Shift the bit pattern right by `count` places, filling zeros from the top." },
        .wrap_add => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Add integers modulo 2^64 in two's complement, wrapping where `+` raises `` `overflow ``." },
        .wrap_sub => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Subtract integers modulo 2^64 in two's complement, wrapping where `-` raises `` `overflow ``." },
        .wrap_mul => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Multiply integers modulo 2^64 in two's complement, wrapping where `*` raises `` `overflow ``." },
        .mod => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- z", .doc = "Compute the remainder of floored `x` / `y`, taking the sign of `y`." },
        .ne => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- bool", .doc = "Evaluate `x` != `y`." },
        .le => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- bool", .doc = "Evaluate `x` <= `y`." },
        .ge => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- bool", .doc = "Evaluate `x` >= `y`." },
        .and_word => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- bool", .doc = "Evaluate boolean `x` and `y`." },
        .or_word => .{ .name = operation.spelling(), .primitive = bindBinary(operation), .effect = "x y -- bool", .doc = "Evaluate boolean `x` or `y`." },
    };
}

fn bindBinary(comptime operation: BinaryOp) env.PrimitiveImpl {
    return support.headed(operation.spelling(), struct {
        fn run(fiber: *Fiber) MachineError!void {
            // Each operation already has its own specialized copy of the
            // function, so inlining it removes only the extra call.
            return @call(.always_inline, binaryPrimitive, .{ fiber, operation });
        }
    }.run);
}

pub fn binaryPrimitiveFor(comptime operation: BinaryOp) env.PrimitiveImpl {
    return bindBinary(operation);
}

fn unaryDefinition(comptime operation: UnaryOp) env.BuiltinWord {
    return switch (operation) {
        .sqrt => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- y", .doc = "Square root." },
        .floor => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- integer", .doc = "Round down to the nearest integer." },
        .ceil => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- integer", .doc = "Round up to the nearest integer." },
        .round => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- integer", .doc = "Round to the nearest integer." },
        .exp => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- y", .doc = "Evaluate e ^ `x`." },
        .log => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- y", .doc = "Evaluate the natural logarithm of `x`." },
        .sin => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- y", .doc = "Evaluate the sine of `x`." },
        .cos => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- y", .doc = "Evaluate the cosine of `x`." },
        .not_word => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "bool -- bool", .doc = "Invert boolean `x`." },
        .bnot => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- y", .doc = "Bitwise not." },
        .neg => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- y", .doc = "Evaluate -`x`." },
        .abs => .{ .name = operation.spelling(), .primitive = bindUnary(operation), .effect = "x -- y", .doc = "Evaluate the absolute value of `x`." },
    };
}

fn bindUnary(comptime operation: UnaryOp) env.PrimitiveImpl {
    return support.headed(operation.spelling(), struct {
        fn run(fiber: *Fiber) MachineError!void {
            return @call(.always_inline, unaryPrimitive, .{ fiber, operation });
        }
    }.run);
}

pub fn unaryPrimitiveFor(comptime operation: UnaryOp) env.PrimitiveImpl {
    return bindUnary(operation);
}

/// Whether the pervasion cursor treats `item` as a leaf operand. The cursor
/// descends only into lists and dictionaries, so every other value is a
/// leaf.
fn isPervadeScalar(item: Value) bool {
    return item != .list and item != .dict;
}

fn binaryPrimitive(fiber: *Fiber, comptime operation: BinaryOp) MachineError!void {
    var left, var right = try fiber.popPair();
    defer right.deinit();
    defer left.deinit();
    // When both operands are scalars, one scalar operation is the whole
    // operation. `PervadeCursor.startBinary` reaches this same call for its leaf
    // case, so sending the pair through the cursor would cost one cursor and
    // one driver allocation to compute a value that is already available. A
    // scalar at top level has no logical index, and the cursor reports it the
    // same way. The typed kernels need a list leaf, so they never take this
    // pair, and testing the pair first skips their classification.
    if (isPervadeScalar(left.borrow()) and isPervadeScalar(right.borrow())) {
        const result = scalarBinary(operation, left.borrow(), right.borrow()) catch |fault|
            return scalarFailure(fiber, fault, null);
        return fiber.pushIntoFreed(result);
    }
    if (try startTypedBinary(fiber, operation, &left, &right, .indexed)) return;

    const cursor = try PervadeCursor.initBinary(
        fiber.releases,
        fiber.allocator,
        operation,
        left.borrow(),
        right.borrow(),
    );
    try fiber.startDriver(PervadeDriver{
        .left = .init(left.take()),
        .right = .init(right.take()),
        .cursor = .init(cursor),
    });
}

fn unaryPrimitive(fiber: *Fiber, comptime operation: UnaryOp) MachineError!void {
    var operand = try fiber.popValue();
    defer operand.deinit();
    // As with binary operations, a scalar never takes a typed kernel.
    if (isPervadeScalar(operand.borrow())) {
        const result = scalarUnary(operation, operand.borrow()) catch |fault|
            return scalarFailure(fiber, fault, null);
        return fiber.pushIntoFreed(result);
    }
    if (try startTypedUnary(fiber, operation, &operand, .indexed)) return;
    const cursor = try PervadeCursor.initUnary(
        fiber.releases,
        fiber.allocator,
        operation,
        operand.borrow(),
    );
    try fiber.startDriver(PervadeDriver{
        .left = .init(operand.take()),
        .cursor = .init(cursor),
    });
}

const PervadeDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    left: heap.Owned(Value),
    right: ?heap.Owned(Value) = null,
    cursor: heap.Owned(PervadeCursor),

    pub fn advance(fiber: *Fiber, self: *PervadeDriver) MachineError!machine.WorkProgress {
        return switch (try self.cursor.borrowMut().advance(fiber, fiber.workBudget())) {
            .pending => .stepped,
            .complete => |result| .{ .output = result },
        };
    }
};

pub const PervadeProgress = poll.Progress(Value);

pub const PervadeCursor = struct {
    releases: *heap.ReleaseDomain,
    allocator: std.mem.Allocator,
    frames: poll.ChunkStack(Frame),
    last: ?Value = null,
    /// The depth-0 left operand, when the caller transferred its ownership
    /// instead of lending it. Only this value may be considered for buffer
    /// reuse. A descended element with one reference belongs to its containing
    /// list, not to this operation.
    root: ?heap.OwnedValue = null,
    /// The whole operation, held until the first `advance` starts it.
    root_child: ?Child = null,

    /// One pervasion step: an operation over operands that may themselves be
    /// lists or dictionaries. Starting a step either finishes it at once or
    /// leaves exactly one frame on top that will finish it.
    const Child = union(enum) { binary: BinaryNode, unary: UnaryNode };
    const Started = enum { finished, framed };
    /// The units that one list child is charged: what its node frame and its
    /// parent's return visit would cost if every child were pushed and
    /// popped. A child that starts in place keeps that charge, so that
    /// starting in place does not change the turn length. The child's real
    /// cost is measured separately.
    const list_child_units = 2;

    const BinaryNode = struct {
        operation: BinaryOp,
        left: Value,
        right: Value,
        depth: usize,
        logical_index: ?usize,
    };
    const UnaryNode = struct {
        operation: UnaryOp,
        operand: Value,
        depth: usize,
        logical_index: ?usize,
    };
    const ListFrame = struct {
        operation: union(enum) { binary: BinaryOp, unary: UnaryOp },
        left: Value,
        right: ?Value,
        left_scalar: bool,
        right_scalar: bool,
        depth: usize,
        values: heap.OwnedValueBuffer,
        index: usize = 0,
        waiting: bool = false,
        /// Whether every child result so far is a list. A list of lists has no
        /// leaf representation to choose, so the frame builds it as a generic
        /// list without profiling its children.
        all_lists: bool = true,
        /// Whether every child of this binary frame pairs two scalars, which
        /// means that each operand is a scalar or a leaf. Such a child is
        /// exactly one scalar operation, so the frame applies it in place
        /// instead of starting a child node for each element.
        scalar_children: bool = false,
        materializer: ?list.ValueMaterializer = null,

        fn deinit(self: *ListFrame, releases: *heap.ReleaseDomain) void {
            if (self.materializer) |*materializer| materializer.retire(releases);
            self.values.deinit();
        }
    };
    const DictMode = union(enum) {
        unary: UnaryOp,
        left: BinaryOp,
        right: BinaryOp,
        both: BinaryOp,
    };
    const DictFrame = struct {
        mode: DictMode,
        left: Value,
        right: ?Value,
        depth: usize,
        pairs: []dict.Pair,
        values: heap.OwnedValueBuffer,
        phase: enum { left, right, materialize } = .left,
        index: usize = 0,
        candidate: usize = 0,
        pair_count: usize = 0,
        waiting: bool = false,
        /// Whether the keys at `index` and `candidate` matched and their child
        /// has not yet paid its start unit. The frame keeps this flag so that a
        /// comparison that spent the turn's last unit is not repeated when the
        /// frame resumes.
        matched: bool = false,
        match_cursor: ?equal.MatchCursor = null,
        materializer: ?dict.Materializer = null,

        fn deinit(self: *DictFrame, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
            if (self.match_cursor) |*cursor| cursor.deinit();
            if (self.materializer) |*materializer| materializer.retire(releases);
            self.values.deinit();
            allocator.free(self.pairs);
        }
    };
    /// One frame of the pervasion stack. Every pervasion step moves frames by
    /// value, so the union's size is a cost paid per element. A dictionary
    /// frame holds a match cursor and a materializer inline and is several
    /// times larger than the other frames, so it is stored behind a pointer.
    /// Dictionary pervasion already allocates its pairs, and list and typed
    /// frames stay small.
    const Frame = union(enum) {
        list: ListFrame,
        dictionary: *DictFrame,
        typed: support.ErasedDriver,

        fn deinit(self: *Frame, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
            switch (self.*) {
                .list => |*frame| frame.deinit(releases),
                .dictionary => |frame| {
                    frame.deinit(releases, allocator);
                    allocator.destroy(frame);
                },
                .typed => |*typed| typed.retire(releases, allocator),
            }
        }
    };

    /// The result of advancing the top frame. `done` means that the frame left
    /// its result in `last`, and the frame is popped and destroyed.
    /// `progressed` leaves the frame in place, possibly under children that it
    /// pushed. `pending` ends the turn.
    const FrameStep = enum { pending, progressed, done };

    /// Whether the top frame charges its own work, so that the cursor must not
    /// charge a unit for it first. A typed frame charges its work through
    /// `advanceKernel`. A list frame spends one unit per child it starts, and
    /// it lends the budget to its materializer. A dictionary frame that is
    /// materializing or comparing passes its work to that cursor.
    fn delegates(frame: *const Frame) bool {
        return switch (frame.*) {
            .typed, .list => true,
            .dictionary => |dict_frame| dict_frame.phase == .materialize or
                dict_frame.match_cursor != null or dict_frame.matched,
        };
    }

    pub fn initBinary(
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
        operation: BinaryOp,
        left: Value,
        right: Value,
    ) error{OutOfMemory}!PervadeCursor {
        var cursor = initIdle(releases, allocator);
        cursor.rearmBinary(operation, left, right);
        return cursor;
    }

    /// Returns a cursor with no operation yet. A caller that pervades many
    /// independent operands prepares one cursor in place for each operand,
    /// instead of building and moving a new cursor for each operand, because a
    /// cursor's frame stack holds its first frame inline.
    pub fn initIdle(releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) PervadeCursor {
        return .{
            .releases = releases,
            .allocator = allocator,
            .frames = poll.ChunkStack(Frame).init(allocator),
        };
    }

    /// Starts an operation on a cursor that is idle or whose last operation
    /// completed. The operands are borrowed, as for `initBinary`.
    pub fn rearmBinary(self: *PervadeCursor, operation: BinaryOp, left: Value, right: Value) void {
        self.assertIdle();
        self.root_child = .{ .binary = .{
            .operation = operation,
            .left = left,
            .right = right,
            .depth = 0,
            .logical_index = null,
        } };
    }

    pub fn rearmUnary(self: *PervadeCursor, operation: UnaryOp, operand: Value) void {
        self.assertIdle();
        self.root_child = .{ .unary = .{
            .operation = operation,
            .operand = operand,
            .depth = 0,
            .logical_index = null,
        } };
    }

    fn assertIdle(self: *const PervadeCursor) void {
        std.debug.assert(self.frames.isEmpty() and self.last == null and self.root == null and self.root_child == null);
    }

    /// Returns a cursor like `initBinary`, but consumes `left`: the cursor
    /// owns it on success and on failure. When `left` is a typed root leaf
    /// that a kernel accepts, the step may claim its buffer for the output.
    /// Otherwise the cursor releases `left` in `deinit`.
    pub fn initBinaryOwningLeft(
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
        operation: BinaryOp,
        left: heap.OwnedValue,
        right: Value,
    ) error{OutOfMemory}!PervadeCursor {
        var owned = left;
        errdefer owned.deinit();
        var cursor = try initBinary(releases, allocator, operation, owned.borrow(), right);
        cursor.root = owned;
        return cursor;
    }

    pub fn initUnary(
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
        operation: UnaryOp,
        operand: Value,
    ) error{OutOfMemory}!PervadeCursor {
        var cursor = initIdle(releases, allocator);
        cursor.rearmUnary(operation, operand);
        return cursor;
    }

    pub fn deinit(self: *PervadeCursor) void {
        if (self.root) |*root| root.deinit();
        if (self.last) |last| self.releases.releaseValue(last);
        while (self.frames.pop()) |frame_value| {
            var frame = frame_value;
            frame.deinit(self.releases, self.allocator);
        }
        self.frames.deinit();
        self.* = undefined;
    }

    pub fn advance(
        self: *PervadeCursor,
        fiber: *Fiber,
        work: *poll.WorkBudget,
    ) MachineError!PervadeProgress {
        while (true) {
            // The top frame is advanced in place. The stack never moves an
            // entry, so the frame stays where it is while children are pushed
            // above it. The frame is popped only once it is finished. Until
            // then the stack owns it, and an error leaves it for `deinit` like
            // every other frame.
            const top = self.frames.topPtr() orelse {
                if (self.root_child) |child| {
                    if (!work.spend()) return .pending;
                    self.root_child = null;
                    _ = try self.start(fiber, child);
                    continue;
                }
                const result = self.last.?;
                self.last = null;
                return .{ .complete = result };
            };
            // A frame that passes work to a nested cursor is charged by that
            // cursor. Charging the frame first would starve the nested cursor,
            // which would then receive only one unit at a time.
            if (!delegates(top) and !work.spend()) return .pending;
            const step: FrameStep = switch (top.*) {
                .list => |*list_frame| try self.advanceList(fiber, list_frame, work),
                .dictionary => |dict_frame| try self.advanceDict(fiber, dict_frame, work),
                .typed => |*typed| typed: {
                    self.last = try typed.advance(fiber) orelse break :typed .pending;
                    // A completed kernel has already destroyed its driver and
                    // returned its output, so nothing is left to retire.
                    _ = self.frames.pop();
                    break :typed .progressed;
                },
            };
            switch (step) {
                .pending => return .pending,
                .progressed => {},
                .done => {
                    var finished = self.frames.pop().?;
                    finished.deinit(self.releases, self.allocator);
                },
            }
        }
        return .pending;
    }

    fn start(self: *PervadeCursor, fiber: *Fiber, child: Child) MachineError!Started {
        return switch (child) {
            .binary => |node| self.startBinary(fiber, node),
            .unary => |node| self.startUnary(fiber, node),
        };
    }

    /// Records the outcome of a typed leaf kernel, which runs as soon as it is
    /// built. Only a kernel that suspends becomes a frame. A kernel that
    /// finishes leaves its value in `last`, with no frame.
    fn runTyped(self: *PervadeCursor, outcome: support.NestedOutcome) error{OutOfMemory}!Started {
        switch (outcome) {
            .value => |result| {
                self.last = result;
                return .finished;
            },
            .frame => |driver| {
                var typed = driver;
                errdefer typed.retire(self.releases, self.allocator);
                try self.frames.reserve(1);
                self.frames.pushReserved(.{ .typed = typed });
                return .framed;
            },
        }
    }

    fn startBinary(self: *PervadeCursor, fiber: *Fiber, node: BinaryNode) MachineError!Started {
        if (node.depth >= support.max_depth and
            (node.left == .list or node.left == .dict or node.right == .list or node.right == .dict))
            return fiber.fail(.domain, "pervasion nesting exceeds 256 levels");
        if (node.left == .dict or node.right == .dict) {
            try self.pushDictBinary(node);
            return .framed;
        }
        if (node.left == .list or node.right == .list) {
            if (try startNestedBinary(
                fiber,
                node.operation,
                node.left,
                node.right,
                self.rootCandidate(node),
                .indexed,
            )) |typed| return self.runTyped(typed);
            const left_count: usize = if (node.left == .list) @intCast(node.left.list.length()) else 0;
            const right_count: usize = if (node.right == .list) @intCast(node.right.list.length()) else 0;
            if (node.left == .list and node.right == .list and left_count != right_count)
                return fiber.conformError(left_count, right_count);
            const count = if (node.left == .list) left_count else right_count;
            var values = try heap.OwnedValueBuffer.init(self.releases, count);
            errdefer values.deinit();
            try self.frames.reserve(1);
            self.frames.pushReserved(.{ .list = .{
                .operation = .{ .binary = node.operation },
                .left = node.left,
                .right = node.right,
                .left_scalar = node.left != .list,
                .right_scalar = node.right != .list,
                .depth = node.depth,
                .values = values.take(),
                .scalar_children = holdsScalars(node.left) and holdsScalars(node.right),
            } });
            return .framed;
        }
        self.last = selectScalar(node.operation)(node.left, node.right) catch |fault|
            return scalarFailure(fiber, fault, node.logical_index);
        return .finished;
    }

    /// Returns the owned root operand when `node` is the initial node and the
    /// root's buffer may be reused, and null otherwise. Descended nodes are
    /// always deeper than zero, so only the initial node can be the owned
    /// root.
    fn rootCandidate(self: *PervadeCursor, node: BinaryNode) ?*heap.OwnedValue {
        if (node.depth != 0) return null;
        const root = if (self.root) |*owned| owned else return null;
        // A scalar root combined with a list has no buffer to reuse.
        if (root.item == null or node.left != .list) return null;
        std.debug.assert(root.borrow() == .list and node.left.list == root.borrow().list);
        return root;
    }

    fn startUnary(self: *PervadeCursor, fiber: *Fiber, node: UnaryNode) MachineError!Started {
        if (node.depth >= support.max_depth and (node.operand == .list or node.operand == .dict))
            return fiber.fail(.domain, "pervasion nesting exceeds 256 levels");
        if (node.operand == .dict) {
            const count: usize = @intCast(node.operand.dict.length());
            const pairs = try self.allocator.alloc(dict.Pair, count);
            errdefer self.allocator.free(pairs);
            var values = try heap.OwnedValueBuffer.init(self.releases, count);
            errdefer values.deinit();
            const frame = try self.allocator.create(DictFrame);
            errdefer self.allocator.destroy(frame);
            try self.frames.reserve(1);
            frame.* = .{
                .mode = .{ .unary = node.operation },
                .left = node.operand,
                .right = null,
                .depth = node.depth,
                .pairs = pairs,
                .values = values.take(),
            };
            self.frames.pushReserved(.{ .dictionary = frame });
            return .framed;
        }
        if (node.operand == .list) {
            if (try startNestedUnary(fiber, node.operation, node.operand, .indexed)) |typed|
                return self.runTyped(typed);
            const count: usize = @intCast(node.operand.list.length());
            var values = try heap.OwnedValueBuffer.init(self.releases, count);
            errdefer values.deinit();
            try self.frames.reserve(1);
            self.frames.pushReserved(.{ .list = .{
                .operation = .{ .unary = node.operation },
                .left = node.operand,
                .right = null,
                .left_scalar = false,
                .right_scalar = false,
                .depth = node.depth,
                .values = values.take(),
            } });
            return .framed;
        }
        self.last = selectUnary(node.operation)(node.operand) catch |fault|
            return scalarFailure(fiber, fault, node.logical_index);
        return .finished;
    }

    fn advanceList(
        self: *PervadeCursor,
        fiber: *Fiber,
        frame: *ListFrame,
        work: *poll.WorkBudget,
    ) MachineError!FrameStep {
        if (frame.waiting) {
            frame.waiting = false;
            self.acceptListChild(frame);
        }
        // Children start in place. A child that finishes is appended without
        // touching the stack. A child that leaves a frame is waited on.
        while (frame.index != frame.values.capacity()) {
            if (work.take(list_child_units) == 0) return .pending;
            const index = frame.index;
            if (frame.scalar_children) {
                // This is exactly the scalar path that `startBinary` takes for
                // this child.
                const left = if (frame.left_scalar) frame.left else list.atUnchecked(frame.left, index);
                const right = if (frame.right_scalar) frame.right.? else list.atUnchecked(frame.right.?, index);
                const result = selectScalar(frame.operation.binary)(left, right) catch |fault|
                    return scalarFailure(fiber, fault, index);
                frame.all_lists = false;
                frame.values.appendOwned(result);
                frame.index += 1;
                continue;
            }
            const child: Child = switch (frame.operation) {
                .binary => |operation| .{ .binary = .{
                    .operation = operation,
                    .left = if (frame.left_scalar) frame.left else list.atUnchecked(frame.left, index),
                    .right = if (frame.right_scalar) frame.right.? else list.atUnchecked(frame.right.?, index),
                    .depth = frame.depth + 1,
                    .logical_index = index,
                } },
                .unary => |operation| .{ .unary = .{
                    .operation = operation,
                    .operand = list.atUnchecked(frame.left, index),
                    .depth = frame.depth + 1,
                    .logical_index = index,
                } },
            };
            const started = switch (child) {
                .binary => |node| try self.startNumericRow(fiber, node),
                .unary => null,
            } orelse try self.start(fiber, child);
            switch (started) {
                .finished => self.acceptListChild(frame),
                .framed => {
                    frame.waiting = true;
                    return .progressed;
                },
            }
        }
        if (frame.all_lists and frame.values.capacity() != 0) {
            self.last = frame.values.takeList();
            return .done;
        }
        if (frame.materializer == null)
            frame.materializer = .init(self.allocator, frame.values.values());
        switch (try frame.materializer.?.advance(work)) {
            .pending => return .pending,
            .complete => |result| {
                self.last = result;
                return .done;
            },
        }
    }

    /// Runs the kernel of a list child whose operands are a numeric leaf and
    /// either a numeric leaf or a numeric scalar, without creating a child node
    /// or frame. This is exactly the kernel that `startBinary` would run for
    /// the child, with the same conformance check and fault report. A kernel
    /// that the turn cannot finish becomes the typed frame that `runTyped`
    /// would push. Returns null for every other child, which the caller then
    /// starts through `start`.
    fn startNumericRow(self: *PervadeCursor, fiber: *Fiber, node: BinaryNode) MachineError!?Started {
        // The depth guard, which `startBinary` applies, counts a leaf as a
        // list, so a child at the maximum depth goes through `startBinary`.
        if (node.depth >= support.max_depth) return null;
        const left_leaf = leafNumber(node.left);
        const right_leaf = leafNumber(node.right);
        const shape: Shape = if (left_leaf != null and right_leaf != null)
            .leaf_leaf
        else if (left_leaf != null and scalarNumber(node.right) != null)
            .leaf_scalar
        else if (right_leaf != null and scalarNumber(node.left) != null)
            .scalar_leaf
        else
            return null;
        const length = try conformingLength(fiber, shape, node.left, node.right);
        if (length == 0) return null;
        const plan = NumericBinaryPlan.select(
            node.operation,
            left_leaf orelse scalarNumber(node.left).?,
            right_leaf orelse scalarNumber(node.right).?,
            shape,
        ) orelse return null;
        const data: *const NumericBinaryPlan.Data = @ptrCast(@alignCast(plan));
        return try self.runTyped(try data.startNested(fiber, .{ node.left, node.right }, null, .indexed, length));
    }

    fn acceptListChild(self: *PervadeCursor, frame: *ListFrame) void {
        if (self.last.? != .list) frame.all_lists = false;
        frame.values.appendOwned(self.last.?);
        self.last = null;
        frame.index += 1;
    }

    fn pushDictBinary(self: *PervadeCursor, node: BinaryNode) error{OutOfMemory}!void {
        const both = node.left == .dict and node.right == .dict;
        const dictionary = if (node.left == .dict) node.left else node.right;
        const capacity: usize = if (both)
            @as(usize, @intCast(node.left.dict.length())) + @as(usize, @intCast(node.right.dict.length()))
        else
            @intCast(dictionary.dict.length());
        const pairs = try self.allocator.alloc(dict.Pair, capacity);
        errdefer self.allocator.free(pairs);
        var values = try heap.OwnedValueBuffer.init(self.releases, capacity);
        errdefer values.deinit();
        const frame = try self.allocator.create(DictFrame);
        errdefer self.allocator.destroy(frame);
        try self.frames.reserve(1);
        frame.* = .{
            .mode = if (both)
                .{ .both = node.operation }
            else if (node.left == .dict)
                .{ .left = node.operation }
            else
                .{ .right = node.operation },
            .left = node.left,
            .right = node.right,
            .depth = node.depth,
            .pairs = pairs,
            .values = values.take(),
        };
        self.frames.pushReserved(.{ .dictionary = frame });
    }

    fn advanceDict(
        self: *PervadeCursor,
        fiber: *Fiber,
        frame: *DictFrame,
        work: *poll.WorkBudget,
    ) MachineError!FrameStep {
        if (frame.waiting) {
            frame.waiting = false;
            self.acceptDictChild(frame);
        }
        if (frame.phase == .materialize) {
            if (frame.materializer == null) frame.materializer = try .init(
                self.allocator,
                frame.pairs[0..frame.pair_count],
                false,
            );
            switch (try frame.materializer.?.advance(work)) {
                .pending => return .pending,
                .duplicate_key => unreachable,
                .complete => |result| {
                    frame.materializer.?.deinit();
                    frame.materializer = null;
                    self.last = result;
                    return .done;
                },
            }
        }
        switch (frame.mode) {
            .unary, .left, .right => {
                const dictionary = switch (frame.mode) {
                    .unary, .left => frame.left,
                    .right => frame.right.?,
                    .both => unreachable,
                };
                const count: usize = @intCast(dictionary.dict.length());
                if (frame.index == count) {
                    frame.phase = .materialize;
                    return .progressed;
                }
                const index = frame.index;
                frame.pairs[frame.pair_count][0] = dict.keyAt(dictionary.dict, index);
                const child: Child = switch (frame.mode) {
                    .unary => |operation| .{ .unary = .{
                        .operation = operation,
                        .operand = dict.valueAt(dictionary.dict, index),
                        .depth = frame.depth + 1,
                        .logical_index = index,
                    } },
                    .left => |operation| .{ .binary = .{
                        .operation = operation,
                        .left = dict.valueAt(dictionary.dict, index),
                        .right = frame.right.?,
                        .depth = frame.depth + 1,
                        .logical_index = index,
                    } },
                    .right => |operation| .{ .binary = .{
                        .operation = operation,
                        .left = frame.left,
                        .right = dict.valueAt(dictionary.dict, index),
                        .depth = frame.depth + 1,
                        .logical_index = index,
                    } },
                    .both => unreachable,
                };
                return self.startDictChild(fiber, frame, child, work);
            },
            .both => |operation| {
                const left_count: usize = @intCast(frame.left.dict.length());
                const right_count: usize = @intCast(frame.right.?.dict.length());
                const source = if (frame.phase == .left) frame.left else frame.right.?;
                const source_count = if (frame.phase == .left) left_count else right_count;
                const other = if (frame.phase == .left) frame.right.? else frame.left;
                const other_count = if (frame.phase == .left) right_count else left_count;
                if (frame.index == source_count) {
                    if (frame.phase == .left) {
                        frame.phase = .right;
                        frame.index = 0;
                        frame.candidate = 0;
                    } else frame.phase = .materialize;
                    return .progressed;
                }
                if (frame.candidate == other_count) {
                    const key = dict.keyAt(source.dict, frame.index);
                    const item = dict.valueAt(source.dict, frame.index);
                    frame.values.appendBorrowed(item);
                    frame.pairs[frame.pair_count] = .{ key, item };
                    frame.pair_count += 1;
                    frame.index += 1;
                    frame.candidate = 0;
                    return .progressed;
                }
                if (!frame.matched) {
                    if (frame.match_cursor == null) frame.match_cursor = try .init(
                        self.allocator,
                        dict.keyAt(source.dict, frame.index),
                        dict.keyAt(other.dict, frame.candidate),
                    );
                    switch (try frame.match_cursor.?.advance(work)) {
                        .pending => return .pending,
                        .complete => |matches| {
                            frame.match_cursor.?.deinit();
                            frame.match_cursor = null;
                            if (!matches) {
                                frame.candidate += 1;
                                return .progressed;
                            }
                            if (frame.phase == .right) {
                                frame.index += 1;
                                frame.candidate = 0;
                                return .progressed;
                            }
                            frame.matched = true;
                        },
                    }
                }
                const index = frame.index;
                const candidate = frame.candidate;
                frame.pairs[frame.pair_count][0] = dict.keyAt(frame.left.dict, index);
                return self.startDictChild(fiber, frame, .{ .binary = .{
                    .operation = operation,
                    .left = dict.valueAt(frame.left.dict, index),
                    .right = dict.valueAt(frame.right.?.dict, candidate),
                    .depth = frame.depth + 1,
                    .logical_index = index,
                } }, work);
            },
        }
    }

    /// Starts one child of a dictionary frame. The frame pays one unit for each
    /// child it starts, in place of the unit that a separate node frame for the
    /// child would cost.
    fn startDictChild(self: *PervadeCursor, fiber: *Fiber, frame: *DictFrame, child: Child, work: *poll.WorkBudget) MachineError!FrameStep {
        if (!work.spend()) return .pending;
        frame.matched = false;
        switch (try self.start(fiber, child)) {
            .finished => self.acceptDictChild(frame),
            .framed => frame.waiting = true,
        }
        return .progressed;
    }

    /// Records the value of the child whose key is staged at `pair_count`.
    fn acceptDictChild(self: *PervadeCursor, frame: *DictFrame) void {
        frame.values.appendOwned(self.last.?);
        frame.pairs[frame.pair_count][1] = self.last.?;
        self.last = null;
        frame.pair_count += 1;
        frame.index += 1;
        frame.candidate = 0;
    }
};

/// Whether every element of `item`, taken as a pervasion operand, is a scalar.
/// This holds when `item` is itself a scalar or a leaf. A dictionary never
/// reaches a list frame, so this function does not handle one.
fn holdsScalars(item: Value) bool {
    return item != .list or item.list.kind() != .generic_spine;
}

fn selectScalar(operation: BinaryOp) ScalarBinary {
    return switch (operation) {
        inline else => |comptime_operation| struct {
            fn run(left: Value, right: Value) ScalarError!Value {
                return scalarBinary(comptime_operation, left, right);
            }
        }.run,
    };
}

fn selectUnary(operation: UnaryOp) ScalarUnary {
    return switch (operation) {
        inline else => |comptime_operation| struct {
            fn run(operand: Value) ScalarError!Value {
                return scalarUnary(comptime_operation, operand);
            }
        }.run,
    };
}

/// Returns the element count to which a binary shape conforms, or raises the
/// conformance failure that the shape reports. `leaf_only` is a unary shape
/// and never reaches this function.
fn conformingLength(
    fiber: *Fiber,
    shape: Shape,
    left_item: Value,
    right_item: Value,
) MachineError!usize {
    return switch (shape) {
        .leaf_leaf => blk: {
            const left_count: usize = @intCast(left_item.list.length());
            const right_count: usize = @intCast(right_item.list.length());
            if (left_count != right_count) return fiber.conformError(left_count, right_count);
            break :blk left_count;
        },
        .leaf_scalar => @intCast(left_item.list.length()),
        .scalar_leaf => @intCast(right_item.list.length()),
        .leaf_only => unreachable,
    };
}

const ScalarDiagnostic = struct {
    kind: machine.ErrorKind,
    message: []const u8,
};

/// Maps a scalar kernel fault to the diagnostic that reports it. This is the
/// only such mapping. The three reporting paths, which are the fiber, an
/// indexed kernel context, and a sequential fold, differ in where they send
/// the diagnostic, never in what it says.
fn scalarDiagnostic(fault: ScalarError) ScalarDiagnostic {
    return switch (fault) {
        error.Type => .{ .kind = .type, .message = "kernel received incompatible scalar operands" },
        error.Overflow => .{ .kind = .overflow, .message = "kernel arithmetic overflow" },
        error.Domain => .{ .kind = .domain, .message = "kernel arithmetic is outside its domain" },
        error.ShiftCount => .{ .kind = .domain, .message = "a shift count must be from 0 to 63" },
    };
}

fn scalarFailure(fiber: *Fiber, fault: ScalarError, index: ?usize) MachineError {
    const diagnostic = scalarDiagnostic(fault);
    if (index) |logical_index|
        return fiber.failAtIndex(diagnostic.kind, diagnostic.message, logical_index);
    return fiber.fail(diagnostic.kind, diagnostic.message);
}

/// Returns a char as its codepoint, because the scalar operations treat chars
/// as integers.
fn ordinal(item: Value) Value {
    return switch (item) {
        .char => |codepoint| .{ .int = codepoint },
        else => item,
    };
}

fn scalarBinary(comptime operation: BinaryOp, left_item: Value, right_item: Value) ScalarError!Value {
    const left = ordinal(left_item);
    const right = ordinal(right_item);
    return switch (operation) {
        .add => add(left, right),
        .sub => sub(left, right),
        .mul => numericBinary(left, right, operation),
        .div => divide(left, right),
        .int_div => integerDivision(left, right, false),
        .mod => integerDivision(left, right, true),
        .pow => power(left, right),
        .atan2 => atan2(left, right),
        .min, .max => minMax(left, right, operation == .min),
        .eq, .ne, .lt, .gt, .le, .ge => comparison(left, right, operation),
        .and_word, .or_word => booleanBinary(left, right, operation == .and_word),
        .band, .bor, .bxor => bitwiseBinary(left, right, operation),
        .bsl, .bsr => bitwiseShift(left, right, operation == .bsl),
        .wrap_add, .wrap_sub, .wrap_mul => wrappingBinary(left, right, operation),
    };
}

fn scalarUnary(comptime operation: UnaryOp, operand_item: Value) ScalarError!Value {
    const operand = ordinal(operand_item);
    return switch (operation) {
        .not_word => .{ .int = @intFromBool(!(try boolean(operand))) },
        .neg => switch (operand) {
            .int => |integer| .{ .int = std.math.sub(i64, 0, integer) catch return error.Overflow },
            .float => |number| .{ .float = -number },
            .char, .symbol, .list, .dict, .task, .port, .address => error.Type,
        },
        .abs => switch (operand) {
            .int => |integer| if (integer == std.math.minInt(i64))
                error.Overflow
            else
                .{ .int = if (integer < 0) -integer else integer },
            .float => |number| .{ .float = @abs(number) },
            .char, .symbol, .list, .dict, .task, .port, .address => error.Type,
        },
        .sqrt => switch (operand) {
            .int => |integer| if (integer < 0)
                error.Domain
            else
                .{ .float = @sqrt(@as(f64, @floatFromInt(integer))) },
            .float => |number| if (number < 0.0)
                error.Domain
            else
                .{ .float = @sqrt(number) },
            .char, .symbol, .list, .dict, .task, .port, .address => error.Type,
        },
        .floor, .ceil, .round => switch (operand) {
            .int => operand,
            .float => |number| floatToInt(switch (operation) {
                .floor => @floor(number),
                .ceil => @ceil(number),
                .round => @round(number),
                else => unreachable,
            }),
            .char, .symbol, .list, .dict, .task, .port, .address => error.Type,
        },
        .exp, .log, .sin, .cos => transcendental(operation, operand),
        .bnot => switch (operand) {
            .int => |integer| .{ .int = ~integer },
            .char, .float, .symbol, .list, .dict, .task, .port, .address => error.Type,
        },
    };
}

/// Computes a bitwise and, or, or exclusive or. The bitwise words operate on
/// the i64 two's-complement bit *pattern* and cannot overflow, which is why
/// they have no overflow case while every arithmetic word has one. Like
/// `integerDivision`, they accept only integers.
fn bitwiseBinary(left: Value, right: Value, operation: BinaryOp) ScalarError!Value {
    if (left != .int or right != .int) return error.Type;
    return .{ .int = switch (operation) {
        .band => left.int & right.int,
        .bor => left.int | right.int,
        .bxor => left.int ^ right.int,
        else => unreachable,
    } };
}

/// Computes wrapping addition, subtraction, or multiplication, which is
/// two's-complement i64 arithmetic modulo 2^64. Wrapping arithmetic cannot
/// overflow, so it has no overflow case. Like the bitwise words, it accepts
/// only integers, while the checked words also accept floats and chars.
fn wrappingBinary(left: Value, right: Value, operation: BinaryOp) ScalarError!Value {
    if (left != .int or right != .int) return error.Type;
    return .{ .int = switch (operation) {
        .wrap_add => left.int +% right.int,
        .wrap_sub => left.int -% right.int,
        .wrap_mul => left.int *% right.int,
        else => unreachable,
    } };
}

/// Shifts an integer's bit pattern. A shift moves bits rather than scaling a
/// magnitude: `bsl` discards the bits shifted off the top instead of raising
/// overflow, and `bsr` fills zeros from the top. A count outside 0..63 has no
/// meaning as a bit movement, so it raises `'domain`.
fn bitwiseShift(left: Value, right: Value, shift_left: bool) ScalarError!Value {
    if (left != .int or right != .int) return error.Type;
    if (right.int < 0 or right.int > 63) return error.ShiftCount;
    const amount: u6 = @intCast(right.int);
    const pattern: u64 = @bitCast(left.int);
    return .{ .int = @bitCast(if (shift_left)
        pattern << amount
    else
        pattern >> amount) };
}

/// Adds two scalars. The function is `inline` so that, when a typed reduction
/// inlines `scalarBinary`, the compiler folds the char tests below together
/// with the tag dispatch. Otherwise LLVM keeps these functions out of line,
/// and the call stays inside the element loop.
inline fn add(left: Value, right: Value) ScalarError!Value {
    return numericBinary(left, right, .add);
}

/// Subtracts two scalars. The function is `inline` for the same reason as
/// `add`.
inline fn sub(left: Value, right: Value) ScalarError!Value {
    return numericBinary(left, right, .sub);
}

fn numericBinary(left: Value, right: Value, operation: BinaryOp) ScalarError!Value {
    if (!left.isNumber() or !right.isNumber()) return error.Type;
    if (left == .int and right == .int) {
        return .{ .int = switch (operation) {
            .add => std.math.add(i64, left.int, right.int) catch return error.Overflow,
            .sub => std.math.sub(i64, left.int, right.int) catch return error.Overflow,
            .mul => std.math.mul(i64, left.int, right.int) catch return error.Overflow,
            else => unreachable,
        } };
    }
    const a = asFloat(left);
    const b = asFloat(right);
    const result = switch (operation) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        else => unreachable,
    };
    return checkedFloat(result);
}

/// Divides two numbers as floats under IEEE rules. A nonzero numerator over
/// zero gives an infinity whose sign comes from both operands. `0 0 /` gives
/// NaN, so it raises `'domain`.
fn divide(left: Value, right: Value) ScalarError!Value {
    if (!left.isNumber() or !right.isNumber()) return error.Type;
    return checkedFloat(asFloat(left) / asFloat(right));
}

fn integerDivision(left: Value, right: Value, remainder: bool) ScalarError!Value {
    if (left != .int or right != .int) return error.Type;
    if (right.int == 0) return error.Domain;
    if (left.int == std.math.minInt(i64) and right.int == -1) return error.Overflow;
    return .{ .int = if (remainder)
        @mod(left.int, right.int)
    else
        @divFloor(left.int, right.int) };
}

fn power(left: Value, right: Value) ScalarError!Value {
    if (!left.isNumber() or !right.isNumber()) return error.Type;
    const a = asFloat(left);
    const b = asFloat(right);
    return checkedFloat(std.math.pow(f64, a, b));
}

fn atan2(left: Value, right: Value) ScalarError!Value {
    if (!left.isNumber() or !right.isNumber()) return error.Type;
    return .{ .float = std.math.atan2(asFloat(left), asFloat(right)) };
}

fn transcendental(operation: UnaryOp, operand: Value) ScalarError!Value {
    if (!operand.isNumber()) return error.Type;
    const number = asFloat(operand);
    const result = switch (operation) {
        .exp => @exp(number),
        .log => @log(number),
        .sin => @sin(number),
        .cos => @cos(number),
        .neg, .abs, .sqrt, .floor, .ceil, .round, .not_word, .bnot => unreachable,
    };
    return checkedFloat(result);
}

fn minMax(left: Value, right: Value, choose_min: bool) ScalarError!Value {
    const ordering = equal.compareScalars(left, right) catch return error.Type;
    const choose_left = if (choose_min) ordering != .gt else ordering != .lt;
    return if (choose_left) left else right;
}

fn comparison(left: Value, right: Value, operation: BinaryOp) ScalarError!Value {
    // Equality is total. Two symbols are equal when they denote the same
    // symbol, whatever occurrence metadata either one holds, and a symbol
    // equals no number. Only the ordering words reject a symbol.
    if (left == .symbol or right == .symbol) {
        const same = left == .symbol and right == .symbol and left.symbol.name == right.symbol.name;
        return switch (operation) {
            .eq => .{ .int = @intFromBool(same) },
            .ne => .{ .int = @intFromBool(!same) },
            else => error.Type,
        };
    }
    const ordering = equal.compareScalars(left, right) catch return error.Type;
    const result = switch (operation) {
        .eq => ordering == .eq,
        .ne => ordering != .eq,
        .lt => ordering == .lt,
        .gt => ordering == .gt,
        .le => ordering != .gt,
        .ge => ordering != .lt,
        else => unreachable,
    };
    return .{ .int = @intFromBool(result) };
}

fn booleanBinary(left: Value, right: Value, conjunction: bool) ScalarError!Value {
    const a = try boolean(left);
    const b = try boolean(right);
    return .{ .int = @intFromBool(if (conjunction) a and b else a or b) };
}

fn boolean(operand: Value) ScalarError!bool {
    if (operand != .int or (operand.int != 0 and operand.int != 1)) return error.Type;
    return operand.int == 1;
}

/// Returns `result` as a float value, or `error.Domain` when it is NaN. Floats
/// follow IEEE 754, so overflow, poles, and division by zero give an infinity.
/// Only a NaN result raises `'domain`, because ECL has no NaN value. No
/// operand is ever NaN, because every boundary that creates floats from
/// external bits rejects NaN. An operation that cannot produce NaN from
/// ordinary floats (negation, magnitude, `atan2`, and the square root of a
/// nonnegative number) therefore skips this check.
fn checkedFloat(result: f64) ScalarError!Value {
    if (std.math.isNan(result)) return error.Domain;
    return .{ .float = result };
}

fn floatToInt(number: f64) ScalarError!Value {
    const lower: f64 = -9_223_372_036_854_775_808.0;
    const upper: f64 = 9_223_372_036_854_775_808.0;
    if (!std.math.isFinite(number) or number < lower or number >= upper) return error.Overflow;
    return .{ .int = @intFromFloat(number) };
}

fn asFloat(operand: Value) f64 {
    return switch (operand) {
        .int => |integer| @floatFromInt(integer),
        .float => |number| number,
        .char, .symbol, .list, .dict, .task, .port, .address => unreachable,
    };
}

// ===========================================================================
// Typed flat-leaf execution
//
// One path serves every numeric pervasion whose operands are flat numeric
// leaves or numeric scalars and whose result width is known before the first
// element. The path dispatches once, reads the unboxed slices, stages a bounded
// block, and stores that block directly into the typed output buffer. No
// element is boxed, no frame is pushed per element, and nothing is profiled
// afterwards to recover a representation that the dispatch already knew.
//
// Bodies classified as scalar call `scalarBinary` or `scalarUnary` with operand
// tags known at compile time. The fixed set of explicit vector operations has
// direct lane formulas, but a checked block still replays through the scalar
// functions, which define the correct result, to report the first failing
// index, kind, and message.

/// The element classes that a typed loop handles. `byte` and the three char
/// widths are storage classes of one integral class, and a loop widens their
/// lanes to integers. No operation produces a char class: a 0/1 result is a
/// byte, and an arithmetic result is an integer or a real. Chars enter as
/// their codepoints and leave as integers, and the word `char` converts them
/// back. The declaration order is the index order of the plan tables.
const Number = enum {
    byte,
    char1,
    char2,
    char4,
    integer,
    real,

    fn Element(comptime self: Number) type {
        return switch (self) {
            .byte, .char1 => u8,
            .char2 => u16,
            .char4 => u32,
            .integer => i64,
            .real => f64,
        };
    }

    fn kind(comptime self: Number) value.HeapKind {
        return switch (self) {
            .byte => .leaf_u8,
            .char1 => .leaf_char1,
            .char2 => .leaf_char2,
            .char4 => .leaf_char4,
            .integer => .leaf_i64,
            .real => .leaf_f64,
        };
    }

    /// Whether a scalar operand can have this class. A storage width has no
    /// scalar form.
    fn scalar(self: Number) bool {
        return self == .integer or self == .real;
    }

    fn boxed(comptime self: Number, element: self.Element()) Value {
        return switch (self) {
            .byte, .char1, .char2, .char4, .integer => .{ .int = element },
            .real => .{ .float = element },
        };
    }

    /// Returns a result value as this class's element, or a scalar operand as
    /// its element. A char scalar is read as its codepoint.
    fn unboxed(comptime self: Number, item: Value) self.Element() {
        return switch (self) {
            .byte => @intCast(item.int),
            .char1, .char2, .char4 => unreachable,
            .integer => switch (item) {
                .int => |number| number,
                .char => |codepoint| codepoint,
                else => unreachable,
            },
            .real => item.float,
        };
    }
};

const number_classes = [_]Number{ .byte, .char1, .char2, .char4, .integer, .real };

fn scalarNumber(item: Value) ?Number {
    return switch (item) {
        .int, .char => .integer,
        .float => .real,
        .symbol, .list, .dict, .task, .port, .address => null,
    };
}

fn leafNumber(item: Value) ?Number {
    if (item != .list) return null;
    return switch (item.list.kind()) {
        .leaf_u8 => .byte,
        .leaf_char1 => .char1,
        .leaf_char2 => .char2,
        .leaf_char4 => .char4,
        .leaf_i64 => .integer,
        .leaf_f64 => .real,
        else => null,
    };
}

/// Returns the result class of one binary operation on two numeric classes,
/// or null when no typed loop exists for the pair.
///
/// `min` and `max` return one of their operands rather than a computed value,
/// so a mixed pair yields integers and floats element by element. That result
/// is truly heterogeneous, and it is the one numeric shape that stays on the
/// profiling path.
///
/// The integer-only words fault on every element that has a real operand, so
/// such a pair has no result to type. Returning null leaves the fault to the
/// generic path, which reports it in the same way, and it keeps a loop that
/// could never complete out of every binary.
fn binaryResult(comptime operation: BinaryOp, comptime left: Number, comptime right: Number) ?Number {
    const real = left == .real or right == .real;
    return switch (operation) {
        .add, .sub, .mul => if (real) .real else .integer,
        .div, .pow, .atan2 => .real,
        .int_div, .mod, .band, .bor, .bxor, .bsl, .bsr => if (real) null else .integer,
        .wrap_add, .wrap_sub, .wrap_mul => if (real) null else .integer,
        .and_word, .or_word => if (real) null else .byte,
        // A 0/1 result is a byte, so a mask over a large list costs one byte
        // per element. Every consumer of a byte leaf reads it as an integer.
        .eq, .ne, .lt, .gt, .le, .ge => .byte,
        .min, .max => if (real)
            if (left != right) null else .real
        else if (left == .byte and right == .byte)
            .byte
        else
            .integer,
    };
}

fn unaryResult(comptime operation: UnaryOp, comptime operand: Number) Number {
    return switch (operation) {
        .neg => if (operand == .real) .real else .integer,
        .abs => if (operand == .real or operand == .byte) operand else .integer,
        .sqrt, .exp, .log, .sin, .cos => .real,
        .floor, .ceil, .round => .integer,
        .not_word => .byte,
        .bnot => .integer,
    };
}

/// How the operands are shaped at dispatch. A scalar operand is read with
/// stride zero, and no broadcast vector is ever built.
const Shape = enum { leaf_leaf, leaf_scalar, scalar_leaf, leaf_only };
const binary_shapes = [_]Shape{ .leaf_leaf, .leaf_scalar, .scalar_leaf };

/// The execution policy, chosen from a fixed set according to the operation
/// and the typed element classes. Only a checked policy may request a scalar
/// replay.
const LoopPolicy = enum {
    vector_infallible,
    vector_checked,
    scalar_infallible,
    scalar_checked,

    fn isVector(self: LoopPolicy) bool {
        return self == .vector_infallible or self == .vector_checked;
    }
};

fn binaryLoopPolicy(
    comptime operation: BinaryOp,
    comptime left: Number,
    comptime right: Number,
) LoopPolicy {
    if (comptime mixedFloatArithmetic(operation, left, right)) return .vector_checked;
    // Bytes are integers to every loop: a byte lane widens to an integer lane
    // before the operation, so byte pairs and mixed pairs take the integer
    // loops.
    if (left != .real and right != .real) return switch (operation) {
        .eq, .ne, .lt, .gt, .le, .ge, .min, .max, .band, .bor, .bxor => .vector_infallible,
        .wrap_add, .wrap_sub => .vector_infallible,
        .wrap_mul => if (support.targetHasNativePackedI64Multiply()) .vector_infallible else .scalar_infallible,
        .add, .sub => .vector_checked,
        .and_word, .or_word => .vector_checked,
        // These operations use lane fault masks for overflow, a count outside
        // 0..63, a zero divisor, or the least integer divided by -1. Division,
        // and multiplication on a target without a packed 64-bit multiply,
        // have no packed instruction. Their lanes are still unrolled, whereas
        // the checked scalar loop ran one element per iteration. Char pairs,
        // which are rare, keep the scalar loop and its smaller code.
        .mul, .int_div, .mod, .bsl, .bsr => if (support.targetHasNativePackedI64Multiply() and operation == .mul)
            .vector_checked
        else if (intOrByte(left) and intOrByte(right))
            .vector_checked
        else
            .scalar_checked,
        .div, .pow, .atan2 => .scalar_checked,
    };
    if (left == .real and right == .real) return switch (operation) {
        // No operand is NaN, so comparison and selection cannot fail.
        .eq, .ne, .lt, .gt, .le, .ge, .min, .max => .vector_infallible,
        .add, .sub, .mul, .div => .vector_checked,
        .pow, .atan2 => .scalar_checked,
        .int_div, .mod, .and_word, .or_word, .band, .bor, .bxor, .bsl, .bsr => .scalar_checked,
        .wrap_add, .wrap_sub, .wrap_mul => .scalar_checked,
    };
    return .scalar_checked;
}

fn intOrByte(number: Number) bool {
    return number == .integer or number == .byte;
}

/// Whether the operation is float `+ - * /` with an integer or byte operand,
/// or `/` of two integers or bytes. In these cases each integer operand
/// converts to a float, and the only fault is a NaN result.
fn mixedFloatArithmetic(comptime operation: BinaryOp, comptime left: Number, comptime right: Number) bool {
    switch (operation) {
        .add, .sub, .mul, .div => {},
        else => return false,
    }
    if (!(intOrByte(left) or left == .real) or !(intOrByte(right) or right == .real)) return false;
    if (left == .real and right == .real) return false;
    return operation == .div or left == .real or right == .real;
}

fn unaryLoopPolicy(comptime operation: UnaryOp, comptime operand: Number) LoopPolicy {
    if (operand == .integer and operation == .bnot) return .vector_infallible;
    if (operand != .real and operation == .not_word) return .vector_checked;
    // No operand is NaN, so the negation or magnitude of a float cannot fault.
    if (operand == .real and (operation == .neg or operation == .abs)) return .vector_infallible;
    // The rest of the arithmetic uses lane fault masks: for the least integer
    // under an integer `neg` or `abs`, for a negative `sqrt` operand, and for a
    // rounded result outside the int64 range.
    if (operand != .real and (operation == .neg or operation == .abs or operation == .sqrt)) return .vector_checked;
    if (operand == .real and (operation == .sqrt or operation == .floor or operation == .ceil or operation == .round)) return .vector_checked;
    return .scalar_checked;
}

/// What a numeric kernel needs besides its operands: whether a fault reports a
/// logical index. The executor decides whether an operand's buffer may become
/// the output, from the operands that the call owns.
///
/// Direct pervasion over a list reports the failing element's index, exactly
/// as the boxed path does. A recognized `each` or `zip-with` idiom does not.
/// The generic combinator that the idiom replaces applies the quotation to one
/// element at a time, so its fault has no list position, and the fused path
/// must not create one.
const FaultReport = enum { indexed, unindexed };

fn failTypedScalar(
    fiber: *Fiber,
    report: FaultReport,
    fault: ScalarError,
    index: usize,
) MachineError {
    const diagnostic = scalarDiagnostic(fault);
    if (report == .indexed) return fiber.failAtIndex(diagnostic.kind, diagnostic.message, index);
    return fiber.fail(diagnostic.kind, diagnostic.message);
}

/// Returns the type of a typed range loop's target when the loop writes into
/// the kernel's output, which may be an operand's own buffer. The other target,
/// `SliceTarget`, is a scalar program block's scratch run. A loop takes its
/// target at compile time, so each target keeps its own inlined loop body.
fn OutputTarget(comptime class: Number) type {
    return struct {
        output: *support.LeafResult(class.kind()),

        /// Returns the output's own range, which a vector loop writes
        /// directly. A result written over its operands is stored only after
        /// its positions are read; see `flat.Placement`.
        fn vector(self: @This(), piece: flat.Chunk) []class.Element() {
            return self.output.range(piece.start, piece.len());
        }

        fn store(self: @This(), offset: usize, items: []const class.Element()) void {
            self.output.store(offset, items);
        }
    };
}

fn SliceTarget(comptime class: Number) type {
    return struct {
        items: []class.Element(),

        fn vector(self: @This(), piece: flat.Chunk) []class.Element() {
            return self.items[piece.start..piece.end];
        }

        fn store(self: @This(), offset: usize, items: []const class.Element()) void {
            @memcpy(self.items[offset..][0..items.len], items);
        }
    };
}

/// Returns the next piece of a charged range. A vector loop writes its
/// output's own range and stages nothing, so it takes the rest of the range as
/// one piece and pays its fixed per-block work once. A scalar loop's piece is
/// bounded by the staging array. In both cases the piece lies inside the range
/// that was already charged, which also bounds the exact pass and the scalar
/// replay of a faulted piece.
fn nextPiece(comptime vector: bool, range: flat.Chunk, offset: usize) flat.Chunk {
    if (vector) return .{ .start = range.start + offset, .end = range.end };
    return flat.blockRange(range, offset);
}

/// Narrows a vector of lane values to the result element, by bit pattern. The
/// mask discards a lane that faulted, so that lane's value does not need to
/// fit.
fn narrowLanes(comptime In: type, comptime Out: type, comptime lanes: usize, values: @Vector(lanes, In)) @Vector(lanes, Out) {
    if (In == Out) return values;
    comptime std.debug.assert(@bitSizeOf(Out) < @bitSizeOf(In));
    if (comptime @typeInfo(In).int.signedness == .signed) {
        const pattern: @Vector(lanes, u64) = @bitCast(values);
        return @truncate(pattern);
    }
    return @truncate(values);
}

/// Returns the narrower of two element types.
fn Narrowest(comptime A: type, comptime B: type) type {
    return if (@sizeOf(A) <= @sizeOf(B)) A else B;
}

/// Returns the operation `twin` for which `twin(b, a)` computes
/// `operation(a, b)`, or null when the order matters. A real `min` or `max`
/// depends on order, because the selection between `-0.0` and `0.0` keeps
/// whichever operand came first. Every twin reports the same fault for the
/// same element as the operation it replaces.
fn mirroredOperation(comptime operation: BinaryOp, comptime left: Number, comptime right: Number) ?BinaryOp {
    return switch (operation) {
        .add, .mul, .eq, .ne, .band, .bor, .bxor, .wrap_add, .wrap_mul, .and_word, .or_word => operation,
        .lt => .gt,
        .gt => .lt,
        .le => .ge,
        .ge => .le,
        .min, .max => if (left == .real or right == .real) null else operation,
        .sub, .div, .int_div, .mod, .pow, .atan2, .bsl, .bsr, .wrap_sub => null,
    };
}

fn mirroredShape(comptime shape: Shape) Shape {
    return switch (shape) {
        .leaf_leaf => .leaf_leaf,
        .leaf_scalar => .scalar_leaf,
        .scalar_leaf => .leaf_scalar,
        .leaf_only => unreachable,
    };
}

/// Whether a binary plan runs its mirrored twin's loop instead of a loop of its
/// own. This happens for a scalar on the left, or for two leaves whose classes
/// are out of order. Each unordered pair then compiles only one loop, and the
/// twin's loop is the same code with its operands exchanged. A pair with one
/// real operand keeps the real operand first in either shape, because its
/// scalar comparison measured slower with the integer first, and both orders
/// of its arithmetic measured the same.
fn mirrorsOnto(comptime operation: BinaryOp, comptime left: Number, comptime right: Number, comptime shape: Shape) bool {
    if (mirroredOperation(operation, left, right) == null) return false;
    if (shape == .leaf_scalar or shape == .leaf_only) return false;
    if ((left == .real) != (right == .real)) return right == .real;
    return shape == .scalar_leaf or @backingInt(left) > @backingInt(right);
}

/// Returns a binary plan's chunk function that exchanges its operands and runs
/// its mirrored twin's loop. The call stays out of line so that the twin's
/// loop is not copied into this instantiation.
fn mirroredBinaryKernel(comptime operation: BinaryOp, comptime left_class: Number, comptime right_class: Number, comptime shape: Shape) type {
    const twin = comptime mirroredOperation(operation, left_class, right_class).?;
    const Twin = binaryKernel(twin, right_class, left_class, comptime mirroredShape(shape));
    const out = comptime binaryResult(operation, left_class, right_class).?;
    comptime std.debug.assert(binaryResult(twin, right_class, left_class).? == out);
    return struct {
        fn chunk(report: FaultReport, operands: [2]Value, output: *support.LeafResult(out.kind()), range: flat.Chunk, fiber: *Fiber) MachineError!void {
            return @call(.never_inline, Twin.chunk, .{ report, [2]Value{ operands[1], operands[0] }, output, range, fiber });
        }
    };
}

/// Returns a binary typed operation: one range loop and its replay. The result
/// class's `BinaryKernel` runs the operation at top level or inside pervasion,
/// and a scalar program runs it one block at a time.
fn binaryKernel(
    comptime operation: BinaryOp,
    comptime left_class: Number,
    comptime right_class: Number,
    comptime shape: Shape,
) type {
    @setEvalBranchQuota(10_000);
    const out = comptime binaryResult(operation, left_class, right_class).?;
    const policy = comptime binaryLoopPolicy(operation, left_class, right_class);
    const ScalarInfallible = flat.InfallibleFamily(left_class.Element(), right_class.Element(), out.Element());
    const ScalarChecked = flat.CheckedFamily(left_class.Element(), right_class.Element(), out.Element());
    // An integral loop runs as many lanes as one vector of its narrowest
    // stream holds, counting both operands and the result. That stream then
    // fills whole loads or stores, and the wider streams are split. The lane
    // count depends on the pair and not on its order, so a mirrored plan runs
    // its twin's loop at the same speed.
    //
    // Operations without a packed instruction on the target (64-bit
    // multiplication and division, and shifts and mixed float arithmetic,
    // which widen every lane to 64 bits) run as many lanes as one 64-bit
    // vector holds. With sixteen lanes, a byte pair performed sixteen scalar
    // divisions per step, which gave no speedup and accounted for most of
    // these kernels' code size.
    const wide_lanes = comptime switch (operation) {
        .int_div, .mod, .mul, .bsl, .bsr => true,
        .add, .sub, .div => mixedFloatArithmetic(operation, left_class, right_class),
        else => false,
    };
    const lanes = if (wide_lanes)
        std.simd.suggestVectorLength(i64) orelse 1
    else if (left_class != .real and right_class != .real)
        std.simd.suggestVectorLength(Narrowest(left_class.Element(), Narrowest(right_class.Element(), out.Element()))) orelse 1
    else
        std.simd.suggestVectorLength(left_class.Element()) orelse 1;
    const Vectors = flat.VectorFamily(left_class.Element(), right_class.Element(), out.Element(), lanes);
    const infallible_body = struct {
        fn run(a: left_class.Element(), b: right_class.Element()) out.Element() {
            return switch (operation) {
                .eq => @intFromBool(a == b),
                .ne => @intFromBool(a != b),
                .lt => @intFromBool(a < b),
                .gt => @intFromBool(a > b),
                .le => @intFromBool(a <= b),
                .ge => @intFromBool(a >= b),
                .min => if (b < a) b else a,
                .max => if (b > a) b else a,
                .band => @intCast(a & b),
                .bor => @intCast(a | b),
                .bxor => @intCast(a ^ b),
                .wrap_add => @as(i64, a) +% @as(i64, b),
                .wrap_sub => @as(i64, a) -% @as(i64, b),
                .wrap_mul => @as(i64, a) *% @as(i64, b),
                .add,
                .sub,
                .mul,
                .div,
                .int_div,
                .mod,
                .pow,
                .atan2,
                .and_word,
                .or_word,
                .bsl,
                .bsr,
                => unreachable,
            };
        }
    }.run;
    const checked_body = struct {
        fn run(a: left_class.Element(), b: right_class.Element()) error{Fault}!out.Element() {
            const result = scalarBinary(operation, left_class.boxed(a), right_class.boxed(b)) catch return error.Fault;
            return out.unboxed(result);
        }
    }.run;
    // Integral lanes as integers: a byte lane widens, and an integer lane
    // stays as it is.
    const Wide = @Vector(lanes, i64);
    const integral = left_class != .real and right_class != .real;
    // A shift, quotient, or remainder of a leaf by a scalar can fault only
    // because of the scalar: a count outside 0..63, a zero divisor, or `-1`, by
    // which the least integer overflows. A scalar outside those cases runs the
    // infallible loop with no per-element check, and the compiler unrolls that
    // loop. The checked loop's per-element test and boxed dispatch limit it to
    // one element per iteration. Any other scalar takes the checked loop and
    // its replay.
    const scalar_right_admits: ?fn (right_class.Element()) bool = comptime if (integral and shape == .leaf_scalar) switch (operation) {
        .bsl, .bsr => struct {
            fn admits(b: right_class.Element()) bool {
                return b >= 0 and b <= 63;
            }
        }.admits,
        .int_div, .mod => struct {
            fn admits(b: right_class.Element()) bool {
                return b != 0 and b != -1;
            }
        }.admits,
        else => null,
    } else null;
    const admitted_body = struct {
        fn run(a: left_class.Element(), b: right_class.Element()) out.Element() {
            const x: i64 = a;
            const y: i64 = b;
            return switch (operation) {
                .bsl => @bitCast(@as(u64, @bitCast(x)) << @intCast(y)),
                .bsr => @bitCast(@as(u64, @bitCast(x)) >> @intCast(y)),
                .int_div => @divFloor(x, y),
                .mod => @mod(x, y),
                else => unreachable,
            };
        }
    }.run;
    // These are the same operations, one vector at a time. The loop is
    // written with vectors rather than left to the auto-vectorizer, because
    // LLVM 22 (Zig 0.17.1) compiles the scalar loop to one element per
    // iteration.
    const admitted_vector_body = struct {
        fn run(
            a: @Vector(lanes, left_class.Element()),
            b: @Vector(lanes, right_class.Element()),
        ) @Vector(lanes, out.Element()) {
            comptime std.debug.assert(out.Element() == i64);
            const x: @Vector(lanes, i64) = if (left_class == .integer) a else @intCast(a);
            const y: @Vector(lanes, i64) = if (right_class == .integer) b else @intCast(b);
            const Pattern = @Vector(lanes, u64);
            const Count = @Vector(lanes, u6);
            return switch (operation) {
                .bsl => @bitCast(@as(Pattern, @bitCast(x)) << @as(Count, @intCast(y))),
                .bsr => @bitCast(@as(Pattern, @bitCast(x)) >> @as(Count, @intCast(y))),
                .int_div => @divFloor(x, y),
                .mod => @mod(x, y),
                else => unreachable,
            };
        }
    }.run;
    const wide = struct {
        fn left(a: @Vector(lanes, left_class.Element())) Wide {
            return if (left_class == .integer) a else @intCast(a);
        }
        fn right(b: @Vector(lanes, right_class.Element())) Wide {
            return if (right_class == .integer) b else @intCast(b);
        }
    };
    const vector_body = struct {
        fn run(
            a: @Vector(lanes, left_class.Element()),
            b: @Vector(lanes, right_class.Element()),
        ) @Vector(lanes, out.Element()) {
            const Out = out.Element();
            const ones: @Vector(lanes, Out) = @splat(1);
            const zeroes: @Vector(lanes, Out) = @splat(0);
            if (integral) {
                const wa = wide.left(a);
                const wb = wide.right(b);
                return switch (operation) {
                    .eq => @select(Out, wa == wb, ones, zeroes),
                    .ne => @select(Out, wa != wb, ones, zeroes),
                    .lt => @select(Out, wa < wb, ones, zeroes),
                    .gt => @select(Out, wa > wb, ones, zeroes),
                    .le => @select(Out, wa <= wb, ones, zeroes),
                    .ge => @select(Out, wa >= wb, ones, zeroes),
                    // A pair of the same class keeps its class. `binaryResult`
                    // widens the selection of a mixed pair to integers.
                    .min => if (left_class == right_class) @select(Out, b < a, b, a) else @select(Out, wb < wa, wb, wa),
                    .max => if (left_class == right_class) @select(Out, b > a, b, a) else @select(Out, wb > wa, wb, wa),
                    .band => wa & wb,
                    .bor => wa | wb,
                    .bxor => wa ^ wb,
                    .wrap_add => wa +% wb,
                    .wrap_sub => wa -% wb,
                    .wrap_mul => wa *% wb,
                    .add,
                    .sub,
                    .mul,
                    .div,
                    .int_div,
                    .mod,
                    .pow,
                    .atan2,
                    .and_word,
                    .or_word,
                    .bsl,
                    .bsr,
                    => unreachable,
                };
            }
            return switch (operation) {
                .eq => @select(Out, a == b, ones, zeroes),
                .ne => @select(Out, a != b, ones, zeroes),
                .lt => @select(Out, a < b, ones, zeroes),
                .gt => @select(Out, a > b, ones, zeroes),
                .le => @select(Out, a <= b, ones, zeroes),
                .ge => @select(Out, a >= b, ones, zeroes),
                .min => @select(left_class.Element(), b < a, b, a),
                .max => @select(left_class.Element(), b > a, b, a),
                .band => a & b,
                .bor => a | b,
                .bxor => a ^ b,
                .wrap_add => a +% b,
                .wrap_sub => a -% b,
                .wrap_mul => a *% b,
                .add,
                .sub,
                .mul,
                .div,
                .int_div,
                .mod,
                .pow,
                .atan2,
                .and_word,
                .or_word,
                .bsl,
                .bsr,
                => unreachable,
            };
        }
    }.run;
    const real_lanes = struct {
        fn arithmetic(a: @Vector(lanes, f64), b: @Vector(lanes, f64)) @Vector(lanes, f64) {
            return switch (operation) {
                .add => a + b,
                .sub => a - b,
                .mul => a * b,
                .div => a / b,
                else => unreachable,
            };
        }
    };
    // Float arithmetic with an integer or byte operand, and `/` of two
    // integers, which returns a float.
    const float_lanes = comptime mixedFloatArithmetic(operation, left_class, right_class);
    const checked_vector_body = struct {
        fn run(
            a: @Vector(lanes, left_class.Element()),
            b: @Vector(lanes, right_class.Element()),
        ) Vectors.Masked {
            if (float_lanes) {
                // An integer operand converts as `asFloat` converts it. The
                // only fault is a NaN result, as for two floats.
                const ra: @Vector(lanes, f64) = if (left_class == .real) a else @floatFromInt(a);
                const rb: @Vector(lanes, f64) = if (right_class == .real) b else @floatFromInt(b);
                const result = real_lanes.arithmetic(ra, rb);
                return .{ .values = result, .faults = Vectors.mask(result != result) };
            }
            if (integral and (operation == .and_word or operation == .or_word)) {
                // Both operands must be 0 or 1, which is exactly the test that
                // `boolean` makes.
                const wa = wide.left(a);
                const wb = wide.right(b);
                const ones: Wide = @splat(1);
                const zeros: Wide = @splat(0);
                // Faulting lanes are discarded, so narrowing may truncate their values.
                const values = narrowLanes(i64, out.Element(), lanes, if (operation == .and_word) wa & wb else wa | wb);
                return .{ .values = values, .faults = Vectors.mask((wa | wb) & ~ones != zeros) };
            }
            if (integral) {
                const wa = wide.left(a);
                const wb = wide.right(b);
                // Overflow of `+` and `-` is read from the sign bits with a
                // lane compare. With `@addWithOverflow`, the `u1` lanes went
                // through memory as a bitmask on every vector, which cost more
                // than the add.
                const zeros: Wide = @splat(0);
                switch (operation) {
                    .add => {
                        const sum = wa +% wb;
                        return .{ .values = sum, .faults = Vectors.mask(((wa ^ sum) & (wb ^ sum)) < zeros) };
                    },
                    .sub => {
                        const difference = wa -% wb;
                        return .{ .values = difference, .faults = Vectors.mask(((wa ^ wb) & (wa ^ difference)) < zeros) };
                    },
                    .mul => {
                        if (comptime support.targetHasNativePackedI64Multiply()) {
                            const result = @mulWithOverflow(wa, wb);
                            const no_overflow: @Vector(lanes, u1) = @splat(0);
                            return .{ .values = result[0], .faults = Vectors.mask(result[1] != no_overflow) };
                        }
                        // Without a packed 64-bit multiply, each lane
                        // multiplies as a scalar, inside the unrolled vector
                        // loop rather than the checked scalar loop. The
                        // product overflows exactly when its high half differs
                        // from the sign extension of its low half.
                        // SAFETY: the loop below writes every lane of both.
                        var low: Wide = undefined;
                        // SAFETY: as `low`.
                        var high: Wide = undefined;
                        inline for (0..lanes) |lane| {
                            const product = @as(i128, wa[lane]) * @as(i128, wb[lane]);
                            low[lane] = @truncate(product);
                            high[lane] = @intCast(product >> 64);
                        }
                        const sign_shift: @Vector(lanes, u6) = @splat(63);
                        return .{ .values = low, .faults = Vectors.mask(high != (low >> sign_shift)) };
                    },
                    .bsl, .bsr => {
                        const Pattern = @Vector(lanes, u64);
                        const count: Pattern = @bitCast(wb);
                        // A faulting lane's count is truncated to six bits,
                        // and the mask discards that lane's value.
                        const amount: @Vector(lanes, u6) = @truncate(count);
                        const pattern: Pattern = @bitCast(wa);
                        const shifted = if (operation == .bsl) pattern << amount else pattern >> amount;
                        const most: Pattern = @splat(63);
                        return .{ .values = @bitCast(shifted), .faults = Vectors.mask(count > most) };
                    },
                    .int_div, .mod => {
                        const ones: Wide = @splat(1);
                        const least: Wide = @splat(std.math.minInt(i64));
                        const fault = (wb == zeros) | ((wb == -ones) & (wa == least));
                        // A faulting lane divides by one instead, and the
                        // mask discards its value.
                        const divisor = @select(i64, fault, ones, wb);
                        const values = if (operation == .mod) @mod(wa, divisor) else @divFloor(wa, divisor);
                        return .{ .values = values, .faults = Vectors.mask(fault) };
                    },
                    else => unreachable,
                }
            }
            if (left_class == .real and right_class == .real and
                (operation == .add or operation == .sub or operation == .mul or operation == .div))
            {
                // The only fault is a NaN result, exactly as in
                // `checkedFloat`. Strict float mode keeps each lane's bits
                // identical to the scalar operation's bits, because the
                // compiler does not contract the operations.
                const result = real_lanes.arithmetic(a, b);
                return .{ .values = result, .faults = Vectors.mask(result != result) };
            }
            unreachable;
        }
    }.run;
    const checked: Vectors.Checked = .{
        .vector = checked_vector_body,
        .scalar = checked_body,
    };
    return struct {
        const Left = if (shape == .scalar_leaf) left_class.Element() else []const left_class.Element();
        const Right = if (shape == .leaf_scalar) right_class.Element() else []const right_class.Element();

        /// Computes `range` into `output`. When a checked piece faulted, the
        /// function returns the range that a scalar replay must scan again.
        /// That range begins at the first position whose operands still hold
        /// the input values.
        fn runPieces(left: Left, right: Right, output: *support.LeafResult(out.kind()), placement: flat.Placement, range: flat.Chunk) ?flat.Chunk {
            if (comptime narrowed) |class| {
                const Narrow = binaryKernel(operation, class, class, shape);
                if (shape == .leaf_scalar) {
                    if (std.math.cast(class.Element(), right)) |scalar| return Narrow.runPieces(left, scalar, output, placement, range);
                } else if (std.math.cast(class.Element(), left)) |scalar| return Narrow.runPieces(scalar, right, output, placement, range);
            }
            return runRange(left, right, OutputTarget(out){ .output = output }, placement, range);
        }

        /// The leaf's own class, when this operation compares a leaf narrower
        /// than an integer with an integer scalar. When the leaf's element type
        /// can hold the scalar, the comparison runs against the elements as
        /// they are stored, a full vector at a time. The general loop would
        /// widen every element to an integer. Any other scalar takes the
        /// general loop.
        const narrowed: ?Number = blk: {
            switch (operation) {
                .eq, .ne, .lt, .gt, .le, .ge => {},
                else => break :blk null,
            }
            const leaf, const scalar = switch (shape) {
                .leaf_scalar => .{ left_class, right_class },
                .scalar_leaf => .{ right_class, left_class },
                .leaf_leaf, .leaf_only => break :blk null,
            };
            if (scalar != .integer or leaf == .integer or leaf == .real) break :blk null;
            break :blk leaf;
        };

        /// Computes positions `0..dest.len` of one scalar-program block into
        /// `dest`. Returns true when a position faulted. In that case the
        /// caller must not read `dest`, and it replays the block.
        fn runBlock(left: Left, right: Right, dest: []out.Element()) bool {
            return runRange(left, right, SliceTarget(out){ .items = dest }, .fresh, .{ .start = 0, .end = dest.len }) != null;
        }

        /// The single range loop. It runs each piece through the loop that the
        /// policy selects, and it writes the result where `target` places it:
        /// in the kernel's output, or in a program block's scratch run.
        inline fn runRange(left: Left, right: Right, target: anytype, placement: flat.Placement, range: flat.Chunk) ?flat.Chunk {
            if (comptime scalar_right_admits) |admits| {
                if (admits(right)) {
                    Vectors.binaryScalarRight(admitted_vector_body, admitted_body, left, right, range, target.vector(range));
                    return null;
                }
            }
            var block = flat.Block(out.Element()).init();
            var offset: usize = 0;
            while (offset != range.len()) {
                const piece = nextPiece(comptime policy.isVector(), range, offset);
                const outcome: flat.CheckedOutcome = switch (comptime policy) {
                    .vector_infallible => blk: {
                        const dest = target.vector(piece);
                        switch (shape) {
                            .leaf_leaf => Vectors.binary(vector_body, infallible_body, left, right, piece, dest),
                            .leaf_scalar => Vectors.binaryScalarRight(vector_body, infallible_body, left, right, piece, dest),
                            .scalar_leaf => Vectors.binaryScalarLeft(vector_body, infallible_body, left, right, piece, dest),
                            .leaf_only => unreachable,
                        }
                        break :blk .clean;
                    },
                    .vector_checked => blk: {
                        const dest = target.vector(piece);
                        break :blk switch (shape) {
                            .leaf_leaf => Vectors.checkedBinary(checked, placement, left, right, piece, dest),
                            .leaf_scalar => Vectors.checkedBinaryScalarRight(checked, placement, left, right, piece, dest),
                            .scalar_leaf => Vectors.checkedBinaryScalarLeft(checked, placement, left, right, piece, dest),
                            .leaf_only => unreachable,
                        };
                    },
                    .scalar_infallible => blk: {
                        switch (shape) {
                            .leaf_leaf => ScalarInfallible.binary(infallible_body, left, right, piece, &block),
                            .leaf_scalar => ScalarInfallible.binaryScalarRight(infallible_body, left, right, piece, &block),
                            .scalar_leaf => ScalarInfallible.binaryScalarLeft(infallible_body, left, right, piece, &block),
                            .leaf_only => unreachable,
                        }
                        target.store(piece.start, block.written());
                        break :blk .clean;
                    },
                    .scalar_checked => blk: {
                        const status = switch (shape) {
                            .leaf_leaf => ScalarChecked.binary(checked_body, left, right, piece, &block),
                            .leaf_scalar => ScalarChecked.binaryScalarRight(checked_body, left, right, piece, &block),
                            .scalar_leaf => ScalarChecked.binaryScalarLeft(checked_body, left, right, piece, &block),
                            .leaf_only => unreachable,
                        };
                        // A staged block stores nothing until it is known to
                        // be free of faults.
                        if (status == .faulted) break :blk .{ .faulted = piece.start };
                        target.store(piece.start, block.written());
                        break :blk .clean;
                    },
                };
                switch (outcome) {
                    .clean => {},
                    // The replay scans again from the first position whose
                    // operands still hold the input values. A fresh buffer
                    // holds partial results, and if the operation fails, the
                    // buffer is retired without being returned.
                    .faulted => |from| return .{ .start = from, .end = piece.end },
                }
                offset += piece.len();
            }
            return null;
        }

        /// Runs the operation's range loop over these classes.
        /// `BinaryKernel` calls this function.
        fn chunk(report: FaultReport, operands: [2]Value, output: *support.LeafResult(out.kind()), range: flat.Chunk, fiber: *Fiber) MachineError!void {
            const left: Left = if (shape == .scalar_leaf)
                left_class.unboxed(operands[0])
            else
                heap.leafElements(left_class.kind(), operands[0].list);
            const right: Right = if (shape == .leaf_scalar)
                right_class.unboxed(operands[1])
            else
                heap.leafElements(right_class.kind(), operands[1].list);
            const placement: flat.Placement = if (output.aliased()) .over_operands else .fresh;
            if (runPieces(left, right, output, placement, range)) |faulted|
                return replayDirect(fiber, report, left, right, faulted);
        }

        noinline fn replayDirect(fiber: *Fiber, report: FaultReport, left: Left, right: Right, piece: flat.Chunk) MachineError {
            for (piece.start..piece.end) |index| {
                const a = if (shape == .scalar_leaf) left else left[index];
                const b = if (shape == .leaf_scalar) right else right[index];
                _ = scalarBinary(operation, left_class.boxed(a), right_class.boxed(b)) catch |fault|
                    return failTypedScalar(fiber, report, fault, index);
            }
            unreachable;
        }
    };
}

/// Returns a unary typed operation. See `binaryKernel`.
fn unaryKernel(comptime operation: UnaryOp, comptime operand_class: Number) type {
    @setEvalBranchQuota(10_000);
    const out = comptime unaryResult(operation, operand_class);
    const policy = comptime unaryLoopPolicy(operation, operand_class);
    const Checked = flat.CheckedFamily(operand_class.Element(), void, out.Element());
    const lanes = std.simd.suggestVectorLength(operand_class.Element()) orelse 1;
    const Vectors = flat.VectorFamily(operand_class.Element(), void, out.Element(), lanes);
    const infallible_body = struct {
        fn run(a: operand_class.Element()) out.Element() {
            return switch (operation) {
                .bnot => ~a,
                .neg => -a,
                .abs => @abs(a),
                .not_word, .sqrt, .floor, .ceil, .round, .exp, .log, .sin, .cos => unreachable,
            };
        }
    }.run;
    const checked_body = struct {
        fn run(a: operand_class.Element()) error{Fault}!out.Element() {
            const result = scalarUnary(operation, operand_class.boxed(a)) catch return error.Fault;
            return out.unboxed(result);
        }
    }.run;
    const vector_body = struct {
        fn run(a: @Vector(lanes, operand_class.Element())) @Vector(lanes, out.Element()) {
            return switch (operation) {
                .bnot => ~a,
                .neg => -a,
                .abs => @abs(a),
                .not_word, .sqrt, .floor, .ceil, .round, .exp, .log, .sin, .cos => unreachable,
            };
        }
    }.run;
    const checked: Vectors.Checked = .{
        .vector = struct {
            fn run(a: @Vector(lanes, operand_class.Element())) Vectors.Masked {
                switch (operation) {
                    .not_word => {
                        // The operand must be 0 or 1, which is exactly the
                        // test that `boolean` makes.
                        const ones: @Vector(lanes, operand_class.Element()) = @splat(1);
                        const zeros: @Vector(lanes, operand_class.Element()) = @splat(0);
                        // Faulting lanes are discarded, so narrowing may truncate their values.
                        return .{ .values = narrowLanes(operand_class.Element(), out.Element(), lanes, a ^ ones), .faults = Vectors.mask(a & ~ones != zeros) };
                    },
                    .neg, .abs => {
                        // Only an integer operand can be the least integer. A
                        // narrower operand widens, so it cannot fault.
                        const Wide = @Vector(lanes, i64);
                        const wide: Wide = if (operand_class == .integer) a else @intCast(a);
                        const zeros: Wide = @splat(0);
                        const least: Wide = @splat(std.math.minInt(i64));
                        const values: Wide = if (operation == .neg) zeros -% wide else @select(i64, wide < zeros, zeros -% wide, wide);
                        return .{ .values = narrowLanes(i64, out.Element(), lanes, values), .faults = Vectors.mask(wide == least) };
                    },
                    .sqrt => {
                        const Real = @Vector(lanes, f64);
                        const real: Real = if (operand_class == .real) a else @floatFromInt(a);
                        const zeros: Real = @splat(0.0);
                        // A faulting lane takes the square root of zero
                        // instead, and the mask discards its value.
                        const negative = real < zeros;
                        return .{ .values = @sqrt(@select(f64, negative, zeros, real)), .faults = Vectors.mask(negative) };
                    },
                    .floor, .ceil, .round => {
                        const Real = @Vector(lanes, f64);
                        const rounded: Real = switch (operation) {
                            .floor => @floor(a),
                            .ceil => @ceil(a),
                            .round => @round(a),
                            else => unreachable,
                        };
                        // These bounds are `floatToInt`'s range. A NaN fails
                        // both compares.
                        const lower: Real = @splat(-9_223_372_036_854_775_808.0);
                        const upper: Real = @splat(9_223_372_036_854_775_808.0);
                        const zeros: Real = @splat(0.0);
                        const inside = (rounded >= lower) & (rounded < upper);
                        const values: @Vector(lanes, i64) = @intFromFloat(@select(f64, inside, rounded, zeros));
                        return .{ .values = values, .faults = Vectors.mask(~inside) };
                    },
                    else => unreachable,
                }
            }
        }.run,
        .scalar = checked_body,
    };
    return struct {
        /// Computes `range` into `output`, and returns the range that a scalar
        /// replay must scan again. See `binaryKernel`.
        fn runPieces(operand: []const operand_class.Element(), output: *support.LeafResult(out.kind()), placement: flat.Placement, range: flat.Chunk) ?flat.Chunk {
            return runRange(operand, OutputTarget(out){ .output = output }, placement, range);
        }

        /// Computes one block of a scalar program. See `binaryKernel`.
        fn runBlock(operand: []const operand_class.Element(), dest: []out.Element()) bool {
            return runRange(operand, SliceTarget(out){ .items = dest }, .fresh, .{ .start = 0, .end = dest.len }) != null;
        }

        /// The single range loop. See `binaryKernel`.
        inline fn runRange(operand: []const operand_class.Element(), target: anytype, placement: flat.Placement, range: flat.Chunk) ?flat.Chunk {
            var block = flat.Block(out.Element()).init();
            var offset: usize = 0;
            while (offset != range.len()) {
                const piece = nextPiece(comptime policy.isVector(), range, offset);
                switch (comptime policy) {
                    .vector_infallible => Vectors.unary(vector_body, infallible_body, operand, piece, target.vector(piece)),
                    .vector_checked => switch (Vectors.checkedUnary(checked, placement, operand, piece, target.vector(piece))) {
                        .clean => {},
                        .faulted => |from| return .{ .start = from, .end = piece.end },
                    },
                    .scalar_checked => {
                        if (Checked.unary(checked_body, operand, piece, &block) == .faulted) return piece;
                        target.store(piece.start, block.written());
                    },
                    .scalar_infallible => unreachable,
                }
                offset += piece.len();
            }
            return null;
        }

        /// Runs the operation's range loop over this class. `UnaryKernel`
        /// calls this function.
        fn chunk(report: FaultReport, operands: [1]Value, output: *support.LeafResult(out.kind()), range: flat.Chunk, fiber: *Fiber) MachineError!void {
            const elements = heap.leafElements(operand_class.kind(), operands[0].list);
            const placement: flat.Placement = if (output.aliased()) .over_operands else .fresh;
            if (runPieces(elements, output, placement, range)) |faulted|
                return replayDirect(fiber, report, elements, faulted);
        }

        noinline fn replayDirect(fiber: *Fiber, report: FaultReport, elements: []const operand_class.Element(), piece: flat.Chunk) MachineError {
            for (piece.start..piece.end) |index| {
                _ = scalarUnary(operation, operand_class.boxed(elements[index])) catch |fault|
                    return failTypedScalar(fiber, report, fault, index);
            }
            unreachable;
        }
    };
}

/// A numeric kernel's result: the executor's leaf for the operation's result
/// class, erased to one type so that every plan's range loop has one
/// signature. The leaf may be an operand's buffer taken over in place.
const KernelOutput = union(enum) {
    bytes: support.LeafResult(.leaf_u8),
    ints: support.LeafResult(.leaf_i64),
    reals: support.LeafResult(.leaf_f64),

    fn wrap(comptime class: Number, result: support.LeafResult(class.kind())) KernelOutput {
        return switch (class) {
            .byte => .{ .bytes = result },
            .integer => .{ .ints = result },
            .real => .{ .reals = result },
            .char1, .char2, .char4 => unreachable,
        };
    }

    fn leaf(self: *KernelOutput, comptime class: Number) *support.LeafResult(class.kind()) {
        return switch (class) {
            .byte => &self.bytes,
            .integer => &self.ints,
            .real => &self.reals,
            .char1, .char2, .char4 => unreachable,
        };
    }

    fn aliased(self: *const KernelOutput) bool {
        return switch (self.*) {
            inline else => |*result| result.aliased(),
        };
    }

    pub fn retire(self: *KernelOutput, releases: *heap.ReleaseDomain) void {
        switch (self.*) {
            inline else => |*result| result.retire(releases),
        }
    }

    fn finish(self: *KernelOutput) Value {
        return switch (self.*) {
            inline else => |*result| result.finish(),
        };
    }
};

/// One operation's range loop over one pair of classes. See `BinaryKernel`.
///
/// The pointer is stored untyped, because plans of every result class share
/// one table. When a plan is built, it pairs a result class's executor with
/// that class's loop, and the executor casts the pointer back to
/// `BinaryLoop(out)`, so the two cannot disagree.
const BinaryChunk = *const anyopaque;

fn BinaryLoop(comptime out: Number) type {
    return *const fn (FaultReport, [2]Value, *support.LeafResult(out.kind()), flat.Chunk, *Fiber) MachineError!void;
}

/// The values that a binary kernel runs with: the caller's parameters and the
/// plan's range loop.
const BinaryParams = struct {
    report: FaultReport,
    chunk: BinaryChunk,
};

/// Returns the `support.Kernel` of every binary operation with this result
/// class. The kernel's inline, nested, and driver paths depend only on the
/// result, which the executor prepares. They are therefore compiled once per
/// result class, and each pair of operation and classes contributes only its
/// range loop, which the plan passes in its parameters.
fn BinaryKernel(comptime out: Number) type {
    return struct {
        const Spec = struct {
            pub const arity = 2;
            pub const Params = BinaryParams;
            pub const Output = support.LeafResult(out.kind());

            /// Either leaf may become the output. A broadcast scalar is not a
            /// list, so the executor skips it.
            pub const result: ?support.ResultShape = .{ .kind = out.kind(), .overwritable = &.{ 0, 1 } };

            pub fn chunk(params: BinaryParams, operands: [2]Value, output: *Output, range: flat.Chunk, fiber: *Fiber) MachineError!void {
                const loop: BinaryLoop(out) = @ptrCast(@alignCast(params.chunk));
                return loop(params.report, operands, output, range, fiber);
            }

            pub const finish = Output.finish;
        };

        const run = support.Kernel(Spec).run;
        const nested = support.Kernel(Spec).nested;
    };
}

/// One operation's range loop over one operand class. See `UnaryKernel`. The
/// pointer is untyped for the same reason as `BinaryChunk`.
const UnaryChunk = *const anyopaque;

fn UnaryLoop(comptime out: Number) type {
    return *const fn (FaultReport, [1]Value, *support.LeafResult(out.kind()), flat.Chunk, *Fiber) MachineError!void;
}

const UnaryParams = struct {
    report: FaultReport,
    chunk: UnaryChunk,
};

/// Returns the `support.Kernel` of every unary operation with this result
/// class. See `BinaryKernel`.
fn UnaryKernel(comptime out: Number) type {
    return struct {
        const Spec = struct {
            pub const arity = 1;
            pub const Params = UnaryParams;
            pub const Output = support.LeafResult(out.kind());

            pub const result: ?support.ResultShape = .{ .kind = out.kind(), .overwritable = &.{0} };

            pub fn chunk(params: UnaryParams, operands: [1]Value, output: *Output, range: flat.Chunk, fiber: *Fiber) MachineError!void {
                const loop: UnaryLoop(out) = @ptrCast(@alignCast(params.chunk));
                return loop(params.report, operands, output, range, fiber);
            }

            pub const finish = Output.finish;
        };

        const run = support.Kernel(Spec).run;
        const nested = support.Kernel(Spec).nested;
    };
}

/// A function that runs a plan's operation through `support.Kernel`, inline
/// or as a driver.
const RunBinary = *const fn (*Fiber, [2]*heap.OwnedValue, BinaryParams, usize) MachineError!void;
/// A function that runs a plan's operation for a leaf inside pervasion. See
/// `support.Kernel`.
const NestedBinary = *const fn (*Fiber, [2]Value, ?*heap.OwnedValue, BinaryParams, usize) MachineError!support.NestedOutcome;

/// A binary plan, selected at compile time. Static selection binds the
/// element classes, the output width, and the kernel together, so no caller
/// can pair a kernel with a different storage contract.
const NumericBinaryPlan = opaque {
    const Data = struct {
        left: Number,
        right: Number,
        shape: Shape,
        out: Number,
        run: RunBinary,
        nested: NestedBinary,
        chunk: BinaryChunk,

        /// Runs the operation inline or as a driver.
        fn start(self: *const Data, fiber: *Fiber, owners: [2]*heap.OwnedValue, report: FaultReport, length: usize) MachineError!void {
            return self.run(fiber, owners, .{ .report = report, .chunk = self.chunk }, length);
        }

        /// Runs the operation for a leaf inside pervasion.
        fn startNested(self: *const Data, fiber: *Fiber, operands: [2]Value, root: ?*heap.OwnedValue, report: FaultReport, length: usize) MachineError!support.NestedOutcome {
            return self.nested(fiber, operands, root, .{ .report = report, .chunk = self.chunk }, length);
        }
    };

    fn select(operation: BinaryOp, left: Number, right: Number, shape: Shape) ?*const NumericBinaryPlan {
        return switch (operation) {
            inline else => |selected| selectFor(selected, left, right, shape),
        };
    }

    /// Returns the plan for `operation` over these classes and this shape, with
    /// one indexed load per call. A chain of nested comparisons would be a
    /// fixed cost of every nested row.
    fn selectFor(comptime operation: BinaryOp, left: Number, right: Number, shape: Shape) ?*const NumericBinaryPlan {
        // A storage width has no scalar form, so in neither broadcast shape
        // can the scalar operand have a storage width.
        std.debug.assert(!(shape == .scalar_leaf and !left.scalar()) and !(shape == .leaf_scalar and !right.scalar()));
        std.debug.assert(shape != .leaf_only);
        const table = comptime plans(operation);
        return table[@backingInt(left)][@backingInt(right)][@backingInt(shape)];
    }

    const PlanTable = [number_classes.len][number_classes.len][binary_shapes.len]?*const NumericBinaryPlan;

    comptime {
        // The table is indexed by enum value, so the class list and the shape
        // list must list each enum in value order. `leaf_only` is never a
        // binary shape.
        for (number_classes, 0..) |class, index| std.debug.assert(@backingInt(class) == index);
        for (binary_shapes, 0..) |shape, index| std.debug.assert(@backingInt(shape) == index);
    }

    fn plans(comptime operation: BinaryOp) PlanTable {
        var table: PlanTable = @splat(@splat(@splat(null)));
        for (number_classes) |candidate_left| {
            for (number_classes) |candidate_right| {
                for (binary_shapes) |candidate_shape| {
                    if (candidate_shape == .scalar_leaf and !candidate_left.scalar()) continue;
                    if (candidate_shape == .leaf_scalar and !candidate_right.scalar()) continue;
                    const out = binaryResult(operation, candidate_left, candidate_right) orelse continue;
                    const Shared = BinaryKernel(out);
                    const data = Data{
                        .left = candidate_left,
                        .right = candidate_right,
                        .shape = candidate_shape,
                        .out = out,
                        .run = Shared.run,
                        .nested = Shared.nested,
                        .chunk = if (comptime mirrorsOnto(operation, candidate_left, candidate_right, candidate_shape))
                            @ptrCast(&mirroredBinaryKernel(operation, candidate_left, candidate_right, candidate_shape).chunk)
                        else
                            @ptrCast(&binaryKernel(operation, candidate_left, candidate_right, candidate_shape).chunk),
                    };
                    table[@backingInt(candidate_left)][@backingInt(candidate_right)][@backingInt(candidate_shape)] =
                        @ptrCast(&data);
                }
            }
        }
        return table;
    }
};

fn firstFlatElement(item: Value) ?Value {
    if (item != .list or item.list.length() == 0) return null;
    return switch (item.list.kind()) {
        .leaf_u8 => .{ .int = heap.u8s(item.list)[0] },
        .leaf_i64 => .{ .int = heap.i64s(item.list)[0] },
        .leaf_f64 => .{ .float = heap.f64s(item.list)[0] },
        .leaf_char1 => .{ .char = heap.chars8(item.list)[0] },
        .leaf_char2 => .{ .char = heap.chars16(item.list)[0] },
        .leaf_char4 => .{ .char = @intCast(heap.chars32(item.list)[0]) },
        .generic_spine, .dict, .task, .port, .address => null,
    };
}

/// Raises the fault of a nonempty flat leaf whose first scalar operation
/// faults, and otherwise returns false. Such a fault needs no output
/// allocation and no traversal. This closes the typed boundary for char,
/// symbol, and other non-numeric combinations without creating a boxed
/// fallback loop.
fn rejectUnsupportedFlatBinary(
    fiber: *Fiber,
    operation: BinaryOp,
    left: Value,
    right: Value,
    report: FaultReport,
) MachineError!bool {
    if (left == .dict or right == .dict) return false;
    const left_first = firstFlatElement(left);
    const right_first = firstFlatElement(right);
    if (left_first == null and right_first == null) return false;
    if (left == .list and left_first == null) return false;
    if (right == .list and right_first == null) return false;
    if (left == .list and right == .list) {
        const left_count: usize = @intCast(left.list.length());
        const right_count: usize = @intCast(right.list.length());
        if (left_count != right_count) return fiber.conformError(left_count, right_count);
        if (left_count == 0) return false;
    } else if ((left == .list and left.list.length() == 0) or
        (right == .list and right.list.length() == 0)) return false;
    _ = (switch (operation) {
        inline else => |selected| scalarBinary(selected, left_first orelse left, right_first orelse right),
    }) catch |fault| return scalarFailure(fiber, fault, if (report == .indexed) 0 else null);
    return false;
}

fn rejectUnsupportedFlatUnary(
    fiber: *Fiber,
    operation: UnaryOp,
    operand: Value,
    report: FaultReport,
) MachineError!bool {
    const first = firstFlatElement(operand) orelse return false;
    _ = selectUnary(operation)(first) catch |fault|
        return scalarFailure(fiber, fault, if (report == .indexed) 0 else null);
    return false;
}

fn startNestedNumericBinary(
    fiber: *Fiber,
    operation: BinaryOp,
    left_item: Value,
    right_item: Value,
    root: ?*heap.OwnedValue,
    report: FaultReport,
) MachineError!?support.NestedOutcome {
    const left_leaf = leafNumber(left_item);
    const right_leaf = leafNumber(right_item);
    const left_scalar = scalarNumber(left_item);
    const right_scalar = scalarNumber(right_item);
    const shape: Shape = if (left_leaf != null and right_leaf != null)
        .leaf_leaf
    else if (left_leaf != null and right_scalar != null)
        .leaf_scalar
    else if (left_scalar != null and right_leaf != null)
        .scalar_leaf
    else
        return null;
    const length = try conformingLength(fiber, shape, left_item, right_item);
    if (length == 0) return null;
    const left_class = left_leaf orelse left_scalar.?;
    const right_class = right_leaf orelse right_scalar.?;
    const plan = NumericBinaryPlan.select(operation, left_class, right_class, shape) orelse return null;
    const data: *const NumericBinaryPlan.Data = @ptrCast(@alignCast(plan));
    return try data.startNested(fiber, .{ left_item, right_item }, root, report, length);
}

/// Starts the kernel for a typed leaf inside pervasion, or returns null when
/// the operands have no typed plan. `root`, when present, owns `left` and is
/// the operation's own operand, so its buffer may become the output. Every
/// other leaf is only borrowed from the structure being descended.
fn startNestedBinary(
    fiber: *Fiber,
    operation: BinaryOp,
    left: Value,
    right: Value,
    root: ?*heap.OwnedValue,
    report: FaultReport,
) MachineError!?support.NestedOutcome {
    if (try startNestedNumericBinary(fiber, operation, left, right, root, report)) |typed| return typed;
    _ = try rejectUnsupportedFlatBinary(fiber, operation, left, right, report);
    return null;
}

const RunUnary = *const fn (*Fiber, [1]*heap.OwnedValue, UnaryParams, usize) MachineError!void;
const NestedUnary = *const fn (*Fiber, [1]Value, ?*heap.OwnedValue, UnaryParams, usize) MachineError!support.NestedOutcome;

/// A unary plan. A fixed pair of operation and class binds the loop and its
/// output representation. Top-level and nested operations share the plan.
const NumericUnaryPlan = opaque {
    const Data = struct {
        input: Number,
        out: Number,
        run: RunUnary,
        nested: NestedUnary,
        chunk: UnaryChunk,

        /// Runs the operation inline or as a driver.
        fn start(self: *const Data, fiber: *Fiber, owners: [1]*heap.OwnedValue, report: FaultReport, length: usize) MachineError!void {
            return self.run(fiber, owners, .{ .report = report, .chunk = self.chunk }, length);
        }

        /// Runs the operation for a leaf inside pervasion.
        fn startNested(self: *const Data, fiber: *Fiber, operands: [1]Value, root: ?*heap.OwnedValue, report: FaultReport, length: usize) MachineError!support.NestedOutcome {
            return self.nested(fiber, operands, root, .{ .report = report, .chunk = self.chunk }, length);
        }
    };

    fn select(operation: UnaryOp, input: Number) *const NumericUnaryPlan {
        return switch (operation) {
            inline else => |selected| blk: {
                inline for (number_classes) |candidate| {
                    if (candidate == input) {
                        const out = comptime unaryResult(selected, candidate);
                        const data = comptime Data{
                            .input = candidate,
                            .out = out,
                            .run = UnaryKernel(out).run,
                            .nested = UnaryKernel(out).nested,
                            .chunk = @ptrCast(&unaryKernel(selected, candidate).chunk),
                        };
                        break :blk @ptrCast(&data);
                    }
                }
                unreachable;
            },
        };
    }
};

fn startNestedUnary(
    fiber: *Fiber,
    operation: UnaryOp,
    operand: Value,
    report: FaultReport,
) MachineError!?support.NestedOutcome {
    const class = leafNumber(operand) orelse {
        _ = try rejectUnsupportedFlatUnary(fiber, operation, operand, report);
        return null;
    };
    const length: usize = @intCast(operand.list.length());
    if (length == 0) return null;
    const data: *const NumericUnaryPlan.Data = @ptrCast(@alignCast(NumericUnaryPlan.select(operation, class)));
    return try data.startNested(fiber, .{operand}, null, report, length);
}

/// Runs a numeric binary operation through its plan's kernel, inline or as a
/// driver, and returns whether it did. The function classifies the operands
/// exactly as the numeric builder does, so a pair that it declines reaches the
/// builder unchanged.
fn startNumericBinary(
    fiber: *Fiber,
    operation: BinaryOp,
    left: *heap.OwnedValue,
    right: *heap.OwnedValue,
    report: FaultReport,
) MachineError!bool {
    const left_item = left.borrow();
    const right_item = right.borrow();
    const left_leaf = leafNumber(left_item);
    const right_leaf = leafNumber(right_item);
    const shape: Shape = if (left_leaf != null and right_leaf != null)
        .leaf_leaf
    else if (left_leaf != null and scalarNumber(right_item) != null)
        .leaf_scalar
    else if (right_leaf != null and scalarNumber(left_item) != null)
        .scalar_leaf
    else
        return false;
    const length = try conformingLength(fiber, shape, left_item, right_item);
    if (length == 0) return false;
    const plan = NumericBinaryPlan.select(
        operation,
        left_leaf orelse scalarNumber(left_item).?,
        right_leaf orelse scalarNumber(right_item).?,
        shape,
    ) orelse return false;
    const data: *const NumericBinaryPlan.Data = @ptrCast(@alignCast(plan));
    try data.start(fiber, .{ left, right }, report, length);
    return true;
}

/// Dispatches one binary operation to a typed kernel. Returns false, without
/// consuming anything, when the operand shapes belong to the generic path.
fn startTypedBinary(
    fiber: *Fiber,
    operation: BinaryOp,
    left: *heap.OwnedValue,
    right: *heap.OwnedValue,
    report: FaultReport,
) MachineError!bool {
    if (try startNumericBinary(fiber, operation, left, right, report)) return true;
    // The generic path chooses the representation of an empty result, and it
    // also handles a pair that no plan accepts.
    _ = try rejectUnsupportedFlatBinary(fiber, operation, left.borrow(), right.borrow(), report);
    return false;
}

fn startTypedUnary(
    fiber: *Fiber,
    operation: UnaryOp,
    operand: *heap.OwnedValue,
    report: FaultReport,
) MachineError!bool {
    const item = operand.borrow();
    const class = leafNumber(item) orelse
        return rejectUnsupportedFlatUnary(fiber, operation, item, report);
    const length: usize = @intCast(item.list.length());
    if (length == 0) return false;
    const data: *const NumericUnaryPlan.Data = @ptrCast(@alignCast(NumericUnaryPlan.select(operation, class)));
    try data.start(fiber, .{operand}, report, length);
    return true;
}

/// The entry points for recognized idioms.
///
/// A guarded `each` or `zip-with` over numeric leaves *is* pervasion: the
/// elements are atoms, so applying the scalar operation to each element and
/// pervading over the leaf are the same computation. These entries let the
/// recognizer reach the typed loop instead of keeping a second implementation.
/// They report faults without a list index, because the combinator that they
/// replace applies its quotation to one element at a time, so its fault has
/// no list position.
pub const IdiomStart = struct {
    pub const Unary = *const fn (*Fiber, *heap.OwnedValue) MachineError!void;
    pub const Binary = *const fn (*Fiber, *heap.OwnedValue, *heap.OwnedValue) MachineError!void;
};

/// A quotation compiled to a straight-line scalar function of one or two
/// inputs. The function computes what calling the quotation on atoms computes,
/// without the interpreter. The compiler resolved the stack words when it
/// compiled the quotation, so only operations remain, in the quotation's own
/// order, and each operation reads the registers that the compiler assigned.
/// The inputs occupy the first registers, followed by constants and results
/// in the order the quotation created them.
pub const ScalarProgram = struct {
    pub const max_instructions = 16;
    pub const max_registers = 32;
    pub const Register = u8;

    pub const Instruction = struct {
        operation: union(enum) { unary: UnaryOp, binary: BinaryOp },
        left: Register,
        right: Register = 0,
        destination: Register,
        /// The word, the quotation it was written in, and its position in
        /// that quotation, which a fault reports. The quotation is the
        /// compiled one or a literal inside it, so the held phrase keeps it
        /// alive.
        word: u32,
        code: *value.ListHandle,
        index: u32,
    };

    inputs: u8,
    registers: u8,
    // SAFETY: only the first `constant_count` constants are read.
    constants: [max_registers]struct { register: Register, value: Value } = undefined,
    constant_count: u8 = 0,
    // SAFETY: only the first `len` instructions are read.
    instructions: [max_instructions]Instruction = undefined,
    len: u8 = 0,
    result: Register = 0,

    /// Loads the constants into their registers. Inputs and results are
    /// written before they are read, so they need no initialization.
    fn load(self: *const ScalarProgram, registers: *[max_registers]Value) void {
        for (self.constants[0..self.constant_count]) |constant| registers[constant.register] = constant.value;
    }

    /// Runs every instruction over `registers`. On a fault, the function
    /// stores the position of the faulting instruction in `failed`.
    fn run(self: *const ScalarProgram, registers: *[max_registers]Value, failed: *u8) ScalarError!Value {
        for (self.instructions[0..self.len], 0..) |instruction, position| {
            registers[instruction.destination] = (switch (instruction.operation) {
                .unary => |operation| switch (operation) {
                    inline else => |selected| scalarUnary(selected, registers[instruction.left]),
                },
                .binary => |operation| switch (operation) {
                    inline else => |selected| scalarBinary(selected, registers[instruction.left], registers[instruction.right]),
                },
            }) catch |fault| {
                failed.* = @intCast(position);
                return fault;
            };
        }
        return registers[self.result];
    }
};

/// Whether `operand` can be an input to a scalar program: a numeric or char
/// atom, or a nonempty numeric or char leaf. Every numeric word reads a char
/// as its codepoint, so a char is an integer to every instruction.
fn programOperand(operand: Value) bool {
    return switch (operand) {
        .int, .float, .char => true,
        .list => |header| header.length() != 0 and switch (header.kind()) {
            .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => true,
            else => false,
        },
        else => false,
    };
}

/// Whether a program over these operands runs as one kernel. Every operand
/// must be a `programOperand`, at least one must be a leaf, and all leaves
/// must have the same length. Any other operands take the generic path.
pub fn programCandidate(operands: []const Value) bool {
    var length: ?usize = null;
    for (operands) |operand| {
        if (!programOperand(operand)) return false;
        if (operand != .list) continue;
        const count: usize = @intCast(operand.list.length());
        if (length) |expected| if (expected != count) return false;
        length = count;
    }
    return length != null;
}

/// Runs a program once per element of its list operands, as calling the
/// quotation per element would. Each element passes through every instruction
/// before the next element starts, so the first fault is the one that this
/// order reaches, and its own word reports it. An atom operand is the same at
/// every element. The quotation is held as an operand so that the fault report
/// can refer to it.
pub fn startProgramEach(fiber: *Fiber, input: *heap.OwnedValue, phrase: *heap.OwnedValue, program: ScalarProgram) MachineError!void {
    const count: usize = @intCast(input.borrow().list.length());
    return startProgram(1, fiber, .{ input, phrase }, &program, count);
}

/// Copies `program` to the heap and returns the copy. A program is too large
/// to move by value inside a driver, so the kernel's output owns this copy
/// from `prepare` onward.
fn ownProgram(fiber: *Fiber, program: ScalarProgram) error{OutOfMemory}!*ScalarProgram {
    const owned = try fiber.allocator.create(ScalarProgram);
    owned.* = program;
    return owned;
}

pub fn startProgramZip(
    fiber: *Fiber,
    left: *heap.OwnedValue,
    right: *heap.OwnedValue,
    phrase: *heap.OwnedValue,
    program: ScalarProgram,
) MachineError!void {
    const count: usize = @intCast(if (left.borrow() == .list) left.borrow().list.length() else right.borrow().list.length());
    return startProgram(2, fiber, .{ left, right, phrase }, &program, count);
}

/// Runs `program` over its inputs. The last owner is the code that the
/// program was compiled from. When each register of the program keeps one
/// class, the program writes its result leaf one block at a time. Otherwise it
/// computes element by element.
fn startProgram(
    comptime inputs: usize,
    fiber: *Fiber,
    owners: [inputs + 1]*heap.OwnedValue,
    program: *const ScalarProgram,
    length: usize,
) MachineError!void {
    // SAFETY: every operand is set below.
    var operands: [inputs]Value = undefined;
    for (&operands, owners[0..inputs]) |*operand, owner| operand.* = owner.borrow();
    const classes = programClasses(program, &operands) orelse
        return support.Kernel(ProgramValuesKernel(inputs)).run(fiber, owners, program, length);
    return switch (classes[program.result]) {
        .integer => support.Kernel(ProgramLeafKernel(inputs, .leaf_i64)).run(fiber, owners, program, length),
        .real => support.Kernel(ProgramLeafKernel(inputs, .leaf_f64)).run(fiber, owners, program, length),
        .byte => support.Kernel(ProgramLeafKernel(inputs, .leaf_u8)).run(fiber, owners, program, length),
        .char1, .char2, .char4 => unreachable, // `programClasses` reads char inputs as ints.
    };
}

/// Returns which registers hold the same value at every position: the inputs
/// that are atoms, the constants, and every register computed only from those.
/// The other registers hold a run.
fn programScalars(program: *const ScalarProgram, operands: []const Value) [ScalarProgram.max_registers]bool {
    // SAFETY: inputs, constants, and every instruction's destination are set
    // below, which is every register the program reads.
    var scalar: [ScalarProgram.max_registers]bool = undefined;
    for (operands, 0..) |operand, input| scalar[input] = operand != .list;
    for (program.constants[0..program.constant_count]) |constant| scalar[constant.register] = true;
    for (program.instructions[0..program.len]) |instruction| {
        scalar[instruction.destination] = switch (instruction.operation) {
            .unary => scalar[instruction.left],
            .binary => scalar[instruction.left] and scalar[instruction.right],
        };
    }
    return scalar;
}

/// Returns the one class that each register holds for a whole run, derived
/// from the inputs' representations and each operation's result class.
/// Returns null when a result class depends on the values (a mixed `min` or
/// `max`), or when the result is a char that no instruction computed. A char
/// input is read as integers (`BlockPlan`). No instruction produces a char, so
/// only an input or a constant that passes through unchanged can leave a char
/// as the result.
fn programClasses(program: *const ScalarProgram, operands: []const Value) ?[ScalarProgram.max_registers]Number {
    if (programPassesChar(program, operands)) return null;
    const scalar = programScalars(program, operands);
    // SAFETY: as in `programScalars`.
    var classes: [ScalarProgram.max_registers]Number = undefined;
    for (operands, 0..) |operand, input| classes[input] = switch (blockNumber(operand)) {
        .char1, .char2, .char4 => .integer,
        else => |class| class,
    };
    for (program.constants[0..program.constant_count]) |constant| classes[constant.register] = blockNumber(constant.value);
    for (program.instructions[0..program.len]) |instruction| {
        const class = switch (instruction.operation) {
            .unary => |operation| blockUnaryResult(operation, classes[instruction.left]),
            .binary => |operation| blockBinaryResult(operation, classes[instruction.left], classes[instruction.right]) orelse return null,
        };
        classes[instruction.destination] = if (scalar[instruction.destination]) widened(class) else class;
    }
    return classes;
}

/// Whether the program's result is a char input or a char constant that no
/// instruction read into an integer.
fn programPassesChar(program: *const ScalarProgram, operands: []const Value) bool {
    if (program.result < operands.len) {
        const operand = operands[program.result];
        return operand == .char or (operand == .list and switch (operand.list.kind()) {
            .leaf_char1, .leaf_char2, .leaf_char4 => true,
            else => false,
        });
    }
    for (program.constants[0..program.constant_count]) |constant| {
        if (constant.register == program.result) return constant.value == .char;
    }
    return false;
}

fn programElement(operand: Value, index: usize) Value {
    if (operand != .list) return operand;
    return switch (operand.list.kind()) {
        .leaf_f64 => .{ .float = heap.leafElements(.leaf_f64, operand.list)[index] },
        .leaf_i64 => .{ .int = heap.leafElements(.leaf_i64, operand.list)[index] },
        .leaf_u8 => .{ .int = heap.leafElements(.leaf_u8, operand.list)[index] },
        .leaf_char1 => .{ .char = heap.chars8(operand.list)[index] },
        .leaf_char2 => .{ .char = heap.chars16(operand.list)[index] },
        .leaf_char4 => .{ .char = @intCast(heap.chars32(operand.list)[index]) },
        else => unreachable, // `programCandidate` admits numeric and char leaves only.
    };
}

/// One register of a program block: either a scalar that the whole block
/// shares, or the block's run of elements, by class.
const BlockValue = union(enum) {
    int_scalar: i64,
    real_scalar: f64,
    bytes: []const u8,
    ints: []const i64,
    reals: []const f64,

    fn of(item: Value) BlockValue {
        return switch (item) {
            .int => |integer| .{ .int_scalar = integer },
            .float => |number| .{ .real_scalar = number },
            .char => |codepoint| .{ .int_scalar = codepoint },
            else => unreachable, // A planned program holds numeric and char atoms only.
        };
    }

    fn isScalar(self: BlockValue) bool {
        return self == .int_scalar or self == .real_scalar;
    }

    fn boxed(self: BlockValue) Value {
        return switch (self) {
            .int_scalar => |integer| .{ .int = integer },
            .real_scalar => |number| .{ .float = number },
            .bytes, .ints, .reals => unreachable,
        };
    }

    fn class(comptime tag: std.meta.Tag(BlockValue)) Number {
        return switch (tag) {
            .bytes => .byte,
            .int_scalar, .ints => .integer,
            .real_scalar, .reals => .real,
        };
    }
};

/// Returns a program operand's class in a block: its leaf's class, or its
/// scalar class.
fn blockNumber(item: Value) Number {
    return (leafNumber(item) orelse scalarNumber(item)).?;
}

/// Returns the class that a scalar register holds, which is an integer or a
/// real. A 0/1 result that is a byte in a run is an integer scalar, as
/// `scalarBinary` returns it.
fn widened(class: Number) Number {
    return if (class == .byte) .integer else class;
}

/// Returns the class of a binary instruction's run. A run's class is the
/// class that the same operation gives outside a program, so a mask stays one
/// byte per position through a chain of instructions. Only a byte result reads
/// byte operands as bytes. Any other result reads them widened (`BlockPlan`).
fn blockBinaryResult(operation: BinaryOp, left: Number, right: Number) ?Number {
    @setEvalBranchQuota(100_000);
    return switch (operation) {
        inline else => |selected| switch (left) {
            inline .byte, .integer, .real => |left_class| switch (right) {
                inline .byte, .integer, .real => |right_class| comptime binaryResult(selected, left_class, right_class),
                .char1, .char2, .char4 => unreachable,
            },
            .char1, .char2, .char4 => unreachable,
        },
    };
}

fn blockUnaryResult(operation: UnaryOp, operand: Number) Number {
    return switch (operation) {
        inline else => |selected| switch (operand) {
            inline .byte, .integer, .real => |operand_class| comptime unaryResult(selected, operand_class),
            .char1, .char2, .char4 => unreachable,
        },
    };
}

/// Where one instruction's run is written: the destination register's run
/// for each class. The instruction's result class selects one of them.
const BlockRuns = struct {
    bytes: []u8,
    ints: []i64,
    reals: []f64,

    fn of(self: BlockRuns, comptime class: Number) []class.Element() {
        return switch (class) {
            .byte => self.bytes,
            .integer => self.ints,
            .real => self.reals,
            .char1, .char2, .char4 => unreachable,
        };
    }
};

/// Runs one binary instruction over a block into the run that its result
/// class writes, with the kernel that the operation and the operand classes
/// select. Returns true when a position faulted. At least one operand is a
/// run, and a byte run is an operand only of an instruction with a byte
/// result.
fn binaryBlock(operation: BinaryOp, left: BlockValue, right: BlockValue, runs: BlockRuns) bool {
    @setEvalBranchQuota(200_000);
    switch (operation) {
        inline else => |selected| switch (left) {
            inline else => |left_items, left_tag| switch (right) {
                inline else => |right_items, right_tag| {
                    const left_scalar = comptime left_tag == .int_scalar or left_tag == .real_scalar;
                    const right_scalar = comptime right_tag == .int_scalar or right_tag == .real_scalar;
                    const left_class = comptime BlockValue.class(left_tag);
                    const right_class = comptime BlockValue.class(right_tag);
                    const result = comptime binaryResult(selected, left_class, right_class);
                    const reads_bytes = comptime left_class == .byte or right_class == .byte;
                    if (comptime (left_scalar and right_scalar) or result == null or (reads_bytes and result.? != .byte)) unreachable else {
                        const shape: Shape = comptime if (left_scalar) .scalar_leaf else if (right_scalar) .leaf_scalar else .leaf_leaf;
                        const Kernel = binaryKernel(selected, left_class, right_class, shape);
                        return Kernel.runBlock(left_items, right_items, runs.of(result.?));
                    }
                },
            },
        },
    }
}

/// Runs one unary instruction over a block. See `binaryBlock`.
fn unaryBlock(operation: UnaryOp, operand: BlockValue, runs: BlockRuns) bool {
    @setEvalBranchQuota(100_000);
    switch (operation) {
        inline else => |selected| switch (operand) {
            inline .bytes, .ints, .reals => |items, tag| {
                const operand_class = comptime BlockValue.class(tag);
                const out = comptime unaryResult(selected, operand_class);
                if (comptime operand_class == .byte and out != .byte) unreachable else {
                    const Kernel = unaryKernel(selected, operand_class);
                    return Kernel.runBlock(items, runs.of(out));
                }
            },
            .int_scalar, .real_scalar => unreachable,
        },
    }
}

/// A program that runs one block at a time through the typed kernels. Every
/// register has one class for the whole run (`programClasses`). A register is
/// a scalar when everything it is computed from is a scalar, and a run
/// otherwise.
const BlockPlan = struct {
    allocator: std.mem.Allocator,
    /// Positions per block.
    block: usize,
    classes: [ScalarProgram.max_registers]Number,
    scalar: [ScalarProgram.max_registers]bool,
    /// Storage for each register's run: register `r` uses the slice that
    /// starts at `r * block`. A byte register's integer run holds its values
    /// widened, for an instruction whose result is not a byte.
    bytes: []u8,
    ints: []i64,
    reals: []f64,

    fn create(allocator: std.mem.Allocator, program: *const ScalarProgram, operands: []const Value, length: usize) error{OutOfMemory}!*BlockPlan {
        const block = @min(length, flat.block_size);
        const registers: usize = program.registers;
        const plan = try allocator.create(BlockPlan);
        errdefer allocator.destroy(plan);
        const bytes = try allocator.alloc(u8, registers * block);
        errdefer allocator.free(bytes);
        const ints = try allocator.alloc(i64, registers * block);
        errdefer allocator.free(ints);
        plan.* = .{
            .allocator = allocator,
            .block = block,
            .classes = programClasses(program, operands).?,
            .scalar = programScalars(program, operands),
            .bytes = bytes,
            .ints = ints,
            .reals = try allocator.alloc(f64, registers * block),
        };
        return plan;
    }

    fn destroy(self: *BlockPlan) void {
        self.allocator.free(self.bytes);
        self.allocator.free(self.ints);
        self.allocator.free(self.reals);
        self.allocator.destroy(self);
    }

    fn runInts(self: *const BlockPlan, register: usize, length: usize) []i64 {
        return self.ints[register * self.block ..][0..length];
    }

    fn runReals(self: *const BlockPlan, register: usize, length: usize) []f64 {
        return self.reals[register * self.block ..][0..length];
    }

    fn runBytes(self: *const BlockPlan, register: usize, length: usize) []u8 {
        return self.bytes[register * self.block ..][0..length];
    }

    fn widenedInput(self: *const BlockPlan, input: usize, items: anytype) BlockValue {
        const run = self.runInts(input, items.len);
        for (run, items) |*target, item| target.* = item;
        return .{ .ints = run };
    }

    /// Returns register `register` as an instruction with result class
    /// `result` reads it. For a byte result, a byte run is read as it is. For
    /// any other result, the byte run is widened into the register's integer
    /// run, once per block.
    fn reading(self: *const BlockPlan, views: []const BlockValue, wide: []bool, register: usize, result: Number) BlockValue {
        const view = views[register];
        if (view != .bytes or result == .byte) return view;
        const run = self.runInts(register, view.bytes.len);
        if (!wide[register]) {
            for (run, view.bytes) |*target, item| target.* = item;
            wide[register] = true;
        }
        return .{ .ints = run };
    }

    /// Computes positions `start..start + length` into `out`, which holds the
    /// result's positions for the block. Returns false when an instruction
    /// faulted anywhere in the block. In that case nothing is written to
    /// `out`, so an operand that shares storage with `out` stays intact for a
    /// replay.
    fn computeBlock(self: *BlockPlan, program: *const ScalarProgram, operands: []const Value, start: usize, length: usize, comptime Element: type, out: []Element) bool {
        // SAFETY: inputs and constants are set below, and every
        // instruction sets its destination before a later one reads it.
        var views: [ScalarProgram.max_registers]BlockValue = undefined;
        var wide: [ScalarProgram.max_registers]bool = @splat(false);
        for (operands, 0..) |operand, input| {
            views[input] = if (operand != .list) BlockValue.of(operand) else switch (operand.list.kind()) {
                .leaf_i64 => .{ .ints = heap.leafElements(.leaf_i64, operand.list)[start..][0..length] },
                .leaf_f64 => .{ .reals = heap.leafElements(.leaf_f64, operand.list)[start..][0..length] },
                .leaf_u8 => .{ .bytes = heap.leafElements(.leaf_u8, operand.list)[start..][0..length] },
                // A char run is read as its codepoints, which are widened
                // once per block into the input's integer run.
                .leaf_char1 => self.widenedInput(input, heap.chars8(operand.list)[start..][0..length]),
                .leaf_char2 => self.widenedInput(input, heap.chars16(operand.list)[start..][0..length]),
                .leaf_char4 => self.widenedInput(input, heap.chars32(operand.list)[start..][0..length]),
                else => unreachable, // `programCandidate` admits numeric and char leaves only.
            };
        }
        for (program.constants[0..program.constant_count]) |constant| views[constant.register] = BlockValue.of(constant.value);
        for (program.instructions[0..program.len]) |instruction| {
            const destination = instruction.destination;
            if (self.scalar[destination]) {
                const item = (switch (instruction.operation) {
                    .unary => |operation| switch (operation) {
                        inline else => |selected| scalarUnary(selected, views[instruction.left].boxed()),
                    },
                    .binary => |operation| switch (operation) {
                        inline else => |selected| scalarBinary(selected, views[instruction.left].boxed(), views[instruction.right].boxed()),
                    },
                }) catch return false;
                views[destination] = BlockValue.of(item);
                continue;
            }
            const class = self.classes[destination];
            const runs: BlockRuns = .{
                .bytes = self.runBytes(destination, length),
                .ints = self.runInts(destination, length),
                .reals = self.runReals(destination, length),
            };
            const faulted = switch (instruction.operation) {
                .unary => |operation| unaryBlock(operation, self.reading(&views, &wide, instruction.left, class), runs),
                .binary => |operation| binaryBlock(
                    operation,
                    self.reading(&views, &wide, instruction.left, class),
                    self.reading(&views, &wide, instruction.right, class),
                    runs,
                ),
            };
            if (faulted) return false;
            views[destination] = switch (class) {
                .byte => .{ .bytes = runs.bytes },
                .integer => .{ .ints = runs.ints },
                .real => .{ .reals = runs.reals },
                .char1, .char2, .char4 => unreachable,
            };
        }
        switch (views[program.result]) {
            .bytes => |items| if (Element == u8) @memcpy(out, items) else unreachable,
            .ints => |items| if (Element == i64) @memcpy(out, items) else unreachable,
            .reals => |items| if (Element == f64) @memcpy(out, items) else unreachable,
            .int_scalar => |integer| if (Element == i64) @memset(out, integer) else unreachable,
            .real_scalar => |number| if (Element == f64) @memset(out, number) else unreachable,
        }
        return true;
    }
};

/// Runs position `index` through the whole program, as the quotation would run
/// on that element. A fault is reported at once, at the faulting word's
/// position in the code that the program was compiled from, which is the last
/// operand.
fn programAt(
    comptime inputs: usize,
    program: *const ScalarProgram,
    registers: *[ScalarProgram.max_registers]Value,
    operands: [inputs + 1]Value,
    index: usize,
    fiber: *Fiber,
) MachineError!Value {
    inline for (0..inputs) |input| registers[input] = programElement(operands[input], index);
    var failed: u8 = 0;
    return program.run(registers, &failed) catch |fault|
        failProgram(fiber, program.instructions[failed], fault);
}

/// Returns the positions `0..inputs`, which are the inputs that a planned
/// program may write its result over. This is safe because a block's result
/// is stored only after its operands are read.
fn inputPositions(comptime inputs: usize) [inputs]usize {
    var positions: [inputs]usize = undefined;
    for (&positions, 0..) |*position, index| position.* = index;
    return positions;
}

/// Returns the kernel for a planned program. Each block is computed through
/// the typed kernels and stored into the result leaf, which may take over an
/// input's buffer. A block that faults is replayed element by element, and the
/// replay reaches the same first fault. The last operand is the code that the
/// program was compiled from, and a fault reports a position in that code.
fn ProgramLeafKernel(comptime inputs: usize, comptime kind: value.HeapKind) type {
    const Element = heap.LeafElement(kind);
    return struct {
        pub const arity = inputs + 1;
        /// The caller's program, read only by `prepare`, which copies it into
        /// the output.
        pub const Params = *const ScalarProgram;
        const positions = inputPositions(inputs);
        pub const result: support.ResultShape = .{ .kind = kind, .overwritable = &positions };
        const Leaf = support.LeafResult(kind);
        pub const Output = struct {
            allocator: std.mem.Allocator,
            leaf: Leaf,
            program: *ScalarProgram,
            plan: *BlockPlan,

            pub fn retire(self: *Output, releases: *heap.ReleaseDomain) void {
                self.leaf.retire(releases);
                self.release();
            }

            fn release(self: *Output) void {
                self.plan.destroy();
                self.allocator.destroy(self.program);
            }
        };

        pub fn leafResult(output: *Output) *Leaf {
            return &output.leaf;
        }

        pub fn prepare(fiber: *Fiber, operands: [arity]Value, borrowed: Params, length: usize, leaf: Leaf) error{OutOfMemory}!Output {
            const allocator = fiber.allocator;
            const program = try ownProgram(fiber, borrowed.*);
            errdefer allocator.destroy(program);
            return .{
                .allocator = allocator,
                .leaf = leaf,
                .program = program,
                .plan = try BlockPlan.create(allocator, program, operands[0..inputs], length),
            };
        }

        pub fn chunk(_: Params, operands: [arity]Value, output: *Output, range: flat.Chunk, fiber: *Fiber) MachineError!void {
            const program = output.program;
            const plan = output.plan;
            var start = range.start;
            while (start != range.end) {
                const length = @min(plan.block, range.end - start);
                const out = output.leaf.range(start, length);
                if (!plan.computeBlock(program, operands[0..inputs], start, length, Element, out)) {
                    // SAFETY: `load` fills the constants; inputs and results
                    // are written before they are read.
                    var registers: [ScalarProgram.max_registers]Value = undefined;
                    program.load(&registers);
                    for (out, start..) |*target, index| {
                        const item = try programAt(inputs, program, &registers, operands, index, fiber);
                        target.* = switch (Element) {
                            u8 => @intCast(item.int),
                            i64 => item.int,
                            f64 => item.float,
                            else => unreachable,
                        };
                    }
                }
                start += length;
            }
        }

        pub fn next(_: *Fiber, _: *Output) MachineError!?usize {
            return null;
        }

        pub fn finish(output: *Output) Value {
            const finished = output.leaf.finish();
            output.release();
            return finished;
        }
    };
}

/// Returns the kernel for a program that no plan covers. The kernel computes
/// the program element by element on atoms, and then writes the results in
/// the representation that their values profile to.
fn ProgramValuesKernel(comptime inputs: usize) type {
    return struct {
        pub const arity = inputs + 1;
        /// The caller's program, read only by `prepare`, which copies it into
        /// the output.
        pub const Params = *const ScalarProgram;
        pub const Output = struct {
            allocator: std.mem.Allocator,
            program: *ScalarProgram,
            results: []Value,
            profile: list.ListProfile = .{},
            builder: ?heap.AnyListBuilder = null,

            pub fn retire(self: *Output, releases: *heap.ReleaseDomain) void {
                if (self.builder) |*builder| builder.retirePartial(releases);
                self.release();
            }

            fn release(self: *Output) void {
                self.allocator.free(self.results);
                self.allocator.destroy(self.program);
            }
        };

        pub fn prepare(fiber: *Fiber, _: [arity]Value, borrowed: Params, length: usize) error{OutOfMemory}!Output {
            const allocator = fiber.allocator;
            const program = try ownProgram(fiber, borrowed.*);
            errdefer allocator.destroy(program);
            return .{
                .allocator = allocator,
                .program = program,
                .results = try allocator.alloc(Value, length),
            };
        }

        pub fn chunk(_: Params, operands: [arity]Value, output: *Output, range: flat.Chunk, fiber: *Fiber) MachineError!void {
            if (output.builder) |*builder| return builder.writeValues(range.start, output.results[range.start..range.end]);
            const program = output.program;
            // SAFETY: `load` fills the constants; inputs and results are
            // written before they are read.
            var registers: [ScalarProgram.max_registers]Value = undefined;
            program.load(&registers);
            var profile = output.profile;
            defer output.profile = profile;
            for (output.results[range.start..range.end], range.start..) |*target, index| {
                target.* = try programAt(inputs, program, &registers, operands, index, fiber);
                profile = profile.add(target.*);
            }
        }

        pub fn next(_: *Fiber, output: *Output) MachineError!?usize {
            if (output.builder != null) return null;
            const length = output.results.len;
            output.builder = try heap.AnyListBuilder.init(output.allocator, output.profile.heapKind(), length, length);
            // A generic builder counts the values written into it, so its length
            // starts at zero.
            if (output.builder.? == .generic) output.builder.?.generic.setLen(0);
            return length;
        }

        pub fn finish(output: *Output) Value {
            const header = output.builder.?.finish();
            output.release();
            return .{ .list = header };
        }
    };
}

/// Whether a two-input program can reduce `input` from `initial`, or from the
/// list's own first element when `initial` is null. This requires a numeric
/// or char leaf and a numeric or char seed.
pub fn programReduceCandidate(input: Value, initial: ?Value) bool {
    if (!programOperand(input) or input != .list) return false;
    const seed = initial orelse return true;
    return seed == .int or seed == .float or seed == .char;
}

/// Runs a two-input program as `fold`, `fold1`, or `scan` runs its quotation.
/// Input 0 is the accumulator, and input 1 is the element. The elements are
/// processed strictly in order, so the first fault is the one that the generic
/// path reaches. A null `initial` starts from the list's first element.
pub fn startProgramReduce(
    fiber: *Fiber,
    input: *heap.OwnedValue,
    phrase: *heap.OwnedValue,
    program: ScalarProgram,
    initial: ?Value,
    scan: bool,
) MachineError!void {
    const count: usize = @intCast(input.borrow().list.length());
    const start: usize = if (initial == null) 1 else 0;
    const params: ProgramReduceParams = .{
        .program = try ownProgram(fiber, program),
        .initial = initial orelse programElement(input.borrow(), 0),
        .start = start,
    };
    if (scan) return support.Kernel(ProgramReduceKernel(true)).run(fiber, .{ input, phrase }, params, count - start);
    return support.Kernel(ProgramReduceKernel(false)).run(fiber, .{ input, phrase }, params, count - start);
}

const ProgramReduceParams = struct {
    /// The program, which the output owns from `prepare` onward.
    program: *ScalarProgram,
    initial: Value,
    /// The list index that position 0 reads.
    start: usize,
};

fn ProgramReduceKernel(comptime scan: bool) type {
    return struct {
        pub const arity = 2;
        pub const Params = ProgramReduceParams;
        pub const Output = struct {
            allocator: std.mem.Allocator,
            program: *ScalarProgram,
            accumulator: Value,
            /// The accumulators of `scan`, and then the list that they
            /// become.
            results: []Value,
            profile: list.ListProfile = .{},
            builder: ?heap.AnyListBuilder = null,

            pub fn retire(self: *Output, releases: *heap.ReleaseDomain) void {
                if (self.builder) |*builder| builder.retirePartial(releases);
                self.release();
            }

            fn release(self: *Output) void {
                self.allocator.free(self.results);
                self.allocator.destroy(self.program);
            }
        };

        pub fn prepare(fiber: *Fiber, _: [2]Value, params: Params, length: usize) error{OutOfMemory}!Output {
            const allocator = fiber.allocator;
            errdefer allocator.destroy(params.program);
            return .{
                .allocator = allocator,
                .program = params.program,
                .accumulator = params.initial,
                .results = try allocator.alloc(Value, if (scan) length else 0),
            };
        }

        pub fn chunk(params: Params, operands: [2]Value, output: *Output, range: flat.Chunk, fiber: *Fiber) MachineError!void {
            if (output.builder) |*builder| return builder.writeValues(range.start, output.results[range.start..range.end]);
            const program = output.program;
            // SAFETY: `load` fills the constants; inputs and results are
            // written before they are read.
            var registers: [ScalarProgram.max_registers]Value = undefined;
            program.load(&registers);
            var accumulator = output.accumulator;
            var profile = output.profile;
            defer output.accumulator = accumulator;
            for (range.start..range.end) |position| {
                registers[0] = accumulator;
                registers[1] = programElement(operands[0], params.start + position);
                var failed: u8 = 0;
                accumulator = program.run(&registers, &failed) catch |fault|
                    return failProgram(fiber, program.instructions[failed], fault);
                if (scan) {
                    output.results[position] = accumulator;
                    profile = profile.add(accumulator);
                }
            }
            output.profile = profile;
        }

        pub fn next(_: *Fiber, output: *Output) MachineError!?usize {
            if (!scan or output.builder != null) return null;
            const length = output.results.len;
            output.builder = try heap.AnyListBuilder.init(output.allocator, output.profile.heapKind(), length, length);
            // A generic builder counts the values written into it, so its length
            // starts at zero.
            if (output.builder.? == .generic) output.builder.?.generic.setLen(0);
            return length;
        }

        pub fn finish(output: *Output) Value {
            const result: Value = if (scan) .{ .list = output.builder.?.finish() } else output.accumulator;
            output.release();
            return result;
        }
    };
}

/// Reports a program's fault as the faulting word would report it: with that
/// word active, at its position in the code, and with the shared scalar
/// diagnostic.
fn failProgram(fiber: *Fiber, instruction: ScalarProgram.Instruction, fault: ScalarError) MachineError {
    @setEvalBranchQuota(10_000);
    fiber.active_word = .plain(instruction.word);
    const failure = scalarFailure(fiber, fault, null);
    fiber.setFailureSite(instruction.code, instruction.index);
    return failure;
}

/// Returns the idiom entry for a unary operation. The caller has already
/// checked the operands with the matching candidate predicate, so the entry
/// asserts that the typed start succeeds. A check and a dispatch that could
/// disagree would be a second, silent classification.
pub fn idiomUnaryStart(operation: UnaryOp) IdiomStart.Unary {
    return switch (operation) {
        inline else => |selected| struct {
            fn run(fiber: *Fiber, operand: *heap.OwnedValue) MachineError!void {
                const started = try startTypedUnary(fiber, selected, operand, .unindexed);
                std.debug.assert(started);
            }
        }.run,
    };
}

pub fn idiomBinaryStart(operation: BinaryOp) IdiomStart.Binary {
    return switch (operation) {
        inline else => |selected| struct {
            fn run(
                fiber: *Fiber,
                left: *heap.OwnedValue,
                right: *heap.OwnedValue,
            ) MachineError!void {
                const started = try startTypedBinary(fiber, selected, left, right, .unindexed);
                std.debug.assert(started);
            }
        }.run,
    };
}

/// Whether the typed path would take this operand shape. The recognizer calls
/// this function before it consumes its stack values, so a shape that belongs
/// to the generic path reaches the existing driver with the stack unchanged.
pub fn typedUnaryCandidate(operand: Value) bool {
    if (operand != .list or operand.list.length() == 0) return false;
    return operand.list.kind() != .generic_spine;
}

/// Whether the typed path applies to a recognized idiom with a captured
/// constant. The constant pairs with each element, so the typed path applies
/// only when the constant is a numeric atom. A list constant would be
/// broadcast per element into a nested result, which is a different
/// computation from an elementwise pass.
pub fn typedConstantCandidate(operation: BinaryOp, input: Value, constant: Value, constant_left: bool) bool {
    if (constant == .list or constant == .dict or constant == .task or constant == .address) return false;
    if (constant_left) return typedBinaryCandidate(operation, constant, input);
    return typedBinaryCandidate(operation, input, constant);
}

pub fn typedBinaryCandidate(operation: BinaryOp, left: Value, right: Value) bool {
    @setEvalBranchQuota(10_000);
    const left_leaf = leafNumber(left);
    const right_leaf = leafNumber(right);
    const left_flat = left == .list and left.list.kind() != .generic_spine;
    const right_flat = right == .list and right.list.kind() != .generic_spine;
    if (!left_flat and !right_flat) return false;
    if ((left == .list and !left_flat) or (right == .list and !right_flat) or
        left == .dict or right == .dict or left == .task or right == .task or
        left == .address or right == .address) return false;
    const length: usize = if (left_flat) @intCast(left.list.length()) else @intCast(right.list.length());
    if (length == 0) return false;
    // The only successful flat result that has no single representation is a
    // mixed numeric `min` or `max`, which stays on the generic path. Every
    // other non-numeric combination faults at its first element.
    if (left_leaf != null and right_leaf != null and left_leaf.? != right_leaf.? and
        (operation == .min or operation == .max)) return false;
    const left_class = left_leaf orelse scalarNumber(left);
    const right_class = right_leaf orelse scalarNumber(right);
    if (left_class == null or right_class == null) return true;
    // Both paths report a conformance mismatch in the same way, so the typed
    // path may report it.
    var result_known = false;
    inline for (number_classes) |candidate_left| {
        inline for (number_classes) |candidate_right| {
            if (candidate_left == left_class.? and candidate_right == right_class.?) {
                switch (operation) {
                    inline else => |selected| {
                        result_known = comptime binaryResult(selected, candidate_left, candidate_right) != null;
                    },
                }
            }
        }
    }
    return result_known;
}

/// The accumulator of a typed sequential reduction.
///
/// `fold` and `scan` over a numeric leaf are unboxed but strictly sequential.
/// Each step consumes the previous accumulator, so the loop may not be
/// reordered, blocked out of order, or reassociated. As a result, float sums
/// stay bit-identical to the generic path by construction, not by a rule that
/// the code must follow. The accumulator's class must reach a fixed point
/// after at most one scalar step. That step keeps the original seed's
/// semantics, and afterwards the kernel holds only a stable accumulator and
/// needs one monomorphic loop.
const TypedAccumulator = union(enum) {
    integer: i64,
    real: f64,
};

/// What a sequential reduction's kernel needs besides its list: the seed, and
/// the list index at which the reduction starts.
const ReduceParams = struct {
    initial: Value,
    cursor_start: usize,
};

/// A sequential reduction's result while it is built: the accumulator and,
/// for `scan`, the sequence of accumulators. Position 0 of the kernel is list
/// index `base`.
const ReduceOutput = struct {
    accumulator: TypedAccumulator,
    /// Present for `scan`, whose result is the sequence of accumulators.
    scan: ?KernelOutput,
    base: usize,

    pub fn retire(self: *ReduceOutput, releases: *heap.ReleaseDomain) void {
        if (self.scan) |*output| output.retire(releases);
        self.scan = null;
    }
};

const RunReduce = *const fn (*Fiber, [1]*heap.OwnedValue, ReduceKernelParams, usize) MachineError!void;

fn integralComparison(comptime operation: BinaryOp, a: i64, b: i64) i64 {
    return @intFromBool(switch (operation) {
        .eq => a == b,
        .ne => a != b,
        .lt => a < b,
        .gt => a > b,
        .le => a <= b,
        .ge => a >= b,
        else => unreachable,
    });
}

/// Returns the class in which a scan stores its accumulators. A scalar
/// accumulator is an integer or a real. However, when an operation's result is
/// 0 or 1, every accumulator is such a result, so the scan is a mask and is
/// stored as one: one byte per position, as the operation's own result over a
/// list is.
fn scanClass(comptime operation: BinaryOp, comptime accumulator_class: Number, comptime element_class: Number) Number {
    return if (binaryResult(operation, accumulator_class, element_class).? == .byte) .byte else accumulator_class;
}

fn reduceKernel(
    comptime operation: BinaryOp,
    comptime accumulator_class: Number,
    comptime element_class: Number,
    comptime scan: bool,
) type {
    const stored_class = comptime scanClass(operation, accumulator_class, element_class);
    const Staging = flat.Block(stored_class.Element());
    return struct {
        fn accumulated(output: *const ReduceOutput) accumulator_class.Element() {
            return switch (accumulator_class) {
                .byte, .char1, .char2, .char4 => unreachable,
                .integer => output.accumulator.integer,
                .real => output.accumulator.real,
            };
        }

        fn store(output: *ReduceOutput, element: accumulator_class.Element()) void {
            output.accumulator = switch (accumulator_class) {
                .byte, .char1, .char2, .char4 => unreachable,
                .integer => .{ .integer = element },
                .real => .{ .real = element },
            };
        }

        /// Whether the reduction can run a block unchecked. Float `+`, `-`,
        /// and `*` fault only on a NaN result, and once a NaN appears, the
        /// result stays NaN through them. A block whose unchecked result is
        /// not NaN therefore had no faulting step, so it pays one test instead
        /// of one per element. Infinities pass through. A block whose result
        /// is NaN replays through the checked scalar operation to report the
        /// fault where it happened.
        const unchecked = accumulator_class == .real and
            (operation == .add or operation == .sub or operation == .mul);

        /// Whether the reduction compares two integers. Such a comparison
        /// cannot fault, and it uses the machine's own comparison, which the
        /// typed comparison loops already rely on. The scalar comparison would
        /// cost one call per element.
        const compares_ints = accumulator_class == .integer and element_class != .real and switch (operation) {
            .eq, .ne, .lt, .gt, .le, .ge => true,
            else => false,
        };

        /// Whether the reduction folds `and` or `or` over integers. Such a fold
        /// faults only on a value that is neither 0 nor 1, and its result over
        /// valid values is their minimum or maximum. A block's extremes
        /// therefore decide both questions in one pass, with no dependence
        /// between elements. A block that holds any other value replays
        /// through the scalar operation, so that it faults where the scalar
        /// operation would.
        const folds_booleans = !scan and accumulator_class == .integer and
            (element_class == .byte or element_class == .integer) and
            (operation == .and_word or operation == .or_word);

        fn booleanBlock(accumulator: i64, items: []const element_class.Element()) ?i64 {
            if (accumulator != 0 and accumulator != 1) return null;
            const Element = element_class.Element();
            const lanes = comptime std.simd.suggestVectorLength(Element) orelse 1;
            const Lanes = @Vector(lanes, Element);
            var lows: Lanes = @splat(1);
            var highs: Lanes = @splat(0);
            var index: usize = 0;
            while (index + lanes <= items.len) : (index += lanes) {
                const run: Lanes = items[index..][0..lanes].*;
                lows = @min(lows, run);
                highs = @max(highs, run);
            }
            var low = @reduce(.Min, lows);
            var high = @reduce(.Max, highs);
            for (items[index..]) |item| {
                low = @min(low, item);
                high = @max(high, item);
            }
            if (low < 0 or high > 1) return null;
            return if (operation == .and_word) accumulator & low else accumulator | high;
        }

        /// Whether the reduction is `max` or `min` of integers, or of floats.
        /// Such a reduction cannot fault, and the scalar operation keeps the
        /// accumulator unless the element is strictly beyond it. The scalar
        /// ordering costs one out-of-line call per element, which measured as
        /// nearly all of these reductions' cost.
        const extremes = (operation == .max or operation == .min) and
            ((accumulator_class == .integer and (element_class == .integer or element_class == .byte)) or
                (accumulator_class == .real and element_class == .real));

        /// Returns an integer fold's extreme over a block, one vector at a
        /// time. The order of evaluation does not matter, because the extreme
        /// of integers is the same whichever equal element supplies it.
        fn extremeBlock(accumulator: i64, items: []const element_class.Element()) i64 {
            const Element = element_class.Element();
            const lanes = comptime std.simd.suggestVectorLength(Element) orelse 1;
            const Lanes = @Vector(lanes, Element);
            const group = lanes * 4;
            var result = accumulator;
            var index: usize = 0;
            if (items.len >= group) {
                var best: [4]Lanes = undefined;
                inline for (0..4) |member| best[member] = items[member * lanes ..][0..lanes].*;
                index = group;
                while (index + group <= items.len) : (index += group) {
                    inline for (0..4) |member| {
                        const run: Lanes = items[index + member * lanes ..][0..lanes].*;
                        best[member] = if (operation == .max) @max(best[member], run) else @min(best[member], run);
                    }
                }
                const merged = if (operation == .max)
                    @max(@max(best[0], best[1]), @max(best[2], best[3]))
                else
                    @min(@min(best[0], best[1]), @min(best[2], best[3]));
                const extreme: i64 = if (operation == .max) @reduce(.Max, merged) else @reduce(.Min, merged);
                result = if (operation == .max) @max(result, extreme) else @min(result, extreme);
            }
            for (items[index..]) |item| {
                result = if (operation == .max) @max(result, item) else @min(result, item);
            }
            return result;
        }

        /// Whether the reduction is a scan of `not=` over 0s and 1s. Starting
        /// from 0 or 1, such a scan computes a running parity, and
        /// `parityBlock` handles eight positions in one step. Within a 64-bit
        /// word, three shifted XORs make each byte the XOR of itself and every
        /// byte before it, and the parity carried in from earlier positions
        /// then flips them all. A block that holds any other value, or a start
        /// that is neither 0 nor 1, takes the loop below, where `not=` is a
        /// comparison and not an XOR.
        const scans_parity = scan and operation == .ne and accumulator_class == .integer and element_class == .byte;

        fn parityBlock(start: i64, items: []const u8, out: []u8) ?i64 {
            if (start != 0 and start != 1) return null;
            const every: u64 = 0x0101010101010101;
            var parity: u64 = @intCast(start);
            var index: usize = 0;
            while (index + 8 <= items.len) : (index += 8) {
                var word = std.mem.readInt(u64, items[index..][0..8], .little);
                if (word & ~every != 0) return null;
                word ^= word << 8;
                word ^= word << 16;
                word ^= word << 32;
                word ^= parity * every;
                std.mem.writeInt(u64, out[index..][0..8], word, .little);
                parity = word >> 56;
            }
            for (items[index..], out[index..]) |item, *target| {
                if (item > 1) return null;
                parity ^= item;
                target.* = @intCast(parity);
            }
            return @intCast(parity);
        }

        fn uncheckedBlock(output: *ReduceOutput, elements: []const element_class.Element(), piece: flat.Chunk, block: *Staging) bool {
            var accumulator = accumulated(output);
            for (piece.start..piece.end) |index| {
                const element: f64 = switch (element_class) {
                    .byte, .char1, .char2, .char4, .integer => @floatFromInt(elements[index]),
                    .real => elements[index],
                };
                accumulator = switch (operation) {
                    .add => accumulator + element,
                    .sub => accumulator - element,
                    .mul => accumulator * element,
                    else => unreachable,
                };
                if (scan) block.items[index - piece.start] = accumulator;
            }
            if (std.math.isNan(accumulator)) return false;
            store(output, accumulator);
            if (scan) block.len = piece.len();
            return true;
        }

        /// Folds list indices `range` into the accumulator, in order.
        fn accumulate(output: *ReduceOutput, elements: []const element_class.Element(), range: flat.Chunk, fiber: *Fiber) MachineError!void {
            var block = Staging.init();
            var offset: usize = 0;
            while (offset != range.len()) {
                const piece = flat.blockRange(range, offset);
                block.reset();
                if (unchecked and uncheckedBlock(output, elements, piece, &block)) {
                    if (scan) output.scan.?.leaf(stored_class).store(piece.start, block.written());
                    offset += piece.len();
                    continue;
                }
                if (scans_parity) if (parityBlock(accumulated(output), elements[piece.start..piece.end], block.items[0..piece.len()])) |parity| {
                    store(output, parity);
                    block.len = piece.len();
                    output.scan.?.leaf(stored_class).store(piece.start, block.written());
                    offset += piece.len();
                    continue;
                };
                if (folds_booleans) if (booleanBlock(accumulated(output), elements[piece.start..piece.end])) |folded| {
                    store(output, folded);
                    offset += piece.len();
                    continue;
                };
                // The accumulator stays in a local variable for the block.
                // `output` is reached through a pointer that the compiler
                // cannot prove distinct from `elements`, so updating the
                // accumulator there would store and reload it on every
                // element.
                var accumulator = accumulated(output);
                if (extremes and !scan and accumulator_class == .integer) {
                    accumulator = extremeBlock(accumulator, elements[piece.start..piece.end]);
                } else if (extremes) {
                    for (piece.start..piece.end) |index| {
                        const element: accumulator_class.Element() = elements[index];
                        const past = if (operation == .max) element > accumulator else element < accumulator;
                        if (past) accumulator = element;
                        if (scan) block.items[index - piece.start] = accumulator;
                    }
                } else if (compares_ints) {
                    for (piece.start..piece.end) |index| {
                        accumulator = integralComparison(operation, accumulator, elements[index]);
                        if (scan) block.items[index - piece.start] = @intCast(accumulator);
                    }
                } else for (piece.start..piece.end) |index| {
                    // Both operand tags are known at compile time here, so
                    // inlining the scalar operation lets its type dispatch
                    // fold away, and only the checked arithmetic remains in the
                    // loop. An out-of-line call boxed and dispatched every
                    // element again, and it was most of a float reduction's
                    // cost.
                    const next = @call(.always_inline, scalarBinary, .{
                        operation,
                        accumulator_class.boxed(accumulator),
                        element_class.boxed(elements[index]),
                    }) catch |fault| {
                        // In a sequential fold, the first fault is the reported
                        // fault, because no later element's result could
                        // precede it. The failure is therefore reported where it
                        // happened. A recognized combinator's fault has no list
                        // index, exactly as the per-element path reported it.
                        const diagnostic = scalarDiagnostic(fault);
                        return fiber.fail(diagnostic.kind, diagnostic.message);
                    };
                    accumulator = accumulator_class.unboxed(next);
                    if (scan) block.items[index - piece.start] = if (stored_class == .byte) @intCast(accumulator) else accumulator;
                }
                store(output, accumulator);
                if (scan) {
                    block.len = piece.len();
                    output.scan.?.leaf(stored_class).store(piece.start, block.written());
                }
                offset += piece.len();
            }
        }

        /// Runs the reduction's loop over these classes. `ReduceKernel` calls
        /// this function. The kernel's positions are the list indices after
        /// the seed.
        fn chunk(operands: [1]Value, output: *ReduceOutput, range: flat.Chunk, fiber: *Fiber) MachineError!void {
            return accumulate(
                output,
                heap.leafElements(element_class.kind(), operands[0].list),
                .{ .start = output.base + range.start, .end = output.base + range.end },
                fiber,
            );
        }
    };
}

/// One reduction's loop over one accumulator class and one element class.
/// See `ReduceKernel`.
const ReduceChunk = *const fn ([1]Value, *ReduceOutput, flat.Chunk, *Fiber) MachineError!void;

/// The values that a reduction kernel runs with: the caller's seed and start,
/// the operation's scalar step for a seed that changes class, and the plan's
/// loop.
const ReduceKernelParams = struct {
    reduce: ReduceParams,
    step: ScalarBinary,
    chunk: ReduceChunk,
};

/// Returns the `support.Kernel` of every sequential reduction with this
/// accumulator class and form. See `BinaryKernel`. A seed that changes class
/// takes one scalar step with the first remaining element before the loop
/// starts.
fn ReduceKernel(comptime accumulator_class: Number, comptime stored_class: Number, comptime scan: bool, comptime seeded: bool) type {
    // A seed that changes class produces an integer or real result, which is
    // stored in the accumulator's class.
    comptime std.debug.assert(!seeded or stored_class == accumulator_class);
    return struct {
        const Spec = struct {
            pub const arity = 1;
            pub const Params = ReduceKernelParams;
            pub const Output = ReduceOutput;

            /// A scan's result has the input's length, and each position is
            /// stored only after the element at that position is read.
            pub const result: ?support.ResultShape = if (scan) .{ .kind = stored_class.kind(), .overwritable = &.{0} } else null;

            pub fn resultLength(_: ReduceKernelParams, operands: [1]Value, _: usize) usize {
                return @intCast(operands[0].list.length());
            }

            pub fn leafResult(output: *Output) *support.LeafResult(stored_class.kind()) {
                return output.scan.?.leaf(stored_class);
            }

            pub const prepare = if (scan) prepareScan else prepareFold;

            fn prepareScan(fiber: *Fiber, operands: [1]Value, params: ReduceKernelParams, length: usize, prepared: support.LeafResult(stored_class.kind())) MachineError!Output {
                var output = try prepareFold(fiber, operands, params, length);
                output.scan = .wrap(stored_class, prepared);
                if (seeded) output.scan.?.leaf(accumulator_class).store(params.reduce.cursor_start, &.{switch (output.accumulator) {
                    .integer => |number| if (accumulator_class == .integer) number else unreachable,
                    .real => |number| if (accumulator_class == .real) number else unreachable,
                }});
                return output;
            }

            fn prepareFold(fiber: *Fiber, operands: [1]Value, params: ReduceKernelParams, _: usize) MachineError!Output {
                const input = operands[0];
                const start = params.reduce.cursor_start;
                const seed = if (seeded) first: {
                    // This single step is still charged to the shared budget,
                    // so that many short reductions cannot avoid cancellation.
                    // The step does not convert `initial` first, because a
                    // mixed numeric comparison in particular would lose
                    // information.
                    try fiber.advanceKernel(1);
                    break :first params.step(params.reduce.initial, list.atUnchecked(input, start)) catch |fault| {
                        const diagnostic = scalarDiagnostic(fault);
                        return fiber.fail(diagnostic.kind, diagnostic.message);
                    };
                } else ordinal(params.reduce.initial);
                const output: Output = .{
                    .accumulator = switch (accumulator_class) {
                        .byte, .char1, .char2, .char4 => unreachable,
                        .integer => .{ .integer = seed.int },
                        .real => .{ .real = seed.float },
                    },
                    .scan = null,
                    .base = start + @intFromBool(seeded),
                };
                return output;
            }

            pub fn chunk(params: ReduceKernelParams, operands: [1]Value, output: *Output, range: flat.Chunk, fiber: *Fiber) MachineError!void {
                return params.chunk(operands, output, range, fiber);
            }

            pub fn finish(output: *Output) Value {
                if (scan) return output.scan.?.finish();
                return switch (output.accumulator) {
                    .integer => |number| .{ .int = number },
                    .real => |number| .{ .float = number },
                };
            }
        };

        const run = support.Kernel(Spec).run;
    };
}

/// Whether a recognized `fold` or `scan` over these operands runs as a typed
/// sequential loop. The accumulator class must stabilize after at most one
/// scalar step.
pub fn typedReduceCandidate(operation: BinaryOp, input: Value, initial: Value) bool {
    const element_class = leafNumber(input) orelse return false;
    const accumulator_class = scalarNumber(initial) orelse return false;
    if (input.list.length() == 0) return false;
    return NumericReducePlan.select(operation, accumulator_class, element_class, false) != null;
}

/// Whether a recognized `fold` or `scan` of `operation` with an integer seed
/// runs as one typed pass over integer and byte lanes. The idiom registry
/// requires this of every reduction it recognizes. A reduction that matches
/// but has no plan still runs, one turn per element, so only its cost would
/// reveal the missing plan.
pub fn reducesIntLanesTyped(comptime operation: BinaryOp) bool {
    inline for ([_]Number{ .integer, .byte }) |element| {
        inline for ([_]bool{ false, true }) |scan| {
            if (NumericReducePlan.select(operation, .integer, element, scan) == null) return false;
        }
    }
    return true;
}

/// An opaque reduction plan. It binds a possible seed transition to its
/// stable loop and its output representation. The guard and the entry use the
/// same classification.
const NumericReducePlan = opaque {
    const Data = struct {
        accumulator: Number,
        element: Number,
        scan: bool,
        seeded: bool,
        run: RunReduce,
        step: ScalarBinary,
        chunk: ReduceChunk,
    };

    fn select(operation: BinaryOp, accumulator: Number, element: Number, scan: bool) ?*const NumericReducePlan {
        @setEvalBranchQuota(8000);
        return switch (operation) {
            inline else => |selected| blk: {
                // Scalar accumulators have no byte storage class. A 0/1 result
                // that is a byte in a leaf is an integer scalar, as
                // `scalarBinary` returns it, so the accumulator widens. A scan
                // stores its accumulators in the class that `scanClass`
                // returns.
                inline for ([_]Number{ .integer, .real }) |candidate_accumulator| {
                    inline for (number_classes) |candidate_element| {
                        const raw = comptime binaryResult(selected, candidate_accumulator, candidate_element);
                        if (comptime raw == null) continue;
                        // A widened 0/1 result is planned only where it is
                        // used: an integer seed over integer or byte lanes.
                        // Any other pairing keeps the generic path, which
                        // avoids the extra code size.
                        if (comptime raw.? == .byte and (candidate_accumulator != .integer or
                            (candidate_element != .integer and candidate_element != .byte))) continue;
                        const out: ?Number = comptime widened(raw.?);
                        // A known first result is not enough: every later
                        // result must also have the same representation.
                        const next = comptime binaryResult(selected, out.?, candidate_element);
                        if (comptime next == null or widened(next.?) != out.?) continue;
                        inline for ([_]bool{ false, true }) |candidate_scan| {
                            if (accumulator == candidate_accumulator and element == candidate_element and scan == candidate_scan) {
                                const seeded = comptime out.? != candidate_accumulator;
                                const data = comptime Data{
                                    .accumulator = out.?,
                                    .element = candidate_element,
                                    .scan = candidate_scan,
                                    .seeded = seeded,
                                    .run = ReduceKernel(out.?, if (candidate_scan) scanClass(selected, out.?, candidate_element) else out.?, candidate_scan, seeded).run,
                                    .step = selectScalar(selected),
                                    .chunk = reduceKernel(selected, out.?, candidate_element, candidate_scan).chunk,
                                };
                                break :blk @ptrCast(&data);
                            }
                        }
                    }
                }
                break :blk null;
            },
        };
    }

    /// Starts the reduction. The recognized combinator's `consumed` stack
    /// values (any seed, then the list, then any quotation) are popped into
    /// owners, as an operation pops its operands, and the list becomes the
    /// kernel's operand. The other values are released after the result is
    /// pushed.
    /// `initial` is a scalar or the list's own element, which stays valid
    /// while the list is held. The combinator handles empty folds and scans,
    /// and a `fold1` of one element, before it calls this function, so
    /// `cursor_start` always identifies an input element that remains.
    fn start(self: *const NumericReducePlan, fiber: *Fiber, input: Value, initial: Value, cursor_start: usize, consumed: usize) MachineError!void {
        const data: *const Data = @ptrCast(@alignCast(self));
        std.debug.assert(consumed >= 1 and consumed <= 3);
        var popped: [3]heap.OwnedValue = undefined;
        var count: usize = 0;
        defer for (popped[0..count]) |*owner| owner.deinit();
        while (count != consumed) : (count += 1) popped[count] = try fiber.popValue();
        // The list is the only operand of a reducing word, and it is directly
        // beneath the quotation of a combinator.
        const list_owner = &popped[@min(consumed - 1, 1)];
        std.debug.assert(list_owner.borrow().list == input.list);
        const first = cursor_start + @intFromBool(data.seeded);
        const params: ReduceKernelParams = .{
            .reduce = .{ .initial = initial, .cursor_start = cursor_start },
            .step = data.step,
            .chunk = data.chunk,
        };
        try data.run(fiber, .{list_owner}, params, @as(usize, @intCast(input.list.length())) - first);
    }
};

/// Raises a domain error. This function is reached only if a guard and a
/// dispatch disagreed, which the candidate predicate exists to prevent. An
/// error is raised so that the disagreement is not a silent second
/// classification.
fn unexpectedReduceShape(fiber: *Fiber) MachineError {
    return fiber.fail(.domain, "typed reduction reached an unclassified operand shape");
}

/// The result of applying one row of a leading-axis fold.
pub const RowFold = union(enum) {
    /// The operands are not a typed pair of one class and one length, or the
    /// row does not fit in the turn's remaining budget. The caller applies the
    /// row through its cursor.
    declined,
    /// The accumulator, which only the caller held, was updated in place. The
    /// caller's reference is now this value's reference.
    in_place: Value,
    /// A fresh accumulator. The caller still owns, and releases, the old one.
    fresh: Value,
};

/// Applies one step of a fold over rows: `accumulator operation row`,
/// elementwise, when both operands are typed leaves of one class whose result
/// keeps that class. The function computes what the pervasive binary
/// operation would compute, element by element through the same scalar
/// operation, and it reports the same first fault at the same element index.
/// It only skips that path's per-row cursor, allocation, and turn. The whole
/// row is charged before it runs, and a row larger than the remaining budget
/// is declined rather than split.
pub fn foldLeafRow(
    fiber: *Fiber,
    operation: BinaryOp,
    accumulator: Value,
    accumulator_owned: bool,
    row: Value,
) MachineError!RowFold {
    @setEvalBranchQuota(100_000);
    const accumulator_class = leafNumber(accumulator) orelse return .declined;
    const row_class = leafNumber(row) orelse return .declined;
    const length: usize = @intCast(row.list.length());
    if (length == 0 or accumulator.list.length() != length) return .declined;
    if (length > fiber.remainingKernelBudget()) return .declined;
    return switch (operation) {
        inline else => |selected| switch (accumulator_class) {
            inline else => |selected_accumulator| switch (row_class) {
                inline else => |selected_row| if (comptime rowFoldAccepts(selected, selected_accumulator, selected_row))
                    rowFoldStep(selected, selected_accumulator, selected_row).run(fiber, accumulator, accumulator_owned, row, length)
                else
                    .declined,
            },
        },
    };
}

/// Whether a row step is typed. This is decided from the result classes
/// (`binaryResult`), as in `columnAccumulator`. The step's result must have
/// one class, and a further step from that class over the same rows must keep
/// it, so that the fold's accumulator class settles after at most one step.
/// Byte rows settle on integers, and integer and real rows together settle on
/// reals. `min` and `max` over mixed classes have no single-class result, so
/// they stay on the per-row cursor.
///
/// No step produces a storage width other than the byte width of its own
/// operands. An accumulator stored narrower than an integer therefore differs
/// from its row's class at most once per fold, at its first step over rows of
/// mixed classes, and that one step also takes the cursor.
fn rowFoldAccepts(comptime operation: BinaryOp, comptime accumulator: Number, comptime row: Number) bool {
    if (!accumulator.scalar() and accumulator != row) return false;
    const out = binaryResult(operation, accumulator, row) orelse return false;
    return binaryResult(operation, out, row) == out;
}

/// Returns the accumulator class of a fold over rows of `element` leaves: the
/// class that the first step produces, when every later step keeps it.
/// Returns null otherwise. Byte elements accumulate as integers, because no
/// arithmetic operation returns a byte. An operation whose first step returns
/// a byte, such as a comparison, has no accumulator class.
fn columnAccumulator(comptime operation: BinaryOp, comptime element: Number) ?Number {
    const first = binaryResult(operation, element, element) orelse return null;
    if (first == .byte) return null;
    if (binaryResult(operation, first, element) != first) return null;
    return first;
}

/// Whether `foldColumns` accepts this operation over this operand: a
/// nonempty numeric leaf whose fold over rows keeps one accumulator class.
pub fn columnFoldCandidate(operation: BinaryOp, input: Value) bool {
    const class = leafNumber(input) orelse return false;
    if (input.list.length() == 0) return false;
    return switch (operation) {
        inline else => |selected| switch (class) {
            inline else => |selected_class| comptime columnAccumulator(selected, selected_class) != null,
        },
    };
}

/// Pushes the fold over the rows of `input`, laid out as `rows` × `columns`.
/// The fold is computed from the input's one buffer through `support.Kernel`.
/// It produces what reshaping the input and folding its rows would produce,
/// with the same association, the same element arithmetic, the same result
/// representation, and the same first fault at the same column index, but it
/// does not build the rows. The caller releases `input`, as it does when a
/// typed path declines. The caller must guard with `columnFoldCandidate`, and
/// it must have checked that `rows · columns` is the input's length.
pub fn foldColumns(fiber: *Fiber, operation: BinaryOp, input: *heap.OwnedValue, rows: usize, columns: usize) MachineError!void {
    @setEvalBranchQuota(10_000);
    const shape: ColumnShape = .{ .rows = rows, .width = columns };
    return switch (operation) {
        inline else => |selected| switch (leafNumber(input.borrow()).?) {
            inline else => |selected_class| if (comptime columnAccumulator(selected, selected_class) == null)
                unreachable
            else if (rows == 1)
                support.Kernel(columnFold(selected, selected_class).CopySpec).run(fiber, .{input}, shape, columns)
            else
                support.Kernel(columnFold(selected, selected_class).FoldSpec).run(fiber, .{input}, shape, rows * columns),
        },
    };
}

const ColumnShape = struct { rows: usize, width: usize };

fn columnFold(comptime operation: BinaryOp, comptime element: Number) type {
    const accumulator = columnAccumulator(operation, element).?;
    const Out = accumulator.Element();
    return struct {
        /// The kernel for a fold of a single row. The result is the fold's
        /// unchanged first element: a copy of that row in its own
        /// representation.
        const CopySpec = struct {
            pub const arity = 1;
            pub const Params = ColumnShape;
            pub const Output = support.LeafResult(element.kind());
            /// An input that becomes the result already holds its first row at
            /// the result's positions.
            pub const result: ?support.ResultShape = .{ .kind = element.kind(), .overwritable = &.{0} };

            pub fn resultLength(shape: ColumnShape, _: [1]Value, _: usize) usize {
                return shape.width;
            }

            pub fn chunk(_: ColumnShape, operands: [1]Value, output: *Output, range: flat.Chunk, _: *Fiber) MachineError!void {
                if (output.aliased()) return;
                output.store(range.start, heap.leafElements(element.kind(), operands[0].list)[range.start..range.end]);
            }

            pub const finish = Output.finish;
        };

        /// The kernel for a fold of two or more rows. Its positions are the
        /// input's, row by row. Row 0 seeds each column's accumulator, and
        /// every later row folds into it, so each column folds in row order
        /// however the positions are split into ranges. Seeding converts row 0
        /// to the accumulator class, and a step from the converted value is
        /// the same arithmetic on the same values as a step from the row.
        const FoldSpec = struct {
            pub const arity = 1;
            pub const Params = ColumnShape;
            pub const Output = support.LeafResult(accumulator.kind());
            /// The accumulator occupies the result's `width` positions. When it
            /// takes over the input's buffer, it lies over the input's first
            /// row: seeding writes row 0 over itself, and every later row is
            /// read from positions that the accumulator never covers.
            pub const result: ?support.ResultShape = .{ .kind = accumulator.kind(), .overwritable = &.{0} };

            pub fn resultLength(shape: ColumnShape, _: [1]Value, _: usize) usize {
                return shape.width;
            }

            pub fn chunk(shape: ColumnShape, operands: [1]Value, output: *Output, range: flat.Chunk, fiber: *Fiber) MachineError!void {
                const width = shape.width;
                const elements = heap.leafElements(element.kind(), operands[0].list);
                const columns = output.range(0, width);
                var position = range.start;
                // Rows 0 and 1 are folded in one step, as `foldLeafRow` folds
                // a first pair, whenever the range holds both rows whole.
                if (position == 0 and range.end >= 2 * width) {
                    try step(element, fiber, elements[0..width], elements[width..][0..width], columns, 0);
                    position = 2 * width;
                }
                var row = position / width;
                var column = position % width;
                while (position != range.end) {
                    const count = @min(range.end - position, width - column);
                    const target = columns[column..][0..count];
                    const items = elements[position..][0..count];
                    if (row == 0) {
                        for (target, items) |*element_out, item| element_out.* = switch (accumulator) {
                            .byte, .char1, .char2, .char4 => unreachable,
                            .integer => if (element == .real) unreachable else @intCast(item),
                            .real => if (element == .real) item else @floatFromInt(item),
                        };
                    } else try step(accumulator, fiber, target, items, target, column);
                    position += count;
                    row += 1;
                    column = 0;
                }
            }

            pub const finish = Output.finish;
        };

        /// Computes `left op right` into `out`, which may alias `left`. Each
        /// block is computed from operands that have not yet been overwritten,
        /// and then stored. Float `+ - *` run unchecked and replay with checks
        /// only on a NaN, as `rowFoldStep` does.
        fn step(
            comptime left_class: Number,
            fiber: *Fiber,
            left: []const left_class.Element(),
            right: []const element.Element(),
            out: []Out,
            /// The column of `out[0]`. A fault at `out[i]` is reported at
            /// column `base + i`.
            base: usize,
        ) MachineError!void {
            const unchecked = accumulator == .real and left_class == .real and element == .real and
                (operation == .add or operation == .sub or operation == .mul);
            var block: [flat.block_size]Out = undefined;
            var start: usize = 0;
            while (start != out.len) {
                const end = @min(start + flat.block_size, out.len);
                if (unchecked) {
                    if (uncheckedFloatBlock(operation, left[start..end], right[start..end], block[0 .. end - start])) {
                        @memcpy(out[start..end], block[0 .. end - start]);
                        start = end;
                        continue;
                    }
                }
                for (start..end, 0..) |index, offset| {
                    const next = @call(.always_inline, scalarBinary, .{
                        operation,
                        left_class.boxed(left[index]),
                        element.boxed(right[index]),
                    }) catch |fault| {
                        const diagnostic = scalarDiagnostic(fault);
                        return fiber.failAtIndex(diagnostic.kind, diagnostic.message, base + index);
                    };
                    block[offset] = accumulator.unboxed(next);
                }
                @memcpy(out[start..end], block[0 .. end - start]);
                start = end;
            }
        }
    };
}

/// Computes float `left op right` for `+ - *` over one block into `block`.
/// Returns false when a lane is NaN, which is the only fault, and the caller
/// then replays the block with checks. The function writes out four vectors
/// per iteration, because LLVM 22 (Zig 0.17.1) compiles the scalar form of
/// this loop to one element per iteration.
inline fn uncheckedFloatBlock(comptime operation: BinaryOp, left: []const f64, right: []const f64, block: []f64) bool {
    const lanes = comptime std.simd.suggestVectorLength(f64) orelse 1;
    const group = lanes * 4;
    const Lanes = @Vector(lanes, f64);
    var nan: @Vector(lanes, u1) = @splat(0);
    var at: usize = 0;
    while (at + group <= block.len) : (at += group) {
        inline for (0..4) |member| {
            const index = at + member * lanes;
            const a: Lanes = left[index..][0..lanes].*;
            const b: Lanes = right[index..][0..lanes].*;
            const next = switch (operation) {
                .add => a + b,
                .sub => a - b,
                .mul => a * b,
                else => unreachable,
            };
            nan |= @intFromBool(next != next);
            block[index..][0..lanes].* = next;
        }
    }
    var clean = @reduce(.Or, nan) == 0;
    for (left[at..block.len], right[at..block.len], block[at..]) |a, b, *target| {
        const next = switch (operation) {
            .add => a + b,
            .sub => a - b,
            .mul => a * b,
            else => unreachable,
        };
        clean = clean and !std.math.isNan(next);
        target.* = next;
    }
    return clean;
}

fn rowFoldStep(comptime operation: BinaryOp, comptime accumulator_class: Number, comptime row_class: Number) type {
    const out = comptime binaryResult(operation, accumulator_class, row_class).?;
    const Left = accumulator_class.Element();
    const Right = row_class.Element();
    const Element = out.Element();
    const Staging = flat.Block(Element);
    return struct {
        /// Whether the step can run unchecked. As in `reduceKernel`, float
        /// `+ - *` fault only on a NaN result, so a block whose unchecked
        /// result is free of NaN needs no per-element test.
        const unchecked = accumulator_class == .real and row_class == .real and
            (operation == .add or operation == .sub or operation == .mul);

        fn run(fiber: *Fiber, accumulator: Value, accumulator_owned: bool, row: Value, length: usize) MachineError!RowFold {
            try fiber.advanceKernel(length);
            var right = heap.LeafReader(row_class.kind()).acquire(row.list);
            defer right.release(fiber.releases);
            // The accumulator may become the next accumulator, through the
            // same adoption function that every result producer uses
            // (`support.adopt`). This is safe because the step reads each
            // position of the accumulator before it stores that position.
            if (out == accumulator_class and accumulator_owned) if (support.adopt(out.kind(), accumulator, 1, length)) |adopted| {
                var result = adopted;
                errdefer result.retire(fiber.releases);
                try apply(fiber, heap.leafElements(out.kind(), accumulator.list)[0..length], right.slice(), result.range(0, length));
                return .{ .in_place = result.finish() };
            };
            var left = heap.LeafReader(accumulator_class.kind()).acquire(accumulator.list);
            defer left.release(fiber.releases);
            var writer = try heap.LeafWriter(out.kind()).init(fiber.allocator, length);
            errdefer writer.retirePartial(fiber.releases);
            try apply(fiber, left.slice(), right.slice(), writer.unpublishedRange(0, length));
            return .{ .fresh = writer.finish() };
        }

        /// Applies the step to every position. `out_items` may alias `left`, so
        /// each block is computed from operands that have not yet been
        /// overwritten, and then stored.
        fn apply(fiber: *Fiber, left: []const Left, right: []const Right, out_items: []Element) MachineError!void {
            var block = Staging.init();
            var start: usize = 0;
            while (start != out_items.len) {
                const end = @min(start + flat.block_size, out_items.len);
                if (unchecked) {
                    if (uncheckedFloatBlock(operation, left[start..end], right[start..end], block.items[0 .. end - start])) {
                        @memcpy(out_items[start..end], block.items[0 .. end - start]);
                        start = end;
                        continue;
                    }
                }
                for (start..end, 0..) |index, offset| {
                    const next = @call(.always_inline, scalarBinary, .{
                        operation,
                        accumulator_class.boxed(left[index]),
                        row_class.boxed(right[index]),
                    }) catch |fault| {
                        const diagnostic = scalarDiagnostic(fault);
                        return fiber.failAtIndex(diagnostic.kind, diagnostic.message, index);
                    };
                    block.items[offset] = out.unboxed(next);
                }
                @memcpy(out_items[start..end], block.items[0 .. end - start]);
                start = end;
            }
        }
    };
}

/// Starts a fold or a scan. The `consumed` stack values lie under the result.
/// They are any seed, then the list, then any quotation, from the deepest up.
/// `start` is 1 when `initial` is the list's first element.
pub fn startReduction(
    fiber: *Fiber,
    operation: BinaryOp,
    scan: bool,
    input: Value,
    initial: Value,
    start: usize,
    consumed: usize,
) MachineError!void {
    const from_first = start == 1;
    std.debug.assert(input == .list);
    const count: usize = @intCast(input.list.length());
    if (count == start) {
        if (from_first) {
            try fiber.pushBorrowed(initial);
            var result = try fiber.popValue();
            defer result.deinit();
            fiber.discard(consumed);
            return fiber.pushOwned(result.take());
        }
        if (scan) {
            const result = try list.fromValuesGeneric(fiber.allocator, &.{});
            fiber.discard(3);
            return fiber.pushOwned(result);
        }
        // The accumulator is beneath the list and the quotation, so it stays
        // on the stack as the result.
        fiber.discard(2);
        return;
    }
    // Over a numeric leaf, with an accumulator that stabilizes after at most
    // one scalar step, the reduction is one typed sequential pass instead of
    // one cursor and one turn per element. Association stays left to right, so
    // float sums keep the generic path's bits.
    if (typedReduceCandidate(operation, input, initial)) {
        return idiomReduceStart(operation)(fiber, input, initial, scan, start, consumed);
    }
    const results: ?heap.OwnedValueBuffer = if (scan)
        try .init(fiber.releases, count)
    else
        null;
    try fiber.startDriver(ReductionDriver{
        .operation = operation,
        .scan = scan,
        .input = input,
        .initialized = start,
        .consumed = consumed,
        .accumulator = .init(.{ .borrowed = initial }),
        .results = if (results) |owned_results| .init(owned_results) else null,
        .materializer = null,
    });
}

const ReductionDriver = struct {
    /// The driver may use the fiber's inline driver storage. Like a typed
    /// kernel's driver, it lives for one reduction and releases the storage when
    /// it returns its output, so its lifetime qualifies it for the storage.
    /// Otherwise, a fold whose rows apply directly would spend its largest
    /// fixed cost on allocating this driver.
    pub const inline_driver = true;

    consumed: usize,
    operation: BinaryOp,
    scan: bool,
    input: Value,
    accumulator: heap.Owned(Accumulator),
    results: ?heap.Owned(heap.OwnedValueBuffer),
    initialized: usize = 0,
    materializing: bool = false,
    materializer: ?heap.Owned(list.ValueMaterializer),
    // This field is not optional, because emptying a `?Owned` of this size
    // clears the whole value, and the cursor is emptied once per row.
    cursor: heap.Owned(PervadeCursor) = .none,

    pub fn advance(
        fiber: *Fiber,
        self: *ReductionDriver,
    ) MachineError!machine.WorkProgress {
        // A fold whose accumulator and next row are typed leaves of one class
        // and one length applies whole rows here. Each row is charged before
        // it runs, and no cursor or turn is spent per row. Any other fold, and
        // any row that the remaining budget cannot pay for, takes the cursor
        // below.
        if (!self.scan) while (!self.cursor.isPresent() and self.initialized < self.input.list.length()) {
            const accumulator = self.accumulator.borrowMut();
            const owned = accumulator.* == .owned;
            switch (try foldLeafRow(
                fiber,
                self.operation,
                accumulator.value(),
                owned,
                list.atUnchecked(self.input, self.initialized),
            )) {
                .declined => break,
                .in_place => |next| accumulator.* = .{ .owned = next },
                .fresh => |next| accumulator.replaceOwned(fiber.releases, next),
            }
            self.initialized += 1;
            if (fiber.remainingKernelBudget() == 0) return .stepped;
        };
        if (!self.materializing and self.initialized < self.input.list.length()) {
            if (!self.cursor.isPresent()) {
                const row = list.atUnchecked(self.input, self.initialized);
                // A fold's intermediate accumulator is held only by this
                // driver, so the step may take over its buffer. A seed is
                // borrowed from the caller, and a scan accumulator is a
                // retained output, so both are only lent to the step.
                self.cursor = .init(if (!self.scan and self.accumulator.borrow() == .owned)
                    try .initBinaryOwningLeft(
                        fiber.releases,
                        fiber.allocator,
                        self.operation,
                        .init(fiber.releases, self.accumulator.borrowMut().takeOwned()),
                        row,
                    )
                else
                    try .initBinary(
                        fiber.releases,
                        fiber.allocator,
                        self.operation,
                        self.accumulator.borrow().value(),
                        row,
                    ));
            }
            const next = switch (try self.cursor.borrowMut().advance(fiber, fiber.workBudget())) {
                .pending => return .stepped,
                .complete => |result| result,
            };
            self.cursor.deinit(fiber.releases, fiber.allocator);
            if (self.scan) {
                self.results.?.borrowMut().appendOwned(next);
                self.accumulator.borrowMut().* = .{ .borrowed = next };
            } else {
                self.accumulator.borrowMut().replaceOwned(fiber.releases, next);
            }
            self.initialized += 1;
            return .stepped;
        }
        if (!self.scan) {
            fiber.discard(self.consumed);
            return .{ .output = self.accumulator.borrowMut().takeOwned() };
        }
        if (!self.materializing) {
            self.materializer = .init(.init(
                fiber.allocator,
                self.results.?.borrow().values(),
            ));
            self.materializing = true;
        }
        return switch (try self.materializer.?.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |result| completed: {
                fiber.discard(3);
                break :completed .{ .output = result };
            },
        };
    }

    pub const ownership: heap.DriverOwnership = .fields;
};

/// The accumulator of a generic reduction, and whether the driver holds a
/// reference to it. The state is `transferred` both after the final result is
/// returned and in the middle of a fold, while the step's cursor owns the
/// previous accumulator. In that state, `replaceOwned` stores the step's
/// result without releasing anything.
const Accumulator = union(enum) {
    borrowed: Value,
    owned: Value,
    transferred,

    fn value(self: Accumulator) Value {
        return switch (self) {
            .borrowed, .owned => |item| item,
            .transferred => unreachable,
        };
    }

    fn replaceOwned(self: *Accumulator, releases: *heap.ReleaseDomain, next: Value) void {
        switch (self.*) {
            .borrowed, .transferred => {},
            .owned => |item| releases.releaseValue(item),
        }
        self.* = .{ .owned = next };
    }

    fn takeOwned(self: *Accumulator) Value {
        return switch (self.*) {
            .borrowed => unreachable,
            .owned => |item| taken: {
                self.* = .transferred;
                break :taken item;
            },
            .transferred => unreachable,
        };
    }

    pub fn deinit(self: Accumulator, releases: *heap.ReleaseDomain) void {
        switch (self) {
            .borrowed, .transferred => {},
            .owned => |item| releases.releaseValue(item),
        }
    }
};

pub const IdiomReduceStart = *const fn (*Fiber, Value, Value, bool, usize, usize) MachineError!void;

/// Returns the entry that starts the typed reduction. The caller has guarded
/// with `typedReduceCandidate`, so a missing plan raises
/// `unexpectedReduceShape` instead of being classified a second time.
pub fn idiomReduceStart(operation: BinaryOp) IdiomReduceStart {
    return switch (operation) {
        inline else => |selected| struct {
            fn run(
                fiber: *Fiber,
                input: Value,
                initial: Value,
                scan: bool,
                start: usize,
                consumed: usize,
            ) MachineError!void {
                const element_class = leafNumber(input).?;
                const accumulator_class = scalarNumber(initial).?;
                const plan = NumericReducePlan.select(selected, accumulator_class, element_class, scan) orelse
                    return unexpectedReduceShape(fiber);
                return plan.start(fiber, input, initial, start, consumed);
            }
        }.run,
    };
}
