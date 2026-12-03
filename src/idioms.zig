//! Idiom recognition. The registry in this file is a closed list of
//! phrases. A phrase matches only when each of its words resolves to the
//! expected core builtin where the phrase runs. When no phrase matches, or a
//! matched phrase's operands do not qualify, execution falls back to the
//! generic code.
//!
//! The registry holds these entries, grouped by the context that submits the
//! candidate:
//!
//!   * `each`: a unary numeric word, a binary numeric word with a constant on
//!     either side (`(c op)` or `(c swap op)`), `(len)`, which reads the
//!     stored lengths of the children into a typed result, `(int)` and
//!     `(float)`, and `(c match?)`. Dictionary inputs keep the generic `each`
//!     semantics.
//!   * `zip-with`: a binary numeric word.
//!   * `fold`, `fold1`, and `scan`: a binary numeric word, including the
//!     boolean words. Over an int seed and int or byte lanes it runs as one
//!     typed sequential loop; the `comptime` check below requires a typed plan
//!     for every such entry. A scan whose word returns 0 or 1 stores a mask. A
//!     recognized `fold1` starts after the first element of the original
//!     input, so it never builds a tail. An empty fold returns its seed and a
//!     singleton `fold1` returns its one element, without running the word.
//!   * `lex-cmp-with`: `(cmp)` as the element comparator.
//!   * `stencil`: `(c match?)`, which writes the mask of matching windows
//!     without building the windows, where every window can be decided on flat
//!     data and `stencil` would apply the quotation at least once.
//!   * Phrases continued after a kernel head: `reshape sum`,
//!     `reshape product`, `where at`, `cons apply`, `cons dip`, and
//!     `dup grade at`.
//!
//! A quotation passed to `each`, `zip-with`, `fold`, `fold1`, or `scan` that
//! matches no entry may still compile to a scalar program (`compileProgram`).
//! A finite iteration records the match for each word position in its
//! `ResolutionPlan`, keyed by the publication counter, so later elements in
//! the same publication skip the match.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const intern = @import("intern.zig");
const env = @import("env.zig");
const machine = @import("machine.zig");
const equal = @import("equal.zig");
const numeric = @import("kernel_numeric.zig");
const order = @import("kernel_order.zig");
const sequence = @import("kernel_sequence.zig");
const combinators = @import("combinators.zig");
const lower = @import("lower.zig");
const prims = @import("prims.zig");

const Value = value.Value;
const Fiber = machine.Fiber;
const MachineError = machine.MachineError;

pub const Context = enum {
    /// A builtin head continued by the words after it.
    phrase,
    each,
    zip_with,
    fold,
    fold1,
    scan,
    lex_cmp,
    /// A quotation `stencil` applies to every window of its list.
    stencil,
};
pub const PhraseOp = enum {
    /// `reshape` continued by `sum` or `product`: the fold over the rows that
    /// a two-axis reshape would build, computed without building them.
    reshape_sum,
    reshape_product,
    /// `where` continued by `at`: the elements that a mask selects, computed
    /// without the index list that `where` would build.
    where_at,
    /// `cons` continued by `apply`: `x (q) cons apply` runs `q` with `x` on
    /// the stack, which is what calling `(x q...)` does, without building
    /// `(x q...)`. `cons` stores its head as data, so this holds for every
    /// head. For example, a symbol head is stored quoted, and the built
    /// quotation would push it.
    cons_call,
    /// `cons` continued by `dip`: `x (q) cons dip` protects the value beneath
    /// `x` and runs `q` with `x` on the stack, without building `(x q...)`.
    cons_dip,
    /// `grade` continued by `at` over the list that it grades, in the
    /// arrangement that `dup grade at` leaves: the sorted list, computed
    /// without the permutation that `grade` would build and `at` would gather
    /// through.
    grade_at,

    pub fn spelling(self: PhraseOp) []const u8 {
        return switch (self) {
            .reshape_sum, .reshape_product => "reshape",
            .where_at => "where",
            .cons_call, .cons_dip => "cons",
            .grade_at => "grade",
        };
    }
};
pub const Operation = union(enum) {
    unary: numeric.UnaryOp,
    binary: numeric.BinaryOp,
    match,
    length,
    /// `int` or `float` converting each element.
    conversion: prims.NumericParseTarget,
    /// `cmp` as a lexicographic comparator.
    cmp,
    phrase: PhraseOp,

    pub fn spelling(self: Operation) []const u8 {
        return switch (self) {
            .unary => |operation| operation.spelling(),
            .binary => |operation| operation.spelling(),
            .match => "match?",
            .length => "len",
            .conversion => |target| target.spelling(),
            .cmp => "cmp",
            .phrase => |operation| operation.spelling(),
        };
    }
};
pub const ExpectedWord = struct {
    spelling: []const u8,
};
pub const PatternAtom = union(enum) {
    /// A non-word value, which becomes the operation's constant operand.
    constant,
    /// The entry's own operation word, which is also its active word.
    operation,
    word: ExpectedWord,
};
pub const RegistryEntry = struct {
    context: Context,
    pattern: []const PatternAtom,
    operation: Operation,
    constant_left: bool = false,
    source_word: ?[]const u8 = null,
    /// Words that must follow the head in the code that the head runs from.
    /// They are checked where the head runs, and the phrase consumes them when
    /// it applies.
    following: []const ExpectedWord = &.{},
};

