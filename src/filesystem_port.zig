//! Session-owned filesystem authority behind named root directory handles.
//!
//! A `Config` declares directories once, at Session construction; every
//! later operation is descriptor-relative to the retained handle for the root
//! an ECL program selects by symbol. The resolver walks one component per step
//! with `O_NOFOLLOW`, splices symlink targets into its own bounded input, and
//! keeps a handle stack anchored at the root so a relative `..` can pop only
//! within the capability. No path string is ever turned back into an absolute
//! host path after construction, and no operation reopens a root by name.
//!
//! The same file also owns the bounded read, staging, and atomic publication
//! primitives shared by the `fs` module, archive extraction, and the package
//! store, so the no-clobber and exchange contracts have exactly one
//! implementation per platform.

const std = @import("std");
const builtin = @import("builtin");
const external = @import("external.zig");
const intern = @import("intern.zig");
const heap = @import("heap.zig");
const Value = @import("value.zig").Value;

pub const Limits = struct {
    max_transfer_bytes: u64 = 1 << 30,
    max_stream_transfer_bytes: u64 = 1 << 30,
    max_directory_entries: usize = 100_000,
    max_directory_name_bytes: usize = 64 << 20,
    max_live_operations: usize = 64,
    max_symlink_expansions: usize = 40,
    max_resolved_path_bytes: usize = 64 << 10,
};

/// One borrowed root description. `FilesystemOwner.init` copies the name and
/// opens the directory once; the path is never consulted again.
pub const Root = struct {
    name: []const u8,
    absolute_path: []const u8,
};

/// Named directories and operation limits. An empty root list uses the current directory as `cwd`.
pub const Configuration = Config;
pub const Config = struct {
    roots: []const Root = &.{},
    limits: Limits = .{},
};

pub const InitError = error{ OutOfMemory, InvalidConfig };

pub fn backendSupported() bool {
    return switch (builtin.os.tag) {
        .linux, .macos => true,
        else => false,
    };
}

/// The bounded transfer quantum for reads, writes, and copies.
pub const transfer_quantum: usize = 64 * 1024;
/// The maximum number of directory entries that one driver advance reads.
pub const listing_batch_entries: usize = 256;
/// The maximum number of directory name bytes that one driver advance reads.
pub const listing_batch_bytes: usize = 64 * 1024;

const OwnedRoot = struct {
    name: []u8,
    symbol: u32,
    dir: std.Io.Dir,
};

/// The Session's filesystem authority. Fibers never receive this owner.
/// Instead, they receive the opaque `external.FilesystemAccess` and use the
/// narrow functions below.
pub const FilesystemOwner = struct {
    host: *const heap.HostCleanup,
    io: std.Io,
    roots: []OwnedRoot,
    limits: Limits,
    /// Guards `live` and the admission queue.
    mutex: std.Io.Mutex = .init,
    /// The number of admission permits that admitted operations hold,
    /// including permits handed to a queued operation that has not yet resumed.
    live: usize = 0,
    queue_first: ?*Admission = null,
    queue_last: ?*Admission = null,
    directory_issuer: *@import("resource_issuer.zig").Identity,

    pub fn init(
        host: *const heap.HostCleanup,
        io: std.Io,
        config: Config,
    ) InitError!FilesystemOwner {
        const allocator = host.allocator();
        if (comptime !backendSupported()) return error.InvalidConfig;
        try validateLimits(config.limits);
        const cwd = if (config.roots.len == 0)
            std.process.currentPathAlloc(io, allocator) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidConfig,
            }
        else
            null;
        defer if (cwd) |path| allocator.free(path);
        const configured_roots = if (cwd) |path|
            &[_]Root{.{ .name = "cwd", .absolute_path = path }}
        else
            config.roots;
        for (configured_roots, 0..) |root, index| {
            if (!validRootName(root.name)) return error.InvalidConfig;
            if (!std.fs.path.isAbsolute(root.absolute_path) or
                std.mem.indexOfScalar(u8, root.absolute_path, 0) != null)
                return error.InvalidConfig;
            for (configured_roots[0..index]) |prior| {
                if (std.mem.eql(u8, prior.name, root.name)) return error.InvalidConfig;
            }
        }
        const roots = try allocator.alloc(OwnedRoot, configured_roots.len);
        var initialized: usize = 0;
        errdefer {
            for (roots[0..initialized]) |*root| {
                root.dir.close(io);
                allocator.free(root.name);
            }
            allocator.free(roots);
        }
        for (configured_roots, roots) |root, *owned| {
            const name = try allocator.dupe(u8, root.name);
            errdefer allocator.free(name);
            const symbol = try intern.intern(root.name);
            // A configured root path is trusted host input and may resolve
            // through host symlinks exactly once, here. Authority is the
            // retained handle from this point on.
            const dir = std.Io.Dir.cwd().openDir(io, root.absolute_path, .{ .iterate = true }) catch
                return error.InvalidConfig;
            owned.* = .{
                .name = name,
                .symbol = symbol,
                .dir = dir,
            };
            initialized += 1;
        }
        const directory_issuer = try @import("resource_issuer.zig").Identity.create(allocator);
        return .{
            .host = host,
            .io = io,
            .roots = roots,
            .limits = config.limits,
            .directory_issuer = directory_issuer,
        };
    }

    pub fn deinit(self: *FilesystemOwner) void {
        self.directory_issuer.release();
        std.debug.assert(self.live == 0 and self.queue_first == null);
        for (self.roots) |*root| {
            root.dir.close(self.io);
            self.host.allocator().free(root.name);
        }
        self.host.allocator().free(self.roots);
        self.* = undefined;
    }

    pub fn access(self: *FilesystemOwner) *external.FilesystemAccess {
        return @ptrCast(self);
    }

    /// Admits `request` or queues it. A new request takes a free permit only when
    /// no request is queued, so a new request can never take a permit ahead of a
    /// request that is already waiting.
    fn admitLocked(self: *FilesystemOwner, request: *Admission) void {
        if (self.queue_first == null and self.live < self.limits.max_live_operations) {
            self.live += 1;
            request.state = .admitted;
            return;
        }
        request.state = .queued;
        request.previous = self.queue_last;
        request.next = null;
        if (self.queue_last) |last| last.next = request else self.queue_first = request;
        self.queue_last = request;
    }

    fn unlinkLocked(self: *FilesystemOwner, request: *Admission) void {
        if (request.previous) |previous| previous.next = request.next else self.queue_first = request.next;
        if (request.next) |next| next.previous = request.previous else self.queue_last = request.previous;
        request.previous = null;
        request.next = null;
    }

    /// Releases one permit. When a request is queued, the permit passes directly
    /// to the oldest queued request and never becomes free. The wake runs under
    /// the lock, as it does in `external.WaitList`, because delivering a wake
    /// never cancels a registration inline.
    fn releasePermitLocked(self: *FilesystemOwner) void {
        const head = self.queue_first orelse {
            std.debug.assert(self.live != 0);
            self.live -= 1;
            return;
        };
        self.unlinkLocked(head);
        head.state = .admitted;
        if (head.waiter) |target| target.wake(.ready);
    }
};

