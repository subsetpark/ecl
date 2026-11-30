//! Filesystem handles that a task scope owns: directories, enumerations,
//! staging directories, streamed files, readers, and locks. Every kind of
//! handle closes through the same protocol, which uses fixed-size state. A
//! directory operation opens its own descriptor before it releases the
//! lifetime lock. A lock handle has a type distinct from a directory handle,
//! so one cannot be used as the other.
//!
//! Only a staging directory creates a dependency group for the handles opened
//! beneath it. A child directory, an enumeration, or a streamed file opened
//! from a stage, or from a directory that itself depends on a stage, joins
//! that group permanently, and a transfer of its task scope ownership does
//! not remove it. Committing the stage first stops admission, then closes the
//! group and waits until every dependent handle has closed and no admitted
//! operation still uses the stage's descriptor, and only then renames the
//! stage into place. A handle opened from an ordinary directory is
//! independent of that directory, so closing the directory leaves it open.
//!
//! An enumeration copies each entry's name into a fixed-size result while it
//! holds the lifetime lock. Neither a later read nor closure can then
//! invalidate the bytes that the caller holds.
const std = @import("std");
const heap = @import("heap.zig");
const external = @import("external.zig");
const scheduler = @import("scheduler.zig");
const transfers = @import("port_transfer.zig");
const resource = @import("port_resource.zig");
const Identity = @import("resource_issuer.zig").Identity;
const Stage = @import("directory_stage.zig").Stage;
const Stream = @import("filesystem_stream.zig").Stream;
const fs = @import("filesystem_port.zig");
const Value = @import("value.zig").Value;
const endpoints = @import("port_endpoint.zig");
const byte_stream = @import("port_bytes.zig");

