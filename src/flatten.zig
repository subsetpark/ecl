//! Flattening, which rewrites a code list so that the quotation literals that
//! its combinators apply run in place. A fiber flattens a list the first time
//! it runs the list at an execution site, and it caches the result for one
//! publication. The machine then runs the flattened list. The `Flattened`
//! record states where each of the flattened list's forms came from and what
//! each of its guards protects, so failures, call sites, and traces do not
//! depend on which list ran. The one difference that a program can detect is
//! that a flattened cleave, spread, `above`, or `below` fails with `domain`
//! when a publication occurs between its quotations
//! (`Fiber.recheckFlattened`), as a cleave that runs by its summaries does. A
//! flattened `if` fails that way only when its test leaves a stack depth other
//! than its summary's (`Fiber.chooseFlattened`).
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const env = @import("env.zig");
const machine = @import("machine.zig");
const intern = @import("intern.zig");
const combinators = @import("combinators.zig");
const prims = @import("prims.zig");
const stack_summary = @import("stack_summary.zig");

const Header = value.ListHandle;
const Fiber = machine.Fiber;
const place = stack_summary.place;

/// Where one form of a flattened list was written: the quotation and the
/// form's position in it. A form that the rewrite inserted has the position of
/// the word whose phrase it belongs to.
pub const Origin = struct {
    code: *Header,
    index: u32,
    /// Whether some list of the word that this form runs in has forms after
    /// this form. The lists considered are the form's own list and each list
    /// whose combinator applied the quotation that contains the form, out to
    /// the body of the innermost inlined word, or out to the whole list when
    /// no word is inlined. When this is false, the evaluations that would
    /// have run those lists have no forms left at this point.
    continues: bool,
    /// The innermost inlined word that this form runs in, as an index into
    /// the record's chain, or `no_word`.
    word: u16 = no_word,
};

pub const no_word: u16 = std.math.maxInt(u16);

/// A source word whose body the rewrite put in place of a call to it. The
/// record holds the trace information that the word's activation would have
/// recorded if the call had been made.
pub const Inlined = struct {
    word: intern.TraceWord,
    attribution: env.Attribution,
    /// The code list, as written, that holds the call.
    code: *Header,
    index: u32,
    /// The inlined word that the call is in, or `no_word`.
    outer: u16,
    /// Whether the lists of that outer word, or of the whole list, have
    /// forms after the call.
    call_continues: bool,
};

/// The conditions that the guard at the start of a flattened phrase checks,
/// and what to run in the phrase's place when they do not hold.
pub const Guard = struct {
    /// The number of values that the expansion takes from the stack, which
    /// must be above the floor.
    needed: u16,
    /// Whether the current floor must be a hard floor. This is set for an
    /// `if`, because a soft floor records what an evaluation consumes, and a
    /// test does not consume what it reads.
    held: bool = false,
    /// Whether the phrase is an application or a call in tail position, to
    /// which the original list would have given the evaluation's tail
    /// authority.
    tail: bool,
    /// The number of forms in the expansion, which follow the guard.
    skip: u32,
    /// The start, in the record's `operands`, of the forms that push the
    /// phrase's operands as written.
    operands_start: u32,
    operands_len: u32,
    /// The word's occurrence, as written.
    word: value.Symbol,
};

/// One flattened list. The record lives for as long as the fiber's table
/// holds it, or for as long as anything else holds its code. An evaluation
/// that runs the list holds the code, so the record outlives every evaluation
/// that could look it up.
pub const Flattened = struct {
    /// The list that the machine runs. The record holds a reference to it.
    code: *Header,
    /// The list as written, which contains every origin's quotation. The
    /// record holds a reference to it.
    original: *Header,
    /// The owner that an evaluation of the original list would have held.
    owner: env.Owner = .static,
    /// The origins, one per form of `code`.
    origins: []Origin,
    guards: []Guard,
    /// The operand forms that the guards run, borrowed from the lists that
    /// this record holds.
    operands: []value.Value,
    /// The source words inlined into the list.
    chain: []Inlined,
    /// The bodies of those words. The record holds a reference to each.
    bodies: []*Header,
    /// The publication that the record was built in.
    publication: u64,
    /// The root that the original list ran in when it was flattened.
    root: env.RootId,
    /// The lowest frame height at which one of the fiber's evaluations began
    /// running this list. That evaluation and everything it leads to,
    /// including the frames it suspends beneath and the call sites recorded
    /// from it, are at that height or above.
    lowest: usize = std.math.maxInt(usize),
    /// The next record on the waiting chain, which waits for the fiber's
    /// height to fall beneath that record's `lowest`.
    retired: ?*Flattened = null,

    fn destroy(self: *Flattened, allocator: std.mem.Allocator, releases: *heap.ReleaseDomain) void {
        releases.releaseHeader(self.code);
        releases.releaseHeader(self.original);
        for (self.bodies) |held| releases.releaseHeader(held);
        self.owner.release(releases);
        allocator.free(self.origins);
        allocator.free(self.guards);
        allocator.free(self.operands);
        allocator.free(self.chain);
        allocator.free(self.bodies);
        allocator.destroy(self);
    }

    /// Retains the owner that an evaluation of the original list holds, the
    /// first time a non-static owner is passed. For example, a word's body
    /// retains its definition.
    pub fn hold(self: *Flattened, owner: env.Owner) void {
        if (self.owner != .static or owner == .static) return;
        owner.retain();
        self.owner = owner;
    }

    /// Records that an evaluation begins to run this list at `height`.
    pub fn enter(self: *Flattened, height: usize) void {
        self.lowest = @min(self.lowest, height);
    }
};

