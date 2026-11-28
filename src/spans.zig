//! The span archive: it owns the provenance tables that the reader produces,
//! for the life of the Session, and finds the source span of a code list
//! by direct lookup.
const std = @import("std");
const env = @import("env.zig");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const lexer = @import("lexer.zig");
const reader = @import("reader.zig");
const poll = @import("poll.zig");
const dict = @import("dict.zig");

pub const LocatedSpan = struct {
    source_name: []const u8,
    span: lexer.Span,
};

const Entry = struct {
    previous: ?*Entry = null,
    next: ?*Entry = null,
    root: value.Value,
    spans: reader.SpanTable,
    source_name: []u8,
    source: reader.SourceSlice,

    fn deinit(
        self: *Entry,
        allocator: std.mem.Allocator,
        releases: *heap.ReleaseDomain,
    ) void {
        var spans_cursor = reader.SpanTable.RetireCursor.init(&self.spans);
        while (spans_cursor.advance(releases) == .pending) {}
        releases.releaseValue(self.root);
        allocator.free(self.source_name);
        self.source.deinit();
        self.* = undefined;
    }
};

const IndexedSpan = struct {
    archive_entry: *const Entry,
    token_entry: *const reader.SpanTable.Entry,
    source_entry: ?*const reader.SpanTable.Entry,
    container_entry: ?*const reader.SpanTable.Entry,
    /// Whether `helper` marked this quotation. A word whose body is a marked
    /// quotation reports its failures at its caller. The mark is stored in
    /// the header's index entry, so it is retired with the header, and a
    /// rebuilt list does not have it.
    helper: bool = false,
};

/// A three-level direct index, keyed by the 24 provenance bits in a heap
/// header. Each publication allocates at most the fixed-size pages that its
/// range of ids touches. A lookup is three array reads, whatever the history
/// of sources, and with no hash collisions.
const HeaderIndex = struct {
    const radix = 256;
    const Leaf = struct {
        headers: [radix]?*value.ListHandle = @splat(null),
        entries: [radix]IndexedSpan,
        /// The intrusive free list of recycled identities. Retirement must
        /// not allocate, because it runs on release-domain workers, where a
        /// failed allocation has no caller to report to. Therefore the link
        /// is stored in the page that the identity already occupies, instead
        /// of in a separate container.
        free_next: [radix]u32 = @splat(0),
    };
    const Branch = struct { leaves: [radix]?*Leaf = @splat(null) };

    branches: [radix]?*Branch = @splat(null),
    next_identity: u32 = 1,
    /// The head of the list of recycled identities, or zero. An identity is
    /// pushed only after its header is destroyed and its entry is cleared.
    /// Therefore no live header can have a recycled identity, and the ABA
    /// problem cannot occur, because it would need a header that no longer
    /// exists.
    free_head: u32 = 0,

    fn coordinates(identity: heap.CodeIdentity) struct { usize, usize, usize } {
        const raw = @backingInt(identity);
        std.debug.assert(raw != 0 and raw <= heap.max_code_identity);
        return .{
            @intCast((raw >> 16) & 0xff),
            @intCast((raw >> 8) & 0xff),
            @intCast(raw & 0xff),
        };
    }

    /// Returns the identity that a claim would take next, without taking it.
    /// The pages for this candidate are prepared before anything is
    /// committed, so a rollback never depends on a page that a failure
    /// prevented from being allocated.
    fn candidate(self: *const HeaderIndex) error{OutOfMemory}!heap.CodeIdentity {
        if (self.free_head != 0) return @fromBackingInt(@intCast(self.free_head));
        if (self.next_identity > heap.max_code_identity) return error.OutOfMemory;
        return @fromBackingInt(@intCast(self.next_identity));
    }

    /// Takes `wanted` if `candidate` would still return it, and returns
    /// whether it did. If a concurrent claim took it first, this returns
    /// false, and the owning cursor yields and asks again on a later advance.
    /// A failed claim consumes no identity.
    fn claim(self: *HeaderIndex, wanted: heap.CodeIdentity) bool {
        const raw = @backingInt(wanted);
        if (self.free_head == raw) {
            // The identity is recycled. Its page must exist, because an entry
            // reaches the free list only after it has been installed.
            const branch_index, const leaf_index, const entry_index = coordinates(wanted);
            const leaf = self.branches[branch_index].?.leaves[leaf_index].?;
            std.debug.assert(leaf.headers[entry_index] == null);
            self.free_head = leaf.free_next[entry_index];
            leaf.free_next[entry_index] = 0;
            return true;
        }
        if (self.free_head == 0 and self.next_identity == raw) {
            self.next_identity = raw + 1;
            return true;
        }
        return false;
    }

    /// Puts a claimed identity that was never installed back on the free
    /// list.
    /// Its page exists, because `candidate` prepared it before the claim.
    /// Therefore the free list can always take the identity, without range
    /// arithmetic and without depending on `next_identity`.
    fn unclaim(self: *HeaderIndex, identity: heap.CodeIdentity) void {
        const branch_index, const leaf_index, const entry_index = coordinates(identity);
        const leaf = self.branches[branch_index].?.leaves[leaf_index].?;
        std.debug.assert(leaf.headers[entry_index] == null);
        leaf.free_next[entry_index] = self.free_head;
        self.free_head = @backingInt(identity);
    }

    /// Clears the entry of one destroyed header and puts its identity on the
    /// free list. The function checks that the entry holds this exact
    /// header, which makes it safe for an entry that was already replaced or
    /// never installed.
    fn release(self: *HeaderIndex, identity: heap.CodeIdentity, header: *value.ListHandle) void {
        const branch_index, const leaf_index, const entry_index = coordinates(identity);
        const branch = self.branches[branch_index] orelse return;
        const leaf = branch.leaves[leaf_index] orelse return;
        if (leaf.headers[entry_index] != header) return;
        leaf.headers[entry_index] = null;
        // SAFETY: a null header makes its parallel entry unreachable, and
        // `set` initializes the entry again before a header is published in
        // it.
        leaf.entries[entry_index] = undefined;
        leaf.free_next[entry_index] = self.free_head;
        self.free_head = @backingInt(identity);
    }

    fn set(
        self: *HeaderIndex,
        identity: heap.CodeIdentity,
        header: *value.ListHandle,
        indexed: IndexedSpan,
    ) void {
        const branch_index, const leaf_index, const entry_index = coordinates(identity);
        const leaf = self.branches[branch_index].?.leaves[leaf_index].?;
        std.debug.assert(leaf.headers[entry_index] == null or leaf.headers[entry_index] == header);
        leaf.entries[entry_index] = indexed;
        leaf.headers[entry_index] = header;
    }

    fn get(
        self: *const HeaderIndex,
        identity: heap.CodeIdentity,
        header: *value.ListHandle,
    ) ?IndexedSpan {
        const branch_index, const leaf_index, const entry_index = coordinates(identity);
        const branch = self.branches[branch_index] orelse return null;
        const leaf = branch.leaves[leaf_index] orelse return null;
        if (leaf.headers[entry_index] != header) return null;
        return leaf.entries[entry_index];
    }

    /// Marks the entry of this exact header as a helper body. Returns false
    /// if the header is not indexed.
    fn markHelper(
        self: *HeaderIndex,
        identity: heap.CodeIdentity,
        header: *value.ListHandle,
    ) bool {
        const branch_index, const leaf_index, const entry_index = coordinates(identity);
        const branch = self.branches[branch_index] orelse return false;
        const leaf = branch.leaves[leaf_index] orelse return false;
        if (leaf.headers[entry_index] != header) return false;
        leaf.entries[entry_index].helper = true;
        return true;
    }

    fn deinit(self: *HeaderIndex, allocator: std.mem.Allocator) void {
        for (&self.branches) |*maybe_branch| if (maybe_branch.*) |branch| {
            for (&branch.leaves) |*maybe_leaf| if (maybe_leaf.*) |leaf|
                allocator.destroy(leaf);
            allocator.destroy(branch);
        };
        self.* = .{};
    }
};

/// The state of the archive's host-side owner. The span tables hold
/// references to the outermost code lists of their sources. This keeps the
/// definitions' identities alive, and it also keeps every header's identity
/// valid for the whole lifetime of its index entry.
const SpanArchiveOwnerState = struct {
    host_owner: *heap.HostOwner,
    /// The receipt of the code retirement registration. It belongs to the
    /// host-side owner, never to the runtime state that workers reach through
    /// the archive view.
    code_retirement: heap.HostOwner.CodeRetirementRegistration = .released,
    runtime: *SpanArchiveState,
};

