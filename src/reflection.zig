//! Sorting and output of the interned names that reflection words return,
//! done in bounded steps.
const std = @import("std");
const heap = @import("heap.zig");
const env = @import("env.zig");
const modules = @import("modules.zig");
const list = @import("list.zig");
const intern = @import("intern.zig");
const poll = @import("poll.zig");
const printer = @import("print.zig");
const value = @import("value.zig");

pub const Action = union(enum) {
    bytes: []const u8,
    name: u32,
    /// A word whose spelling may be qualified by the registration through
    /// which it was reached. Rendering writes the two interned names with a
    /// separator rather than interning a third name, because this output is
    /// already a byte stream.
    trace_word: intern.TraceWord,
    value: value.Value,
    /// A documentation string written as prose: quoted, with only the quote
    /// and the backslash escaped, so its line breaks reach the reader intact.
    /// Canonical rendering would spell them `\n`.
    document: value.Value,
};

pub const VisibleNameRoot = union(enum) {
    /// The session's top-level names in one captured view, which the
    /// cursor owns.
    session: modules.View,
    /// The names of a module's current registration, in a view that the
    /// cursor owns.
    image: struct {
        entries: env.NameMap.RawEntryCursor,
        view: modules.View,
    },
    /// Core's names alone.
    core,
};

pub const VisibleNameProgress = poll.StreamProgress(u32);

/// A cursor over a root's own entries: the session's persistent directory, or
/// an image's.
const OwnNames = union(enum) {
    session: modules.SessionNameCursor,
    image: env.NameMap.RawEntryCursor,

    const Entry = struct { key: intern.BindingName, value: env.Entry };

    /// Returns the cursor over the own entries of `root`, or null when the
    /// root has no entries of its own.
    fn init(root: *VisibleNameRoot) ?OwnNames {
        return switch (root.*) {
            .session => |*view| if (view.sessionEntries()) |cursor| .{ .session = cursor } else null,
            .image => |image| .{ .image = image.entries },
            .core => null,
        };
    }

    fn advance(self: *OwnNames) poll.StreamProgress(Entry) {
        return switch (self.*) {
            .session => |*cursor| switch (cursor.advance()) {
                .pending => .pending,
                .complete => .complete,
                .item => |entry| .{ .item = .{ .key = entry.key, .value = entry.value } },
            },
            .image => |*cursor| switch (cursor.advance()) {
                .pending => .pending,
                .complete => .complete,
                .item => |entry| .{ .item = .{ .key = entry.key, .value = entry.value } },
            },
        };
    }
};

/// Releases the registry view that `root` holds.
fn deinitRoot(root: *VisibleNameRoot) void {
    switch (root.*) {
        .session => |*view| view.deinit(),
        .image => |*image| image.view.deinit(),
        .core => {},
    }
}
/// The traversal of public names that reflection and Session completion
/// share. It returns a root's own public names, and then core's.
pub const VisibleNameCursor = struct {
    environment: *env.Env,
    root: VisibleNameRoot,
    own: ?OwnNames,
    core: ?env.CoreMap.RawEntryCursor = null,
    complete: bool = false,

    pub fn init(root: VisibleNameRoot, environment: *env.Env) VisibleNameCursor {
        var cursor: VisibleNameCursor = .{ .environment = environment, .root = root, .own = null };
        cursor.own = OwnNames.init(&cursor.root);
        return cursor;
    }

    pub fn deinit(self: *VisibleNameCursor) void {
        deinitRoot(&self.root);
        self.* = undefined;
    }

    fn publicEntry(entry: anytype) VisibleNameProgress {
        return switch (entry.value) {
            .definition => |definition| publicDefinition(entry.key, definition),
            .alias => |alias| if (alias.visibility == .public)
                .{ .item = intern.bindingId(entry.key) }
            else
                .pending,
        };
    }

    fn publicDefinition(key: intern.BindingName, definition: *env.Definition) VisibleNameProgress {
        return if (definition.visibility == .public) .{ .item = intern.bindingId(key) } else .pending;
    }

    pub fn advance(self: *VisibleNameCursor) VisibleNameProgress {
        if (self.complete) return .complete;
        if (self.own) |*own| switch (own.advance()) {
            .pending => return .pending,
            .item => |entry| return publicEntry(entry),
            .complete => {
                self.own = null;
                return .pending;
            },
        };
        if (self.core == null) self.core = self.environment.coreEntries();
        return switch (self.core.?.advance()) {
            .pending => .pending,
            .item => |entry| publicDefinition(entry.key, entry.value),
            .complete => result: {
                self.complete = true;
                break :result .complete;
            },
        };
    }
};

