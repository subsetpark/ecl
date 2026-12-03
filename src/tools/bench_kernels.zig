//! A benchmark of the typed kernels over flat leaves.
//!
//! This tool measures the interpreter through its public interface, with one
//! `Session` per case and one `runUnit` per workload. It reports two very
//! different kinds of numbers:
//!
//!   * **Deterministic counters** (allocation count, live bytes at peak, and
//!     kernel safe points) are properties of the implementation. They are the
//!     same on any machine, and they are the lasting content of the checked-in
//!     report.
//!   * **Timing** is a property of the machine, the toolchain, and the
//!     conditions of the run. It is context for reading the counters and never
//!     evidence on its own, so it is always measured again instead of read from
//!     a file.
//!
//! The tool deliberately does not compare the current implementation with an
//! earlier one, because only the current implementation exists to measure.
const std = @import("std");
const ecl = @import("ecl-internal");

/// An allocator that wraps the session allocator and counts the allocations
/// that the run requested. These counters matter most, because they do not
/// vary with the machine.
const CountingAllocator = struct {
    backing: std.mem.Allocator,
    allocations: usize = 0,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn grew(self: *CountingAllocator, bytes: usize) void {
        self.live += bytes;
        if (self.live > self.peak) self.peak = self.live;
    }

    fn shrank(self: *CountingAllocator, bytes: usize) void {
        self.live -= @min(self.live, bytes);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        const result = self.backing.rawAlloc(len, alignment, ret_addr);
        if (result != null) {
            self.allocations += 1;
            self.grew(len);
        }
        return result;
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len >= memory.len) self.grew(new_len - memory.len) else self.shrank(memory.len - new_len);
        return true;
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        const result = self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        if (result != null) {
            self.allocations += 1;
            if (new_len >= memory.len) self.grew(new_len - memory.len) else self.shrank(memory.len - new_len);
        }
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.shrank(memory.len);
    }
};

const Case = struct {
    class: []const u8,
    name: []const u8,
    /// Source that runs once for setup and leaves its results on the stack.
    setup: []const u8,
    /// The measured workload, which runs on the values that setup left.
    workload: []const u8,
};

