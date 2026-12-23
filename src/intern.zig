//! String interning. The table is append-only and has a fixed number of hash
//! buckets. Writers take a lock, and readers do not.
//!
//! An interned string lives as long as the process, because the table never
//! frees a spelling. The table also has a fixed capacity (`max_segments`).
//! Therefore code that interns external input can exhaust the table, and
//! after that no reader in the process can intern a new spelling. The table
//! never rehashes its bucket chains.
//!
//! For this reason only three paths intern a spelling that comes from input:
//! reading source (including `parse`), the module loaders, and the `intern`
//! word. Every other conversion from data to a name, such as `symbol`, uses
//! `lookupCursor` and fails for a spelling that is not already interned.
//! Words that decode external bytes produce strings, never symbols. An
//! interned id never leaves the process: persistence and the native ABI
//! transmit spelling bytes, and the receiver interns them.

const std = @import("std");
const poll = @import("poll.zig");
const lexer = @import("lexer.zig");

const entries_per_segment = 256;
const byte_segment_size = 64 * 1024;
const max_segments = 4096;
const bucket_count = 16 * 1024;
const no_entry = std.math.maxInt(u32);

/// An intern id that has been validated as a binding name. Code that
/// publishes a name requires this type. A raw intern id is still used for
/// resolution, but it cannot be passed to code that writes a definition, to
/// the module registry, or to code that writes the environment until it is
/// validated.
pub const BindingName = enum(u32) { _ };
pub const NamespaceName = BindingName;
pub const ModuleName = enum(u32) { _ };
pub const QualifiedName = enum(u64) { _ };

const dotted_module_mask: u32 = @as(u32, 1) << 31;
comptime {
    if (max_segments * entries_per_segment >= dotted_module_mask)
        @compileError("intern ids overlap ModuleName brand metadata");
}

pub fn namespaceId(name: NamespaceName) u32 {
    return @backingInt(name);
}

pub fn bindingId(name: BindingName) u32 {
    return @backingInt(name);
}

pub fn moduleId(name: ModuleName) u32 {
    return @backingInt(name) & ~dotted_module_mask;
}

pub fn qualifiedName(module: ModuleName, binding: BindingName) QualifiedName {
    return @fromBackingInt(@intCast((@as(u64, @backingInt(module)) << 32) | bindingId(binding)));
}

pub fn qualifiedModule(name: QualifiedName) ModuleName {
    return @fromBackingInt(@intCast(@as(u32, @truncate(@backingInt(name) >> 32))));
}

pub fn qualifiedBinding(name: QualifiedName) BindingName {
    return @fromBackingInt(@intCast(@as(u32, @truncate(@backingInt(name)))));
}

/// A word as a diagnostic reports it.
///
/// A plain name is its own spelling. A word defined in a module is stored as
/// a pair: the module name of its image and its own local name. The qualified
/// spelling is never interned. Instead, the code that renders the word joins
/// the two parts, so that calling a module word never has to intern a
/// string.
pub const TraceWord = enum(u64) {
    none = (@as(u64, no_trace_module) << 32) | no_trace_atom,
    _,

    /// The sentinel values for "no module" and "no name". Neither value can
    /// be a real id: a module name's id, including the dotted-name bit
    /// (bit 31), is always smaller, and the table cannot hold this many
    /// entries.
    const no_trace_module: u32 = 0xffff_ffff;
    const no_trace_atom: u32 = 0xffff_ffff;

    pub fn plain(id: u32) TraceWord {
        return @fromBackingInt(@intCast((@as(u64, no_trace_module) << 32) | id));
    }

    pub fn moduleLocal(module: ModuleName, local: BindingName) TraceWord {
        std.debug.assert(@backingInt(module) != no_trace_module);
        return @fromBackingInt(@intCast((@as(u64, @backingInt(module)) << 32) | bindingId(local)));
    }

    /// Returns the unqualified name. For a word defined in a module, this is
    /// the definition's own name, which recognition and idiom matching
    /// compare.
    pub fn atom(self: TraceWord) u32 {
        return @truncate(@backingInt(self));
    }

    pub fn qualified(self: TraceWord) ?QualifiedName {
        const module: u32 = @truncate(@backingInt(self) >> 32);
        if (module == no_trace_module) return null;
        return @fromBackingInt(@intCast(@backingInt(self)));
    }

    /// Returns the module part of a qualified spelling, or null if the word
    /// is a plain name.
    pub fn modulePrefix(self: TraceWord) ?[]const u8 {
        const name = self.qualified() orelse return null;
        return get(moduleId(qualifiedModule(name)));
    }

    /// The bytes that mark an elided rendering. A bracket is a reader
    /// delimiter, so no single word can contain these bytes. Therefore an
    /// elided spelling can never be read as a shorter name that exists.
    const elision = "[...]";

    /// Writes the spelling that a program would have to type, and returns
    /// it.
    ///
    /// If the name is too long for `buffer`, the start of the name is
    /// replaced with an elision mark. The name is not replaced by its
    /// unqualified part, because two modules may define the same local name.
    /// If it were, a diagnostic message could refer to a *different* word
    /// than the `word` field of the same failure.
    pub fn render(self: TraceWord, buffer: []u8) []const u8 {
        std.debug.assert(self != .none);
        const local = get(self.atom());
        const prefix = self.modulePrefix() orelse return local;
        if (prefix.len + 1 + local.len <= buffer.len) {
            @memcpy(buffer[0..prefix.len], prefix);
            buffer[prefix.len] = '.';
            @memcpy(buffer[prefix.len + 1 ..][0..local.len], local);
            return buffer[0 .. prefix.len + 1 + local.len];
        }
        // The rendering keeps the definition's own name and as much of the
        // module name as fits, so that it still identifies one definition.
        if (elision.len + 1 + local.len > buffer.len) return elision;
        const room = buffer.len - elision.len - 1 - local.len;
        @memcpy(buffer[0..elision.len], elision);
        @memcpy(buffer[elision.len..][0..room], prefix[prefix.len - room ..]);
        buffer[elision.len + room] = '.';
        @memcpy(buffer[elision.len + room + 1 ..][0..local.len], local);
        return buffer[0 .. elision.len + room + 1 + local.len];
    }
};