/// The traversal of every name that a root defines itself, public and
/// private, without core's names. `words` returns these names. For the core
/// root, the root's own names are core's names.
pub const OwnNameCursor = struct {
    root: VisibleNameRoot,
    own: ?OwnNames,
    core: ?env.CoreMap.RawEntryCursor,

    pub fn init(root: VisibleNameRoot, environment: *env.Env) OwnNameCursor {
        var cursor: OwnNameCursor = .{
            .root = root,
            .own = null,
            .core = if (root == .core) environment.coreEntries() else null,
        };
        cursor.own = OwnNames.init(&cursor.root);
        return cursor;
    }

    pub fn deinit(self: *OwnNameCursor) void {
        deinitRoot(&self.root);
        self.* = undefined;
    }

    pub fn advance(self: *OwnNameCursor) VisibleNameProgress {
        const progress: VisibleNameProgress = if (self.own) |*own| switch (own.advance()) {
            .pending => .pending,
            .complete => .complete,
            .item => |entry| .{ .item = intern.bindingId(entry.key) },
        } else if (self.core) |*core| switch (core.advance()) {
            .pending => .pending,
            .complete => .complete,
            .item => |entry| .{ .item = intern.bindingId(entry.key) },
        } else .complete;
        // A finished cursor is not advanced again, so the stream stays
        // complete on every later call.
        if (progress == .complete) {
            self.own = null;
            self.core = null;
        }
        return progress;
    }
};

pub const PlanProgress = poll.Progress(void);
/// The number of characters of documentation written per plan step.
const document_slice: usize = 256;
pub const PlanCursor = struct {
    allocator: std.mem.Allocator,
    actions: []const Action,
    action_index: usize = 0,
    byte_index: usize = 0,
    /// The segment of a qualified spelling that is being written: first the
    /// prefix, then the separator, and then the local name.
    word_part: enum { prefix, separator, local } = .prefix,
    renderer: ?printer.RenderCursor = null,

    pub fn init(allocator: std.mem.Allocator, actions: []const Action) PlanCursor {
        return .{ .allocator = allocator, .actions = actions };
    }
    pub fn deinit(self: *PlanCursor) void {
        if (self.renderer) |*renderer| renderer.deinit();
        self.* = undefined;
    }
    pub fn advance(
        self: *PlanCursor,
        writer: *std.Io.Writer,
        work: *poll.WorkBudget,
    ) (error{OutOfMemory} || std.Io.Writer.Error)!PlanProgress {
        // The renderer charges a step that is passed to it. Spending a unit here
        // first would leave the renderer no budget when the budget is one unit.
        while (true) {
            if (self.renderer) |*renderer| switch (try renderer.advance(writer, work)) {
                .pending => return .pending,
                .complete => {
                    renderer.deinit();
                    self.renderer = null;
                    self.action_index += 1;
                    continue;
                },
            };
            if (self.action_index == self.actions.len) return .complete;
            if (!work.spend()) return .pending;
            switch (self.actions[self.action_index]) {
                .value => |item| self.renderer = try .init(self.allocator, item),
                .bytes => |bytes| try self.writeBytes(writer, bytes),
                .name => |name| try self.writeBytes(writer, intern.get(name)),
                .trace_word => |word| try self.writeTraceWord(writer, word),
                .document => |item| try self.writeDocument(writer, item),
            }
        }
    }
    fn writeSegment(
        self: *PlanCursor,
        writer: *std.Io.Writer,
        bytes: []const u8,
    ) std.Io.Writer.Error!bool {
        const end = @min(self.byte_index + 256, bytes.len);
        try writer.writeAll(bytes[self.byte_index..end]);
        self.byte_index = end;
        if (end != bytes.len) return false;
        self.byte_index = 0;
        return true;
    }
    /// Writes a documentation string in bounded slices, with `byte_index`
    /// counting characters. The opening quote is written with the first slice,
    /// and the closing quote with the last.
    fn writeDocument(self: *PlanCursor, writer: *std.Io.Writer, item: value.Value) std.Io.Writer.Error!void {
        const count: usize = @intCast(item.list.length());
        if (self.byte_index == 0) try writer.writeByte('"');
        var written: usize = 0;
        while (self.byte_index < count and written < document_slice) : (written += 1) {
            const codepoint = list.atUnchecked(item, self.byte_index).char;
            switch (codepoint) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                else => {
                    var encoded: [4]u8 = undefined;
                    const length = std.unicode.utf8Encode(@intCast(codepoint), &encoded) catch {
                        try writer.print("\\u{{{x}}}", .{codepoint});
                        self.byte_index += 1;
                        continue;
                    };
                    try writer.writeAll(encoded[0..length]);
                },
            }
            self.byte_index += 1;
        }
        if (self.byte_index == count) {
            try writer.writeByte('"');
            self.byte_index = 0;
            self.action_index += 1;
        }
    }
    fn writeBytes(self: *PlanCursor, writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
        if (try self.writeSegment(writer, bytes)) self.action_index += 1;
    }
    /// Writes a trace word. A qualified spelling is written as three
    /// separate segments: the registration's name, the separator, and the
    /// definition's own name.
    fn writeTraceWord(
        self: *PlanCursor,
        writer: *std.Io.Writer,
        word: intern.TraceWord,
    ) std.Io.Writer.Error!void {
        const local = intern.get(word.atom());
        const prefix = word.modulePrefix() orelse {
            if (try self.writeSegment(writer, local)) self.action_index += 1;
            return;
        };
        switch (self.word_part) {
            .prefix => if (try self.writeSegment(writer, prefix)) {
                self.word_part = .separator;
            },
            .separator => if (try self.writeSegment(writer, ".")) {
                self.word_part = .local;
            },
            .local => if (try self.writeSegment(writer, local)) {
                self.word_part = .prefix;
                self.action_index += 1;
            },
        }
    }
};

