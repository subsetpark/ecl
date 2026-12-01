//! Kernels for the stable `grade` and sort, and for `distinct` and `group`,
//! which use structural hashing.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const dict = @import("dict.zig");
const equal = @import("equal.zig");
const env = @import("env.zig");
const machine = @import("machine.zig");
const support = @import("kernel_support.zig");
const poll = @import("poll.zig");
const kernel_flat = @import("kernel_flat.zig");

const Value = value.Value;
const Fiber = support.Fiber;
const MachineError = support.MachineError;

/// The operation family. Like the other families, it is declared in
/// `kernel_support`.
const Op = support.OrderOp;

pub fn install(core: *env.BuildingEnv) error{OutOfMemory}!void {
    inline for (comptime std.meta.tags(Op)) |operation| {
        try core.installBuiltin(definition(operation));
    }
}

fn definition(comptime operation: Op) env.BuiltinWord {
    return switch (operation) {
        .cmp => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "left right -- ordering", .doc = "Return -1 if `left` < `right`, 0 if `left` = `right`, and 1 if `left` > `right`." },
        .grade => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "collection -- positions", .doc = "Return the positions of `collection` in the ascending order of their elements: indices for a list, and keys for a dict, ordered by their values. The sort is stable, so equal elements keep their original order." },
        .grade_down => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "collection -- positions", .doc = "Return the positions of `collection` in the descending order of their elements: indices for a list, and keys for a dict, ordered by their values. The sort is stable, so equal elements keep their original order." },
        .distinct => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list -- list", .doc = "Return a list with the first occurrence of each distinct element of `list`, in order." },
        .group_columns => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "columns -- groups", .doc = "Group rows from a nonempty list of equal-length columns. Keys are whole composite lists; row indices within each group are ascending. Zero rows produces an empty dictionary. An empty column list or ragged columns raises `` `shape ``; non-list columns raise `` `type ``." },
        .group => .{ .name = operation.spelling(), .primitive = bind(operation), .effect = "list -- dict", .doc = "Return a dict from each distinct element of `list` to the ascending list of indices of its occurrences. The keys are in the order of their first occurrence." },
    };
}

fn bind(comptime operation: Op) env.PrimitiveImpl {
    return support.headed(operation.spelling(), struct {
        fn run(fiber: *Fiber) MachineError!void {
            return switch (operation) {
                .cmp => cmpPrimitive(fiber),
                .grade => startGrade(fiber, .positions, false),
                .grade_down => startGrade(fiber, .positions, true),
                .distinct => distinctPrimitive(fiber),
                .group => groupPrimitive(fiber),
                .group_columns => groupColumnsPrimitive(fiber),
            };
        }
    }.run);
}

fn cmpPrimitive(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var right = try fiber.popValue();
    defer right.deinit();
    var left = try fiber.popValue();
    defer left.deinit();
    const left_item = left.borrow();
    const right_item = right.borrow();
    // Two typed lists of numbers or chars, which include strings, contain no
    // nested lists, so the flat kernel searches their shared prefix.
    if (lexCompareCandidate(left_item, right_item))
        return startLexCompare(fiber, &left, &right);
    // Only a pair of two lists has anything to walk. Every other pair needs one
    // call to `compareScalars`, which is also what the cursor would do for it.
    // Calling it here avoids allocating a driver and spending a turn to reach
    // that one call.
    if (left_item != .list or right_item != .list) {
        const ordering = equal.compareScalars(left_item, right_item) catch
            return fiber.typeError(incomparable_pair);
        return fiber.pushOwned(.{ .int = switch (ordering) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        } });
    }
    try fiber.startDriver(CompareDriver{
        .left = .init(left.take()),
        .right = .init(right.take()),
        .cursor = .init(.init(fiber.allocator, left_item, right_item)),
    });
}

const incomparable_pair = "two comparable numbers, chars, or lists";
/// Raises the type error for an incomparable pair at `index`. `grade` and
/// `sort` share the walk, so the message reports whichever word ran.
fn failIncomparable(fiber: *Fiber, index: usize) MachineError {
    var buffer: [128]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "{s} expected mutually comparable numbers, chars, or lists", .{
        fiber.activeWordName(),
    }) catch "expected mutually comparable numbers, chars, or lists";
    return fiber.failAtIndex(.type, message, index);
}

/// The classes of values within which `cmp` orders. Values of two different
/// classes are never ordered, and a value with no class is ordered with
/// nothing.
const OrderClass = enum { number, char, list };

fn orderClass(item: Value) ?OrderClass {
    return switch (item) {
        .int, .float => .number,
        .char => .char,
        .list => .list,
        .symbol, .dict, .task, .port, .address => null,
    };
}

const order_leaf_kinds = [_]value.HeapKind{
    .leaf_u8,
    .leaf_i64,
    .leaf_f64,
    .leaf_char1,
    .leaf_char2,
    .leaf_char4,
};

/// The classes within which `cmp` orders typed list elements: numbers with
/// numbers, and chars with chars.
const LexClass = enum { number, char };

fn lexClass(comptime kind: value.HeapKind) ?LexClass {
    return switch (kind) {
        .leaf_u8, .leaf_i64, .leaf_f64 => .number,
        .leaf_char1, .leaf_char2, .leaf_char4 => .char,
        else => null,
    };
}

const lex_leaf_kinds = [_]value.HeapKind{ .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 };