/// One case for each operation class. Each class also has a ragged or boxed
/// case, which serves as the baseline for comparison.
const cases = [_]Case{
    .{ .class = "explicit SIMD", .name = "checked i64 add", .setup = "1000000 range", .workload = "1 + len" },
    .{
        .class = if (ecl.kernels.support.targetHasNativePackedI64Multiply()) "explicit SIMD" else "scalar checked",
        .name = "checked i64 multiply",
        .setup = "1000000 range",
        .workload = "2 * len",
    },
    .{ .class = "explicit SIMD", .name = "i64 comparison", .setup = "1000000 range", .workload = "500000 < len" },
    .{ .class = "explicit SIMD", .name = "f64 comparison", .setup = "1000000 range 0.5 *", .workload = "500000.0 < len" },
    .{ .class = "explicit SIMD", .name = "i64 minimum", .setup = "1000000 range", .workload = "500000 min len" },
    .{ .class = "explicit SIMD", .name = "f64 maximum", .setup = "1000000 range 0.5 *", .workload = "500000.0 max len" },
    .{ .class = "explicit SIMD", .name = "i64 bitwise", .setup = "1000000 range", .workload = "1 bxor len" },
    .{ .class = "explicit SIMD", .name = "i64 unary", .setup = "1000000 range", .workload = "bnot len" },
    .{ .class = "flat pervasion", .name = "leaf x scalar", .setup = "1000000 range", .workload = "1 + len" },
    .{ .class = "flat pervasion", .name = "leaf x leaf", .setup = "1000000 range", .workload = "dup + len" },
    .{ .class = "flat pervasion", .name = "unary", .setup = "1000000 range", .workload = "neg len" },
    .{ .class = "flat pervasion", .name = "boxed spine floor", .setup = "50000 range (wrap) each", .workload = "1 + len" },
    .{ .class = "mixed pervasion", .name = "i64 x f64 leaf", .setup = "1000000 range dup 0.5 *", .workload = "+ len" },
    .{ .class = "mixed pervasion", .name = "i64 leaf x float scalar", .setup = "1000000 range", .workload = "0.5 * len" },
    .{ .class = "recognized idiom", .name = "each", .setup = "1000000 range", .workload = "(1 +) each len" },
    .{ .class = "recognized idiom", .name = "zip-with", .setup = "1000000 range", .workload = "dup (+) zip-with len" },
    .{ .class = "recognized idiom", .name = "fold", .setup = "1000000 range", .workload = "0 swap (+) fold" },
    .{ .class = "recognized idiom", .name = "scan", .setup = "1000000 range", .workload = "0 swap (+) scan len" },
    .{ .class = "copy and gather", .name = "reverse", .setup = "1000000 range", .workload = "reverse len" },
    .{ .class = "copy and gather", .name = "cat", .setup = "1000000 range", .workload = "dup cat len" },
    .{ .class = "copy and gather", .name = "take cyclic", .setup = "1000 range", .workload = "1000000 take len" },
    .{ .class = "copy and gather", .name = "gather", .setup = "1000000 range", .workload = "dup at len" },
    .{ .class = "copy and gather", .name = "boxed spine floor", .setup = "50000 range (wrap) each", .workload = "reverse len" },
    // The mask holds only Boolean counts, because `where` repeats each index by
    // its count, so a count vector of 1..n would request a result of quadratic
    // size.
    .{ .class = "index vectors", .name = "where mask", .setup = "1000000 range 2 mod", .workload = "where len" },
    .{ .class = "index vectors", .name = "range", .setup = "0", .workload = "pop 1000000 range len" },
    .{ .class = "order", .name = "grade", .setup = "100000 range reverse", .workload = "grade len" },
    .{ .class = "order", .name = "group", .setup = "100000 range 100 mod", .workload = "group dict.size" },
    .{ .class = "order", .name = "distinct", .setup = "5000 range 100 mod", .workload = "distinct len" },
    .{ .class = "text", .name = "split", .setup = "\"a,b,c,d,e,f,g,h\" 8000 take dup \",\" str.split pop", .workload = "\",\" str.split len" },
    .{ .class = "text", .name = "join", .setup = "\"a,b,c,d,e,f,g,h\" 8000 take \",\" str.split", .workload = "\",\" str.join len" },
    .{ .class = "random", .name = "rand.ints", .setup = "[7 9]", .workload = "1000000 1000 rand.ints nip len" },
};

const scaling_sizes = [_]usize{ 1, 32, 1_024, 65_535, 65_536, 65_537, 1_048_576 };

const Measurement = struct {
    allocations: usize,
    peak_bytes: usize,
    polls: u64,
    nanoseconds: u64,
    failed: bool,
};

fn measure(io: std.Io, case: Case) !Measurement {
    var backing: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    defer _ = backing.deinit();
    var counting = CountingAllocator{ .backing = backing.allocator() };
    var output = std.Io.Writer.Discarding.init(&.{});
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", std.heap.smp_allocator);
    defer std.heap.smp_allocator.free(cwd);
    const inputs: ecl.session.RuntimeInputs = .{
        .io = io,
        .output = &output.writer,
        .diagnostics = &output.writer,
        .initial_cwd = cwd,
        .environ = &.{},
        .standard_input = .program_source,
        .clock = .{ .wall = .{ .fixed = 0 } },
    };
    var runtime = try ecl.session.Session.init(counting.allocator(), &.{}, inputs, .default, .evaluate);
    defer runtime.deinit();

    switch (try runtime.runUnit("<bench-setup>", case.setup)) {
        .ok => {},
        .err => |failure| {
            runtime.release(failure);
            return error.SetupFailed;
        },
        .incomplete => return error.SetupFailed,
    }

    // The measured window starts after setup, so the counters describe the
    // workload and not the creation of its input.
    counting.allocations = 0;
    counting.peak = counting.live;
    const started = std.Io.Timestamp.now(io, .awake);
    const outcome = try runtime.runUnit("<bench-workload>", case.workload);
    const elapsed = started.durationTo(std.Io.Timestamp.now(io, .awake));
    const failed = switch (outcome) {
        .ok => false,
        .err => |failure| blk: {
            runtime.release(failure);
            break :blk true;
        },
        .incomplete => true,
    };
    return .{
        .allocations = counting.allocations,
        .peak_bytes = counting.peak - @min(counting.peak, counting.live),
        .polls = runtime.lastPolls(),
        .nanoseconds = @intCast(@max(elapsed.nanoseconds, 0)),
        .failed = failed,
    };
}