const SpanArchiveState = struct {
    release_domain: *heap.ReleaseDomain,
    identity_issuer: *heap.CodeIdentityIssuer,
    mutex: std.Io.Mutex = .init,
    first: ?*Entry = null,
    last: ?*Entry = null,
    index: HeaderIndex = .{},
    /// One identity, held until it is committed to one header or given back.
    /// By default the identity is given back: `deinit` returns it to the free
    /// list. Therefore no way out of a publication can use up an identity
    /// without installing something.
    const IdentityTransaction = struct {
        state: *SpanArchiveState,
        held: ?heap.CodeIdentity,

        fn publishAlias(
            self: *IdentityTransaction,
            rewritten: *value.ListHandle,
            existing: IndexedSpan,
        ) void {
            self.state.aliasIndexed(self.held.?, rewritten, existing);
            self.held = null;
        }

        fn publishSpan(
            self: *IdentityTransaction,
            archive_entry: *Entry,
            span_entry: *const reader.SpanTable.Entry,
        ) void {
            if (self.state.commitSpan(self.held.?, archive_entry, span_entry))
                self.held = null;
        }

        fn deinit(self: *IdentityTransaction) void {
            if (self.held) |unused| {
                std.Io.Threaded.mutexLockUncancelable(&self.state.mutex);
                defer std.Io.Threaded.mutexUnlock(&self.state.mutex);
                self.state.index.unclaim(unused);
            }
            self.held = null;
        }
    };

    /// Acquires one identity whose index page already exists. The page is
    /// prepared before the claim, and preparation changes nothing on
    /// failure. Therefore a failure here leaves the identities exactly as
    /// they were: no reserved identities are lost, and no rollback depends
    /// on a page. The function attempts exactly one claim. If a concurrent
    /// claim wins, it returns null; it never retries in a loop.
    fn beginIdentity(
        self: *SpanArchiveState,
        allocator: std.mem.Allocator,
    ) error{OutOfMemory}!?IdentityTransaction {
        const wanted = wanted: {
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            defer std.Io.Threaded.mutexUnlock(&self.mutex);
            break :wanted try self.index.candidate();
        };
        try self.ensureIndexPages(allocator, wanted);
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        if (!self.index.claim(wanted)) return null;
        return .{ .state = self, .held = wanted };
    }

    /// Ensures that the index pages for `identity` exist. The pages are
    /// allocated outside the publication mutex and installed while the mutex
    /// is held, so nothing allocates under the mutex. Concurrent callers may
    /// both prepare the same page. The caller whose page was not installed
    /// destroys it after it releases the lock.
    fn ensureIndexPages(
        self: *SpanArchiveState,
        allocator: std.mem.Allocator,
        identity: heap.CodeIdentity,
    ) error{OutOfMemory}!void {
        const branch_index, const leaf_index, _ = HeaderIndex.coordinates(identity);
        var need_branch = false;
        var need_leaf = false;
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        if (self.index.branches[branch_index]) |branch| {
            need_leaf = branch.leaves[leaf_index] == null;
        } else {
            need_branch = true;
            need_leaf = true;
        }
        std.Io.Threaded.mutexUnlock(&self.mutex);
        if (!need_leaf) return;

        var branch_candidate: ?*HeaderIndex.Branch = null;
        defer if (branch_candidate) |candidate| allocator.destroy(candidate);
        if (need_branch) {
            const candidate = try allocator.create(HeaderIndex.Branch);
            candidate.* = .{};
            branch_candidate = candidate;
        }
        var leaf_candidate: ?*HeaderIndex.Leaf = try allocator.create(HeaderIndex.Leaf);
        // SAFETY: a null header makes its parallel entry unreachable, and
        // `set` initializes the entry before it publishes a header there.
        leaf_candidate.?.* = .{ .entries = undefined };
        defer if (leaf_candidate) |candidate| allocator.destroy(candidate);

        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        if (self.index.branches[branch_index] == null) {
            self.index.branches[branch_index] = branch_candidate.?;
            branch_candidate = null;
        }
        const branch = self.index.branches[branch_index].?;
        if (branch.leaves[leaf_index] == null) {
            branch.leaves[leaf_index] = leaf_candidate.?;
            leaf_candidate = null;
        }
        std.Io.Threaded.mutexUnlock(&self.mutex);
    }

    fn publish(self: *SpanArchiveState, entry: *Entry) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        entry.previous = self.last;
        if (self.last) |last| last.next = entry else self.first = entry;
        self.last = entry;
    }

    /// Clears the index entry of one destroyed header. The release domain
    /// calls it, and it takes constant time. A header from another namespace
    /// is ignored, because another archive read it, and its identity has no
    /// meaning in this archive.
    pub fn retireCodeIdentity(
        self: *SpanArchiveState,
        namespace: heap.CodeProvenanceNamespace,
        identity: heap.CodeIdentity,
        header: *value.ListHandle,
    ) void {
        if (namespace != self.identity_issuer.constructionNamespace()) return;
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        self.index.release(identity, header);
    }

    fn markHelper(self: *SpanArchiveState, header: *value.ListHandle) bool {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        const identity = heap.codeIdentity(self.identity_issuer, header) orelse return false;
        return self.index.markHelper(identity, header);
    }

    fn indexed(self: *SpanArchiveState, header: *value.ListHandle) ?IndexedSpan {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        const identity = heap.codeIdentity(self.identity_issuer, header) orelse return null;
        return self.index.get(identity, header);
    }

    /// Registers `rewritten` under a new identity, with the span record of
    /// `existing`. As a result, a code list that was rebuilt still reports
    /// the source it was read from. The archive owns the span entries, and
    /// they are shared instead of copied. Only the identity is new, which
    /// keeps the index's invariant that each identity has one header.
    ///
    /// `rewritten` is a header that the relink cursor has just built in this
    /// archive's own namespace and has not published, and `identity` was
    /// just claimed from this issuer. Therefore the assignment cannot fail.
    fn aliasIndexed(
        self: *SpanArchiveState,
        identity: heap.CodeIdentity,
        rewritten: *value.ListHandle,
        existing: IndexedSpan,
    ) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        heap.assignCodeIdentity(self.identity_issuer, rewritten, identity);
        self.index.set(identity, rewritten, existing);
    }

    /// Whether `header` may be absorbed into this archive. This validation
    /// runs before an identity is reserved and before any write to a header
    /// or to the index. A header that already has an identity is accepted
    /// only if this archive already indexes this exact header under that
    /// identity.
    fn validateAbsorptionHeader(
        self: *SpanArchiveState,
        header: *value.ListHandle,
    ) bool {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        return switch (heap.inspectCodeIdentity(self.identity_issuer, header)) {
            .unassigned => true,
            .assigned => |identity| self.index.get(identity, header) != null,
            .foreign_namespace => false,
        };
    }

    /// Commits one span that has already been validated, in constant time,
    /// under the publication lock. The identity assignment and the index
    /// entry become visible together to other absorbers and to diagnostic
    /// readers. Returns true if the held identity was used, and false if the
    /// header already had an identity.
    fn commitSpan(
        self: *SpanArchiveState,
        identity: heap.CodeIdentity,
        archive_entry: *const Entry,
        span_entry: *const reader.SpanTable.Entry,
    ) bool {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        switch (heap.inspectCodeIdentity(self.identity_issuer, span_entry.header)) {
            .foreign_namespace => @panic("validated provenance namespace changed before commit"),
            .assigned => |existing_identity| {
                const existing = self.index.get(existing_identity, span_entry.header) orelse
                    @panic("validated provenance membership changed before commit");
                var updated = existing;
                updated.archive_entry = archive_entry;
                updated.token_entry = span_entry;
                if (span_entry.source_range != null) updated.source_entry = span_entry;
                if (span_entry.container_span != null) updated.container_entry = span_entry;
                self.index.set(existing_identity, span_entry.header, updated);
                return false;
            },
            .unassigned => {},
        }
        heap.assignCodeIdentity(self.identity_issuer, span_entry.header, identity);
        self.index.set(identity, span_entry.header, .{
            .archive_entry = archive_entry,
            .token_entry = span_entry,
            .source_entry = if (span_entry.source_range != null) span_entry else null,
            .container_entry = if (span_entry.container_span != null) span_entry else null,
        });
        return true;
    }
};

