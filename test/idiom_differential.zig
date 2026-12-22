const std = @import("std");
const ecl = @import("ecl-internal");

const allocator = std.testing.allocator;

/// The allocator for each session in this harness. Session bootstrap dominates
/// the harness's run time, because every case builds two full sessions and
/// each session evaluates the embedded prelude. `std.testing.allocator`
/// captures a stack trace for each allocation, which makes one bootstrap take
/// about 270ms instead of about 14ms. This allocator drops the traces but
/// keeps leak detection and the safety checks. A leak still fails the run,
/// but without an allocation site; the failing case's logged source already
/// identifies the case. Source strings stay on `std.testing.allocator`,
/// because they allocate little and the attribution is useful.
const SessionHeap = std.heap.DebugAllocator(.{ .stack_trace_frames = @import("alloc_options").trace_frames });

fn retireHeap(heap: *SessionHeap) void {
    if (heap.deinit() == .leak) std.debug.panic("idiom differential leaked session memory", .{});
}

const Variant = enum { atom, empty, spine, float, failure };

test "every idiom entry hits across values empties spines floats and failures" {
    for (ecl.kernels.Registry.entries, 0..) |entry, index| {
        inline for (std.meta.tags(Variant)) |variant| {
            const source = try sourceFor(entry, variant);
            defer allocator.free(source);
            // An empty `fold1` falls back to the generic path, so its hit
            // count varies.
            const comparison = if (entry.context == .fold1)
                compareModesExactly(source)
            else if (variant == .failure and entry.context == .phrase)
                comparePhraseFailure(source)
            else
                compareExecutions(source);
            comparison catch |err| {
                std.log.err("idiom {d} variant {s} failed for `{s}`", .{ index, @tagName(variant), source });
                return err;
            };
            if (entry.following.len != 0) expectPhraseHits(source, 1) catch |err| {
                std.log.err("phrase {d} variant {s} did not fuse `{s}`", .{ index, @tagName(variant), source });
                return err;
            };
        }
    }
}

const Execution = struct {
    inputs: *ecl.runtime_fixture.Fixture,
    runtime: ecl.session.Session,
    failure: ?ecl.value.Value,

    fn deinit(self: *Execution) void {
        if (self.failure) |failure| self.runtime.release(failure);
        self.runtime.deinit();
        self.inputs.deinit();
        std.testing.allocator.destroy(self.inputs);
    }
};

fn metrics(runtime: *const ecl.session.Session) ecl.machine.RootExecutionMetrics {
    return ecl.session.RootExecutionObservation.last(runtime);
}

fn execute(
    source: []const u8,
    mode: ecl.machine.IdiomMode,
    session_allocator: std.mem.Allocator,
) !Execution {
    const inputs = try std.testing.allocator.create(ecl.runtime_fixture.Fixture);
    errdefer std.testing.allocator.destroy(inputs);
    inputs.* = try .init();
    errdefer inputs.deinit();
    var runtime = try ecl.session.Session.init(session_allocator, &.{}, inputs.inputs(.{}), .default, .evaluate);
    errdefer runtime.deinit();
    runtime.setIdiomMode(mode);
    const failure = switch (try runtime.runUnit("<idiom-differential>", source)) {
        .ok => null,
        .incomplete => return error.TestUnexpectedResult,
        .err => |item| item,
    };
    return .{ .inputs = inputs, .runtime = runtime, .failure = failure };
}

fn compareExecutions(source: []const u8) !void {
    var automatic_heap: SessionHeap = .init;
    defer retireHeap(&automatic_heap);
    var generic_heap: SessionHeap = .init;
    defer retireHeap(&generic_heap);
    var automatic = try execute(source, .automatic, automatic_heap.allocator());
    defer automatic.deinit();
    var generic = try execute(source, .generic_only, generic_heap.allocator());
    defer generic.deinit();
    try std.testing.expectEqual(@as(u64, 1), metrics(&automatic.runtime).idiom_hits);
    try std.testing.expectEqual(@as(u64, 0), metrics(&generic.runtime).idiom_hits);
    try std.testing.expectEqual(generic.failure != null, automatic.failure != null);
    if (automatic.failure == null) {
        try expectStacksEquivalent(automatic.runtime.stackItems(), generic.runtime.stackItems());
        var automatic_display = try automatic.runtime.stackDisplay();
        defer automatic_display.deinit();
        var generic_display = try generic.runtime.stackDisplay();
        defer generic_display.deinit();
        try std.testing.expectEqualStrings(generic_display.bytes(), automatic_display.bytes());
    }
}

/// Checks that a fused phrase's fault has the same kind, message, word, and
/// element index as the fault of the unfused words. The trace and the column
/// may differ.
fn comparePhraseFailure(source: []const u8) !void {
    try compareExecutions(source);
    var automatic_heap: SessionHeap = .init;
    defer retireHeap(&automatic_heap);
    var generic_heap: SessionHeap = .init;
    defer retireHeap(&generic_heap);
    var automatic = try execute(source, .automatic, automatic_heap.allocator());
    defer automatic.deinit();
    var generic = try execute(source, .generic_only, generic_heap.allocator());
    defer generic.deinit();
    const automatic_failure = automatic.failure orelse return error.TestUnexpectedResult;
    const generic_failure = generic.failure orelse return error.TestUnexpectedResult;
    for ([_][]const u8{ "kind", "msg", "word" }) |name| {
        const key: ecl.value.Value = .{ .symbol = .{ .name = try ecl.intern.intern(name) } };
        try expectValueEquivalent(
            (try ecl.dict.testing.get(std.testing.allocator, generic_failure, key)).?,
            (try ecl.dict.testing.get(std.testing.allocator, automatic_failure, key)).?,
        );
    }
    const data_key: ecl.value.Value = .{ .symbol = .{ .name = try ecl.intern.intern("data") } };
    const index_key: ecl.value.Value = .{ .symbol = .{ .name = try ecl.intern.intern("index") } };
    const generic_data = (try ecl.dict.testing.get(std.testing.allocator, generic_failure, data_key)).?;
    const automatic_data = (try ecl.dict.testing.get(std.testing.allocator, automatic_failure, data_key)).?;
    const generic_index = try ecl.dict.testing.get(std.testing.allocator, generic_data, index_key);
    const automatic_index = try ecl.dict.testing.get(std.testing.allocator, automatic_data, index_key);
    try std.testing.expectEqual(generic_index != null, automatic_index != null);
    if (generic_index) |expected| try expectValueEquivalent(expected, automatic_index.?);
}