/// The storage classes that a numeric operand can have. Each entry is source
/// that builds a leaf of `n` elements of that class. The values cause no
/// faults in any operation of the matrix, so each case times its loop and not
/// a replay after a fault.
const MatrixClass = struct { name: []const u8, leaf: []const u8 };

const matrix_classes = [_]MatrixClass{
    .{ .name = "byte", .leaf = "{d} range 2 mod 0 =" },
    .{ .name = "char1", .leaf = "{d} range 90 mod 32 + char" },
    .{ .name = "char2", .leaf = "{d} range 500 mod 1000 + char" },
    .{ .name = "char4", .leaf = "{d} range 500 mod 70000 + char" },
    .{ .name = "int", .leaf = "{d} range 1000 mod" },
    .{ .name = "real", .leaf = "{d} range 1000 mod 0.5 *" },
};

const matrix_scalars = [_]MatrixClass{
    .{ .name = "int scalar", .leaf = "7" },
    .{ .name = "real scalar", .leaf = "2.5" },
};

/// One operation for each kind of loop: vector arithmetic that cannot fail,
/// checked vector arithmetic, a 0/1 result, and a selection.
const matrix_operations = [_][]const u8{ "+%", "+", "=", "max" };

/// Two sizes: one whose operands and result fit in the first-level cache, and
/// one whose data streams to and from memory.
const matrix_sizes = [_]usize{ 4_096, 4_194_304 };

/// The number of elements per timed run, chosen so that both sizes run long
/// enough to time.
const matrix_elements_per_run: usize = 1 << 25;
const matrix_repeats = 5;

/// Reductions over one leaf. Each phrase leaves the stack as it found it.
const matrix_reductions = [_][]const u8{ "dup 0 swap (+) fold pop", "dup 0 swap (+) scan pop", "dup 0 swap (max) fold pop" };

/// Returns the time per element of `phrase`, measured through a Session. The
/// result is the minimum over `matrix_repeats` runs of a loop that applies
/// `phrase` to the values that `setup` left. Returns null when the phrase
/// fails.
fn measureMatrixCase(io: std.Io, setup: []const u8, phrase: []const u8, size: usize) !?f64 {
    var output = std.Io.Writer.Discarding.init(&.{});
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", std.heap.smp_allocator);
    defer std.heap.smp_allocator.free(cwd);
    const inputs: ecl.session.RuntimeInputs = .{
        .io = io,
        .output = &output.writer,
        .diagnostics = &output.writer,
        .initial_cwd = cwd,
        .environ = &.{},
        .standard_input = .program_source,
        .clock = .{ .wall = .{ .fixed = 0 } },
    };
    var runtime = try ecl.session.Session.init(std.heap.smp_allocator, &.{}, inputs, .default, .evaluate);
    defer runtime.deinit();

    switch (try runtime.runUnit("<bench-setup>", setup)) {
        .ok => {},
        .err => |failure| {
            runtime.release(failure);
            return error.SetupFailed;
        },
        .incomplete => return error.SetupFailed,
    }
    const iterations = @max(1, matrix_elements_per_run / size);
    const workload = try std.fmt.allocPrint(std.heap.smp_allocator, "{d} ({s}) times", .{ iterations, phrase });
    defer std.heap.smp_allocator.free(workload);
    var best: ?u64 = null;
    for (0..matrix_repeats) |_| {
        const started = std.Io.Timestamp.now(io, .awake);
        const outcome = try runtime.runUnit("<bench-workload>", workload);
        const elapsed: u64 = @intCast(@max(started.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds, 0));
        switch (outcome) {
            .ok => {},
            .err => |failure| {
                runtime.release(failure);
                return null;
            },
            .incomplete => return null,
        }
        best = if (best) |previous| @min(previous, elapsed) else elapsed;
    }
    return @as(f64, @floatFromInt(best.?)) / @as(f64, @floatFromInt(iterations * size));
}