/// The size of the buffer that a diagnostic uses to spell one qualified word.
/// It equals the message size limit in `machine.EclErr`. Therefore every name
/// that fits in a message at all is rendered in full. A longer name makes the
/// message itself fall back to its own text for names that are too long.
pub const trace_word_bytes = 512;

pub const TraceWordProgress = poll.Progress(u32);
/// Interns the spelling of a trace word. Only code that must produce a
/// symbol *value* uses this cursor. Code that writes bytes uses
/// `TraceWord.render` instead.
pub const TraceWordCursor = struct {
    plain_atom: ?u32,
    qualifier: ?QualifiedCursor = null,

    pub fn init(allocator: std.mem.Allocator, word: TraceWord) error{OutOfMemory}!TraceWordCursor {
        const name = word.qualified() orelse return .{ .plain_atom = word.atom() };
        return .{ .plain_atom = null, .qualifier = try QualifiedCursor.init(allocator, name) };
    }

    pub fn deinit(self: *TraceWordCursor) void {
        if (self.qualifier) |*cursor| cursor.deinit();
        self.* = undefined;
    }

    pub fn advance(self: *TraceWordCursor) error{OutOfMemory}!TraceWordProgress {
        if (self.plain_atom) |id| return .{ .complete = id };
        return switch (try self.qualifier.?.advance()) {
            .pending => .pending,
            .complete => |id| .{ .complete = id },
        };
    }
};

pub const NameError = error{InvalidName};

pub fn namespaceName(id: u32) NameError!NamespaceName {
    _ = process_table.getBytes(id) orelse return error.InvalidName;
    var cursor = NamespaceCursor.init(id);
    return poll.drive(?NamespaceName, &cursor, .{}) orelse error.InvalidName;
}

pub fn internNamespace(bytes: []const u8) error{ OutOfMemory, InvalidName }!NamespaceName {
    const id = try intern(bytes);
    return namespaceName(id);
}

/// Interns `bytes` as a binding name, allowing a reserved name. Only core
/// installation calls this function. See `NamespaceCursor.reserved_ok`.
pub fn internReservedNamespace(bytes: []const u8) error{ OutOfMemory, InvalidName }!NamespaceName {
    const id = try intern(bytes);
    _ = process_table.getBytes(id) orelse return error.InvalidName;
    var cursor = NamespaceCursor.initReserved(id);
    return poll.drive(?NamespaceName, &cursor, .{}) orelse error.InvalidName;
}

pub fn moduleName(id: u32) NameError!ModuleName {
    _ = process_table.getBytes(id) orelse return error.InvalidName;
    var cursor = ModuleNameCursor.init(id);
    return poll.drive(?ModuleName, &cursor, .{}) orelse error.InvalidName;
}

pub fn internModuleName(bytes: []const u8) error{ OutOfMemory, InvalidName }!ModuleName {
    return moduleName(try intern(bytes));
}