fn sourceFor(entry: ecl.idioms.RegistryEntry, variant: Variant) ![]u8 {
    if (entry.context == .phrase) return headedSource(entry, variant);
    const phrase = try phraseSource(entry, variant);
    defer allocator.free(phrase);
    return switch (entry.operation) {
        .unary => |operation| std.fmt.allocPrint(
            allocator,
            "{s} ({s}) each",
            .{ unaryInput(operation, variant), phrase },
        ),
        .binary => |operation| switch (entry.context) {
            .each => std.fmt.allocPrint(
                allocator,
                "{s} ({s}) each",
                .{ binaryInput(operation, variant, false), phrase },
            ),
            .zip_with => std.fmt.allocPrint(
                allocator,
                "{s} {s} ({s}) zip-with",
                .{
                    binaryInput(operation, variant, false),
                    binaryInput(operation, variant, true),
                    phrase,
                },
            ),
            .fold1 => std.fmt.allocPrint(allocator, "{s} ({s}) fold1", .{ reductionInput(variant), phrase }),
            .fold, .scan => std.fmt.allocPrint(
                allocator,
                "{s} {s} ({s}) {s}",
                .{
                    reductionInitial(operation),
                    reductionInput(variant),
                    phrase,
                    @tagName(entry.context),
                },
            ),
            .phrase, .lex_cmp, .stencil => unreachable,
        },
        .length => std.fmt.allocPrint(allocator, "{s} ({s}) each", .{ switch (variant) {
            .atom => "[[] [1] [2 3]]",
            .empty => "[]",
            .spine => "([1] [2 3] [4 5 6])",
            .float => "[[1.5] [2.5 3.5]]",
            .failure => "[[1] 2]",
        }, phrase }),
        .match => if (entry.context == .stencil) std.fmt.allocPrint(
            allocator,
            "{s} ({s}) stencil",
            .{ stencilMatchInput(variant), phrase },
        ) else std.fmt.allocPrint(
            allocator,
            "{s} ({s}) each",
            .{ matchInput(variant), phrase },
        ),
        .conversion => |target| std.fmt.allocPrint(allocator, "{s} ({s}) each", .{
            switch (variant) {
                .atom => "(\"1\" \"20\" \"-3\")",
                .empty => "[]",
                // Atoms of every kind the word converts, beside a string.
                .spine => if (target == .integer) "(\"7\" 2 \\a)" else "(\"7\" 2 2.5)",
                .float => "(\"1.5\" \"2e3\")",
                .failure => "(\"1\" \"x\")",
            },
            phrase,
        }),
        .cmp => std.fmt.allocPrint(allocator, "{s} ({s}) lex-cmp-with", .{ lexInput(variant), phrase }),
        .phrase => unreachable,
    };
}

/// A phrase head over its operands, continued by its following words.
fn headedSource(entry: ecl.idioms.RegistryEntry, variant: Variant) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    try result.print(allocator, "{s} {s}", .{ headedInput(entry.operation.phrase, variant), entry.source_word.? });
    for (entry.following) |word| try result.print(allocator, " {s}", .{word.spelling});
    return result.toOwnedSlice(allocator);
}

fn phraseSource(entry: ecl.idioms.RegistryEntry, variant: Variant) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    for (entry.pattern, 0..) |atom, index| {
        if (index > 0) try result.append(allocator, ' ');
        switch (atom) {
            .constant => try result.appendSlice(allocator, constantFor(entry, variant)),
            .operation => try result.appendSlice(allocator, entry.operation.spelling()),
            .word => |word| try result.appendSlice(allocator, word.spelling),
        }
    }
    return result.toOwnedSlice(allocator);
}

fn constantFor(entry: ecl.idioms.RegistryEntry, variant: Variant) []const u8 {
    return switch (entry.operation) {
        .binary => |binary| binaryConstant(binary, variant),
        .match => if (entry.context == .stencil) stencilMatchConstant(variant) else matchConstant(variant),
        else => unreachable,
    };
}

/// A list and window width for `(constant match?) stencil`. A stencil that
/// applies nothing is not recognized, so `empty` is instead a constant that no
/// window can match. `spine` is a boxed source against a typed constant,
/// `float` matches signed zero by value, and `failure` compares dictionary
/// elements, for which `match?` returns a result without faulting.
fn stencilMatchInput(variant: Variant) []const u8 {
    return switch (variant) {
        .atom => "\"abcabc\" 2",
        .empty => "\"abc\" 2",
        .spine => "(1 2 \"x\" 1 2) 2",
        .float => "[0.0 1.5 -0.0 1.5] 2",
        .failure => "({} {a 1}) 1",
    };
}

fn stencilMatchConstant(variant: Variant) []const u8 {
    return switch (variant) {
        .atom => "\"bc\"",
        .empty => "\"abc\"",
        .spine => "[1 2]",
        .float => "[0 1.5]",
        .failure => "{a 1}",
    };
}

fn matchInput(variant: Variant) []const u8 {
    return switch (variant) {
        .atom => "[1 2 1]",
        .empty => "[]",
        .spine => "[[1] [2] [1]]",
        .float => "[1.0 2.0]",
        .failure => "[{} {a 1}]",
    };
}

fn matchConstant(variant: Variant) []const u8 {
    return switch (variant) {
        .atom, .empty, .float => "1",
        .spine => "[1]",
        .failure => "{a 1}",
    };
}

fn unaryInput(operation: ecl.kernels.numeric.UnaryOp, variant: Variant) []const u8 {
    if (operation == .bnot) return switch (variant) {
        .atom, .float => "[-2 3]",
        .empty => "[]",
        .spine => "[[-2] [3]]",
        .failure => "[{}]",
    };
    return switch (variant) {
        .atom => switch (operation) {
            .sqrt => "[4 9]",
            .log => "[1.0 2.0]",
            .not_word => "[0 1]",
            .bnot => "[-2 3]",
            .abs => "[-2 3]",
            .floor, .ceil, .round, .exp, .sin, .cos => "[1.25 2.5]",
            .neg => "[1 2]",
        },
        .empty => "[]",
        .spine => "[[1.25] [2.5]]",
        .float => "[0.1 0.2]",
        .failure => "[{}]",
    };
}

fn isBitwise(operation: ecl.kernels.numeric.BinaryOp) bool {
    return switch (operation) {
        .band, .bor, .bxor, .bsl, .bsr, .wrap_add, .wrap_sub, .wrap_mul => true,
        else => false,
    };
}

fn binaryInput(
    operation: ecl.kernels.numeric.BinaryOp,
    variant: Variant,
    right: bool,
) []const u8 {
    const boolean = operation == .and_word or operation == .or_word;
    // Bitwise words are int-only, so a float variant would compare two
    // identical 'type errors instead of two values. Feed them ints, and keep
    // the right operand inside the 0..63 shift domain.
    if (isBitwise(operation)) return if (right) switch (variant) {
        .atom, .float => "[1 2]",
        .empty => "[]",
        .spine => "[[1] [2]]",
        .failure => "[1]",
    } else switch (variant) {
        .atom, .float => "[6 12]",
        .empty => "[]",
        .spine => "[[6] [12]]",
        .failure => "[{}]",
    };
    return if (right) switch (variant) {
        .atom => if (boolean) "[1 0]" else "[4 5]",
        .empty => "[]",
        .spine => "[[4] [5]]",
        .float => "[0.3 0.4]",
        .failure => "[1]",
    } else switch (variant) {
        .atom => if (boolean) "[0 1]" else "[2 3]",
        .empty => "[]",
        .spine => "[[2] [3]]",
        .float => "[0.1 0.2]",
        .failure => "[{}]",
    };
}

