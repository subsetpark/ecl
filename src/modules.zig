//! The module registry of one Session. It publishes snapshots, each of
//! which maps module names to images and holds the session's directory, and
//! it registers each new generation of a module atomically.
const std = @import("std");
const module_search = @import("module_search.zig");
const builtin = @import("builtin");
const env = @import("env.zig");
const value = @import("value.zig");
const heap = @import("heap.zig");
const intern = @import("intern.zig");
const native_module = @import("native_module.zig");
const poll = @import("poll.zig");
const snapshot_api = @import("snapshot.zig");
const list = @import("list.zig");
const kernel_storage = @import("kernel_storage.zig");

/// The immutable metadata of one test declared in a module. The test's body
/// is deliberately not part of this public type: test discovery may show the
/// annotations, but only the protected path that runs a test can obtain the
/// quotation.
pub const ModuleTestMetadata = struct {
    name: intern.BindingName,
    effect: ?env.ValidatedEffect,
    doc: ?*env.DocumentationString,
};

const TestCatalog = struct {
    const Entry = struct {
        name: intern.BindingName,
        body: *env.Quotation,
        effect: ?env.ValidatedEffect,
        doc: ?*env.DocumentationString,
        next: ?*Entry = null,

        fn retain(self: Entry) void {
            heap.incRef(env.quotationHeader(self.body));
            if (self.effect) |effect| effect.retain();
            if (self.doc) |doc| heap.incRef(env.documentationHeader(doc));
        }

        fn retire(self: Entry, releases: *heap.ReleaseDomain) void {
            releases.releaseHeader(env.quotationHeader(self.body));
            if (self.effect) |effect| effect.retire(releases);
            if (self.doc) |doc| releases.releaseHeader(env.documentationHeader(doc));
        }

        fn metadata(self: Entry) ModuleTestMetadata {
            return .{ .name = self.name, .effect = self.effect, .doc = self.doc };
        }
    };

    const Link = union(enum) {
        entry: *Entry,
        branch: *Branch,
    };

    /// A node of a crit-bit index over 32-bit binding name ids. The branch
    /// masks strictly decrease along every path, so a declaration and a
    /// lookup each take at most 32 resumable steps, and the storage is never
    /// resized or rehashed.
    const Branch = struct {
        mask: u32,
        children: [2]?Link,
        next_all: ?*Branch,
    };

    allocator: std.mem.Allocator,
    root: ?Link = null,
    entries_head: ?*Entry = null,
    entries_tail: ?*Entry = null,
    branches: ?*Branch = null,

    fn init(allocator: std.mem.Allocator) TestCatalog {
        return .{ .allocator = allocator };
    }

    const DeclareError = error{ OutOfMemory, DuplicateTest };
    const DeclareProgress = poll.Progress(void);
    const DeclareCursor = struct {
        catalog: *TestCatalog,
        candidate: Entry,
        state: union(enum) {
            lookup: ?Link,
            insertion: struct {
                link: *?Link,
                mask: u32,
            },
            commit: struct {
                link: *?Link,
                mask: ?u32,
            },
        },
        complete: bool = false,

        fn advance(self: *DeclareCursor) DeclareError!DeclareProgress {
            std.debug.assert(!self.complete);
            return switch (self.state) {
                .lookup => |maybe_link| result: {
                    const link = maybe_link orelse {
                        self.state = .{ .commit = .{
                            .link = &self.catalog.root,
                            .mask = null,
                        } };
                        break :result .pending;
                    };
                    switch (link) {
                        .branch => |branch| {
                            self.state = .{ .lookup = branch.children[
                                direction(
                                    self.candidate.name,
                                    branch.mask,
                                )
                            ] };
                            break :result .pending;
                        },
                        .entry => |entry| {
                            if (entry.name == self.candidate.name)
                                return error.DuplicateTest;
                            const difference = rawName(entry.name) ^ rawName(self.candidate.name);
                            self.state = .{ .insertion = .{
                                .link = &self.catalog.root,
                                .mask = std.math.floorPowerOfTwo(u32, difference),
                            } };
                            break :result .pending;
                        },
                    }
                },
                .insertion => |insertion| result: {
                    const link = insertion.link.* orelse unreachable;
                    if (link == .branch and link.branch.mask > insertion.mask) {
                        self.state = .{ .insertion = .{
                            .link = &link.branch.children[
                                direction(
                                    self.candidate.name,
                                    link.branch.mask,
                                )
                            ],
                            .mask = insertion.mask,
                        } };
                        break :result .pending;
                    }
                    self.state = .{ .commit = .{
                        .link = insertion.link,
                        .mask = insertion.mask,
                    } };
                    break :result .pending;
                },
                .commit => |commit| result: {
                    const entry = try self.catalog.allocator.create(Entry);
                    errdefer self.catalog.allocator.destroy(entry);
                    entry.* = self.candidate;
                    if (commit.mask) |mask| {
                        const branch = try self.catalog.allocator.create(Branch);
                        const existing = commit.link.* orelse unreachable;
                        const new_direction = direction(entry.name, mask);
                        branch.* = .{
                            .mask = mask,
                            .children = @splat(null),
                            .next_all = self.catalog.branches,
                        };
                        branch.children[new_direction] = .{ .entry = entry };
                        branch.children[1 - new_direction] = existing;
                        commit.link.* = .{ .branch = branch };
                        self.catalog.branches = branch;
                    } else {
                        std.debug.assert(commit.link.* == null);
                        commit.link.* = .{ .entry = entry };
                    }
                    entry.retain();
                    if (self.catalog.entries_tail) |tail|
                        tail.next = entry
                    else
                        self.catalog.entries_head = entry;
                    self.catalog.entries_tail = entry;
                    self.complete = true;
                    break :result .complete;
                },
            };
        }
    };

    fn rawName(name: intern.BindingName) u32 {
        return @backingInt(name);
    }

    fn direction(name: intern.BindingName, mask: u32) usize {
        return @intFromBool(rawName(name) & mask != 0);
    }

    fn declareCursor(
        self: *TestCatalog,
        name: intern.BindingName,
        body: *env.Quotation,
        effect: ?env.ValidatedEffect,
        doc: ?*env.DocumentationString,
    ) DeclareCursor {
        return .{
            .catalog = self,
            .candidate = .{
                .name = name,
                .body = body,
                .effect = effect,
                .doc = doc,
            },
            .state = .{ .lookup = self.root },
        };
    }

    const NameProgress = poll.StreamProgress(ModuleTestMetadata);
    const NameCursor = struct {
        next: ?*const Entry,

        fn advance(self: *NameCursor) NameProgress {
            const entry = self.next orelse return .complete;
            self.next = entry.next;
            return .{ .item = entry.metadata() };
        }
    };

    const LookupProgress = poll.Progress(?*env.Quotation);
    const LookupCursor = struct {
        current: ?Link,
        name: intern.BindingName,

        fn advance(self: *LookupCursor) LookupProgress {
            const link = self.current orelse return .{ .complete = null };
            return switch (link) {
                .branch => |branch| pending: {
                    self.current = branch.children[direction(self.name, branch.mask)];
                    break :pending .pending;
                },
                .entry => |entry| .{ .complete = if (entry.name == self.name)
                    entry.body
                else
                    null },
            };
        }
    };

    const TeardownCursor = struct {
        catalog: *TestCatalog,
        branches: ?*Branch,
        entries: ?*Entry,

        fn init(catalog: *TestCatalog) TeardownCursor {
            return .{
                .catalog = catalog,
                .branches = catalog.branches,
                .entries = catalog.entries_head,
            };
        }

        fn advance(self: *TeardownCursor, releases: *heap.ReleaseDomain) bool {
            if (self.branches) |branch| {
                self.branches = branch.next_all;
                self.catalog.allocator.destroy(branch);
                return false;
            }
            if (self.entries) |entry| {
                self.entries = entry.next;
                entry.retire(releases);
                self.catalog.allocator.destroy(entry);
                return false;
            }
            self.catalog.root = null;
            self.catalog.entries_head = null;
            self.catalog.entries_tail = null;
            self.catalog.branches = null;
            return true;
        }
    };
};

/// The bounded work of declaring one test. Only the candidate image that a
/// module construction boundary currently owns returns this cursor with a
/// catalog; otherwise the declaration is discarded.
pub const TestDeclarationCursor = struct {
    state: union(enum) {
        discard,
        catalog: TestCatalog.DeclareCursor,
        complete,
    },

    pub const Progress = poll.Progress(void);
    pub const Error = TestCatalog.DeclareError;

    pub fn discard() TestDeclarationCursor {
        return .{ .state = .discard };
    }

    pub fn advance(self: *TestDeclarationCursor) Error!Progress {
        return switch (self.state) {
            .discard => result: {
                self.state = .complete;
                break :result .complete;
            },
            .catalog => |*cursor| cursor.advance(),
            .complete => unreachable,
        };
    }
};