const Entry = struct {
    hash: u64,
    byte_segment: u32,
    offset: u32,
    len: u32,
    next: u32,
    /// The kind of word that the spelling is. It is zero until the kind is
    /// decided, and then the `Spelling` tag plus one, which never changes
    /// again. It is stored under the table's mutex after `module` and
    /// `binding`. Because the store uses release ordering, a reader that
    /// loads a nonzero value with acquire ordering also reads those two
    /// fields.
    decided: std.atomic.Value(u8) = .init(0),
    module: u32 = 0,
    binding: u32 = 0,
};

/// The kind of word that a spelling is. The kind depends only on the bytes.
/// It is decided once, when the spelling is interned, before its id is
/// returned.
pub const Spelling = union(enum) {
    /// No dot. The name is looked up in the word's root.
    plain,
    /// `core.` followed by one segment. The name refers to that definition
    /// in core.
    core: BindingName,
    /// A valid module name, a dot, and a valid binding name.
    qualified: struct { module: ModuleName, binding: BindingName },
    /// Contains a dot, but is not one of the forms above.
    malformed,
};

/// Returns the kind of word that `id` is. The kind of every id that an
/// interning cursor returned has been decided, and so has the kind of every
/// part of such a spelling.
pub fn spelling(id: u32) Spelling {
    const found = process_table.entry(id);
    return switch (found.decided.load(.acquire)) {
        0 => unreachable,
        1 => .plain,
        2 => .{ .core = @fromBackingInt(found.binding) },
        3 => .{ .qualified = .{ .module = @fromBackingInt(found.module), .binding = @fromBackingInt(found.binding) } },
        else => .malformed,
    };
}

const EntrySegment = struct {
    entries: [entries_per_segment]Entry,
};

const ByteSegment = struct {
    bytes: []u8,
    used: usize = 0,
};

const AtomicEntrySegment = std.atomic.Value(?*EntrySegment);
const AtomicByteSegment = std.atomic.Value(?*ByteSegment);
const AtomicBucket = std.atomic.Value(u32);