fn binaryConstant(operation: ecl.kernels.numeric.BinaryOp, variant: Variant) []const u8 {
    const boolean = operation == .and_word or operation == .or_word;
    if (isBitwise(operation)) return switch (variant) {
        .failure => "{}",
        else => "3",
    };
    return switch (variant) {
        .failure => "{}",
        .float => "0.5",
        else => if (boolean) "1" else "4",
    };
}

fn reductionInitial(operation: ecl.kernels.numeric.BinaryOp) []const u8 {
    return switch (operation) {
        .add => "0",
        .mul => "1",
        .min => "10",
        .max => "0",
        .and_word => "1",
        .or_word => "0",
        // Any seed inside every other word's domain over the inputs.
        else => "1",
    };
}

fn reductionInput(variant: Variant) []const u8 {
    return switch (variant) {
        .atom => "[1 2 3]",
        .empty => "[]",
        .spine => "[[1] [2] [3]]",
        .float => "[0.1 0.2 0.3]",
        .failure => "[{}]",
    };
}

fn headedInput(operation: ecl.idioms.PhraseOp, variant: Variant) []const u8 {
    return switch (operation) {
        // The shape follows the list; `empty` is the single-row case, which
        // the fold returns unchanged.
        .reshape_sum, .reshape_product => switch (variant) {
            .atom => "[1 2 3 4 5 6] [2 3]",
            .empty => "[1 2 3] [1 3]",
            .spine => "[1 2 3 4 5 6] [3 2]",
            .float => "[0.1 -0.0 0.2 -0.0] [2 2]",
            // Overflow in column 1 of the second row.
            .failure => if (operation == .reshape_sum)
                "[1 9223372036854775807 1 1] [2 2]"
            else
                "[1 4611686018427387904 1 4] [2 2]",
        },
        // The mask follows the list. `empty` is the empty mask, which selects
        // nothing from anything; `spine` is a generic source; the failure
        // variant has a count at a position the source lacks, `at`'s fault.
        .where_at => switch (variant) {
            .atom => "\"abcd\" [1 0 2 1]",
            .empty => "\"abc\" []",
            .spine => "\"abc\" bytes [2 0 1]",
            .float => "[0.1 -0.0 0.2] [1 1 0]",
            .failure => "\"abc\" [1 0 1 1]",
        },
        // The head and the quotation it is consed onto. `empty` is the empty
        // quotation, which leaves the head alone; the spine variant has a
        // symbol head, which the built quotation pushes as data; the failure
        // variant underflows at the quotation's second `pop`.
        .cons_call => switch (variant) {
            .atom => "5 (dup)",
            .empty => "7 ()",
            .spine => "`w (dup)",
            .float => "1.5 (dup)",
            .failure => "1 (pop pop)",
        },
        // As above, beneath a protected value.
        .cons_dip => switch (variant) {
            .atom => "9 5 (dup)",
            .empty => "9 7 ()",
            .spine => "9 `w (dup)",
            .float => "9 1.5 (dup)",
            .failure => "9 1 (pop pop)",
        },
        // The list and its `dup`, one value. `empty` grades nothing; the
        // spine variant orders lists lexicographically; the failure variant
        // has an incomparable pair, `grade`'s fault.
        .grade_at => switch (variant) {
            .atom => "[3 1 2 1] dup",
            .empty => "[] dup",
            .spine => "[[1 2] [1] [0 9]] dup",
            .float => "[0.1 -0.0 0.2 -0.0] dup",
            .failure => "[1 \"x\" 2] dup",
        },
    };
}

/// Two lists for `lex-cmp-with`: typed lists, whose search stops at a
/// difference or a fault.
fn lexInput(variant: Variant) []const u8 {
    return switch (variant) {
        .atom => "[1 2 3] [1 2 4]",
        .empty => "[] [1 2]",
        .spine => "\"abc\" \"abd\"",
        .float => "[1 2 3] [1.0 2.5 1.0]",
        // Chars and numbers fault at their first pair, as `cmp` does.
        .failure => "\"ab\" [1 2]",
    };
}

fn expectStacksEquivalent(left: []const ecl.value.Value, right: []const ecl.value.Value) !void {
    try std.testing.expectEqual(left.len, right.len);
    for (left, right) |a, b| try expectValueEquivalent(a, b);
}

/// Compares the values that a program can see, without treating the choice of
/// packed leaf representation as behavior, because a program cannot see that
/// choice. Numeric leaves may differ when one execution can infer a byte range
/// earlier than the other. Indexing must still return the same integers, and
/// floats must stay bit-identical.
fn expectValueEquivalent(left: ecl.value.Value, right: ecl.value.Value) !void {
    try std.testing.expectEqual(left.tag(), right.tag());
    switch (left) {
        .int => |item| try std.testing.expectEqual(item, right.int),
        .float => |item| try std.testing.expectEqual(@as(u64, @bitCast(item)), @as(u64, @bitCast(right.float))),
        .char => |item| try std.testing.expectEqual(item, right.char),
        .symbol => |item| try std.testing.expectEqual(item, right.symbol),
        .task => |header| try std.testing.expectEqual(header, right.task),
        .port => |header| try std.testing.expectEqual(header, right.port),
        .address => |header| try std.testing.expectEqual(header, right.address),
        .list => |header| {
            try std.testing.expectEqual(header.length(), right.list.length());
            for (0..@as(usize, @intCast(header.length()))) |index| {
                try expectValueEquivalent(ecl.list.atUnchecked(left, index), ecl.list.atUnchecked(right, index));
            }
        },
        .dict => |header| {
            try std.testing.expectEqual(header.length(), right.dict.length());
            for (0..@as(usize, @intCast(header.length()))) |index| {
                try expectValueEquivalent(ecl.dict.keyAt(header, index), ecl.dict.keyAt(right.dict, index));
                try expectValueEquivalent(ecl.dict.valueAt(header, index), ecl.dict.valueAt(right.dict, index));
            }
        },
    }
}

/// Compares everything that a program can see of the two execution modes:
/// success or failure, the stack values (with bit-identical floats, through
/// `expectValueEquivalent`), and the rendered representation. Unlike the
/// exhaustive harness above, it also compares the complete error dict on
/// failure.
fn compareModesExactly(source: []const u8) !void {
    var automatic_heap: SessionHeap = .init;
    defer retireHeap(&automatic_heap);
    var generic_heap: SessionHeap = .init;
    defer retireHeap(&generic_heap);
    var automatic = try execute(source, .automatic, automatic_heap.allocator());
    defer automatic.deinit();
    var generic = try execute(source, .generic_only, generic_heap.allocator());
    defer generic.deinit();

    try std.testing.expectEqual(generic.failure != null, automatic.failure != null);
    if (automatic.failure) |automatic_failure| {
        var automatic_rendered = try automatic.runtime.renderValue(automatic_failure);
        defer automatic_rendered.deinit();
        var generic_rendered = try generic.runtime.renderValue(generic.failure.?);
        defer generic_rendered.deinit();
        try std.testing.expectEqualStrings(generic_rendered.bytes(), automatic_rendered.bytes());
        return;
    }
    try expectStacksEquivalent(automatic.runtime.stackItems(), generic.runtime.stackItems());
    var automatic_display = try automatic.runtime.stackDisplay();
    defer automatic_display.deinit();
    var generic_display = try generic.runtime.stackDisplay();
    defer generic_display.deinit();
    try std.testing.expectEqualStrings(generic_display.bytes(), automatic_display.bytes());
}