pub const OwnedPlanProgress = poll.Progress([]u8);
pub const OwnedPlanCursor = struct {
    allocator: std.mem.Allocator,
    actions: []const Action,
    cursor: PlanCursor,
    phase: enum { count, fill, complete } = .count,
    byte_count: usize = 0,
    output: ?[]u8 = null,
    written: usize = 0,

    pub fn init(allocator: std.mem.Allocator, actions: []const Action) OwnedPlanCursor {
        return .{ .allocator = allocator, .actions = actions, .cursor = .init(allocator, actions) };
    }
    pub fn deinit(self: *OwnedPlanCursor) void {
        self.cursor.deinit();
        if (self.output) |output| self.allocator.free(output);
        self.* = undefined;
    }
    pub fn advance(self: *OwnedPlanCursor, work: *poll.WorkBudget) error{OutOfMemory}!OwnedPlanProgress {
        while (true) switch (self.phase) {
            .count => {
                var buffer: [256]u8 = undefined;
                var counter = std.Io.Writer.Discarding.init(&buffer);
                const progress = self.cursor.advance(&counter.writer, work) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.WriteFailed => unreachable,
                };
                const produced = std.math.cast(usize, counter.fullCount()) orelse return error.OutOfMemory;
                self.byte_count = std.math.add(usize, self.byte_count, produced) catch return error.OutOfMemory;
                if (progress == .pending) return .pending;
                const output = try self.allocator.alloc(u8, self.byte_count);
                self.cursor.deinit();
                self.cursor = .init(self.allocator, self.actions);
                self.output = output;
                self.phase = .fill;
            },
            .fill => {
                var fixed = std.Io.Writer.fixed(self.output.?[self.written..]);
                const progress = self.cursor.advance(&fixed, work) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.WriteFailed => unreachable,
                };
                self.written += fixed.buffered().len;
                if (progress == .pending) return .pending;
                const result = self.output.?;
                self.output = null;
                self.phase = .complete;
                return .{ .complete = result };
            },
            .complete => unreachable,
        };
    }
};