/// The host-side owner of one archive. Only this owner can register the
/// retirement callback or tear the archive down. Execution receives the
/// separate `SpanArchive` view below.
pub const SpanArchiveOwner = enum(usize) {
    consumed = 0,
    _,

    fn privateState(self: *const SpanArchiveOwner) *SpanArchiveOwnerState {
        std.debug.assert(self.* != .consumed);
        return @ptrFromInt(@backingInt(self.*));
    }

    /// The errors of `init`. One host owner has one code provenance owner, so
    /// a second archive on the same host owner is refused
    /// (`CodeProvenanceTaken`) instead of silently replacing the first.
    pub const InitError = error{ OutOfMemory, CodeProvenanceTaken };

    pub fn init(host_owner: *heap.HostOwner) InitError!SpanArchiveOwner {
        const owner_allocator = host_owner.domain().allocator;
        const backing = try owner_allocator.create(SpanArchiveOwnerState);
        errdefer owner_allocator.destroy(backing);
        const runtime = try owner_allocator.create(SpanArchiveState);
        errdefer owner_allocator.destroy(runtime);
        const identity_issuer = try heap.CodeIdentityIssuer.init(owner_allocator);
        errdefer identity_issuer.deinit();
        runtime.* = .{
            .release_domain = host_owner.domain(),
            .identity_issuer = identity_issuer,
        };
        backing.* = .{
            .host_owner = host_owner,
            .runtime = runtime,
        };
        backing.code_retirement = host_owner.attachCodeRetirement(runtime) orelse
            return error.CodeProvenanceTaken;
        return @fromBackingInt(@intCast(@intFromPtr(backing)));
    }

    pub fn view(self: *const SpanArchiveOwner) SpanArchive {
        return @fromBackingInt(@intCast(@intFromPtr(self.privateState().runtime)));
    }

    /// Reads source synchronously for the host. The host owns the parsed
    /// result, and tearing it down blocks and needs the same cleanup
    /// authority as this owner.
    pub fn read(
        self: *const SpanArchiveOwner,
        source_name: []const u8,
        source: []const u8,
        diag: *reader.Diag,
        symbol_linker: ?env.SymbolLinker,
    ) reader.Error!reader.ReadResult {
        const backing = self.privateState();
        return reader.readCode(
            backing.host_owner.cleanup(),
            source_name,
            source,
            diag,
            backing.runtime.identity_issuer.constructionNamespace(),
            symbol_linker,
        );
    }

    pub fn deinit(self: *SpanArchiveOwner) void {
        const backing = self.privateState();
        const owner_allocator = backing.host_owner.domain().allocator;
        const runtime = backing.runtime;
        // Nothing may reach the index while it is being torn down. A header
        // retired after this point keeps its entry, which is freed with the
        // rest of the pages.
        backing.host_owner.detachCodeRetirement(&backing.code_retirement);
        std.Io.Threaded.mutexLockUncancelable(&runtime.mutex);
        var current = runtime.first;
        runtime.first = null;
        runtime.last = null;
        var index = runtime.index;
        runtime.index = .{};
        std.Io.Threaded.mutexUnlock(&runtime.mutex);
        const releases = backing.host_owner.domain();
        while (current) |entry| {
            current = entry.next;
            entry.deinit(owner_allocator, releases);
            owner_allocator.destroy(entry);
        }
        index.deinit(owner_allocator);
        backing.host_owner.cleanup().drain();
        runtime.identity_issuer.deinit();
        owner_allocator.destroy(runtime);
        owner_allocator.destroy(backing);
        self.* = .consumed;
    }
};