const operation_pattern = [_]PatternAtom{.operation};
const constant_operation_pattern = [_]PatternAtom{ .constant, .operation };
const constant_swap_operation_pattern = [_]PatternAtom{
    .constant,
    .{ .word = .{ .spelling = "swap" } },
    .operation,
};
const unary_count = @typeInfo(numeric.UnaryOp).@"enum".field_names.len;
const binary_count = @typeInfo(numeric.BinaryOp).@"enum".field_names.len;
pub const registry = blk: {
    var entries: [unary_count + binary_count * 6 + 8 + 6]RegistryEntry = undefined;
    var index: usize = 0;
    entries[index] = .{ .context = .each, .pattern = &operation_pattern, .operation = .length };
    entries[index + 1] = .{ .context = .lex_cmp, .pattern = &operation_pattern, .operation = .cmp };
    entries[index + 2] = .{ .context = .each, .pattern = &operation_pattern, .operation = .{ .conversion = .integer } };
    entries[index + 3] = .{ .context = .each, .pattern = &operation_pattern, .operation = .{ .conversion = .float } };
    index += 4;
    for (std.meta.tags(numeric.UnaryOp)) |operation| {
        entries[index] = .{
            .context = .each,
            .pattern = &operation_pattern,
            .operation = .{ .unary = operation },
        };
        index += 1;
    }
    for (std.meta.tags(numeric.BinaryOp)) |operation| {
        entries[index] = .{
            .context = .each,
            .pattern = &constant_operation_pattern,
            .operation = .{ .binary = operation },
        };
        entries[index + 1] = .{
            .context = .each,
            .pattern = &constant_swap_operation_pattern,
            .operation = .{ .binary = operation },
            .constant_left = true,
        };
        entries[index + 2] = .{
            .context = .zip_with,
            .pattern = &operation_pattern,
            .operation = .{ .binary = operation },
        };
        index += 3;
    }
    for ([_]struct { pattern: []const PatternAtom, constant_left: bool }{
        .{ .pattern = &constant_operation_pattern, .constant_left = false },
        .{ .pattern = &constant_swap_operation_pattern, .constant_left = true },
    }) |match_each| {
        // `(constant match?) stencil` returns the mask of windows that match
        // the constant, computed without building the windows.
        for ([_]Context{ .each, .stencil }) |context| {
            entries[index] = .{
                .context = context,
                .pattern = match_each.pattern,
                .operation = .match,
                .constant_left = match_each.constant_left,
            };
            index += 1;
        }
    }
    for (std.meta.tags(numeric.BinaryOp)) |operation| {
        entries[index] = .{
            .context = .fold,
            .pattern = &operation_pattern,
            .operation = .{ .binary = operation },
        };
        entries[index + 1] = .{
            .context = .scan,
            .pattern = &operation_pattern,
            .operation = .{ .binary = operation },
        };
        entries[index + 2] = .{
            .context = .fold1,
            .pattern = &operation_pattern,
            .operation = .{ .binary = operation },
        };
        index += 3;
    }
    for ([_]struct { operation: PhraseOp, total: []const u8 }{
        .{ .operation = .reshape_sum, .total = "sum" },
        .{ .operation = .reshape_product, .total = "product" },
    }) |phrase| {
        entries[index] = .{
            .context = .phrase,
            .pattern = &.{},
            .operation = .{ .phrase = phrase.operation },
            .source_word = "reshape",
            .following = &.{.{ .spelling = phrase.total }},
        };
        index += 1;
    }
    entries[index] = .{
        .context = .phrase,
        .pattern = &.{},
        .operation = .{ .phrase = .where_at },
        .source_word = "where",
        .following = &.{.{ .spelling = "at" }},
    };
    index += 1;
    for ([_]struct { operation: PhraseOp, consumer: []const u8 }{
        .{ .operation = .cons_call, .consumer = "apply" },
        .{ .operation = .cons_dip, .consumer = "dip" },
    }) |phrase| {
        entries[index] = .{
            .context = .phrase,
            .pattern = &.{},
            .operation = .{ .phrase = phrase.operation },
            .source_word = phrase.operation.spelling(),
            .following = &.{.{ .spelling = phrase.consumer }},
        };
        index += 1;
    }
    entries[index] = .{
        .context = .phrase,
        .pattern = &.{},
        .operation = .{ .phrase = .grade_at },
        .source_word = "grade",
        .following = &.{.{ .spelling = "at" }},
    };
    index += 1;
    std.debug.assert(index == entries.len);
    break :blk entries;
};

const max_pattern_len = blk: {
    var longest: usize = 0;
    for (registry) |entry| longest = @max(longest, entry.pattern.len);
    break :blk longest;
};

/// Registry indices grouped by context and pattern length, in registry order,
/// so a submitted phrase is compared only with the entries it could match.
const entries_by_shape = blk: {
    @setEvalBranchQuota(100_000);
    var table: [@typeInfo(Context).@"enum".field_names.len][max_pattern_len + 1][]const u16 = undefined;
    for (std.meta.tags(Context)) |context| {
        for (0..max_pattern_len + 1) |length| {
            var found: [registry.len]u16 = undefined;
            var count: usize = 0;
            for (registry, 0..) |entry, index| {
                if (entry.context != context or entry.pattern.len != length) continue;
                found[count] = index;
                count += 1;
            }
            const shaped = found[0..count].*;
            table[@backingInt(context)][length] = &shaped;
        }
    }
    break :blk table;
};

fn entriesShaped(context: Context, length: usize) []const u16 {
    if (length > max_pattern_len) return &.{};
    return entries_by_shape[@backingInt(context)][length];
}

/// Whether `word`, where the phrase runs, resolves to the expected core
/// binding: a builtin, and the given primitive when one is given.
fn wordMatches(fiber: *Fiber, word: value.Symbol, primitive: ?env.PrimitiveImpl) error{OutOfMemory}!bool {
    if (!plainWord(word.link)) return false;
    return try fiber.trustedBuiltin(word, primitive) != null;
}

/// Returns the trace word of a following word, which the phrase consumes
/// instead of dispatching, or null when the word is not the expected core
/// builtin. A fault inside the phrase reports this trace word.
fn followingWord(fiber: *Fiber, word: value.Symbol) error{OutOfMemory}!?intern.TraceWord {
    if (!plainWord(word.link)) return null;
    return fiber.trustedBuiltin(word, null);
}

/// Matches a submitted quotation against one entry's pattern, and checks
/// each pattern word's binding where the quotation runs.
fn matchPhrase(fiber: *Fiber, phrase: Value, index: u16) error{OutOfMemory}!?Capture {
    const entry = registry[index];
    if (phrase != .list or phrase.list.length() != entry.pattern.len) return null;
    const names = &fiber.environment.idiomNames().entries[index];
    var capture: Capture = .{};
    for (entry.pattern, 0..) |atom, atom_index| {
        const actual = list.atUnchecked(phrase, atom_index);
        switch (atom) {
            .constant => {
                if (capture.constant != null or actual == .symbol) return null;
                capture.constant = actual;
            },
            .operation => {
                // A quoted occurrence pushes its symbol, so it is never the operation.
                if (actual != .symbol or env.isQuoted(actual.symbol.link) or
                    actual.symbol.name != names.operation) return null;
                if (!try wordMatches(fiber, actual.symbol, operationPrimitive(entry.operation))) return null;
                capture.active_word = actual.symbol.name;
                capture.active_index = @intCast(atom_index);
            },
            .word => {
                if (actual != .symbol or env.isQuoted(actual.symbol.link) or
                    actual.symbol.name != names.pattern[atom_index]) return null;
                if (!try wordMatches(fiber, actual.symbol, null)) return null;
            },
        }
    }
    return capture;
}