pub const Table = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    buckets: [bucket_count]AtomicBucket = @splat(AtomicBucket.init(no_entry)),
    count: std.atomic.Value(u32) = .init(0),
    entry_segments: [max_segments]AtomicEntrySegment = @splat(AtomicEntrySegment.init(null)),
    byte_segments: [max_segments]AtomicByteSegment = @splat(AtomicByteSegment.init(null)),
    byte_segment_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Table) void {
        for (&self.entry_segments) |*pointer| {
            if (pointer.load(.monotonic)) |segment| self.allocator.destroy(segment);
        }
        for (&self.byte_segments) |*pointer| {
            if (pointer.load(.monotonic)) |segment| {
                self.allocator.free(segment.bytes);
                self.allocator.destroy(segment);
            }
        }
        self.* = undefined;
    }

    pub fn internBytes(self: *Table, bytes: []const u8) error{OutOfMemory}!u32 {
        var cursor = self.internCursor(bytes);
        return poll.driveFallible(u32, &cursor, .{});
    }

    /// Returns the entry that `id` identifies. Every field except `decided`
    /// is immutable once the id exists.
    fn entry(self: *const Table, id: u32) *Entry {
        return &self.entry_segments[id / entries_per_segment].load(.acquire).?.entries[id % entries_per_segment];
    }

    pub fn getBytes(self: *const Table, id: u32) ?[]const u8 {
        if (id >= self.count.load(.acquire)) return null;
        const found = self.entry(id);
        const byte_segment = self.byte_segments[found.byte_segment].load(.acquire).?;
        return byte_segment.bytes[found.offset..][0..found.len];
    }

    fn isDecided(self: *const Table, id: u32) bool {
        return self.entry(id).decided.load(.acquire) != 0;
    }

    /// Records the kind of word that `id` is, unless another interner has
    /// already recorded it. The kind depends only on the bytes, so both
    /// interners would store the same value.
    fn decide(self: *Table, id: u32, what: Spelling) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        const found = self.entry(id);
        if (found.decided.load(.monotonic) != 0) return;
        switch (what) {
            .plain, .malformed => {},
            .core => |binding| found.binding = bindingId(binding),
            .qualified => |parts| {
                found.module = @backingInt(parts.module);
                found.binding = bindingId(parts.binding);
            },
        }
        found.decided.store(@as(u8, @backingInt(what)) + 1, .release);
    }

    pub const LookupProgress = poll.Progress(?u32);
    pub const LookupCursor = struct {
        table: *const Table,
        bytes: []const u8,
        hasher: std.hash.Wyhash = std.hash.Wyhash.init(0),
        hash_index: usize = 0,
        hash: ?u64 = null,
        /// Whether the lookup also returns an entry whose kind is not yet
        /// decided.
        any: bool = false,
        entry_id: u32 = no_entry,
        initial_head: u32 = no_entry,
        compare_index: usize = 0,
        entry_loaded: bool = false,

        pub fn advance(self: *LookupCursor) LookupProgress {
            if (self.hash == null) {
                const end = @min(self.hash_index + 256, self.bytes.len);
                self.hasher.update(self.bytes[self.hash_index..end]);
                self.hash_index = end;
                if (end != self.bytes.len) return .pending;
                const hash = self.hasher.final();
                self.hash = hash;
                self.entry_id = self.table.buckets[bucketIndex(hash)].load(.acquire);
                self.initial_head = self.entry_id;
                return .pending;
            }
            if (self.entry_id == no_entry) return .{ .complete = null };
            const candidate = self.table.entry(self.entry_id);
            if (!self.entry_loaded) {
                self.entry_loaded = true;
                self.compare_index = 0;
                if (candidate.hash != self.hash.? or candidate.len != self.bytes.len) {
                    self.entry_id = candidate.next;
                    self.entry_loaded = false;
                }
                return .pending;
            }
            const stored = self.table.getBytes(self.entry_id).?;
            const end = @min(self.compare_index + 256, self.bytes.len);
            if (!std.mem.eql(u8, self.bytes[self.compare_index..end], stored[self.compare_index..end])) {
                self.entry_id = candidate.next;
                self.entry_loaded = false;
                return .pending;
            }
            self.compare_index = end;
            if (end != self.bytes.len) return .pending;
            // If an interning was abandoned before the entry's kind was
            // decided, the entry is not a symbol yet. Only an interning cursor
            // returns such an entry.
            if (!self.any and candidate.decided.load(.acquire) == 0) return .{ .complete = null };
            return .{ .complete = self.entry_id };
        }
    };
    pub fn lookupCursor(self: *const Table, bytes: []const u8) LookupCursor {
        return .{ .table = self, .bytes = bytes };
    }

    pub const InternProgress = poll.Progress(u32);

    /// Finds or appends the entry for `bytes`, without deciding its kind.
    const EntryCursor = struct {
        table: *Table,
        bytes: []const u8,
        lookup: LookupCursor,
        reservation: ?Reservation = null,
        copy_index: usize = 0,
        phase: enum { lookup, reserve, copy, recheck, commit, complete } = .lookup,

        fn init(table: *Table, bytes: []const u8) EntryCursor {
            return .{ .table = table, .bytes = bytes, .lookup = .{ .table = table, .bytes = bytes, .any = true } };
        }

        /// Creates a cursor for the `length` bytes at `start` of entry
        /// `whole`. A new entry shares that storage instead of copying it.
        fn initPart(table: *Table, whole: u32, start: usize, length: usize) EntryCursor {
            const stored = table.entry(whole);
            var cursor = EntryCursor.init(table, table.getBytes(whole).?[start..][0..length]);
            cursor.reservation = .{
                .segment = table.byte_segments[stored.byte_segment].load(.acquire).?,
                .segment_index = stored.byte_segment,
                .offset = stored.offset + start,
            };
            return cursor;
        }

        fn advance(self: *EntryCursor) error{OutOfMemory}!InternProgress {
            return switch (self.phase) {
                .lookup, .recheck => switch (self.lookup.advance()) {
                    .pending => .pending,
                    .complete => |maybe_id| result: {
                        if (maybe_id) |id| {
                            self.phase = .complete;
                            break :result .{ .complete = id };
                        }
                        self.phase = if (self.reservation == null) .reserve else .commit;
                        break :result .pending;
                    },
                },
                .reserve => result: {
                    if (self.bytes.len > std.math.maxInt(u32)) return error.OutOfMemory;
                    std.Io.Threaded.mutexLockUncancelable(&self.table.mutex);
                    defer std.Io.Threaded.mutexUnlock(&self.table.mutex);
                    const reservation = try self.table.reserveSpace(self.bytes.len);
                    reservation.segment.used += self.bytes.len;
                    self.reservation = reservation;
                    self.phase = .copy;
                    break :result .pending;
                },
                .copy => result: {
                    const reservation = self.reservation.?;
                    const destination = reservation.segment.bytes[reservation.offset..][0..self.bytes.len];
                    const end = @min(self.copy_index + 256, self.bytes.len);
                    @memcpy(destination[self.copy_index..end], self.bytes[self.copy_index..end]);
                    self.copy_index = end;
                    if (end == self.bytes.len) {
                        self.lookup = .{ .table = self.table, .bytes = self.bytes, .any = true };
                        self.phase = .recheck;
                    }
                    break :result .pending;
                },
                .commit => result: {
                    std.Io.Threaded.mutexLockUncancelable(&self.table.mutex);
                    defer std.Io.Threaded.mutexUnlock(&self.table.mutex);
                    const hash = self.lookup.hash.?;
                    const bucket = bucketIndex(hash);
                    if (self.table.buckets[bucket].load(.acquire) != self.lookup.initial_head) {
                        self.lookup = .{ .table = self.table, .bytes = self.bytes, .any = true };
                        self.phase = .recheck;
                        break :result .pending;
                    }
                    const id = self.table.count.load(.monotonic);
                    const segment_index: usize = id / entries_per_segment;
                    if (segment_index >= max_segments) return error.OutOfMemory;
                    const entry_segment = try self.table.ensureEntrySegment(segment_index);
                    const reservation = self.reservation.?;
                    entry_segment.entries[id % entries_per_segment] = .{
                        .hash = hash,
                        .byte_segment = @intCast(reservation.segment_index),
                        .offset = @intCast(reservation.offset),
                        .len = @intCast(self.bytes.len),
                        .next = self.table.buckets[bucket].load(.monotonic),
                    };
                    self.table.count.store(id + 1, .release);
                    self.table.buckets[bucket].store(id, .release);
                    self.phase = .complete;
                    break :result .{ .complete = id };
                },
                .complete => unreachable,
            };
        }
    };

    /// Decides the kind of entry `target`, and also the kind of every dotted
    /// prefix of its spelling and of every segment, shortest first. A
    /// spelling is decided only after its parts, so the parts of a decided
    /// spelling are always decided. A prefix or segment shares the target's
    /// stored bytes. For a spelling with `d` dots whose prefixes are new, the
    /// cursor reads the bytes `d` times.
    const SpellingCursor = struct {
        table: *Table,
        target: u32,
        bytes: []const u8,
        phase: enum { scan, extent, prefix, level, segment, module, binding } = .scan,
        index: usize = 0,
        dotted: bool = false,
        /// The start and end of the segment being decided.
        start: usize = 0,
        end: usize = 0,
        /// The entry of the prefix before that segment, and the entry of the
        /// prefix that the segment ends.
        previous: u32 = no_entry,
        current: u32 = no_entry,
        segment: u32 = no_entry,
        module: ?ModuleName = null,
        work: union(enum) {
            none,
            entry: EntryCursor,
            module: ModuleNameCursor,
            binding: NamespaceCursor,
        } = .none,

        fn init(table: *Table, target: u32) SpellingCursor {
            return .{ .table = table, .target = target, .bytes = table.getBytes(target).? };
        }

        /// Records the kind of the current prefix and moves to the next
        /// prefix.
        fn settle(self: *SpellingCursor, what: Spelling) poll.Progress(void) {
            self.table.decide(self.current, what);
            return self.next();
        }

        fn next(self: *SpellingCursor) poll.Progress(void) {
            if (self.end == self.bytes.len) return .complete;
            self.previous = self.current;
            self.start = self.end + 1;
            self.index = self.start;
            self.phase = .extent;
            return .pending;
        }

        fn advance(self: *SpellingCursor) error{OutOfMemory}!poll.Progress(void) {
            switch (self.phase) {
                // One pass decides the two common cases: no dot, and a dot
                // with an empty segment on either side.
                .scan => {
                    const stop = @min(self.index + 256, self.bytes.len);
                    for (self.bytes[self.index..stop], self.index..) |byte, at| if (byte == '.') {
                        self.dotted = true;
                        if (at == self.start or at + 1 == self.bytes.len) {
                            self.table.decide(self.target, .malformed);
                            return .complete;
                        }
                        self.start = at + 1;
                    };
                    self.index = stop;
                    if (stop != self.bytes.len) return .pending;
                    if (!self.dotted) {
                        self.table.decide(self.target, .plain);
                        return .complete;
                    }
                    self.start = 0;
                    self.index = 0;
                    self.phase = .extent;
                    return .pending;
                },
                .extent => {
                    const stop = @min(self.index + 256, self.bytes.len);
                    const dot = std.mem.indexOfScalarPos(u8, self.bytes[0..stop], self.index, '.');
                    self.index = dot orelse stop;
                    if (dot == null and stop != self.bytes.len) return .pending;
                    self.end = self.index;
                    if (self.end == self.bytes.len) {
                        self.current = self.target;
                        self.phase = .level;
                    } else {
                        self.work = .{ .entry = .initPart(self.table, self.target, 0, self.end) };
                        self.phase = .prefix;
                    }
                    return .pending;
                },
                .prefix => switch (try self.work.entry.advance()) {
                    .pending => return .pending,
                    .complete => |id| {
                        self.current = id;
                        self.phase = .level;
                        return .pending;
                    },
                },
                .level => {
                    if (self.table.isDecided(self.current)) return self.next();
                    if (self.previous == no_entry) return self.settle(.plain);
                    self.work = .{ .entry = .initPart(self.table, self.target, self.start, self.end - self.start) };
                    self.phase = .segment;
                    return .pending;
                },
                .segment => switch (try self.work.entry.advance()) {
                    .pending => return .pending,
                    .complete => |id| {
                        self.segment = id;
                        self.table.decide(id, .plain);
                        // `core` is the core root, not a registered module.
                        if (isReservedRegistryBytes(self.bytes[0 .. self.start - 1]))
                            return self.settle(.{ .core = @fromBackingInt(id) });
                        self.work = .{ .module = .of(self.previous, self.bytes[0 .. self.start - 1]) };
                        self.phase = .module;
                        return .pending;
                    },
                },
                .module => switch (self.work.module.advance()) {
                    .pending => return .pending,
                    .complete => |maybe_module| {
                        self.module = maybe_module orelse return self.settle(.malformed);
                        self.work = .{ .binding = .of(self.segment, self.bytes[self.start..self.end]) };
                        self.phase = .binding;
                        return .pending;
                    },
                },
                .binding => switch (self.work.binding.advance()) {
                    .pending => return .pending,
                    .complete => |maybe_binding| {
                        const binding = maybe_binding orelse return self.settle(.malformed);
                        return self.settle(.{ .qualified = .{ .module = self.module.?, .binding = binding } });
                    },
                },
            }
        }
    };

    /// Finds or appends the entry for `bytes`, and decides its kind before
    /// returning its id.
    pub const InternCursor = struct {
        found: EntryCursor,
        spelling: ?SpellingCursor = null,

        pub fn advance(self: *InternCursor) error{OutOfMemory}!InternProgress {
            if (self.spelling) |*deciding| return switch (try deciding.advance()) {
                .pending => .pending,
                .complete => .{ .complete = deciding.target },
            };
            switch (try self.found.advance()) {
                .pending => {},
                .complete => |id| {
                    if (self.found.table.isDecided(id)) return .{ .complete = id };
                    self.spelling = .init(self.found.table, id);
                },
            }
            return .pending;
        }
    };
    pub fn internCursor(self: *Table, bytes: []const u8) InternCursor {
        return .{ .found = .init(self, bytes) };
    }

    fn ensureEntrySegment(
        self: *Table,
        segment_index: usize,
    ) error{OutOfMemory}!*EntrySegment {
        if (self.entry_segments[segment_index].load(.monotonic)) |segment| return segment;
        const segment = try self.allocator.create(EntrySegment);
        // SAFETY: each entry is initialized before `count` is advanced past
        // its id.
        segment.* = .{ .entries = undefined };
        self.entry_segments[segment_index].store(segment, .monotonic);
        return segment;
    }

    const Reservation = struct {
        segment: *ByteSegment,
        segment_index: usize,
        offset: usize,
    };

    fn reserveSpace(self: *Table, length: usize) error{OutOfMemory}!Reservation {
        var segment_index = if (self.byte_segment_count == 0)
            0
        else
            self.byte_segment_count - 1;
        const segment: *ByteSegment = blk: {
            if (self.byte_segment_count == 0 or
                self.byte_segments[segment_index].load(.monotonic).?.bytes.len -
                    self.byte_segments[segment_index].load(.monotonic).?.used < length)
            {
                if (self.byte_segment_count == max_segments) return error.OutOfMemory;
                segment_index = self.byte_segment_count;
                const created = try self.allocator.create(ByteSegment);
                errdefer self.allocator.destroy(created);
                created.* = .{
                    .bytes = try self.allocator.alloc(u8, @max(byte_segment_size, length)),
                };
                self.byte_segments[segment_index].store(created, .monotonic);
                self.byte_segment_count += 1;
                break :blk created;
            }
            break :blk self.byte_segments[segment_index].load(.monotonic).?;
        };

        return .{
            .segment = segment,
            .segment_index = segment_index,
            .offset = segment.used,
        };
    }
};