/// Returns the kernel that orders two typed lists lexicographically under
/// `cmp`. The kernel searches their shared prefix and stops at the first
/// difference. When the prefix holds no difference, the kernel orders the
/// lists by length. A pair that `cmp` cannot order raises a fault at that
/// pair, as `cmp` would. For example, lists of two different classes fault at
/// their first pair.
fn LexCompareKernel(comptime left_kind: value.HeapKind, comptime right_kind: value.HeapKind) type {
    const comparable = lexClass(left_kind).? == lexClass(right_kind).?;
    const floating = left_kind == .leaf_f64 or right_kind == .leaf_f64;
    return struct {
        pub const arity = 2;
        pub const Params = void;
        pub const Output = struct {
            /// The order of the lengths, which is the result unless an
            /// element difference decides the order first.
            ordering: std.math.Order,
            decided: bool = false,

            pub fn retire(_: *Output, _: *heap.ReleaseDomain) void {}
        };

        pub fn prepare(_: *Fiber, operands: [2]Value, _: void, _: usize) error{OutOfMemory}!Output {
            return .{ .ordering = std.math.order(operands[0].list.length(), operands[1].list.length()) };
        }

        pub fn chunk(_: void, operands: [2]Value, output: *Output, range: kernel_flat.Chunk, fiber: *Fiber) MachineError!void {
            if (comptime !comparable) return incomparable(fiber);
            const left = heap.leafElements(left_kind, operands[0].list);
            const right = heap.leafElements(right_kind, operands[1].list);
            for (range.start..range.end) |index| {
                const ordering = if (comptime floating)
                    equal.compareScalars(scalar(left_kind, left[index]), scalar(right_kind, right[index])) catch
                        return incomparable(fiber)
                else
                    std.math.order(widen(left[index]), widen(right[index]));
                if (ordering != .eq) {
                    output.ordering = ordering;
                    output.decided = true;
                    return;
                }
            }
        }

        fn incomparable(fiber: *Fiber) MachineError {
            return fiber.typeError(incomparable_pair);
        }

        fn widen(element: anytype) if (lexClass(left_kind) == .char) u32 else i64 {
            return element;
        }

        fn scalar(comptime kind: value.HeapKind, element: anytype) Value {
            return if (kind == .leaf_f64) .{ .float = element } else .{ .int = element };
        }

        pub fn done(output: *const Output) bool {
            return output.decided;
        }

        pub fn finish(output: *Output) Value {
            return .{ .int = switch (output.ordering) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            } };
        }
    };
}

/// Whether `lexCompare` can order these two values without calling a
/// comparator: either two lists of which at least one is empty, or two typed
/// lists of numbers or chars.
pub fn lexCompareCandidate(left: Value, right: Value) bool {
    if (left != .list or right != .list) return false;
    if (@min(left.list.length(), right.list.length()) == 0) return true;
    return lexKind(left.list.kind()) and lexKind(right.list.kind());
}

fn lexKind(kind: value.HeapKind) bool {
    return std.mem.findScalar(value.HeapKind, &lex_leaf_kinds, kind) != null;
}

/// Implements `( left right -- ordering )`: `cmp`, which is
/// `(cmp) lex-cmp-with`, over two lists that `lexCompareCandidate` accepts.
pub fn lexCompare(fiber: *Fiber) MachineError!void {
    var right = try fiber.popValue();
    defer right.deinit();
    var left = try fiber.popValue();
    defer left.deinit();
    return startLexCompare(fiber, &left, &right);
}

fn startLexCompare(fiber: *Fiber, left: *heap.OwnedValue, right: *heap.OwnedValue) MachineError!void {
    const left_list = left.borrow().list;
    const right_list = right.borrow().list;
    const shared: usize = @intCast(@min(left_list.length(), right_list.length()));
    if (shared == 0) return fiber.pushOwned(.{ .int = switch (std.math.order(left_list.length(), right_list.length())) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    } });
    inline for (lex_leaf_kinds) |candidate_left| {
        if (left_list.kind() == candidate_left) inline for (lex_leaf_kinds) |candidate_right| {
            if (right_list.kind() == candidate_right)
                return support.Kernel(LexCompareKernel(candidate_left, candidate_right)).run(fiber, .{ left, right }, {}, shared);
        };
    }
    unreachable;
}

/// What a grade returns: the positions of the graded collection, or the
/// elements of a list in sorted order (`dup grade at`).
const GradeOutput = enum { positions, values };

/// What a grade writes for each position of the sorted order. A list's
/// positions are its indices. A dict is graded by its values, and its
/// positions are its keys.
const GradeResult = enum { indices, values, keys };

/// The parameters of a typed grade kernel.
const GradeParams = struct { sorted_values: bool, descending: bool };

fn startGrade(fiber: *Fiber, output: GradeOutput, descending: bool) MachineError!void {
    var collection = try fiber.popValue();
    defer collection.deinit();
    const result: GradeResult = switch (collection.borrow()) {
        .list => switch (output) {
            .positions => .indices,
            .values => .values,
        },
        // The `dup grade at` phrase is recognized only over a list.
        .dict => switch (output) {
            .positions => .keys,
            .values => unreachable,
        },
        else => return fiber.typeError("a comparable list or dict"),
    };
    if (result != .keys and try startTypedGrade(fiber, &collection, .{
        .sorted_values = result == .values,
        .descending = descending,
    })) return;
    const count: usize = @intCast(gradedList(collection.borrow()).list.length());
    const indices = try fiber.allocator.alloc(usize, count);
    try fiber.startDriver(GradeDriver{
        .collection = .init(collection.take()),
        .result = result,
        .descending = descending,
        .indices = .init(indices),
        .state = .init(.{ .validate = 0 }),
    });
}

/// Returns the list whose elements a grade orders: a list itself, or a dict's
/// value list.
fn gradedList(collection: Value) Value {
    return switch (collection) {
        .list => collection,
        .dict => |header| .{ .list = heap.dictStorageConst(header).payload().vals },
        else => unreachable,
    };
}

/// Returns the list from which a grade gathers its result: a list itself, or
/// a dict's key list.
fn gatheredList(collection: Value) Value {
    return switch (collection) {
        .list => collection,
        .dict => |header| .{ .list = heap.dictStorageConst(header).payload().keys },
        else => unreachable,
    };
}