fn Handle(comptime Object: type) type {
    return struct {
        const Record = @This();
        const Active = struct { object: Object, access: *external.FilesystemAccess, leases: usize = 0 };
        issuer: *Identity,
        allocator: std.mem.Allocator,
        io: std.Io,
        refs: std.atomic.Value(usize) = .init(1),
        mutex: std.Io.Mutex = .init,
        ownership: external.Ownership = .provisional,
        phase: union(enum) { open: Active, sealing: Active, closing: Active, retiring: Active, closed },
        children: union(enum) { none, open: *scheduler.ExternalGroup, closed: *scheduler.ExternalGroup } = .none,
        dependency: union(enum) { independent, attached: struct { group: *scheduler.ExternalGroup, membership: external.ScopeMembership }, retired } = .independent,
        retirement: heap.ReleaseDomain.Retirement = .{},
        waits: external.WaitList(Record) = .{},
        writes: if (Object == *Stream) WriterLane else void,
        const Transfer = transfers.ScopeTransfer(Record, owner, live);
        fn owner(self: *Record) *external.Ownership {
            return &self.ownership;
        }
        fn live(self: *Record) bool {
            return self.phase == .open;
        }
        pub fn resourceAllocator(self: *Record) std.mem.Allocator {
            return self.issuer.allocator();
        }
        pub fn resourceInitialization(_: *Record) resource.Initialization {
            return .ready;
        }
        pub fn resourceShutdown(_: *Record) resource.Shutdown {
            return .unsupported;
        }
        pub fn resourceJoined(self: *Record) bool {
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            defer std.Io.Threaded.mutexUnlock(&self.mutex);
            return self.phase == .closed;
        }
        pub fn resourceSource(self: *Record) external.ReadinessSource {
            return external.readinessSource(Record, self, 0);
        }
        pub fn retainReadiness(self: *Record) void {
            _ = self.refs.fetchAdd(1, .monotonic);
        }
        pub fn releaseReadiness(self: *Record) void {
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            const issuer = self.issuer;
            issuer.allocator().destroy(self);
            issuer.release();
        }
        pub fn retainExternalMember(self: *Record) void {
            self.retainReadiness();
        }
        pub fn releaseExternalMember(self: *Record) void {
            self.releaseReadiness();
        }
        pub fn releasePort(self: *Record) void {
            self.releaseReadiness();
        }
        pub fn cancelExternalMember(self: *Record, scope: *external.ScopeIdentity) void {
            self.close(scope);
        }
        pub fn resourceClose(self: *Record) void {
            self.close(null);
        }
        fn close(self: *Record, scope: ?*external.ScopeIdentity) void {
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            const authorized = if (scope) |token| self.ownership.authorizesCancellation(token) or
                (self.dependency == .attached and self.dependency.attached.membership.authorizesCancellation(token)) else true;
            const active = switch (self.phase) {
                .open, .sealing => |active| active,
                else => {
                    std.Io.Threaded.mutexUnlock(&self.mutex);
                    return;
                },
            };
            if (!authorized) {
                std.Io.Threaded.mutexUnlock(&self.mutex);
                return;
            }
            self.phase = .{ .closing = active };
            const group = self.closingGroupLocked();
            const access = self.beginRetirementLocked();
            self.waits.notifyLocked(self);
            std.Io.Threaded.mutexUnlock(&self.mutex);
            if (group) |g| {
                g.close();
                g.release();
            }
            if (access) |authority| fs.retireHandle(authority, self, &self.retirement);
        }
        fn closingGroupLocked(self: *Record) ?*scheduler.ExternalGroup {
            if (self.children != .open) return null;
            const group = self.children.open;
            group.retain();
            return group;
        }
        pub fn childrenClosed(self: *Record) void {
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            const completed = self.children.open;
            self.children = .{ .closed = completed };
            const access = self.beginRetirementLocked();
            self.waits.notifyLocked(self);
            std.Io.Threaded.mutexUnlock(&self.mutex);
            if (access) |authority| fs.retireHandle(authority, self, &self.retirement);
        }
        fn childGroup(self: *Record, scope: *scheduler.TaskScope) error{ OutOfMemory, ScopeClosing }!*scheduler.ExternalGroup {
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            if (self.phase != .open) {
                std.Io.Threaded.mutexUnlock(&self.mutex);
                return error.ScopeClosing;
            }
            if (self.children == .open) {
                const group = self.children.open;
                group.retain();
                std.Io.Threaded.mutexUnlock(&self.mutex);
                return group;
            }
            std.Io.Threaded.mutexUnlock(&self.mutex);
            const candidate = try scheduler.ExternalGroup.create(scope.scheduler, Record, self);
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            if (self.phase != .open) {
                std.Io.Threaded.mutexUnlock(&self.mutex);
                candidate.release();
                return error.ScopeClosing;
            }
            const chosen = if (self.children == .open) self.children.open else candidate;
            self.children = .{ .open = chosen };
            chosen.retain();
            std.Io.Threaded.mutexUnlock(&self.mutex);
            if (chosen != candidate) candidate.release();
            return chosen;
        }
        fn attachDependency(self: *Record, group: *scheduler.ExternalGroup) error{ OutOfMemory, ScopeClosing }!void {
            const Publication = struct {
                cell: *Record,
                group: *scheduler.ExternalGroup,
                pub fn lock(p: *@This()) void {
                    std.Io.Threaded.mutexLockUncancelable(&p.cell.mutex);
                }
                pub fn unlock(p: *@This()) void {
                    std.Io.Threaded.mutexUnlock(&p.cell.mutex);
                }
                pub fn validate(p: *@This()) bool {
                    return p.cell.phase == .open and p.cell.dependency == .independent;
                }
                pub fn publish(p: *@This(), tokens: [16]?external.ScopeMembership) void {
                    p.group.retain();
                    p.cell.dependency = .{ .attached = .{ .group = p.group, .membership = tokens[0].? } };
                }
            };
            var publication: Publication = .{ .cell = self, .group = group };
            var incoming: [16]?external.ScopeMember = @splat(null);
            incoming[0] = external.scopeMember(Record, self);
            if (!try group.publish(incoming, &publication)) return error.ScopeClosing;
        }
        fn beginRetirementLocked(self: *Record) ?*external.FilesystemAccess {
            if (self.phase != .closing or self.phase.closing.leases != 0 or self.children == .open) return null;
            const active = self.phase.closing;
            self.phase = .{ .retiring = active };
            self.retainReadiness();
            return active.access;
        }
        fn releaseLease(self: *Record) void {
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            switch (self.phase) {
                .open, .sealing => |*active| active.leases -= 1,
                .closing => |*active| active.leases -= 1,
                .retiring, .closed => unreachable,
            }
            const access = self.beginRetirementLocked();
            self.waits.notifyLocked(self);
            std.Io.Threaded.mutexUnlock(&self.mutex);
            if (access) |authority| @import("filesystem_port.zig").retireHandle(authority, self, &self.retirement);
        }
        pub fn advanceRetirement(_: *heap.ReleaseDomain, _: std.mem.Allocator, self: *Record) bool {
            if (Object == *Stage or Object == *Stream) {
                if (!self.phase.retiring.object.cleanupStep()) return false;
            } else self.phase.retiring.object.close(self.io);
            std.Io.Threaded.mutexLockUncancelable(&self.mutex);
            self.phase = .closed;
            var detached = self.ownership.release();
            var dependency = self.dependency;
            self.dependency = .retired;
            const children = self.children;
            self.children = .none;
            self.waits.notifyLocked(self);
            std.Io.Threaded.mutexUnlock(&self.mutex);
            detached.detachAll();
            if (dependency == .attached) {
                dependency.attached.membership.detach();
                dependency.attached.group.release();
            }
            if (children == .closed) children.closed.release();
            self.releaseReadiness();
            return true;
        }
        pub fn registerReadiness(self: *Record, key: u64, target: external.WakeTarget) external.RegisterError!external.RegisterResult {
            return external.WaitList(Record).register(self, key, target);
        }
        pub fn readyLocked(self: *Record, key: u64) bool {
            if (Object == *Stream) {
                if (key == 2) return self.phase != .open or self.writes.hasCapacity(16);
                if (key >= 3) {
                    if (self.phase != .open and self.phase != .sealing) return true;
                    return self.writes.writerReady(key);
                }
            }
            return self.phase == .closed or (key == 1 and self.phase == .sealing and self.phase.sealing.leases == 0 and self.children != .open);
        }
        pub fn wakeReasonLocked(_: *Record, _: u64) external.Wake {
            return .ready;
        }
        pub fn prepareScopeTransfer(self: *Record, from: *heap.ScopeIdentity, to: *heap.ScopeIdentity) heap.PortTransferError!void {
            return Transfer.prepare(self, from, to);
        }
        pub fn commitScopeTransfer(self: *Record) void {
            Transfer.commit(self);
        }
        pub fn abortScopeTransfer(self: *Record) void {
            Transfer.abort(self);
        }
    };
}
const DirectoryRecord = Handle(std.Io.Dir);
const StageRecord = Handle(*Stage);
const StreamRecord = Handle(*Stream);
const Enumeration = struct {
    dir: std.Io.Dir,
    iterator: std.Io.Dir.Iterator,
    pub fn close(self: Enumeration, io: std.Io) void {
        self.dir.close(io);
    }
};
const EnumerationRecord = Handle(Enumeration);
pub const Entry = struct { name: [std.Io.Dir.max_name_bytes]u8, length: usize, kind: fs.EntryKind };
pub const Next = union(enum) { pending, end, entry: Entry, failed: fs.Reason, closed };