/// A copyable view of the archive for execution. It can read, absorb, find
/// spans, and relink, but it has no operations to register, detach, drain,
/// or destroy the archive.
pub const SpanArchive = enum(usize) {
    invalid = 0,
    _,

    fn privateState(self: *const SpanArchive) *SpanArchiveState {
        std.debug.assert(self.* != .invalid);
        return @ptrFromInt(@backingInt(self.*));
    }

    fn allocator(self: *const SpanArchive) std.mem.Allocator {
        return self.privateState().release_domain.allocator;
    }

    fn releaseDomain(self: *const SpanArchive) *heap.ReleaseDomain {
        return self.privateState().release_domain;
    }

    fn provenanceNamespace(self: *const SpanArchive) heap.CodeProvenanceNamespace {
        return self.privateState().identity_issuer.constructionNamespace();
    }

    /// Records that `rewritten` is a relinked copy of the source text of
    /// `existing`, so that an error raised inside a module body still reports
    /// where the body was read from. The function is private because its only
    /// caller is `RelinkCursor`, and the header is the one that the cursor
    /// just built.
    fn publishSpans(
        self: *SpanArchive,
        existing: IndexedSpan,
        rewritten: *value.ListHandle,
    ) error{OutOfMemory}!enum { pending, published } {
        const backing = self.privateState();
        var transaction = (try backing.beginIdentity(self.allocator())) orelse return .pending;
        defer transaction.deinit();
        transaction.publishAlias(rewritten, existing);
        return .published;
    }

    /// Returns the source spans recorded for `header`, if the reader built it
    /// or it is a relinked copy of a list that the reader built.
    fn projection(self: *const SpanArchive, header: *value.ListHandle) ?IndexedSpan {
        return self.privateState().indexed(header);
    }

    /// Creates a cursor that relinks a module construction body into the
    /// module root that `linker` refers to. Takes ownership of `body` on
    /// success and on failure: the cursor owns `body` from here on, and a
    /// failure releases it.
    pub fn relinkCursor(
        self: *const SpanArchive,
        body: *value.ListHandle,
        linker: env.SymbolLinker,
    ) error{OutOfMemory}!RelinkCursor {
        var cursor: RelinkCursor = .{ .archive = self.*, .source = .init(body), .linker = linker };
        errdefer cursor.deinit();
        try cursor.pushCode(body);
        return cursor;
    }

    pub const RelinkProgress = poll.Progress(*value.ListHandle);

    /// A resumable, non-recursive relink of one module body. It builds a copy
    /// in which every word occurrence, in every nested list and dict, is
    /// linked in the module's root.
    ///
    /// The structure of the cursor guarantees two properties, so they do not
    /// depend on review:
    ///
    /// 1. The frame stack replaces recursion, so nesting depth uses no native
    ///    stack.
    /// 2. Every frame owns its destination builder from the first element, so
    ///    no bulk finishing pass is needed, and publishing a finished
    ///    container takes constant time.
    ///
    /// The traversal and a dict's index copy both charge one `WorkBudget`
    /// that the caller supplies. Therefore a step cannot spend its budget and
    /// then start a second pass.
    pub const RelinkCursor = struct {
        /// One code list that is being copied. The builder's length is the
        /// number of initialized elements, so retiring the builder releases
        /// exactly the elements written so far, and abandoning the frame
        /// needs no separate bookkeeping.
        const CodeFrame = struct {
            source: *value.ListHandle,
            /// The source's spans, which are recorded for the copy so that
            /// diagnostics can use them.
            spans: ?IndexedSpan,
            output: union(enum) {
                building: heap.ListBuilder(.generic_spine),
                ready_to_publish: *value.ListHandle,
            },
            position: usize = 0,
        };

        /// One dict that is being copied.
        ///
        /// Relinking changes only a symbol's link, and neither equality nor
        /// hashing reads the link. Therefore the copy's hashes are the same as
        /// the source's hashes: the hashes list is shared, and nothing is
        /// hashed or compared again. A keys list or a values list that is not
        /// a generic spine cannot hold a symbol or a container either, so it
        /// is also shared, and that half of the traversal writes nothing.
        const DictFrame = struct {
            source: *value.DictHandle,
            keys: ?heap.ListBuilder(.generic_spine),
            vals: ?heap.ListBuilder(.generic_spine),
            /// The copy of the source's lookup index. It is copied in slices
            /// that the work budget limits.
            index: ?[]u32 = null,
            copied: usize = 0,
            position: usize = 0,
            stage: enum { entries, index, publish } = .entries,
        };

        const Frame = union(enum) {
            code: CodeFrame,
            dictionary: DictFrame,

            fn retire(self: *Frame, scratch: std.mem.Allocator, releases: *heap.ReleaseDomain) void {
                switch (self.*) {
                    .code => |*frame| switch (frame.output) {
                        .building => |*builder| builder.retirePartial(releases),
                        .ready_to_publish => |header| releases.releaseHeader(header),
                    },
                    .dictionary => |*frame| {
                        if (frame.keys) |*builder| builder.retirePartial(releases);
                        if (frame.vals) |*builder| builder.retirePartial(releases);
                        if (frame.index) |owned| scratch.free(owned);
                    },
                }
            }
        };

        archive: SpanArchive,
        source: heap.Owned(*value.ListHandle),
        /// The linker that links each word to its cell in the module's
        /// root.
        linker: env.SymbolLinker,
        frames: std.ArrayList(Frame) = .empty,

        /// Abandons an unfinished relink. Every element that any frame wrote
        /// is released through the release domain, and the sources are not
        /// changed.
        pub fn deinit(self: *RelinkCursor) void {
            const scratch = self.archive.allocator();
            const releases = self.archive.releaseDomain();
            for (self.frames.items) |*frame| frame.retire(scratch, releases);
            self.frames.deinit(scratch);
            self.source.deinit(releases, scratch);
            self.* = undefined;
        }

        pub fn advance(
            self: *RelinkCursor,
            work: *poll.WorkBudget,
        ) error{OutOfMemory}!RelinkProgress {
            const scratch = self.archive.allocator();
            // Each step charges the budget for exactly the work it does. As a
            // result, a budget of one unit processes one element, and an index
            // slice receives the whole remaining budget, instead of what is
            // left after the loop has already spent some of it.
            while (!work.exhausted()) {
                const top = &self.frames.items[self.frames.items.len - 1];
                const finished = switch (top.*) {
                    .code => |*frame| try self.stepCode(frame, work),
                    .dictionary => |*frame| try self.stepDictionary(frame, work),
                } orelse continue;
                self.frames.items.len -= 1;
                if (self.frames.items.len == 0) {
                    std.debug.assert(finished == .list);
                    // The cursor is left in a finished state instead of being
                    // invalidated, so that an owner that still holds the cursor
                    // disposes of it in the same way as on cancellation.
                    self.frames.deinit(scratch);
                    self.frames = .empty;
                    return .{ .complete = finished.list };
                }
                self.place(&self.frames.items[self.frames.items.len - 1], finished);
            }
            return .pending;
        }

        /// Processes one element of a code list, or publishes the finished
        /// copy in constant time. Returns the copy when it is published.
        fn stepCode(
            self: *RelinkCursor,
            frame: *CodeFrame,
            work: *poll.WorkBudget,
        ) error{OutOfMemory}!?value.Value {
            const count: usize = @intCast(frame.source.length());
            if (frame.position != count) {
                charge(work);
                const item = list.atUnchecked(.{ .list = frame.source }, frame.position);
                if (try self.rewrite(item)) |rewritten| {
                    appendOwned(&frame.output.building, rewritten);
                    frame.position += 1;
                }
                return null;
            }
            charge(work);
            if (frame.output == .building) {
                const rewritten = frame.output.building.finish();
                frame.output = .{ .ready_to_publish = rewritten };
            }
            const rewritten = frame.output.ready_to_publish;
            if (frame.spans) |spans| switch (try self.archive.publishSpans(spans, rewritten)) {
                .pending => return null,
                .published => {},
            };
            return .{ .list = rewritten };
        }

        /// Processes one key, one value, or one slice of the index, or
        /// publishes the finished dict in constant time. Returns the copy when
        /// it is published.
        fn stepDictionary(
            self: *RelinkCursor,
            frame: *DictFrame,
            work: *poll.WorkBudget,
        ) error{OutOfMemory}!?value.Value {
            const scratch = self.archive.allocator();
            const entries: usize = @intCast(frame.source.length());
            switch (frame.stage) {
                .entries => {
                    if (frame.position == entries * 2) {
                        frame.stage = .index;
                        return null;
                    }
                    charge(work);
                    const entry = frame.position / 2;
                    const on_key = frame.position % 2 == 0;
                    const builder = if (on_key) &frame.keys else &frame.vals;
                    if (builder.* == null) {
                        // A shared half has nothing to write. The position
                        // still costs one unit, so that skipping cannot exceed
                        // the budget.
                        frame.position += 1;
                        return null;
                    }
                    const item = if (on_key)
                        dict.keyAt(frame.source, entry)
                    else
                        dict.valueAt(frame.source, entry);
                    if (try self.rewrite(item)) |rewritten| {
                        appendOwned(&builder.*.?, rewritten);
                        frame.position += 1;
                    }
                    return null;
                },
                .index => {
                    const source_index = heap.dictStorageConst(frame.source).index() orelse {
                        frame.stage = .publish;
                        return null;
                    };
                    if (frame.index == null) frame.index = try scratch.alloc(u32, source_index.len);
                    const granted = work.take(source_index.len - frame.copied);
                    const end = frame.copied + granted;
                    @memcpy(frame.index.?[frame.copied..end], source_index[frame.copied..end]);
                    frame.copied = end;
                    if (frame.copied == source_index.len) frame.stage = .publish;
                    return null;
                },
                .publish => {
                    charge(work);
                    const payload = heap.dictStorageConst(frame.source).payload();
                    var builder = try heap.DictBuilder.init(scratch, entries);
                    // Nothing can fail after this point, so the references
                    // to the shared lists are taken here instead of when the
                    // frame was pushed. As a result, abandoning the frame
                    // before publication has nothing extra to release.
                    const keys = if (frame.keys) |*owned| owned.finish() else share: {
                        heap.incRef(payload.keys);
                        break :share payload.keys;
                    };
                    const vals = if (frame.vals) |*owned| owned.finish() else share: {
                        heap.incRef(payload.vals);
                        break :share payload.vals;
                    };
                    heap.incRef(payload.hashes);
                    const index = frame.index;
                    frame.index = null;
                    return .{ .dict = builder.finish(
                        .{ .keys = keys, .vals = vals, .hashes = payload.hashes },
                        index,
                    ) };
                },
            }
        }

        /// Returns the rewritten form of one element, or null if a frame for
        /// a nested container was pushed instead, so that the parent must
        /// wait for it.
        fn rewrite(
            self: *RelinkCursor,
            item: value.Value,
        ) error{OutOfMemory}!?value.Value {
            shared: switch (item) {
                // This is the only rewrite: a word occurrence inside the body
                // is linked in the module's root. A lowered locals operation
                // refers to no cell, so it keeps its operand. A quoted
                // occurrence stays quoted with its new link.
                .symbol => |reference| return if (env.localOperand(reference.link) != null) item else .{
                    .symbol = .{
                        .name = reference.name,
                        .link = (try self.linker.link(reference.name)) | (reference.link & if (env.isQuoted(reference.link)) env.quote_flag else 0),
                    },
                },
                .list => |nested| {
                    if (nested.kind() != .generic_spine) break :shared;
                    try self.pushCode(nested);
                    return null;
                },
                .dict => |nested| {
                    // A dict inside the body is also part of the body. This is
                    // what makes `{'a (k)} 'd setp` behave like
                    // `[(k)] 'd setp`. If neither half can hold a symbol, there
                    // is nothing to copy.
                    const payload = heap.dictStorageConst(nested).payload();
                    const rewrite_keys = payload.keys.kind() == .generic_spine;
                    const rewrite_vals = payload.vals.kind() == .generic_spine;
                    if (!rewrite_keys and !rewrite_vals) break :shared;
                    try self.pushDictionary(nested, rewrite_keys, rewrite_vals);
                    return null;
                },
                else => {},
            }
            heap.retainValue(item);
            return item;
        }

        fn place(self: *RelinkCursor, parent: *Frame, item: value.Value) void {
            _ = self;
            switch (parent.*) {
                .code => |*frame| {
                    appendOwned(&frame.output.building, item);
                    frame.position += 1;
                },
                .dictionary => |*frame| {
                    const builder = if (frame.position % 2 == 0) &frame.keys else &frame.vals;
                    appendOwned(&builder.*.?, item);
                    frame.position += 1;
                },
            }
        }

        fn pushCode(
            self: *RelinkCursor,
            source: *value.ListHandle,
        ) error{OutOfMemory}!void {
            const scratch = self.archive.allocator();
            var builder = try heap.ListBuilder(.generic_spine).initCode(
                scratch,
                0,
                @intCast(source.length()),
                self.archive.provenanceNamespace(),
            );
            errdefer builder.retirePartial(self.archive.releaseDomain());
            try self.frames.append(scratch, .{ .code = .{
                .source = source,
                .spans = self.archive.projection(source),
                .output = .{ .building = builder },
            } });
        }

        fn pushDictionary(
            self: *RelinkCursor,
            source: *value.DictHandle,
            rewrite_keys: bool,
            rewrite_vals: bool,
        ) error{OutOfMemory}!void {
            const scratch = self.archive.allocator();
            const entries: usize = @intCast(source.length());
            var keys: ?heap.ListBuilder(.generic_spine) = if (rewrite_keys)
                try .init(scratch, 0, entries)
            else
                null;
            errdefer if (keys) |*builder| builder.retirePartial(self.archive.releaseDomain());
            var vals: ?heap.ListBuilder(.generic_spine) = if (rewrite_vals)
                try .init(scratch, 0, entries)
            else
                null;
            errdefer if (vals) |*builder| builder.retirePartial(self.archive.releaseDomain());
            try self.frames.append(scratch, .{ .dictionary = .{
                .source = source,
                .keys = keys,
                .vals = vals,
            } });
        }
    };

    /// Returns a cursor that reads source into code lists. The reader stores
    /// this archive's namespace in each list while the list is still being
    /// constructed. The opaque issuer that assigns identities never leaves
    /// the archive. Workers keep this cursor and advance it in bounded steps.
    /// Synchronous reading for the host is done by `SpanArchiveOwner.read`.
    pub fn readCursor(
        self: *const SpanArchive,
        source_name: []const u8,
        source: []const u8,
        diag: *reader.Diag,
        symbol_linker: ?env.SymbolLinker,
    ) reader.ReadCursor {
        return .initCode(
            self.allocator(),
            self.releaseDomain(),
            source_name,
            source,
            diag,
            self.provenanceNamespace(),
            symbol_linker,
        );
    }

    pub fn rootMaterializer(
        self: *const SpanArchive,
        values: []const value.Value,
    ) list.GenericValueMaterializer {
        return .initCode(self.allocator(), values, self.provenanceNamespace());
    }

    /// The errors of an `AbsorbCursor`.
    pub const AbsorbError = error{ OutOfMemory, InvalidProvenance };
    pub const AbsorbProgress = poll.Progress(void);
    /// Moves the provenance and the source name of `parsed` into the archive,
    /// and takes ownership of `root` in its explicit `adopt` phase.
    pub const AbsorbCursor = struct {
        pub const ArtifactOwnership = enum { caller_owned, archive_owned };
        const Artifacts = union(enum) {
            caller: struct {
                root: value.Value,
                pending_entry: ?*Entry = null,
            },
            archive: *Entry,
        };

        archive: *SpanArchive,
        parsed: *reader.Parsed,
        artifacts: Artifacts,
        writer: reader.SpanTable.PutCursor,
        index_entries: ?reader.SpanTable.EntryList.Iterator = null,
        pending_identity_entry: ?*const reader.SpanTable.Entry = null,
        phase: enum { spans, entry, validate, reserve, adopt, assign, complete } = .spans,

        pub fn init(
            archive: *SpanArchive,
            parsed: *reader.Parsed,
            root: value.Value,
        ) AbsorbCursor {
            std.debug.assert(root == .list);
            return .{
                .archive = archive,
                .parsed = parsed,
                .artifacts = .{ .caller = .{ .root = root } },
                .writer = .init(&parsed.spans, archive.allocator(), root.list, parsed.spans.top),
            };
        }

        /// Ends the cursor and returns who owns the outermost list and the
        /// provenance. Before adoption, the caller still owns both inputs.
        /// After adoption, the archive keeps their storage, even if indexing
        /// was not finished.
        pub fn deinit(self: *AbsorbCursor) ArtifactOwnership {
            if (self.phase == .spans) self.writer.deinit();
            const ownership: ArtifactOwnership = switch (self.artifacts) {
                .caller => |caller| result: {
                    if (caller.pending_entry) |entry| self.archive.allocator().destroy(entry);
                    break :result .caller_owned;
                },
                .archive => .archive_owned,
            };
            self.* = undefined;
            return ownership;
        }

        pub fn advance(self: *AbsorbCursor, work: *poll.WorkBudget) AbsorbError!AbsorbProgress {
            return switch (self.phase) {
                .spans => switch (try self.writer.advance(work)) {
                    .pending => .pending,
                    .complete => result: {
                        self.writer.deinit();
                        if (self.parsed.spans.top.len != 0)
                            self.archive.allocator().free(self.parsed.spans.top);
                        self.parsed.spans.top = &.{};
                        self.phase = .entry;
                        break :result .pending;
                    },
                },
                .entry => result: {
                    const caller = &self.artifacts.caller;
                    const entry = try self.archive.allocator().create(Entry);
                    entry.* = .{
                        .root = caller.root,
                        .spans = self.parsed.spans,
                        .source_name = self.parsed.source_name,
                        .source = self.parsed.source.?,
                    };
                    caller.pending_entry = entry;
                    self.index_entries = self.parsed.spans.entries.iterator();
                    self.phase = .validate;
                    break :result .pending;
                },
                .validate => result: {
                    const span_entry = self.index_entries.?.next() orelse {
                        self.index_entries = null;
                        self.phase = .reserve;
                        break :result .pending;
                    };
                    if (!self.archive.privateState().validateAbsorptionHeader(span_entry.header))
                        return error.InvalidProvenance;
                    break :result .pending;
                },
                .reserve => result: {
                    // No identities are reserved in advance. Each entry that
                    // needs an identity takes exactly one, when it commits. A
                    // range reserved here would be lost after a later failure,
                    // after cancellation, and for every entry that is already
                    // indexed.
                    self.index_entries = self.parsed.spans.entries.iterator();
                    self.phase = .adopt;
                    break :result .pending;
                },
                .adopt => result: {
                    const entry = self.artifacts.caller.pending_entry.?;
                    self.archive.privateState().publish(entry);
                    self.artifacts = .{ .archive = entry };
                    self.parsed.spans = .init(self.archive.allocator());
                    self.parsed.source_name = &.{};
                    self.parsed.source = null;
                    self.phase = .assign;
                    break :result .pending;
                },
                .assign => result: {
                    if (self.pending_identity_entry == null) {
                        self.pending_identity_entry = self.index_entries.?.next() orelse {
                            self.phase = .complete;
                            break :result .complete;
                        };
                    }
                    const backing = self.archive.privateState();
                    var transaction = (try backing.beginIdentity(self.archive.allocator())) orelse
                        break :result .pending;
                    defer transaction.deinit();
                    // A header that this archive already indexes needs no
                    // identity, and the transaction returns the unused one
                    // immediately.
                    transaction.publishSpan(
                        self.artifacts.archive,
                        self.pending_identity_entry.?,
                    );
                    self.pending_identity_entry = null;
                    break :result .pending;
                },
                .complete => unreachable,
            };
        }
    };

    pub fn absorbCursor(
        self: *SpanArchive,
        parsed: *reader.Parsed,
        root: value.Value,
    ) AbsorbCursor {
        return .init(self, parsed, root);
    }

    /// The result of source ingestion: the outermost code list, or an
    /// incomplete read.
    pub const SourceIngestResult = union(enum) {
        complete: *value.ListHandle,
        incomplete: reader.Incomplete,
    };
    pub const SourceIngestProgress = poll.Progress(SourceIngestResult);
    pub const SourceIngestError = error{ OutOfMemory, Parse, InvalidProvenance };
    /// The state of the complete source-ingestion pipeline, which runs in
    /// bounded steps. It borrows the input bytes for its lifetime. It owns
    /// every reader, materializer, and absorption result until the archive
    /// adopts the finished outermost list. Synchronous bootstrap and
    /// scheduler drivers both advance this same pipeline.
    const SourceIngestBacking = struct {
        const ReadOutcome = union(enum) {
            parsed: reader.Parsed,
            incomplete: reader.Incomplete,
        };
        const Materializing = struct {
            parsed: reader.Parsed,
            materializer: list.GenericValueMaterializer,
        };
        const Absorbing = struct {
            parsed: reader.Parsed,
            root: value.Value,
            absorber: AbsorbCursor,
        };
        const RetirementOutcome = union(enum) {
            publish: *value.ListHandle,
            abandon,
        };
        const ParsedRetirement = union(enum) {
            ready: reader.Parsed,
            active: struct {
                parsed: reader.Parsed,
                cursor: reader.Parsed.RetireCursor,
            },

            fn advance(self: *ParsedRetirement) bool {
                return switch (self.*) {
                    .ready => |parsed| result: {
                        // SAFETY: the cursor is initialized immediately after
                        // its address-stable parsed owner is installed.
                        self.* = .{ .active = .{
                            .parsed = parsed,
                            .cursor = undefined,
                        } };
                        self.active.cursor = .init(&self.active.parsed);
                        break :result false;
                    },
                    .active => |*active| active.cursor.advance(),
                };
            }
        };
        const State = union(enum) {
            reading: *reader.ReadCursor,
            retiring_reader: struct {
                cursor: *reader.ReadCursor,
                outcome: ReadOutcome,
            },
            materializing: Materializing,
            absorbing: Absorbing,
            releasing_root: struct {
                parsed: reader.Parsed,
                root: value.Value,
            },
            retiring_parsed: struct {
                retirement: ParsedRetirement,
                outcome: RetirementOutcome,
            },
            complete: SourceIngestResult,
            retired,
        };

        archive: *SpanArchive,
        state: State,

        pub fn init(
            archive: *SpanArchive,
            source_name: []const u8,
            source: []const u8,
            diag: *reader.Diag,
            symbol_linker: ?env.SymbolLinker,
        ) error{OutOfMemory}!SourceIngestBacking {
            const cursor = try archive.allocator().create(reader.ReadCursor);
            cursor.* = archive.readCursor(source_name, source, diag, symbol_linker);
            return .{
                .archive = archive,
                .state = .{ .reading = cursor },
            };
        }

        fn retireParsed(
            self: *SourceIngestBacking,
            parsed: reader.Parsed,
            outcome: RetirementOutcome,
        ) void {
            self.state = .{ .retiring_parsed = .{
                .retirement = .{ .ready = parsed },
                .outcome = outcome,
            } };
        }

        /// Performs one bounded ingestion step. When it completes, the
        /// archive owns the returned outermost list, and every temporary
        /// parsed result has already been handed to bounded retirement.
        fn advance(self: *SourceIngestBacking, work: *poll.WorkBudget) SourceIngestError!SourceIngestProgress {
            return switch (self.state) {
                .reading => |cursor| switch (try cursor.advance(work)) {
                    .pending => .pending,
                    .complete => |read_result| result: {
                        self.state = .{ .retiring_reader = .{
                            .cursor = cursor,
                            .outcome = switch (read_result) {
                                .complete => |parsed| .{ .parsed = parsed },
                                .incomplete => |incomplete| .{ .incomplete = incomplete },
                            },
                        } };
                        break :result .pending;
                    },
                },
                .retiring_reader => |*retiring| result: {
                    if (!retiring.cursor.advanceRetirement()) break :result .pending;
                    self.archive.allocator().destroy(retiring.cursor);
                    switch (retiring.outcome) {
                        .parsed => |parsed| self.state = .{ .materializing = .{
                            .materializer = self.archive.rootMaterializer(parsed.values()),
                            .parsed = parsed,
                        } },
                        .incomplete => |incomplete| {
                            const completed: SourceIngestResult = .{ .incomplete = incomplete };
                            self.state = .{ .complete = completed };
                            break :result .{ .complete = completed };
                        },
                    }
                    break :result .pending;
                },
                .materializing => |*materializing| switch (try poll.advanceOne(&materializing.materializer)) {
                    .pending => .pending,
                    .complete => |root| result: {
                        materializing.materializer.deinit();
                        const parsed = materializing.parsed;
                        // SAFETY: the absorber is initialized immediately
                        // after its address-stable parsed owner is installed.
                        self.state = .{ .absorbing = .{
                            .parsed = parsed,
                            .root = root,
                            .absorber = undefined,
                        } };
                        self.state.absorbing.absorber = self.archive.absorbCursor(
                            &self.state.absorbing.parsed,
                            root,
                        );
                        break :result .pending;
                    },
                },
                .absorbing => |*absorbing| switch (try absorbing.absorber.advance(work)) {
                    .pending => .pending,
                    .complete => result: {
                        std.debug.assert(absorbing.absorber.deinit() == .archive_owned);
                        const parsed = absorbing.parsed;
                        const root_header = absorbing.root.list;
                        self.retireParsed(parsed, .{ .publish = root_header });
                        break :result .pending;
                    },
                },
                .retiring_parsed => |*retiring| result: {
                    if (!retiring.retirement.advance()) break :result .pending;
                    const root_header = switch (retiring.outcome) {
                        .publish => |header| header,
                        .abandon => unreachable,
                    };
                    const completed: SourceIngestResult = .{ .complete = root_header };
                    self.state = .{ .complete = completed };
                    break :result .{ .complete = completed };
                },
                .releasing_root, .complete, .retired => unreachable,
            };
        }

        /// Abandons ingestion in bounded steps. Returns true when nothing is
        /// left to release. The absorber decides who owns the outermost list.
        /// After an error that follows adoption, the local reference to the
        /// list is cleared before anything local is released. After an
        /// earlier error, this cursor releases the list.
        fn advanceRetirement(self: *SourceIngestBacking) bool {
            return switch (self.state) {
                .reading => |cursor| result: {
                    if (!cursor.advanceRetirement()) break :result false;
                    self.archive.allocator().destroy(cursor);
                    self.state = .retired;
                    break :result false;
                },
                .retiring_reader => |*retiring| result: {
                    if (!retiring.cursor.advanceRetirement()) break :result false;
                    self.archive.allocator().destroy(retiring.cursor);
                    switch (retiring.outcome) {
                        .parsed => |parsed| self.retireParsed(parsed, .abandon),
                        .incomplete => self.state = .retired,
                    }
                    break :result false;
                },
                .materializing => |*materializing| result: {
                    materializing.materializer.retire(self.archive.releaseDomain());
                    const parsed = materializing.parsed;
                    self.retireParsed(parsed, .abandon);
                    break :result false;
                },
                .absorbing => |*absorbing| result: {
                    const ownership = absorbing.absorber.deinit();
                    const parsed = absorbing.parsed;
                    const root = absorbing.root;
                    switch (ownership) {
                        .caller_owned => self.state = .{ .releasing_root = .{
                            .parsed = parsed,
                            .root = root,
                        } },
                        .archive_owned => self.retireParsed(parsed, .abandon),
                    }
                    break :result false;
                },
                .releasing_root => |releasing| result: {
                    self.archive.releaseDomain().releaseValue(releasing.root);
                    self.retireParsed(releasing.parsed, .abandon);
                    break :result false;
                },
                .retiring_parsed => |*retiring| result: {
                    if (!retiring.retirement.advance()) break :result false;
                    self.state = .retired;
                    break :result false;
                },
                .complete => result: {
                    self.state = .retired;
                    break :result false;
                },
                .retired => true,
            };
        }
    };

    /// A movable handle that owns the ingestion state, which is stored on the
    /// heap and never moves. `take` is the only way to move the handle. It
    /// consumes the old handle, so the state still has exactly one owner that
    /// destroys it, while internal cursors hold borrowed pointers into it.
    pub const SourceIngestCursor = enum(usize) {
        consumed = 0,
        _,

        fn fromBacking(owned: *SourceIngestBacking) SourceIngestCursor {
            return @fromBackingInt(@intCast(@intFromPtr(owned)));
        }
        fn backing(self: *const SourceIngestCursor) *SourceIngestBacking {
            std.debug.assert(self.* != .consumed);
            return @ptrFromInt(@backingInt(self.*));
        }
        pub fn take(self: *SourceIngestCursor) SourceIngestCursor {
            const moved = self.*;
            std.debug.assert(moved != .consumed);
            self.* = .consumed;
            return moved;
        }
        /// Advances ingestion. The reading phase charges `work` one unit per
        /// step. Every other phase performs one step per call.
        pub fn advance(self: *SourceIngestCursor, work: *poll.WorkBudget) SourceIngestError!SourceIngestProgress {
            const state = self.backing();
            const progress = try state.advance(work);
            if (progress == .complete) {
                const storage_allocator = state.archive.allocator();
                storage_allocator.destroy(state);
                self.* = .consumed;
            }
            return progress;
        }
        pub fn advanceRetirement(self: *SourceIngestCursor) bool {
            if (self.* == .consumed) return true;
            const state = self.backing();
            if (!state.advanceRetirement()) return false;
            const storage_allocator = state.archive.allocator();
            storage_allocator.destroy(state);
            self.* = .consumed;
            return true;
        }
    };

    pub fn sourceIngestCursor(
        self: *SpanArchive,
        source_name: []const u8,
        source: []const u8,
        diag: *reader.Diag,
        symbol_linker: ?env.SymbolLinker,
    ) error{OutOfMemory}!SourceIngestCursor {
        const backing = try self.allocator().create(SourceIngestBacking);
        errdefer self.allocator().destroy(backing);
        backing.* = try .init(self, source_name, source, diag, symbol_linker);
        return .fromBacking(backing);
    }

    pub fn locate(
        self: *const SpanArchive,
        header: *value.ListHandle,
        index: usize,
    ) ?LocatedSpan {
        var cursor = self.locateCursor(header, index);
        return poll.drive(?LocatedSpan, &cursor, .{});
    }

    pub const LocateProgress = poll.Progress(?LocatedSpan);
    pub const LocateCursor = struct {
        result: ?LocatedSpan,

        pub fn advance(self: *LocateCursor) LocateProgress {
            return .{ .complete = self.result };
        }
    };

    pub fn locateCursor(
        self: *const SpanArchive,
        header: *value.ListHandle,
        index: usize,
    ) LocateCursor {
        const indexed = self.privateState().indexed(header) orelse return .{ .result = null };
        if (index >= indexed.token_entry.spans.len) return .{ .result = null };
        return .{ .result = .{
            .source_name = indexed.archive_entry.source_name,
            .span = indexed.token_entry.spans[index],
        } };
    }

    /// Marks a quotation read from source as a helper body. Returns false if
    /// the quotation was built at run time, because such a quotation has no
    /// source entry to mark.
    pub fn markHelper(self: *const SpanArchive, header: *value.ListHandle) bool {
        return self.privateState().markHelper(header);
    }

    /// Whether `helper` marked this quotation.
    pub fn isHelper(self: *const SpanArchive, header: *value.ListHandle) bool {
        const indexed = self.privateState().indexed(header) orelse return false;
        return indexed.helper;
    }

    pub fn locateQuotationCursor(
        self: *const SpanArchive,
        header: *value.ListHandle,
    ) LocateCursor {
        const indexed = self.privateState().indexed(header) orelse return .{ .result = null };
        const span_entry = indexed.container_entry orelse return .{ .result = null };
        const span = span_entry.container_span.?;
        return .{ .result = .{
            .source_name = indexed.archive_entry.source_name,
            .span = span,
        } };
    }

    pub const SourceProgress = poll.Progress(?reader.SourceSlice);
    pub const SourceCursor = struct {
        source: ?reader.SourceSlice,

        pub fn advance(self: *SourceCursor) SourceProgress {
            const source = self.source orelse return .{ .complete = null };
            source.retain();
            self.source = null;
            return .{ .complete = source };
        }
    };

    pub fn sourceCursor(self: *const SpanArchive, header: *value.ListHandle) SourceCursor {
        const indexed = self.privateState().indexed(header) orelse return .{ .source = null };
        const span_entry = indexed.source_entry orelse return .{ .source = null };
        const range = span_entry.source_range.?;
        return .{ .source = indexed.archive_entry.source.slice(range.start, range.end) };
    }
};