test "idioms: partial captures preserve generic behavior" {
    // `partial` prefixes a non-word value onto its quotation as itself, so a
    // captured constant reaches the same `constant` entries a hand-written
    // `(3 +)` does. These sources build the phrase the way programs do, so
    // recognition is proven against the runtime-constructed value.
    const sources = [_][]const u8{
        // Constant on the right, then the swapped (constant-left) form.
        "[1 2 3] 3 (+) cons each",
        "[1 2 3] 3 (swap -) cons each",
        "[1 2 3] 3 (-) cons each",
        // Nested spines, empties, and dict pervasion.
        "[[1 2] [3]] 10 (*) cons each",
        "[] 4 (+) cons each",
        // A captured list is a constant too.
        "[[1 2] [3 4]] [10 20] (+) cons each",
        // Floats must stay bit-identical, including signed zero.
        "[0.1 0.2 0.3] 0.3 (+) cons each",
        "[0.0 -0.0] -0.0 (+) cons each",
        "[1 2] 0.5 (swap /) cons each",
        // Failures: type, overflow, and domain must carry identical dicts.
        "[1 2] {} (+) cons each",
        "[9223372036854775807 1] 1 (+) cons each",
        "[1 0] 0 (swap div) cons each",
        // A captured word is quoted, so it is never a constant operand.
        "[1 2 3] (dup) first (pop) cons each",
        // Shapes that must NOT be recognized still agree with the generic
        // path: a wrapper spelled by hand and a longer phrase.
        "[1 2 3] ((3) first +) each",
        "[1 2 3] (3 pop 7 +) each",
    };
    for (sources) |source| {
        compareModesExactly(source) catch |err| {
            std.log.err("cons-capture differential failed for `{s}`", .{source});
            return err;
        };
    }

    // A recognized capture fuses the whole `each` into one kernel run: one
    // hit for the three elements. A hand-written `((3) first +)` falls through
    // to the generic frame machine, which runs the `first` kernel per element
    // without recognizing anything.
    try expectHits("[1 2 3] 3 (+) cons each", 1);
    try expectHits("[1 2 3] 3 (swap -) cons each", 1);
    try expectHits("[1 2 3] ((3) first +) each", 0);
    // Capturing a value that is not a word does not write a `first` into the
    // quotation, so a shadowing definition of `first` has no effect here.
    try expectHits("(pop 99) `first def [1 2 3] 3 (+) cons each", 1);
}

/// Phrase hits count only fused phrases, whatever else a source recognizes.
fn expectPhraseHits(source: []const u8, expected: u64) !void {
    var heap: SessionHeap = .init;
    defer retireHeap(&heap);
    var run = try execute(source, .automatic, heap.allocator());
    defer run.deinit();
    if (expected != metrics(&run.runtime).phrase_hits)
        std.log.err("phrase hit count for {s}: expected {d}, got {d}", .{ source, expected, metrics(&run.runtime).phrase_hits });
    try std.testing.expectEqual(expected, metrics(&run.runtime).phrase_hits);
}

fn expectHits(source: []const u8, expected: u64) !void {
    var heap: SessionHeap = .init;
    defer retireHeap(&heap);
    var run = try execute(source, .automatic, heap.allocator());
    defer run.deinit();
    if (expected != metrics(&run.runtime).idiom_hits)
        std.log.err("idiom hit count for {s}: expected {d}, got {d}", .{ source, expected, metrics(&run.runtime).idiom_hits });
    try std.testing.expectEqual(expected, metrics(&run.runtime).idiom_hits);
}

test "idioms: where at fuses only the trusted at and keeps at's results" {
    // Every representation a source can have, masks shorter than the source,
    // counts above one, and a mask that is all zeros, against the words run
    // one at a time.
    for ([_][]const u8{
        "\"abcdef\" [1 0 1] where at",
        "\"abcdef\" bytes [0 2 1] where at",
        "\"abc\" [2 0 0 0 0] where at",
        "[1 2 3 4] [1 1 0 1] where at",
        "[1.5 2.5] [0 1] where at",
        "\"\u{2713}x\u{2713}\" [1 0 1] where at",
        "[1 2 3] [0 0 0] where at",
        "[1 2 3] [1 0 1] 0 = where at",
        "\"abc\" bytes 1000000 take dup 98 = where at len",
        "\"abc\" bytes 1000000 take dup 97 > where at len",
        "\"abc\" 1000000 take dup \\b = where at len",
        "\"\u{2713}x\" 1000 take dup \\x > where at",
        // Masks spanning several count blocks; the stacks compare by value.
        "\"abcdefg\" bytes 1000 take dup 97 = where at",
        "\"abcdefgh\" bytes 600 take [0 2 1] bytes 600 take where at",
    }) |source| {
        compareExecutions(source) catch |err| {
            std.log.err("where at differs for `{s}`", .{source});
            return err;
        };
        try expectPhraseHits(source, 1);
    }
    // A user definition of `at` is not the builtin word, so the phrase is not
    // fused, and the words run as written, through that definition.
    try expectPhraseHits("(pop pop \"shadowed\") `at def \"abc\" [1 0 1] where at", 0);
    try expectPhraseHits("[1 2 3] [1 0 1] where", 0);
    // A mask that is not bytes, or a generic source, keeps the two words,
    // whose own gather handles them.
    try expectPhraseHits("[1 2 3] [1 0 1000] where at", 0);
    try expectPhraseHits("([1] \"a\" [2]) [1 0 3] where at", 0);
    // Symbols have no typed leaf, so a symbol list is a generic source too.
    try expectPhraseHits("[a b c] [1 0 1] where at", 0);
}

test "idioms: dup grade at sorts without building the permutation" {
    for ([_][]const u8{
        "[a c b a] dup grade at",
        "\"hello\" dup grade at",
        "\"hello\" bytes dup grade at",
        "10000 range reverse dup grade at",
        "[2.5 -0.0 0.0 -1.5] dup grade at",
    }) |source| {
        compareExecutions(source) catch |err| {
            std.log.err("dup grade at differs for `{s}`", .{source});
            return err;
        };
        try expectPhraseHits(source, 1);
    }
    // Only a list gathered through its own grade fuses: an equal list that is
    // a different value, a different list, or a gather that is not the word
    // `at` runs the words as written.
    try expectPhraseHits("[3 1 2] [3 1 2] grade at", 0);
    try expectPhraseHits("[9 8 7] [3 1 2] grade at", 0);
    try expectPhraseHits("[3 1 2] dup grade (at) apply", 0);
    try expectPhraseHits("(pop pop \"shadowed\") `at def [3 1 2] dup grade at", 0);
}