/// Returns the kernel for a stable sort of (key, position) pairs. Keys are
/// compared in place, rather than through a position into the collection, and
/// floats are compared through an integer image. A descending grade compares
/// the bitwise complement of each key, which reverses the order of every
/// integer type and keeps equal keys equal. First, runs of `run_width`
/// pairs are insertion-sorted. Then bottom-up merge passes follow. Each step
/// is a phase with one position per pair: building the keys, sorting the runs,
/// each merge pass, and writing the output. Comparisons of leaf elements form a
/// strict weak order, because floats exclude NaN. As a result, any stable sort
/// yields the one permutation that `grade` defines.
fn GradeKernel(comptime kind: value.HeapKind) type {
    const Element = heap.LeafElement(kind);
    // Floats sort by an unsigned image that preserves their order, so the
    // merge compares integers. Both zeros map to one key, so they stay in
    // input order.
    const Key = if (Element == f64) u64 else Element;
    const Pair = struct { key: Key, position: usize };
    const run_width = 16;
    return struct {
        pub const arity = 1;
        pub const Params = GradeParams;
        pub const Output = struct {
            allocator: std.mem.Allocator,
            params: GradeParams,
            pairs: []Pair,
            scratch: []Pair,
            phase: enum { initialize, runs, merge, output } = .initialize,
            /// `width` is the width of the runs being merged, and
            /// `from_scratch` records which buffer holds them. `start`, `left`,
            /// `right`, and `output` hold the progress through the pair of runs
            /// that begins at `start`.
            width: usize = run_width,
            from_scratch: bool = false,
            start: usize = 0,
            left: usize = 0,
            right: usize = 0,
            output: usize = 0,
            index_writer: ?heap.LeafWriter(.leaf_i64) = null,
            value_writer: ?heap.LeafWriter(kind) = null,

            pub fn retire(self: *Output, releases: *heap.ReleaseDomain) void {
                self.allocator.free(self.pairs);
                self.allocator.free(self.scratch);
                if (self.index_writer) |*writer| writer.retire(releases);
                if (self.value_writer) |*writer| writer.retire(releases);
            }

            fn sorted(self: *const Output) []const Pair {
                return if (self.from_scratch) self.scratch else self.pairs;
            }
        };

        pub fn prepare(fiber: *Fiber, _: [1]Value, params: GradeParams, length: usize) error{OutOfMemory}!Output {
            const pairs = try fiber.allocator.alloc(Pair, length);
            errdefer fiber.allocator.free(pairs);
            return .{
                .allocator = fiber.allocator,
                .params = params,
                .pairs = pairs,
                .scratch = try fiber.allocator.alloc(Pair, length),
            };
        }

        pub fn chunk(params: GradeParams, operands: [1]Value, output: *Output, range: kernel_flat.Chunk, _: *Fiber) MachineError!void {
            const keys = heap.leafElements(kind, operands[0].list);
            switch (output.phase) {
                .initialize => for (output.pairs[range.start..range.end], range.start..) |*pair, position| {
                    const key = sortKey(keys[position]);
                    pair.* = .{ .key = if (params.descending) ~key else key, .position = position };
                },
                // Each range sorts every run that starts inside it, and it is
                // charged one unit per element of the range.
                .runs => {
                    var position = std.mem.alignForward(usize, range.start, run_width);
                    while (position < range.end) : (position += run_width) {
                        sortRun(output.pairs[position..@min(position + run_width, output.pairs.len)]);
                    }
                },
                .merge => merge(output, range.len()),
                .output => {
                    const pairs = output.sorted()[range.start..range.end];
                    if (output.params.sorted_values) {
                        const out = output.value_writer.?.unpublishedRange(range.start, range.len());
                        // A descending key is complemented, so only an
                        // ascending key of the element type is the element.
                        const key_is_element = Key == Element and !output.params.descending;
                        for (out, pairs) |*target, pair| target.* = if (key_is_element) pair.key else keys[pair.position];
                    } else {
                        const out = output.index_writer.?.unpublishedRange(range.start, range.len());
                        for (out, pairs) |*target, pair| target.* = @intCast(pair.position);
                    }
                },
            }
        }

        pub fn next(fiber: *Fiber, output: *Output) MachineError!?usize {
            const count = output.pairs.len;
            switch (output.phase) {
                .initialize => {
                    output.phase = .runs;
                    return count;
                },
                .runs => {},
                .merge => {
                    output.width *|= 2;
                    output.from_scratch = !output.from_scratch;
                },
                .output => return null,
            }
            if (output.width < count) {
                output.phase = .merge;
                output.start = 0;
                output.left = 0;
                output.right = @min(output.width, count);
                output.output = 0;
                return count;
            }
            if (output.params.sorted_values) {
                output.value_writer = try .init(fiber.allocator, count);
            } else {
                output.index_writer = try .init(fiber.allocator, count);
            }
            output.phase = .output;
            return count;
        }

        pub fn finish(output: *Output) Value {
            output.allocator.free(output.pairs);
            output.allocator.free(output.scratch);
            return if (output.value_writer) |*writer| writer.finish() else output.index_writer.?.finish();
        }

        fn sortKey(item: Element) Key {
            if (Element != f64) return item;
            const bits: u64 = @bitCast(if (item == 0) 0.0 else item);
            return if (bits >> 63 == 1) ~bits else bits | 1 << 63;
        }

        /// Whether `right` must precede `left`. This holds only when `right`
        /// is strictly less, so that equal keys keep their input order.
        fn before(right: Key, left: Key) bool {
            return right < left;
        }

        fn sortRun(run: []Pair) void {
            for (1..run.len) |index| {
                const item = run[index];
                var hole = index;
                while (hole != 0 and before(item.key, run[hole - 1].key)) : (hole -= 1) run[hole] = run[hole - 1];
                run[hole] = item;
            }
        }

        /// Merges the next `budget` pairs of the current pass.
        fn merge(self: *Output, budget: usize) void {
            const count = self.pairs.len;
            var produced: usize = 0;
            while (produced != budget) {
                const middle = @min(self.start + self.width, count);
                const end = @min(middle + self.width, count);
                if (self.output == end) {
                    self.start = end;
                    self.left = self.start;
                    self.right = @min(self.start +| self.width, count);
                    continue;
                }
                const source = self.sorted();
                const destination = if (self.from_scratch) self.pairs else self.scratch;
                // The loop keeps the cursors in locals. If it stored them
                // through `self`, each store would feed the loads for the next
                // element.
                const limit = self.output + @min(budget - produced, end - self.output);
                var left = self.left;
                var right = self.right;
                var output = self.output;
                while (output != limit and left != middle and right != end) : (output += 1) {
                    const take_right = before(source[right].key, source[left].key);
                    destination[output] = if (take_right) source[right] else source[left];
                    right += @intFromBool(take_right);
                    left += @intFromBool(!take_right);
                }
                if (output != limit) {
                    const from = if (left == middle) &right else &left;
                    const run = limit - output;
                    @memcpy(destination[output..][0..run], source[from.*..][0..run]);
                    from.* += run;
                    output += run;
                }
                produced += output - self.output;
                self.left = left;
                self.right = right;
                self.output = output;
            }
        }
    };
}