fn bucketIndex(hash: u64) usize {
    return @as(usize, @truncate(hash)) & (bucket_count - 1);
}

var process_table = Table.init(std.heap.smp_allocator);

pub fn intern(bytes: []const u8) error{OutOfMemory}!u32 {
    return process_table.internBytes(bytes);
}

pub const InternLookupCursor = Table.LookupCursor;
pub fn lookupCursor(bytes: []const u8) InternLookupCursor {
    return process_table.lookupCursor(bytes);
}

pub const InternInsertionCursor = Table.InternCursor;
pub fn insertionCursor(bytes: []const u8) InternInsertionCursor {
    return process_table.internCursor(bytes);
}

pub const QualifiedProgress = poll.Progress(u32);
pub const QualifiedCursor = struct {
    allocator: std.mem.Allocator,
    module: []const u8,
    word: []const u8,
    bytes: []u8,
    copy_index: usize = 0,
    inserter: ?InternInsertionCursor = null,
    pub fn init(
        allocator: std.mem.Allocator,
        name: QualifiedName,
    ) error{OutOfMemory}!QualifiedCursor {
        const module_name = qualifiedModule(name);
        const word = qualifiedBinding(name);
        const module = get(moduleId(module_name));
        const word_bytes = get(bindingId(word));
        const separator_end = std.math.add(usize, module.len, 1) catch return error.OutOfMemory;
        const length = std.math.add(usize, separator_end, word_bytes.len) catch return error.OutOfMemory;
        return .{
            .allocator = allocator,
            .module = module,
            .word = word_bytes,
            .bytes = try allocator.alloc(u8, length),
        };
    }
    pub fn deinit(self: *QualifiedCursor) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
    pub fn advance(self: *QualifiedCursor) error{OutOfMemory}!QualifiedProgress {
        if (self.inserter) |*inserter| return switch (try inserter.advance()) {
            .pending => .pending,
            .complete => |id| .{ .complete = id },
        };
        if (self.copy_index != self.bytes.len) {
            if (self.copy_index < self.module.len)
                self.bytes[self.copy_index] = self.module[self.copy_index]
            else if (self.copy_index == self.module.len)
                self.bytes[self.copy_index] = '.'
            else
                self.bytes[self.copy_index] = self.word[self.copy_index - self.module.len - 1];
            self.copy_index += 1;
            return .pending;
        }
        self.inserter = insertionCursor(self.bytes);
        return .pending;
    }
};