test "idioms: match stencil decides windows without building them" {
    const grain = std.fmt.comptimePrint("{d}", .{ecl.equal.flat_leaf_grain});
    const at_grain = "\"" ++ @as([ecl.equal.flat_leaf_grain]u8, @splat('a')) ++ "\"";
    const past_grain = "\"" ++ @as([ecl.equal.flat_leaf_grain + 1]u8, @splat('a')) ++ "\"";
    // Typed sources of every representation against typed constants across
    // widths, boxed sources and constants against typed ones, constants no
    // window can match, the widest window one grain allows, masks long enough
    // to cross budget boundaries, and a needle consed in at run time, against
    // the quotation applied to each window.
    for ([_][]const u8{
        "\"abcabc\" 2 (\"bc\" match?) stencil",
        "\"abcabc\" 2 (\"bc\" swap match?) stencil",
        "\"a\u{2713}b\u{2713}b\" 2 (\"\u{2713}b\" match?) stencil",
        "\"ab\u{2713}\" 2 (\"ab\" match?) stencil",
        "\"ab\" bytes 2 ([97 98] match?) stencil",
        "\"ab\" 2 ([97 98] match?) stencil",
        "[1 2 3 1 2] 2 ([1 2.0] match?) stencil",
        "[0.0 1.5 -0.0 1.5] 2 ([0 1.5] match?) stencil",
        "(1 2 \"x\" 1 2) 2 ([1 2] match?) stencil",
        "([1] 2 \\a) 1 (\"a\" match?) stencil",
        "\"abc\" 2 (\"abc\" match?) stencil",
        "\"abc\" 2 (5 match?) stencil",
        "\"a\" [300] reshape " ++ grain ++ " (" ++ at_grain ++ " match?) stencil",
        "\"ab\" [140000] reshape 3 (\"bab\" match?) stencil",
        "\"ab\" [140000] reshape 3 ([1 2] match?) stencil",
        "\"abcabc\" \"bc\" dup len swap (match?) cons stencil",
    }) |source| {
        compareExecutions(source) catch |err| {
            std.log.err("match stencil differs for `{s}`", .{source});
            return err;
        };
    }
    // A user definition of `match?` is not the builtin word, and a symbol
    // constant or another quotation shape is not the idiom.
    try expectHits("(pop pop 1) `match? def \"abc\" 1 (\"b\" match?) stencil", 0);
    try expectHits("\"abc\" 1 (`b match?) stencil", 0);
    try expectHits("\"abc\" 1 (\"b\" match? not) stencil", 0);
    // Two boxed lists may hold lists to walk; a window wider than one grain,
    // a stencil that applies nothing, and every shape `stencil` faults on
    // keep the generic route, whose own results and errors stand.
    try expectHits("((1) (2)) 1 (((1)) match?) stencil", 0);
    try expectHits("\"a\" [300] reshape 257 (" ++ past_grain ++ " match?) stencil", 0);
    try expectHits("\"ab\" 3 (\"abc\" match?) stencil", 0);
    try expectHits("[] 1 (\"\" match?) stencil", 0);
    try expectHits("\"ab\" 0 (\"\" match?) stencil", 0);
    try expectHits("{a 1} 1 (\"a\" match?) stencil", 0);
}

test "idioms: a caller's quotation is recognized inside prelude definitions" {
    // `all?` and `filter` pass their caller's quotation to `each` from inside
    // the prelude. The quotation's words resolve through their own links there,
    // as they do anywhere. Therefore recognition reads the same definitions
    // that dispatch runs.
    const sources = [_][]const u8{
        "[1 2 3] (0 >=) all?",
        "[1 -2 3] (0 >=) all?",
        "[1 2 3 4 5 6] (3 mod) filter",
        "[1 2 9223372036854775807] (1 +) all?",
        "[1 a] (1 +) filter",
        // A caller that shadows the word keeps its own definition.
        "(pop 1) `neg def [5 6] (neg) all?",
    };
    for (sources) |source| {
        compareModesExactly(source) catch |err| {
            std.log.err("prelude-hosted differential failed for `{s}`", .{source});
            return err;
        };
    }
    // `each` and `all?`'s own `(and)` fold.
    try expectHits("[1 2 3] (0 >=) all?", 2);
    try expectHits("[1 2 3 4 5 6] (3 mod) filter", 1);
    // The shadowed `neg` is not recognized, so only the fold is recognized.
    try expectHits("(pop 1) `neg def [5 6] (neg) all?", 1);
    // A `(cmp)` comparator passed to `lex-cmp-with`.
    try expectHits("[1 2 3] [1 2 4] (cmp) lex-cmp-with", 1);
    try expectHits("\"abc\" \"abd\" (cmp) lex-cmp-with", 1);
}

test "idioms: scalar programs preserve generic behavior" {
    // An `each` or `zip-with` quotation of numeric operations, constants, and
    // stack words runs as one compiled program per element. Results, their
    // representations, and failures must match calling the quotation per
    // element, including which step faults first.
    const sources = [_][]const u8{
        "[1 2 3 4 5 6] (3 mod 0 =) each",
        "[1.5 -2.5 0.0] (2.0 * floor) each",
        "[0.0 -0.0 1.0] (neg 0.0 +) each",
        "[1 2 3] (10 swap - neg) each",
        "[1 2 3] (dup *) each",
        "[1 2 3] (dup 2 * swap 3 * +) each",
        "[1 2 3] (10 over -) each",
        "[1 2] (5 pop 2 *) each",
        "[200 100 50] (2 * 300 min) each",
        "[1 2 3] [4 5 6] (+ 2 *) zip-with",
        "[1 2 3] [4 5 6] (over * +) zip-with",
        "[1 2 3] 10 (- neg) zip-with",
        "10 [1 2 3] (- neg) zip-with",
        "[12 13 11] 10 (- 2 *) each-prior",
        "[1 2 3 4 5 6] (3 mod 0 =) filter",
        // A char is its codepoint to every numeric word.
        "\"a{b}c\" (dup \\} = swap \\{ = or not) each",
        "\"aλ😀\" (\\a -) each",
        "\"abc\" (1 + 2 *) each",
        "\"abc\" \"abd\" (= not) zip-with",
        "\"abc\" \\b (< not) zip-with",
        "\\b \"abc\" (- neg) zip-with",
        // A char the program passes through unchanged stays a char.
        "\"abc\" (1 + pop \\z) each",
        "\"abc\" (dup \\a = pop) each",
        "[1 2] (1 + pop \\z) each",
        // Faults: the first fault in element order, reported by the word that
        // raises it.
        "[1 9223372036854775807] (2 * 1 +) each",
        "[1 9223372036854775807] (1 + 2 *) each",
        "[4 -1 9] (sqrt neg) each",
        "[2 0 4] (10 swap div 1 +) each",
        "[1 9223372036854775807] (dup * pop 1) each",
        "[1 9223372036854775807] [1 1] (+ 2 *) zip-with",
        "\"abc\" (1 + not) each",
        "\"abc\" (\\b - 1 swap div) each",
        // Shapes that a scalar program does not accept still agree with the
        // generic path.
        "[1 2] (`a + 1 +) each",
        "[1 2] ([1 2] + 1 +) each",
        "(1 2 3) (1 + 2 *) each",
        "[[1 2] [3]] (1 + 2 *) each",
        "[1 2 3] [4 5] (+ 2 *) zip-with",
        "[1 2] (dup) each",
        "(pop 9) `dup def [1 2] (dup *) each",
        "(pop 9) `over def [1 2] (10 over -) each",
    };
    for (sources) |source| {
        compareModesExactly(source) catch |err| {
            std.log.err("scalar-program differential failed for `{s}`", .{source});
            return err;
        };
    }
    try compareModesExactly("[1 2] (0 mod 1 +) each");
    try expectHits("[1 2 3] (3 mod 0 =) each", 1);
    try expectHits("[1 2 3] (dup *) each", 1);
    try expectHits("[1 2 3] [4 5 6] (+ 2 *) zip-with", 1);
    try expectHits("\"a{b}c\" (dup \\} = swap \\{ = or not) each", 1);
    try expectHits("\"abc\" (1 + pop \\z) each", 1);
    // A quotation that uses a shadowed stack word is not compiled.
    try expectHits("(pop 9) `dup def [1 2] (dup *) each", 0);
}