/// A list of output actions. Actions are appended to storage that never
/// moves, then copied once into an allocation of exactly the right size, and
/// then rendered by the shared resumable renderer. Callers never count
/// actions, and never size a fixed buffer by another component's capacity.
pub const ActionPlan = struct {
    pub const owned_disposal: heap.OwnedDisposal = .retire;

    allocator: std.mem.Allocator,
    pending: poll.ChunkList(Action),
    state: State = .building,

    const State = union(enum) {
        building,
        sealed,
        materializing: struct {
            actions: []Action,
            iterator: poll.ChunkList(Action).Iterator,
            index: usize,
        },
        rendering: struct {
            actions: []Action,
            renderer: OwnedPlanCursor,
        },

        fn deinit(self: *State, allocator: std.mem.Allocator) void {
            switch (self.*) {
                .building, .sealed => {},
                .materializing => |materializing| allocator.free(materializing.actions),
                .rendering => |*rendering| {
                    rendering.renderer.deinit();
                    allocator.free(rendering.actions);
                },
            }
        }
    };

    pub fn init(allocator: std.mem.Allocator) ActionPlan {
        return .{ .allocator = allocator, .pending = .init(allocator) };
    }

    pub fn add(self: *ActionPlan, action: Action) error{OutOfMemory}!void {
        std.debug.assert(self.state == .building);
        try self.pending.append(action);
    }

    pub fn count(self: *const ActionPlan) usize {
        return self.pending.count;
    }

    pub fn finish(self: *ActionPlan) void {
        std.debug.assert(self.state == .building);
        self.state = .sealed;
    }

    pub fn advance(self: *ActionPlan, work: *poll.WorkBudget) error{OutOfMemory}!OwnedPlanProgress {
        std.debug.assert(self.state != .building);
        if (self.state == .sealed) {
            const actions = try self.allocator.alloc(Action, self.pending.count);
            self.state = .{ .materializing = .{
                .actions = actions,
                .iterator = self.pending.iterator(),
                .index = 0,
            } };
        }
        while (self.state == .materializing) {
            if (!work.spend()) return .pending;
            const materializing = &self.state.materializing;
            if (materializing.iterator.next()) |action| {
                materializing.actions[materializing.index] = action.*;
                materializing.index += 1;
            } else {
                const actions = materializing.actions;
                self.state = .{ .rendering = .{
                    .actions = actions,
                    .renderer = .init(self.allocator, actions),
                } };
            }
        }
        return switch (self.state) {
            .rendering => |*rendering| rendering.renderer.advance(work),
            .building, .sealed, .materializing => unreachable,
        };
    }

    pub fn deinit(self: *ActionPlan) void {
        self.state.deinit(self.allocator);
        self.pending.deinit();
        self.* = undefined;
    }

    pub fn retire(self: *ActionPlan, releases: *heap.ReleaseDomain) void {
        self.state.deinit(self.allocator);
        self.pending.retire(releases);
    }
};

const NameCompareCursor = struct {
    left: []const u8,
    right: []const u8,
    index: usize = 0,
    fn init(left: u32, right: u32) NameCompareCursor {
        return .{ .left = intern.get(left), .right = intern.get(right) };
    }
    fn advance(self: *NameCompareCursor, work: *poll.WorkBudget) poll.Progress(std.math.Order) {
        const shared = @min(self.left.len, self.right.len);
        const end = self.index + work.take(shared - self.index);
        while (self.index != end) : (self.index += 1) {
            if (self.left[self.index] < self.right[self.index]) return .{ .complete = .lt };
            if (self.left[self.index] > self.right[self.index]) return .{ .complete = .gt };
        }
        if (self.index != shared) return .pending;
        return .{ .complete = std.math.order(self.left.len, self.right.len) };
    }
};

const NameComparator = struct {
    pub const Context = void;
    pub const Cursor = NameCompareCursor;
    pub const Error = error{};

    pub fn init(_: Context, left: u32, right: u32) Cursor {
        return .init(left, right);
    }

    pub fn advance(cursor: *Cursor, work: *poll.WorkBudget) Error!poll.Progress(std.math.Order) {
        return cursor.advance(work);
    }

    pub fn deinit(_: *Cursor) void {}
};

const InternNameMergeSort = poll.MergeSortCursor(u32, NameComparator);
const NameSortProgress = poll.Progress(void);
const NameSortCursor = struct {
    sort: InternNameMergeSort,

    pub fn init(allocator: std.mem.Allocator, names: []u32) error{OutOfMemory}!NameSortCursor {
        return .{ .sort = try .init(allocator, names, {}) };
    }
    pub fn deinit(self: *NameSortCursor) void {
        self.sort.deinit();
        self.* = undefined;
    }
    pub fn advance(self: *NameSortCursor, work: *poll.WorkBudget) NameSortProgress {
        return self.sort.advance(work) catch |err| switch (err) {};
    }
};

