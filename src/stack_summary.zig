//! Stack summaries. A stack summary records what a quotation does to the
//! stack, computed from the quotation's words before it runs: how many values
//! the quotation takes from beneath and how many it leaves. A summary exists
//! only when every word's effect is exact, so code that uses a summary may
//! skip the dynamic accounting that would have computed the same counts.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const env = @import("env.zig");
const machine = @import("machine.zig");
const lower = @import("lower.zig");
const prims = @import("prims.zig");

const Header = value.ListHandle;
const Fiber = machine.Fiber;

pub const Summary = lower.Counts;

/// The longest quotation, in forms, that is summarized.
const max_forms = 16;
/// The longest word body, in forms, that can have a summary.
const max_body_forms = 64;
/// The number of forms that one walk may visit across the quotations and
/// word bodies it descends into. This limit bounds the walk by a constant
/// rather than by the size of the program. A walk that reaches the limit
/// records nothing for the unfinished bodies, so a later walk resumes from
/// the bodies that this walk finished.
const max_visited = 128;
/// The greatest depth to which a walk descends through nested quotations
/// and word bodies.
const max_depth = 8;
/// The largest number of values that a summary may consume or leave.
const max_values = 32;

/// Returns the summary of a quotation, or null when any word's counts are
/// known only at run time. That is the case for a word that does not
/// resolve, a native word, a word behind a checked module boundary, a
/// builtin whose effect holds a row variable and has no rule here, and a
/// combinator whose quotation is not a literal.
///
/// A word's body is summarized once per definition, and the fiber caches the
/// result for a quotation. Both results are kept only until the next
/// publication, so a redefinition is taken into account.
pub fn of(fiber: *Fiber, quotation: *Header) error{OutOfMemory}!?Summary {
    if (quotation.length() > max_forms) return null;
    const publication = fiber.currentPublication();
    if (fiber.summaries.find(quotation, publication)) |known| return known.summary;
    var visited: usize = 0;
    const summary: ?Summary = switch (try summarize(Kept, fiber, &visited, quotation, 0)) {
        .exact => |summary| summary,
        .none => null,
        // A later walk resumes from the bodies that this walk finished, so
        // the result is not yet known.
        .exhausted => return null,
    };
    // Results for words read under different publications cannot be
    // combined.
    if (fiber.currentPublication() != publication) return null;
    try fiber.summaries.remember(fiber.allocator, fiber.releases, quotation, publication, summary);
    return summary;
}

/// The bounds that `read` uses, which are the bounds of a flattening
/// rewrite: the longest list that the rewrite examines, and the number of
/// forms that one rewrite may visit.
pub const read_bounds = .{ .max_forms = 128, .max_visited = 1024 };

/// Returns the summary of a quotation literal, computed under `read_bounds`
/// and not cached. This function is for a caller that examines a list once
/// and may examine longer quotations than `of` summarizes. A word's body is
/// summarized the same way that `of` summarizes it.
pub fn read(fiber: *Fiber, quotation: *Header) error{OutOfMemory}!?Summary {
    if (quotation.length() > read_bounds.max_forms) return null;
    const publication = fiber.currentPublication();
    var visited: usize = 0;
    const Reader = Counting(.{
        .capacity = 2 * max_values + 1,
        .max_operand_forms = read_bounds.max_forms,
        .max_visited = read_bounds.max_visited,
        .max_depth = max_depth,
        .branches = true,
    });
    const summary: Summary = switch (try summarize(Reader, fiber, &visited, quotation, 0)) {
        .exact => |summary| summary,
        .none, .exhausted => return null,
    };
    // Results for words read under different publications cannot be
    // combined.
    if (fiber.currentPublication() != publication) return null;
    return summary;
}

/// Whether `word` has a summary. A word that has a summary moves only the
/// values that its counts state, and it leaves no local bound.
pub fn wordHasSummary(fiber: *Fiber, word: value.Symbol) error{OutOfMemory}!bool {
    var visited: usize = 0;
    return switch (try fiber.summaryTarget(word)) {
        .none => false,
        .source => |source| try body(fiber, &visited, source) == .exact,
        .builtin => |builtin| !prims.unsummarizable(builtin.primitive) and
            lower.exact(builtin.effect) != null and !lower.takesQuotation(builtin.effect.?),
    };
}