comptime {
    heap.requireSingleHostCapability(FilesystemOwner);
}

fn validateLimits(limits: Limits) InitError!void {
    if (limits.max_transfer_bytes == 0 or limits.max_stream_transfer_bytes == 0 or limits.max_directory_entries == 0 or
        limits.max_directory_name_bytes == 0 or limits.max_live_operations == 0 or
        limits.max_symlink_expansions == 0 or limits.max_resolved_path_bytes == 0)
        return error.InvalidConfig;
    if (limits.max_transfer_bytes > std.math.maxInt(usize)) return error.InvalidConfig;
}

/// Whether `name` is a valid filesystem root name. Programs write a root name
/// as an ECL symbol, so it must be valid UTF-8, printable, and free of
/// delimiters.
pub fn validRootName(name: []const u8) bool {
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |byte| {
        if (byte <= ' ' or byte == 0x7f) return false;
        if (std.mem.indexOfScalar(u8, "()[]{}\"'#", byte) != null) return false;
    }
    return true;
}

fn ownerFromAccess(access_value: *external.FilesystemAccess) *FilesystemOwner {
    return @ptrCast(@alignCast(access_value));
}

/// Creates a lock resource for `file`, which holds an acquired advisory lock.
/// This function takes ownership of `file` on success and on failure.
pub fn adoptLock(access_value: *external.FilesystemAccess, scope: *@import("scheduler.zig").TaskScope, file: std.Io.File) error{ OutOfMemory, ScopeClosing }!@import("value.zig").Value {
    return @import("directory_resource.zig").adoptLock(access_value, scope, file);
}

/// Returns the issuer identity, which holds the allocator and the identity
/// counter for resources, without a new reference.
pub fn resourceIssuer(access_value: *external.FilesystemAccess) *@import("resource_issuer.zig").Identity {
    return ownerFromAccess(access_value).directory_issuer;
}

/// Queues the backend cleanup of `resource` in the issuing Session's release
/// domain, which performs it in bounded steps.
pub fn retireHandle(access_value: *external.FilesystemAccess, resource: anytype, node: *heap.ReleaseDomain.Retirement) void {
    heap.hostDomain(ownerFromAccess(access_value).host).retire(resource, node);
}

/// Opens an absolute host path as a new filesystem root. Later access is
/// confined beneath the returned directory handle. A relative path is
/// refused, so no path gains authority from the process's working directory.
pub fn openHostDirectory(access_value: *external.FilesystemAccess, path: []const u8) union(enum) { directory: std.Io.Dir, failed: Reason } {
    const owner = ownerFromAccess(access_value);
    if (path.len == 0 or path.len > owner.limits.max_resolved_path_bytes or !std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null)
        return .{ .failed = .invalid_path };
    return .{ .directory = std.Io.Dir.cwd().openDir(owner.io, path, .{ .iterate = true }) catch |err| return .{ .failed = reasonForError(err) } };
}

/// A borrowed handle to a configured filesystem root. The Session's filesystem
/// owner keeps owning the root's descriptor until every admitted operation has
/// been cleaned up.
pub const RootHandle = opaque {
    fn state(self: *RootHandle) *OwnedRoot {
        return @ptrCast(@alignCast(self));
    }
    pub fn dir(self: *RootHandle) std.Io.Dir {
        return self.state().dir;
    }
    pub fn name(self: *RootHandle) []const u8 {
        return self.state().name;
    }
    pub fn same(self: *RootHandle, other: *RootHandle) bool {
        return self == other;
    }
};
fn rootHandle(root: *OwnedRoot) *RootHandle {
    return @ptrCast(root);
}

pub fn findRoot(access_value: *external.FilesystemAccess, symbol: u32) ?*RootHandle {
    const owner = ownerFromAccess(access_value);
    for (owner.roots) |*root| if (root.symbol == symbol) return rootHandle(root);
    return null;
}

/// The filesystem root that an operation uses: either a configured root or a
/// leased directory resource. Both variants hold only roots whose authority
/// has already been checked. `deinit` releases the lease of a directory
/// resource.
pub const RootSelection = union(enum) {
    named: *RootHandle,
    resource: *@import("directory_resource.zig").Lease,
    pub fn dir(self: RootSelection) std.Io.Dir {
        return switch (self) {
            .named => |root| root.dir(),
            .resource => |lease| lease.dir(),
        };
    }
    pub fn deinit(self: RootSelection) void {
        switch (self) {
            .named => {},
            .resource => |lease| lease.deinit(),
        }
    }
};
pub fn isRoot(item: Value) bool {
    return item == .symbol or @import("directory_resource.zig").isDirectory(item);
}
pub fn selectRoot(access_value: *external.FilesystemAccess, item: Value) error{ OutOfMemory, UnknownRoot, Closed, Io }!RootSelection {
    if (item == .symbol) return .{ .named = findRoot(access_value, item.symbol.name) orelse return error.UnknownRoot };
    return .{ .resource = try @import("directory_resource.zig").acquire(item) };
}

pub fn limitsOf(access_value: *external.FilesystemAccess) Limits {
    return ownerFromAccess(access_value).limits;
}

pub fn hostIo(access_value: *external.FilesystemAccess) std.Io {
    return ownerFromAccess(access_value).io;
}