pub fn isEnumeration(item: Value) bool {
    return resource.Resource.project(EnumerationRecord, item) != null;
}

/// Creates an enumeration resource for `dir`. This function takes ownership of
/// `dir` on success and on failure. When `parent` is a staging directory or
/// one of its dependent descendants, closing the staging directory also waits
/// for this enumeration to close.
pub fn adoptEnumeration(access: *external.FilesystemAccess, scope: *scheduler.TaskScope, dir: std.Io.Dir, parent: Value) error{ OutOfMemory, ScopeClosing }!Value {
    const group = dependentGroup(parent, scope) catch |err| {
        dir.close(fs.hostIo(access));
        return err;
    };
    defer if (group) |g| g.release();
    return adoptHandle(Enumeration, access, scope, .{ .dir = dir, .iterator = dir.iterate() }, group);
}

/// Reads at most one directory entry. The entry's name is copied before the
/// lock is released, so the caller's result stays valid after later reads and
/// after the resource closes.
pub fn next(item: Value) Next {
    const cell = resource.Resource.project(EnumerationRecord, item) orelse return .closed;
    std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
    defer std.Io.Threaded.mutexUnlock(&cell.mutex);
    if (cell.phase != .open) return .closed;
    const cursor = &cell.phase.open.object;
    const entry = (cursor.iterator.next(cell.io) catch |err| return .{ .failed = fs.reasonForError(err) }) orelse return .end;
    if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) return .pending;
    if (entry.name.len > std.Io.Dir.max_name_bytes) return .{ .failed = .limit };
    if (!std.unicode.utf8ValidateSlice(entry.name)) return .{ .failed = .invalid_utf8 };
    const kind = if (entry.kind == .unknown) kind: {
        const info = cursor.dir.statFile(cell.io, entry.name, .{ .follow_symlinks = false }) catch |err| return .{ .failed = fs.reasonForError(err) };
        break :kind fs.EntryKind.fromHost(info.kind);
    } else fs.EntryKind.fromHost(entry.kind);
    // SAFETY: the copy initializes the only prefix exposed by length.
    var result: Entry = .{ .name = undefined, .length = entry.name.len, .kind = kind };
    @memcpy(result.name[0..entry.name.len], entry.name);
    return .{ .entry = result };
}

