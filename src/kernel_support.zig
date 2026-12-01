//! The contracts that every kernel family shares: the operation enums, the
//! typed kernel executor (`Kernel`), and the rule for when a result may reuse
//! an operand's buffer.
const std = @import("std");
const builtin = @import("builtin");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const machine = @import("machine.zig");
const flat = @import("kernel_flat.zig");
const idioms = @import("idioms.zig");
const env = @import("env.zig");
const poll = @import("poll.zig");

pub const Value = value.Value;
pub const HeapKind = value.HeapKind;
pub const Fiber = machine.Fiber;
pub const MachineError = machine.MachineError;

/// Returns the primitive for the kernel word `spelling`. When the idiom
/// registry has idioms that start with this word, the returned primitive is a
/// wrapper. The wrapper first checks whether the words that follow continue one
/// of those idioms, and if so, the idiom runs instead of the word. A word that
/// starts no idiom keeps its primitive unchanged, so it costs nothing. Every
/// kernel family binds its words through this function. As a result, a new
/// idiom needs only its registry entry, and recognition compares against the
/// same function pointer that the binding holds.
pub fn headed(comptime spelling: []const u8, comptime primitive: env.PrimitiveImpl) env.PrimitiveImpl {
    const found = comptime idioms.firstPhraseEntry(spelling);
    const first = found orelse return primitive;
    return struct {
        fn run(fiber: *Fiber) MachineError!void {
            if (try fiber.continuesPhrase(first)) return;
            return @call(.always_inline, primitive, .{fiber});
        }
    }.run;
}

pub const max_depth: usize = 256;

pub const PervasiveSelectorProgress = union(enum) {
    pending,
    leaf: Value,
    depth_exceeded,
    complete,
};

/// A cursor that walks a nested list selector in left-to-right leaf order and
/// does not interpret the leaves. Each collection kernel validates the leaves
/// itself, because an index selector requires integers while a dictionary
/// selector accepts every whole-value atom.
pub const PervasiveSelectorCursor = struct {
    pub const owned_disposal: heap.OwnedDisposal = .retire;

    const Frame = union(enum) {
        node: struct { selector: Value, depth: usize },
        children: struct { selectors: Value, depth: usize, index: usize },
    };

    frames: poll.ChunkStack(Frame),

    pub fn init(
        allocator: std.mem.Allocator,
        selector: Value,
    ) error{OutOfMemory}!PervasiveSelectorCursor {
        var frames = poll.ChunkStack(Frame).init(allocator);
        errdefer frames.deinit();
        try frames.push(.{ .node = .{ .selector = selector, .depth = 0 } });
        return .{ .frames = frames };
    }

    pub fn retire(self: *PervasiveSelectorCursor, releases: *heap.ReleaseDomain) void {
        self.frames.retire(releases);
    }

    pub fn advanceOne(self: *PervasiveSelectorCursor) error{OutOfMemory}!PervasiveSelectorProgress {
        const frame = self.frames.pop() orelse return .complete;
        return switch (frame) {
            .node => |node| node_result: {
                if (node.selector != .list) break :node_result .{ .leaf = node.selector };
                if (node.depth >= max_depth) break :node_result .depth_exceeded;
                try self.frames.push(.{ .children = .{
                    .selectors = node.selector,
                    .depth = node.depth + 1,
                    .index = 0,
                } });
                break :node_result .pending;
            },
            .children => |children| children_result: {
                if (children.index == children.selectors.list.length())
                    break :children_result .pending;
                try self.frames.reserve(2);
                self.frames.pushReserved(.{ .children = .{
                    .selectors = children.selectors,
                    .depth = children.depth,
                    .index = children.index + 1,
                } });
                self.frames.pushReserved(.{ .node = .{
                    .selector = list.atUnchecked(children.selectors, children.index),
                    .depth = children.depth,
                } });
                break :children_result .pending;
            },
        };
    }
};

/// The scheduler's kernel interval, re-exported so that typed loops can bound a
/// range without importing the machine. The fiber's `advanceKernel` remains
/// the only function that charges the budget.
pub const poll_quantum: usize = machine.kernel_poll_quantum;