/// One operation's place in the Session's live-operation limit. Requests past
/// the limit wait in arrival order, and a released permit passes directly to the
/// oldest waiter. Only host work that runs to completion without waiting on
/// another operation holds a permit, so a holder never waits on a waiter and the
/// queue cannot deadlock.
///
/// The queue links into this value, so it must stay at one address from its
/// first `poll` until `release`. It is its own readiness source for the parked
/// task: the scheduler ends that registration while delivering the wake or
/// cancellation, before the holder can resume or retire.
pub const Admission = struct {
    owner: ?*FilesystemOwner = null,
    state: enum { idle, queued, admitted } = .idle,
    previous: ?*Admission = null,
    next: ?*Admission = null,
    waiter: ?external.WakeTarget = null,

    pub const Poll = union(enum) {
        admitted,
        /// Park on this source, then poll again.
        queued: external.ReadinessSource,
    };

    /// Requests admission on the first call, and reports the request's state
    /// on later calls.
    pub fn poll(self: *Admission, access_value: *external.FilesystemAccess) Poll {
        const owner = ownerFromAccess(access_value);
        std.debug.assert(self.owner == null or self.owner == owner);
        self.owner = owner;
        std.Io.Threaded.mutexLockUncancelable(&owner.mutex);
        defer std.Io.Threaded.mutexUnlock(&owner.mutex);
        if (self.state == .idle) owner.admitLocked(self);
        return switch (self.state) {
            .idle => unreachable,
            .admitted => .admitted,
            .queued => .{ .queued = external.readinessSource(Admission, self, 0) },
        };
    }

    /// Leaves the queue, or passes the held permit on. Calling it more than once
    /// is safe. Every holder calls it during final cleanup, and may call it
    /// earlier when it no longer needs the permit.
    pub fn release(self: *Admission) void {
        const owner = self.owner orelse return;
        std.Io.Threaded.mutexLockUncancelable(&owner.mutex);
        defer std.Io.Threaded.mutexUnlock(&owner.mutex);
        std.debug.assert(self.waiter == null);
        switch (self.state) {
            .idle => {},
            .queued => owner.unlinkLocked(self),
            .admitted => owner.releasePermitLocked(),
        }
        self.state = .idle;
    }

    pub fn retainReadiness(_: *Admission) void {}
    pub fn releaseReadiness(_: *Admission) void {}

    pub fn registerReadiness(self: *Admission, _: u64, target: external.WakeTarget) external.RegisterError!external.RegisterResult {
        const owner = self.owner.?;
        std.Io.Threaded.mutexLockUncancelable(&owner.mutex);
        defer std.Io.Threaded.mutexUnlock(&owner.mutex);
        if (self.state == .admitted) return .{ .ready = .ready };
        std.debug.assert(self.state == .queued and self.waiter == null);
        target.retain();
        self.waiter = target;
        return .{ .registered = external.readinessRegistration(Admission, self) };
    }

    pub fn cancelReadiness(self: *Admission) void {
        const owner = self.owner.?;
        std.Io.Threaded.mutexLockUncancelable(&owner.mutex);
        const target = self.waiter;
        self.waiter = null;
        std.Io.Threaded.mutexUnlock(&owner.mutex);
        if (target) |waiter| waiter.release();
    }
};

/// The closed portable failure vocabulary. Host error names never reach a
/// program as data; every syscall failure maps here exactly once.
pub const Reason = enum {
    invalid_path,
    unknown_root,
    not_found,
    already_exists,
    not_directory,
    is_directory,
    not_regular,
    not_empty,
    symlink_loop,
    symlink_escape,
    invalid_utf8,
    limit,
    access_denied,
    read_only,
    no_space,
    busy,
    cross_device,
    unsupported,
    changed,
    io,

    pub fn symbol(self: Reason) []const u8 {
        return switch (self) {
            .invalid_path => "invalid-path",
            .unknown_root => "unknown-root",
            .not_found => "not-found",
            .already_exists => "already-exists",
            .not_directory => "not-directory",
            .is_directory => "is-directory",
            .not_regular => "not-regular",
            .not_empty => "not-empty",
            .symlink_loop => "symlink-loop",
            .symlink_escape => "symlink-escape",
            .invalid_utf8 => "invalid-utf8",
            .access_denied => "access-denied",
            .read_only => "read-only",
            .no_space => "no-space",
            .cross_device => "cross-device",
            else => @tagName(self),
        };
    }

    pub fn message(self: Reason) []const u8 {
        return switch (self) {
            .invalid_path => "path is not a canonical relative path",
            .unknown_root => "unknown filesystem root",
            .not_found => "entry does not exist",
            .already_exists => "entry already exists",
            .not_directory => "entry is not a directory",
            .is_directory => "entry is a directory",
            .not_regular => "entry is not a regular file",
            .not_empty => "directory is not empty",
            .symlink_loop => "symlink expansion limit reached",
            .symlink_escape => "symlink target escapes the root",
            .invalid_utf8 => "bytes are not valid UTF-8",
            .limit => "filesystem operation limit reached",
            .access_denied => "host denied access",
            .read_only => "filesystem is read-only",
            .no_space => "filesystem has no space",
            .busy => "entry is busy",
            .cross_device => "operation crosses devices",
            .unsupported => "operation is unsupported by the host",
            .changed => "entry changed during the operation",
            .io => "host filesystem operation failed",
        };
    }
};

/// The one mapping from Zig host errors to the portable vocabulary.
pub fn reasonForError(err: anyerror) Reason {
    return switch (err) {
        error.FileNotFound => .not_found,
        error.PathAlreadyExists => .already_exists,
        error.NotDir => .not_directory,
        error.IsDir => .is_directory,
        error.DirNotEmpty => .not_empty,
        error.SymLinkLoop => .symlink_loop,
        error.AccessDenied, error.PermissionDenied => .access_denied,
        error.ReadOnlyFileSystem => .read_only,
        error.NoSpaceLeft, error.DiskQuota => .no_space,
        error.FileBusy, error.DeviceBusy, error.PipeBusy, error.WouldBlock => .busy,
        error.CrossDevice => .cross_device,
        error.OperationUnsupported, error.Unsupported, error.FileLocksUnsupported => .unsupported,
        error.NameTooLong,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        error.LinkQuotaExceeded,
        error.FileTooBig,
        => .limit,
        else => .io,
    };
}

pub const PathClass = enum { root, entry };

/// The canonical `fs` path grammar. `.` denotes the root itself; every other
/// path is one or more nonempty components separated by exactly one `/`, with
/// no `.`, `..`, NUL, leading, trailing, or repeated separators. Normalization
/// is never applied here: a caller normalizes first and accepts the result
/// separately, so a string is never treated as proof of containment.
pub fn classifyPath(path: []const u8) error{InvalidPath}!PathClass {
    if (std.mem.eql(u8, path, ".")) return .root;
    if (path.len == 0 or path[0] == '/' or path[path.len - 1] == '/') return error.InvalidPath;
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidPath;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or
            std.mem.eql(u8, component, "..") or
            std.mem.indexOfScalar(u8, component, 0) != null)
            return error.InvalidPath;
    }
    return .entry;
}

/// One directory handle reached by resolution. The configured root is
/// borrowed from its owner; every other handle was opened by the resolver and
/// is closed by whoever takes it.
pub const ParentHandle = struct {
    dir: std.Io.Dir,
    owned: bool,

    pub fn close(self: *ParentHandle, io: std.Io) void {
        if (self.owned) self.dir.close(io);
        self.owned = false;
    }
};