/// One module image: the directory that holds the module's definitions, the
/// root of the module's name, and the registrant that the image is
/// registered under.
///
/// The name is fixed before the construction body runs. While the body
/// runs, definitions and imports are staged. Sealing then turns the staged
/// names into an immutable directory. An image owns one reference to each of
/// its definitions. The snapshots that map the image, and its construction,
/// own the image. A replaced image is retired together with the last
/// snapshot that maps it.
const ModuleImage = struct {
    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    /// The names that the construction body introduced. No other code can
    /// see them yet.
    staging: poll.ChunkStack(StagedName),
    staged_count: usize = 0,
    /// The directory, which is built from the staged names when the image
    /// is sealed. It is null until then.
    names: ?env.NameMap = null,
    /// The module root that code of this generation runs as. It is the root
    /// of the module's name, which the `Env` owns and every generation
    /// shares.
    root: ModuleRoot,
    tests: TestCatalog,
    /// The module's documentation as written. The image owns one reference
    /// to it. Each generation has its own documentation: a reload replaces
    /// the text together with the code, and nothing copies it from one
    /// generation to the next.
    doc: ?*env.DocumentationString = null,
    refs: std.atomic.Value(u32) = .init(1),
    retirement: heap.ReleaseDomain.Retirement = .{},
    retirement_state: union(enum) {
        live,
        tests: TestCatalog.TeardownCursor,
        staging,
        names: env.NameMap.RawEntryCursor,
    } = .live,

    fn create(
        allocator: std.mem.Allocator,
        releases: *heap.ReleaseDomain,
        module: env.ModuleIdentity,
        registrant: Registrant,
    ) error{OutOfMemory}!*ModuleImage {
        const result = try allocator.create(ModuleImage);
        result.* = .{
            .allocator = allocator,
            .releases = releases,
            .staging = .init(allocator),
            .root = .{ .id = module.id, .module = module.name, .registrant = registrant },
            .tests = .init(allocator),
        };
        return result;
    }

    fn retain(self: *ModuleImage) void {
        const old = self.refs.fetchAdd(1, .monotonic);
        std.debug.assert(old != 0 and old != std.math.maxInt(u32));
    }

    fn release(self: *ModuleImage) void {
        const old = self.refs.fetchSub(1, .release);
        std.debug.assert(old != 0);
        if (old != 1) return;
        _ = self.refs.load(.acquire);
        self.retirement_state = .{ .tests = .init(&self.tests) };
        self.releases.retire(self, &self.retirement);
    }

    /// Stages one name. Ownership of `entry` passes to the image on success
    /// and stays with the caller on failure.
    fn stage(self: *ModuleImage, name: intern.BindingName, entry: env.Entry) error{OutOfMemory}!void {
        std.debug.assert(self.names == null);
        try self.staging.push(.{ .name = name, .entry = entry });
        self.staged_count += 1;
    }

    fn moduleName(self: *const ModuleImage) intern.ModuleName {
        return self.root.name();
    }

    pub fn advanceRetirement(
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
        self: *ModuleImage,
    ) bool {
        switch (self.retirement_state) {
            .live => unreachable,
            .tests => |*tests| {
                if (!tests.advance(releases)) return false;
                self.retirement_state = .staging;
                return false;
            },
            .staging => {
                if (self.staging.pop()) |staged| {
                    // This is constant work: a definition that nothing else
                    // holds is queued for its own retirement.
                    staged.entry.release(releases);
                    return false;
                }
                self.staging.deinit();
                if (self.names) |*names| {
                    self.retirement_state = .{ .names = names.rawEntries() };
                    return false;
                }
            },
            .names => |*entries| switch (entries.advance()) {
                .pending => return false,
                .item => |entry| {
                    entry.value.release(releases);
                    return false;
                },
                .complete => self.names.?.deinit(),
            },
        }
        if (self.doc) |doc| releases.releaseHeader(env.documentationHeader(doc));
        allocator.destroy(self);
        return true;
    }
};

/// One name that a construction body introduced. The image owns it until the
/// image is sealed.
const StagedName = struct {
    name: intern.BindingName,
    entry: env.Entry,
};

/// The set of module names that a unit may register, stored in one word:
///
/// - `standard_library`: any name, for the load of an embedded library.
/// - a found file: only the modules that the file declares, for the load of
///   that file.
/// - `ordinary`: any name that is not reserved for the standard library,
///   for all other code.
///
/// A fiber holds the registrant of the unit it is running, and an image
/// records the registrant it was registered under. A found file is stored
/// as its address, which is never zero or one.
pub const Registrant = enum(u64) {
    ordinary = 0,
    standard_library = 1,
    _,

    pub const Kind = union(enum) {
        ordinary,
        standard_library,
        source: *const module_search.Source,
    };

    pub fn source(found: *const module_search.Source) Registrant {
        return @fromBackingInt(@intFromPtr(found));
    }

    pub fn kind(self: Registrant) Kind {
        return switch (self) {
            .ordinary => .ordinary,
            .standard_library => .standard_library,
            _ => .{ .source = @ptrFromInt(@as(usize, @intCast(@backingInt(self)))) },
        };
    }

    /// Returns the found file that this registrant is, or null if it is not
    /// a found file.
    pub fn foundSource(self: Registrant) ?*const module_search.Source {
        return switch (self.kind()) {
            .source => |found| found,
            .ordinary, .standard_library => null,
        };
    }
};

/// Whether an entry is public, so that code outside its module can use
/// it.
pub fn entryIsPublic(entry: env.Entry) bool {
    return switch (entry) {
        .definition => |definition| definition.visibility == .public,
        .alias => |alias| alias.visibility == .public,
    };
}

pub const ModulePublicNameProgress = poll.StreamProgress(u32);
pub const ModulePublicNameCursor = struct {
    entries: env.NameMap.RawEntryCursor,
    pub fn advance(self: *ModulePublicNameCursor) ModulePublicNameProgress {
        return switch (self.entries.advance()) {
            .pending => .pending,
            .complete => .complete,
            .item => |entry| if (entryIsPublic(entry.value))
                .{ .item = intern.bindingId(entry.key) }
            else
                .pending,
        };
    }
};

/// One immutable snapshot of the registry: the map from module names to
/// images, and the session's directory of top-level names. A resolution
/// holds one snapshot and resolves every name in it across scheduler turns,
/// so it never mixes two published states. A snapshot owns one reference to
/// every image and every reference-counted definition that it maps. A
/// retired snapshot releases them as bounded work before it frees itself.
///
/// Each map is persistent: an edit shares every node that it does not
/// change with the snapshot it was made from. Therefore a new snapshot costs
/// work proportional to the depth of the edited map, not to its size.
const Snapshot = struct {
    const ModuleMap = poll.PersistentMap(intern.ModuleName, *ModuleImage, struct {
        pub fn retain(image: *ModuleImage) void {
            image.retain();
        }
        pub fn release(image: *ModuleImage, releases: *heap.ReleaseDomain) void {
            _ = releases;
            image.release();
        }
    });
    const NameMap = poll.PersistentMap(intern.BindingName, env.Entry, struct {
        pub fn retain(entry: env.Entry) void {
            entry.retain();
        }
        pub fn release(entry: env.Entry, releases: *heap.ReleaseDomain) void {
            entry.release(releases);
        }
    });

    modules: ModuleMap = .{},
    names: NameMap = .{},
    previous: ?*Snapshot = null,
    retirement: heap.ReleaseDomain.Retirement = .{},

    /// Releases one reference to the top node of each map, and then passes
    /// the next older snapshot to the release domain. Each node is retired
    /// on its own once no snapshot shares it. The work is constant.
    pub fn advanceRetirement(
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
        self: *Snapshot,
    ) bool {
        const previous = self.previous;
        self.modules.release(releases);
        self.names.release(releases);
        allocator.destroy(self);
        if (previous) |next| releases.retire(next, &next.retirement);
        return true;
    }

    /// Destroys the chain of snapshots synchronously during Session
    /// teardown. This is safe because execution has already stopped, and the
    /// host drains every retirement that this function starts.
    fn destroyChain(first: ?*Snapshot, allocator: std.mem.Allocator, releases: *heap.ReleaseDomain) void {
        var cursor = first;
        while (cursor) |snapshot| {
            cursor = snapshot.previous;
            snapshot.modules.release(releases);
            snapshot.names.release(releases);
            allocator.destroy(snapshot);
        }
    }
};
const SnapshotPublisher = snapshot_api.Publisher(Snapshot);

/// A turn lease: the registration of one running turn as a reader of the
/// registry's snapshots. It holds no snapshot. While it exists, no snapshot
/// superseded since it began is reclaimed, and therefore no image or
/// definition that such a snapshot owns is reclaimed either.
pub const TurnLease = struct {
    registry: *Registry,
    reader: SnapshotPublisher.Reader,

    pub fn deinit(self: TurnLease) void {
        if (self.registry.privateState().snapshots.leave(self.reader)) self.registry.retireSuperseded();
    }
};