/// The fiber's cache of flattened lists for the code lists it ran, all made
/// in one publication.
///
/// What the cache holds: a table with a fixed number of buckets and one record
/// per bucket, and a chain of records that wait to be destroyed.
///
/// Who writes and reads it: only the owning fiber.
///
/// Why the number of records is bounded:
///
/// 1. Within a publication, a bucket keeps the first list that took it. A
///    second list whose probe finds no free bucket runs as written. Therefore
///    records leave the table only when the publication changes.
/// 2. When the publication changes, a record that may still be running moves
///    to the waiting chain. It waits there until the fiber's evaluations
///    have returned beneath the lowest height at which the record was
///    entered, because after that nothing can still refer to it. That
///    condition depends only on the fiber's own frame stack, so the time at
///    which a record is destroyed does not depend on when other code
///    releases anything.
/// 3. The chain is bounded too. While moving to a new publication would
///    overfill the chain, the table does not move to the new publication,
///    and lists run as written.
///
/// As a result, the fiber holds a constant number of records however long
/// it runs at one height, and every operation here, including releasing all
/// of the records, is bounded by that constant.
pub const Cache = struct {
    const capacity = 128;
    /// The largest number of records that may wait at once.
    const max_waiting = 128;

    /// The records, keyed by the list as written that each was made from.
    /// Each record holds a reference to that list, so the address cannot be
    /// reused by another list.
    entries: []?*Flattened = &.{},
    /// The publication that every present entry was made in.
    publication: u64 = 0,
    /// The records, keyed by the flattened code that each owns, with one
    /// record per bucket. An evaluation looks up the record at each guard, so
    /// the lookup must not require a search. A record that lost its bucket to
    /// another record is found by `search`, which puts it back in the bucket.
    by_code: [capacity]?*Flattened = @splat(null),
    /// The record that was looked up last. One evaluation's guards look up
    /// the same record, so most lookups end here.
    last: ?*Flattened = null,
    waiting: ?*Flattened = null,
    waiting_count: usize = 0,
    /// Lists found to have nothing to flatten in `plain_publication`, keyed
    /// by address alone. The table does not hold references to them. If an
    /// address is reused by another list, the entry applies to that list
    /// too, and an entry may also apply to the same list at another execution
    /// site. In either case the list runs as written, which is always
    /// correct.
    plain: []?*const Header = &.{},
    plain_publication: u64 = 0,

    const plain_capacity = 256;

    /// Whether `code` is known to have nothing to flatten in `publication`.
    pub inline fn isPlain(self: *const Cache, code: *const Header, publication: u64) bool {
        return self.plain_publication == publication and self.plain.len != 0 and self.plain[place(code, plain_capacity)] == code;
    }

    /// Records that `code` has nothing to flatten in `publication`.
    pub fn notePlain(self: *Cache, allocator: std.mem.Allocator, code: *const Header, publication: u64) error{OutOfMemory}!void {
        try stack_summary.ensurePlaces(?*const Header, allocator, &self.plain, plain_capacity, null);
        if (self.plain_publication != publication) {
            @memset(self.plain, null);
            self.plain_publication = publication;
        }
        self.plain[place(code, plain_capacity)] = code;
    }

    /// Returns the bucket that holds the record made from `code`, or the first
    /// empty bucket on its probe sequence. Returns null only when the table is
    /// full of other lists. The starting bucket depends on the list's address,
    /// so a collision moves the list along rather than refusing it, and
    /// whether the table accepts a list depends only on the number of lists.
    fn entryFor(entries: []?*Flattened, code: *const Header) ?*?*Flattened {
        var index = place(code, capacity);
        for (0..capacity) |_| {
            const entry = &entries[index];
            const held = entry.* orelse return entry;
            if (held.original == code) return entry;
            index = (index + 1) & (capacity - 1);
        }
        return null;
    }

    /// Returns the record that the fiber made from `code` at `site` in
    /// `publication`. Returns null when the fiber has not examined the list,
    /// or made no record from it at that site.
    pub inline fn find(self: *const Cache, code: *const Header, site: machine.ExecutionSite, publication: u64) ?*Flattened {
        if (self.publication != publication or self.entries.len == 0) return null;
        const flattened = (entryFor(self.entries, code) orelse return null).* orelse return null;
        if (flattened.root != site) return null;
        return flattened;
    }

    /// Returns the record that owns the flattened list `code`, or null when
    /// `code` is not a flattened list. The search covers the table's buckets
    /// and the waiting chain, which are both bounded.
    pub inline fn record(self: *Cache, code: *const Header) ?*Flattened {
        if (self.last) |flattened| if (flattened.code == code) return flattened;
        const found = self.search(code);
        if (found != null) self.last = found;
        return found;
    }

    fn search(self: *Cache, code: *const Header) ?*Flattened {
        const bucket = &self.by_code[place(code, capacity)];
        if (bucket.*) |flattened| if (flattened.code == code) return flattened;
        for (self.entries) |entry| if (entry) |flattened| if (flattened.code == code) {
            bucket.* = flattened;
            return flattened;
        };
        var waiting = self.waiting;
        while (waiting) |flattened| : (waiting = flattened.retired) if (flattened.code == code) {
            bucket.* = flattened;
            return flattened;
        };
        return null;
    }

    /// Performs the same lookup as `record` for a caller that may not write.
    /// This function reads the same buckets and updates nothing.
    pub fn recordOf(self: *const Cache, code: *const Header) ?*const Flattened {
        if (self.by_code[place(code, capacity)]) |flattened| if (flattened.code == code) return flattened;
        for (self.entries) |entry| if (entry) |flattened| if (flattened.code == code) return flattened;
        var waiting = self.waiting;
        while (waiting) |flattened| : (waiting = flattened.retired) if (flattened.code == code) return flattened;
        return null;
    }

    /// Whether the table can accept a record for `code` in `publication`,
    /// with the fiber's evaluations at `height`. The table cannot accept it
    /// when the probe finds no free bucket, or when moving to a new publication
    /// would put more records on the waiting chain than it may hold.
    pub fn admits(
        self: *Cache,
        allocator: std.mem.Allocator,
        releases: *heap.ReleaseDomain,
        code: *const Header,
        publication: u64,
        height: usize,
    ) error{OutOfMemory}!bool {
        try stack_summary.ensurePlaces(?*Flattened, allocator, &self.entries, capacity, null);
        self.sweep(allocator, releases, height);
        if (self.publication != publication) {
            var staying: usize = 0;
            for (self.entries) |entry| if (entry) |flattened| {
                if (height >= flattened.lowest) staying += 1;
            };
            if (staying > max_waiting - self.waiting_count) return false;
            for (self.entries) |*entry| self.vacate(entry);
            self.sweep(allocator, releases, height);
            self.publication = publication;
        }
        const entry = entryFor(self.entries, code) orelse return false;
        return entry.* == null;
    }

    /// Stores `made`, which the table then owns. The caller must have called
    /// `admits` for the list that `made` was made from, in its publication.
    pub fn remember(self: *Cache, made: *Flattened) void {
        std.debug.assert(self.publication == made.publication);
        const entry = entryFor(self.entries, made.original).?;
        std.debug.assert(entry.* == null);
        self.by_code[place(made.code, capacity)] = made;
        entry.* = made;
    }

    /// Empties a bucket and puts its record on the waiting chain.
    fn vacate(self: *Cache, entry: *?*Flattened) void {
        const flattened = entry.* orelse return;
        flattened.retired = self.waiting;
        self.waiting = flattened;
        self.waiting_count += 1;
        entry.* = null;
    }

    /// Destroys every waiting record whose `lowest` is above `height`, the
    /// fiber's current height. The chain is bounded, so the walk is bounded.
    pub fn sweep(self: *Cache, allocator: std.mem.Allocator, releases: *heap.ReleaseDomain, height: usize) void {
        var link = &self.waiting;
        while (link.*) |flattened| {
            if (height >= flattened.lowest) {
                link = &flattened.retired;
                continue;
            }
            link.* = flattened.retired;
            self.waiting_count -= 1;
            const bucket = &self.by_code[place(flattened.code, capacity)];
            if (bucket.* == flattened) bucket.* = null;
            if (self.last == flattened) self.last = null;
            flattened.destroy(allocator, releases);
        }
    }

    /// Releases everything. The fiber's evaluations have ended by the time
    /// this is called, so no record is still running. The table holds at
    /// most `capacity` records, and the chain holds at most `max_waiting`.
    pub fn deinit(self: *Cache, allocator: std.mem.Allocator, releases: *heap.ReleaseDomain) void {
        for (self.entries) |*entry| self.vacate(entry);
        while (self.waiting) |flattened| {
            self.waiting = flattened.retired;
            flattened.destroy(allocator, releases);
        }
        if (self.entries.len != 0) allocator.free(self.entries);
        if (self.plain.len != 0) allocator.free(self.plain);
        self.* = .{};
    }
};