pub const Resolved = union(enum) {
    /// The path denotes a directory the walker already holds open: the root
    /// itself, or a directory reached through a symlink target ending in `.`
    /// or `..`.
    directory: ParentHandle,
    /// The path denotes `name` inside `parent`; the final entry has not been
    /// followed and may be absent.
    entry: struct {
        parent: ParentHandle,
        name: []u8,
    },

    pub fn deinit(self: *Resolved, allocator: std.mem.Allocator, io: std.Io) void {
        switch (self.*) {
            .directory => |*handle| handle.close(io),
            .entry => |*entry| {
                entry.parent.close(io);
                allocator.free(entry.name);
            },
        }
        self.* = undefined;
    }
};

pub const ResolveMode = enum {
    /// Follow a symlink in the final component, within the root. The result
    /// identifies the object that the chain of links reaches.
    follow_final,
    /// Return the final entry without following it, so that the operation
    /// acts on the link itself.
    no_follow_final,
};

pub const StepProgress = union(enum) {
    pending,
    complete: Resolved,
    failed: Reason,
};

pub const ResolverInitError = error{ OutOfMemory, PathTooLong };

/// The resolver's remaining input, which is charged against one byte budget.
/// The initial path is charged when the resolver is constructed, and each
/// spliced link target is charged before it replaces the text. As a result, a
/// resolver never holds more bytes than the host limit allows.
const BoundedPath = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    index: usize = 0,
    charged: usize,
    limit: usize,

    fn init(allocator: std.mem.Allocator, path: []const u8, limit: usize) ResolverInitError!BoundedPath {
        if (path.len > limit) return error.PathTooLong;
        const bytes = try allocator.dupe(u8, path);
        return .{ .allocator = allocator, .bytes = bytes, .charged = path.len, .limit = limit };
    }

    fn deinit(self: *BoundedPath) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    fn remaining(self: *const BoundedPath) []const u8 {
        return self.bytes[self.index..];
    }

    const SpliceOutcome = enum { spliced, limit };

    /// Replaces the text from `component_end` onward with `target/rest`, and
    /// charges the target's length. Returns `limit` without changing anything
    /// when the budget cannot cover the target.
    fn splice(self: *BoundedPath, target: []const u8, component_end: usize) error{OutOfMemory}!SpliceOutcome {
        const total = std.math.add(usize, self.charged, target.len) catch return .limit;
        if (total > self.limit) return .limit;
        const rest = self.bytes[component_end..];
        const spliced = try self.allocator.alloc(u8, target.len + 1 + rest.len);
        @memcpy(spliced[0..target.len], target);
        spliced[target.len] = '/';
        @memcpy(spliced[target.len + 1 ..], rest);
        self.allocator.free(self.bytes);
        self.bytes = spliced;
        self.index = 0;
        self.charged = total;
        return .spliced;
    }
};

/// A resumable path resolver that opens each component relative to its parent
/// descriptor. Its state holds the remaining path text, which is charged
/// against a budget and into which symlink targets are spliced. The state also
/// holds the borrowed root and a chunked stack of owned parent descriptors.
pub const Resolver = struct {
    state: *ResolverState,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, path_text: []const u8, resolver_limits: Limits, mode: ResolveMode) ResolverInitError!Resolver {
        const state = try allocator.create(ResolverState);
        errdefer allocator.destroy(state);
        state.* = try ResolverState.init(allocator, io, root, path_text, resolver_limits, mode);
        return .{ .state = state };
    }

    pub fn step(self: *Resolver) error{OutOfMemory}!StepProgress {
        return self.state.step();
    }
    pub fn createParents(self: *Resolver) void {
        self.state.createParents();
    }

    /// Destroys this resolver by handing its state, and every remaining
    /// descriptor, to `releases` for retirement in bounded steps. This does not
    /// allocate, so it works on cancellation and on failure.
    pub fn retire(self: *Resolver, releases: *heap.ReleaseDomain) void {
        releases.retire(self.state, &self.state.retirement);
        // SAFETY: retirement consumes this handle; it must not be used again.
        self.* = undefined;
    }

    /// Destroys this resolver and drains the release domain, which blocks.
    /// Only a holder of the host's cleanup authority can call this function.
    /// Evaluated code can only queue retirement through `retire`.
    pub fn deinit(self: *Resolver, host: *const heap.HostCleanup) void {
        self.retire(heap.hostDomain(host));
        host.drain();
    }
};