/// Creates a directory resource for `dir`. This function takes ownership of
/// `dir` on success and on failure. The issuer identity stays alive while a
/// program still holds a closed resource value. The resource's task scope
/// membership ends only after the resource closes.
pub fn adopt(access: *external.FilesystemAccess, scope: *scheduler.TaskScope, dir: std.Io.Dir) error{ OutOfMemory, ScopeClosing }!Value {
    return adoptHandle(std.Io.Dir, access, scope, dir, null);
}

pub fn adoptLock(access: *external.FilesystemAccess, scope: *scheduler.TaskScope, file: std.Io.File) error{ OutOfMemory, ScopeClosing }!Value {
    return adoptHandle(std.Io.File, access, scope, file, null);
}

const FileRecord = Handle(std.Io.File);

/// A file opened for reading, which `fs.open-reader` returns. The task scope
/// owns the file through a handle record, in the same way that it owns a
/// lock. The value that the program holds is a reader endpoint over that
/// record. Therefore `stream.read` and the words built on it work without
/// change, and `port.close` closes the file. When the task scope closes, it
/// also closes the file, and a later read raises an `'io` error.
pub const FileReader = struct {
    memory: std.mem.Allocator,
    cell: *FileRecord,
    io: std.Io,
    busy: std.atomic.Value(bool) = .init(false),
    eof: std.atomic.Value(bool) = .init(false),

    const capacity: usize = 1024 * 1024;

    pub fn allocator(self: *FileReader) std.mem.Allocator {
        return self.memory;
    }
    pub fn releasePort(self: *FileReader) void {
        self.cell.releaseReadiness();
        self.memory.destroy(self);
    }
    pub fn beginRead(self: *FileReader) error{Busy}!void {
        if (self.busy.swap(true, .acq_rel)) return error.Busy;
    }
    pub fn endRead(self: *FileReader) void {
        self.busy.store(false, .release);
    }
    pub fn readCapacity(_: *FileReader) usize {
        return capacity;
    }
    pub fn read(self: *FileReader, destination: []u8) byte_stream.Read {
        if (self.eof.load(.acquire)) return .eof;
        std.Io.Threaded.mutexLockUncancelable(&self.cell.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.cell.mutex);
        const file = switch (self.cell.phase) {
            .open => |active| active.object,
            else => return .{ .failed = byte_stream.Failure.init(.io, "file reader is closed") },
        };
        const count = file.readStreaming(self.io, &.{destination}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return .{ .failed = byte_stream.Failure.init(.io, @errorName(err)) },
        };
        if (count == 0) {
            self.eof.store(true, .release);
            return .eof;
        }
        return .{ .data = count };
    }
    pub fn readSource(self: *FileReader) external.ReadinessSource {
        return external.readinessSource(FileReader, self, 0);
    }
    pub fn retainReadiness(_: *FileReader) void {}
    pub fn releaseReadiness(_: *FileReader) void {}
    pub fn registerReadiness(_: *FileReader, _: u64, _: external.WakeTarget) external.RegisterError!external.RegisterResult {
        return .{ .ready = .ready };
    }
    pub fn closeSource(self: *FileReader) void {
        self.cell.resourceClose();
    }
    pub fn closeJoined(self: *FileReader) bool {
        return self.cell.resourceJoined();
    }
    pub fn closeReadiness(self: *FileReader) external.ReadinessSource {
        return self.cell.resourceSource();
    }
};