pub fn tryApply(
    fiber: *Fiber,
    request: machine.IdiomRequest,
    fallback: machine.IdiomFallback,
) MachineError!void {
    if (fiber.inherited.idiom_mode == .generic_only) return fallback(fiber);
    const candidate = requestCandidate(fiber, request) orelse return fallback(fiber);
    const entries = entriesShaped(candidate.context, candidate.phrase.list.length());
    // A quotation of any length may be a scalar program.
    if (entries.len == 0 and candidate.context == .lex_cmp)
        return fallback(fiber);
    // Within one publication the phrase's words still refer to the same
    // definitions, so a phrase that a finite iteration submitted before
    // matches the same way again.
    const planned = try fiber.planEntry();
    if (planned) |entry| if (entry.*) |matched| if (matched.request == request and matched.phrase == candidate.phrase.list and
        matched.publication == fiber.currentPublication())
        return applyMatched(fiber, candidate.phrase, matched.entry, .{
            .constant = matched.constant,
            .active_word = matched.active_word,
            .active_index = matched.active_index,
        }, fallback);
    return matchCandidate(fiber, candidate, entries, fallback, request, planned);
}

/// A quotation submitted to a combinator for recognition.
const Candidate = struct {
    context: Context,
    phrase: Value,
};

const Capture = struct {
    constant: ?Value = null,
    active_word: ?u32 = null,
    active_index: ?u32 = null,
};

fn requestCandidate(fiber: *Fiber, request: machine.IdiomRequest) ?Candidate {
    const context: Context, const depth: usize = switch (request) {
        .each => .{ .each, 2 },
        .fold1 => .{ .fold1, 2 },
        .lex_cmp => .{ .lex_cmp, 3 },
        .stencil => .{ .stencil, 3 },
        .zip_with => .{ .zip_with, 3 },
        .fold => .{ .fold, 3 },
        .scan => .{ .scan, 3 },
    };
    if (fiber.available() < depth) return null;
    const phrase = fiber.stack.items[fiber.stack.items.len - 1];
    if (phrase != .list) return null;
    return .{ .context = context, .phrase = phrase };
}

/// Returns the first registry entry headed by the kernel word `spelling`, or
/// null when the word heads no entry. A head's entries are consecutive, and
/// the `comptime` block below checks that.
pub fn firstPhraseEntry(comptime spelling: []const u8) ?u16 {
    @setEvalBranchQuota(100_000);
    for (registry, 0..) |entry, index| {
        if (entry.following.len != 0 and std.mem.eql(u8, entry.source_word.?, spelling)) return index;
    }
    return null;
}

comptime {
    for (registry, 0..) |entry, index| {
        if (entry.following.len == 0) continue;
        if (entry.context != .phrase) @compileError("a phrase entry must have the phrase context");
        if (!std.mem.eql(u8, entry.source_word.?, entry.operation.spelling()))
            @compileError("a phrase entry's head is its operation's word: " ++ entry.source_word.?);
        const first = firstPhraseEntry(entry.source_word.?).?;
        for (registry[first..index]) |between| {
            if (between.following.len == 0 or !std.mem.eql(u8, between.source_word.?, entry.source_word.?))
                @compileError("phrase entries of one head must be consecutive: " ++ entry.source_word.?);
        }
    }
}

comptime {
    @setEvalBranchQuota(1_000_000);
    for (registry) |entry| switch (entry.context) {
        .fold, .scan, .fold1 => if (entry.operation == .binary and !numeric.reducesIntLanesTyped(entry.operation.binary))
            @compileError("a recognized reduction has no typed plan over int lanes: " ++ entry.operation.binary.spelling()),
        else => {},
    };
}

const max_following = blk: {
    var longest: usize = 0;
    for (registry) |entry| longest = @max(longest, entry.following.len);
    break :blk longest;
};

/// Applies a phrase headed by a kernel word when the words after it continue
/// one of its phrases. A kernel word's primitive calls this function (see
/// `kernel_support.headed`). Only the word being dispatched can head a
/// phrase, so this function returns false for a primitive reached any other
/// way, and for a fiber that runs generic code only.
pub fn applyHeaded(fiber: *Fiber, first: u16) MachineError!bool {
    if (fiber.inherited.idiom_mode == .generic_only) return false;
    if (fiber.active_word.atom() != fiber.environment.idiomNames().entries[first].operation) return false;
    return applyPhrase(fiber, first);
}

/// Applies a builtin head continued by the words after it. The function
/// tries each entry that the head heads, in registry order. The first entry
/// whose following words resolve here to the expected core builtins, and
/// whose operands qualify, applies and consumes those words. The fused pass
/// reports a fault as the last following word would report it, because that
/// word is the only word that can fault, and a builtin has no site inside a
/// body.
fn applyPhrase(fiber: *Fiber, first: u16) MachineError!bool {
    const names = &fiber.environment.idiomNames().entries;
    var index = first;
    while (index < registry.len) : (index += 1) {
        const entry = registry[index];
        if (entry.following.len == 0 or names[index].operation != names[first].operation) break;
        const count: u32 = @intCast(entry.following.len);
        const forms = fiber.followingForms(count) orelse return false;
        var last: ?intern.TraceWord = null;
        const matched = for (0..entry.following.len) |offset| {
            const form = forms.at(@intCast(offset));
            if (form != .symbol or env.isQuoted(form.symbol.link) or form.symbol.name != names[index].following[offset]) break false;
            last = try followingWord(fiber, form.symbol) orelse break false;
        } else true;
        if (!matched) continue;
        switch (entry.operation.phrase) {
            .where_at => {
                if (!compressShape(fiber)) continue;
                commitPhrase(fiber, count, last.?);
                var mask = try fiber.popValue();
                defer mask.deinit();
                var source = try fiber.popValue();
                defer source.deinit();
                try sequence.compress(fiber, &source, &mask);
            },
            .reshape_sum, .reshape_product => |operation| {
                const shape = columnFoldShape(fiber, operation) orelse continue;
                commitPhrase(fiber, count, last.?);
                var shape_owner = try fiber.popValue();
                defer shape_owner.deinit();
                var input = try fiber.popValue();
                defer input.deinit();
                try numeric.foldColumns(fiber, columnOperation(operation), &input, shape.rows, shape.columns);
            },
            .cons_call => {
                if (!consShape(fiber, 2)) continue;
                commitPhrase(fiber, count, last.?);
                var quotation = try fiber.popValue();
                try fiber.callOwned(quotation.take().list);
            },
            .cons_dip => {
                if (!consShape(fiber, 3)) continue;
                commitPhrase(fiber, count, last.?);
                try combinators.dipBelowHead(fiber);
            },
            .grade_at => {
                if (!sameListShape(fiber)) continue;
                // `grade` is the only word of the phrase that can fault, so
                // the fused pass reports a fault as `grade`, not as `at`.
                commitPhrase(fiber, count, fiber.active_word);
                var duplicate = try fiber.popValue();
                duplicate.deinit();
                try order.sortValues(fiber);
            },
        }
        return true;
    }
    return false;
}