test "idioms: a program holds the quotations its combinators apply" {
    // A quotation literal that a combinator applies inside a compiled
    // quotation is compiled at the combinator's position. Each source agrees
    // with the generic path, and each case states whether it ran as one
    // program.
    const cases = [_]struct { source: []const u8, hits: u64 }{
        .{ .source = "[1 2 3] ((1 +) apply 2 *) each", .hits = 1 },
        .{ .source = "[1 2 3] (dup (1 +) dip +) each", .hits = 1 },
        .{ .source = "[1 2 3] ((1 +) (2 *) bi +) each", .hits = 1 },
        .{ .source = "[1 2 3] ((1 +) (2 *) (neg) tri + +) each", .hits = 1 },
        .{ .source = "[1 2 3] (dup (1 +) (2 *) bracket +) each", .hits = 1 },
        .{ .source = "[1 2 3] (2 (+) below + +) each", .hits = 1 },
        .{ .source = "[1 2 3] (2 (+) above + +) each", .hits = 1 },
        .{ .source = "[1 2 3] (|x| x x * x +) each", .hits = 1 },
        .{ .source = "[1 2 3] (|x| x (|y| y 1 +) apply x *) each", .hits = 1 },
        .{ .source = "[1 2 3] (dup ((1 +) (2 *) bi +) dip +) each", .hits = 1 },
        .{ .source = "[1 2 3] [4 5 6] ((1 +) dip *) zip-with", .hits = 1 },
        .{ .source = "0 [1 2 3] ((2 *) dip +) fold", .hits = 1 },
        .{ .source = "0 [1 2 3] ((+) (-) bi *) scan", .hits = 1 },
        // A quotation longer than a stack summary reads.
        .{ .source = "[1 2 3] (dup (1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 +) dip +) each", .hits = 1 },
        .{ .source = "[1 2 3] ((1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 +) (2 *) bi +) each", .hits = 1 },
        .{ .source = "[1 2 3] ((1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 +) above +) each", .hits = 1 },
        .{ .source = "[1 2 3] ((1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 +) below +) each", .hits = 1 },
        // A literal that a stack word moved before its combinator took it.
        .{ .source = "[1 2 3] ((1 +) (2 *) swap bi -) each", .hits = 1 },
        .{ .source = "[1 2 3] ((1 +) dup bi +) each", .hits = 1 },
        .{ .source = "[1 2 3] ((1 +) over pop apply) each", .hits = 1 },
        // Quotations given as one list.
        .{ .source = "[1 2 3] ([(1 +) (2 *)] cleave +) each", .hits = 1 },
        .{ .source = "[1 2 3] (dup [(1 +) (2 *)] spread +) each", .hits = 1 },
        // Faults inside an applied quotation, in element order.
        .{ .source = "[4 0 2] (dup (8 swap div) dip +) each", .hits = 1 },
        .{ .source = "[4 0 2] ((1 +) (8 swap div) bi +) each", .hits = 1 },
        .{ .source = "[4 0 2] (2 (div) below + +) each", .hits = 1 },
        // Shapes that a scalar program does not accept.
        .{ .source = "[1 2 3] ((0 >) (1 +) (1 -) if) each", .hits = 0 },
        .{ .source = "(1 +) `inc def [1 2 3] (inc 2 *) each", .hits = 0 },
        .{ .source = "(1 +) `inc def [1 2 3] (dup (inc) dip +) each", .hits = 0 },
        .{ .source = "(apply) `run def [1 2 3] ((1 +) run 2 *) each", .hits = 0 },
        .{ .source = "(apply) `dip def [1 2 3] (dup (1 +) dip +) each", .hits = 0 },
        .{ .source = "(pop pop 7) `bi def [1 2 3] ((1 +) (2 *) bi) each", .hits = 0 },
        .{ .source = "[1 2 3] ((1 +) dip) each", .hits = 0 },
        .{ .source = "[1 2 3] ((1 +) (2 *) bi) each", .hits = 0 },
        .{ .source = "[1 2 3] ((len) apply) each", .hits = 0 },
    };
    for (cases) |case| {
        compareModesExactly(case.source) catch |err| {
            std.log.err("combinator-program differential failed for `{s}`", .{case.source});
            return err;
        };
        try expectHits(case.source, case.hits);
    }
}

test "idioms: reductions run two-input programs in order" {
    // `fold`, `fold1`, and `scan` feed the accumulator as the program's first
    // input and the element as its second, one element at a time.
    const sources = [_][]const u8{
        "0 [1 2 3 4] (-) fold",
        "0 [1 2 3 4] (-) scan",
        "[1 2 3 4] (-) fold1",
        "0 [1 2 3 4] (swap 2 * +) scan",
        "1 [1 2 3 4] (over + *) scan",
        "0.5 [1 2 3] (+ 2 *) fold",
        "1 [1.5 2.5] (* 1 +) scan",
        "0 [1 2 3] (swap pop) scan",
        "0 [255 1] (+ 1 +) scan",
        "0 [1 2.5 3] (max) scan",
        "[5] (-) fold1",
        "0 [] (2 * +) fold",
        "0 [] (2 * +) scan",
        // A builtin's fault inside the quotation.
        "100 [1 2 0 4] (swap div) scan",
        "[1 2 0 4] (div) fold1",
        "[1 2 0 4] (1 + div) fold1",
        "[1 2 0 4] (mod) fold1",
        "0 [9223372036854775807 1] (+ 1 +) fold",
        "0 \"abc\" (2 * +) fold",
        "\\a \"abc\" (swap pop) scan",
        "\\a \"\" (swap pop) fold",
        "\"abc\" (max 1 +) fold1",
        "\\a \"abc\" (- 1 swap div) scan",
        // Shapes that a scalar program does not accept.
        "`a [1 2 3] (2 * +) fold",
        "0 [1 b 3] (2 * +) fold",
        "[0] [1 2 3] (2 * +) fold",
        "(pop 1) `neg def 0 [1 2 3] (neg +) scan",
    };
    for (sources) |source| {
        compareModesExactly(source) catch |err| {
            std.log.err("reduction-program differential failed for `{s}`", .{source});
            return err;
        };
    }
    try expectHits("0 [1 2 3] (dup * +) fold", 1);
    try expectHits("0 [1 2 3] (2 * -) scan", 1);
    try expectHits("[1 2 3] (-) fold1", 1);
    try expectHits("0 \"abc\" (2 * +) fold", 1);
    try expectHits("(pop 1) `neg def 0 [1 2 3] (neg +) scan", 0);
}