/// Charges one unit for a step that the enclosing loop has already checked
/// the budget can pay for. The charge is kept outside the assert, so that it
/// is never a side effect inside an assert.
fn charge(work: *poll.WorkBudget) void {
    const paid = work.spend();
    std.debug.assert(paid);
}

/// Writes one element into a builder whose length counts its initialized
/// elements, so that retiring the builder releases exactly what was
/// written.
fn appendOwned(builder: *heap.ListBuilder(.generic_spine), item: value.Value) void {
    const written = builder.len();
    std.debug.assert(written < builder.capacity());
    builder.items()[written] = item;
    builder.setLen(written + 1);
}

comptime {
    heap.requireOpaqueHostOwnerRoot(SpanArchiveOwner, SpanArchiveOwnerState);
    heap.requireOpaqueWorkerFacade(SpanArchive, SpanArchiveState);
}

/// One archive with its own host owner, so that a test can hold two archives
/// at once and ask each view about the other's headers. The owner does not
/// move during the whole lifetime of the view that it created.
const ArchiveFixture = struct {
    owner: heap.HostOwner,
    archive_owner: SpanArchiveOwner,
    archive: SpanArchive,
    /// The environment whose core root the relinked symbols are linked in.
    /// Core is never retired.
    environment: env.Env,

    fn init(self: *ArchiveFixture, allocator: std.mem.Allocator) !void {
        self.* = .{
            .owner = .init(allocator),
            .archive_owner = .consumed,
            .archive = .invalid,
            .environment = .consumed,
        };
        self.archive_owner = try SpanArchiveOwner.init(&self.owner);
        errdefer self.archive_owner.deinit();
        self.archive = self.archive_owner.view();
        self.environment = try env.Env.init(&self.owner);
    }

    fn deinit(self: *ArchiveFixture) void {
        self.environment.deinit();
        self.archive_owner.deinit();
        self.owner.cleanup().drain();
    }

    fn linker(self: *ArchiveFixture) env.SymbolLinker {
        return self.environment.linker(self.environment.coreRootId());
    }

    /// Reads one source and absorbs it. Returns the outermost code list,
    /// which the archive owns.
    fn absorbSource(self: *ArchiveFixture, source: []const u8) !*value.ListHandle {
        var diag: reader.Diag = .{};
        var ingestion = try self.archive.sourceIngestCursor(
            "spans-test.ecl",
            source,
            &diag,
            null,
        );
        defer {
            while (!ingestion.advanceRetirement())
                _ = self.owner.domain().advance(256);
        }
        var work = poll.testing.budget(std.math.maxInt(usize));
        while (true) switch (try ingestion.advance(&work)) {
            .pending => _ = self.owner.domain().advance(256),
            .complete => |result| return switch (result) {
                .complete => |header| header,
                .incomplete => error.UnexpectedIncomplete,
            },
        };
    }

    /// Returns a code list in this archive's namespace that the reader never
    /// produced. Every generic reconstruction is such a list.
    fn rebuilt(self: *ArchiveFixture) !heap.OwnedValue {
        var materializer = self.archive.rootMaterializer(&.{.{ .int = 1 }});
        const root = try poll.testing.driveInSlices(value.Value, &materializer, 1);
        materializer.deinit();
        return .init(heap.hostDomain(self.owner.cleanup()), root);
    }
};