/// Whether `x quotation cons`, followed by a word that runs the result, can
/// skip building the result. That requires `depth` operands with a list on
/// top. The built quotation would push the head as data, so the head may
/// stay where it is. A symbol head is unquoted in place, as the built
/// quotation's push would leave it. Any other stack shape runs the words as
/// written, which reports `cons`'s own type error.
fn consShape(fiber: *Fiber, depth: usize) bool {
    if (fiber.available() < depth) return false;
    const stack = fiber.stack.items;
    if (stack[stack.len - 1] != .list) return false;
    const head = &stack[stack.len - 2];
    if (head.* == .symbol) head.symbol.link = env.unquoted(head.symbol.link);
    return true;
}

/// Whether `list grade at` gathers the list through its own grade. That
/// requires the two operands to be one list, as `dup` leaves them. Anything
/// else, including an equal list that is a different value, runs the words
/// as written.
fn sameListShape(fiber: *Fiber) bool {
    if (fiber.available() < 2) return false;
    const stack = fiber.stack.items;
    const top = stack[stack.len - 1];
    const below = stack[stack.len - 2];
    return top == .list and below == .list and top.list == below.list;
}

/// Counts a recognition in the instrumented build, and does nothing
/// otherwise.
inline fn countHit(fiber: *Fiber, comptime kind: enum { application, phrase }) void {
    if (comptime machine.root_execution_metrics_enabled) {
        fiber.root_execution_metrics.idiom_hits += 1;
        if (kind == .phrase) fiber.root_execution_metrics.phrase_hits += 1;
    }
}

/// Consumes a matched phrase's following words, and makes the last of them
/// the active word.
fn commitPhrase(fiber: *Fiber, count: u32, last: intern.TraceWord) void {
    countHit(fiber, .phrase);
    fiber.skipFollowingForms(count);
    fiber.commitPhraseTrace();
    fiber.active_word = last;
}

fn columnOperation(operation: PhraseOp) numeric.BinaryOp {
    return switch (operation) {
        .reshape_sum => .add,
        .reshape_product => .mul,
        else => unreachable,
    };
}

/// Whether `list mask where at` can run as one pass over the list (see
/// `kernel_sequence.compress`). Anything else runs the words as written.
fn compressShape(fiber: *Fiber) bool {
    if (fiber.available() < 2) return false;
    const stack = fiber.stack.items;
    return sequence.compressCandidate(stack[stack.len - 2], stack[stack.len - 1]);
}

/// Returns the rows and columns of `list [rows columns] reshape` when its
/// fold over rows can run on the list itself. That requires a two-axis shape
/// of positive ints whose product is the list's length, and a numeric leaf
/// that the operation keeps typed. Otherwise returns null, and the words run
/// as written.
fn columnFoldShape(fiber: *Fiber, operation: PhraseOp) ?struct { rows: usize, columns: usize } {
    if (fiber.available() < 2) return null;
    const stack = fiber.stack.items;
    const shape = stack[stack.len - 1];
    const input = stack[stack.len - 2];
    if (shape != .list or shape.list.length() != 2 or input != .list) return null;
    const rows_value = list.atUnchecked(shape, 0);
    const columns_value = list.atUnchecked(shape, 1);
    if (rows_value != .int or columns_value != .int or rows_value.int < 1 or columns_value.int < 1) return null;
    const rows = std.math.cast(usize, rows_value.int) orelse return null;
    const columns = std.math.cast(usize, columns_value.int) orelse return null;
    const volume = std.math.mul(usize, rows, columns) catch return null;
    if (volume != input.list.length()) return null;
    if (!numeric.columnFoldCandidate(columnOperation(operation), input)) return null;
    return .{ .rows = rows, .columns = columns };
}

/// What a recognized application runs: a registry entry, or a quotation
/// compiled to a scalar program.
const Recognized = union(enum) {
    entry: RegistryEntry,
    program: *const CandidateProgram,
};

/// Starts every recognized application. The function counts the hit, and it
/// reports a fault or a continuing work driver at the phrase's active word.
inline fn applyRecognized(fiber: *Fiber, phrase: Value, recognized: Recognized, capture: Capture) MachineError!void {
    countHit(fiber, .application);
    const attribution: Attribution = .{
        .site = if (capture.active_index) |index| .{ .code = phrase.list, .index = index } else null,
    };
    return attribution.started(fiber, switch (recognized) {
        .entry => |entry| applyEntry(fiber, entry, capture),
        .program => |program| startProgram(fiber, program),
    });
}

/// Where a recognized application's fault, or the work driver that it
/// leaves, is reported: the source position that it ran in place of.
const Attribution = struct {
    site: ?struct { code: *value.ListHandle, index: u32 } = null,

    fn started(self: Attribution, fiber: *Fiber, result: MachineError!void) MachineError!void {
        result catch |err| {
            if (err == error.Ecl) if (self.site) |site| fiber.setFailureSite(site.code, site.index);
            return err;
        };
        if (self.site) |site| fiber.setWorkDriverSite(site.code, site.index);
    }
};

/// Matches a submitted phrase against the registry entries of its context
/// and length, records the match in the running finite iteration's plan, and
/// then applies the matched entry or falls back. The work is bounded by the
/// registry's shape, and each pattern word costs one cell read, so the whole
/// match runs where the combinator applies.
fn matchCandidate(
    fiber: *Fiber,
    candidate: Candidate,
    entries: []const u16,
    fallback: machine.IdiomFallback,
    request: machine.IdiomRequest,
    planned: ?*machine.PlanEntry,
) MachineError!void {
    var capture: Capture = .{};
    const publication = fiber.currentPublication();
    const matched: ?u16 = for (entries) |index| {
        if (try matchPhrase(fiber, candidate.phrase, index)) |found| {
            capture = found;
            break index;
        }
    } else null;
    if (matched == null) if (try recognizeProgram(fiber, candidate)) |program| {
        return applyRecognized(fiber, candidate.phrase, .{ .program = &program }, .{});
    };
    // The plan keeps the first phrase that a position submits in a
    // publication. Results for words read under different publications
    // cannot be combined.
    const kept = if (planned) |entry| if (entry.*) |held| held.publication == publication else false else true;
    if (!kept and fiber.currentPublication() == publication) {
        const entry = planned.?;
        if (entry.*) |outdated| fiber.releases.releaseHeader(outdated.phrase);
        heap.retainValue(candidate.phrase);
        entry.* = .{
            .publication = publication,
            .request = request,
            .phrase = candidate.phrase.list,
            .entry = matched,
            .constant = capture.constant,
            .active_word = capture.active_word,
            .active_index = capture.active_index,
        };
    }
    return applyMatched(fiber, candidate.phrase, matched, capture, fallback);
}