/// Times every storage class against every storage class and both scalar
/// classes, for each operation and size, and times each reduction over each
/// class. The results show which class pairs justify a loop of their own.
/// Compare the tables of two builds. The counters above do not apply here.
fn classMatrix(io: std.Io, out: *std.Io.Writer) !void {
    try out.print("{s: <36} {s: >9} {s: >10}\n", .{ "case", "n", "ns/elem" });
    try out.flush();
    for (matrix_sizes) |size| {
        for (matrix_operations) |operation| {
            inline for (matrix_classes) |left_class| {
                const left = try std.fmt.allocPrint(std.heap.smp_allocator, left_class.leaf, .{size});
                defer std.heap.smp_allocator.free(left);
                inline for (matrix_classes ++ matrix_scalars) |right_class| {
                    const right = if (comptime std.mem.indexOfScalar(u8, right_class.leaf, '{') != null)
                        try std.fmt.allocPrint(std.heap.smp_allocator, right_class.leaf, .{size})
                    else
                        try std.heap.smp_allocator.dupe(u8, right_class.leaf);
                    defer std.heap.smp_allocator.free(right);
                    const setup = try std.fmt.allocPrint(std.heap.smp_allocator, "{s} {s}", .{ left, right });
                    defer std.heap.smp_allocator.free(setup);
                    const phrase = try std.fmt.allocPrint(std.heap.smp_allocator, "over over {s} pop", .{operation});
                    defer std.heap.smp_allocator.free(phrase);
                    const label = try std.fmt.allocPrint(std.heap.smp_allocator, "{s} {s} {s}", .{ left_class.name, right_class.name, operation });
                    defer std.heap.smp_allocator.free(label);
                    try reportMatrixCase(out, label, size, measureMatrixCase(io, setup, phrase, size));
                }
            }
        }
        // A scalar on the left uses the mirrored plans, which the leaf pairs
        // above never run.
        for (matrix_operations) |operation| {
            inline for (matrix_scalars) |left_scalar| {
                inline for (matrix_classes) |right_class| {
                    const right = try std.fmt.allocPrint(std.heap.smp_allocator, right_class.leaf, .{size});
                    defer std.heap.smp_allocator.free(right);
                    const setup = try std.fmt.allocPrint(std.heap.smp_allocator, "{s} {s}", .{ left_scalar.leaf, right });
                    defer std.heap.smp_allocator.free(setup);
                    const phrase = try std.fmt.allocPrint(std.heap.smp_allocator, "over over {s} pop", .{operation});
                    defer std.heap.smp_allocator.free(phrase);
                    const label = try std.fmt.allocPrint(std.heap.smp_allocator, "{s} {s} {s}", .{ left_scalar.name, right_class.name, operation });
                    defer std.heap.smp_allocator.free(label);
                    try reportMatrixCase(out, label, size, measureMatrixCase(io, setup, phrase, size));
                }
            }
        }
        for (matrix_reductions) |reduction| {
            inline for (matrix_classes) |class| {
                const setup = try std.fmt.allocPrint(std.heap.smp_allocator, class.leaf, .{size});
                defer std.heap.smp_allocator.free(setup);
                const label = try std.fmt.allocPrint(std.heap.smp_allocator, "{s} {s}", .{ class.name, reduction });
                defer std.heap.smp_allocator.free(label);
                try reportMatrixCase(out, label, size, measureMatrixCase(io, setup, reduction, size));
            }
        }
    }
}