/// A cursor over the session's top-level names in one snapshot, one name per
/// step.
pub const SessionNameCursor = Snapshot.NameMap.RawEntryCursor;

/// A held registry snapshot. A resolution reads session names and module
/// names from a view, and a registry cursor holds a view while it reads a
/// directory. While the view is held, the snapshot is not reclaimed, and
/// neither is any image or definition that the snapshot maps.
pub const View = struct {
    registry: *const Registry,
    lease: SnapshotPublisher.Lease,

    pub fn deinit(self: *View) void {
        const registry = @constCast(self.registry);
        if (self.lease.deinit()) registry.retireSuperseded();
        self.* = undefined;
    }

    /// Returns the held snapshot, or null before the registry's first
    /// publication.
    fn snapshot(self: *const View) ?*const Snapshot {
        return self.lease.snapshot;
    }

    /// Returns the entry for one top-level session name in this snapshot.
    /// The entry is borrowed while the view is held. The work is constant.
    pub fn sessionFind(self: *const View, name: intern.BindingName) ?env.Entry {
        const current = self.snapshot() orelse return null;
        return current.names.find(name);
    }

    /// Returns a cursor that finds, in bounded steps, the generation that a
    /// module name selects in this snapshot. The view must stay held while
    /// the cursor is used.
    pub fn moduleCursor(self: *const View, name: intern.ModuleName) ModuleCursor {
        return .{ .state = if (self.snapshot()) |current|
            .{ .module = current.modules.rawLookup(name) }
        else
            .absent };
    }

    /// Returns the generation that a module name selects in this snapshot,
    /// or null. The work is constant.
    pub fn moduleFind(self: *const View, name: intern.ModuleName) ?Generation {
        const current = self.snapshot() orelse return null;
        return .of(current.modules.find(name) orelse return null);
    }

    /// Returns a cursor over the session's top-level names in this snapshot,
    /// or null before the first publication.
    pub fn sessionEntries(self: *const View) ?SessionNameCursor {
        const current = self.snapshot() orelse return null;
        return current.names.rawEntries();
    }
};

const TestAuthorityState = struct {
    // The state stores the opaque registry value itself, because the
    // caller's movable enum handle has no stable address. Session
    // construction moves that handle into its core after it creates this
    // authority, but the registry state that the handle refers to does not
    // move.
    registry: Registry,
};

/// The Session-owned authority for test discovery and test execution. A
/// Session that does not run tests never allocates one. Its two access types
/// are distinct types, so that the authority to read test metadata cannot be
/// turned into the authority to run tests.
pub const TestAuthority = enum(usize) {
    consumed = 0,
    _,

    fn init(backing: *TestAuthorityState) TestAuthority {
        return @fromBackingInt(@intCast(@intFromPtr(backing)));
    }
    fn state(self: TestAuthority) *TestAuthorityState {
        std.debug.assert(self != .consumed);
        return @ptrFromInt(@backingInt(self));
    }
    pub fn observation(self: TestAuthority) *const TestObservationAccess {
        return @ptrCast(self.state());
    }
    pub fn execution(self: TestAuthority) *const TestExecutionAccess {
        return @ptrCast(self.state());
    }
    pub fn deinit(self: *TestAuthority) void {
        if (self.* == .consumed) return;
        const owned = self.state();
        const allocator = owned.registry.allocator();
        allocator.destroy(owned);
        self.* = .consumed;
    }
};