pub const DotProgress = poll.Progress(?usize);

pub const LastDotCursor = struct {
    bytes: []const u8,
    index: usize = 0,
    last: ?usize = null,
    pub fn advance(self: *LastDotCursor) DotProgress {
        if (self.index == self.bytes.len) return .{ .complete = self.last };
        if (self.bytes[self.index] == '.') self.last = self.index;
        self.index += 1;
        return .pending;
    }
};
pub fn lastDotCursor(bytes: []const u8) LastDotCursor {
    return .{ .bytes = bytes };
}

pub const NamespaceProgress = poll.Progress(?NamespaceName);
pub const NamespaceCursor = struct {
    id: u32,
    bytes: []const u8,
    lexical: lexer.SymbolCursor,
    /// Whether a reserved name is accepted. The runtime installs the words
    /// that it reserves, and the reservation exists to prevent every other
    /// publisher from using them. Therefore core installation is the only
    /// caller that sets this.
    reserved_ok: bool = false,
    pub fn init(id: u32) NamespaceCursor {
        return of(id, get(id));
    }
    /// Creates a cursor for entry `id` of any table, whose spelling is
    /// `bytes`.
    fn of(id: u32, bytes: []const u8) NamespaceCursor {
        return .{ .id = id, .bytes = bytes, .lexical = .initSpellingSegment(bytes) };
    }
    pub fn initReserved(id: u32) NamespaceCursor {
        var cursor = init(id);
        cursor.reserved_ok = true;
        return cursor;
    }
    pub fn advance(self: *NamespaceCursor) NamespaceProgress {
        if (self.bytes.len == 0 or (!self.reserved_ok and isReservedWordBytes(self.bytes)))
            return .{ .complete = null };
        return switch (self.lexical.advance()) {
            .pending => .pending,
            .complete => |valid| .{ .complete = if (valid) @fromBackingInt(@intCast(self.id)) else null },
        };
    }
};