/// Whether the selected target can execute packed i64 multiplication without
/// scalarizing the vector loop. Benchmark classification and kernel dispatch
/// share this predicate so `--explicit-simd-only` describes the loop that will
/// actually run.
pub fn targetHasNativePackedI64Multiply() bool {
    return switch (builtin.cpu.arch) {
        .aarch64 => builtin.cpu.has(.aarch64, .sve),
        .x86, .x86_64 => builtin.cpu.has(.x86, .avx512dq),
        .riscv32, .riscv64 => builtin.cpu.has(.riscv, .v),
        .wasm32, .wasm64 => std.simd.suggestVectorLength(i64) != null,
        else => false,
    };
}

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    int_div,
    mod,
    pow,
    atan2,
    min,
    max,
    eq,
    ne,
    lt,
    gt,
    le,
    ge,
    and_word,
    or_word,
    band,
    bor,
    bxor,
    bsl,
    bsr,
    wrap_add,
    wrap_sub,
    wrap_mul,

    pub fn spelling(self: BinaryOp) []const u8 {
        return switch (self) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .int_div => "div",
            .mod => "mod",
            .pow => "pow",
            .atan2 => "atan2",
            .min => "min",
            .max => "max",
            .eq => "=",
            .ne => "not=",
            .lt => "<",
            .gt => ">",
            .le => "<=",
            .ge => ">=",
            .and_word => "and",
            .or_word => "or",
            .band => "band",
            .bor => "bor",
            .bxor => "bxor",
            .bsl => "bsl",
            .bsr => "bsr",
            .wrap_add => "+%",
            .wrap_sub => "-%",
            .wrap_mul => "*%",
        };
    }
};

pub const UnaryOp = enum {
    neg,
    abs,
    sqrt,
    floor,
    ceil,
    round,
    exp,
    log,
    sin,
    cos,
    not_word,
    bnot,

    pub fn spelling(self: UnaryOp) []const u8 {
        return switch (self) {
            .neg => "neg",
            .abs => "abs",
            .sqrt => "sqrt",
            .floor => "floor",
            .ceil => "ceil",
            .round => "round",
            .exp => "exp",
            .log => "log",
            .sin => "sin",
            .cos => "cos",
            .not_word => "not",
            .bnot => "bnot",
        };
    }
};

/// The operations of the sequence kernel family. As with every kernel family,
/// the family's installer iterates this same enum.
pub const SequenceOp = enum {
    at,
    of,
    where,
    first_where,
    in_word,
    has_word,
    raze,
    cat,
    take,
    drop,
    reverse,
    first,
    rest,
    find,
    range,
    shape,
    len,
    flip,
    reshape,
    cut,
    windows,
    rotate,
    cons,

    pub fn spelling(self: SequenceOp) []const u8 {
        return switch (self) {
            .at => "at",
            .of => "of",
            .where => "where",
            .first_where => "first-where",
            .in_word => "in?",
            .has_word => "has?",
            .raze => "raze",
            .cat => "cat",
            .take => "take",
            .drop => "drop",
            .reverse => "reverse",
            .first => "first",
            .rest => "rest",
            .find => "find",
            .range => "range",
            .shape => "shape",
            .len => "len",
            .flip => "flip",
            .reshape => "reshape",
            .cut => "cut",
            .windows => "windows",
            .rotate => "rotate",
            .cons => "cons",
        };
    }
};

pub const OrderOp = enum {
    cmp,
    grade,
    grade_down,
    distinct,
    group,
    group_columns,

    pub fn spelling(self: OrderOp) []const u8 {
        return switch (self) {
            .cmp => "cmp",
            .grade => "grade",
            .grade_down => "grade-down",
            .distinct => "distinct",
            .group => "group",
            .group_columns => "group-columns",
        };
    }
};

pub const DictOp = enum {
    put,
    del,

    pub fn spelling(self: DictOp) []const u8 {
        return switch (self) {
            .put => "put",
            .del => "del",
        };
    }
};

pub const TextOp = enum {
    str,

    pub fn spelling(self: TextOp) []const u8 {
        return switch (self) {
            .str => "str",
        };
    }
};