fn startTypedGrade(fiber: *Fiber, collection: *heap.OwnedValue, params: GradeParams) MachineError!bool {
    const count: usize = @intCast(collection.borrow().list.length());
    if (count == 0 or collection.borrow().list.kind() == .generic_spine) return false;
    const kind = collection.borrow().list.kind();
    inline for (order_leaf_kinds) |candidate| {
        if (kind == candidate) {
            try support.Kernel(GradeKernel(candidate)).run(fiber, .{collection}, params, count);
            return true;
        }
    }
    unreachable;
}

/// Implements `list dup grade at` in one pass. The grade kernel writes the
/// sorted values instead of the permutation that `at` would gather through.
/// The function consumes the list on top of the stack.
pub fn sortValues(fiber: *Fiber) MachineError!void {
    return startGrade(fiber, .values, false);
}

const CompareProgress = union(enum) { pending, complete: std.math.Order, not_comparable };

/// A cursor that computes `cmp`'s order on whole values. Numbers order with
/// numbers, chars with chars, and two lists by their first unequal element
/// pair and then by length. The cursor walks nested lists through an explicit
/// stack that holds one frame for each list pair entered, so nesting depth
/// costs heap frames rather than host stack. Each element pair takes one unit
/// from the caller's work budget. A pair of lists is compared only until the
/// first difference decides the order. The elements after that difference are
/// never visited, so they do not need to be comparable.
pub const CompareCursor = struct {
    frames: poll.ChunkStack(Frame),
    depth: usize = 0,
    /// The pair passed to `init`, held until the first `advance` classifies
    /// it.
    root: ?Pair,

    const Pair = struct { left: Value, right: Value };
    const Frame = struct { left: Value, right: Value, index: usize = 0 };

    pub fn init(allocator: std.mem.Allocator, left: Value, right: Value) CompareCursor {
        return .{ .frames = .init(allocator), .root = .{ .left = left, .right = right } };
    }

    pub fn deinit(self: *CompareCursor) void {
        self.frames.deinit();
        self.* = undefined;
    }

    pub fn advance(self: *CompareCursor, work: *poll.WorkBudget) error{OutOfMemory}!CompareProgress {
        if (self.root) |root| {
            self.root = null;
            if (root.left != .list or root.right != .list) return complete(root.left, root.right);
            try self.enter(root.left, root.right);
        }
        descend: while (true) {
            const frame = self.frames.topPtr().?;
            const shared: usize = @intCast(@min(frame.left.list.length(), frame.right.list.length()));
            // Typed lists of numbers or chars contain no lists, so their prefix
            // is searched in one run, as far as the budget allows.
            if (lexCompareCandidate(frame.left, frame.right)) {
                const end = frame.index + work.take(shared - frame.index);
                while (frame.index != end) : (frame.index += 1) {
                    const left = list.atUnchecked(frame.left, frame.index);
                    const right = list.atUnchecked(frame.right, frame.index);
                    const ordering = if (left == .char and right == .char)
                        std.math.order(left.char, right.char)
                    else
                        equal.compareScalars(left, right) catch return .not_comparable;
                    if (ordering != .eq) return .{ .complete = ordering };
                }
                if (frame.index != shared) return .pending;
            }
            while (frame.index != shared) {
                if (!work.spend()) return .pending;
                const left = list.atUnchecked(frame.left, frame.index);
                const right = list.atUnchecked(frame.right, frame.index);
                frame.index += 1;
                if (left == .list and right == .list) {
                    try self.enter(left, right);
                    continue :descend;
                }
                switch (complete(left, right)) {
                    .complete => |ordering| if (ordering != .eq) return .{ .complete = ordering },
                    else => |progress| return progress,
                }
            }
            const ordering = std.math.order(frame.left.list.length(), frame.right.list.length());
            _ = self.frames.pop();
            self.depth -= 1;
            if (ordering != .eq or self.depth == 0) return .{ .complete = ordering };
        }
    }

    fn enter(self: *CompareCursor, left: Value, right: Value) error{OutOfMemory}!void {
        try self.frames.push(.{ .left = left, .right = right });
        self.depth += 1;
    }

    /// Returns the order of a pair that is not two lists, which one scalar
    /// comparison decides.
    fn complete(left: Value, right: Value) CompareProgress {
        return .{ .complete = equal.compareScalars(left, right) catch return .not_comparable };
    }
};

/// The comparator that orders two positions of the graded list under `cmp`,
/// reversed for a descending grade. A pair that `cmp` cannot order ends the
/// sort, and the failure reports the later of the two positions.
const GradeComparator = struct {
    pub const Context = struct { graded: Value, descending: bool, allocator: std.mem.Allocator };
    pub const Error = error{ OutOfMemory, NotComparable };
    pub const Cursor = struct { compare: CompareCursor, position: usize, descending: bool };

    pub fn init(context: Context, left: usize, right: usize) Cursor {
        return .{
            .compare = .init(
                context.allocator,
                list.atUnchecked(context.graded, left),
                list.atUnchecked(context.graded, right),
            ),
            .position = @max(left, right),
            .descending = context.descending,
        };
    }

    pub fn advance(cursor: *Cursor, work: *poll.WorkBudget) Error!poll.Progress(std.math.Order) {
        return switch (try cursor.compare.advance(work)) {
            .pending => .pending,
            .not_comparable => error.NotComparable,
            .complete => |ordering| .{ .complete = if (cursor.descending) ordering.invert() else ordering },
        };
    }

    pub fn deinit(cursor: *Cursor) void {
        cursor.compare.deinit();
    }
};

const GradeSortCursor = poll.MergeSortCursor(usize, GradeComparator);

const CompareDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    left: heap.Owned(Value),
    right: heap.Owned(Value),
    cursor: heap.Owned(CompareCursor),
    pub fn advance(fiber: *Fiber, self: *CompareDriver) MachineError!machine.WorkProgress {
        return switch (try self.cursor.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .not_comparable => fiber.typeError(incomparable_pair),
            .complete => |ordering| .{ .output = .{ .int = switch (ordering) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            } } },
        };
    }
};

const GradeDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    collection: heap.Owned(Value),
    result: GradeResult,
    descending: bool,
    indices: heap.Owned([]usize),
    state: heap.Owned(State),

    /// The phases of a generic grade. The `validate` phase checks every
    /// element against the first element's order class, which settles every
    /// scalar pair. A pair of lists can still fail inside the sort, when `cmp`
    /// reaches an element pair that it cannot order.
    const State = union(enum) {
        validate: usize,
        initialize: usize,
        sort: heap.Owned(GradeSortCursor),
        prepare,
        prepare_values: struct { index: usize, values: heap.Owned([]Value) },
        materialize_values: struct {
            values: heap.Owned([]Value),
            materializer: heap.Owned(list.ValueMaterializer),
        },
        prepare_indices: struct {
            index: usize,
            writer: heap.Owned(heap.LeafWriter(.leaf_i64)),
        },
        complete_values: heap.Owned([]Value),
        complete,

        pub fn deinit(
            self: *State,
            releases: *heap.ReleaseDomain,
            allocator: std.mem.Allocator,
        ) void {
            switch (self.*) {
                .sort => |*sort| sort.deinit(releases, allocator),
                .prepare_values => |*prepare| prepare.values.deinit(releases, allocator),
                .materialize_values => |*materialize| {
                    materialize.materializer.deinit(releases, allocator);
                    materialize.values.deinit(releases, allocator);
                },
                .prepare_indices => |*prepare| prepare.writer.deinit(releases, allocator),
                .complete_values => |*values| values.deinit(releases, allocator),
                .validate, .initialize, .prepare, .complete => {},
            }
        }
    };

    pub fn advance(fiber: *Fiber, self: *GradeDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        while (!work.exhausted()) switch (self.state.borrowMut().*) {
            .validate => |*index| {
                const collection = gradedList(self.collection.borrow());
                const count = self.indices.borrow().len;
                if (count != 0) {
                    const class = orderClass(list.atUnchecked(collection, 0));
                    const end = index.* + work.take(count - index.*);
                    while (index.* != end) : (index.* += 1) {
                        if (class == null or orderClass(list.atUnchecked(collection, index.*)) != class)
                            return failIncomparable(fiber, index.*);
                    }
                }
                if (index.* == count) self.state.borrowMut().* = .{ .initialize = 0 };
            },
            .initialize => |*index| {
                const indices = self.indices.borrow();
                const end = index.* + work.take(indices.len - index.*);
                while (index.* != end) : (index.* += 1) indices[index.*] = index.*;
                if (index.* == indices.len) {
                    const sort = try GradeSortCursor.init(
                        fiber.allocator,
                        indices,
                        .{
                            .graded = gradedList(self.collection.borrow()),
                            .descending = self.descending,
                            .allocator = fiber.allocator,
                        },
                    );
                    self.state.borrowMut().* = .{ .sort = .init(sort) };
                }
            },
            .sort => |*sort| switch (sort.borrowMut().advance(work) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotComparable => return failIncomparable(fiber, sort.borrowMut().comparing().?.position),
            }) {
                .pending => return .stepped,
                .complete => {
                    sort.deinit(fiber.releases, fiber.allocator);
                    self.state.borrowMut().* = .prepare;
                    continue;
                },
            },
            .prepare => {
                if (self.result != .indices) {
                    const values = try fiber.allocator.alloc(
                        Value,
                        self.indices.borrow().len,
                    );
                    self.state.borrowMut().* = .{ .prepare_values = .{
                        .index = 0,
                        .values = .init(values),
                    } };
                } else {
                    const writer = try heap.LeafWriter(.leaf_i64).init(
                        fiber.allocator,
                        self.indices.borrow().len,
                    );
                    self.state.borrowMut().* = .{ .prepare_indices = .{
                        .index = 0,
                        .writer = .init(writer),
                    } };
                }
            },
            .prepare_values => |*prepare| {
                const values = prepare.values.borrow();
                const indices = self.indices.borrow();
                const end = prepare.index + work.take(indices.len - prepare.index);
                while (prepare.index != end) : (prepare.index += 1)
                    values[prepare.index] = list.atUnchecked(gatheredList(self.collection.borrow()), indices[prepare.index]);
                if (prepare.index == indices.len) {
                    const materializer = list.ValueMaterializer.init(
                        fiber.allocator,
                        values,
                    );
                    self.state.borrowMut().* = .{ .materialize_values = .{
                        .values = .init(prepare.values.take()),
                        .materializer = .init(materializer),
                    } };
                }
            },
            .prepare_indices => |*prepare| {
                const indices = self.indices.borrow();
                const end = prepare.index + work.take(indices.len - prepare.index);
                var block: [kernel_flat.block_size]i64 = undefined;
                var offset = prepare.index;
                while (offset != end) {
                    const piece_end = @min(offset + kernel_flat.block_size, end);
                    for (offset..piece_end) |index| block[index - offset] = @intCast(indices[index]);
                    prepare.writer.borrowMut().writeRange(offset, block[0 .. piece_end - offset]);
                    offset = piece_end;
                }
                prepare.index = end;
                if (prepare.index == indices.len) {
                    const result = prepare.writer.borrowMut().finish();
                    _ = prepare.writer.take();
                    self.state.borrowMut().* = .complete;
                    return .{ .output = result };
                }
            },
            .materialize_values => |*materialize| {
                return switch (try materialize.materializer.borrowMut().advance(work)) {
                    .pending => .stepped,
                    .complete => |result| completed: {
                        materialize.materializer.deinit(
                            fiber.releases,
                            fiber.allocator,
                        );
                        self.state.borrowMut().* = .{ .complete_values = .init(
                            materialize.values.take(),
                        ) };
                        break :completed .{ .output = result };
                    },
                };
            },
            .complete_values, .complete => unreachable,
        };
        return .stepped;
    }
};

fn distinctPrimitive(fiber: *Fiber) MachineError!void {
    var collection = try fiber.popList();
    defer collection.deinit();
    const count: usize = @intCast(collection.borrow().list.length());
    if (count != 0) {
        const kind = collection.borrow().list.kind();
        inline for (order_leaf_kinds) |candidate| {
            if (kind == candidate) return support.Kernel(DistinctKernel(candidate)).run(fiber, .{&collection}, {}, count);
        }
    }
    const results = try fiber.allocator.alloc(Value, count);
    try fiber.startDriver(DistinctDriver{
        .collection = .init(collection.take()),
        .results = .init(results),
    });
}