/// Returns the bucket index of `address` in a table of `capacity` buckets that
/// is keyed by address. The fiber's caches of list summaries and definition
/// summaries are such tables.
pub inline fn place(address: anytype, comptime capacity: usize) usize {
    return @intCast((@as(u64, @intFromPtr(address)) >> 4) *% 0x9E3779B97F4A7C15 >> comptime (64 - std.math.log2(capacity)));
}

/// Allocates the buckets of such a table, each set to `empty`, the first time
/// the table is written.
pub fn ensurePlaces(
    comptime Entry: type,
    allocator: std.mem.Allocator,
    entries: *[]Entry,
    comptime capacity: usize,
    empty: Entry,
) error{OutOfMemory}!void {
    if (entries.len != 0) return;
    const made = try allocator.alloc(Entry, capacity);
    @memset(made, empty);
    entries.* = made;
}

/// Returns the failure for a word that was running its quotations by their
/// summaries when a publication changed the definitions that those summaries
/// depended on.
pub fn failDefinitionsChanged(fiber: *Fiber) machine.MachineError {
    return fiber.fail(.domain, "definitions changed while a quotation was running by its stack summary");
}

/// The fiber's cache of summaries for the quotations it applied, all
/// computed in one publication. When the fiber applies a quotation again,
/// wherever it runs, the summary comes from the cache without a walk, because
/// a summary depends only on the quotation and the publication. An entry
/// holds a reference to its quotation, so the address that the entry is
/// keyed by cannot be reused by another quotation.
///
/// The cache has a fixed number of buckets, and a quotation is searched for in
/// the `reach` buckets starting at its own bucket. Because of this, quotations
/// whose buckets collide each keep an entry, and two of them applied in one
/// loop are not walked again on every iteration. A quotation that finds all
/// of those buckets taken replaces the entry in its own bucket. As a result, the
/// fiber holds references to at most `capacity` quotations that it would
/// otherwise have released, and every operation is bounded by `reach`.
pub const Cache = struct {
    const capacity = 128;
    const reach = 8;
    const Entry = struct {
        /// The quotation, or null for an empty bucket.
        quotation: ?*Header = null,
        exact: bool = false,
        consumed: u8 = 0,
        produced: u8 = 0,
    };

    pub const Known = struct { summary: ?Summary };

    entries: []Entry = &.{},
    /// The publication that every present entry was computed in.
    publication: u64 = 0,

    /// Returns the cached result for `quotation` in `publication`, or null when
    /// there is none.
    pub inline fn find(self: *const Cache, quotation: *const Header, publication: u64) ?Known {
        if (self.publication != publication or self.entries.len == 0) return null;
        const entry = self.entryFor(quotation) orelse return null;
        if (entry.quotation == null) return null;
        return .{ .summary = if (entry.exact) .{ .consumed = entry.consumed, .produced = entry.produced } else null };
    }

    /// Returns the entry that holds `quotation`, or the first empty entry within
    /// `reach` of its bucket. Returns null when every bucket within reach holds
    /// another quotation. Entries are removed only all together, so an empty bucket
    /// ends the search.
    inline fn entryFor(self: *const Cache, quotation: *const Header) ?*Entry {
        var index = place(quotation, capacity);
        for (0..reach) |_| {
            const entry = &self.entries[index];
            if (entry.quotation == null) return entry;
            if (entry.quotation == quotation) return entry;
            index = (index + 1) & (capacity - 1);
        }
        return null;
    }

    /// Records the result of a walk in `publication`. A null `summary` records
    /// that the quotation has no summary.
    pub fn remember(
        self: *Cache,
        allocator: std.mem.Allocator,
        releases: *heap.ReleaseDomain,
        quotation: *Header,
        publication: u64,
        summary: ?Summary,
    ) error{OutOfMemory}!void {
        try ensurePlaces(Entry, allocator, &self.entries, capacity, .{});
        if (self.publication != publication) {
            self.clear(releases);
            self.publication = publication;
        }
        const entry = self.entryFor(quotation) orelse &self.entries[place(quotation, capacity)];
        if (entry.quotation) |held| releases.releaseHeader(held);
        heap.incRef(quotation);
        entry.* = .{
            .quotation = quotation,
            .exact = summary != null,
            .consumed = if (summary) |found| @intCast(found.consumed) else 0,
            .produced = if (summary) |found| @intCast(found.produced) else 0,
        };
    }

    fn clear(self: *Cache, releases: *heap.ReleaseDomain) void {
        for (self.entries) |*entry| if (entry.quotation) |held| {
            releases.releaseHeader(held);
            entry.quotation = null;
        };
    }

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator, releases: *heap.ReleaseDomain) void {
        self.clear(releases);
        if (self.entries.len != 0) allocator.free(self.entries);
        self.* = .{};
    }
};