/// Returns the executor for a typed kernel. A typed kernel computes `length`
/// result positions, one range at a time. The kernel's `Spec` defines only what
/// one range computes. This executor decides everything else, once for every
/// kernel: whether the kernel runs inline or as a driver, how its work is
/// charged, who holds its operands, and what happens to its output when it
/// fails.
///
/// `Spec` declares:
/// - `arity`: the number of operands the kernel reads. Each spec declares
///   exactly the operands it uses, so that no call holds an operand that the
///   kernel does not read.
/// - `Params`: the values the kernel needs besides its operands.
/// - `Output`: the result under construction. `retire(releases)` abandons an
///   unfinished output, and it is also the output's `heap.Owned` disposal in a
///   driver.
/// - `prepare(fiber, operands, params, length) !Output`: allocates or adopts
///   the result before any range runs.
/// - `chunk(params, operands, *Output, range, context)`: computes one range,
///   and reports the first fault it finds.
/// - `finish(*Output) Value`: returns the finished result as a value.
/// - optional `result: ?ResultShape`: declares that the kernel's result is one
///   leaf. The executor then prepares that leaf itself. The leaf takes over an
///   operand's buffer whenever the shape says that the loop permits it and the
///   call alone holds that buffer. `prepare` then takes the prepared
///   `LeafResult` as a fifth argument, and `leafResult(*Output) *LeafResult`
///   returns it when it is not the whole output. A kernel that declares
///   `result` may also declare these functions:
///   - `resultLength(params, operands, length) usize` returns the result's
///     length when it differs from `length`.
///   - `mayOverwrite(params) bool` returns false to stop the executor from
///     reusing the declared operands, for a kernel whose structure depends on
///     its parameters.
///   - `positions(params, aliased, length) usize` returns the work that is left
///     when the result took over an operand that already holds most of it.
///   Every kernel whose result fits this shape declares it. As a result, the
///   executor decides buffer reuse in one place for all kernels, and no kernel
///   claims a buffer itself.
/// - optional `done(*const Output) bool`: declares that the kernel can finish
///   early, as a search does. The kernel then runs one range at a time, is
///   charged for each range as it runs, and stops as soon as `done` returns
///   true.
/// - optional `next(context, *Output) !?usize`: declares that the kernel runs
///   in phases. After a phase's positions are computed, or after `done`
///   returns true, `next` returns the number of positions in the following
///   phase, or null when the result is ready. A phase's length can depend on
///   what earlier phases computed. For example, the length of a fill's second
///   phase comes from its counting pass. `length` is the length of the first
///   phase.
///
/// Operands are `Value` views, which stay valid while their references are
/// held. A slice of an operand is therefore derived again for every range.
pub fn Kernel(comptime Spec: type) type {
    return struct {
        pub const Operands = [Spec.arity]Value;
        /// The caller's references to the operands.
        pub const Owners = [Spec.arity]*heap.OwnedValue;

        const shape: ?ResultShape = if (@hasDecl(Spec, "result")) Spec.result else null;
        const Result = if (shape) |declared| LeafResult(declared.kind) else void;

        /// The operands that this call owns, and whose buffers the result may
        /// therefore take over. At top level the call owns all of them. Inside
        /// pervasion it owns only operand 0, when the caller passes a root
        /// owner, and otherwise none.
        const Ownership = enum { all, first, none };

        /// Returns the prepared output. When the kernel declares a result
        /// leaf, this function prepares that leaf as well.
        inline fn prepareOutput(fiber: *Fiber, operands: Operands, ownership: Ownership, params: Spec.Params, length: usize) MachineError!Spec.Output {
            if (comptime shape == null) return Spec.prepare(fiber, operands, params, length);
            const result_length = if (comptime @hasDecl(Spec, "resultLength")) Spec.resultLength(params, operands, length) else length;
            var result = try prepareResult(fiber, operands, ownership, params, result_length);
            if (comptime Spec.Output == Result) return result;
            return Spec.prepare(fiber, operands, params, length, result) catch |err| {
                result.retire(fiber.releases);
                return err;
            };
        }

        /// Returns the kernel's result leaf. This is the only place where a
        /// kernel's result takes over an operand's buffer. The result reuses
        /// an operand's buffer only when the operand is declared overwritable,
        /// the call owns it, and the call's own references are the only
        /// references to it. One operand may appear at more than one position.
        /// The buffer must also have room for the result and hold elements of
        /// the result's width. Otherwise the function allocates a fresh leaf.
        inline fn prepareResult(fiber: *Fiber, operands: Operands, ownership: Ownership, params: Spec.Params, length: usize) error{OutOfMemory}!Result {
            const declared = shape.?;
            inline for (declared.overwritable) |position| reuse: {
                switch (ownership) {
                    .all => {},
                    .first => if (position != 0) break :reuse,
                    .none => break :reuse,
                }
                if (comptime @hasDecl(Spec, "mayOverwrite")) if (!Spec.mayOverwrite(params)) break :reuse;
                const operand = operands[position];
                if (operand != .list) break :reuse;
                // The same list may appear at several operand positions. The
                // loop's overwrite guarantee covers the list only if every one
                // of those positions is declared overwritable.
                var references: u32 = 0;
                var covered = true;
                inline for (operands, 0..) |other, other_position| {
                    if (other == .list and other.list == operand.list) {
                        references += 1;
                        if (comptime !contains(declared.overwritable, other_position)) covered = false;
                    }
                }
                if (!covered) break :reuse;
                // Inside pervasion the call owns only operand 0. A reference
                // to the same list at any other position belongs to the
                // structure being descended, so the buffer cannot be reused.
                if (ownership == .first and references != 1) break :reuse;
                if (adopt(declared.kind, operand, references, length)) |claimed| {
                    var result = claimed;
                    result.adopted = position;
                    return result;
                }
            }
            return allocate(declared.kind, fiber, length);
        }

        /// The positions left to compute once the output is prepared.
        fn workLength(params: Spec.Params, output: *const Spec.Output, length: usize) usize {
            if (comptime shape == null or !@hasDecl(Spec, "positions")) return length;
            return Spec.positions(params, resultOf(output).aliased(), length);
        }

        fn contains(comptime positions: []const usize, comptime position: usize) bool {
            for (positions) |candidate| if (candidate == position) return true;
            return false;
        }

        fn resultOf(output: *const Spec.Output) *const Result {
            if (comptime Spec.Output == Result) return output;
            return Spec.leafResult(@constCast(output));
        }

        /// Runs the kernel and pushes its result. When the turn's remaining
        /// kernel budget covers the work, the whole work runs here as one range
        /// and is charged once. In that case the kernel reads the operands
        /// through the caller's references, and the caller releases them after
        /// the result is pushed. Otherwise the references move into a driver
        /// that computes one budgeted range per step. A kernel that declares
        /// `done` or `next` runs through `runStepwise` instead.
        pub fn run(fiber: *Fiber, owners: Owners, params: Spec.Params, length: usize) MachineError!void {
            // SAFETY: the loop below writes every element before any is read.
            var operands: Operands = undefined;
            inline for (&operands, owners) |*operand, owner| operand.* = owner.borrow();
            var output = try prepareOutput(fiber, operands, .all, params, length);
            const work = workLength(params, &output, length);
            if (comptime stepwise) return runStepwise(fiber, owners, operands, params, output, work);
            if (work > fiber.remainingKernelBudget()) return startDriver(fiber, owners, params, output, .init(work));
            // If a later step fails, the unfinished result is abandoned in the
            // same way that its `heap.Owned` disposal abandons it in a driver.
            errdefer output.retire(fiber.releases);
            try fiber.advanceKernel(work);
            try Spec.chunk(params, operands, &output, .{ .start = 0, .end = work }, fiber);
            return publish(fiber, owners, &output);
        }

        fn adoptedOperand(output: *const Spec.Output) ?usize {
            return if (comptime shape != null) resultOf(output).adopted else null;
        }

        const early = @hasDecl(Spec, "done");
        const phased = @hasDecl(Spec, "next");
        /// Whether the kernel's total work is known only while it runs. Such
        /// a kernel is charged one range at a time.
        const stepwise = early or phased;

        /// Whether positions remain. When the current phase is over, this
        /// function opens the next phase.
        fn pending(fiber: *Fiber, output: *Spec.Output, cursor: *flat.FlatCursor) MachineError!bool {
            while (true) {
                const over = cursor.complete() or (early and Spec.done(output));
                if (!over) return true;
                if (comptime !phased) return false;
                cursor.* = .init(try Spec.next(fiber, output) orelse return false);
            }
        }

        /// Runs a kernel whose work is known only while it runs. The kernel
        /// runs one charged range at a time, as its driver would, so it is
        /// charged only for the positions it reads. If the turn's kernel budget
        /// runs out first, the kernel continues as a driver from the same
        /// position.
        fn runStepwise(
            fiber: *Fiber,
            owners: Owners,
            operands: Operands,
            params: Spec.Params,
            prepared: Spec.Output,
            length: usize,
        ) MachineError!void {
            var output = prepared;
            var cursor = flat.FlatCursor.init(length);
            while (pending(fiber, &output, &cursor) catch |err| {
                output.retire(fiber.releases);
                return err;
            }) {
                if (fiber.remainingKernelBudget() == 0) return startDriver(fiber, owners, params, output, cursor);
                const range = (cursor.nextRange(fiber) catch |err| {
                    output.retire(fiber.releases);
                    return err;
                }).?;
                Spec.chunk(params, operands, &output, range, fiber) catch |err| {
                    output.retire(fiber.releases);
                    return err;
                };
            }
            return publish(fiber, owners, &output);
        }

        /// Pushes a finished kernel's result. When the result took over an
        /// operand's buffer, that operand's reference now belongs to the
        /// result, so this function takes it from the caller's owner and the
        /// caller does not release it.
        fn publish(fiber: *Fiber, owners: Owners, output: *Spec.Output) MachineError!void {
            const consumed = adoptedOperand(output);
            const result = Spec.finish(output);
            if (comptime Spec.arity != 0) if (consumed) |position| {
                _ = owners[position].take();
            };
            return fiber.pushOwned(result);
        }

        /// Moves the operand references and the output into a driver, and
        /// runs it. The function is kept out of line so that the common inline
        /// path does not contain the driver's construction code.
        noinline fn startDriver(
            fiber: *Fiber,
            owners: Owners,
            params: Spec.Params,
            output: Spec.Output,
            cursor: flat.FlatCursor,
        ) MachineError!void {
            // SAFETY: the loop below writes every value before any is read.
            var held: Held = .{ .values = undefined };
            inline for (&held.values, owners) |*operand, owner| operand.* = owner.take();
            var driver = Driver{
                .operands = .init(held),
                .params = params,
                .output = .init(output),
                .cursor = cursor,
            };
            return fiber.runDriverAt(&driver);
        }

        /// Runs the kernel for a leaf inside pervasion, where the operands
        /// belong to the structure being descended. `root` is the caller's
        /// owner of operand 0 when that operand belongs to the operation and
        /// may be reused. Every other operand is only borrowed, so a driver
        /// retains its own references to those operands. The function returns
        /// the result instead of pushing it.
        pub fn nested(
            fiber: *Fiber,
            operands: Operands,
            root: ?*heap.OwnedValue,
            params: Spec.Params,
            length: usize,
        ) MachineError!NestedOutcome {
            comptime std.debug.assert(!stepwise); // A pervasion leaf reads every position once.
            var output = try prepareOutput(fiber, operands, if (root != null) .first else .none, params, length);
            const work = workLength(params, &output, length);
            if (work > fiber.remainingKernelBudget()) return .{ .frame = try boxDriver(fiber, operands, root, params, output, work) };
            errdefer output.retire(fiber.releases);
            try fiber.advanceKernel(work);
            try Spec.chunk(params, operands, &output, .{ .start = 0, .end = work }, fiber);
            const consumed = adoptedOperand(&output);
            const result = Spec.finish(&output);
            if (consumed) |position| {
                std.debug.assert(position == 0);
                _ = root.?.take();
            }
            return .{ .value = result };
        }

        noinline fn boxDriver(
            fiber: *Fiber,
            operands: Operands,
            root: ?*heap.OwnedValue,
            params: Spec.Params,
            output: Spec.Output,
            length: usize,
        ) error{OutOfMemory}!ErasedDriver {
            const held: Held = .{ .values = operands };
            const driver = fiber.allocator.create(Driver) catch |err| {
                var abandoned = output;
                abandoned.retire(fiber.releases);
                return err;
            };
            // No later step can fail, so the driver takes its references now.
            for (held.values, 0..) |item, position| {
                if (position == 0 and root != null) {
                    _ = root.?.take();
                } else heap.retainValue(item);
            }
            driver.* = .{
                .operands = .init(held),
                .params = params,
                .output = .init(output),
                .cursor = flat.FlatCursor.init(length),
            };
            return ErasedDriver.of(Driver, driver);
        }

        /// The driver's own references to the operands, except a reference
        /// whose buffer the result took over.
        const Held = struct {
            values: Operands,
            consumed: ?usize = null,

            pub fn retire(self: *Held, releases: *heap.ReleaseDomain) void {
                for (self.values, 0..) |item, position| {
                    if (self.consumed != position) releases.releaseValue(item);
                }
            }
        };

        /// A kernel that continues after the turn in which it started. The
        /// driver owns its operands and its output, and it computes one
        /// budgeted range per step.
        pub const Driver = struct {
            pub const ownership: heap.DriverOwnership = .fields;
            /// The driver may use the fiber's inline driver storage, because it
            /// lives for one operation and releases the storage when it returns
            /// its output.
            pub const inline_driver = true;

            operands: heap.Owned(Held),
            params: Spec.Params,
            output: heap.Owned(Spec.Output),
            cursor: flat.FlatCursor,

            /// The driver checks for cancellation itself, when its range
            /// charge crosses the turn's budget.
            pub const cancellation: machine.DriverCancellation = .own;

            pub fn advance(fiber: *Fiber, self: *Driver) MachineError!machine.WorkProgress {
                if (try self.cursor.nextRange(fiber)) |range|
                    try Spec.chunk(self.params, self.operands.borrow().values, self.output.borrowMut(), range, fiber);
                if (try pending(fiber, self.output.borrowMut(), &self.cursor)) return .stepped;
                var finished = self.output.take();
                self.operands.borrowMut().consumed = adoptedOperand(&finished);
                return .{ .output = Spec.finish(&finished) };
            }
        };
    };
}