/// Returns the kernel for `distinct` over a typed leaf. The kernel makes one
/// hashed pass in input order, and it keeps an element when no kept element
/// equals it under the leaf's own `==`. As a result, zeros of either sign are
/// equal. Floats exclude NaN. Kept elements collect in a scratch buffer, and a
/// second phase copies them into a result of exact size.
fn DistinctKernel(comptime kind: value.HeapKind) type {
    const Element = heap.LeafElement(kind);
    return struct {
        pub const arity = 1;
        pub const Params = void;
        pub const Output = struct {
            allocator: std.mem.Allocator,
            /// An open-addressing table of positions into `kept`, each plus
            /// one. Zero marks an empty bucket.
            buckets: []usize,
            kept: []Element,
            kept_count: usize = 0,
            writer: ?heap.LeafWriter(kind) = null,

            pub fn retire(self: *Output, releases: *heap.ReleaseDomain) void {
                self.allocator.free(self.buckets);
                self.allocator.free(self.kept);
                if (self.writer) |*writer| writer.retire(releases);
            }

            /// Keeps `item` unless an equal element is already kept.
            fn keep(self: *Output, item: Element) void {
                const mask = self.buckets.len - 1;
                var bucket: usize = @intCast(hash(item) >> 32 & mask);
                while (self.buckets[bucket] != 0) : (bucket = (bucket + 1) & mask) {
                    if (self.kept[self.buckets[bucket] - 1] == item) return;
                }
                self.kept[self.kept_count] = item;
                self.kept_count += 1;
                self.buckets[bucket] = self.kept_count;
            }
        };

        pub fn prepare(fiber: *Fiber, _: [1]Value, _: void, length: usize) error{OutOfMemory}!Output {
            const allocator = fiber.allocator;
            const capacity = std.math.ceilPowerOfTwo(usize, @max(8, length * 2)) catch return error.OutOfMemory;
            const buckets = try allocator.alloc(usize, capacity);
            errdefer allocator.free(buckets);
            @memset(buckets, 0);
            return .{ .allocator = allocator, .buckets = buckets, .kept = try allocator.alloc(Element, length) };
        }

        pub fn chunk(_: void, operands: [1]Value, output: *Output, range: kernel_flat.Chunk, _: *Fiber) MachineError!void {
            if (output.writer) |*writer| return writer.writeRange(range.start, output.kept[range.start..range.end]);
            for (heap.leafElements(kind, operands[0].list)[range.start..range.end]) |item| output.keep(item);
        }

        pub fn next(fiber: *Fiber, output: *Output) MachineError!?usize {
            if (output.writer != null) return null;
            output.writer = try .init(fiber.allocator, output.kept_count);
            return output.kept_count;
        }

        pub fn finish(output: *Output) Value {
            output.allocator.free(output.buckets);
            output.allocator.free(output.kept);
            return output.writer.?.finish();
        }

        fn hash(item: Element) u64 {
            const bits: u64 = if (Element == f64)
                @bitCast(if (item == 0) 0.0 else item)
            else if (Element == i64)
                @bitCast(item)
            else
                item;
            return bits *% 0x9E37_79B9_7F4A_7C15;
        }
    };
}

const DistinctDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    collection: heap.Owned(Value),
    results: heap.Owned([]Value),
    result_count: usize = 0,
    item_index: usize = 0,
    candidate: usize = 0,
    matcher: ?heap.Owned(equal.MatchCursor) = null,
    materializer: ?heap.Owned(list.ValueMaterializer) = null,

    pub fn advance(fiber: *Fiber, self: *DistinctDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        while (!work.exhausted()) {
            if (self.materializer) |*materializer| {
                return switch (try materializer.borrowMut().advance(work)) {
                    .pending => .stepped,
                    .complete => |result| completed: {
                        materializer.deinit(fiber.releases, fiber.allocator);
                        self.materializer = null;
                        break :completed .{ .output = result };
                    },
                };
            }
            if (self.item_index == self.results.borrow().len) {
                self.materializer = .init(list.ValueMaterializer.init(
                    fiber.allocator,
                    self.results.borrow()[0..self.result_count],
                ));
                continue;
            }
            if (self.candidate == self.result_count) {
                self.results.borrow()[self.result_count] = list.atUnchecked(
                    self.collection.borrow(),
                    self.item_index,
                );
                self.result_count += 1;
                self.item_index += 1;
                self.candidate = 0;
                _ = work.spend();
                continue;
            }
            if (self.matcher == null) self.matcher = .init(try equal.MatchCursor.init(
                fiber.allocator,
                self.results.borrow()[self.candidate],
                list.atUnchecked(self.collection.borrow(), self.item_index),
            ));
            switch (try self.matcher.?.borrowMut().advance(work)) {
                .pending => _ = work.spend(),
                .complete => |matches| {
                    self.matcher.?.deinit(fiber.releases, fiber.allocator);
                    self.matcher = null;
                    if (matches) {
                        self.item_index += 1;
                        self.candidate = 0;
                    } else self.candidate += 1;
                    _ = work.spend();
                },
            }
        }
        return .stepped;
    }
};

fn groupPrimitive(fiber: *Fiber) MachineError!void {
    var collection = try fiber.popList();
    defer collection.deinit();
    try fiber.startDriver(GroupDriver{ .collection = .init(collection.take()) });
}

fn groupColumnsPrimitive(fiber: *Fiber) MachineError!void {
    var collection = try fiber.popList();
    defer collection.deinit();
    try fiber.startDriver(GroupDriver{ .collection = .init(collection.take()), .columns = true });
}

const GroupDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    collection: heap.Owned(Value),
    columns: bool = false,
    row_count: usize = 0,
    key_rows: ?heap.Owned([]usize) = null,
    buckets: ?heap.Owned([]usize) = null,
    hashes: ?heap.Owned([]u64) = null,
    hasher: ?heap.Owned(equal.HashCursor) = null,
    row_hash: u64 = 0,
    cell: usize = 0,
    key_builder: ?heap.Owned(heap.OwnedValueBuffer) = null,
    key_values: ?heap.Owned(heap.OwnedValueBuffer) = null,
    keys: ?heap.Owned([]Value) = null,
    assignments: ?heap.Owned([]usize) = null,
    frequencies: ?heap.Owned([]usize) = null,
    offsets: ?heap.Owned([]usize) = null,
    cursors: ?heap.Owned([]usize) = null,
    indices: ?heap.Owned([]i64) = null,
    phase: enum { validate, allocate, initialize, hash, scan, key, typed_assign, offsets, cursors, scatter, groups, dictionary } = .validate,
    /// Whether the collection is one typed leaf. Such a leaf is grouped by its
    /// elements' match keys in one bulk pass, with no boxed reads, no hash
    /// cursors, and no per-element matching.
    typed: bool = false,
    item_index: usize = 0,
    key_count: usize = 0,
    candidate: usize = 0,
    index: usize = 0,
    matcher: ?heap.Owned(equal.MatchCursor) = null,
    group_writer: ?heap.Owned(heap.LeafWriter(.leaf_i64)) = null,
    group_fill: usize = 0,
    dict_materializer: ?heap.Owned(dict.Materializer) = null,
    group_values: ?heap.Owned(heap.OwnedValueBuffer) = null,

    fn allocate(self: *GroupDriver, fiber: *Fiber) error{OutOfMemory}!void {
        const allocator = fiber.allocator;
        const count = self.row_count;
        self.key_rows = .init(try allocator.alloc(usize, count));
        const capacity = std.math.ceilPowerOfTwo(usize, std.math.add(usize, std.math.mul(usize, count, 2) catch return error.OutOfMemory, 1) catch return error.OutOfMemory) catch return error.OutOfMemory;
        self.buckets = .init(try allocator.alloc(usize, capacity));
        self.hashes = .init(try allocator.alloc(u64, count));
        if (self.columns) self.key_values = .init(try .init(fiber.releases, count));
        self.keys = .init(try allocator.alloc(Value, count));
        self.assignments = .init(try allocator.alloc(usize, count));
        self.frequencies = .init(try allocator.alloc(usize, count));
        self.offsets = .init(try allocator.alloc(usize, count + 1));
        self.cursors = .init(try allocator.alloc(usize, count));
        self.indices = .init(try allocator.alloc(i64, count));
        self.group_values = .init(try .init(fiber.releases, count));
        self.offsets.?.borrow()[0] = 0;
        self.phase = .initialize;
    }

    fn cellCount(self: *const GroupDriver) usize {
        return if (self.columns) @intCast(self.collection.borrow().list.length()) else 1;
    }
    fn cellValue(self: *const GroupDriver, row: usize, column: usize) Value {
        const source = self.collection.borrow();
        return list.atUnchecked(if (self.columns) list.atUnchecked(source, column) else source, row);
    }
    /// Returns the scalar value that one typed leaf element represents.
    fn leafValue(comptime kind: value.HeapKind, item: heap.LeafElement(kind)) Value {
        return switch (kind) {
            .leaf_u8, .leaf_i64 => .{ .int = item },
            .leaf_f64 => .{ .float = item },
            .leaf_char1, .leaf_char2, .leaf_char4 => .{ .char = item },
            .generic_spine, .dict, .task, .port, .address => unreachable,
        };
    }

    /// Assigns `rows` of a typed leaf to groups. The open-addressing table
    /// `buckets` holds group numbers, each plus one. A group's key is the element
    /// of its first row.
    fn assignTyped(self: *GroupDriver, comptime kind: value.HeapKind, rows: usize, releases: *heap.ReleaseDomain) void {
        var reader = heap.LeafReader(kind).acquire(self.collection.borrow().list);
        defer reader.release(releases);
        const items = reader.slice();
        const buckets = self.buckets.?.borrow();
        const mask = buckets.len - 1;
        const key_rows = self.key_rows.?.borrow();
        const assignments = self.assignments.?.borrow();
        const frequencies = self.frequencies.?.borrow();
        for (self.item_index..self.item_index + rows) |row| {
            const key = equal.LeafMatchKey.of(kind, items[row]);
            var bucket: usize = @intCast(key.hash() >> 32 & mask);
            const group = while (buckets[bucket] != 0) : (bucket = (bucket + 1) & mask) {
                const existing = buckets[bucket] - 1;
                if (equal.LeafMatchKey.of(kind, items[key_rows[existing]]).eql(key)) break existing;
            } else fresh: {
                const fresh = self.key_count;
                self.keys.?.borrow()[fresh] = leafValue(kind, items[row]);
                key_rows[fresh] = row;
                frequencies[fresh] = 0;
                buckets[bucket] = fresh + 1;
                self.key_count += 1;
                break :fresh fresh;
            };
            assignments[row] = group;
            frequencies[group] += 1;
        }
        self.item_index += rows;
    }

    fn assigned(self: *GroupDriver, group: usize) void {
        self.assignments.?.borrow()[self.item_index] = group;
        self.frequencies.?.borrow()[group] += 1;
        self.item_index += 1;
        self.cell = 0;
        self.row_hash = 0;
        self.phase = .hash;
    }

    pub fn advance(fiber: *Fiber, self: *GroupDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        while (!work.exhausted()) switch (self.phase) {
            .validate => {
                const source = self.collection.borrow();
                if (!self.columns) {
                    self.row_count = @intCast(source.list.length());
                    self.typed = source.list.kind() != .generic_spine;
                    self.phase = .allocate;
                    continue;
                }
                if (source.list.length() == 0) return fiber.fail(.shape, "group-columns requires at least one column");
                if (self.index == source.list.length()) {
                    self.index = 0;
                    self.phase = .allocate;
                    continue;
                }
                const column = list.atUnchecked(source, self.index);
                if (column != .list) return fiber.typeError("a list of columns");
                if (self.index == 0) self.row_count = @intCast(column.list.length());
                if (column.list.length() != self.row_count) return fiber.fail(.shape, "group-columns requires equal-length columns");
                self.index += 1;
                _ = work.spend();
            },
            .allocate => try self.allocate(fiber),
            .initialize => {
                const buckets = self.buckets.?.borrow();
                if (self.index == buckets.len) {
                    self.index = 0;
                    self.phase = if (self.typed) .typed_assign else .hash;
                    continue;
                }
                const granted = work.take(buckets.len - self.index);
                @memset(buckets[self.index..][0..granted], 0);
                self.index += granted;
            },
            .typed_assign => {
                if (self.item_index == self.row_count) {
                    self.phase = .offsets;
                    self.index = 0;
                    continue;
                }
                const rows = work.take(self.row_count - self.item_index);
                switch (self.collection.borrow().list.kind()) {
                    inline .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => |kind| self.assignTyped(kind, rows, fiber.releases),
                    .generic_spine, .dict, .task, .port, .address => unreachable,
                }
            },
            .hash => {
                if (self.item_index == self.row_count) {
                    self.phase = .offsets;
                    self.index = 0;
                    continue;
                }
                if (self.cell == self.cellCount()) {
                    self.candidate = @intCast(self.row_hash & (self.buckets.?.borrow().len - 1));
                    self.cell = 0;
                    self.phase = .scan;
                    continue;
                }
                const item = self.cellValue(self.item_index, self.cell);
                const hash_value = if (equal.scalarHash(item)) |h| scalar: {
                    _ = work.spend();
                    break :scalar h;
                } else blk: {
                    if (self.hasher == null) self.hasher = .init(try equal.HashCursor.init(fiber.allocator, item));
                    const progress = try self.hasher.?.borrowMut().advance(work);
                    switch (progress) {
                        .pending => continue,
                        .complete => |h| {
                            self.hasher.?.deinit(fiber.releases, fiber.allocator);
                            self.hasher = null;
                            break :blk h;
                        },
                    }
                };
                self.row_hash = std.math.rotl(u64, self.row_hash, 13) ^ hash_value;
                self.cell += 1;
            },
            .scan => {
                const buckets = self.buckets.?.borrow();
                const encoded = buckets[self.candidate];
                if (encoded == 0) {
                    self.phase = .key;
                    self.cell = 0;
                    continue;
                }
                const group = encoded - 1;
                if (self.hashes.?.borrow()[group] != self.row_hash) {
                    self.candidate = (self.candidate + 1) & (buckets.len - 1);
                    _ = work.spend();
                    continue;
                }
                if (self.cell == self.cellCount()) {
                    self.assigned(group);
                    continue;
                }
                const left = self.cellValue(self.key_rows.?.borrow()[group], self.cell);
                const right = self.cellValue(self.item_index, self.cell);
                if (equal.matchWithoutStructure(left, right)) |matches| {
                    if (matches) self.cell += 1 else {
                        self.cell = 0;
                        self.candidate = (self.candidate + 1) & (buckets.len - 1);
                    }
                    _ = work.spend();
                    continue;
                }
                if (self.matcher == null) self.matcher = .init(try equal.MatchCursor.init(fiber.allocator, left, right));
                const progress = try self.matcher.?.borrowMut().advance(work);
                switch (progress) {
                    .pending => {},
                    .complete => |matches| {
                        self.matcher.?.deinit(fiber.releases, fiber.allocator);
                        self.matcher = null;
                        if (matches) self.cell += 1 else {
                            self.cell = 0;
                            self.candidate = (self.candidate + 1) & (buckets.len - 1);
                        }
                    },
                }
            },
            .key => {
                if (self.columns) {
                    if (self.key_builder == null) self.key_builder = .init(try .init(fiber.releases, self.cellCount()));
                    if (self.cell != self.cellCount()) {
                        self.key_builder.?.borrowMut().appendBorrowed(self.cellValue(self.item_index, self.cell));
                        self.cell += 1;
                        _ = work.spend();
                        continue;
                    }
                    const key = self.key_builder.?.borrowMut().takeList();
                    self.key_builder = null;
                    self.keys.?.borrow()[self.key_count] = key;
                    self.key_values.?.borrowMut().appendOwned(key);
                } else self.keys.?.borrow()[self.key_count] = self.cellValue(self.item_index, 0);
                self.key_rows.?.borrow()[self.key_count] = self.item_index;
                self.hashes.?.borrow()[self.key_count] = self.row_hash;
                self.frequencies.?.borrow()[self.key_count] = 0;
                self.buckets.?.borrow()[self.candidate] = self.key_count + 1;
                self.key_count += 1;
                self.assigned(self.key_count - 1);
                _ = work.spend();
            },
            .offsets => {
                if (self.index == self.key_count) {
                    self.phase = .cursors;
                    self.index = 0;
                    continue;
                }
                const offsets = self.offsets.?.borrow();
                const frequencies = self.frequencies.?.borrow();
                const end = self.index + work.take(self.key_count - self.index);
                while (self.index != end) : (self.index += 1)
                    offsets[self.index + 1] = offsets[self.index] + frequencies[self.index];
            },
            .cursors => {
                if (self.index == self.key_count) {
                    self.phase = .scatter;
                    self.index = 0;
                    continue;
                }
                const granted = work.take(self.key_count - self.index);
                @memcpy(
                    self.cursors.?.borrow()[self.index..][0..granted],
                    self.offsets.?.borrow()[self.index..][0..granted],
                );
                self.index += granted;
            },
            .scatter => {
                if (self.index == self.assignments.?.borrow().len) {
                    self.phase = .groups;
                    self.index = 0;
                    continue;
                }
                const assignments = self.assignments.?.borrow();
                const indices = self.indices.?.borrow();
                const cursors = self.cursors.?.borrow();
                const end = self.index + work.take(assignments.len - self.index);
                while (self.index != end) : (self.index += 1) {
                    const group_index = assignments[self.index];
                    indices[cursors[group_index]] = @intCast(self.index);
                    cursors[group_index] += 1;
                }
            },
            .groups => {
                if (self.index == self.key_count) {
                    self.dict_materializer = .init(try dict.Materializer.initBorrowedSlices(
                        fiber.allocator,
                        self.keys.?.borrow()[0..self.key_count],
                        self.group_values.?.borrow().values(),
                        false,
                    ));
                    self.phase = .dictionary;
                    continue;
                }
                const start = self.offsets.?.borrow()[self.index];
                const end = self.offsets.?.borrow()[self.index + 1];
                if (self.group_writer == null) self.group_writer = .init(try heap.LeafWriter(.leaf_i64).init(
                    fiber.allocator,
                    end - start,
                ));
                const copied = work.take(end - start - self.group_fill);
                self.group_writer.?.borrowMut().writeRange(
                    self.group_fill,
                    self.indices.?.borrow()[start + self.group_fill .. start + self.group_fill + copied],
                );
                self.group_fill += copied;
                if (self.group_fill != end - start) return .stepped;
                const group = self.group_writer.?.borrowMut().finish();
                self.group_writer = null;
                self.group_fill = 0;
                self.group_values.?.borrowMut().appendOwned(group);
                self.index += 1;
                if (work.exhausted()) return .stepped;
            },
            .dictionary => switch (try self.dict_materializer.?.borrowMut().advance(work)) {
                .pending => return .stepped,
                .duplicate_key => unreachable,
                .complete => |result| {
                    self.dict_materializer.?.deinit(fiber.releases, fiber.allocator);
                    self.dict_materializer = null;
                    self.group_values.?.deinit(fiber.releases, fiber.allocator);
                    self.group_values = null;
                    return .{ .output = result };
                },
            },
        };
        return .stepped;
    }
};