/// The numeric operations that a scalar program may contain, by spelling,
/// each with the binding that its registry entries expect.
const program_operations = blk: {
    var found: [unary_count + binary_count]struct { spelling: []const u8, operation: Operation } = undefined;
    var index: usize = 0;
    for (std.meta.tags(numeric.UnaryOp)) |operation| {
        found[index] = .{ .spelling = operation.spelling(), .operation = .{ .unary = operation } };
        index += 1;
    }
    for (std.meta.tags(numeric.BinaryOp)) |operation| {
        found[index] = .{ .spelling = operation.spelling(), .operation = .{ .binary = operation } };
        index += 1;
    }
    break :blk found;
};

/// Every word that recognition compares, by interned name: the operations
/// that a scalar program may contain, and each registry entry's operation,
/// pattern, and following words. Recognition checks whether a form is one of
/// these words by comparing name ids, never spellings. The table is created
/// once per `Env`, and the names themselves are stored in the process's
/// intern table.
pub const Names = struct {
    const bucket_count = std.math.ceilPowerOfTwoAssert(usize, program_operations.len * 2);
    const Bucket = struct { name: u32, operation: Operation };
    const Entry = struct {
        /// The entry's operation word, which heads a phrase entry.
        operation: u32,
        /// The name at each `.word` atom of the pattern.
        pattern: [max_pattern_len]u32,
        following: [max_following]u32,
    };

    program: [bucket_count]?Bucket,
    entries: [registry.len]Entry,

    pub fn create() error{OutOfMemory}!Names {
        // SAFETY: every entry is written below, and a pattern or following
        // position past its entry's own length is never read.
        var names: Names = .{ .program = @splat(null), .entries = undefined };
        for (program_operations) |candidate|
            names.insert(try intern.intern(candidate.spelling), candidate.operation);
        for (registry, &names.entries) |entry, *minted| {
            minted.* = .{ .operation = try intern.intern(entry.operation.spelling()), .pattern = @splat(0), .following = @splat(0) };
            for (entry.pattern, 0..) |atom, index| switch (atom) {
                .word => |expected| minted.pattern[index] = try intern.intern(expected.spelling),
                .constant, .operation => {},
            };
            for (entry.following, 0..) |expected, index| minted.following[index] = try intern.intern(expected.spelling);
        }
        return names;
    }

    fn home(name: u32) usize {
        return @as(usize, name *% 0x9E3779B1) & (bucket_count - 1);
    }

    fn insert(self: *Names, name: u32, operation: Operation) void {
        var index = home(name);
        while (self.program[index]) |taken| : (index = (index + 1) & (bucket_count - 1))
            std.debug.assert(taken.name != name);
        self.program[index] = .{ .name = name, .operation = operation };
    }

    fn programOperation(self: *const Names, name: u32) ?Operation {
        var index = home(name);
        while (self.program[index]) |taken| : (index = (index + 1) & (bucket_count - 1))
            if (taken.name == name) return taken.operation;
        return null;
    }
};

/// Compiles the quotation `code`, applied to `inputs` values, into a scalar
/// program, or returns null when the quotation is not one. Every form must be
/// a numeric or char constant, a word that only moves values, a numeric
/// operation, a lowered locals operation, a quotation literal, or a
/// combinator applied to quotation literals. The forms must also leave
/// exactly one value from their inputs. The walk reads a quotation that a
/// combinator applies at the combinator's position, so the program holds the
/// quotation's operations and no application. Operations keep the order in
/// which they would run, including an operation whose result is later
/// popped. Therefore a fault happens where the code's own fault would happen,
/// and it reports the quotation that the operation was written in.
fn compileProgram(fiber: *Fiber, code: Value, inputs: u8) error{OutOfMemory}!?numeric.ScalarProgram {
    var compiler: ProgramCompiler = .{ .program = .{ .inputs = inputs, .registers = inputs }, .names = fiber.environment.idiomNames() };
    var visited: usize = 0;
    var walker: lower.Walker(ProgramCompiler) = .{ .fiber = fiber, .mode = &compiler, .visited = &visited };
    for (walker.open(inputs), 0..) |*item, input| item.* = .{ .payload = @intCast(input) };
    const publication = fiber.currentPublication();
    walker.run(code.list, 0) catch |err| switch (err) {
        error.Unread, error.Exhausted => return null,
        error.OutOfMemory => |oom| return oom,
    };
    // Results for words read under different publications cannot be
    // combined.
    if (fiber.currentPublication() != publication) return null;
    // A quotation that computes nothing does not run faster when compiled.
    if (walker.height != 1 or compiler.program.len == 0) return null;
    compiler.program.result = walker.stack[0].payload orelse return null;
    return compiler.program;
}

/// The walk reader that compiles a scalar program. The reader records each
/// value as the register that holds it. A quotation literal has no register,
/// and neither does any value that a source word leaves. Therefore only the
/// values that constants and operations create can reach an operation or be
/// the result.
const ProgramCompiler = struct {
    const Program = numeric.ScalarProgram;
    pub const Payload = Program.Register;
    pub const policy: lower.Policy = .{
        .capacity = Program.max_registers,
        .max_operand_forms = std.math.maxInt(usize),
        .max_visited = 256,
        .max_depth = 8,
        .branches = false,
    };
    const Item = lower.StackValue(Payload);

    program: Program,
    names: *const Names,

    fn register(self: *ProgramCompiler) ?Program.Register {
        if (self.program.registers == Program.max_registers) return null;
        defer self.program.registers += 1;
        return self.program.registers;
    }

    pub fn constant(self: *ProgramCompiler, form: Value) ?Payload {
        switch (form) {
            .int, .float, .char => {},
            else => return null,
        }
        const held = self.register() orelse return null;
        self.program.constants[self.program.constant_count] = .{ .register = held, .value = form };
        self.program.constant_count += 1;
        return held;
    }

    pub fn builtin(
        self: *ProgramCompiler,
        primitive: env.PrimitiveImpl,
        word: value.Symbol,
        at: lower.At,
        inputs: []const Item,
        outputs: []Item,
    ) bool {
        const operation = self.names.programOperation(word.name) orelse return false;
        if (operationPrimitive(operation) != primitive) return false;
        const operands: usize = switch (operation) {
            .unary => 1,
            .binary => 2,
            else => unreachable,
        };
        if (inputs.len != operands or outputs.len != 1 or self.program.len == Program.max_instructions) return false;
        const left = inputs[0].payload orelse return false;
        const right = if (operands == 2) inputs[1].payload orelse return false else 0;
        const destination = self.register() orelse return false;
        self.program.instructions[self.program.len] = .{
            .operation = switch (operation) {
                .unary => |selected| .{ .unary = selected },
                .binary => |selected| .{ .binary = selected },
                else => unreachable,
            },
            .left = left,
            .right = right,
            .destination = destination,
            .word = word.name,
            .code = at.code,
            .index = at.index,
        };
        self.program.len += 1;
        outputs[0] = .{ .payload = destination };
        return true;
    }

    /// Rejects every source word, because a program holds no call. A word's
    /// body would not be kept alive by the quotation that a fault would
    /// report.
    pub fn source(
        _: *ProgramCompiler,
        _: *Fiber,
        _: *usize,
        _: machine.SummaryTarget.Source,
    ) lower.Stop!lower.Counts {
        return error.Unread;
    }
};