const ResolverState = struct {
    retirement: heap.ReleaseDomain.Retirement = .{},
    allocator: std.mem.Allocator,
    io: std.Io,
    limits: Limits,
    mode: ResolveMode,
    root: std.Io.Dir,
    stack: @import("poll.zig").ChunkStack(std.Io.Dir),
    path: BoundedPath,
    expansions: usize = 0,
    create_missing: bool = false,

    /// Creates the resolver state. It returns `error.PathTooLong` for a path
    /// longer than the resolver byte limit, before it opens any handle.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        root: std.Io.Dir,
        path_text: []const u8,
        resolver_limits: Limits,
        mode: ResolveMode,
    ) ResolverInitError!ResolverState {
        var path = try BoundedPath.init(allocator, path_text, resolver_limits.max_resolved_path_bytes);
        errdefer path.deinit();
        return .{
            .allocator = allocator,
            .io = io,
            .limits = resolver_limits,
            .mode = mode,
            .root = root,
            .stack = .init(allocator),
            .path = path,
        };
    }

    pub fn advanceRetirement(releases: *heap.ReleaseDomain, allocator: std.mem.Allocator, self: *ResolverState) bool {
        if (self.stack.pop()) |dir| {
            dir.close(self.io);
            return false;
        }
        self.stack.retire(releases);
        self.path.deinit();
        allocator.destroy(self);
        return true;
    }

    /// Makes the resolver create missing intermediate directories. Creation
    /// keeps the same descriptor confinement and symlink checks as ordinary
    /// resolution.
    pub fn createParents(self: *ResolverState) void {
        self.create_missing = true;
    }

    fn top(self: *ResolverState) std.Io.Dir {
        return if (self.stack.topPtr()) |dir| dir.* else self.root;
    }

    /// Removes and returns the innermost owned handle, or returns the root,
    /// which stays borrowed, when no owned handle remains.
    fn takeTop(self: *ResolverState) ParentHandle {
        return if (self.stack.pop()) |dir| .{ .dir = dir, .owned = true } else .{ .dir = self.root, .owned = false };
    }

    /// Performs one resolution step, which makes at most one metadata or open
    /// syscall.
    pub fn step(self: *ResolverState) error{OutOfMemory}!StepProgress {
        const pending = self.path.bytes;
        while (self.path.index < pending.len and pending[self.path.index] == '/')
            self.path.index += 1;
        if (self.path.index == pending.len) {
            // A spliced target ended in a separator or dot component; the
            // object is the directory currently held.
            return .{ .complete = .{ .directory = self.takeTop() } };
        }
        const start = self.path.index;
        const end = std.mem.indexOfScalarPos(u8, pending, start, '/') orelse pending.len;
        const component = pending[start..end];
        const last = std.mem.indexOfNone(u8, pending[end..], "/") == null;
        if (std.mem.eql(u8, component, ".")) {
            self.path.index = end;
            if (last) return .{ .complete = .{ .directory = self.takeTop() } };
            return .pending;
        }
        if (std.mem.eql(u8, component, "..")) {
            if (self.stack.isEmpty()) return .{ .failed = .symlink_escape };
            const popped = self.stack.pop().?;
            popped.close(self.io);
            self.path.index = end;
            if (last) return .{ .complete = .{ .directory = self.takeTop() } };
            return .pending;
        }
        if (std.mem.indexOfScalar(u8, component, 0) != null) return .{ .failed = .invalid_path };
        if (last and self.mode == .no_follow_final) return self.completeEntry(component);
        const info = self.top().statFile(self.io, component, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                if (last) return self.completeEntry(component);
                if (self.create_missing) {
                    self.top().createDir(self.io, component, .default_dir) catch |create_err| switch (create_err) {
                        error.PathAlreadyExists => {},
                        else => return .{ .failed = reasonForError(create_err) },
                    };
                    // Reinspect before opening: a competing creator may have
                    // published a symlink rather than a directory.
                    return .pending;
                }
                return .{ .failed = .not_found };
            },
            else => return .{ .failed = reasonForError(err) },
        };
        switch (info.kind) {
            .sym_link => return self.spliceLink(component, end),
            .directory => {
                if (last) return self.completeEntry(component);
                const child = self.top().openDir(self.io, component, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.SymLinkLoop => return .{ .failed = .changed },
                    else => return .{ .failed = reasonForError(err) },
                };
                self.stack.push(child) catch |err| {
                    child.close(self.io);
                    return err;
                };
                self.path.index = end;
                return .pending;
            },
            else => {
                if (last) return self.completeEntry(component);
                return .{ .failed = .not_directory };
            },
        }
    }

    fn completeEntry(self: *ResolverState, component: []const u8) error{OutOfMemory}!StepProgress {
        const name = try self.allocator.dupe(u8, component);
        return .{ .complete = .{ .entry = .{ .parent = self.takeTop(), .name = name } } };
    }

    fn spliceLink(self: *ResolverState, component: []const u8, end: usize) error{OutOfMemory}!StepProgress {
        if (self.expansions == self.limits.max_symlink_expansions) return .{ .failed = .symlink_loop };
        self.expansions += 1;
        var buffer: [std.posix.PATH_MAX]u8 = undefined;
        const length = self.top().readLink(self.io, component, &buffer) catch |err| switch (err) {
            error.NotLink => return .{ .failed = .changed },
            error.NameTooLong => return .{ .failed = .limit },
            else => return .{ .failed = reasonForError(err) },
        };
        const target = buffer[0..length];
        if (target.len == 0) return .{ .failed = .io };
        if (target[0] == '/') return .{ .failed = .symlink_escape };
        if (std.mem.indexOfScalar(u8, target, 0) != null) return .{ .failed = .io };
        return switch (try self.path.splice(target, end)) {
            .spliced => .pending,
            .limit => .{ .failed = .limit },
        };
    }
};

pub const OpenOutcome = union(enum) {
    file: std.Io.File,
    failed: Reason,
};

/// Opens or creates the lock file `name` in `parent`. The file is created
/// exclusively, so an existing file is never truncated. An existing entry is
/// opened without following links, and then checked through its descriptor
/// to be a regular file.
pub fn openLockFile(io: std.Io, parent: std.Io.Dir, name: []const u8) OpenOutcome {
    const file = parent.createFile(io, name, .{ .exclusive = true, .truncate = false, .read = true }) catch |err| switch (err) {
        error.PathAlreadyExists => parent.openFile(io, name, .{ .mode = .read_write, .follow_symlinks = false, .allow_directory = false }) catch |open_err| return .{ .failed = reasonForError(open_err) },
        else => return .{ .failed = reasonForError(err) },
    };
    switch (regularFileInfo(io, file, std.math.maxInt(u64))) {
        .regular => return .{ .file = file },
        .failed => |reason| {
            file.close(io);
            return .{ .failed = reason };
        },
    }
}

/// Opens the final entry for reading without following a symlink. If the
/// entry became a link after resolution, the open fails as a race; it does not
/// follow the link.
pub fn openRegularForRead(io: std.Io, parent: std.Io.Dir, name: []const u8) OpenOutcome {
    const file = parent.openFile(io, name, .{
        .follow_symlinks = false,
        .allow_directory = false,
    }) catch |err| switch (err) {
        error.SymLinkLoop => return .{ .failed = .changed },
        else => return .{ .failed = reasonForError(err) },
    };
    return .{ .file = file };
}

pub const RegularInfo = struct {
    size: u64,
    permissions: std.Io.File.Permissions,
};

pub const InfoOutcome = union(enum) {
    regular: RegularInfo,
    failed: Reason,
};

/// Requires an opened entry to be a regular file no larger than `limit`.
pub fn regularFileInfo(io: std.Io, file: std.Io.File, limit: u64) InfoOutcome {
    const info = file.stat(io) catch |err| return .{ .failed = reasonForError(err) };
    if (info.kind != .file) return .{ .failed = .not_regular };
    if (info.size > limit) return .{ .failed = .limit };
    return .{ .regular = .{ .size = info.size, .permissions = info.permissions } };
}

pub const ReadProgress = union(enum) {
    pending,
    complete,
    failed: Reason,
};

/// Reads exactly the size observed when the file was opened, one quantum per
/// step, and treats any growth or shrink observed meanwhile as a change.
pub fn readQuantum(
    io: std.Io,
    file: std.Io.File,
    destination: []u8,
    offset: *usize,
) ReadProgress {
    if (offset.* == destination.len) {
        var probe: [1]u8 = undefined;
        const extra = file.readPositionalAll(io, &probe, destination.len) catch |err|
            return .{ .failed = reasonForError(err) };
        if (extra != 0) return .{ .failed = .changed };
        return .complete;
    }
    const end = @min(offset.* + transfer_quantum, destination.len);
    const amount = file.readPositionalAll(io, destination[offset.*..end], offset.*) catch |err|
        return .{ .failed = reasonForError(err) };
    if (amount != end - offset.*) return .{ .failed = .changed };
    offset.* = end;
    return .pending;
}