pub const TestObservationAccess = opaque {
    fn state(self: *const TestObservationAccess) *TestAuthorityState {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn discoveryCursor(self: *const TestObservationAccess) Registry.TestDiscoveryCursor {
        return .init(&self.state().registry);
    }
};

pub const TestExecutionAccess = opaque {
    fn state(self: *const TestExecutionAccess) *TestAuthorityState {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn lookupCursor(
        self: *const TestExecutionAccess,
        module_name: intern.ModuleName,
        test_name: intern.BindingName,
    ) Registry.TestLookupCursor {
        return .init(&self.state().registry, module_name, test_name);
    }
};

pub const ModuleRoot = env.ModuleRoot;

/// Returns the module root that a definition belongs to, or null for a core
/// or session definition.
pub inline fn definitionModule(definition: *const env.Definition) ?ModuleRoot {
    return switch (definition.root) {
        .core, .session => null,
        .module => |module| module.root,
    };
}

/// One registered generation of a module, borrowed. It is valid while the
/// view it was found in is held, and within the turn that found it. The raw
/// image is never exposed.
pub const Generation = enum(usize) {
    _,

    fn of(published: *ModuleImage) Generation {
        return @fromBackingInt(@intCast(@intFromPtr(published)));
    }
    fn image(self: Generation) *ModuleImage {
        return @ptrFromInt(@backingInt(self));
    }
    pub fn name(self: Generation) intern.ModuleName {
        return self.image().moduleName();
    }
    pub fn registrant(self: Generation) Registrant {
        return self.image().root.registrant;
    }
    /// Returns the generation's documentation as written.
    pub fn documentation(self: Generation) ?*env.DocumentationString {
        return self.image().doc;
    }
    /// Returns a cursor that looks up one name in this generation's
    /// directory, including private names. The caller must check
    /// visibility: an export lookup refuses private entries, and a word
    /// written in the module may use them.
    pub fn lookupCursor(self: Generation, binding: intern.BindingName) env.NameMap.RawLookupCursor {
        return self.image().names.?.rawLookup(binding);
    }
    pub fn publicNameCursor(self: Generation) ModulePublicNameCursor {
        return .{ .entries = self.entries() };
    }
    /// Returns a cursor over every name in the generation's directory,
    /// including private names.
    pub fn entries(self: Generation) env.NameMap.RawEntryCursor {
        return self.image().names.?.rawEntries();
    }
    fn testNameCursor(self: Generation) TestCatalog.NameCursor {
        return .{ .next = self.image().tests.entries_head };
    }
    fn testLookupCursor(
        self: Generation,
        test_name: intern.BindingName,
    ) TestCatalog.LookupCursor {
        return .{
            .current = self.image().tests.root,
            .name = test_name,
        };
    }
};

/// A cursor that finds, in bounded steps, the generation that a module name
/// selects in one view. It borrows the view it was made from, and its holder
/// must keep that view.
pub const ModuleCursor = struct {
    state: union(enum) {
        absent,
        module: Snapshot.ModuleMap.RawLookupCursor,
        complete,
    },

    pub const Progress = poll.Progress(?Generation);

    pub fn advance(self: *ModuleCursor) Progress {
        switch (self.state) {
            .absent => {
                self.state = .complete;
                return .{ .complete = null };
            },
            .module => |*lookup| switch (lookup.advance()) {
                .pending => return .pending,
                .complete => |found| {
                    self.state = .complete;
                    return .{ .complete = if (found) |image| .of(image) else null };
                },
            },
            .complete => unreachable,
        }
    }
};

/// The unique owner of an image that is not registered yet. Every path out
/// of construction either seals it into a `SealedImage` or releases it.
pub const OwnedImage = enum(usize) {
    consumed = 0,
    _,

    fn init(target: *ModuleImage) OwnedImage {
        return @fromBackingInt(@intCast(@intFromPtr(target)));
    }
    fn borrow(self: *const OwnedImage) *ModuleImage {
        std.debug.assert(self.* != .consumed);
        return @ptrFromInt(@backingInt(self.*));
    }
    /// Returns the module root that the construction body runs as, and that
    /// the module's code runs as after registration.
    pub fn root(self: *const OwnedImage) ModuleRoot {
        return self.borrow().root;
    }
    pub fn moduleName(self: *const OwnedImage) intern.ModuleName {
        return self.borrow().moduleName();
    }
    pub fn registrant(self: *const OwnedImage) Registrant {
        return self.borrow().root.registrant;
    }
    /// Records the module's documentation and takes a reference to it. The
    /// caller keeps its own reference. Each construction documents its image
    /// at most once, before publication. A source construction takes the
    /// documentation from the body's annotation, a native candidate from its
    /// validated descriptor, and a builtin candidate from its manifest entry.
    /// Because the documentation belongs to the image, a new generation never
    /// inherits the documentation of the generation it replaces.
    pub fn document(self: *const OwnedImage, doc: *env.DocumentationString) void {
        const image = self.borrow();
        std.debug.assert(image.doc == null);
        heap.incRef(env.documentationHeader(doc));
        image.doc = doc;
    }
    /// Stages one definition. The staged definition takes its own
    /// references to the values in `publication`, and the caller keeps its
    /// references.
    pub fn stageDefinition(
        self: *const OwnedImage,
        name: intern.BindingName,
        publication: env.ModuleDefinitionBody,
    ) error{OutOfMemory}!void {
        const image = self.borrow();
        const definition_root: env.DefinitionRoot = .{ .module = .{ .root = image.root, .name = name } };
        const created: env.Entry = .{ .definition = switch (publication) {
            .word => |word| try env.Definition.createSource(image.allocator, env.quotationHeader(word.body), .{
                .visibility = word.visibility,
                .effect = word.effect,
                .doc = word.doc,
                .source = word.source,
                .root = definition_root,
                .attribution = word.attribution,
            }),
            .native => |native| try env.Definition.create(image.allocator, .{ .native = native.callable }, .{
                .effect = native.effect,
                .doc = native.doc,
                .root = definition_root,
            }),
            .builtin => |primitive| try env.Definition.create(image.allocator, .{ .builtin = primitive.primitive }, .{
                .effect = primitive.effect,
                .doc = primitive.doc,
                .root = definition_root,
            }),
        } };
        image.stage(name, created) catch |err| {
            created.release(image.releases);
            return err;
        };
    }
    /// Stages one name alias.
    pub fn stageAlias(self: *const OwnedImage, name: intern.BindingName, alias: env.Alias) error{OutOfMemory}!void {
        return self.borrow().stage(name, .{ .alias = alias });
    }
    /// Returns a cursor that turns the staged names into the image's
    /// directory. Each name may be introduced only once, and a duplicate makes
    /// construction fail.
    pub fn groupCursor(self: *const OwnedImage) GroupCursor {
        return .{ .image = self.borrow() };
    }
    /// Returns a cursor over the directory's entries, for checks that only
    /// produce warnings before sealing. It is valid only after the group
    /// cursor has completed.
    pub fn entries(self: *const OwnedImage) env.NameMap.RawEntryCursor {
        return self.borrow().names.?.rawEntries();
    }
    pub fn testDeclarationCursor(
        self: *const OwnedImage,
        name: intern.BindingName,
        body: *env.Quotation,
        effect: ?env.ValidatedEffect,
        doc: ?*env.DocumentationString,
    ) TestDeclarationCursor {
        return .{ .state = .{ .catalog = self.borrow().tests.declareCursor(
            name,
            body,
            effect,
            doc,
        ) } };
    }
    /// Seals a module that the host built, in one call. Such a module
    /// consists of builtin primitives or native callables, and its size is
    /// fixed by a compiled-in table or a validated descriptor.
    pub fn sealLiteralGroup(self: *OwnedImage) GroupCursor.Error!SealedImage {
        var group = self.groupCursor();
        defer group.deinit();
        while (true) switch (try group.advance()) {
            .pending => {},
            .complete => break,
        };
        return self.seal();
    }
    /// Ends construction after the staged names have become the directory.
    /// After this call consumes the `OwnedImage`, nothing can change the
    /// image, so it can be registered or given to a program.
    pub fn seal(self: *OwnedImage) SealedImage {
        const image = self.borrow();
        std.debug.assert(image.names != null and image.staging.isEmpty());
        self.* = .consumed;
        return .init(image);
    }
    pub fn move(self: *OwnedImage) OwnedImage {
        const result = self.*;
        std.debug.assert(result != .consumed);
        self.* = .consumed;
        return result;
    }
    pub fn deinit(self: *OwnedImage) void {
        if (self.* == .consumed) return;
        // Abandoning construction releases the construction's reference.
        self.borrow().release();
        self.* = .consumed;
    }
};

/// Builds an image's directory from its staged names in bounded steps, one
/// name per step, and refuses a name that was staged twice. The partial
/// directory belongs to the image from the first step. Therefore, if the
/// cursor is abandoned, the only thing it must release is the entry it
/// holds.
pub const GroupCursor = struct {
    image: *ModuleImage,
    init: ?env.NameMap.InitCursor = null,
    put: ?env.NameMap.PutCursor = null,
    lookup: ?struct { staged: StagedName, cursor: env.NameMap.RawLookupCursor } = null,
    /// The name that was introduced twice, after the cursor fails with
    /// `Duplicate`.
    duplicate: ?intern.BindingName = null,

    pub const Error = error{ OutOfMemory, Duplicate };

    pub fn deinit(self: *GroupCursor) void {
        if (self.init) |*cursor| cursor.deinit();
        // A pending insertion holds its entry until the entry is stored in
        // the directory.
        if (self.put) |pending| pending.value.release(self.image.releases);
        if (self.lookup) |pending| pending.staged.entry.release(self.image.releases);
        self.* = undefined;
    }

    pub fn advance(self: *GroupCursor) Error!poll.Progress(void) {
        const image = self.image;
        if (image.names == null) {
            if (self.init == null) self.init = env.NameMap.initCursor(image.allocator, image.staged_count);
            const cursor = &self.init.?;
            switch (try cursor.advance()) {
                .pending => {},
                .complete => |map| {
                    self.init = null;
                    image.names = map;
                },
            }
            return .pending;
        }
        if (self.put) |*put| {
            switch (put.advance()) {
                .pending => {},
                .complete => self.put = null,
            }
            return .pending;
        }
        if (self.lookup) |*pending| {
            switch (pending.cursor.advance()) {
                .pending => {},
                .complete => |existing| {
                    const staged = pending.staged;
                    self.lookup = null;
                    if (existing != null) {
                        staged.entry.release(image.releases);
                        self.duplicate = staged.name;
                        return error.Duplicate;
                    }
                    self.put = image.names.?.putCursor(staged.name, staged.entry);
                },
            }
            return .pending;
        }
        const staged = image.staging.pop() orelse return .complete;
        image.staged_count -= 1;
        self.lookup = .{ .staged = staged, .cursor = image.names.?.rawLookup(staged.name) };
        return .pending;
    }
};

/// The unique owner of a sealed image. It has no operations that change the
/// image. The only things left to do with the image are to move it into a
/// registration cursor or to release it.
pub const SealedImage = enum(usize) {
    consumed = 0,
    _,

    fn init(target: *ModuleImage) SealedImage {
        return @fromBackingInt(@intCast(@intFromPtr(target)));
    }
    fn borrow(self: *const SealedImage) *ModuleImage {
        std.debug.assert(self.* != .consumed);
        return @ptrFromInt(@backingInt(self.*));
    }
    /// Returns a cursor over the sealed directory's entries, for checks that
    /// only produce warnings before registration.
    pub fn entries(self: *const SealedImage) env.NameMap.RawEntryCursor {
        return self.borrow().names.?.rawEntries();
    }
    pub fn moduleName(self: *const SealedImage) intern.ModuleName {
        return self.borrow().moduleName();
    }
    pub fn move(self: *SealedImage) SealedImage {
        const result = self.*;
        std.debug.assert(result != .consumed);
        self.* = .consumed;
        return result;
    }
    pub fn deinit(self: *SealedImage) void {
        if (self.* == .consumed) return;
        self.borrow().release();
        self.* = .consumed;
    }
};

pub const CommitError = error{
    OutOfMemory,
    /// The name is exactly `core`, which is the core qualifier and can never
    /// be registered.
    ReservedName,
};

/// Identifies who holds a loading lease. A second request from the same
/// owner is a real cycle. A request from a different owner is ordinary
/// contention, which must wait instead of failing. The lease node stores the
/// owner itself in its `owner` field, so one atomic load tells the two cases
/// apart, and there is no moment when a node is held without a known
/// owner.
pub const LoadingOwner = enum(usize) {
    _,

    pub fn of(holder: *const anyopaque) LoadingOwner {
        return @fromBackingInt(@intCast(@intFromPtr(holder)));
    }
    fn token(self: LoadingOwner) usize {
        const raw = @backingInt(self);
        std.debug.assert(raw != free_loading_owner);
        return raw;
    }
};
const free_loading_owner: usize = 0;

const LoadingKey = union(enum) {
    module: intern.ModuleName,
    artifact: module_search.FileId,

    fn eql(left: LoadingKey, right: LoadingKey) bool {
        return switch (left) {
            .module => |name| right == .module and right.module == name,
            .artifact => |artifact| right == .artifact and right.artifact == artifact,
        };
    }
};

/// The result of a request for a loading lease.
pub const LoadingOutcome = union(enum) {
    /// The caller owns the load and must release the lease.
    granted: LoadingLease,
    /// This owner already holds a lease on the name.
    cycle,
    /// Another owner holds the lease. The caller must wait and then resolve
    /// the name again.
    contended,
};

const LoadingNode = struct {
    key: LoadingKey,
    owner: std.atomic.Value(usize),
    next: ?*LoadingNode,
};

/// The authority to record a found file as loaded. Only
/// `LoadingLease.artifactCommit` creates one, and only from a live lease for
/// that file. Therefore no file is recorded as loaded unless its
/// declarations were verified.
pub const ArtifactCommit = enum(u32) {
    _,

    fn init(published: module_search.FileId) ArtifactCommit {
        return @fromBackingInt(@intCast(@backingInt(published)));
    }
    pub fn artifact(self: ArtifactCommit) module_search.FileId {
        return @fromBackingInt(@intCast(@backingInt(self)));
    }
};

pub const LoadingLease = enum(usize) {
    finished = 0,
    _,

    fn init(loading: *LoadingNode) LoadingLease {
        return @fromBackingInt(@intCast(@intFromPtr(loading)));
    }
    /// Returns the authority to record the file of this live lease as
    /// loaded. The lease is not released here, because the record must be
    /// visible before the lease is freed. Otherwise a fiber waiting for the
    /// lease would find the file not loaded, and load it again. The caller
    /// calls `deinit` in the same step.
    pub fn artifactCommit(self: *LoadingLease) ArtifactCommit {
        return switch (self.node().key) {
            .artifact => |artifact| .init(artifact),
            .module => @panic("a module loading lease cannot record a file loaded"),
        };
    }
    fn node(self: LoadingLease) *LoadingNode {
        std.debug.assert(self != .finished);
        return @ptrFromInt(@backingInt(self));
    }
    pub fn move(self: *LoadingLease) LoadingLease {
        const result = self.*;
        std.debug.assert(result != .finished);
        self.* = .finished;
        return result;
    }
    /// Frees the name for the next loader. Does nothing for a lease that is
    /// already finished or that was moved.
    pub fn deinit(self: *LoadingLease) void {
        if (self.* == .finished) return;
        self.node().owner.store(free_loading_owner, .release);
        self.* = .finished;
    }
};
const RegistryState = struct {
    host: *const heap.HostCleanup,
    writer: std.Io.Mutex = .init,
    snapshots: SnapshotPublisher,
    /// The cells, which cache what words resolve to in this registry's
    /// snapshots. Every store into a cell is made while `writer` is held.
    cells: env.CellPublisher,
    /// The number of registrations that have started to empty the cells
    /// they can change and have not yet committed. While this is nonzero, no
    /// resolution fills a cell. It is read and written only while `writer` is
    /// held.
    fills_closed: u32 = 0,
    loading: std.atomic.Value(?*LoadingNode) = .init(null),
    /// The Session's publication counter. Every edit to the registry
    /// advances it. It holds no snapshot, and it is used only as a key that
    /// tells a fiber when a value it remembered may be reused.
    publications: std.atomic.Value(u64) = .init(1),
};

pub const Registry = enum(usize) {
    consumed = 0,
    _,

    fn privateState(self: *const Registry) *RegistryState {
        std.debug.assert(self.* != .consumed);
        return @ptrFromInt(@backingInt(self.*));
    }

    /// Creates a Session's registry. The registry owns the Session's
    /// publication counter, and it is the only writer of the cells of the
    /// Session's `Env`.
    pub fn init(host: *const heap.HostCleanup, cells: env.CellPublisher) error{OutOfMemory}!Registry {
        const backing = try host.allocator().create(RegistryState);
        backing.* = .{ .host = host, .snapshots = .init(null), .cells = cells };
        return @fromBackingInt(@intCast(@intFromPtr(backing)));
    }

    /// Returns the current value of the publication counter. Fibers use it
    /// as the key of values that they remember.
    ///
    /// Writers: a publication advances the counter twice, under the writer
    /// lock: once before its first store that a reader can load, and again
    /// after its last such store.
    ///
    /// Why the key is safe: suppose that a reader loads the counter while no
    /// publication is in progress, and records a value under it. The next
    /// publication advances the counter before any of its stores become
    /// visible, so the recorded value is already outdated when the new state
    /// appears. Also, a reader that loads a definition that a publication
    /// made visible then loads a larger counter value than any reader loaded
    /// before that definition existed.
    pub fn currentPublication(self: *const Registry) u64 {
        return self.privateState().publications.load(.acquire);
    }

    /// Whether a publication has made some of its stores but not yet all of
    /// them. The counter is odd between publications and even during one.
    /// While this returns true, a value that a reader loads from one cell may
    /// be newer than another cell that the same publication has not stored
    /// yet, so the two values are not consistent with each other. Therefore
    /// nothing read during this time may be remembered under the counter's
    /// value, because that value does not change again until the
    /// publication's last store.
    pub fn publishing(self: *const Registry) bool {
        return self.privateState().publications.load(.acquire) & 1 == 0;
    }

    /// Creates the test authority that a test-mode Session owns. The
    /// authority's state stores the registry, instead of taking a registry
    /// as a separate argument next to the access token. Therefore code
    /// cannot combine one Session's authority with another Session's
    /// registry.
    pub fn createTestAuthority(self: *Registry) error{OutOfMemory}!TestAuthority {
        const state = try self.allocator().create(TestAuthorityState);
        state.* = .{ .registry = self.* };
        return .init(state);
    }

    fn allocator(self: *const Registry) std.mem.Allocator {
        return self.privateState().host.allocator();
    }

    fn releaseDomain(self: *const Registry) *heap.ReleaseDomain {
        return heap.hostDomain(self.privateState().host);
    }

    pub fn deinit(self: *Registry) void {
        const backing = self.privateState();
        const owner_allocator = backing.host.allocator();
        std.debug.assert(backing.snapshots.quiescent());
        Snapshot.destroyChain(backing.snapshots.takeDraining(), self.allocator(), self.releaseDomain());
        Snapshot.destroyChain(backing.snapshots.currentOwned(), self.allocator(), self.releaseDomain());
        var loading = backing.loading.load(.acquire);
        while (loading) |node| {
            loading = node.next;
            self.allocator().destroy(node);
        }
        backing.host.drain();
        owner_allocator.destroy(backing);
        self.* = .consumed;
    }

    fn lockBlocking(self: *Registry) void {
        std.Io.Threaded.mutexLockUncancelable(&self.privateState().writer);
    }

    fn unlock(self: *Registry) void {
        std.Io.Threaded.mutexUnlock(&self.privateState().writer);
    }

    pub const NamespaceProgress = poll.StreamProgress(u32);
    /// A cursor over the module names in one snapshot, which it holds. The
    /// snapshot's representation stays private, and the cursor holds its
    /// lease until it is explicitly released, even if iteration is abandoned
    /// early.
    pub const NamespaceCursor = struct {
        view: View,
        modules: ?Snapshot.ModuleMap.RawEntryCursor = null,

        pub fn deinit(self: *NamespaceCursor) void {
            self.view.deinit();
            self.* = undefined;
        }

        pub fn advance(self: *NamespaceCursor) NamespaceProgress {
            const entries = &(self.modules orelse return .complete);
            return switch (entries.advance()) {
                .pending => .pending,
                .item => |entry| .{ .item = intern.moduleId(entry.key) },
                .complete => complete: {
                    self.modules = null;
                    break :complete .complete;
                },
            };
        }
    };

    pub fn namespaceCursor(self: *const Registry) NamespaceCursor {
        const captured = self.view();
        return .{
            .view = captured,
            .modules = if (captured.snapshot()) |current| current.modules.rawEntries() else null,
        };
    }

    pub const DiscoveredTest = struct {
        module: intern.ModuleName,
        metadata: ModuleTestMetadata,
    };
    pub const TestDiscoveryProgress = poll.StreamProgress(DiscoveredTest);

    /// Test discovery over one snapshot, which visits each module once. The
    /// view that the cursor owns keeps alive every generation whose test
    /// catalog it reads.
    pub const TestDiscoveryCursor = struct {
        view: View,
        modules: ?Snapshot.ModuleMap.RawEntryCursor,
        current_module: ?intern.ModuleName = null,
        names: ?TestCatalog.NameCursor = null,
        complete: bool = false,

        fn init(registry: *Registry) TestDiscoveryCursor {
            const captured = registry.view();
            return .{
                .view = captured,
                .modules = if (captured.snapshot()) |current| current.modules.rawEntries() else null,
            };
        }

        pub fn deinit(self: *TestDiscoveryCursor) void {
            self.view.deinit();
            self.* = undefined;
        }

        pub fn advance(self: *TestDiscoveryCursor) TestDiscoveryProgress {
            std.debug.assert(!self.complete);
            if (self.names) |*names| switch (names.advance()) {
                .pending => return .pending,
                .item => |metadata| return .{ .item = .{
                    .module = self.current_module.?,
                    .metadata = metadata,
                } },
                .complete => {
                    self.names = null;
                    self.current_module = null;
                    return .pending;
                },
            };
            const entries = &(self.modules orelse {
                self.complete = true;
                return .complete;
            });
            return switch (entries.advance()) {
                .pending => .pending,
                .complete => result: {
                    self.modules = null;
                    self.complete = true;
                    break :result .complete;
                },
                .item => |entry| result: {
                    self.current_module = entry.key;
                    self.names = Generation.of(entry.value).testNameCursor();
                    break :result .pending;
                },
            };
        }
    };

    /// A test found in a module's current generation: the module root that it
    /// runs as, and its body, borrowed from the lookup's view.
    pub const TestInvocation = struct {
        root: ModuleRoot,
        body: *env.Quotation,

        pub fn quotation(self: TestInvocation) *value.ListHandle {
            return env.quotationHeader(self.body);
        }
    };

    pub const TestLookupProgress = poll.Progress(?TestInvocation);
    pub const TestLookupCursor = struct {
        view: View,
        module_name: intern.ModuleName,
        test_name: intern.BindingName,
        state: State,

        const State = union(enum) {
            absent,
            module: Snapshot.ModuleMap.RawLookupCursor,
            catalog: struct {
                generation: Generation,
                cursor: TestCatalog.LookupCursor,
            },
            complete,
        };

        fn init(
            registry: *Registry,
            module_name: intern.ModuleName,
            test_name: intern.BindingName,
        ) TestLookupCursor {
            const captured = registry.view();
            return .{
                .view = captured,
                .module_name = module_name,
                .test_name = test_name,
                .state = if (captured.snapshot()) |current|
                    .{ .module = current.modules.rawLookup(module_name) }
                else
                    .absent,
            };
        }

        pub fn deinit(self: *TestLookupCursor) void {
            self.view.deinit();
            self.* = undefined;
        }

        pub fn advance(self: *TestLookupCursor) TestLookupProgress {
            return switch (self.state) {
                .absent => result: {
                    self.state = .complete;
                    break :result .{ .complete = null };
                },
                .module => |*lookup| switch (lookup.advance()) {
                    .pending => .pending,
                    .complete => |image| result: {
                        const found: Generation = .of(image orelse {
                            self.state = .complete;
                            break :result .{ .complete = null };
                        });
                        self.state = .{ .catalog = .{
                            .generation = found,
                            .cursor = found.testLookupCursor(self.test_name),
                        } };
                        break :result .pending;
                    },
                },
                .catalog => |*catalog| switch (catalog.cursor.advance()) {
                    .pending => .pending,
                    .complete => |body| result: {
                        const root = catalog.generation.image().root;
                        self.state = .complete;
                        break :result .{ .complete = if (body) |quotation|
                            .{ .root = root, .body = quotation }
                        else
                            null };
                    },
                },
                .complete => unreachable,
            };
        }
    };

    /// Stores in cell `id` that its word resolved to `definition` in the
    /// snapshot of `resolved`. The store is skipped if that may no longer be
    /// true: when a later snapshot is current, or when a registration is
    /// emptying cells. A skipped store is not a failure, because the word is
    /// resolved by lookup until a later fill succeeds. The work is constant,
    /// under the writer lock.
    pub fn fillCell(self: *Registry, resolved: *const View, id: env.CellId, definition: *env.Definition) void {
        const backing = self.privateState();
        self.lockBlocking();
        defer self.unlock();
        if (backing.fills_closed == 0 and backing.snapshots.isCurrent(resolved.snapshot()))
            backing.cells.fill(id, definition);
    }

    /// Registers a turn as a reader for the length of the turn, and returns
    /// its turn lease.
    pub fn enterTurn(self: *Registry) TurnLease {
        return .{ .registry = self, .reader = self.privateState().snapshots.enter() };
    }

    /// Performs the duty of a reader that was the last reader of its epoch:
    /// flips the epoch under the writer lock, and after releasing the lock,
    /// retires what the flip released.
    fn retireSuperseded(self: *Registry) void {
        self.lockBlocking();
        const released = self.flipSnapshotEpoch();
        self.unlock();
        released.retire(self.releaseDomain());
    }

    /// The chains of snapshots that at most two epoch flips release.
    const Superseded = struct {
        chains: [2]?*Snapshot = .{ null, null },

        fn retire(self: Superseded, releases: *heap.ReleaseDomain) void {
            for (self.chains) |chain| if (chain) |first| releases.retire(first, &first.retirement);
        }
    };

    /// Flips the publisher's epoch, up to twice, while the epoch to flip to
    /// has no readers and some superseded snapshot is waiting. The caller
    /// must hold the writer lock, and the work is constant. The snapshots
    /// chained behind the current one are those superseded since the last
    /// flip. When no reader remains, two flips release everything.
    fn flipSnapshotEpoch(self: *Registry) Superseded {
        const snapshots = &self.privateState().snapshots;
        var released: Superseded = .{};
        for (&released.chains) |*chain| {
            const current = snapshots.currentOwned() orelse break;
            if (current.previous == null and !snapshots.draining()) break;
            if (!snapshots.mayFlipEpoch()) break;
            chain.* = snapshots.flipEpoch(current.previous);
            current.previous = null;
        }
        return released;
    }

    /// Creates a new, empty image for the module that `module` identifies.
    /// The caller has validated the name. The registry checks the name again
    /// at registration, because registration is the boundary that owns the
    /// rules for registry names.
    pub fn createImage(
        self: *Registry,
        module: env.ModuleIdentity,
        registrant: Registrant,
    ) error{OutOfMemory}!OwnedImage {
        return .init(try ModuleImage.create(self.allocator(), self.releaseDomain(), module, registrant));
    }

    pub const NativeCandidateProgress = poll.Progress(OwnedImage);

    /// The only path that stages the definitions of a native module. Both
    /// the loading of a dynamic library and the verification of a native
    /// module linked into the binary use it. Each step stages at most one
    /// validated definition into the generation, which is not yet
    /// published.
    pub const NativeCandidateCursor = struct {
        registry: *Registry,
        instance: *native_module.ModuleInstance,
        candidate: ?OwnedImage,
        definition_index: usize = 0,

        pub fn init(
            registry: *Registry,
            module: env.ModuleIdentity,
            registrant: Registrant,
            instance: *native_module.ModuleInstance,
        ) error{OutOfMemory}!NativeCandidateCursor {
            const candidate = try registry.createImage(module, registrant);
            // The module documentation was validated together with the
            // descriptor.
            candidate.document(instance.validated().documentation());
            return .{
                .registry = registry,
                .instance = instance,
                .candidate = candidate,
            };
        }

        pub fn deinit(self: *NativeCandidateCursor) void {
            if (self.candidate) |*candidate| candidate.deinit();
            self.* = undefined;
        }

        pub fn advance(self: *NativeCandidateCursor) error{OutOfMemory}!NativeCandidateProgress {
            const definitions = self.instance.validated().definitions();
            if (self.definition_index == definitions.len) {
                const completed = self.candidate.?.move();
                self.candidate = null;
                return .{ .complete = completed };
            }
            const definition = definitions[self.definition_index];
            const releases = self.registry.releaseDomain();
            var body: ?value.Value = null;
            defer if (body) |owned| releases.releaseValue(owned);
            const publication: env.ModuleDefinitionBody = switch (definition.body) {
                .call => .{ .native = .{
                    .callable = .{
                        .instance = self.instance,
                        .definition = @intCast(self.definition_index),
                    },
                    .effect = definition.effect,
                    .doc = definition.doc,
                } },
                .port => cap: {
                    const capability = try @import("native_port.zig").registerCapability(self.instance, @intCast(self.definition_index));
                    defer releases.releaseValue(capability);
                    body = try list.fromValues(self.registry.allocator(), &.{capability});
                    break :cap .{ .word = .{
                        .body = env.quotation(body.?.list).?,
                        .visibility = .public,
                        .effect = definition.effect,
                        .doc = definition.doc,
                    } };
                },
            };
            try self.candidate.?.stageDefinition(definition.name, publication);
            self.definition_index += 1;
            return .pending;
        }
    };

    pub const BuiltinCandidateProgress = poll.Progress(OwnedImage);

    /// The path that stages the words of a builtin module. One step stages
    /// one word, so a module with many words is processed in bounded steps,
    /// as a native module is. The effect and documentation values are built
    /// from compiled-in text, whose size is fixed at compile time.
    pub const BuiltinCandidateCursor = struct {
        allocator: std.mem.Allocator,
        releases: *heap.ReleaseDomain,
        words: []const env.BuiltinWord,
        candidate: ?OwnedImage,
        word_index: usize = 0,

        pub fn init(
            registry: *Registry,
            scope: env.ModuleIdentity,
            registrant: Registrant,
            module: env.BuiltinModule,
        ) error{OutOfMemory}!BuiltinCandidateCursor {
            var result: BuiltinCandidateCursor = .{
                .allocator = registry.allocator(),
                .releases = registry.releaseDomain(),
                .words = module.words,
                .candidate = try registry.createImage(scope, registrant),
            };
            errdefer result.deinit();
            const document = try result.buildDocumentation(module.doc);
            defer result.releases.releaseHeader(env.documentationHeader(document));
            result.candidate.?.document(document);
            return result;
        }

        pub fn deinit(self: *BuiltinCandidateCursor) void {
            if (self.candidate) |*candidate| candidate.deinit();
            self.* = undefined;
        }

        pub const Error = error{ OutOfMemory, InvalidName };

        pub fn advance(self: *BuiltinCandidateCursor) Error!BuiltinCandidateProgress {
            if (self.word_index == self.words.len) {
                const completed = self.candidate.?.move();
                self.candidate = null;
                return .{ .complete = completed };
            }
            const word = self.words[self.word_index];
            // Staging takes its own references to the values it receives, so
            // this cursor releases its own references on every path.
            const document = try self.buildDocumentation(word.doc);
            defer self.releases.releaseHeader(env.documentationHeader(document));
            const effect = if (word.effect) |source| try self.buildEffect(source) else null;
            defer if (effect) |built| built.retire(self.releases);
            try self.candidate.?.stageDefinition(
                try intern.internNamespace(word.name),
                .{ .builtin = .{
                    .primitive = word.primitive,
                    .effect = effect,
                    .doc = document,
                } },
            );
            self.word_index += 1;
            return .pending;
        }

        /// Builds a documentation string from compiled-in text. That text is
        /// written already normalized, so it becomes a string value
        /// directly.
        fn buildDocumentation(
            self: *BuiltinCandidateCursor,
            source: []const u8,
        ) error{OutOfMemory}!*env.DocumentationString {
            var materializer = kernel_storage.TextMaterializer.init(self.allocator, source);
            defer materializer.retire(self.releases);
            var work = poll.unbounded();
            const text = try poll.driveFallible(value.Value, &materializer, .{&work});
            return env.documentation(text.list) orelse {
                self.releases.releaseValue(text);
                return error.OutOfMemory;
            };
        }

        fn buildEffect(
            self: *BuiltinCandidateCursor,
            source: []const u8,
        ) error{OutOfMemory}!env.ValidatedEffect {
            const owned = try env.builtinEffectValue(self.allocator, self.releases, source);
            return env.ValidatedEffect.parse(owned.list) orelse {
                self.releases.releaseValue(owned);
                return error.OutOfMemory;
            };
        }
    };

    pub const CommitProgress = poll.Progress(void);
    /// Whether a top-level definition introduced its name, or replaced an
    /// earlier entry for the name.
    pub const DefineOutcome = enum { introduced, replaced };
    pub const DefineProgress = poll.Progress(DefineOutcome);

    const EditKind = enum { register, define };

    /// The only operation that changes the registry. It runs these steps:
    ///
    /// 1. Take a view of the current snapshot.
    /// 2. Build a candidate snapshot with the edit applied.
    /// 3. Under the writer lock, publish the candidate if the snapshot from
    ///    step 1 is still current. Otherwise, discard the candidate and start
    ///    again at step 1.
    ///
    /// As a result, a concurrent edit of any kind causes exactly one restart,
    /// and never a half-applied entry or a lost update. A registration and a
    /// top-level definition differ only in which entry changes and in what
    /// they do to the cells, so each is this cursor specialized at compile
    /// time.
    ///
    /// The edit keeps the cells consistent with the snapshot that it
    /// publishes:
    ///
    /// - A definition changes what one session name resolves to. Therefore,
    ///   in one critical section, it empties that name's cells, publishes the
    ///   snapshot, and stores the new definition in the cells.
    /// - A registration can change what any name outside core resolves to.
    ///   Therefore, before it commits, it closes fills and empties those
    ///   cells, a fixed number per step. Fills stay closed until the
    ///   registration commits or is abandoned, so no cell holds a definition
    ///   that was read from the snapshot that the registration replaces.
    ///
    /// Building the candidate is one bounded step, because an edit of a
    /// persistent map costs work proportional to its depth, and the candidate
    /// shares every unchanged node with the old snapshot. Both outcomes
    /// retire the candidate through `Snapshot.advanceRetirement`: publication
    /// chains the old snapshot behind the candidate, and a discard retires
    /// the candidate alone.
    fn EditCursor(comptime kind: EditKind) type {
        return struct {
            const Self = @This();
            pub const Error = switch (kind) {
                .register => CommitError,
                .define => error{OutOfMemory},
            };
            pub const Progress = switch (kind) {
                .register => CommitProgress,
                .define => DefineProgress,
            };
            const Request = switch (kind) {
                .register => SealedImage,
                // The cursor owns one reference to a reference-counted entry
                // until the cursor is released. The published snapshot takes
                // its own reference.
                .define => struct { name: intern.BindingName, entry: env.Entry },
            };

            const Build = struct {
                /// The view of the snapshot that the candidate was built
                /// from.
                view: View,
                candidate: *Snapshot,
            };
            const State = union(enum) {
                /// The id of the next cell that a registration must
                /// empty.
                emptying: u32,
                snapshot,
                commit: Build,
                complete,
            };
            /// The number of cells emptied in one step, under the writer
            /// lock.
            const cells_per_step = 128;

            registry: *Registry,
            request: Request,
            state: State = switch (kind) {
                .register => .{ .emptying = 1 },
                .define => .snapshot,
            },
            /// Whether this registration holds fills closed.
            closed_fills: bool = false,

            pub fn deinit(self: *Self) void {
                switch (kind) {
                    .register => self.request.deinit(),
                    .define => self.request.entry.release(self.registry.releaseDomain()),
                }
                switch (self.state) {
                    .emptying, .snapshot, .complete => {},
                    .commit => |*build| self.discard(build),
                }
                if (self.closed_fills) {
                    self.registry.lockBlocking();
                    self.registry.privateState().fills_closed -= 1;
                    self.registry.unlock();
                }
                self.* = undefined;
            }

            fn discard(self: *Self, build: *Build) void {
                build.candidate.previous = null;
                self.registry.releaseDomain().retire(build.candidate, &build.candidate.retirement);
                build.view.deinit();
            }

            /// Returns the top-level name that a define edit publishes.
            pub fn definedName(self: *const Self) intern.BindingName {
                comptime std.debug.assert(kind == .define);
                return self.request.name;
            }

            pub fn advance(self: *Self) Error!Progress {
                switch (self.state) {
                    .emptying => |from| {
                        const backing = self.registry.privateState();
                        self.registry.lockBlocking();
                        if (!self.closed_fills) {
                            backing.fills_closed += 1;
                            self.closed_fills = true;
                        }
                        const next = backing.cells.emptyRegistered(from, cells_per_step);
                        self.registry.unlock();
                        self.state = if (next) |cell| .{ .emptying = cell } else .snapshot;
                        return .pending;
                    },
                    .snapshot => return self.beginSnapshot(),
                    .commit => |*build| {
                        self.registry.lockBlocking();
                        if (!self.registry.privateState().snapshots.isCurrent(build.view.snapshot())) {
                            self.registry.unlock();
                            var stale = build.*;
                            self.state = .snapshot;
                            self.discard(&stale);
                            return .pending;
                        }
                        // The outcome is read from the snapshot that this edit
                        // replaces, which is current while the lock is held.
                        const defined = switch (kind) {
                            .define => if (build.view.snapshot()) |old|
                                if (old.names.find(self.request.name) == null) DefineOutcome.introduced else DefineOutcome.replaced
                            else
                                DefineOutcome.introduced,
                            .register => {},
                        };
                        build.candidate.previous = @constCast(build.view.snapshot());
                        const backing = self.registry.privateState();
                        _ = backing.publications.fetchAdd(1, .acq_rel);
                        // The name's cells are empty during the publication.
                        // Therefore a reader first finds the old definition,
                        // then the result of a lookup, and then the new
                        // definition, and never finds a cell that disagrees
                        // with the current snapshot.
                        if (kind == .define) backing.cells.define(self.request.name, null);
                        backing.snapshots.publish(build.candidate);
                        switch (kind) {
                            // The name's cells now hold the definition. An
                            // alias is resolved by lookup instead.
                            .define => switch (self.request.entry) {
                                .definition => |definition| backing.cells.define(self.request.name, definition),
                                .alias => {},
                            },
                            // No cell was filled after the cells were emptied,
                            // because fills stay closed across a restart. Now
                            // that the registration has committed, it opens
                            // fills again.
                            .register => {
                                backing.fills_closed -= 1;
                                self.closed_fills = false;
                            },
                        }
                        _ = backing.publications.fetchAdd(1, .acq_rel);
                        // A writer also flips the epoch, so that reclamation
                        // makes progress even when readers overlap without
                        // a gap.
                        const released = self.registry.flipSnapshotEpoch();
                        self.registry.unlock();
                        released.retire(self.registry.releaseDomain());
                        var published = build.*;
                        self.state = .complete;
                        published.view.deinit();
                        return switch (kind) {
                            .register => .complete,
                            .define => .{ .complete = defined },
                        };
                    },
                    .complete => unreachable,
                }
            }

            fn beginSnapshot(self: *Self) Error!Progress {
                switch (kind) {
                    .register => if (intern.isReservedRegistryBytes(intern.get(intern.moduleId(self.request.borrow().moduleName()))))
                        return error.ReservedName,
                    .define => {},
                }
                var captured = self.registry.view();
                const candidate = self.buildCandidate(captured.snapshot()) catch |err| {
                    captured.deinit();
                    return err;
                };
                self.state = .{ .commit = .{ .view = captured, .candidate = candidate } };
                return .pending;
            }

            /// Builds the candidate snapshot: the old snapshot's maps with
            /// this edit's one entry changed. The work is proportional to the
            /// maps' depth.
            fn buildCandidate(self: *Self, snapshot: ?*const Snapshot) error{OutOfMemory}!*Snapshot {
                const releases = self.registry.releaseDomain();
                // Only the maps are read. `previous` is rewritten under the
                // writer lock when readers leave, so copying the whole
                // snapshot would race with that write.
                const empty: Snapshot = .{};
                const source = snapshot orelse &empty;
                const old = .{
                    .modules = source.modules,
                    .names = source.names,
                };
                var modules = switch (kind) {
                    .register => register: {
                        const image = self.request.borrow();
                        break :register try old.modules.put(releases, image.moduleName(), image);
                    },
                    .define => old.modules.retain(),
                };
                errdefer modules.release(releases);
                var names = switch (kind) {
                    .define => try old.names.put(releases, self.request.name, self.request.entry),
                    .register => old.names.retain(),
                };
                errdefer names.release(releases);
                const candidate = try releases.allocator.create(Snapshot);
                candidate.* = .{ .modules = modules, .names = names };
                return candidate;
            }
        };
    }

    pub const RegistrationCursor = EditCursor(.register);
    pub const DefineCursor = EditCursor(.define);

    pub fn registrationCursor(self: *Registry, image: SealedImage) RegistrationCursor {
        return .{ .registry = self, .request = image };
    }
    /// Returns a cursor that publishes one top-level name. The cursor takes
    /// ownership of the caller's reference to a reference-counted entry.
    pub fn defineCursor(self: *Registry, name: intern.BindingName, entry: env.Entry) DefineCursor {
        return .{ .registry = self, .request = .{ .name = name, .entry = entry } };
    }

    /// A cursor that finds the generation that a module name selects, in a
    /// snapshot that the cursor itself holds. It is for a caller that has no
    /// view of its own.
    pub const AcquireCursor = struct {
        view: View,
        cursor: ModuleCursor,

        pub fn deinit(self: *AcquireCursor) void {
            self.view.deinit();
            self.* = undefined;
        }
        /// Advances the lookup by one step. The generation it completes
        /// with is borrowed from this cursor's view.
        pub fn advance(self: *AcquireCursor) ModuleCursor.Progress {
            return self.cursor.advance();
        }
    };
    pub fn acquireCursor(self: *const Registry, name: intern.ModuleName) AcquireCursor {
        const captured = self.view();
        return .{ .view = captured, .cursor = captured.moduleCursor(name) };
    }

    /// Returns a view that holds the current snapshot.
    pub fn view(self: *const Registry) View {
        return .{ .registry = self, .lease = self.privateState().snapshots.acquire() };
    }

    pub const BeginLoadingProgress = poll.Progress(LoadingOutcome);
    pub const BeginLoadingCursor = struct {
        registry: *Registry,
        key: LoadingKey,
        owner: LoadingOwner,
        state: State,

        const Scan = struct {
            observed_head: ?*LoadingNode,
            cursor: ?*LoadingNode,
        };
        const State = union(enum) {
            scan: Scan,
            reserve: ?*LoadingNode,
            scan_reserved: struct {
                scan: Scan,
                reservation: *LoadingNode,
            },
            commit: struct {
                observed_head: ?*LoadingNode,
                reservation: *LoadingNode,
            },
            complete,
        };

        pub fn deinit(self: *BeginLoadingCursor) void {
            switch (self.state) {
                .scan_reserved => |reserved| self.registry.allocator().destroy(reserved.reservation),
                .commit => |commit| self.registry.allocator().destroy(commit.reservation),
                .scan, .reserve, .complete => {},
            }
            self.* = undefined;
        }

        fn completeExisting(
            self: *BeginLoadingCursor,
            reservation: ?*LoadingNode,
            result: LoadingOutcome,
        ) BeginLoadingProgress {
            if (reservation) |node| self.registry.allocator().destroy(node);
            self.state = .complete;
            return .{ .complete = result };
        }

        fn inspectNode(
            self: *BeginLoadingCursor,
            node: *LoadingNode,
            reservation: ?*LoadingNode,
        ) ?BeginLoadingProgress {
            if (!node.key.eql(self.key)) return null;
            const held = node.owner.cmpxchgStrong(
                free_loading_owner,
                self.owner.token(),
                .acq_rel,
                .acquire,
            ) orelse return self.completeExisting(reservation, .{ .granted = .init(node) });
            if (held == self.owner.token())
                return self.completeExisting(reservation, .cycle);
            return self.completeExisting(reservation, .contended);
        }

        pub fn advance(self: *BeginLoadingCursor) error{OutOfMemory}!BeginLoadingProgress {
            return switch (self.state) {
                .scan => |*scan| result: {
                    const node = scan.cursor orelse {
                        const observed_head = scan.observed_head;
                        self.state = .{ .reserve = observed_head };
                        break :result .pending;
                    };
                    scan.cursor = node.next;
                    if (self.inspectNode(node, null)) |complete| break :result complete;
                    break :result .pending;
                },
                .reserve => |observed_head| result: {
                    const reservation = try self.registry.allocator().create(LoadingNode);
                    self.state = .{ .commit = .{
                        .observed_head = observed_head,
                        .reservation = reservation,
                    } };
                    break :result .pending;
                },
                .scan_reserved => |*reserved| result: {
                    const node = reserved.scan.cursor orelse {
                        const observed_head = reserved.scan.observed_head;
                        const reservation = reserved.reservation;
                        self.state = .{ .commit = .{
                            .observed_head = observed_head,
                            .reservation = reservation,
                        } };
                        break :result .pending;
                    };
                    reserved.scan.cursor = node.next;
                    if (self.inspectNode(node, reserved.reservation)) |complete|
                        break :result complete;
                    break :result .pending;
                },
                .commit => |commit| result: {
                    self.registry.lockBlocking();
                    defer self.registry.unlock();
                    const current = self.registry.privateState().loading.load(.acquire);
                    if (current != commit.observed_head) {
                        self.state = .{ .scan_reserved = .{
                            .scan = .{ .observed_head = current, .cursor = current },
                            .reservation = commit.reservation,
                        } };
                        break :result .pending;
                    }
                    const node = commit.reservation;
                    node.* = .{
                        .key = self.key,
                        .owner = .init(self.owner.token()),
                        .next = current,
                    };
                    self.registry.privateState().loading.store(node, .release);
                    self.state = .complete;
                    break :result .{ .complete = .{ .granted = .init(node) } };
                },
                .complete => unreachable,
            };
        }
    };
    pub fn beginLoadingCursor(
        self: *Registry,
        name: intern.ModuleName,
        owner: LoadingOwner,
    ) BeginLoadingCursor {
        const head = self.privateState().loading.load(.acquire);
        return .{
            .registry = self,
            .key = .{ .module = name },
            .owner = owner,
            .state = .{ .scan = .{ .observed_head = head, .cursor = head } },
        };
    }

    pub fn beginArtifactLoadingCursor(
        self: *Registry,
        artifact: module_search.FileId,
        owner: LoadingOwner,
    ) BeginLoadingCursor {
        const head = self.privateState().loading.load(.acquire);
        return .{
            .registry = self,
            .key = .{ .artifact = artifact },
            .owner = owner,
            .state = .{ .scan = .{ .observed_head = head, .cursor = head } },
        };
    }
};
comptime {
    heap.requireOpaqueHostRoot(Registry, RegistryState);
}

/// Blocking helpers for tests. Production code finds a generation through
/// the resumable cursor. A blocking wrapper in the production API would be an
/// operation that nothing calls, and it would let a test skip the
/// resumability that the test should exercise.
pub const testing = if (builtin.is_test) struct {
    /// Whether `name` is registered now.
    pub fn registered(registry: *const Registry, name: intern.ModuleName) bool {
        var cursor = registry.acquireCursor(name);
        defer cursor.deinit();
        return poll.drive(?Generation, &cursor, .{}) != null;
    }

    pub fn register(registry: *Registry, image: *SealedImage) CommitError!void {
        var cursor = registry.registrationCursor(image.move());
        defer cursor.deinit();
        return poll.driveVoidFallible(&cursor, .{});
    }
} else struct {};