const CandidateProgram = struct {
    context: Context,
    compiled: numeric.ScalarProgram,
};

/// Tries to compile an unmatched `each`, `zip-with`, `fold`, `fold1`, or
/// `scan` quotation into a scalar program over the operands that it will
/// receive. The program is compiled again on every call rather than stored
/// in the plan, because the plan holds a registry entry, and a program is
/// not a registry entry.
fn recognizeProgram(fiber: *Fiber, candidate: Candidate) error{OutOfMemory}!?CandidateProgram {
    const stack = fiber.stack.items;
    const inputs: u8 = switch (candidate.context) {
        .each => 1,
        .zip_with, .fold, .fold1, .scan => 2,
        else => return null,
    };
    const compiled = try compileProgram(fiber, candidate.phrase, inputs) orelse return null;
    const admitted = switch (candidate.context) {
        .each, .zip_with => numeric.programCandidate(stack[stack.len - 1 - inputs .. stack.len - 1]),
        // The accumulator is input 0 and the element input 1.
        .fold, .scan => numeric.programReduceCandidate(stack[stack.len - 2], stack[stack.len - 3]),
        .fold1 => numeric.programReduceCandidate(stack[stack.len - 2], null),
        else => unreachable,
    };
    if (!admitted) return null;
    return .{ .context = candidate.context, .compiled = compiled };
}

fn startProgram(fiber: *Fiber, program: *const CandidateProgram) MachineError!void {
    var quotation = try fiber.popValue();
    defer quotation.deinit();
    switch (program.context) {
        .each => {
            var input = try fiber.popValue();
            defer input.deinit();
            return numeric.startProgramEach(fiber, &input, &quotation, program.compiled);
        },
        .zip_with => {
            var right = try fiber.popValue();
            defer right.deinit();
            var left = try fiber.popValue();
            defer left.deinit();
            return numeric.startProgramZip(fiber, &left, &right, &quotation, program.compiled);
        },
        .fold, .fold1, .scan => {
            var input = try fiber.popValue();
            defer input.deinit();
            var initial: ?heap.OwnedValue = if (program.context == .fold1) null else try fiber.popValue();
            defer if (initial) |*owned| owned.deinit();
            const seed: ?Value = if (initial) |*owned| owned.borrow() else null;
            return numeric.startProgramReduce(fiber, &input, &quotation, program.compiled, seed, program.context == .scan);
        },
        else => unreachable,
    }
}

/// Applies a matched entry when this application's operands qualify for it,
/// and falls back otherwise.
fn applyMatched(fiber: *Fiber, phrase: Value, matched: ?u16, capture: Capture, fallback: machine.IdiomFallback) MachineError!void {
    const index = matched orelse return fallback(fiber);
    const selected = registry[index];
    if (!canApplyEntry(fiber, selected, capture)) return fallback(fiber);
    return applyRecognized(fiber, phrase, .{ .entry = selected }, capture);
}

fn canApplyEntry(fiber: *Fiber, entry: RegistryEntry, capture: Capture) bool {
    const stack = fiber.stack.items;
    return switch (entry.operation) {
        .unary => entry.context == .each and stack[stack.len - 2] == .list,
        .binary => switch (entry.context) {
            .each => stack[stack.len - 2] == .list,
            .zip_with => blk: {
                const right = stack[stack.len - 2];
                const left = stack[stack.len - 3];
                if (left != .list and right != .list) break :blk false;
                break :blk left != .list or right != .list or left.list.length() == right.list.length();
            },
            .fold, .scan => stack[stack.len - 2] == .list,
            .fold1 => stack[stack.len - 2] == .list and stack[stack.len - 2].list.length() != 0,
            .phrase, .lex_cmp, .stencil => false,
        },
        .match => switch (entry.context) {
            .each => stack[stack.len - 2] == .list,
            .stencil => sequence.windowsMatchWidth(stack[stack.len - 3], stack[stack.len - 2], capture.constant.?) != null,
            else => false,
        },
        .length, .conversion => entry.context == .each and stack[stack.len - 2] == .list,
        .cmp => order.lexCompareCandidate(stack[stack.len - 3], stack[stack.len - 2]),
        .phrase => unreachable, // See `applyPhrase`.
    };
}

fn applyEntry(fiber: *Fiber, entry: RegistryEntry, capture: Capture) MachineError!void {
    if (capture.active_word) |word| fiber.active_word = .plain(word);
    try switch (entry.operation) {
        .unary => |operation| applyUnaryEach(fiber, operation),
        .binary => |operation| switch (entry.context) {
            .each => applyConstantEach(
                fiber,
                operation,
                capture.constant.?,
                entry.constant_left,
            ),
            .zip_with => applyZipWith(fiber, operation),
            .fold, .fold1, .scan => applyReduction(fiber, operation, entry.context),
            .phrase, .lex_cmp, .stencil => unreachable,
        },
        .match => switch (entry.context) {
            .each => applyMatchEach(fiber, capture.constant.?),
            .stencil => applyMatchStencil(fiber, capture.constant.?),
            else => unreachable,
        },
        .length => applyLengthEach(fiber),
        .conversion => |target| if (fiber.stack.items[fiber.stack.items.len - 2].list.length() == 0)
            finishCollected(fiber, &.{}, 2)
        else
            prims.startConversionEach(fiber, target),
        .cmp => applyLexCompare(fiber),
        .phrase => unreachable, // See `applyPhrase`.
    };
}