/// The cached state of a source definition's stack summary.
const BodySummary = union(enum) {
    unread,
    /// A walk of the body is in progress. A word whose walk reaches the word
    /// itself therefore has no summary.
    reading,
    none,
    exact: struct { consumed: u8, produced: u8 },
};

/// The fiber's cache of summaries for the bodies of the source words that
/// its summaries called, all computed in one publication. A body's summary
/// depends on two things. First, it depends on what the body's own words
/// refer to, which changes only through a publication. Second, it depends on
/// the root that the body runs in, which decides whether a module word that
/// the body calls is behind a checked boundary.
///
/// What the cache holds: entries keyed by the address of a definition. An
/// entry does not hold a reference to its definition.
///
/// Who writes and reads it: only the owning fiber, during its turns.
///
/// Invariant: an entry that is found under the publication value it was
/// recorded under belongs to the definition being looked up. The invariant
/// holds because of this sequence:
///
/// 1. The turn that records an entry keeps the entry's definition alive, so
///    another definition can occupy the same address only after the entry
///    was recorded.
/// 2. A reader can reach that other definition only through a publication.
/// 3. A publication advances the publication value before its first store
///    that a reader can load.
/// 4. Therefore any fiber that loads the later definition from a cell or a
///    directory also loads a later publication value, and the old entry no
///    longer matches.
///
/// The cache has one entry per bucket and a fixed number of buckets, so every
/// operation is bounded by that constant. A body whose bucket is occupied
/// replaces the entry there, even an entry for a walk in progress. Such a
/// walk is then still bounded by the number of forms it may visit, as every
/// walk is.
pub const Bodies = struct {
    const capacity = 64;
    const Entry = struct {
        /// The definition, or null for an empty bucket.
        definition: ?*const env.Definition = null,
        summary: BodySummary = .unread,
    };

    entries: []Entry = &.{},
    /// The publication that every present entry was computed in.
    publication: u64 = 0,

    fn find(self: *const Bodies, definition: *const env.Definition, publication: u64) BodySummary {
        if (self.publication != publication or self.entries.len == 0) return .unread;
        const entry = &self.entries[place(definition, capacity)];
        return if (entry.definition == definition) entry.summary else .unread;
    }

    /// Records the state of `definition`'s body summary in `publication`.
    fn record(
        self: *Bodies,
        allocator: std.mem.Allocator,
        definition: *const env.Definition,
        publication: u64,
        summary: BodySummary,
    ) error{OutOfMemory}!void {
        try ensurePlaces(Entry, allocator, &self.entries, capacity, .{});
        if (self.publication != publication) {
            @memset(self.entries, .{});
            self.publication = publication;
        }
        self.entries[place(definition, capacity)] = .{ .definition = definition, .summary = summary };
    }

    /// Removes the entry for `definition`, so its body is unread again.
    fn forget(self: *Bodies, definition: *const env.Definition) void {
        if (self.entries.len == 0) return;
        const entry = &self.entries[place(definition, capacity)];
        if (entry.definition == definition) entry.* = .{};
    }

    pub fn deinit(self: *Bodies, allocator: std.mem.Allocator) void {
        if (self.entries.len != 0) allocator.free(self.entries);
        self.* = .{};
    }
};