fn reportMatrixCase(out: *std.Io.Writer, label: []const u8, size: usize, result: anyerror!?f64) !void {
    if (result) |measured| {
        if (measured) |nanoseconds| {
            try out.print("{s: <36} {d: >9} {d: >10.3}\n", .{ label, size, nanoseconds });
        } else {
            try out.print("{s: <36} {d: >9} {s: >10}\n", .{ label, size, "-" });
        }
    } else |err| {
        try out.print("{s: <36} {d: >9} {s: >10}\n", .{ label, size, @errorName(err) });
    }
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    defer args.deinit();
    _ = args.skip();
    const argument = args.next();
    const explicit_simd_only = if (argument) |text| std.mem.eql(u8, text, "--explicit-simd-only") else false;
    if (argument) |text| if (std.mem.eql(u8, text, "--class-matrix")) {
        var matrix_buffer: [4096]u8 = undefined;
        var matrix_stdout = std.Io.File.stdout().writerStreaming(init.io, &matrix_buffer);
        try matrix_stdout.interface.print("optimize: {s}\ntarget: {s}-{s}\n\n", .{
            @tagName(@import("builtin").mode),
            @tagName(@import("builtin").cpu.arch),
            @tagName(@import("builtin").os.tag),
        });
        return classMatrix(init.io, &matrix_stdout.interface);
    };

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;

    try out.print("# step14 kernel characterization\n\n", .{});
    try out.print("optimize: {s}\n", .{@tagName(@import("builtin").mode)});
    try out.print("zig: {s}\n", .{@import("builtin").zig_version_string});
    try out.print("target: {s}-{s}\n\n", .{
        @tagName(@import("builtin").cpu.arch),
        @tagName(@import("builtin").os.tag),
    });
    try out.print(
        "{s: <18} {s: <26} {s: >12} {s: >14} {s: >10} {s: >12}\n",
        .{ "class", "case", "allocations", "peak bytes", "polls", "ms" },
    );
    try out.flush();
    if (!explicit_simd_only) {
        for (scaling_sizes) |size| {
            for ([_]bool{ false, true }) |ragged| {
                const setup = if (ragged)
                    try std.fmt.allocPrint(std.heap.page_allocator, "{d} range (wrap) each", .{size})
                else
                    try std.fmt.allocPrint(std.heap.page_allocator, "{d} range", .{size});
                defer std.heap.page_allocator.free(setup);
                const result = measure(init.io, .{
                    .class = "scaling",
                    .name = if (ragged) "ragged x scalar" else "flat x scalar",
                    .setup = setup,
                    .workload = "1 + len",
                }) catch |err| {
                    try out.print(
                        "{s: <18} {s: <26} {d: >12} {s: >14}\n",
                        .{ "scaling", if (ragged) "ragged x scalar" else "flat x scalar", size, @errorName(err) },
                    );
                    try out.flush();
                    continue;
                };
                try out.print(
                    "{s: <18} {s: <26} {d: >12} {d: >14} {d: >10} {d: >12.3}{s}  n={d}\n",
                    .{
                        "scaling",
                        if (ragged) "ragged x scalar" else "flat x scalar",
                        result.allocations,
                        result.peak_bytes,
                        result.polls,
                        @as(f64, @floatFromInt(result.nanoseconds)) / std.time.ns_per_ms,
                        if (result.failed) "  (failed)" else "",
                        size,
                    },
                );
                try out.flush();
            }
        }
    }
    for (cases) |case| {
        if (explicit_simd_only and !std.mem.eql(u8, case.class, "explicit SIMD")) continue;
        const result = measure(init.io, case) catch |err| {
            try out.print("{s: <18} {s: <26} {s: >12}\n", .{ case.class, case.name, @errorName(err) });
            try out.flush();
            continue;
        };
        try out.print(
            "{s: <18} {s: <26} {d: >12} {d: >14} {d: >10} {d: >12.3}{s}\n",
            .{
                case.class,
                case.name,
                result.allocations,
                result.peak_bytes,
                result.polls,
                @as(f64, @floatFromInt(result.nanoseconds)) / std.time.ns_per_ms,
                if (result.failed) "  (failed)" else "",
            },
        );
        try out.flush();
    }
    try out.flush();
}