/// The outcome of running a kernel on a typed leaf inside pervasion.
pub const NestedOutcome = union(enum) {
    /// The leaf finished within the turn.
    value: Value,
    /// The leaf continues as a heap-allocated driver. The caller's frame
    /// advances the driver, and destroys it if the frame is abandoned.
    frame: ErasedDriver,
};

/// A type-erased pointer to a kernel driver. A pervasion frame uses it because
/// the frame can hold any one of many kernels and must stay small: pervasion
/// moves its frames by value.
pub const ErasedDriver = struct {
    context: *anyopaque,
    advance_fn: *const fn (*anyopaque, *Fiber) MachineError!machine.WorkProgress,
    destroy_fn: *const fn (*anyopaque, *heap.ReleaseDomain, std.mem.Allocator) void,

    fn of(comptime Driver: type, driver: *Driver) ErasedDriver {
        return .{
            .context = driver,
            .advance_fn = struct {
                fn advance(context: *anyopaque, fiber: *Fiber) MachineError!machine.WorkProgress {
                    return Driver.advance(fiber, @ptrCast(@alignCast(context)));
                }
            }.advance,
            .destroy_fn = struct {
                fn destroy(context: *anyopaque, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
                    const boxed: *Driver = @ptrCast(@alignCast(context));
                    heap.deinitDriverFields(releases, allocator, boxed);
                    allocator.destroy(boxed);
                }
            }.destroy,
        };
    }

    /// Runs one budgeted range. When the kernel completes, this function
    /// destroys the driver and returns the result. Otherwise it returns null.
    pub fn advance(self: *ErasedDriver, fiber: *Fiber) MachineError!?Value {
        const progress = try self.advance_fn(self.context, fiber);
        return switch (progress) {
            .stepped => null,
            .output => |result| result: {
                self.destroy_fn(self.context, fiber.releases, fiber.allocator);
                break :result result;
            },
            else => unreachable, // A kernel driver only steps or returns its output.
        };
    }

    /// Abandons the kernel before it completes.
    pub fn retire(self: *ErasedDriver, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        self.destroy_fn(self.context, releases, allocator);
    }
};