test "idioms: scalar programs run a block at a time and fault as per element" {
    // Over numeric leaves a program runs each instruction across a block of
    // elements through the typed kernels. A block that faults is replayed
    // element by element, so when an earlier element faults at a later step
    // and a later element at an earlier one, the earlier element's fault wins.
    const sources = [_][]const u8{
        "1000 range (3 mod 0 =) each",
        "1000 range 100 mod (2 * 1 +) each",
        "1000 range 300 mod (1 +) each",
        "1000 range 0.5 * (2.0 * floor) each",
        "1000 range 0.5 * (floor 3 mod) each",
        "1000 range (sqrt floor) each",
        "1000 range dup (+ 2 *) zip-with",
        "1000 range 0.5 * 1000 range (* 1 +) zip-with",
        "7 1000 range (- neg) zip-with",
        "1000 range (2 3 + *) each",
        "1000 range 2 mod (not) each",
        "1000 range 0.5 * 1000 range (max) zip-with",
        "1000 range (3 mod 0 =) filter",
        "1000 range 97 + char (\\z - 2 *) each",
        "1000 range 900 + char (\\a -) each",
        "1000 range 97 + char dup (= not) zip-with",
        "1000 range 97 + char (dup \\} = swap \\{ = or not) each",
        // Faults, in later blocks and in both orders within one block.
        "1000 range 600 9223372036854775807 put (1 + 2 *) each",
        "1000 range 600 4611686018427387904 put 601 9223372036854775807 put (2 * 1 +) each",
        "1000 range 601 4611686018427387904 put 600 9223372036854775807 put (2 * 1 +) each",
        "1000 range 300 0 put (10 swap div 1 +) each",
        "1000 range 1.0 * 500 -1.0 put (sqrt 1 +) each",
        "1000 range 200 + char 600 \\a put (\\a - 1 swap div) each",
    };
    for (sources) |source| {
        compareModesExactly(source) catch |err| {
            std.log.err("block-program differential failed for `{s}`", .{source});
            return err;
        };
    }
}

test "idioms: length each preserves errors dictionaries shadowing and generated quotations" {
    const cases = [_][]const u8{
        "[[] [1] [1 2] \"λ😀\"] (len) each",
        "[] (len) each",
        "[[1] 2] (len) each",
        "[[1] {}] (len) each",
        "\"ab\" (len) each",
        "{\"a\" [1 2] [3] []} (len) each",
        "{\"a\" [1] \"b\" 2} (len) each",
        "{} (len) each",
        "(pop 99) `len def [[1] []] (len) each",
        "(len) `q set (pop 99) `len def [[1] []] q each",
        "[[1] []] (len) () cat each",
    };
    for (cases) |source| try compareModesExactly(source);
    try expectHits("[[1] []] (len) each", 1);
    try expectHits("(pop 99) `len def [[1] []] (len) each", 0);
}

test "idioms: transitioning reduction seeds preserve exact scalar semantics" {
    for ([_][]const u8{
        // Empty inputs, and fold1 over one element, never invoke the reducer.
        "0 [] (+) fold",                                               "0 [] (+) scan",                                         "`seed [] (+) fold",
        "[7] (/) fold1",                                               "[0] (/) fold1",                                         "[1.5] (+) fold1",
        // Promotion, the first scan entry, non-associativity, and signed zero.
        "0 [1.5] (+) fold",                                            "0 [1.5] (+) scan",                                      "0 [1.5 2.5 3.5] (+) fold",
        "0 [1.5 2.5 3.5] (+) scan",                                    "0 [1e16 1.0 -1e16] (+) fold",                           "0 [1e16 1.0 -1e16] (+) scan",
        "0 [-0.0 -0.0] (+) scan",                                      "0 [-0.0 1.0] (*) scan",                                 "8 [0.5 0.25] (-) scan",
        "16 [2 4] (/) fold",                                           "16 [2 4] (/) scan",                                     "[16 2 4] (/) fold1",
        "2 [2 3] (pow) scan",                                          "2 [2 3] (atan2) scan",
        // Other reducer quotations stay on the generic path. Comparisons must
        // not convert either seed in advance, because that would lose
        // precision when ints and floats are mixed.
                                         "0.5 [1 0] (>) scan",
        "0.5 [1.0 0.0] (=) scan",                                      "9007199254740993 [9007199254740992.0 1.0] (=) scan",    "9007199254740992.0 [9007199254740993 1] (<) scan",
        // Complete fault dictionaries, including source site and trace, at
        // both the transition and a later stable step.
        "16 [0 2] (/) fold",                                           "16 [0 2] (/) scan",                                     "16 [2 0] (/) fold",
        "16 [2 0] (/) scan",                                           "0 [-1.0 2.0] (/) scan",                                 "0 [0.0] (/) scan",
        "0 [1e308 1e308] (+) fold",                                    "0 [1e308 1e308] (+) scan",                              "2 [1e308] (*) scan",
        "0 [inf -inf] (+) fold",                                       "0 [inf -inf] (+) scan",                                 "0 [inf 2.0] (*) scan",
        // Seeds already in the stable class enter the inlined loop directly,
        // with no transition step.
        "0.0 [1e308 1e308] (+) fold",                                  "0.0 [inf -inf] (+) scan",                               "-0.0 [-0.0 -0.0] (+) fold",
        "0.0 [1.0 2.0] (max) scan",                                    "0.0 [2.0 -1.0] (min) fold",                             "0 [1 2 9223372036854775807] (+) fold",
        "1.0 [1e200 1e200] (*) fold",                                  "1.0 [-0.0 2.0] (*) scan",                               "1.0 [inf 0.0] (*) scan",
        "1 [3037000500 3037000500] (*) fold",
        // Vector reductions write in place to each accumulator that they own,
        // and they never write in place to seeds, scan outputs, nested rows, or
        // dict rows.
                                 "[[1.0 2.0] [3.0 4.0] [5.0 6.0]] (+) fold1",             "[[1 2] [3 4] [0.5 0.5] [1 1]] (+) fold1",
        "[[1.0 2.0] [3.0 4.0] [1e308 1e308] [1e308 1e308]] (+) fold1", "[1 2 [3]] (+) fold1",                                   "[0.0 0.0] `seed set seed [[1.0 2.0] [3.0 4.0]] (+) fold seed",
        "[0.0 0.0] [[1.0 2.0] [3.0 4.0]] (+) scan",                    "[[[1 2] [3 4]] [[5 6] [7 8]] [[1 1] [1 1]]] (+) fold1", "[{a 1} {a 2} {a 3}] (+) fold1",
        "[[2.0 3.0] [0.5 0.5] [4.0 4.0]] (*) fold1",                   "[[1.0 5.0] [3.0 2.0] [2.0 4.0]] (max) fold1",
        // Shapes that are not a fixpoint or not a leaf, and words that a
        // program has redefined, stay on the generic path.
                  "0 [1.0 2.0] (min) scan",
        "0 [1.0 -2.0] (max) scan",                                     "0 [1 2.0 3] (+) scan",                                  "0 [[1.0] [2.0]] (+) scan",
        "0 [1.0 bad] (+) fold",                                        "0 [1.0 2.0] (+ dup pop) scan",                          "(pop pop 7) `+ def 0 [1.0 2.0] (+) scan",
    }) |source| compareModesExactly(source) catch |err| {
        std.log.err("transitioning reduction differential failed for `{s}`", .{source});
        return err;
    };
    // Resumption preserves all scan entries, not merely the final value;
    // faults on the far side of a quantum keep their full source metadata.
    for ([_][]const u8{
        "65537 range 0.0 * 0.1 + 0 swap (+) scan",
        "65537 range 0.0 * 65536 inf put 0 swap (*) fold",
        "65537 range 0.0 * 65536 inf put 0 swap (*) scan",
    }) |source| try compareModesExactly(source);
}