/// The longest list that is flattened. A longer list runs as written, so
/// examining a list is bounded by a constant rather than by the size of the
/// program.
const max_forms = stack_summary.read_bounds.max_forms;
/// The largest number of forms that a flattened list holds.
const max_flat = 512;
/// The largest number of phrases that are flattened in one list.
const max_guards = 64;
/// The greatest depth to which a rewrite descends through quotation
/// literals.
const max_depth = 8;
/// The number of forms that one rewrite may visit across the quotations
/// it descends into.
const max_visited = stack_summary.read_bounds.max_visited;

/// Returns the flattened form of `code` run at `site`, or null when the
/// list runs as written. A list runs as written when nothing in it is a
/// combinator applied to quotation literals, when it exceeds a bound, or
/// when core is still being built. The result is cached in either case.
pub inline fn of(fiber: *Fiber, site: machine.ExecutionSite, code: *Header) error{OutOfMemory}!?*Flattened {
    const length = code.length();
    if (length < 2 or length > max_forms) return null;
    // A list built while the program runs is a new list each time, so
    // caching it would be useless.
    if (!heap.readFromSource(code)) return null;
    const publication = fiber.currentPublication();
    if (fiber.flattened.isPlain(code, publication)) return null;
    if (fiber.flattened.find(code, site, publication)) |flattened| return flattened;
    return make(fiber, site, code, publication);
}

/// Examines a list that the cache has no result for, and caches the
/// result.
noinline fn make(fiber: *Fiber, site: machine.ExecutionSite, code: *Header, publication: u64) error{OutOfMemory}!?*Flattened {
    // Core's directory changes without a publication while core is being
    // built, and only a publication makes a flattened list out of date.
    if (fiber.inherited.phase == .bootstrap) return null;
    // A list that the table has no room for runs as written, and it is
    // not examined again in this publication.
    if (!try fiber.flattened.admits(fiber.allocator, fiber.releases, code, publication, fiber.height())) {
        try fiber.flattened.notePlain(fiber.allocator, code, publication);
        return null;
    }
    var rewrite: Rewrite = .{ .fiber = fiber };
    defer rewrite.deinit();
    const whole = try rewrite.body(code, &.{}, site, 0, .{ .continues = false, .tail = true, .word = no_word });
    // Results for words resolved under different publications cannot be
    // combined, and the table has moved on from the publication in which it
    // accepted this list.
    if (fiber.currentPublication() != publication) return null;
    if (!whole or rewrite.guard_count == 0) {
        try fiber.flattened.notePlain(fiber.allocator, code, publication);
        return null;
    }
    const flattened = try rewrite.finish(code, site, publication);
    // Resolving words may have moved the table to another publication.
    if (!try fiber.flattened.admits(fiber.allocator, fiber.releases, code, publication, fiber.height())) {
        flattened.destroy(fiber.allocator, fiber.releases);
        return null;
    }
    fiber.flattened.remember(flattened);
    return flattened;
}