/// A kernel's declaration of its one leaf result, which lets the executor
/// prepare the result. The declaration holds the result's representation and
/// the operands whose buffers the result may occupy. An operand is overwritable
/// when two conditions hold. First, the kernel's loop never reads one of the
/// operand's positions after it stores the result's position at the same
/// index. Second, the loop writes nothing past the result's length. For
/// example, elementwise operations, scans, and folds into a prefix all
/// qualify.
pub const ResultShape = struct {
    kind: value.HeapKind,
    overwritable: []const usize,
};

/// A kernel's leaf result as the executor prepared it: either a fresh buffer,
/// or an operand's buffer taken over in place. The kernel writes through this
/// value in both cases. A loop that must read a position's operands before it
/// stores that position calls `aliased` to learn whether the result shares
/// storage with an operand.
pub fn LeafResult(comptime kind: value.HeapKind) type {
    return struct {
        const Self = @This();
        pub const Element = heap.LeafElement(kind);

        storage: union(enum) {
            fresh: heap.LeafWriter(kind),
            reuse: heap.UniqueLeafAdoption(kind),
        },
        /// The position of the operand whose buffer this is. That operand's
        /// reference becomes the result's reference when the result is
        /// finished.
        adopted: ?usize = null,

        pub fn aliased(self: *const Self) bool {
            return self.storage == .reuse;
        }

        /// Returns positions `offset..offset + count` for writing in place.
        pub fn range(self: *Self, offset: usize, count: usize) []Element {
            return switch (self.storage) {
                .fresh => |*writer| writer.unpublishedRange(offset, count),
                .reuse => |*adoption| adoption.inPlaceRange(offset, count),
            };
        }

        /// Stores `items` at `offset`. When the result occupies an operand's
        /// buffer, `items` may be that operand's own later positions. This is
        /// safe because a kernel declares an operand overwritable only when it
        /// moves elements to the same or a lower index.
        pub fn store(self: *Self, offset: usize, items: []const Element) void {
            switch (self.storage) {
                .fresh => |*writer| writer.writeRange(offset, items),
                .reuse => |*adoption| adoption.writeRange(offset, items),
            }
        }

        pub fn finish(self: *Self) Value {
            return switch (self.storage) {
                inline else => |*capability| capability.finish(),
            };
        }

        pub fn retire(self: *Self, releases: *heap.ReleaseDomain) void {
            switch (self.storage) {
                .fresh => |*writer| writer.retirePartial(releases),
                // The operand's reference still belongs to the caller, and the
                // caller releases it. The positions already stored hold result
                // elements, which need no release of their own.
                .reuse => |*adoption| adoption.abandon(),
            }
        }
    };
}

/// Returns the operand's buffer as a result leaf when the result may take it
/// over, and null otherwise. This is the only function that makes that
/// decision. The operand must be a list that the caller holds through exactly
/// `references` of its own references, and the list must have room for
/// `length` elements of the result's width. Every producer that can write its
/// result over an input calls this function, whether or not it runs as a
/// `Kernel`.
pub fn adopt(comptime kind: value.HeapKind, operand: Value, references: u32, length: usize) ?LeafResult(kind) {
    if (operand != .list) return null;
    const claimed = heap.UniqueLeafAdoption(kind).claimHeld(operand.list, length, references) orelse return null;
    return .{ .storage = .{ .reuse = claimed } };
}

/// Returns a fresh result of `length` elements.
pub fn allocate(comptime kind: value.HeapKind, fiber: *Fiber, length: usize) error{OutOfMemory}!LeafResult(kind) {
    return .{ .storage = .{ .fresh = try .init(fiber.allocator, length) } };
}