pub const ModuleNameProgress = poll.Progress(?ModuleName);
pub const ModuleNameCursor = struct {
    id: u32,
    bytes: []const u8,
    lexical: lexer.SymbolCursor,
    index: usize = 0,
    segment_start: usize = 0,
    dotted: bool = false,
    phase: enum { lexical, segments } = .lexical,

    pub fn init(id: u32) ModuleNameCursor {
        return of(id, get(id));
    }
    /// Creates a cursor for entry `id` of any table, whose spelling is
    /// `bytes`.
    fn of(id: u32, bytes: []const u8) ModuleNameCursor {
        // A module name is also used as a registry key and as a path
        // component. Therefore it is checked with the source grammar, which
        // accepts only segments that can be written bare in source, instead
        // of the more permissive spelling grammar (see `lexer.SymbolGrammar`).
        return .{ .id = id, .bytes = bytes, .lexical = .initSource(bytes) };
    }

    pub fn advance(self: *ModuleNameCursor) ModuleNameProgress {
        if (self.phase == .lexical) return switch (self.lexical.advance()) {
            .pending => .pending,
            .complete => |valid| if (!valid)
                .{ .complete = null }
            else result: {
                self.phase = .segments;
                break :result .pending;
            },
        };
        if (self.index == self.bytes.len) {
            const segment = self.bytes[self.segment_start..self.index];
            return .{ .complete = if (segment.len != 0 and !isReservedBytes(segment))
                @fromBackingInt(@intCast(self.id | if (self.dotted) dotted_module_mask else 0))
            else
                null };
        }
        const byte = self.bytes[self.index];
        if (byte == '.') {
            const segment = self.bytes[self.segment_start..self.index];
            if (segment.len == 0 or isReservedBytes(segment)) return .{ .complete = null };
            self.segment_start = self.index + 1;
            self.dotted = true;
        }
        self.index += 1;
        return .pending;
    }
};