/// Applies `(cmp) lex-cmp-with`. The comparator is consumed together with
/// the lists.
fn applyLexCompare(fiber: *Fiber) MachineError!void {
    popRelease(fiber, 1);
    return order.lexCompare(fiber);
}

fn applyUnaryEach(fiber: *Fiber, operation: numeric.UnaryOp) MachineError!void {
    const stack = fiber.stack.items;
    const input = stack[stack.len - 2];
    std.debug.assert(input == .list);
    // Over a numeric leaf, applying the operation to each element and pervading
    // over the leaf are the same computation. Therefore the recognizer enters
    // the typed loop rather than driving one cursor and one scheduler turn per
    // element.
    if (numeric.typedUnaryCandidate(input)) {
        var quotation = try fiber.popValue();
        defer quotation.deinit();
        var operand = try fiber.popValue();
        defer operand.deinit();
        return numeric.idiomUnaryStart(operation)(fiber, &operand);
    }
    const count: usize = @intCast(input.list.length());
    try PervadeEachDriver.install(fiber, .{ .unary = operation }, input, null, count, 2);
}

fn applyConstantEach(
    fiber: *Fiber,
    operation: numeric.BinaryOp,
    constant: Value,
    constant_left: bool,
) MachineError!void {
    const stack = fiber.stack.items;
    const input = stack[stack.len - 2];
    std.debug.assert(input == .list);
    if (numeric.typedConstantCandidate(operation, input, constant, constant_left)) {
        var quotation = try fiber.popValue();
        defer quotation.deinit();
        var operand = try fiber.popValue();
        defer operand.deinit();
        // The captured constant is an atom, so it needs no reference of its own.
        // The typed loop reads it with stride zero.
        var scalar = heap.OwnedValue.init(fiber.releases, constant);
        heap.retainValue(constant);
        defer scalar.deinit();
        return if (constant_left)
            numeric.idiomBinaryStart(operation)(fiber, &scalar, &operand)
        else
            numeric.idiomBinaryStart(operation)(fiber, &operand, &scalar);
    }
    const count: usize = @intCast(input.list.length());
    try PervadeEachDriver.install(
        fiber,
        .{ .constant = .{ .operation = operation, .value = constant, .left = constant_left } },
        input,
        null,
        count,
        2,
    );
}

fn applyZipWith(fiber: *Fiber, operation: numeric.BinaryOp) MachineError!void {
    const stack = fiber.stack.items;
    const right = stack[stack.len - 2];
    const left = stack[stack.len - 3];
    const left_list = left == .list;
    const right_list = right == .list;
    std.debug.assert(left_list or right_list);
    std.debug.assert(!left_list or !right_list or left.list.length() == right.list.length());
    if (numeric.typedBinaryCandidate(operation, left, right)) {
        var quotation = try fiber.popValue();
        defer quotation.deinit();
        var right_operand = try fiber.popValue();
        defer right_operand.deinit();
        var left_operand = try fiber.popValue();
        defer left_operand.deinit();
        return numeric.idiomBinaryStart(operation)(fiber, &left_operand, &right_operand);
    }
    const count: usize = if (left_list) @intCast(left.list.length()) else @intCast(right.list.length());
    try PervadeEachDriver.install(
        fiber,
        .{ .zip_with = .{ .operation = operation, .left_list = left_list, .right_list = right_list } },
        left,
        right,
        count,
        3,
    );
}

const PervadeEachDriver = struct {
    const Mode = union(enum) {
        unary: numeric.UnaryOp,
        constant: struct { operation: numeric.BinaryOp, value: Value, left: bool },
        zip_with: struct { operation: numeric.BinaryOp, left_list: bool, right_list: bool },
    };

    mode: Mode,
    left: Value,
    right: ?Value,
    results: heap.Owned(heap.OwnedValueBuffer),
    consumed: usize,
    index: usize = 0,
    cursor: ?heap.Owned(numeric.PervadeCursor) = null,
    materializer: ?heap.Owned(list.ValueMaterializer) = null,

    fn install(
        fiber: *Fiber,
        mode: Mode,
        left: Value,
        right: ?Value,
        count: usize,
        consumed: usize,
    ) error{OutOfMemory}!void {
        const results = try heap.OwnedValueBuffer.init(fiber.releases, count);
        try fiber.startDriver(PervadeEachDriver{
            .mode = mode,
            .left = left,
            .right = right,
            .results = .init(results),
            .consumed = consumed,
        });
    }

    /// Runs the elements one after another within a step until the work budget
    /// is spent. One cursor is reset in place for each element.
    pub fn advance(fiber: *Fiber, self: *PervadeEachDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        const count = self.results.borrow().capacity();
        while (self.index != count) {
            if (self.cursor == null) {
                self.cursor = .init(numeric.PervadeCursor.initIdle(fiber.releases, fiber.allocator));
                self.arm(self.cursor.?.borrowMut());
            }
            switch (try self.cursor.?.borrowMut().advance(fiber, work)) {
                .pending => return .stepped,
                .complete => |result| {
                    self.results.borrowMut().appendOwned(result);
                    self.index += 1;
                    if (self.index != count) self.arm(self.cursor.?.borrowMut());
                },
            }
        }
        if (self.cursor) |*cursor| {
            cursor.deinit(fiber.releases, fiber.allocator);
            self.cursor = null;
        }
        if (self.materializer == null)
            self.materializer = .init(.init(fiber.allocator, self.results.borrow().values()));
        if (work.exhausted()) return .stepped;
        return switch (try self.materializer.?.borrowMut().advance(work)) {
            .pending => .stepped,
            .complete => |result| completed: {
                popRelease(fiber, self.consumed);
                break :completed .{ .output = result };
            },
        };
    }

    /// Resets `cursor` to apply the operation to the element at `index`.
    fn arm(self: *const PervadeEachDriver, cursor: *numeric.PervadeCursor) void {
        switch (self.mode) {
            .unary => |operation| cursor.rearmUnary(operation, list.atUnchecked(self.left, self.index)),
            .constant => |constant| {
                const item = list.atUnchecked(self.left, self.index);
                cursor.rearmBinary(
                    constant.operation,
                    if (constant.left) constant.value else item,
                    if (constant.left) item else constant.value,
                );
            },
            .zip_with => |zip_with| cursor.rearmBinary(
                zip_with.operation,
                if (zip_with.left_list) list.atUnchecked(self.left, self.index) else self.left,
                if (zip_with.right_list) list.atUnchecked(self.right.?, self.index) else self.right.?,
            ),
        }
    }

    pub const ownership: heap.DriverOwnership = .fields;
};