fn drive(fixture: *ArchiveFixture, cursor: *SpanArchive.RelinkCursor) !*value.ListHandle {
    _ = fixture;
    while (true) {
        var work = poll.testing.budget(4);
        switch (try cursor.advance(&work)) {
            .pending => {},
            .complete => |header| return header,
        }
    }
}

fn relinkForTest(
    fixture: *ArchiveFixture,
    header: *value.ListHandle,
) !SpanArchive.RelinkCursor {
    heap.incRef(header);
    return fixture.archive.relinkCursor(header, fixture.linker());
}

fn sourceIngestAllocationProbe(allocator: std.mem.Allocator) !void {
    var host = heap.HostOwner.init(allocator);
    defer host.cleanup().drain();
    var archive_owner = try SpanArchiveOwner.init(&host);
    defer archive_owner.deinit();
    var archive = archive_owner.view();
    var diag: reader.Diag = .{};
    var ingestion = try archive.sourceIngestCursor(
        "spans-ingest-oom.ecl",
        "(1) `one def",
        &diag,
        null,
    );
    defer {
        while (!ingestion.advanceRetirement())
            _ = host.domain().advance(256);
    }
    var work = poll.testing.budget(std.math.maxInt(usize));
    while (true) switch (try ingestion.advance(&work)) {
        .pending => _ = host.domain().advance(256),
        .complete => |result| switch (result) {
            .complete => return,
            .incomplete => return error.UnexpectedIncomplete,
        },
    };
}