/// Consumes the file on either outcome and returns the reader endpoint.
pub fn adoptReader(access: *external.FilesystemAccess, scope: *scheduler.TaskScope, file: std.Io.File) error{ OutOfMemory, ScopeClosing }!Value {
    const cell = try adoptRecord(std.Io.File, access, scope, file, null);
    errdefer {
        cell.resourceClose();
        cell.releasePort();
    }
    const issuer = fs.resourceIssuer(access);
    const reader = try issuer.allocator().create(FileReader);
    errdefer issuer.allocator().destroy(reader);
    // The endpoint takes over the reference that creating the record
    // returned, as a resource value would. The task scope holds its own
    // reference, which it took when the record was published.
    reader.* = .{ .memory = issuer.allocator(), .cell = cell, .io = fs.hostIo(access) };
    return try endpoints.Endpoint.create(FileReader, .reader, issuer.next(), reader);
}

// Creates a resource value for `dir`. This function takes ownership of `dir`
// on success and on failure.
fn adoptHandle(comptime Object: type, access: *external.FilesystemAccess, scope: *scheduler.TaskScope, dir: Object, dependent: ?*scheduler.ExternalGroup) error{ OutOfMemory, ScopeClosing }!Value {
    const ResourceRecord = Handle(Object);
    const cell = try adoptRecord(Object, access, scope, dir, dependent);
    return resource.Resource.create(ResourceRecord, .direct, cell.issuer.next(), cell) catch |err| {
        cell.resourceClose();
        cell.releasePort();
        return err;
    };
}

/// Creates the handle record behind every handle resource, publishes it into
/// `scope`, and attaches it to its parent's group. The caller wraps the record
/// as a resource value or as an endpoint. This function takes ownership of
/// `dir` on success and on failure.
fn adoptRecord(comptime Object: type, access: *external.FilesystemAccess, scope: *scheduler.TaskScope, dir: Object, dependent: ?*scheduler.ExternalGroup) error{ OutOfMemory, ScopeClosing }!*Handle(Object) {
    const issuer = @import("filesystem_port.zig").resourceIssuer(access);
    const io = @import("filesystem_port.zig").hostIo(access);
    const ResourceRecord = Handle(Object);
    const cell = issuer.allocator().create(ResourceRecord) catch |err| {
        if (Object == *Stage or Object == *Stream) dir.retire() else dir.close(io);
        return err;
    };
    issuer.retain();
    cell.* = .{ .issuer = issuer, .allocator = issuer.allocator(), .io = io, .phase = .{ .open = .{ .object = dir, .access = access } }, .writes = if (Object == *Stream) .init(&cell.mutex) else {} };
    transfers.publishScope(ResourceRecord, cell, scope, ResourceRecord.owner) catch |err| {
        cell.resourceClose();
        cell.releasePort();
        return err;
    };
    if (dependent) |group| cell.attachDependency(group) catch |err| {
        cell.resourceClose();
        cell.releasePort();
        return err;
    };
    return cell;
}