fn applyLengthEach(fiber: *Fiber) MachineError!void {
    const stack = fiber.stack.items;
    const input = stack[stack.len - 2];
    const count: usize = @intCast(input.list.length());
    if (count == 0) return finishCollected(fiber, &.{}, 2);
    const writer = try heap.LeafWriter(.leaf_i64).init(fiber.allocator, count);
    try fiber.startDriver(LengthEachDriver{ .input = input, .writer = .init(writer) });
}

const LengthEachDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    // The caller's stack owns the input and the quotation until the driver
    // finishes successfully, pops them, and returns its result.
    input: Value,
    writer: heap.Owned(heap.LeafWriter(.leaf_i64)),
    index: usize = 0,

    pub fn advance(fiber: *Fiber, self: *LengthEachDriver) MachineError!machine.WorkProgress {
        const count: usize = @intCast(self.input.list.length());
        const end = self.index + fiber.workBudget().take(count - self.index);
        while (self.index < end) : (self.index += 1) {
            const item = list.atUnchecked(self.input, self.index);
            if (item != .list) return fiber.typeError("a list");
            self.writer.borrowMut().fillRange(self.index, 1, @intCast(item.list.length()));
        }
        if (self.index != count) return .stepped;
        popRelease(fiber, 2);
        return .{ .output = self.writer.borrowMut().finish() };
    }
};

fn applyMatchEach(fiber: *Fiber, constant: Value) MachineError!void {
    const stack = fiber.stack.items;
    const input = stack[stack.len - 2];
    std.debug.assert(input == .list);
    const count: usize = @intCast(input.list.length());
    if (count == 0) return finishCollected(fiber, &.{}, 2);
    const writer = try heap.LeafWriter(.leaf_u8).init(fiber.allocator, count);
    try fiber.startDriver(MatchEachDriver{
        .input = input,
        .constant = constant,
        .writer = .init(writer),
    });
}

/// Applies `list width (constant match?) stencil` after
/// `kernel_sequence.windowsMatchWidth` accepts it, and pushes the mask of
/// windows that match the constant without building the windows. The
/// constant is borrowed from the quotation, so this function takes its own
/// reference to the constant before the quotation is released.
fn applyMatchStencil(fiber: *Fiber, constant: Value) MachineError!void {
    heap.retainValue(constant);
    var constant_owner = heap.OwnedValue.init(fiber.releases, constant);
    defer constant_owner.deinit();
    var quotation = try fiber.popValue();
    defer quotation.deinit();
    var width = try fiber.popValue();
    defer width.deinit();
    var source = try fiber.popValue();
    defer source.deinit();
    try sequence.windowsMatch(fiber, &source, &constant_owner, @intCast(width.borrow().int));
}

/// The work driver for the recognized `(constant match?) each` family. It
/// writes the boolean results directly into their known representation.
/// Atomic pairs are compared in one bounded loop, and structured pairs use
/// `match?`'s iterative cursor, which may fail to allocate.
const MatchEachDriver = struct {
    input: Value,
    constant: Value,
    writer: heap.Owned(heap.LeafWriter(.leaf_u8)),
    index: usize = 0,
    cursor: ?heap.Owned(equal.MatchCursor) = null,

    pub fn advance(fiber: *Fiber, self: *MatchEachDriver) MachineError!machine.WorkProgress {
        const count: usize = @intCast(self.input.list.length());
        const work = fiber.workBudget();
        while (self.index != count and work.spend()) {
            const item = list.atUnchecked(self.input, self.index);
            if (self.cursor == null) {
                if (equal.matchWithoutStructure(item, self.constant)) |matches| {
                    self.writer.borrowMut().fillRange(self.index, 1, @intFromBool(matches));
                    self.index += 1;
                    continue;
                }
                self.cursor = .init(try .init(fiber.allocator, item, self.constant));
            }
            switch (try self.cursor.?.borrowMut().advance(work)) {
                .pending => return .stepped,
                .complete => |matches| {
                    self.cursor.?.deinit(fiber.releases, fiber.allocator);
                    self.cursor = null;
                    self.writer.borrowMut().fillRange(self.index, 1, @intFromBool(matches));
                    self.index += 1;
                    // The comparison charged the same work budget, so the next
                    // element continues within the turn while budget remains.
                    continue;
                },
            }
        }
        if (self.index != count) return .stepped;
        popRelease(fiber, 2);
        return .{ .output = self.writer.borrowMut().finish() };
    }

    pub const ownership: heap.DriverOwnership = .fields;
};

fn applyReduction(
    fiber: *Fiber,
    operation: numeric.BinaryOp,
    context: Context,
) MachineError!void {
    const scan = context == .scan;
    const from_first = context == .fold1;
    const consumed: usize = if (from_first) 2 else 3;
    const start: usize = if (from_first) 1 else 0;
    const stack = fiber.stack.items;
    // The list is beneath the quotation in every context, and a seed, when
    // there is one, is beneath the list.
    const input = stack[stack.len - 2];
    const initial = if (from_first) list.atUnchecked(input, 0) else stack[stack.len - 3];
    return numeric.startReduction(fiber, operation, scan, input, initial, start, consumed);
}

fn finishCollected(fiber: *Fiber, values: []const Value, consumed: usize) MachineError!void {
    std.debug.assert(values.len == 0);
    const result = try list.fromValuesGeneric(fiber.allocator, values);
    popRelease(fiber, consumed);
    try fiber.pushOwned(result);
}

fn popRelease(fiber: *Fiber, count: usize) void {
    fiber.discard(count);
}

fn operationPrimitive(operation: Operation) ?env.PrimitiveImpl {
    return switch (operation) {
        .unary => |selected| unaryPrimitive(selected),
        .binary => |selected| binaryPrimitive(selected),
        .match, .length, .conversion, .cmp, .phrase => null,
    };
}

fn unaryPrimitive(operation: numeric.UnaryOp) env.PrimitiveImpl {
    return switch (operation) {
        inline else => |selected| numeric.unaryPrimitiveFor(selected),
    };
}

fn binaryPrimitive(operation: numeric.BinaryOp) env.PrimitiveImpl {
    return switch (operation) {
        inline else => |selected| numeric.binaryPrimitiveFor(selected),
    };
}

/// Whether a word can be a pattern word, which is true for any word that is
/// not a local. A plain word resolves through its own cell wherever it runs,
/// and recognition reads that same cell. Therefore a word written in another
/// root, such as a word in a caller's quotation that runs inside a prelude
/// definition, matches exactly when dispatch would run the expected binding.
/// When that root shadows the name, the word does not match.
fn plainWord(link: u32) bool {
    return env.wordTarget(link) != .local;
}