/// Sorted, deduplicated names, owned by this value. `storage` keeps the
/// original allocation of exactly the collected size, and `items` returns
/// only the compacted prefix of unique names.
pub const SortedUniqueNames = struct {
    pub const owned_disposal: heap.OwnedDisposal = .deinit;

    storage: []u32,
    unique_len: usize,

    pub fn items(self: *const SortedUniqueNames) []const u32 {
        return self.storage[0..self.unique_len];
    }
    pub fn deinit(self: *SortedUniqueNames, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
        self.* = undefined;
    }
};

pub const SortedUniqueNameProgress = poll.Progress(SortedUniqueNames);

/// The shared processing that reflection applies to names after it
/// collects them: copying them into an allocation of exactly the right
/// size, sorting them lexically, and removing duplicates in place.
pub const SortedUniqueNameCursor = struct {
    allocator: std.mem.Allocator,
    iterator: poll.ChunkList(u32).Iterator,
    storage: ?[]u32,
    phase: enum { materialize, sort, unique, complete } = .materialize,
    index: usize = 0,
    unique_len: usize = 0,
    previous: ?u32 = null,
    sorter: ?NameSortCursor = null,

    pub fn init(
        allocator: std.mem.Allocator,
        found: *const poll.ChunkList(u32),
    ) error{OutOfMemory}!SortedUniqueNameCursor {
        return .{
            .allocator = allocator,
            .iterator = found.iterator(),
            .storage = try allocator.alloc(u32, found.count),
        };
    }
    pub fn deinit(self: *SortedUniqueNameCursor) void {
        if (self.sorter) |*sorter| sorter.deinit();
        if (self.storage) |storage| self.allocator.free(storage);
        self.* = undefined;
    }
    pub fn advance(
        self: *SortedUniqueNameCursor,
        work: *poll.WorkBudget,
    ) error{OutOfMemory}!SortedUniqueNameProgress {
        std.debug.assert(self.phase != .complete);
        while (true) switch (self.phase) {
            .materialize => {
                if (!work.spend()) return .pending;
                if (self.iterator.next()) |name| {
                    self.storage.?[self.index] = name.*;
                    self.index += 1;
                } else {
                    self.sorter = try .init(self.allocator, self.storage.?);
                    self.phase = .sort;
                }
            },
            .sort => switch (self.sorter.?.advance(work)) {
                .pending => return .pending,
                .complete => {
                    self.sorter.?.deinit();
                    self.sorter = null;
                    self.phase = .unique;
                    self.index = 0;
                },
            },
            .unique => {
                if (self.index == self.storage.?.len) {
                    const storage = self.storage.?;
                    const unique_len = self.unique_len;
                    self.storage = null;
                    self.phase = .complete;
                    return .{ .complete = .{
                        .storage = storage,
                        .unique_len = unique_len,
                    } };
                }
                if (!work.spend()) return .pending;
                const name = self.storage.?[self.index];
                self.index += 1;
                if (self.previous != null and self.previous.? == name) continue;
                self.storage.?[self.unique_len] = name;
                self.unique_len += 1;
                self.previous = name;
            },
            .complete => unreachable,
        };
    }
};

test "sorted unique names share one resumable post-collection pipeline" {
    const allocator = std.testing.allocator;
    var found = poll.ChunkList(u32).init(allocator);
    defer found.deinit();
    const alpha = try intern.intern("sorted-alpha");
    const beta = try intern.intern("sorted-beta");
    try found.append(beta);
    try found.append(alpha);
    try found.append(beta);

    var cursor = try SortedUniqueNameCursor.init(allocator, &found);
    defer cursor.deinit();
    var pending: usize = 0;
    var names = while (true) switch (try poll.testing.advanceWithin(&cursor, 1)) {
        .pending => pending += 1,
        .complete => |result| break result,
    };
    defer names.deinit(allocator);

    try std.testing.expect(pending > found.count);
    try std.testing.expectEqualSlices(u32, &.{ alpha, beta }, names.items());
}