pub fn isDirectory(item: Value) bool {
    return resource.Resource.project(DirectoryRecord, item) != null or isStage(item);
}

pub fn isStage(item: Value) bool {
    return resource.Resource.project(StageRecord, item) != null;
}

/// Creates a resource for a private staging directory. This function takes
/// ownership of `stage` on success and on failure.
pub fn adoptStage(access: *external.FilesystemAccess, scope: *scheduler.TaskScope, stage: *Stage, parent: Value) error{ OutOfMemory, ScopeClosing }!Value {
    const group = dependentGroup(parent, scope) catch |err| {
        stage.retire();
        return err;
    };
    defer if (group) |g| g.release();
    return adoptHandle(*Stage, access, scope, stage, group);
}

/// Creates a resource for a child directory of `parent`. This function takes
/// ownership of `dir` on success and on failure. A descendant of a staging
/// directory stays in the staging directory's dependency group permanently,
/// even if its task scope ownership is transferred.
pub fn adoptChild(access: *external.FilesystemAccess, scope: *scheduler.TaskScope, dir: std.Io.Dir, parent: Value) error{ OutOfMemory, ScopeClosing }!Value {
    const group = dependentGroup(parent, scope) catch |err| {
        dir.close(fs.hostIo(access));
        return err;
    };
    defer if (group) |g| g.release();
    return adoptHandle(std.Io.Dir, access, scope, dir, group);
}

/// Creates a resource for a streamed file. This function takes ownership of
/// `stream` on success and on failure. Closing the parent directory waits for
/// the stream's root selection to be released. The stream's dependency on a
/// staging directory also stays in place after a task scope transfer.
pub fn adoptStream(access: *external.FilesystemAccess, scope: *scheduler.TaskScope, stream: *Stream, parent: Value) error{ OutOfMemory, ScopeClosing }!Value {
    const group = dependentGroup(parent, scope) catch |err| {
        stream.retire();
        return err;
    };
    defer if (group) |g| g.release();
    return adoptHandle(*Stream, access, scope, stream, group);
}

pub fn isStream(item: Value) bool {
    return resource.Resource.project(StreamRecord, item) != null;
}

const WriteResult = union(enum) { written, pending, failed: fs.Reason };
const WritePreparation = union(enum) { ready, pending, failed: fs.Reason };
const WriterLane = @import("port_controller.zig").Lane(StreamRecord, .writer, .{
    .retain = retainWriter,
    .release = releaseWriter,
    .write = writeStreamLocked,
    .notify = notifyStreamLocked,
    .source = writerSource,
});
fn retainWriter(cell: *StreamRecord) void {
    cell.phase.open.leases += 1;
    cell.retainReadiness();
}
fn releaseWriter(cell: *StreamRecord) void {
    cell.releaseLease();
    cell.releaseReadiness();
}
fn notifyStreamLocked(cell: *StreamRecord) void {
    cell.waits.notifyLocked(cell);
}
fn writerSource(cell: *StreamRecord, key: u64) external.ReadinessSource {
    return external.readinessSource(StreamRecord, cell, key);
}
fn writeStreamLocked(cell: *StreamRecord, active: bool, bytes: []const u8) WritePreparation {
    const stream = switch (cell.phase) {
        .open, .sealing => |current| current.object,
        .closing, .retiring, .closed => return .{ .failed = .io },
    };
    if (!active) return .pending;
    if (stream.prepareAppend(bytes.len)) |reason| return .{ .failed = reason };
    return .ready;
}