pub const WriteProgress = union(enum) {
    pending,
    complete,
    failed: Reason,
};

/// Writes one quantum of `source` at `offset`.
pub fn writeQuantum(
    io: std.Io,
    file: std.Io.File,
    source: []const u8,
    offset: *usize,
) WriteProgress {
    if (offset.* == source.len) return .complete;
    const end = @min(offset.* + transfer_quantum, source.len);
    file.writePositionalAll(io, source[offset.*..end], offset.*) catch |err|
        return .{ .failed = reasonForError(err) };
    offset.* = end;
    return .pending;
}

const staging_attempts = 4;

/// One private sibling staging entry inside a resolved parent. Its name is
/// unguessable and never returned to a program; the driver that created it is
/// the only thing that recognizes it, through this value.
pub const StagedFile = struct {
    io: std.Io,
    parent: std.Io.Dir,
    name: [24]u8,
    file: ?std.Io.File,
    /// After an exchange commit the displaced destination lives under the
    /// staging name until `dispose` removes it.
    displaced: bool = false,

    pub const CreateOutcome = union(enum) {
        staged: StagedFile,
        failed: Reason,
    };

    /// Exclusively creates a fresh staging file; a colliding name is retried
    /// a fixed number of times.
    pub fn create(io: std.Io, parent: std.Io.Dir, permissions: std.Io.File.Permissions) CreateOutcome {
        var attempt: usize = 0;
        while (attempt < staging_attempts) : (attempt += 1) {
            var name: [24]u8 = undefined;
            fillStagingName(io, &name);
            const file = parent.createFile(io, &name, .{
                .exclusive = true,
                .permissions = permissions,
            }) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return .{ .failed = reasonForError(err) },
            };
            return .{ .staged = .{ .io = io, .parent = parent, .name = name, .file = file } };
        }
        return .{ .failed = .limit };
    }

    /// Closes the handle before publication. The caller must have written the
    /// complete contents.
    pub fn closeHandle(self: *StagedFile) void {
        if (self.file) |file| file.close(self.io);
        self.file = null;
    }

    /// Flushes the staged contents to the device and closes the handle, so
    /// a crash after publication cannot leave an empty file under the final
    /// name. Directory-entry durability is not promised: `std.Io.Dir` has no
    /// sync, and the words guarantee atomic visibility, not persistence.
    fn syncAndClose(self: *StagedFile) ?Reason {
        if (self.file) |file| file.sync(self.io) catch |err| return reasonForError(err);
        self.closeHandle();
        return null;
    }

    /// Publishes without replacing an existing destination. On success the
    /// staging name is consumed and nothing remains to dispose.
    pub fn commitNoReplace(self: *StagedFile, final_name: []const u8) ?Reason {
        if (self.syncAndClose()) |reason| return reason;
        renameNoReplace(self.io, self.parent, &self.name, self.parent, final_name) catch |err|
            return reasonForError(err);
        return null;
    }

    /// Atomically publishes the staged file under `final_name`, replacing any
    /// existing entry. This is used for complete derived metadata. On failure,
    /// the old entry is intact and the caller still owns this staging file.
    pub fn commitReplace(self: *StagedFile, final_name: []const u8) ?Reason {
        if (self.syncAndClose()) |reason| return reason;
        self.parent.rename(&self.name, self.parent, final_name, self.io) catch |err|
            return reasonForError(err);
        return null;
    }

    /// Atomically exchanges the staging entry with an existing destination.
    /// The displaced entry now sits under the staging name and must be
    /// disposed by the caller.
    pub fn commitExchange(self: *StagedFile, final_name: []const u8) ?Reason {
        if (self.syncAndClose()) |reason| return reason;
        renameExchange(self.io, self.parent, &self.name, self.parent, final_name) catch |err|
            return reasonForError(err);
        self.displaced = true;
        return null;
    }

    /// Removes whatever the staging name currently holds: an unpublished
    /// staging file, or the displaced entry after an exchange. Disposal runs
    /// after the operation's outcome is already decided, so a host refusal is
    /// reported to the log rather than turned into a second failure.
    pub fn dispose(self: *StagedFile) void {
        self.closeHandle();
        self.parent.deleteFile(self.io, &self.name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.err("filesystem staging entry could not be removed: {s}", .{@errorName(err)}),
        };
        self.displaced = false;
    }
};

fn fillStagingName(io: std.Io, name: *[24]u8) void {
    var random: [8]u8 = undefined;
    io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    @memcpy(name[0..8], ".ecl-fs-");
    @memcpy(name[8..24], &hex);
}

/// Writes a fresh private staging directory name, used to publish a directory
/// tree next to its destination, into `buffer` and returns it.
pub fn stagingDirectoryName(io: std.Io, buffer: *[24]u8) []const u8 {
    fillStagingName(io, buffer);
    return buffer;
}