/// Returns what a quotation that a phrase applies consumes and leaves. The
/// result is the quotation's cached summary when there is one. Otherwise the
/// quotation is read under the rewrite's own bounds, which a quotation
/// longer than `stack_summary.of` accepts needs.
fn counted(fiber: *Fiber, quotation: *Header) error{OutOfMemory}!?stack_summary.Summary {
    if (try stack_summary.of(fiber, quotation)) |summary| return summary;
    return stack_summary.read(fiber, quotation);
}

/// One rewrite in progress: the forms of the flattened list so far, the
/// origin of each form, and the tables of the phrases flattened into it.
const Rewrite = struct {
    fiber: *Fiber,
    // SAFETY: only the first `count` entries are read.
    forms: [max_flat]Value = undefined,
    // SAFETY: only the first `count` entries are read.
    origins: [max_flat]Origin = undefined,
    count: usize = 0,
    // SAFETY: only the first `guard_count` entries are read.
    guards: [max_guards]Guard = undefined,
    guard_count: usize = 0,
    // SAFETY: only the first `operand_count` entries are read.
    operands: [max_operands]Value = undefined,
    operand_count: usize = 0,
    // SAFETY: only the first `chain_count` entries of each are read.
    chain: [max_inlined]Inlined = undefined,
    /// The bodies of the inlined words. The rewrite holds a reference to
    /// each body from the moment it is entered, because otherwise only the
    /// fiber's resolution of the word keeps the body alive, and resolving
    /// the body's own words may release that resolution.
    // SAFETY: as `chain`.
    bodies: [max_inlined]*Header = undefined,
    chain_count: usize = 0,
    /// The bodies being inlined now, outermost first. A word that reaches
    /// itself is called rather than inlined again.
    // SAFETY: only the first `inlining_count` entries are read.
    inlining: [max_depth + 1]*Header = undefined,
    inlining_count: usize = 0,
    visited: usize = 0,

    const Value = value.Value;
    const max_operands = 128;
    const max_inlined = 16;
    /// The largest number of pushing forms that can wait for one phrase.
    const max_pending = 16;

    const Mark = struct { count: usize, guard_count: usize, operand_count: usize, chain_count: usize };

    fn mark(self: *const Rewrite) Mark {
        return .{ .count = self.count, .guard_count = self.guard_count, .operand_count = self.operand_count, .chain_count = self.chain_count };
    }

    fn rewind(self: *Rewrite, to: Mark) void {
        self.count = to.count;
        self.guard_count = to.guard_count;
        self.operand_count = to.operand_count;
        for (self.bodies[to.chain_count..self.chain_count]) |held| self.fiber.releases.releaseHeader(held);
        self.chain_count = to.chain_count;
    }

    /// Releases the inlined bodies that the rewrite still holds. That is all
    /// of them, unless `finish` passed them to a record.
    fn deinit(self: *Rewrite) void {
        for (self.bodies[0..self.chain_count]) |held| self.fiber.releases.releaseHeader(held);
        self.chain_count = 0;
    }

    /// Appends one form. Returns false when the flattened list is full.
    fn emit(self: *Rewrite, form: Value, origin: Origin) bool {
        if (self.count == max_flat) return false;
        self.forms[self.count] = form;
        self.origins[self.count] = origin;
        self.count += 1;
        return true;
    }

    /// Appends a lowered operation that the rewrite inserts for the phrase
    /// whose word is at `at`.
    fn operation(self: *Rewrite, name: u32, operand: u32, at: Origin) bool {
        return self.emit(.{ .symbol = .{ .name = name, .link = env.localOperandLink(operand) } }, at);
    }

    /// The context of a list that is being appended.
    const Within = struct {
        /// Whether a list of the same word, from which this list was applied,
        /// has forms after the application.
        continues: bool,
        /// Whether the list's last form is in tail position of the whole
        /// list, through applications and calls only. A tail application at
        /// that position must receive the evaluation's tail authority.
        tail: bool,
        /// The innermost inlined word that the list runs in.
        word: u16,

        fn origin(self: Within, code: *Header, index: usize, length: usize) Origin {
            return .{ .code = code, .index = @intCast(index), .continues = self.continues or index + 1 < length, .word = self.word };
        }
    };

    /// A form that pushes a quotation literal and is not yet appended,
    /// because the next word may apply it.
    const Item = struct { form: Value, origin: Origin, literal: *Header };

    const Pending = struct {
        // SAFETY: only the first `count` entries are read.
        items: [max_pending]Item = undefined,
        count: usize = 0,
    };

    /// The locals that a list has bound, where they are known to be
    /// quotation literals. The locals are stored the way the runtime stores
    /// them, with the top value first, so a read counts back from the end.
    const Locals = struct {
        const capacity = 16;
        held: [capacity]?*Header = @splat(null),
        bound: usize = 0,

        fn bind(self: *Locals, count: usize, top: []const ?*Header) void {
            for (0..count) |taken| {
                const position = self.bound + taken;
                if (position < capacity) self.held[position] = if (taken < top.len) top[top.len - 1 - taken] else null;
            }
            self.bound += count;
        }

        fn read(self: *const Locals, index: usize) ?*Header {
            if (index >= self.bound) return null;
            const position = self.bound - 1 - index;
            return if (position < capacity) self.held[position] else null;
        }

        fn drop(self: *Locals, count: usize) void {
            self.bound -= @min(count, self.bound);
        }

        /// Forgets what every local holds. A read counts back from the
        /// newest binding, so code that might leave a local of its own bound
        /// changes which local a read refers to.
        fn forget(self: *Locals) void {
            self.held = @splat(null);
        }
    };

    /// Appends the forms of `code` as it runs at `site`, and flattens each
    /// phrase in it where possible. `prefix` holds the pushing forms that
    /// precede the code, which are the arguments of the call at which a word's
    /// body is inlined. Returns false when a bound was reached, and the caller
    /// must then discard the forms appended so far.
    fn body(self: *Rewrite, code: *Header, prefix: []const Item, site: machine.ExecutionSite, depth: usize, within: Within) error{OutOfMemory}!bool {
        const length: usize = @intCast(code.length());
        self.visited += length;
        if (depth > max_depth or self.visited > max_visited) return false;
        const whole: Value = .{ .list = code };
        const words = self.fiber.environment.localsWords();
        var pending: Pending = .{};
        for (prefix) |item| {
            pending.items[pending.count] = item;
            pending.count += 1;
        }
        const entered = self.count;
        var locals: Locals = .{};
        // The literals just appended. A binding that follows immediately
        // takes them, because nothing has run since they were pushed.
        var top: [max_pending]?*Header = @splat(null);
        var top_count: usize = 0;
        for (0..length) |index| {
            const form = list.atUnchecked(whole, index);
            const origin = within.origin(code, index, length);
            // Only a literal that reaches its word directly is expanded,
            // because any form in between would have used it as a value.
            const pushed: ?*Header = switch (form) {
                .list => |literal| literal,
                .symbol => |reference| pushed: {
                    if (env.isQuoted(reference.link) or reference.name != words.get) break :pushed null;
                    const operand = env.localOperand(reference.link) orelse break :pushed null;
                    break :pushed locals.read(operand);
                },
                else => null,
            };
            if (pushed) |literal| {
                if (pending.count == max_pending and !self.flush(&pending, &top, &top_count)) return false;
                pending.items[pending.count] = .{ .form = form, .origin = origin, .literal = literal };
                pending.count += 1;
                continue;
            }
            const called = form == .symbol and !env.isQuoted(form.symbol.link) and env.localOperand(form.symbol.link) == null;
            // The guard of an inlined word has just checked the publication, so
            // until another form is appended, `swap` still has core's meaning.
            // Exchanging the pending literals has the same result as running it.
            if (called and prefix.len != 0 and self.count == entered and pending.count >= 2 and try self.isSwap(form.symbol)) {
                std.mem.swap(Item, &pending.items[pending.count - 1], &pending.items[pending.count - 2]);
                continue;
            }
            if (called and pending.count != 0) {
                if (try self.phrase(&pending, form.symbol, origin, site, depth, within, index + 1 == length)) |neutral| {
                    if (!neutral) locals.forget();
                    top_count = 0;
                    continue;
                }
            }
            if (!self.flush(&pending, &top, &top_count)) return false;
            if (form == .symbol and !env.isQuoted(form.symbol.link)) if (env.localOperand(form.symbol.link)) |operand| {
                if (form.symbol.name == words.load) locals.bind(operand, top[0..top_count]);
                if (form.symbol.name == words.drop) locals.drop(operand);
            };
            // A word without a summary may leave a local bound.
            if (called and locals.bound != 0 and !try stack_summary.wordHasSummary(self.fiber, form.symbol)) locals.forget();
            top_count = 0;
            if (!self.emit(form, origin)) return false;
        }
        return self.flush(&pending, &top, &top_count);
    }

    fn isSwap(self: *Rewrite, word: value.Symbol) error{OutOfMemory}!bool {
        return switch (try self.fiber.summaryTarget(word)) {
            .builtin => |builtin| prims.shuffle(builtin.primitive) == .swap,
            .none, .source => false,
        };
    }

    /// Appends the pending forms as ordinary values, and records which
    /// literals they left on top.
    fn flush(self: *Rewrite, pending: *Pending, top: *[max_pending]?*Header, top_count: *usize) bool {
        for (pending.items[0..pending.count], 0..) |item, index| {
            if (!self.emit(item.form, item.origin)) return false;
            top[index] = item.literal;
        }
        top_count.* = pending.count;
        pending.count = 0;
        return true;
    }

    const Shape = union(enum) {
        apply,
        dip,
        above,
        below,
        /// The given number of quotations, each a separate form.
        cleave: usize,
        spread: usize,
        /// A test and two branches, each a separate form.
        tested_branch,
        /// One literal list of quotations.
        cleave_list,
        spread_list,
    };

    /// Flattens the phrase of `word`, which follows the pending forms. The
    /// function appends the pending forms that the word does not apply, then
    /// the guard and the expansion, and then empties `pending`. Returns null
    /// when the phrase stays as written, in which case nothing is appended and
    /// `pending` is unchanged. Otherwise returns whether the phrase is known to
    /// leave no local bound.
    fn phrase(
        self: *Rewrite,
        pending: *Pending,
        word: value.Symbol,
        at: Origin,
        site: machine.ExecutionSite,
        depth: usize,
        within: Within,
        ends_list: bool,
    ) error{OutOfMemory}!?bool {
        const last = within.tail and ends_list;
        const shape: Shape = switch (try self.fiber.summaryTarget(word)) {
            .none => return null,
            .source => |source| return self.inline_(pending, word, at, site, depth, last, source),
            .builtin => |builtin| switch (combinators.flow(builtin.primitive)) {
                .apply => .apply,
                .dip => .dip,
                .cleave => |count| .{ .cleave = count },
                .spread => |count| .{ .spread = count },
                .measured => |placement| switch (placement) {
                    .above => Shape.above,
                    .below => Shape.below,
                },
                .tested_branch => .tested_branch,
                .branch => return null,
                .declared => if (combinators.listSharing(builtin.primitive)) |sharing| switch (sharing) {
                    .cleave => Shape.cleave_list,
                    .spread => Shape.spread_list,
                } else return null,
            },
        };
        // The forms that push the phrase's operands: either its quotations,
        // or the one list that holds them.
        const operand_forms: usize = switch (shape) {
            .apply, .dip, .above, .below, .cleave_list, .spread_list => 1,
            .cleave, .spread => |count| count,
            .tested_branch => 3,
        };
        if (pending.count < operand_forms) return null;
        const start = self.mark();
        const kept = pending.count - operand_forms;
        const applied = pending.items[kept..pending.count];
        const words = self.fiber.environment.localsWords();
        // A quotation with a summary leaves no local bound. `dip` holds its
        // protected value in a local across its quotation, so `dip` needs that
        // guarantee. A cleave or a spread already has it for every quotation.
        // A measured word and an `if` need to know what their quotation or
        // test consumes, and a summary states that before the quotation runs.
        // An `if` holds a local across its test, so it needs the guarantee too,
        // but its branches may leave a local bound.
        const applied_summary: ?stack_summary.Summary = switch (shape) {
            .apply, .dip, .above, .below, .tested_branch => try counted(self.fiber, applied[0].literal),
            .cleave, .spread, .cleave_list, .spread_list => null,
        };
        const neutral = switch (shape) {
            .apply, .dip, .above, .below => applied_summary != null,
            .cleave, .spread, .cleave_list, .spread_list => true,
            .tested_branch => false,
        };
        if (shape == .tested_branch) {
            const summary = applied_summary orelse return null;
            if (summary.produced != 1) return null;
        } else if (shape != .apply and !neutral) return null;
        // A quotation applied as a value binds its locals outside any word's
        // body, and a quotation that is short of values fails as such a
        // quotation. If it ran in place, it would be part of the body that
        // the list belongs to. Therefore the guard must ensure that it is never short
        // of values, using its summary. Without a summary, it is not
        // flattened.
        const binds = switch (shape) {
            .apply, .dip => bindsLocals(self.fiber, applied[0].literal),
            .above, .below, .cleave, .spread, .cleave_list, .spread_list, .tested_branch => false,
        };
        if (binds and applied_summary == null) return null;
        const bound_inputs: usize = if (binds) applied_summary.?.consumed else 0;
        const expanded = expanded: {
            for (pending.items[0..kept]) |item| {
                if (!self.emit(item.form, item.origin)) break :expanded false;
            }
            const row = self.guard(at, applied) orelse break :expanded false;
            const after_guard = self.count;
            const inside: Within = .{ .continues = at.continues, .tail = false, .word = within.word };
            const needed: usize = switch (shape) {
                .apply => apply: {
                    if (!try self.body(applied[0].literal, &.{}, site, depth + 1, .{ .continues = at.continues, .tail = last, .word = within.word })) break :expanded false;
                    break :apply bound_inputs;
                },
                // Bind the protected value, run the quotation on the values
                // beneath it, and push the protected value back.
                .dip => dip: {
                    if (!self.operation(words.load, 1, at)) break :expanded false;
                    if (!try self.body(applied[0].literal, &.{}, site, depth + 1, inside)) break :expanded false;
                    if (!self.operation(words.get, 0, at)) break :expanded false;
                    if (!self.operation(words.drop, 1, at)) break :expanded false;
                    break :dip 1 + bound_inputs;
                },
                // Bind the values that the quotation consumes, run it over a
                // copy, and push the originals back above or below its results.
                // The count comes from the summary, so the publication is
                // checked after the quotation has run, as a cleave checks it.
                .above, .below => measured: {
                    const consumed = applied_summary.?.consumed;
                    if (consumed != 0 and !self.operation(words.load, consumed, at)) break :expanded false;
                    if (shape == .below) for (0..consumed) |local| {
                        if (!self.operation(words.get, @intCast(local), at)) break :expanded false;
                    };
                    for (0..consumed) |local| {
                        if (!self.operation(words.get, @intCast(local), at)) break :expanded false;
                    }
                    if (!try self.body(applied[0].literal, &.{}, site, depth + 1, inside)) break :expanded false;
                    if (!self.operation(words.recheck, 0, at)) break :expanded false;
                    if (shape == .above) for (0..consumed) |local| {
                        if (!self.operation(words.get, @intCast(local), at)) break :expanded false;
                    };
                    if (consumed != 0 and !self.operation(words.drop, consumed, at)) break :expanded false;
                    break :measured consumed;
                },
                // Run the test on copies of its inputs, and then call the branch
                // that it chose. The branch is called rather than expanded, so
                // a call in tail position remains a tail call. The test is
                // never in tail position, because the evaluation goes on to
                // make that call.
                .tested_branch => tested: {
                    const consumed = applied_summary.?.consumed;
                    if (!self.operation(words.@"test", consumed, at)) break :expanded false;
                    if (!try self.body(applied[0].literal, &.{}, site, depth + 1, .{ .continues = true, .tail = false, .word = within.word })) break :expanded false;
                    if (!self.operation(words.choose, @intCast(row), at)) break :expanded false;
                    break :tested consumed;
                },
                .cleave, .spread, .cleave_list, .spread_list => counted: {
                    var quotations: Quotations = .{};
                    switch (shape) {
                        .cleave, .spread => for (applied) |item| quotations.add(item.literal),
                        .cleave_list, .spread_list => {
                            const held: Value = .{ .list = applied[0].literal };
                            const count: usize = @intCast(held.list.length());
                            if (count == 0 or count > combinators.max_counted) break :expanded false;
                            for (0..count) |index| switch (list.atUnchecked(held, index)) {
                                .list => |quotation| quotations.add(quotation),
                                else => break :expanded false,
                            };
                        },
                        .apply, .dip, .above, .below, .tested_branch => unreachable,
                    }
                    for (quotations.items[0..quotations.count], 0..) |quotation, index| {
                        const summary = try counted(self.fiber, quotation) orelse break :expanded false;
                        quotations.consumed[index] = summary.consumed;
                        quotations.produced[index] = summary.produced;
                    }
                    break :counted switch (shape) {
                        .cleave, .cleave_list => try self.cleave(&quotations, site, depth, at, inside),
                        .spread, .spread_list => try self.spread(&quotations, site, depth, at, inside),
                        .apply, .dip, .above, .below, .tested_branch => unreachable,
                    } orelse break :expanded false;
                },
            };
            self.guards[row].needed = @intCast(needed);
            self.guards[row].held = shape == .tested_branch;
            self.guards[row].tail = shape == .apply and last;
            self.guards[row].skip = @intCast(self.count - after_guard);
            self.guards[row].word = word;
            break :expanded true;
        };
        if (!expanded) {
            // A bound was reached, so the phrase stays as written.
            self.rewind(start);
            return null;
        }
        pending.count = 0;
        return neutral;
    }

    /// Whether a list binds locals itself, as opposed to the quotations in
    /// it.
    fn bindsLocals(fiber: *Fiber, code: *Header) bool {
        // A list that is too long to examine is assumed to bind locals.
        if (code.length() > max_forms) return true;
        const load = fiber.environment.localsWords().load;
        const whole: Value = .{ .list = code };
        for (0..@intCast(code.length())) |index| switch (list.atUnchecked(whole, index)) {
            .symbol => |reference| if (reference.name == load and !env.isQuoted(reference.link) and env.localOperand(reference.link) != null) return true,
            else => {},
        };
        return false;
    }

    /// Appends a guard for the phrase whose word is at `at` and whose
    /// operands `applied` pushes. Returns the guard's row, which the caller
    /// fills in once the expansion is known, or null when a bound is reached.
    fn guard(self: *Rewrite, at: Origin, applied: []const Item) ?usize {
        if (self.guard_count == max_guards or applied.len > max_operands - self.operand_count) return null;
        const row = self.guard_count;
        self.guard_count += 1;
        // SAFETY: the caller fills in the rest before the row is used.
        self.guards[row] = .{
            .needed = 0,
            .tail = false,
            .skip = 0,
            .operands_start = @intCast(self.operand_count),
            .operands_len = @intCast(applied.len),
            .word = undefined,
        };
        for (applied) |item| {
            self.operands[self.operand_count] = item.form;
            self.operand_count += 1;
        }
        if (!self.operation(self.fiber.environment.localsWords().guard, @intCast(row), at)) return null;
        return row;
    }

    /// Puts a source word's body in place of a call to it, with the pending
    /// forms as the arguments that the body starts on. Running the body in
    /// place must be indistinguishable from the call, so the call must meet
    /// four conditions:
    ///
    /// 1. The body runs in the same execution site as the caller.
    /// 2. The word is reported as itself.
    /// 3. The word does not reach itself.
    /// 4. The word's only binding of locals is its first form, where the guard
    ///    can replace the word's own check of its arity.
    fn inline_(
        self: *Rewrite,
        pending: *Pending,
        word: value.Symbol,
        at: Origin,
        site: machine.ExecutionSite,
        depth: usize,
        last: bool,
        source: machine.SummaryTarget.Source,
    ) error{OutOfMemory}!?bool {
        if (source.root) |root| if (root.id != site) return null;
        if (source.attribution != .own) return null;
        // A qualified word may have to be loaded at the point where it is
        // called.
        if (std.mem.indexOfScalar(u8, intern.get(word.name), '.') != null) return null;
        const length: usize = @intCast(source.code.length());
        if (length == 0 or length > max_forms) return null;
        if (self.chain_count == max_inlined or self.inlining_count == self.inlining.len) return null;
        for (self.inlining[0..self.inlining_count]) |running| if (running == source.code) return null;
        const words = self.fiber.environment.localsWords();
        const whole: Value = .{ .list = source.code };
        var opening: usize = 0;
        for (0..length) |index| switch (list.atUnchecked(whole, index)) {
            .symbol => |reference| if (!env.isQuoted(reference.link) and reference.name == words.load) {
                const operand = env.localOperand(reference.link) orelse continue;
                if (index != 0) return null;
                opening = operand;
            },
            else => {},
        };
        const start = self.mark();
        const arguments = pending.items[0..pending.count];
        const entered = self.chain_count;
        const expanded = expanded: {
            const row = self.guard(at, arguments) orelse break :expanded false;
            const after_guard = self.count;
            self.chain[entered] = .{
                .word = source.trace_word,
                .attribution = source.attribution,
                .code = at.code,
                .index = at.index,
                .outer = at.word,
                .call_continues = at.continues,
            };
            heap.incRef(source.code);
            self.bodies[entered] = source.code;
            self.chain_count += 1;
            self.inlining[self.inlining_count] = source.code;
            self.inlining_count += 1;
            defer self.inlining_count -= 1;
            if (!try self.body(source.code, arguments, site, depth + 1, .{ .continues = false, .tail = last, .word = @intCast(entered) })) break :expanded false;
            // The arguments are pushed inside the expansion, so beneath the
            // guard the opening binding needs only the values that the
            // arguments do not supply.
            self.guards[row].needed = @intCast(opening -| arguments.len);
            self.guards[row].tail = last;
            self.guards[row].skip = @intCast(self.count - after_guard);
            self.guards[row].word = word;
            break :expanded true;
        };
        if (!expanded) {
            self.rewind(start);
            return null;
        }
        pending.count = 0;
        // The word's summary decides whether the word leaves a local bound.
        return try stack_summary.wordHasSummary(self.fiber, word);
    }

    /// The quotations of a cleave or a spread, with what each one consumes
    /// and leaves according to its summary.
    const Quotations = struct {
        // SAFETY: only the first `count` of each are read.
        items: [combinators.max_counted]*Header = undefined,
        // SAFETY: as `items`.
        consumed: [combinators.max_counted]u32 = undefined,
        // SAFETY: as `items`.
        produced: [combinators.max_counted]u32 = undefined,
        count: usize = 0,

        fn add(self: *Quotations, quotation: *Header) void {
            self.items[self.count] = quotation;
            self.count += 1;
        }
    };

    /// Appends the expansion of a cleave. The expansion first binds the
    /// largest number of values that any quotation consumes. Then, for each
    /// quotation, it pushes the quotation's own inputs from the locals, runs
    /// the quotation on them, and checks the publication. Returns the number
    /// of values bound, or null when a bound is reached.
    fn cleave(self: *Rewrite, quotations: *const Quotations, site: machine.ExecutionSite, depth: usize, at: Origin, inside: Within) error{OutOfMemory}!?usize {
        const words = self.fiber.environment.localsWords();
        var bound: u32 = 0;
        for (quotations.consumed[0..quotations.count]) |consumed| bound = @max(bound, consumed);
        if (bound != 0 and !self.operation(words.load, bound, at)) return null;
        for (quotations.items[0..quotations.count], quotations.consumed[0..quotations.count]) |quotation, consumed| {
            // Local 0 is the deepest value bound, so a quotation's inputs,
            // the top `consumed` of them, are the highest indices.
            for (bound - consumed..bound) |local| {
                if (!self.operation(words.get, @intCast(local), at)) return null;
            }
            if (!try self.body(quotation, &.{}, site, depth + 1, inside)) return null;
            if (!self.operation(words.recheck, 0, at)) return null;
        }
        if (bound != 0 and !self.operation(words.drop, bound, at)) return null;
        return bound;
    }

    /// Appends the expansion of a spread. The last quotation runs first, on
    /// the top of the stack. Before each earlier quotation runs, the results
    /// so far are bound to locals so they are out of its way. At the end, the
    /// results are pushed back in the quotations' order. Returns the number of
    /// values that the quotations consume together, or null when a bound is
    /// reached.
    fn spread(self: *Rewrite, quotations: *const Quotations, site: machine.ExecutionSite, depth: usize, at: Origin, inside: Within) error{OutOfMemory}!?usize {
        const words = self.fiber.environment.localsWords();
        var needed: usize = 0;
        var stashed: u32 = 0;
        var index = quotations.count;
        while (index != 0) {
            index -= 1;
            needed += quotations.consumed[index];
            if (!try self.body(quotations.items[index], &.{}, site, depth + 1, inside)) return null;
            if (!self.operation(words.recheck, 0, at)) return null;
            if (index != 0 and quotations.produced[index] != 0) {
                if (!self.operation(words.load, quotations.produced[index], at)) return null;
                stashed += quotations.produced[index];
            }
        }
        // The values bound last, which are the second quotation's results,
        // have the lowest indices, with the deepest value first.
        for (0..stashed) |local| {
            if (!self.operation(words.get, @intCast(local), at)) return null;
        }
        if (stashed != 0 and !self.operation(words.drop, stashed, at)) return null;
        return needed;
    }

    /// Builds the record: the flattened list, which holds a reference to every
    /// value in it, and the tables that describe it.
    fn finish(self: *Rewrite, original: *Header, site: machine.ExecutionSite, publication: u64) error{OutOfMemory}!*Flattened {
        const allocator = self.fiber.allocator;
        const origins = try allocator.dupe(Origin, self.origins[0..self.count]);
        errdefer allocator.free(origins);
        const guards = try allocator.dupe(Guard, self.guards[0..self.guard_count]);
        errdefer allocator.free(guards);
        const operands = try allocator.dupe(Value, self.operands[0..self.operand_count]);
        errdefer allocator.free(operands);
        const chain = try allocator.dupe(Inlined, self.chain[0..self.chain_count]);
        errdefer allocator.free(chain);
        const bodies = try allocator.dupe(*Header, self.bodies[0..self.chain_count]);
        errdefer allocator.free(bodies);
        const record = try allocator.create(Flattened);
        errdefer allocator.destroy(record);
        var builder = try heap.ListBuilder(.generic_spine).initCode(allocator, self.count, self.count, .none);
        for (self.forms[0..self.count], builder.items()) |form, *target| {
            heap.retainValue(form);
            target.* = form;
        }
        heap.incRef(original);
        // The record takes over the references to the inlined bodies.
        self.chain_count = 0;
        record.* = .{
            .code = builder.finish(),
            .original = original,
            .origins = origins,
            .guards = guards,
            .operands = operands,
            .chain = chain,
            .bodies = bodies,
            .publication = publication,
            .root = site,
        };
        return record;
    }
};