test "spans: source ingestion propagates every allocation failure across adoption" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        sourceIngestAllocationProbe,
        .{},
    );
}

test "spans: public source ingestion handle relocates between advances" {
    var fixture: ArchiveFixture = undefined;
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();
    var diag: reader.Diag = .{};
    var ingestion = try fixture.archive.sourceIngestCursor(
        "spans-relocated-ingest.ecl",
        "(1) `one def",
        &diag,
        null,
    );
    var live = true;
    defer {
        if (live) while (true) {
            ingestion = ingestion.take();
            if (ingestion.advanceRetirement()) break;
            _ = fixture.owner.domain().advance(256);
        };
    }

    var advances: usize = 0;
    const root = while (true) : (advances += 1) {
        ingestion = ingestion.take();
        var work: poll.WorkBudget = .init(1);
        switch (try ingestion.advance(&work)) {
            .pending => _ = fixture.owner.domain().advance(256),
            .complete => |result| switch (result) {
                .complete => |header| break header,
                .incomplete => return error.UnexpectedIncomplete,
            },
        }
    };
    live = false;

    var abandoned = try fixture.archive.sourceIngestCursor(
        "spans-relocated-abandon.ecl",
        "(2) `two def",
        &diag,
        null,
    );
    var abandoned_live = true;
    defer {
        if (abandoned_live) while (true) {
            abandoned = abandoned.take();
            if (abandoned.advanceRetirement()) break;
            _ = fixture.owner.domain().advance(256);
        };
    }
    abandoned = abandoned.take();
    var one: poll.WorkBudget = .init(1);
    try std.testing.expect((try abandoned.advance(&one)) == .pending);
    while (true) {
        abandoned = abandoned.take();
        if (abandoned.advanceRetirement()) break;
        _ = fixture.owner.domain().advance(256);
    }
    abandoned_live = false;
    try std.testing.expect(advances != 0);
    try std.testing.expect(fixture.archive.projection(root) != null);
}