pub const WriteClaim = opaque {
    const State = struct { cell: *StreamRecord, stream: *Stream, permit: *WriterLane.Writer, complete: bool = false };
    fn state(self: *WriteClaim) *State {
        return @ptrCast(@alignCast(self));
    }
    pub fn remaining(self: *WriteClaim) u64 {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.cell.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.cell.mutex);
        return owned.stream.remaining();
    }
    pub fn ready(self: *WriteClaim) bool {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.cell.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.cell.mutex);
        return (owned.cell.phase != .open and owned.cell.phase != .sealing) or owned.permit.active();
    }
    pub fn source(self: *WriteClaim) external.ReadinessSource {
        return self.state().permit.source();
    }
    pub fn fail(self: *WriteClaim, reason: fs.Reason) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.cell.mutex);
        owned.stream.fail(reason);
        std.Io.Threaded.mutexUnlock(&owned.cell.mutex);
    }
    pub fn append(self: *WriteClaim, bytes: []const u8) WriteResult {
        const owned = self.state();
        switch (owned.permit.write(bytes)) {
            .pending => return .pending,
            .failed => |reason| return .{ .failed = reason },
            .ready => {},
        }
        const failure_reason = owned.stream.write(bytes);
        std.Io.Threaded.mutexLockUncancelable(&owned.cell.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.cell.mutex);
        if (owned.cell.phase != .open and owned.cell.phase != .sealing) owned.stream.fail(.io);
        if (owned.stream.finishAppend(bytes.len, failure_reason)) |reason| return .{ .failed = reason };
        owned.complete = true;
        return .written;
    }
    /// Destroys the claim. If the write did not complete, the stream is marked
    /// as failed, so the file can never be published.
    pub fn deinit(self: *WriteClaim) void {
        const owned = self.state();
        const permit = owned.permit;
        const complete = owned.complete;
        if (!complete) self.fail(.io);
        owned.cell.resourceAllocator().destroy(owned);
        if (complete) permit.finish() else permit.cancel();
    }
};

pub const WriteAdmission = union(enum) { claimed: *WriteClaim, pending: external.ReadinessSource, failed: fs.Reason, closed };
pub fn acquireWrite(item: Value) error{OutOfMemory}!WriteAdmission {
    const cell = resource.Resource.project(StreamRecord, item) orelse return .closed;
    var candidate: ?*WriteClaim.State = try cell.resourceAllocator().create(WriteClaim.State);
    defer if (candidate) |owned| cell.resourceAllocator().destroy(owned);
    var prepared: ?*WriterLane.Prepared = try cell.writes.prepare(cell.resourceAllocator());
    defer if (prepared) |owned| owned.discard();
    std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
    defer std.Io.Threaded.mutexUnlock(&cell.mutex);
    if (cell.phase != .open) return .closed;
    const stream = cell.phase.open.object;
    if (stream.failure()) |reason| return .{ .failed = reason };
    const permit = prepared.?.admitWriter(cell, 16) orelse return .{ .pending = external.readinessSource(StreamRecord, cell, 2) };
    prepared = null;
    const owned = candidate.?;
    owned.* = .{ .cell = cell, .stream = stream, .permit = permit };
    candidate = null;
    return .{ .claimed = @ptrCast(owned) };
}

fn dependentGroup(parent: Value, scope: *scheduler.TaskScope) error{ OutOfMemory, ScopeClosing }!?*scheduler.ExternalGroup {
    if (resource.Resource.project(StageRecord, parent)) |stage| return try stage.childGroup(scope);
    const cell = resource.Resource.project(DirectoryRecord, parent) orelse return null;
    std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
    defer std.Io.Threaded.mutexUnlock(&cell.mutex);
    if (cell.phase != .open) return error.ScopeClosing;
    if (cell.dependency == .attached) {
        cell.dependency.attached.group.retain();
        return cell.dependency.attached.group;
    }
    return null;
}