test "idioms: boolean folds and fold1 preserve seeds errors and bindings" {
    for ([_][]const u8{
        "1 [1 0 1] (and) fold",                   "0 [0 0 1] (or) fold",
        "[1 0 1] (and) fold1",                    "[0 0 1] (or) fold1",
        "`seed [] (and) fold",                    "[7] (and) fold1",
        "[1 2] (and) fold1",                      "[0 2] (or) fold1",
        "[[1 0] [0 1]] (or) fold1",               "0 [1 bad] (and) fold",
        "1 [1 bad] (or) fold",                    "[1.0 0.0] (and) fold1",
        "[9223372036854775807 1] (+) fold1",      "[1 2 3] (-) fold1",
        "[1 2] (pop pop) fold1",                  "[1 2] (pair) fold1",
        "(pop pop 9) `and def [1 0] (and) fold1", "(pop pop 9) `or def 0 [0 0] (or) fold",
        "(pop 1) `not def 1 [1 0] (and) fold",    "(pop pop 7) `fold1 def [1 0] (and) fold1",
        // Comparison masks are byte leaves; the int seed widens their 0/1.
        "5 range 0 >= 1 swap (and) fold",         "5 range 3 >= 0 swap (or) fold",
        "5 range 2 >= 1 swap (and) scan",         "5 range 3 >= 0 swap (or) scan",
        "5 range 2 >= (and) fold1",               "5 range 3 >= (or) fold1",
        "5 range 2 >= 2 swap (and) fold",         "5 range 2 >= 1.0 swap (or) scan",
    }) |source| compareModesExactly(source) catch |err| {
        std.log.err("reduction comparison failed for {s}", .{source});
        return err;
    };
    try expectHits("1 [1 0 1] (and) fold", 1);
    try expectHits("0 [0 0 1] (or) fold", 1);
    try expectHits("[1 0 1] (and) fold1", 1);
    try expectHits("[0 0 1] (or) fold1", 1);
}

test "idioms: a phrase matches alike inline, inside combinators, and in definitions" {
    // Recognition happens where the phrase's first word executes, so the
    // source of the code cannot change the outcome. Each form fuses once and
    // agrees with generic execution. The registry test compares a fused
    // failure field by field, because a fused fault's trace differs.
    const fused = [_][]const u8{
        "[1 2 3 4 5 6] [2 3] reshape sum",
        "[1.5 2.5 3.5 4.5] [2 2] reshape product",
        "[0] (pop [1 2 3 4 5 6] [3 2] reshape sum) each",
        "([1 2 3 4 5 6] [2 3] reshape sum) apply",
        "([2 3] reshape sum) `columns def [1 2 3 4 5 6] columns",
        // When the fold needs more than one turn's budget, it continues as a
        // work driver.
        "300000 range 1.5 + [3 100000] reshape sum",
        "[1] 300000 take [100000 3] reshape product",
    };
    for (fused) |source| {
        compareModesExactly(source) catch |err| {
            std.log.err("phrase differential failed for `{s}`", .{source});
            return err;
        };
    }
    for (fused) |source| try expectPhraseHits(source, 1);
    // `cons apply` is itself a phrase, so the quotation it runs adds its
    // own fused phrase: two hits.
    const cons_source = "[2 3] ([1 2 3 4 5 6] swap reshape sum) cons apply";
    try compareModesExactly(cons_source);
    try expectPhraseHits(cons_source, 2);
    try expectHits("[1 2 3 4 5 6] [2 3] reshape sum", 1);
    try expectHits("[0] (pop [1 2 3 4 5 6] [3 2] reshape sum) each", 1);

    // Words that do not continue the phrase run as written. A user `sum`
    // shadows the builtin. A shape that the fold cannot take (cycling, three
    // axes, or a generic list), and a phrase split across a definition, reach
    // `sum` itself.
    const declined = [_][]const u8{
        "(pop 99) `sum def [1 2 3 4] [2 2] reshape sum",
        "[1 2 3] [2 2] reshape sum",
        "[1 2 3 4 5 6 7 8] [2 2 2] reshape sum",
        "[1 2.5 3 4] [2 2] reshape sum",
        "([2 2] reshape) `rows def [1 2 3 4] rows sum",
    };
    for (declined) |source| {
        compareModesExactly(source) catch |err| {
            std.log.err("declined phrase differential failed for `{s}`", .{source});
            return err;
        };
    }
    for (declined) |source| try expectPhraseHits(source, 0);
    try expectHits("(pop 99) `sum def [1 2 3 4] [2 2] reshape sum", 0);
    try expectHits("[1 2 3] [2 2] reshape sum", 0);
    try expectHits("([2 2] reshape) `rows def [1 2 3 4] rows sum", 0);
}

/// The deepest frame stack a source reaches.
fn maxFrames(source: []const u8) !usize {
    var heap: SessionHeap = .init;
    defer retireHeap(&heap);
    var run = try execute(source, .automatic, heap.allocator());
    defer run.deinit();
    try std.testing.expect(run.failure == null);
    return metrics(&run.runtime).max_frames;
}

test "frames: tail position reuses control" {
    // A named tail call keeps no frame, at the root or inside a module. While
    // an `if` runs its test, two frames exist: the test's application and the
    // evaluation that calls the chosen branch.
    try std.testing.expect(try maxFrames("((0 >) (1 - countdown) (pop) if) `countdown def 20000 countdown") <= 2);
    try std.testing.expect(try maxFrames("([(0 >) (1 - countdown) (pop)] cond) `countdown def 20000 countdown") <= 2);
    try std.testing.expect(try maxFrames("((0 =) (1 - countdown) unless) `countdown def 20000 countdown") <= 2);
    const module = "(( n -- ) ((0 >) (1 - countdown) (pop) if) `countdown def) `m @defm ";
    try std.testing.expectEqual(try maxFrames(module ++ "20 m.countdown"), try maxFrames(module ++ "20000 m.countdown"));
    // `linrec`'s pending applications are a count, and an iteration's
    // finished continuations do not accumulate.
    try std.testing.expectEqual(
        try maxFrames("10000 (dup 0 =) () (1 -) (1 +) linrec"),
        try maxFrames("20000 (dup 0 =) () (1 -) (1 +) linrec"),
    );
    try std.testing.expect(try maxFrames("100000 () times") <= 2);
}