test "spans: a body the reader did not write re-scopes without spans" {
    var fixture: ArchiveFixture = undefined;
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const releases = heap.hostDomain(fixture.owner.cleanup());

    // Every generic reconstruction is a code list in this archive's namespace
    // that the reader never produced.
    var rebuilt = try fixture.rebuilt();
    defer rebuilt.deinit();
    try std.testing.expect(fixture.archive.projection(rebuilt.borrow().list) == null);
    var cursor = try relinkForTest(&fixture, rebuilt.borrow().list);
    const copy = try drive(&fixture, &cursor);
    cursor.deinit();
    defer releases.releaseHeader(copy);
    try std.testing.expect(copy != rebuilt.borrow().list);
    try std.testing.expect(fixture.archive.projection(copy) == null);
}

test "spans: re-scoping carries spans onto a copy that links every word" {
    var fixture: ArchiveFixture = undefined;
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const releases = heap.hostDomain(fixture.owner.cleanup());

    const root = try fixture.absorbSource("(1 +) `go def");
    var cursor = heap.Owned(SpanArchive.RelinkCursor).init(
        try relinkForTest(&fixture, root),
    );
    defer cursor.deinit(releases, fixture.archive.allocator());
    const copy = try drive(&fixture, cursor.borrowMut());
    cursor.deinit(releases, fixture.archive.allocator());
    defer releases.releaseHeader(copy);

    // The copy is a distinct header that reports the source's spans, so an
    // error raised inside the module body refers to the text that the reader
    // read.
    try std.testing.expect(copy != root);
    try std.testing.expect(fixture.archive.projection(copy) != null);
    // The source is unchanged.
    try std.testing.expect(fixture.archive.projection(root) != null);
    try std.testing.expectEqual(root.length(), copy.length());

    // Every word occurrence in the copy is linked in the requested root, and
    // the source's occurrences are not. The quoted name `go` stays quoted
    // with its new link.
    var words: usize = 0;
    var quoted: usize = 0;
    for (0..@as(usize, @intCast(copy.length()))) |index| {
        const item = list.atUnchecked(.{ .list = copy }, index);
        if (item != .symbol) continue;
        words += 1;
        const source = list.atUnchecked(.{ .list = root }, index).symbol.link;
        try std.testing.expectEqual(env.isQuoted(source), env.isQuoted(item.symbol.link));
        if (env.isQuoted(item.symbol.link)) quoted += 1;
        const linked = try fixture.linker().link(item.symbol.name);
        try std.testing.expect(linked != 0);
        try std.testing.expectEqual(linked, env.unquoted(item.symbol.link));
        try std.testing.expectEqual(@as(u32, 0), env.unquoted(source));
    }
    try std.testing.expect(words != 0);
    try std.testing.expectEqual(@as(usize, 1), quoted);
}

test "spans: every re-scope step is one budget unit, publication included" {
    var fixture: ArchiveFixture = undefined;
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const releases = heap.hostDomain(fixture.owner.cleanup());

    // The dict has more than `index_threshold` entries, so the copy also has
    // an index to copy. The test checks that no single step finishes the
    // whole copy.
    const root = try fixture.absorbSource(
        "{a (dup) b (dup) c (dup) d (dup) e (dup) f (dup) g (dup) h (dup) " ++
            "i (dup) j (dup) k (dup) l (dup) m (dup) n (dup) o (dup) p (dup) " ++
            "q (dup) r (dup)} `d def",
    );
    var cursor = heap.Owned(SpanArchive.RelinkCursor).init(
        try relinkForTest(&fixture, root),
    );
    defer cursor.deinit(releases, fixture.archive.allocator());

    // Each advance gets one unit. Every step (an element, an index slice, or
    // a container's publication) costs exactly one unit. Therefore the number
    // of advances equals the total work, and no advance hides a bulk pass.
    var steps: usize = 0;
    const copy = while (true) : (steps += 1) {
        var work: poll.WorkBudget = .init(1);
        switch (try cursor.borrowMut().advance(&work)) {
            .pending => {},
            .complete => |header| break header,
        }
    };
    cursor.deinit(releases, fixture.archive.allocator());
    defer releases.releaseHeader(copy);
    // Two top-level elements, the dict's 36 key/value positions, its index
    // slices, and one publication per container: many steps, none of them the
    // whole job.
    try std.testing.expect(steps > 36);
}

test "spans: settled span storage tracks only live copies" {
    var counting: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = @import("alloc_options").trace_frames }) = .init;
    {
        var fixture: ArchiveFixture = undefined;
        try fixture.init(counting.allocator());
        defer fixture.deinit();
        const releases = heap.hostDomain(fixture.owner.cleanup());
        const root = try fixture.absorbSource("(1 +) `go def (2 +) `go2 def");

        // Each round relinks the same body and immediately drops the copy, so
        // no copy is ever live at the same time as another. Warm past the first
        // directory page, then do sixteen times as many rounds: identities are
        // recycled when their header retires, so the second batch must not add
        // a directory page per 256 rounds the way a history-proportional
        // directory would.
        for (0..64) |_| {
            var cursor = try relinkForTest(&fixture, root);
            releases.releaseHeader(try drive(&fixture, &cursor));
            cursor.deinit();
            // Recycling happens at destruction, and destruction is deferred
            // retirement work: settling it is what makes the identity free.
            fixture.owner.cleanup().drain();
        }
        const warmed = counting.total_requested_bytes;
        for (0..1024) |_| {
            var cursor = try relinkForTest(&fixture, root);
            releases.releaseHeader(try drive(&fixture, &cursor));
            cursor.deinit();
            fixture.owner.cleanup().drain();
        }
        try std.testing.expect(counting.total_requested_bytes <= warmed + 4096);
    }
    try std.testing.expectEqual(.ok, counting.deinit());
}

test "spans: one reclamation root has one code provenance owner" {
    var owner: heap.HostOwner = .init(std.testing.allocator);
    defer owner.cleanup().drain();
    var first = try SpanArchiveOwner.init(&owner);
    // A second archive on the same root is refused rather than replacing the
    // first's retirement hook, in every build mode.
    try std.testing.expectError(
        error.CodeProvenanceTaken,
        SpanArchiveOwner.init(&owner),
    );
    first.deinit();
    // And once the first releases its receipt the root is free again.
    var second = try SpanArchiveOwner.init(&owner);

    // A receipt identifies one issuance independently of owner addresses: replaying the first
    // archive's receipt cannot detach the second's registration, so the
    // surviving archive keeps recycling its index entries.
    var stale: heap.HostOwner.CodeRetirementRegistration = @fromBackingInt(@intCast(1));
    owner.detachCodeRetirement(&stale);
    try std.testing.expectError(
        error.CodeProvenanceTaken,
        SpanArchiveOwner.init(&owner),
    );
    second.deinit();
}

test "spans: an abandoned re-scope releases its partial copy" {
    var fixture: ArchiveFixture = undefined;
    try fixture.init(std.testing.allocator);
    defer fixture.deinit();

    const root = try fixture.absorbSource(
        "(1 (2 (3 dup) dup) dup) `go def {a (k) b (j)} `d def",
    );

    // One unit of work, then abandon: the frames hold rewritten values, freshly
    // built nested headers, and a partly copied index, and every one of them
    // goes back. The test allocator reports a leak if any does not.
    for (1..24) |steps| {
        var cursor = try relinkForTest(&fixture, root);
        for (0..steps) |_| {
            var work: poll.WorkBudget = .init(1);
            if (try cursor.advance(&work) == .complete) unreachable;
        }
        cursor.deinit();
    }
}