pub const Commit = union(enum) { pending: external.ReadinessSource, failed: fs.Reason, committed, closed };
/// Publishes a staging directory under its destination name. The function
/// stops admitting new operations before it waits for existing ones. On
/// failure, the value still holds the sealed private stage, and closing that
/// value waits for the rollback. After success, the publication cannot be
/// rolled back.
pub fn commit(item: Value) Commit {
    const cell = resource.Resource.project(StageRecord, item) orelse return .closed;
    return commitCell(StageRecord, cell);
}
pub fn commitFile(item: Value) Commit {
    const cell = resource.Resource.project(StreamRecord, item) orelse return .closed;
    return commitCell(StreamRecord, cell);
}
fn commitCell(comptime Record: type, cell: *Record) Commit {
    std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
    if (cell.phase == .open) {
        const active = cell.phase.open;
        cell.phase = .{ .sealing = active };
    }
    if (cell.phase != .sealing) {
        std.Io.Threaded.mutexUnlock(&cell.mutex);
        return .closed;
    }
    if (cell.phase.sealing.leases != 0 or cell.children == .open) {
        const group = cell.closingGroupLocked();
        std.Io.Threaded.mutexUnlock(&cell.mutex);
        if (group) |g| {
            g.close();
            g.release();
        }
        return .{ .pending = external.readinessSource(Record, cell, 1) };
    }
    // The rename is a single fixed operation, and it runs under the lock, so
    // it cannot interleave with cancellation.
    const failure = cell.phase.sealing.object.commit();
    std.Io.Threaded.mutexUnlock(&cell.mutex);
    if (failure) |reason| return .{ .failed = reason };
    cell.resourceClose();
    return .committed;
}

const Origin = union(enum) { directory: *DirectoryRecord, stage: *StageRecord };
const LeaseState = struct { origin: Origin, io: std.Io, dir: std.Io.Dir };
pub const Lease = opaque {
    fn state(self: *Lease) *LeaseState {
        return @ptrCast(@alignCast(self));
    }
    pub fn dir(self: *Lease) std.Io.Dir {
        return self.state().dir;
    }
    pub fn deinit(self: *Lease) void {
        const owned = self.state();
        owned.dir.close(owned.io);
        switch (owned.origin) {
            inline else => |origin| {
                origin.releaseLease();
                origin.resourceAllocator().destroy(owned);
                origin.releaseReadiness();
            },
        }
    }
};
pub fn acquire(item: Value) error{ OutOfMemory, Closed, Io }!*Lease {
    if (resource.Resource.project(DirectoryRecord, item)) |cell| return acquireRecord(DirectoryRecord, cell, .{ .directory = cell });
    if (resource.Resource.project(StageRecord, item)) |cell| return acquireRecord(StageRecord, cell, .{ .stage = cell });
    return error.Closed;
}
fn acquireRecord(comptime Record: type, cell: *Record, origin: Origin) error{ OutOfMemory, Closed, Io }!*Lease {
    const owned = try cell.issuer.allocator().create(LeaseState);
    errdefer cell.issuer.allocator().destroy(owned);
    std.Io.Threaded.mutexLockUncancelable(&cell.mutex);
    defer std.Io.Threaded.mutexUnlock(&cell.mutex);
    if (cell.phase != .open) return error.Closed;
    const root = if (Record == StageRecord) cell.phase.open.object.directory() else cell.phase.open.object;
    const dir = root.openDir(cell.io, ".", .{ .iterate = true }) catch return error.Io;
    cell.retainReadiness();
    cell.phase.open.leases += 1;
    owned.* = .{ .origin = origin, .io = cell.io, .dir = dir };
    return @ptrCast(owned);
}