pub fn get(id: u32) []const u8 {
    return process_table.getBytes(id) orelse unreachable;
}

/// Whether `name` is the spelling reserved for the core qualifier. `core.dup`
/// refers to `dup` in the core root, so no module or alias may be published
/// under this name. The rule applies to the whole name, not to each segment,
/// so `core.utils` is an ordinary module name.
pub fn isReservedRegistryBytes(name: []const u8) bool {
    return std.mem.eql(u8, name, "core");
}

pub fn isReservedBytes(name: []const u8) bool {
    return std.mem.eql(u8, name, "--") or std.mem.eql(u8, name, ":") or
        std.mem.eql(u8, name, lexer.row_token);
}

/// The three words that the reader lowers locals into. For `|a b|`, the
/// reader emits words that load the declared names, get one name by index,
/// and drop the names at the end.
pub const locals_load = "_ll";
pub const locals_get = "_gl";
pub const locals_drop = "_dl";
/// The four operations that only a flattened list contains: the guard at the
/// start of a flattened phrase, the publication check after a quotation that
/// ran through its summary, and the operations that begin the test of an `if`
/// and choose its branch. No reader emits them, and no flattened list
/// is a value that a program can hold. Therefore an occurrence of one of
/// these words is dispatched only through the operand flag in its link. For
/// this reason the names are not reserved: a word that a program defines as
/// `_fg` is an ordinary word and never reaches these operations.
pub const locals_guard = "_fg";
pub const locals_recheck = "_fc";
pub const locals_test = "_ft";
pub const locals_choose = "_fb";

/// The interned names of the locals operations. No code may publish a
/// definition under the three reserved names (`_ll`, `_gl`, `_dl`), so in
/// every root they can refer only to their core primitives. Therefore a
/// dispatcher that holds these ids may resolve them to those primitives
/// without a lookup.
pub const LocalsWords = struct {
    load: u32,
    get: u32,
    drop: u32,
    guard: u32,
    recheck: u32,
    @"test": u32,
    choose: u32,

    pub fn create() error{OutOfMemory}!LocalsWords {
        return .{
            .load = try intern(locals_load),
            .get = try intern(locals_get),
            .drop = try intern(locals_drop),
            .guard = try intern(locals_guard),
            .recheck = try intern(locals_recheck),
            .@"test" = try intern(locals_test),
            .choose = try intern(locals_choose),
        };
    }
};

/// Whether `name` is a binding name that the language reserves for itself.
/// The three locals words are reserved because the reader emits them into
/// every lowered locals body. Otherwise a session definition of `_gl` would
/// silently change what `|x|` means everywhere.
pub fn isReservedWordBytes(name: []const u8) bool {
    return isReservedBytes(name) or
        std.mem.eql(u8, name, locals_load) or
        std.mem.eql(u8, name, locals_get) or
        std.mem.eql(u8, name, locals_drop);
}