const Result = union(enum) {
    exact: Summary,
    /// At least one word has no summary.
    none,
    /// The walk reached its limit before it could decide.
    exhausted,
};

/// Returns the summary of `code`, assuming nothing about the values beneath
/// it.
fn summarize(comptime Reader: type, fiber: *Fiber, visited: *usize, code: *Header, depth: usize) error{OutOfMemory}!Result {
    var counting: Reader = .{};
    var walker: lower.Walker(Reader) = .{ .fiber = fiber, .mode = &counting, .visited = visited };
    // The walk starts with one more value beneath than a summary may consume,
    // so a walk that takes them all has gone too far.
    const floor = max_values + 1;
    @memset(walker.open(floor), .{});
    walker.run(code, depth) catch |err| switch (err) {
        error.Unread => return .none,
        error.Exhausted => return .exhausted,
        error.OutOfMemory => |oom| return oom,
    };
    const counts = walker.counts(floor);
    if (counts.consumed > max_values or counts.produced > max_values) return .none;
    return .{ .exact = counts };
}

/// Returns the summary of a source word's body. The summary comes from the
/// fiber's cache entry for the definition, or the body is walked and the
/// result is recorded there. The walk happens within one turn, and the turn
/// keeps the definition and its body alive.
fn body(
    fiber: *Fiber,
    visited: *usize,
    source: machine.SummaryTarget.Source,
) error{OutOfMemory}!Result {
    const publication = fiber.currentPublication();
    switch (fiber.bodies.find(source.definition, publication)) {
        .exact => |counts| return .{ .exact = .{ .consumed = counts.consumed, .produced = counts.produced } },
        .none, .reading => return .none,
        .unread => {},
    }
    if (source.code.length() > max_body_forms) {
        try fiber.bodies.record(fiber.allocator, source.definition, publication, .none);
        return .none;
    }
    try fiber.bodies.record(fiber.allocator, source.definition, publication, .reading);
    // A walk that fails must leave the body unread, rather than marked as
    // being read forever.
    errdefer fiber.bodies.forget(source.definition);
    const result = try summarize(Kept, fiber, visited, source.code, 1);
    const recorded: BodySummary = switch (result) {
        .exact => |summary| .{ .exact = .{ .consumed = @intCast(summary.consumed), .produced = @intCast(summary.produced) } },
        .none => .none,
        .exhausted => .unread,
    };
    // Results for words read under different publications cannot be
    // combined.
    if (recorded == .unread or fiber.currentPublication() != publication)
        fiber.bodies.forget(source.definition)
    else
        try fiber.bodies.record(fiber.allocator, source.definition, publication, recorded);
    return result;
}

/// The reader whose results are cached, under the bounds of a summary.
const Kept = Counting(.{
    .capacity = 2 * max_values + 1,
    .max_operand_forms = max_forms,
    .max_visited = max_visited,
    .max_depth = max_depth,
    .branches = true,
});

/// Returns a reader that only counts values and keeps nothing of them. A
/// word's body is always read under a summary's bounds, whatever this
/// reader's own bounds are, because the body's result is cached with the
/// word.
fn Counting(comptime bounds: lower.Policy) type {
    return struct {
        const Self = @This();
        pub const Payload = void;
        pub const policy = bounds;
        const Item = lower.StackValue(void);

        pub fn constant(_: *Self, _: value.Value) ?void {}

        pub fn builtin(_: *Self, _: env.PrimitiveImpl, _: value.Symbol, _: lower.At, _: []const Item, outputs: []Item) bool {
            @memset(outputs, .{});
            return true;
        }

        pub fn source(
            _: *Self,
            fiber: *Fiber,
            visited: *usize,
            target: machine.SummaryTarget.Source,
        ) (lower.Stop || error{OutOfMemory})!Summary {
            return switch (try body(fiber, visited, target)) {
                .exact => |summary| summary,
                .none => error.Unread,
                .exhausted => error.Exhausted,
            };
        }
    };
}