/// A cursor that deletes everything inside a directory tree without
/// allocating. It moves the contents of each selected child up into the root,
/// so it never needs a stack of descriptors or allocations that grows with the
/// tree's depth. Because it does not allocate, rollback can use it even when
/// no allocation can succeed. The caller keeps the root's parent and removes
/// the root itself after the cursor completes.
pub const TreeRemoval = struct {
    io: std.Io,
    root: std.Io.Dir,
    iterator: std.Io.Dir.Iterator,
    child: ?struct {
        dir: std.Io.Dir,
        iterator: std.Io.Dir.Iterator,
        name: [std.fs.max_name_bytes]u8,
        length: usize,
    } = null,

    /// Creates the cursor. It takes ownership of `root`, which must be open
    /// and iterable.
    pub fn init(io: std.Io, root: std.Io.Dir) TreeRemoval {
        return .{ .io = io, .root = root, .iterator = root.iterate() };
    }

    pub fn restart(self: *TreeRemoval) void {
        self.iterator = self.root.iterate();
    }

    pub fn step(self: *TreeRemoval) ReadProgress {
        if (self.child) |*child| {
            const entry = child.iterator.next(self.io) catch |err| return .{ .failed = reasonForError(err) };
            if (entry) |item| {
                var name: [24]u8 = undefined;
                _ = stagingDirectoryName(self.io, &name);
                renameNoReplace(self.io, child.dir, item.name, self.root, &name) catch |err| switch (err) {
                    error.PathAlreadyExists, error.FileNotFound => child.iterator = child.dir.iterate(),
                    else => return .{ .failed = reasonForError(err) },
                };
                return .pending;
            }
            self.root.deleteDir(self.io, child.name[0..child.length]) catch |err| switch (err) {
                error.DirNotEmpty => {
                    child.iterator = child.dir.iterate();
                    return .pending;
                },
                error.FileNotFound => {},
                else => return .{ .failed = reasonForError(err) },
            };
            child.dir.close(self.io);
            self.child = null;
            self.restart();
            return .pending;
        }
        const entry = self.iterator.next(self.io) catch |err| return .{ .failed = reasonForError(err) };
        const item = entry orelse return .complete;
        const info = self.root.statFile(self.io, item.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return .pending,
            else => return .{ .failed = reasonForError(err) },
        };
        if (info.kind == .directory) {
            if (item.name.len > std.fs.max_name_bytes) return .{ .failed = .limit };
            const dir = self.root.openDir(self.io, item.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| return .{ .failed = reasonForError(err) };
            // SAFETY: the copy initializes the only name prefix exposed by length.
            var child: @typeInfo(@FieldType(TreeRemoval, "child")).optional.child = .{ .dir = dir, .iterator = dir.iterate(), .name = undefined, .length = item.name.len };
            @memcpy(child.name[0..item.name.len], item.name);
            self.child = child;
        } else self.root.deleteFile(self.io, item.name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return .{ .failed = reasonForError(err) },
        };
        return .pending;
    }

    pub fn deinit(self: *TreeRemoval) void {
        if (self.child) |child| child.dir.close(self.io);
        self.root.close(self.io);
        self.* = undefined;
    }
};

pub const RenameError = std.Io.Dir.RenamePreserveError;

const darwin = struct {
    extern "c" fn renameatx_np(
        old_dir: c_int,
        old_path: [*:0]const u8,
        new_dir: c_int,
        new_path: [*:0]const u8,
        flags: c_uint,
    ) c_int;
    const RENAME_SWAP: c_uint = 0x00000002;
    const RENAME_EXCL: c_uint = 0x00000004;
};

/// Renames atomically, and fails if the destination exists. On a host that
/// does not support this, the function fails instead of falling back to a
/// check followed by a rename.
pub fn renameNoReplace(
    io: std.Io,
    old_parent: std.Io.Dir,
    old_name: []const u8,
    new_parent: std.Io.Dir,
    new_name: []const u8,
) RenameError!void {
    if (comptime builtin.os.tag == .linux)
        return old_parent.renamePreserve(old_name, new_parent, new_name, io);
    if (comptime builtin.os.tag.isDarwin())
        return darwinRename(old_parent, old_name, new_parent, new_name, darwin.RENAME_EXCL);
    return error.OperationUnsupported;
}

/// Atomic exchange of two existing entries.
pub fn renameExchange(
    io: std.Io,
    old_parent: std.Io.Dir,
    old_name: []const u8,
    new_parent: std.Io.Dir,
    new_name: []const u8,
) RenameError!void {
    _ = io;
    if (comptime builtin.os.tag == .linux) {
        const old_path = try std.posix.toPosixPath(old_name);
        const new_path = try std.posix.toPosixPath(new_name);
        while (true) switch (std.os.linux.errno(std.os.linux.renameat2(
            old_parent.handle,
            &old_path,
            new_parent.handle,
            &new_path,
            .{ .EXCHANGE = true },
        ))) {
            .SUCCESS => return,
            .INTR => continue,
            else => |code| return mapRenameErrno(code),
        };
    }
    if (comptime builtin.os.tag.isDarwin())
        return darwinRename(old_parent, old_name, new_parent, new_name, darwin.RENAME_SWAP);
    return error.OperationUnsupported;
}

fn darwinRename(
    old_parent: std.Io.Dir,
    old_name: []const u8,
    new_parent: std.Io.Dir,
    new_name: []const u8,
    flags: c_uint,
) RenameError!void {
    const old_path = try std.posix.toPosixPath(old_name);
    const new_path = try std.posix.toPosixPath(new_name);
    while (true) switch (std.c.errno(darwin.renameatx_np(
        old_parent.handle,
        &old_path,
        new_parent.handle,
        &new_path,
        flags,
    ))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |code| return mapRenameErrno(code),
    };
}

fn mapRenameErrno(code: anytype) RenameError {
    return switch (code) {
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .EXIST, .NOTEMPTY => error.PathAlreadyExists,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .BUSY => error.FileBusy,
        .DQUOT => error.DiskQuota,
        .LOOP => error.SymLinkLoop,
        .MLINK => error.LinkQuotaExceeded,
        .NOSPC => error.NoSpaceLeft,
        .ROFS => error.ReadOnlyFileSystem,
        .XDEV => error.CrossDevice,
        .NAMETOOLONG => error.NameTooLong,
        .INVAL, .NOSYS, .OPNOTSUPP => error.OperationUnsupported,
        else => error.Unexpected,
    };
}

/// The public metadata classification of one host object.
pub const EntryKind = enum {
    file,
    directory,
    symlink,
    other,

    pub fn fromHost(kind: std.Io.File.Kind) EntryKind {
        return switch (kind) {
            .file => .file,
            .directory => .directory,
            .sym_link => .symlink,
            else => .other,
        };
    }

    pub fn symbol(self: EntryKind) []const u8 {
        return @tagName(self);
    }
};

test "canonical path grammar accepts only slash-separated relative components" {
    try std.testing.expectEqual(PathClass.root, try classifyPath("."));
    try std.testing.expectEqual(PathClass.entry, try classifyPath("a"));
    try std.testing.expectEqual(PathClass.entry, try classifyPath("a/b.txt"));
    try std.testing.expectEqual(PathClass.entry, try classifyPath("back\\slash"));
    for ([_][]const u8{ "", "/", "/a", "a/", "a//b", "./a", "a/.", "..", "a/../b", "a\x00b", "\xff" }) |path| {
        try std.testing.expectError(error.InvalidPath, classifyPath(path));
    }
}

test "root names are printable delimiter-free atoms" {
    try std.testing.expect(validRootName("cwd"));
    try std.testing.expect(validRootName("project"));
    try std.testing.expect(!validRootName(""));
    try std.testing.expect(!validRootName("has space"));
    try std.testing.expect(!validRootName("quo'te"));
    try std.testing.expect(!validRootName("(paren"));
}

test "resolver refuses an initial path over the byte limit before opening anything" {
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    var root = try scratch.dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer root.close(std.testing.io);
    const limits: Limits = .{ .max_resolved_path_bytes = 8 };
    try std.testing.expectError(error.PathTooLong, Resolver.init(std.testing.allocator, std.testing.io, root, "abcdefghi", limits, .follow_final));
    var resolver = try Resolver.init(std.testing.allocator, std.testing.io, root, "abcdefgh", limits, .follow_final);
    var cleanup = heap.HostOwner.init(std.testing.allocator);
    resolver.deinit(cleanup.cleanup());
}

test "filesystem config rejects relative roots, duplicate names, and zero limits" {
    var cleanup = heap.HostOwner.init(std.testing.allocator);
    defer cleanup.cleanup().drain();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const path = try scratch.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try std.testing.expectError(error.InvalidConfig, FilesystemOwner.init(cleanup.cleanup(), std.testing.io, .{
        .roots = &.{.{ .name = "cwd", .absolute_path = "relative/dir" }},
    }));
    try std.testing.expectError(error.InvalidConfig, FilesystemOwner.init(cleanup.cleanup(), std.testing.io, .{
        .roots = &.{
            .{ .name = "cwd", .absolute_path = path },
            .{ .name = "cwd", .absolute_path = path },
        },
    }));
    try std.testing.expectError(error.InvalidConfig, FilesystemOwner.init(cleanup.cleanup(), std.testing.io, .{
        .roots = &.{.{ .name = "cwd", .absolute_path = path }},
        .limits = .{ .max_live_operations = 0 },
    }));
    var owner = try FilesystemOwner.init(cleanup.cleanup(), std.testing.io, .{
        .roots = &.{.{ .name = "cwd", .absolute_path = path }},
    });
    defer owner.deinit();
    const symbol = try intern.intern("cwd");
    try std.testing.expect(findRoot(owner.access(), symbol) != null);
    try std.testing.expect(findRoot(owner.access(), try intern.intern("other")) == null);
}

test "admission queues in arrival order and hands released permits to the oldest waiter" {
    var cleanup = heap.HostOwner.init(std.testing.allocator);
    defer cleanup.cleanup().drain();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const path = try scratch.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var owner = try FilesystemOwner.init(cleanup.cleanup(), std.testing.io, .{
        .roots = &.{.{ .name = "cwd", .absolute_path = path }},
        .limits = .{ .max_live_operations = 1 },
    });
    defer owner.deinit();
    const Expect = struct {
        fn admitted(request: *Admission, access_value: *external.FilesystemAccess) !void {
            try std.testing.expect(request.poll(access_value) == .admitted);
        }
        fn queued(request: *Admission, access_value: *external.FilesystemAccess) !void {
            switch (request.poll(access_value)) {
                .admitted => return error.TestUnexpectedResult,
                .queued => |source| {
                    var owned = source;
                    owned.deinit();
                },
            }
        }
    };
    const access_value = owner.access();
    var first: Admission = .{};
    var second: Admission = .{};
    var third: Admission = .{};
    var late: Admission = .{};
    try Expect.admitted(&first, access_value);
    try Expect.queued(&second, access_value);
    try Expect.queued(&third, access_value);
    first.release();
    first.release();
    try Expect.admitted(&second, access_value);
    try Expect.queued(&third, access_value);
    try Expect.queued(&late, access_value);
    third.release();
    try Expect.queued(&late, access_value);
    second.release();
    try Expect.admitted(&late, access_value);
    late.release();
    var fresh: Admission = .{};
    try Expect.admitted(&fresh, access_value);
    fresh.release();
}

test "resolver confines symlink targets to the root" {
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    try scratch.dir.createDir(io, "root", .default_dir);
    try scratch.dir.createDir(io, "root/a", .default_dir);
    try scratch.dir.createDir(io, "root/a/b", .default_dir);
    try scratch.dir.writeFile(io, .{ .sub_path = "root/a/b/file", .data = "x" });
    try scratch.dir.writeFile(io, .{ .sub_path = "outside", .data = "secret" });
    try scratch.dir.symLink(io, "../outside", "root/escape", .{});
    const scratch_path = try scratch.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(scratch_path);
    const absolute_outside = try std.fmt.allocPrint(std.testing.allocator, "{s}/outside", .{scratch_path});
    defer std.testing.allocator.free(absolute_outside);
    try scratch.dir.symLink(io, absolute_outside, "root/absolute", .{});
    try scratch.dir.symLink(io, "a/b", "root/inside", .{});
    try scratch.dir.symLink(io, "../../outside", "root/a/deep-escape", .{});
    try scratch.dir.symLink(io, "loop", "root/loop", .{});
    var root = try scratch.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);

    const cases = [_]struct { path: []const u8, mode: ResolveMode, expect: union(enum) { entry: []const u8, directory, failed: Reason } }{
        .{ .path = "a/b/file", .mode = .follow_final, .expect = .{ .entry = "file" } },
        .{ .path = "inside/file", .mode = .follow_final, .expect = .{ .entry = "file" } },
        .{ .path = "inside", .mode = .follow_final, .expect = .{ .entry = "b" } },
        .{ .path = "inside", .mode = .no_follow_final, .expect = .{ .entry = "inside" } },
        .{ .path = "escape", .mode = .follow_final, .expect = .{ .failed = .symlink_escape } },
        .{ .path = "escape", .mode = .no_follow_final, .expect = .{ .entry = "escape" } },
        .{ .path = "absolute", .mode = .follow_final, .expect = .{ .failed = .symlink_escape } },
        .{ .path = "absolute/child", .mode = .no_follow_final, .expect = .{ .failed = .symlink_escape } },
        .{ .path = "a/deep-escape", .mode = .follow_final, .expect = .{ .failed = .symlink_escape } },
        .{ .path = "loop", .mode = .follow_final, .expect = .{ .failed = .symlink_loop } },
        .{ .path = "missing/file", .mode = .follow_final, .expect = .{ .failed = .not_found } },
        .{ .path = "a/b/file/child", .mode = .follow_final, .expect = .{ .failed = .not_directory } },
        .{ .path = "absent", .mode = .follow_final, .expect = .{ .entry = "absent" } },
    };
    for (cases) |case| {
        var resolver = try Resolver.init(std.testing.allocator, io, root, case.path, .{}, case.mode);
        var cleanup = heap.HostOwner.init(std.testing.allocator);
        defer resolver.deinit(cleanup.cleanup());
        var outcome = while (true) switch (try resolver.step()) {
            .pending => {},
            else => |terminal| break terminal,
        };
        switch (case.expect) {
            .entry => |name| {
                try std.testing.expectEqualStrings(name, outcome.complete.entry.name);
                outcome.complete.deinit(std.testing.allocator, io);
            },
            .directory => {
                try std.testing.expect(outcome.complete == .directory);
                outcome.complete.deinit(std.testing.allocator, io);
            },
            .failed => |reason| try std.testing.expectEqual(reason, outcome.failed),
        }
    }
}
