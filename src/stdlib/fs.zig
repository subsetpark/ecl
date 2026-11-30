//! Filesystem words that operate on filesystem roots and on directory
//! resources that task scopes own.
//!
//! Each confined operation selects a filesystem root and a canonical
//! relative path. First, the session's filesystem owner converts a root
//! symbol into a directory handle and holds that handle. Then
//! `filesystem_port` resolves the path beneath the handle, one component per
//! scheduler step. Reads, writes, copies, and listings proceed in fixed-size
//! steps. A mutation writes into a private sibling entry, and then publishes
//! that entry with one atomic namespace operation. The driver owns every
//! handle, every staging entry, and its admission permit until its bounded
//! cleanup releases them.

const std = @import("std");
const driver_completion = @import("../driver_completion.zig");
const dict = @import("../dict.zig");
const directory_order = @import("../directory_order.zig");
const env = @import("../env.zig");
const external = @import("../external.zig");
const directory = @import("../directory_resource.zig");
const fsport = @import("../filesystem_port.zig");
const heap = @import("../heap.zig");
const intern = @import("../intern.zig");
const kernel_storage = @import("../kernel_storage.zig");
const list = @import("../list.zig");
const machine = @import("../machine.zig");
const poll = @import("../poll.zig");
const value = @import("../value.zig");

const Fiber = machine.Fiber;
const MachineError = machine.MachineError;
const Value = value.Value;

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\Filesystem words take a root and a `path` string. The root is a symbol that refers to a
    \\filesystem root, or a directory resource. The command line provides `` `cwd `` for the
    \\startup working directory, and an application may open other host directories explicitly.
    \\Every filesystem operation is available on every root, subject to operating-system
    \\permissions and runtime limits.
    \\
    \\A path is a UTF-8 slash path in the canonical grammar. The path `.` denotes the root itself.
    \\Every other path is one or more nonempty components separated by exactly one `/`. No
    \\component may be `.` or `..` or contain NUL, and a path has no leading, trailing, or repeated
    \\separator. Backslash is an ordinary filename character. These words never normalize a path,
    \\so normalize it with `path.normalize` and check the result with `path.valid-relative?` first.
    \\The words that act on a child entry (`create-*`, `replace-*`, `mkdir`, `rename`,
    \\`remove-file`, `remove-dir`) reject `.`.
    \\
    \\A path is resolved relative to the root's open directory handle. An intermediate symlink is
    \\followed only while its target stays within the root. Resolution refuses an absolute target,
    \\a relative target that would climb above the root, more than 40 followed links, and more
    \\than 64 KiB of expanded resolver input. `child-dir`, `open-list`, `open-reader`,
    \\`read-bytes`, `read-text`, `stat`, `list`, and the source side of `copy` follow a final link
    \\under the same rule, and every other word acts on the final entry itself. Containment is
    \\never checked by comparing path prefixes.
    \\
    \\A failure of a word that takes a path carries a data dictionary. The dictionary holds
    \\`` `operation `` (the word's own symbol); `` `root `` and `` `path `` (or, for `copy`,
    \\`` `source-root ``, `` `source-path ``, `` `destination-root ``, and
    \\`` `destination-path ``); and a `` `reason `` symbol from this closed list:
    \\`` `invalid-path ``, `` `unknown-root ``, `` `not-found ``, `` `already-exists ``,
    \\`` `not-directory ``, `` `is-directory ``, `` `not-regular ``, `` `not-empty ``,
    \\`` `symlink-loop ``, `` `symlink-escape ``, `` `invalid-utf8 ``, `` `limit ``,
    \\`` `access-denied ``, `` `read-only ``, `` `no-space ``, `` `busy ``, `` `cross-device ``,
    \\`` `unsupported ``, `` `changed ``, or `` `io ``. The error kind is `` `type `` for a value of
    \\the wrong kind or a byte-list element outside `0..255`, `` `domain `` for a malformed path or
    \\an unknown root, `` `overflow `` for a configured limit, `` `cancelled `` for cancellation,
    \\and `` `io `` for filesystem state and host failures. Host error names never appear in the
    \\data.
    \\
    \\The transfer limit (1 GiB by default) bounds reads, writes, and copies, and they proceed in
    \\64 KiB steps. An entry count (100,000) and the total bytes of the names (64 MiB) bound a
    \\listing. A session runs at most 64 path operations at once. Further operations wait in
    \\arrival order, and the wait can be cancelled. Operations on an open writer, cursor, or stage,
    \\and the wait for a contended lock, do not hold one of those 64 permits. A mutation writes the
    \\complete contents into a private sibling entry and then publishes them with one atomic
    \\namespace operation, so a failure or cancellation before the commit leaves the destination
    \\unchanged. The staged contents are flushed to the device before publication, so a crash
    \\after the commit cannot leave an empty file under the final name. The durability of
    \\directory entries, ownership, timestamps, and extended attributes are not promised. A
    \\created file uses the host's ordinary creation mode under the process umask, a replaced file
    \\keeps its permission bits, and a copy receives the source's permission bits under the umask.
;

pub const words = [_]env.BuiltinWord{
    .{ .name = "open-writer", .effect = "root path -- writer", .doc = "Open a writer that stages the contents of a regular file at `path`, which must not exist yet. The parent directory must exist, and `.` is rejected. A writer is not a directory resource. The writer keeps its root alive until its cleanup has finished. A writer opened through a stage stays dependent on that stage even after the writer is transferred to another task. Closing a writer that has not been committed removes its staged contents and creates nothing at the destination.", .primitive = openWriter },
    .{ .name = "open-reader", .effect = "root path -- stream", .doc = "Open a regular file, following a final link within the root, and return it as a readable byte stream for `stream.read`, `stream.read-line`, `stream.read-all`, and the `io` readers. The file has no size limit, because the stream is read one chunk at a time. The calling task scope owns the file. `port.close` closes the file before the task scope ends and waits for cleanup. A read after the file has been closed in either way raises `` `io ``. A directory fails with reason `` `is-directory ``, and an object that is not a regular file fails with reason `` `not-regular ``.", .primitive = openReader },
    .{ .name = "write-chunk", .effect = "writer bytes --", .doc = "Append at most 65536 integer bytes to the writer's staged contents. The transfer limit (1 GiB by default) applies to the whole stream, including earlier chunks. If an append fails or is cancelled after the writer has accepted it, the writer can no longer publish its partial contents. A validation failure before the writer accepts the append does not have this effect.", .primitive = writeChunk },
    .{ .name = "commit-file", .effect = "writer --", .doc = "Stop accepting appends, flush the completed stream to the device, and atomically publish it at the destination, which must still be absent. Publication and cancellation do not overlap. On success, `commit-file` waits until the writer's cleanup has finished. On failure, the writer keeps its unpublished staged contents until `port.close` or the end of its task scope cleans them up. After the word has been permitted to publish, it does not need to allocate.", .primitive = commitFile },
    .{ .name = "open-list", .effect = "root path -- cursor", .doc = "Open a cursor that enumerates a directory within the root one entry at a time. The calling task scope owns the cursor. The cursor is a port resource, and it is not a directory root. The cursor holds its directory descriptor until `port.close`, or until its task scope exits. A cursor opened through a stage, or through a descendant of a stage, also closes when the stage is sealed.", .primitive = openList },
    .{ .name = "next-entry", .effect = "cursor -- entry", .doc = "Return the next entry as a `{name string kind symbol}` dictionary, or `{}` after the last entry; every later call also returns `{}`. The kinds are `` `file ``, `` `directory ``, `` `symlink ``, and `` `other ``. The `.` and `..` entries are omitted, and a symlink is described without following it. Names must be valid UTF-8. The host filesystem decides the order of the entries and whether concurrent changes to the directory are visible, because the cursor does not take a snapshot of the directory. Concurrent calls receive distinct entries, although they may complete out of order. Each result keeps its name after later calls and after the cursor closes. A closed cursor raises `` `io ``. The cursor does not load the whole directory, and the total limits of `list` do not apply, so a caller can stop and close the cursor at any entry.", .primitive = nextEntry },
    .{ .name = "stage-dir", .effect = "root destination -- stage", .doc = "Create a private sibling directory of `destination`, and return it as a directory resource that the calling task scope owns. The parent of `destination` must exist. Filesystem words accept the stage as a root. `port.close`, or the exit of the task scope, closes the stage's descendant resources, removes the staged tree recursively, and waits for both to finish; nothing is published at the destination. The staging directory uses mode `0700` under the process umask.", .primitive = stageDirectory },
    .{ .name = "commit-dir", .effect = "stage --", .doc = "Seal the stage: reject further operations on it, close its descendant resources, and wait for the operations already accepted. Then atomically publish the stage at the destination, which must be absent. If any entry exists at the destination, `commit-dir` fails with `` `io `` and leaves that entry unchanged. After a failure, the sealed stage remains, and `port.close` removes it and waits for cleanup. On success, `commit-dir` waits until the descriptors are closed, and the published tree stays in place even if the task is cancelled afterward. The publication is atomic in the namespace, but the durability of directory entries across a host crash is not promised.", .primitive = commitDirectory },
    .{ .name = "mkdirs", .effect = "root path --", .doc = "Create every missing directory on `path`, including the final one. Existing directories are kept, including directories reached through a symlink within the root. `.` does nothing. Every component is resolved by the ordinary confined resolution. After a failure or cancellation, the directories created before that point may remain.", .primitive = makeDirectories },
    .{ .name = "remove-tree", .effect = "root path --", .doc = "Remove a directory and all of its contents. The final entry must be a directory, and `.` is rejected. A symlink inside the tree is removed, and its target is not followed. The removal proceeds in steps and can be cancelled. After a failure, partly removed contents may remain under temporary entry names. The removal uses a bounded number of descriptors, and it does not allocate after it has opened the selected directory.", .primitive = removeTree },
    .{ .name = "lock", .effect = "root path -- lock", .doc = "Acquire an exclusive advisory lock on a regular file, and create an empty file if `path` does not exist. Existing contents are kept. A final symlink, or an entry that is not a regular file, is rejected. While another holder has the lock, the task parks between attempts, and the wait can be cancelled. The returned port holds the lock until `port.close`, or until the task scope that owns it exits. A lock is not a directory resource. The lock file remains after the lock is released. Applications that coordinate through the lock must keep its directory entry in place, because replacing or deleting the file creates a different lock. An advisory lock coordinates only the applications that use it, and it does not prevent other access to the file.", .primitive = advisoryLock },
    .{ .name = "open-dir", .effect = "host-path -- directory", .doc = "Open the directory at an absolute host path, subject to operating-system permissions, and return it as a directory resource that the calling task scope owns. Host symlinks may be followed while this root is opened. A relative path is rejected. `port.close` closes the resource and waits for cleanup, and the exit of the task scope does the same. A directory that is closing rejects new operations with `` `io ``. Closing first waits until the operations already accepted have released the descriptors they hold, and then it waits for the backend's cleanup.", .primitive = openDirectory },
    .{ .name = "child-dir", .effect = "root path -- directory", .doc = "Open a directory beneath an existing root as a separate directory resource. Resolution, including a final symlink, is confined to that root. The new directory becomes the containment boundary for paths beneath it. Closing an ordinary parent directory resource does not close the child. However, a child of a stage, and every further descendant, closes when the stage is sealed or closed, even after ownership of the child has been transferred to another task. `.` opens the root itself.", .primitive = childDirectory },
    .{ .name = "read-bytes", .effect = "root path -- bytes", .doc = "Read one regular file, following a final link within the root, and return its exact bytes as an integer list. The word reads as many bytes as the file had when it was opened. If the file grows or shrinks during the read, the word fails with `` `io `` and reason `` `changed ``. A directory fails with `` `io `` and reason `` `is-directory ``; an object that is not a regular file fails with `` `io `` and reason `` `not-regular ``; a file larger than the transfer limit raises `` `overflow ``.", .primitive = readBytes },
    .{ .name = "read-text", .effect = "root path -- string", .doc = "Read one regular file as `read-bytes` does, and decode it as UTF-8. Invalid UTF-8 fails with `` `io `` and reason `` `invalid-utf8 ``.", .primitive = readText },
    .{ .name = "create-bytes", .effect = "root path bytes --", .doc = "Atomically create a regular file that contains exactly `bytes`; the file must not exist yet. Every element of `bytes` is validated before anything is created on the filesystem. An existing regular file, directory, symlink (including a dangling one), or other entry fails with `` `io `` and reason `` `already-exists ``; a missing parent fails with `` `io `` and reason `` `not-found ``.", .primitive = createBytes },
    .{ .name = "create-text", .effect = "root path string --", .doc = "Atomically create an absent regular file holding the string as UTF-8, with the same collision contract as `create-bytes`.", .primitive = createText },
    .{ .name = "replace-bytes", .effect = "root path bytes --", .doc = "Atomically replace an existing regular file with exactly `bytes`. The final entry, checked without following a symlink, must be a regular file. An absent entry fails with `` `io `` and reason `` `not-found ``, and a symlink, directory, or other entry fails with `` `io `` and reason `` `not-regular ``. The replacement is a new inode, published by an atomic exchange. `replace-bytes` never creates a file that does not exist.", .primitive = replaceBytes },
    .{ .name = "replace-text", .effect = "root path string --", .doc = "Replace an existing regular file with UTF-8 text under the `replace-bytes` contract.", .primitive = replaceText },
    .{ .name = "publish-bytes", .effect = "root path bytes --", .doc = "Atomically publish complete file contents: create the destination if it does not exist, or replace it if it does. An entry that exists before staging must be a regular file; a symlink, a directory, or another entry fails with reason `` `not-regular ``. The published file keeps the permissions of the file it replaces, or it uses the host defaults when it is created. Publication replaces the final directory entry without following it. When several publications run concurrently, each one succeeds, and the last commit determines the contents. A directory that appears at the destination in the meantime causes a failure. A failed operation leaves its destination unchanged, and cancellation before the commit removes the staged contents. Cancellation after the commit does not undo the publication. The new contents become visible atomically, but the durability of directory entries across a crash is not promised.", .primitive = publishBytes },
    .{ .name = "publish-text", .effect = "root path string --", .doc = "Publish UTF-8 text under the `publish-bytes` contract.", .primitive = publishText },
    .{ .name = "stat", .effect = "root path -- metadata", .doc = "Follow the path, including a final link within the root, and describe the object reached with the same shapes as `lstat`. A dangling link fails with `` `io `` and reason `` `not-found ``.", .primitive = stat },
    .{ .name = "lstat", .effect = "root path -- metadata", .doc = "Describe the final entry without following it: `{kind file size n}` for a regular file, `{kind directory}`, `{kind symlink}`, or `{kind other}`. An absent entry fails with `` `io `` and reason `` `not-found ``.", .primitive = lstat },
    .{ .name = "exists?", .effect = "root path -- bool", .doc = "Return 1 when the final entry exists, and 0 when it is definitely absent. A final link is not followed, so a dangling link returns 1. A malformed path, an unknown root, denied access, a traversal failure such as a missing or escaping intermediate component, and a host failure raise an error instead of returning 0.", .primitive = exists },
    .{ .name = "list", .effect = "root path -- entries", .doc = "Follow the path to a directory, and return its children as `{name string kind file}`, `{name string kind directory}`, `{name string kind symlink}`, or `{name string kind other}` dictionaries. Each child is classified without following it, `.` and `..` are excluded, and the children are sorted by the Unicode scalar order of `` `name ``. A child name that is not valid UTF-8, an entry that vanishes or cannot be classified, or a listing that exceeds a limit fails the whole listing, so no child is ever omitted silently.", .primitive = listDirectory },
    .{ .name = "mkdir", .effect = "root path --", .doc = "Create one directory, which must not exist yet, beneath an existing parent. `mkdir` does not create missing parents. An existing entry of any kind fails with `` `io `` and reason `` `already-exists ``.", .primitive = mkdir },
    .{ .name = "copy", .effect = "source-root source-path destination-root destination-path --", .doc = "Copy a regular file to a destination entry that does not exist yet. A final link at the source is followed within the source root, and the two roots may differ. The copy is staged and then published atomically, and it never replaces an existing entry. An existing destination of any kind fails with `` `io `` and reason `` `already-exists ``. A source that is not a regular file fails with `` `io `` and reason `` `not-regular `` or `` `is-directory ``. The copy keeps the source file's permissions.", .primitive = copy },
    .{ .name = "rename", .effect = "root source-path destination-path --", .doc = "Rename an entry within one root, without replacing an existing entry. The source may be a regular file, a symlink, or a directory, and it is not followed. An existing destination fails with `` `io `` and reason `` `already-exists ``. A destination on another device fails with `` `io `` and reason `` `cross-device ``; `rename` does not fall back to a copy.", .primitive = rename },
    .{ .name = "remove-file", .effect = "root path --", .doc = "Remove one non-directory entry, including a symlink itself, without following it. A directory fails with `` `io `` and reason `` `is-directory ``.", .primitive = removeFile },
    .{ .name = "remove-dir", .effect = "root path --", .doc = "Remove one empty directory without following a final link. A nonempty directory fails with `` `io `` and reason `` `not-empty ``; a file or symlink fails with `` `io `` and reason `` `not-directory ``.", .primitive = removeDir },
};

const Operation = enum {
    open_writer,
    open_reader,
    open_list,
    stage_dir,
    mkdirs,
    remove_tree,
    lock,
    open_dir,
    child_dir,
    read_bytes,
    read_text,
    create_bytes,
    create_text,
    replace_bytes,
    replace_text,
    publish_bytes,
    publish_text,
    stat,
    lstat,
    exists,
    list,
    mkdir,
    copy,
    rename,
    remove_file,
    remove_dir,

    fn name(self: Operation) []const u8 {
        return switch (self) {
            .open_list => "open-list",
            .open_writer => "open-writer",
            .open_reader => "open-reader",
            .stage_dir => "stage-dir",
            .open_dir => "open-dir",
            .child_dir => "child-dir",
            .read_bytes => "read-bytes",
            .read_text => "read-text",
            .create_bytes => "create-bytes",
            .create_text => "create-text",
            .replace_bytes => "replace-bytes",
            .replace_text => "replace-text",
            .publish_bytes => "publish-bytes",
            .publish_text => "publish-text",
            .exists => "exists?",
            .remove_tree => "remove-tree",
            .remove_file => "remove-file",
            .remove_dir => "remove-dir",
            .mkdirs, .lock, .stat, .lstat, .list, .mkdir, .copy, .rename => @tagName(self),
        };
    }

    const Shape = enum { host, unary, payload, copy, rename };

    fn shape(self: Operation) Shape {
        return switch (self) {
            .open_dir => .host,
            .create_bytes, .create_text, .replace_bytes, .replace_text, .publish_bytes, .publish_text => .payload,
            .copy => .copy,
            .rename => .rename,
            else => .unary,
        };
    }

    fn textPayload(self: Operation) bool {
        return self == .create_text or self == .replace_text or self == .publish_text;
    }

    fn resolveMode(self: Operation) fsport.ResolveMode {
        return switch (self) {
            .open_list, .mkdirs, .child_dir, .open_reader, .read_bytes, .read_text, .stat, .list, .copy => .follow_final,
            else => .no_follow_final,
        };
    }

    /// Words that act on a child entry reject `.`, which denotes the root.
    fn requiresEntry(self: Operation) bool {
        return switch (self) {
            .open_writer, .stage_dir, .create_bytes, .create_text, .replace_bytes, .replace_text, .publish_bytes, .publish_text, .lock, .mkdir, .rename, .remove_tree, .remove_file, .remove_dir => true,
            .open_list, .mkdirs, .open_dir, .child_dir, .open_reader, .read_bytes, .read_text, .stat, .lstat, .exists, .list, .copy => false,
        };
    }
};

fn openWriter(fiber: *Fiber) MachineError!void {
    return begin(fiber, .open_writer);
}
fn openReader(fiber: *Fiber) MachineError!void {
    return begin(fiber, .open_reader);
}

fn openList(fiber: *Fiber) MachineError!void {
    return begin(fiber, .open_list);
}
fn nextEntry(fiber: *Fiber) MachineError!void {
    var cursor = try fiber.popValue();
    errdefer cursor.deinit();
    if (!directory.isEnumeration(cursor.borrow())) return fiber.typeError("a directory enumeration resource");
    const driver = try fiber.allocator.create(NextEntry);
    // SAFETY: reading initializes entry before the name phase uses it.
    driver.* = .{ .cursor = cursor.take(), .entry = undefined };
    fiber.adoptDriver(driver);
}
const NextEntry = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .self_owned;
    cursor: Value,
    entry: directory.Entry,
    state: union(enum) { reading, name: kernel_storage.Utf8Materializer, complete } = .reading,
    pub fn deinit(self: *@This(), releases: *heap.ReleaseDomain, _: std.mem.Allocator) void {
        if (self.state == .name) self.state.name.retire(releases);
        releases.releaseValue(self.cursor);
    }
    pub fn advance(fiber: *Fiber, self: *@This()) MachineError!machine.WorkProgress {
        if (self.state == .reading) switch (directory.next(self.cursor)) {
            .pending => return .stepped,
            .closed => return fiber.fail(.io, "directory enumeration is closed"),
            .failed => |reason| return fiber.fail(errorKindFor(reason), reason.message()),
            .end => {
                self.state = .complete;
                return .{ .output = try dict.fromUniquePairs(fiber.allocator, fiber.releases, &.{}) };
            },
            .entry => |entry| {
                self.entry = entry;
                self.state = .{ .name = .init(fiber.allocator, self.entry.name[0..self.entry.length]) };
            },
        };
        return switch (self.state.name.advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return fiber.fail(.io, "directory entry is not UTF-8"),
        }) {
            .pending => .stepped,
            .complete => |name| result: {
                self.state.name.deinit();
                self.state = .complete;
                defer fiber.releases.releaseValue(name);
                break :result .{ .output = try dict.fromUniquePairs(fiber.allocator, fiber.releases, &.{
                    .{ .{ .symbol = .{ .name = try intern.intern("name") } }, name },
                    .{ .{ .symbol = .{ .name = try intern.intern("kind") } }, .{ .symbol = .{ .name = try intern.intern(self.entry.kind.symbol()) } } },
                }) };
            },
        };
    }
};

fn stageDirectory(fiber: *Fiber) MachineError!void {
    return begin(fiber, .stage_dir);
}
fn commitDirectory(fiber: *Fiber) MachineError!void {
    var stage = try fiber.popValue();
    errdefer stage.deinit();
    if (!directory.isStage(stage.borrow())) return fiber.typeError("a directory staging resource");
    const driver = try fiber.allocator.create(CommitDirectory);
    driver.* = .{ .stage = stage.take() };
    fiber.adoptDriver(driver);
}
fn commitFile(fiber: *Fiber) MachineError!void {
    var writer = try fiber.popValue();
    errdefer writer.deinit();
    if (!directory.isStream(writer.borrow())) return fiber.typeError("a filesystem writer resource");
    const driver = try fiber.allocator.create(CommitDirectory);
    driver.* = .{ .stage = writer.take(), .kind = .file };
    fiber.adoptDriver(driver);
}
const CommitDirectory = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .self_owned;
    stage: Value,
    kind: enum { directory, file } = .directory,
    state: enum { sealing, joining } = .sealing,
    pub fn deinit(self: *@This(), releases: *heap.ReleaseDomain, _: std.mem.Allocator) void {
        releases.releaseValue(self.stage);
    }
    pub fn advance(fiber: *Fiber, self: *@This()) MachineError!machine.WorkProgress {
        if (self.state == .sealing) switch (if (self.kind == .directory) directory.commit(self.stage) else directory.commitFile(self.stage)) {
            .closed => return failResource(fiber, self.stage, if (self.kind == .directory) "commit-dir" else "commit-file", .io),
            .failed => |reason| return failResource(fiber, self.stage, if (self.kind == .directory) "commit-dir" else "commit-file", reason),
            .pending => |source| {
                try fiber.park(.{ .external = source });
                return .{ .yielded = .park };
            },
            .committed => self.state = .joining,
        };
        const port = @import("../port_resource.zig").Resource.fromValue(self.stage).?;
        if (!port.joined()) {
            try fiber.park(.{ .external = port.source() });
            return .{ .yielded = .park };
        }
        return .completed;
    }
};

fn failResource(fiber: *Fiber, item: Value, operation: []const u8, reason: fsport.Reason) MachineError {
    const operation_symbol = try intern.intern(operation);
    const reason_symbol = try reasonSymbol(reason);
    const path = try list.fromCodepoints(fiber.allocator, &.{'.'});
    defer fiber.releases.releaseValue(path);
    const failure = fiber.fail(errorKindFor(reason), reason.message());
    fiber.addErrorFilesystem(.{
        .operation = .{ .symbol = .{ .name = operation_symbol } },
        .reason = .{ .symbol = .{ .name = reason_symbol } },
        .target = .{ .single = .{ .root = item, .path = path } },
    });
    return failure;
}

fn writeChunk(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var payload = try fiber.popValue();
    errdefer payload.deinit();
    if (payload.borrow() != .list) return fiber.typeError("a byte list to write");
    var writer = try fiber.popValue();
    errdefer writer.deinit();
    if (!directory.isStream(writer.borrow())) return fiber.typeError("a filesystem writer resource");
    const driver = try fiber.allocator.create(WriteChunk);
    driver.* = .{ .writer = writer.take(), .payload = payload.take() };
    fiber.adoptDriver(driver);
}
const WriteChunk = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .self_owned;
    writer: Value,
    payload: Value,
    claim: ?*directory.WriteClaim = null,
    state: union(enum) { validating: usize, waiting, admitted, encoding: kernel_storage.ByteVectorEncoder, writing: kernel_storage.ByteVector } = .{ .validating = 0 },
    pub fn deinit(self: *@This(), releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        switch (self.state) {
            .validating, .waiting, .admitted => {},
            .encoding => |*encoder| encoder.deinit(),
            .writing => |*bytes| bytes.retire(releases, allocator),
        }
        if (self.claim) |claim| claim.deinit();
        releases.releaseValue(self.writer);
        releases.releaseValue(self.payload);
    }
    pub fn advance(fiber: *Fiber, self: *@This()) MachineError!machine.WorkProgress {
        switch (self.state) {
            .validating => |*index| {
                const count = self.payload.list.length();
                if (self.payload.list.kind() != .leaf_u8) {
                    const end = index.* + fiber.workBudget().take(count - index.*);
                    while (index.* < end) : (index.* += 1) {
                        const item = list.atUnchecked(self.payload, index.*);
                        if (item != .int or item.int < 0 or item.int > 255)
                            return fiber.failAtIndex(.type, "byte list members must be integers from 0 through 255", index.*);
                    }
                    if (index.* != count) return .stepped;
                }
                self.state = .waiting;
            },
            .waiting => switch (try directory.acquireWrite(self.writer)) {
                .closed => return failResource(fiber, self.writer, "write-chunk", .io),
                .failed => |reason| return failResource(fiber, self.writer, "write-chunk", reason),
                .pending => |source| {
                    try fiber.park(.{ .external = source });
                    return .{ .yielded = .park };
                },
                .claimed => |claim| {
                    self.claim = claim;
                    self.state = .admitted;
                },
            },
            .admitted => {
                const claim = self.claim.?;
                if (!claim.ready()) {
                    try fiber.park(.{ .external = claim.source() });
                    return .{ .yielded = .park };
                }
                if (self.payload.list.length() > @min(fsport.transfer_quantum, claim.remaining())) {
                    claim.fail(.limit);
                    return failResource(fiber, self.writer, "write-chunk", .limit);
                }
                self.state = .{ .encoding = .init(fiber.allocator, self.payload) };
            },
            .encoding => |*encoder| switch (encoder.advance(fiber.workBudget()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidByte => return fiber.failAtIndex(.type, "byte list members must be integers from 0 through 255", encoder.invalid_index.?),
            }) {
                .pending => {},
                .complete => |bytes| {
                    encoder.deinit();
                    self.state = .{ .writing = bytes };
                },
            },
            .writing => |*bytes| {
                switch (self.claim.?.append(bytes.bytes())) {
                    .written => {
                        fiber.pollKernel() catch |err| {
                            self.claim.?.fail(.io);
                            @import("../port_resource.zig").Resource.fromValue(self.writer).?.close();
                            return err;
                        };
                        return .completed;
                    },
                    .failed => |reason| return failResource(fiber, self.writer, "write-chunk", reason),
                    .pending => try fiber.park(.{ .external = self.claim.?.source() }),
                }
            },
        }
        return fiber.afterStep();
    }
};

fn makeDirectories(fiber: *Fiber) MachineError!void {
    return begin(fiber, .mkdirs);
}
fn removeTree(fiber: *Fiber) MachineError!void {
    return begin(fiber, .remove_tree);
}
fn advisoryLock(fiber: *Fiber) MachineError!void {
    return begin(fiber, .lock);
}
fn openDirectory(fiber: *Fiber) MachineError!void {
    return begin(fiber, .open_dir);
}
fn childDirectory(fiber: *Fiber) MachineError!void {
    return begin(fiber, .child_dir);
}

fn readBytes(fiber: *Fiber) MachineError!void {
    return begin(fiber, .read_bytes);
}
fn readText(fiber: *Fiber) MachineError!void {
    return begin(fiber, .read_text);
}
fn createBytes(fiber: *Fiber) MachineError!void {
    return begin(fiber, .create_bytes);
}
fn createText(fiber: *Fiber) MachineError!void {
    return begin(fiber, .create_text);
}
fn replaceBytes(fiber: *Fiber) MachineError!void {
    return begin(fiber, .replace_bytes);
}
fn replaceText(fiber: *Fiber) MachineError!void {
    return begin(fiber, .replace_text);
}
fn publishBytes(fiber: *Fiber) MachineError!void {
    return begin(fiber, .publish_bytes);
}
fn publishText(fiber: *Fiber) MachineError!void {
    return begin(fiber, .publish_text);
}
fn stat(fiber: *Fiber) MachineError!void {
    return begin(fiber, .stat);
}
fn lstat(fiber: *Fiber) MachineError!void {
    return begin(fiber, .lstat);
}
fn exists(fiber: *Fiber) MachineError!void {
    return begin(fiber, .exists);
}
fn listDirectory(fiber: *Fiber) MachineError!void {
    return begin(fiber, .list);
}
fn mkdir(fiber: *Fiber) MachineError!void {
    return begin(fiber, .mkdir);
}
fn copy(fiber: *Fiber) MachineError!void {
    return begin(fiber, .copy);
}
fn rename(fiber: *Fiber) MachineError!void {
    return begin(fiber, .rename);
}
fn removeFile(fiber: *Fiber) MachineError!void {
    return begin(fiber, .remove_file);
}
fn removeDir(fiber: *Fiber) MachineError!void {
    return begin(fiber, .remove_dir);
}

/// The argument values that the driver owns. The driver keeps them until
/// retirement, so that a failure can report them in its data.
const Inputs = struct {
    root: Value,
    path: Value,
    second_root: ?Value = null,
    second_path: ?Value = null,
    payload: ?Value = null,

    fn deinit(self: *Inputs, releases: *heap.ReleaseDomain) void {
        releases.releaseValue(self.root);
        releases.releaseValue(self.path);
        if (self.second_root) |item| releases.releaseValue(item);
        if (self.second_path) |item| releases.releaseValue(item);
        if (self.payload) |item| releases.releaseValue(item);
        // SAFETY: every owned value has been released; poisoning prevents an
        // accidental second release through this value.
        self.* = undefined;
    }
};

const Payload = union(enum) {
    bytes: kernel_storage.ByteVector,
    text: []u8,

    fn slice(self: *const Payload) []const u8 {
        return switch (self.*) {
            .bytes => |*bytes| bytes.bytes(),
            .text => |text| text,
        };
    }

    fn retire(self: *Payload, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .bytes => |*bytes| bytes.retire(releases, allocator),
            .text => |text| allocator.free(text),
        }
        // SAFETY: the active payload has been released; poisoning prevents an
        // accidental second disposal through this value.
        self.* = undefined;
    }
};

fn begin(fiber: *Fiber, operation: Operation) MachineError!void {
    const count: usize = switch (operation.shape()) {
        .host => 1,
        .unary => 2,
        .payload, .rename => 3,
        .copy => 4,
    };
    try fiber.require(count);
    // SAFETY: every arm of the switch below assigns the whole value before
    // it is read, and an arm that fails returns before reaching a read.
    var inputs: Inputs = undefined;
    switch (operation.shape()) {
        .host => {
            var path = try fiber.popValue();
            errdefer path.deinit();
            if (!path.borrow().isString()) return fiber.typeError("an absolute host directory path");
            inputs = .{ .root = .{ .symbol = .{ .name = try intern.intern("host") } }, .path = path.take() };
        },
        .unary => {
            var path = try fiber.popValue();
            errdefer path.deinit();
            if (!path.borrow().isString()) return fiber.typeError("a string path");
            var root = try fiber.popValue();
            errdefer root.deinit();
            if (!validRoot(root.borrow())) return fiber.typeError("a root symbol or directory resource");
            inputs = .{ .root = root.take(), .path = path.take() };
        },
        .payload => {
            var payload = try fiber.popValue();
            errdefer payload.deinit();
            if (operation.textPayload()) {
                if (!payload.borrow().isString()) return fiber.typeError("a string to write");
            } else if (payload.borrow() != .list) return fiber.typeError("a byte list to write");
            var path = try fiber.popValue();
            errdefer path.deinit();
            if (!path.borrow().isString()) return fiber.typeError("a string path");
            var root = try fiber.popValue();
            errdefer root.deinit();
            if (!validRoot(root.borrow())) return fiber.typeError("a root symbol or directory resource");
            inputs = .{ .root = root.take(), .path = path.take(), .payload = payload.take() };
        },
        .copy => {
            var destination_path = try fiber.popValue();
            errdefer destination_path.deinit();
            if (!destination_path.borrow().isString()) return fiber.typeError("a string destination path");
            var destination_root = try fiber.popValue();
            errdefer destination_root.deinit();
            if (!validRoot(destination_root.borrow())) return fiber.typeError("a destination root symbol or directory resource");
            var source_path = try fiber.popValue();
            errdefer source_path.deinit();
            if (!source_path.borrow().isString()) return fiber.typeError("a string source path");
            var source_root = try fiber.popValue();
            errdefer source_root.deinit();
            if (!validRoot(source_root.borrow())) return fiber.typeError("a source root symbol or directory resource");
            inputs = .{
                .root = source_root.take(),
                .path = source_path.take(),
                .second_root = destination_root.take(),
                .second_path = destination_path.take(),
            };
        },
        .rename => {
            var destination_path = try fiber.popValue();
            errdefer destination_path.deinit();
            if (!destination_path.borrow().isString()) return fiber.typeError("a string destination path");
            var source_path = try fiber.popValue();
            errdefer source_path.deinit();
            if (!source_path.borrow().isString()) return fiber.typeError("a string source path");
            var root = try fiber.popValue();
            errdefer root.deinit();
            if (!validRoot(root.borrow())) return fiber.typeError("a root symbol or directory resource");
            heap.retainValue(root.borrow());
            inputs = .{
                .root = root.borrow(),
                .path = source_path.take(),
                .second_root = root.take(),
                .second_path = destination_path.take(),
            };
        },
    }
    errdefer inputs.deinit(fiber.releases);
    const symbols = try Symbols.init(operation);
    const access = fiber.inherited.runtime().filesystem_access;
    const driver = try fiber.allocator.create(Driver);
    errdefer fiber.allocator.destroy(driver);
    const path_cursor = kernel_storage.StringEncoder.init(fiber.allocator, inputs.path);
    driver.* = .{
        .allocator = fiber.allocator,
        .io = fsport.hostIo(access),
        .access = access,
        .limits = fsport.limitsOf(access),
        .operation = operation,
        .symbols = symbols,
        .inputs = inputs,
        .state = .{ .encode_path = path_cursor },
    };
    fiber.adoptDriver(driver);
}

/// The interned names that a failure or a result needs. They are interned
/// before the driver is created, so that later steps never allocate for a
/// name.
const Symbols = struct {
    operation: u32,
    kind: u32,
    size: u32,
    name: u32,
    file: u32,
    directory: u32,
    symlink: u32,
    other: u32,

    fn init(operation: Operation) error{OutOfMemory}!Symbols {
        return .{
            .operation = try intern.intern(operation.name()),
            .kind = try intern.intern("kind"),
            .size = try intern.intern("size"),
            .name = try intern.intern("name"),
            .file = try intern.intern("file"),
            .directory = try intern.intern("directory"),
            .symlink = try intern.intern("symlink"),
            .other = try intern.intern("other"),
        };
    }

    fn entryKind(self: Symbols, kind: fsport.EntryKind) u32 {
        return switch (kind) {
            .file => self.file,
            .directory => self.directory,
            .symlink => self.symlink,
            .other => self.other,
        };
    }
};

fn reasonSymbol(reason: fsport.Reason) error{OutOfMemory}!u32 {
    return intern.intern(reason.symbol());
}

fn errorKindFor(reason: fsport.Reason) machine.ErrorKind {
    return switch (reason) {
        .invalid_path, .unknown_root => .domain,
        .limit => .overflow,
        else => .io,
    };
}

fn failInputs(
    fiber: *Fiber,
    kind: machine.ErrorKind,
    reason: fsport.Reason,
    operation: Operation,
    symbols: Symbols,
    inputs: *const Inputs,
) MachineError {
    const reason_symbol = try reasonSymbol(reason);
    const failure = fiber.fail(kind, reason.message());
    fiber.addErrorFilesystem(.{
        .operation = .{ .symbol = .{ .name = symbols.operation } },
        .reason = .{ .symbol = .{ .name = reason_symbol } },
        .target = if (operation == .copy) .{ .transfer = .{
            .source_root = inputs.root,
            .source_path = inputs.path,
            .destination_root = inputs.second_root.?,
            .destination_path = inputs.second_path.?,
        } } else .{ .single = .{ .root = inputs.root, .path = inputs.path } },
    });
    return failure;
}

const Listed = struct {
    name: []u8,
    kind: fsport.EntryKind,

    /// Whether `left` sorts before `right`. Names are valid UTF-8, so byte
    /// order is the same as Unicode scalar order.
    fn lessThan(left: *const Listed, right: *const Listed) bool {
        return std.mem.order(u8, left.name, right.name) == .lt;
    }
};
const EntryList = poll.ChunkList(Listed);
const Orderer = directory_order.Orderer(Listed, Listed.lessThan);

fn validRoot(item: Value) bool {
    return fsport.isRoot(item);
}
const RootSelection = fsport.RootSelection;

const Driver = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .bounded_retirement;

    retirement: heap.ReleaseDomain.Retirement = .{},
    completion: driver_completion.Completion = .{},
    allocator: std.mem.Allocator,
    io: std.Io,
    access: *external.FilesystemAccess,
    limits: fsport.Limits,
    operation: Operation,
    symbols: Symbols,
    inputs: Inputs,
    path: ?[]u8 = null,
    second_path: ?[]u8 = null,
    payload: ?Payload = null,
    root: ?RootSelection = null,
    second_root: ?RootSelection = null,
    admission: fsport.Admission = .{},
    resolved: ?fsport.Resolved = null,
    second: ?fsport.Resolved = null,
    /// The listing entries that the build state passes to the retirement
    /// steps that release values. They are freed after every built value has
    /// been released.
    pending_entries: ?EntryList = null,
    state: State,

    const Read = struct {
        file: std.Io.File,
        buffer: []u8,
        offset: usize = 0,
    };
    const Collect = struct {
        dir: std.Io.Dir,
        iterator: std.Io.Dir.Iterator,
        entries: EntryList,
        name_bytes: usize = 0,
    };
    const Ordering = struct {
        entries: EntryList,
        orderer: Orderer,
    };
    const Build = struct {
        entries: EntryList,
        sorted: []*const Listed,
        values: []Value,
        built: usize = 0,
        name: ?kernel_storage.Utf8Materializer = null,
    };
    const Result = struct {
        entries: EntryList,
        sorted: []*const Listed,
        values: []Value,
        built: usize,
        materializer: list.ValueMaterializer,
    };
    const Release = struct {
        entries: EntryList,
        sorted: []*const Listed,
        values: []Value,
        built: usize,
        index: usize = 0,
        result: Value,
    };
    const Write = struct {
        staged: fsport.StagedFile,
        offset: usize = 0,
    };
    const Copy = struct {
        file: std.Io.File,
        size: usize,
        offset: usize = 0,
        staged: fsport.StagedFile,
        buffer: []u8,
    };
    const State = union(enum) {
        encode_path: kernel_storage.StringEncoder,
        encode_second_path: kernel_storage.StringEncoder,
        encode_text: kernel_storage.StringEncoder,
        encode_bytes: kernel_storage.ByteVectorEncoder,
        authorize,
        resolve: fsport.Resolver,
        resolve_second: fsport.Resolver,
        act,
        removing_tree: fsport.TreeRemoval,
        waiting_lock: std.Io.File,
        read: Read,
        bytes_value: struct { buffer: []u8, materializer: list.ByteListMaterializer },
        text_value: struct { buffer: []u8, materializer: kernel_storage.Utf8Materializer },
        list_collect: Collect,
        list_order: Ordering,
        list_build: Build,
        list_result: Result,
        list_release: Release,
        write: Write,
        commit: fsport.StagedFile,
        copy: Copy,
        complete,
        /// A state used only during retirement: frees the listing entries, one
        /// per step.
        cleanup_entries: struct { entries: EntryList, iterator: EntryList.Iterator },
        /// A state used only during retirement: releases the built values, one
        /// per step.
        cleanup_values: struct { values: []Value, built: usize, index: usize },
        cleanup_done,
    };

    /// The driver handles its own cancellation: it polls while its operation
    /// runs, and its cleanup must finish even after the fiber is cancelled.
    pub const cancellation: machine.DriverCancellation = .own;

    pub fn advance(fiber: *Fiber, self: *Driver) MachineError!machine.WorkProgress {
        return self.completion.advance(fiber, self);
    }

    pub fn advanceOperation(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        try fiber.pollKernel();
        return switch (self.state) {
            .encode_path => |*cursor| self.encodePath(fiber, cursor, .primary),
            .encode_second_path => |*cursor| self.encodePath(fiber, cursor, .second),
            .encode_text => |*encoder| self.encodeText(fiber, encoder),
            .encode_bytes => |*encoder| self.encodeBytes(fiber, encoder),
            .authorize => self.authorize(fiber),
            .resolve => |*resolver| self.resolve(fiber, resolver, .primary),
            .resolve_second => |*resolver| self.resolve(fiber, resolver, .second),
            .act => self.act(fiber),
            .waiting_lock => |file| self.waitForLock(fiber, file),
            .removing_tree => |*tree| self.removeTreeStep(fiber, tree),
            .read => |*read| self.readStep(fiber, read),
            .bytes_value => |*building| self.materializeBytes(fiber, building),
            .text_value => |*building| self.materializeText(fiber, building),
            .list_collect => |*collect| self.collectEntries(fiber, collect),
            .list_order => |*ordering| self.orderEntries(fiber, ordering),
            .list_build => |*build| self.buildEntries(fiber, build),
            .list_result => |*result| self.materializeEntries(fiber, result),
            .list_release => |*release| self.releaseEntries(fiber, release),
            .write => |*write| self.writeStep(fiber, write),
            .commit => |*staged| self.commitStep(fiber, staged),
            .copy => |*copying| self.copyStep(fiber, copying),
            .complete, .cleanup_entries, .cleanup_values, .cleanup_done => unreachable,
        };
    }

    const Which = enum { primary, second };

    fn fail(self: *Driver, fiber: *Fiber, reason: fsport.Reason) MachineError {
        return failInputs(fiber, errorKindFor(reason), reason, self.operation, self.symbols, &self.inputs);
    }

    fn failMessage(self: *Driver, fiber: *Fiber, kind: machine.ErrorKind, reason: fsport.Reason, message: []const u8) MachineError {
        const reason_symbol = try reasonSymbol(reason);
        const failure = fiber.fail(kind, message);
        fiber.addErrorFilesystem(.{
            .operation = .{ .symbol = .{ .name = self.symbols.operation } },
            .reason = .{ .symbol = .{ .name = reason_symbol } },
            .target = if (self.operation == .copy) .{ .transfer = .{
                .source_root = self.inputs.root,
                .source_path = self.inputs.path,
                .destination_root = self.inputs.second_root.?,
                .destination_path = self.inputs.second_path.?,
            } } else .{ .single = .{ .root = self.inputs.root, .path = self.inputs.path } },
        });
        return failure;
    }

    fn encodePath(
        self: *Driver,
        fiber: *Fiber,
        cursor: *kernel_storage.StringEncoder,
        which: Which,
    ) MachineError!driver_completion.Progress {
        switch (cursor.advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCodepoint => return self.failMessage(fiber, .domain, .invalid_path, "path contains an invalid Unicode scalar"),
        }) {
            .pending => return .stepped,
            .complete => |bytes| {
                cursor.deinit();
                switch (which) {
                    .primary => {
                        self.path = bytes;
                        if (self.inputs.second_path) |second| {
                            self.state = .{ .encode_second_path = .init(self.allocator, second) };
                        } else if (self.inputs.payload) |payload| {
                            self.state = if (self.operation.textPayload())
                                .{ .encode_text = .init(self.allocator, payload) }
                            else
                                .{ .encode_bytes = .init(self.allocator, payload) };
                        } else self.state = .authorize;
                    },
                    .second => {
                        self.second_path = bytes;
                        self.state = .authorize;
                    },
                }
                return .stepped;
            },
        }
    }

    fn encodeText(
        self: *Driver,
        fiber: *Fiber,
        encoder: *kernel_storage.StringEncoder,
    ) MachineError!driver_completion.Progress {
        switch (encoder.advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCodepoint => return self.failMessage(fiber, .domain, .invalid_utf8, "string contains an invalid Unicode scalar"),
        }) {
            .pending => return .stepped,
            .complete => |text| {
                encoder.deinit();
                self.payload = .{ .text = text };
                self.state = .authorize;
                return .stepped;
            },
        }
    }

    fn encodeBytes(
        self: *Driver,
        fiber: *Fiber,
        encoder: *kernel_storage.ByteVectorEncoder,
    ) MachineError!driver_completion.Progress {
        switch (encoder.advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidByte => return fiber.failAtIndex(
                .type,
                "byte list members must be integers from 0 through 255",
                encoder.invalid_index.?,
            ),
        }) {
            .pending => return .stepped,
            .complete => |bytes| {
                encoder.deinit();
                self.payload = .{ .bytes = bytes };
                self.state = .authorize;
                return .stepped;
            },
        }
    }

    /// Checks the path grammar and the transfer limit, waits for an admission
    /// permit, and acquires the root. All of these steps happen before any host
    /// object is opened.
    fn authorize(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        if (self.operation == .open_dir) {
            const dir = switch (fsport.openHostDirectory(self.access, self.path.?)) {
                .directory => |dir| dir,
                .failed => |reason| return self.fail(fiber, reason),
            };
            return self.publishDirectory(fiber, dir);
        }
        const class = fsport.classifyPath(self.path.?) catch return self.fail(fiber, .invalid_path);
        if (class == .root and self.operation.requiresEntry() and self.operation != .rename)
            return self.fail(fiber, .invalid_path);
        if (self.second_path) |second| {
            const second_class = fsport.classifyPath(second) catch return self.fail(fiber, .invalid_path);
            if (second_class == .root) return self.fail(fiber, .invalid_path);
            if (self.operation == .rename and class == .root) return self.fail(fiber, .invalid_path);
        }
        if (self.payload) |*payload| {
            if (payload.slice().len > self.limits.max_transfer_bytes) return self.fail(fiber, .limit);
        }
        // A queued operation does not hold its root yet, so its wait never
        // delays the closing of a directory. After the wake, the driver runs
        // this function again and repeats the checks above, which have no
        // side effects.
        switch (self.admission.poll(self.access)) {
            .admitted => {},
            .queued => |source| {
                try fiber.park(.{ .external = source });
                return .yielded;
            },
        }
        const root = try self.acquireRoot(fiber, self.inputs.root);
        self.root = root;
        if (self.inputs.second_root) |second_root_value| {
            const second_root = try self.acquireRoot(fiber, second_root_value);
            self.second_root = second_root;
        }
        if (class == .root) {
            self.resolved = .{ .directory = .{ .dir = root.dir(), .owned = false } };
            self.state = .act;
            return .yielded;
        }
        // The resolver is built in a local first. If the `try` wrote straight
        // into the union, the state could be tagged before the payload
        // exists, and retirement would then retire a resolver that was never
        // constructed.
        var resolver = fsport.Resolver.init(
            self.allocator,
            self.io,
            root.dir(),
            self.path.?,
            self.limits,
            self.operation.resolveMode(),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathTooLong => return self.fail(fiber, .limit),
        };
        if (self.operation == .mkdirs) resolver.createParents();
        self.state = .{ .resolve = resolver };
        return .yielded;
    }

    fn resolve(
        self: *Driver,
        fiber: *Fiber,
        resolver: *fsport.Resolver,
        which: Which,
    ) MachineError!driver_completion.Progress {
        switch (try resolver.step()) {
            .pending => return .yielded,
            .failed => |reason| return self.fail(fiber, reason),
            .complete => |completed| {
                // Every allocation happens before the finished resolver is
                // retired, so an allocation failure leaves the state owning
                // exactly what retirement expects to release.
                var resolved = completed;
                switch (which) {
                    .primary => {
                        if (self.second_path) |second| {
                            const next = fsport.Resolver.init(
                                self.allocator,
                                self.io,
                                self.second_root.?.dir(),
                                second,
                                self.limits,
                                .no_follow_final,
                            ) catch |err| {
                                resolved.deinit(self.allocator, self.io);
                                return switch (err) {
                                    error.OutOfMemory => error.OutOfMemory,
                                    error.PathTooLong => self.fail(fiber, .limit),
                                };
                            };
                            resolver.retire(fiber.releases);
                            self.resolved = resolved;
                            self.state = .{ .resolve_second = next };
                            return .yielded;
                        }
                        resolver.retire(fiber.releases);
                        self.resolved = resolved;
                    },
                    .second => {
                        resolver.retire(fiber.releases);
                        self.second = resolved;
                    },
                }
                self.state = .act;
                return .yielded;
            },
        }
    }

    fn acquireRoot(self: *Driver, fiber: *Fiber, item: Value) MachineError!RootSelection {
        return fsport.selectRoot(self.access, item) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownRoot => return self.fail(fiber, .unknown_root),
            error.Closed => return self.failMessage(fiber, .io, .io, "directory resource is closed"),
            error.Io => return self.fail(fiber, .changed),
        };
    }

    fn publishDirectory(self: *Driver, fiber: *Fiber, dir: std.Io.Dir) MachineError!driver_completion.Progress {
        const scope = fiber.scheduling().scope;
        const adoption = if (self.operation == .open_list)
            directory.adoptEnumeration(self.access, scope, dir, self.inputs.root)
        else
            directory.adoptChild(self.access, scope, dir, self.inputs.root);
        const result = adoption catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ScopeClosing => return fiber.fail(.cancelled, "directory scope is closing"),
        };
        self.state = .complete;
        return .{ .output = result };
    }

    fn acquireDirectory(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const dir = switch (self.resolved.?) {
            .directory => |d| d.dir.openDir(self.io, ".", .{ .iterate = true }),
            .entry => |entry| entry.parent.dir.openDir(self.io, entry.name, .{ .iterate = true, .follow_symlinks = false }),
        } catch |err| return self.fail(fiber, fsport.reasonForError(err));
        return self.publishDirectory(fiber, dir);
    }

    fn act(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        return switch (self.operation) {
            .open_writer => self.beginStage(fiber, .create),
            .stage_dir => self.stageDirectory(fiber),
            .mkdirs => self.makeDirectories(fiber),
            .remove_tree => self.beginRemoveTree(fiber),
            .lock => self.beginLock(fiber),
            .open_dir => unreachable,
            .child_dir, .open_list => self.acquireDirectory(fiber),
            .read_bytes, .read_text => self.beginRead(fiber),
            .open_reader => self.openReaderEndpoint(fiber),
            .stat => self.inspect(fiber, true),
            .lstat => self.inspect(fiber, false),
            .exists => self.testExistence(fiber),
            .list => self.beginList(fiber),
            .mkdir => self.makeDirectory(fiber),
            .remove_file => self.removeEntry(fiber, .file),
            .remove_dir => self.removeEntry(fiber, .directory),
            .rename => self.renameEntry(fiber),
            .create_bytes, .create_text => self.beginStage(fiber, .create),
            .replace_bytes, .replace_text => self.beginStage(fiber, .replace),
            .publish_bytes, .publish_text => self.beginStage(fiber, .publish),
            .copy => self.beginCopy(fiber),
        };
    }

    fn stageDirectory(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const entry = try self.requireEntry(fiber, self.resolved.?);
        const scope = fiber.scheduling().scope;
        const stage = @import("../directory_stage.zig").Stage.create(self.access, entry.parent.dir, entry.name) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.fail(fiber, fsport.reasonForError(err));
        };
        const result = directory.adoptStage(self.access, scope, stage, self.inputs.root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ScopeClosing => return fiber.fail(.cancelled, "directory scope is closing"),
        };
        self.state = .complete;
        return .{ .output = result };
    }

    fn beginLock(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const entry = try self.requireEntry(fiber, self.resolved.?);
        const file = switch (fsport.openLockFile(self.io, entry.parent.dir, entry.name)) {
            .file => |file| file,
            .failed => |reason| return self.fail(fiber, reason),
        };
        // The wait for a contended lock lasts as long as the other holder
        // keeps the lock, and that holder may need an admission permit before
        // it releases the lock. Therefore this driver releases its permit
        // before it waits.
        self.admission.release();
        self.state = .{ .waiting_lock = file };
        return .yielded;
    }

    fn waitForLock(self: *Driver, fiber: *Fiber, file: std.Io.File) MachineError!driver_completion.Progress {
        if (!(file.tryLock(self.io, .exclusive) catch |err| return self.fail(fiber, fsport.reasonForError(err)))) {
            try fiber.park(.{ .sleep = 10 });
            return .yielded;
        }
        const scope = fiber.scheduling().scope;
        // `adoptLock` takes ownership of the descriptor even when it fails.
        // The state is set to complete first, so that retirement does not
        // close the descriptor a second time.
        self.state = .complete;
        const result = fsport.adoptLock(self.access, scope, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ScopeClosing => return fiber.fail(.cancelled, "lock scope is closing"),
        };
        return .{ .output = result };
    }

    // -- reads --------------------------------------------------------------

    /// Opens the file for `open-reader`. The file is opened as `read-bytes`
    /// opens it, but the calling task scope adopts it as a resource, and the
    /// result is that resource's endpoint. There is no size limit, because the
    /// stream is read one chunk at a time.
    fn openReaderEndpoint(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const entry = switch (self.resolved.?) {
            .directory => return self.fail(fiber, .is_directory),
            .entry => |entry| entry,
        };
        const file = switch (fsport.openRegularForRead(self.io, entry.parent.dir, entry.name)) {
            .failed => |reason| return self.fail(fiber, reason),
            .file => |file| file,
        };
        switch (fsport.regularFileInfo(self.io, file, std.math.maxInt(u64))) {
            .failed => |reason| {
                file.close(self.io);
                return self.fail(fiber, reason);
            },
            .regular => {},
        }
        const scope = fiber.scheduling().scope;
        // `adoptReader` takes ownership of the descriptor whether it succeeds
        // or fails, so the state is set to complete first.
        self.state = .complete;
        const result = directory.adoptReader(self.access, scope, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ScopeClosing => return fiber.fail(.cancelled, "reader scope is closing"),
        };
        return .{ .output = result };
    }

    fn beginRead(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const entry = switch (self.resolved.?) {
            .directory => return self.fail(fiber, .is_directory),
            .entry => |entry| entry,
        };
        const file = switch (fsport.openRegularForRead(self.io, entry.parent.dir, entry.name)) {
            .failed => |reason| return self.fail(fiber, reason),
            .file => |file| file,
        };
        const size = switch (fsport.regularFileInfo(self.io, file, self.limits.max_transfer_bytes)) {
            .failed => |reason| {
                file.close(self.io);
                return self.fail(fiber, reason);
            },
            .regular => |info| info.size,
        };
        const buffer = self.allocator.alloc(u8, @intCast(size)) catch |err| {
            file.close(self.io);
            return err;
        };
        self.state = .{ .read = .{ .file = file, .buffer = buffer } };
        return .yielded;
    }

    fn readStep(self: *Driver, fiber: *Fiber, read: *Read) MachineError!driver_completion.Progress {
        switch (fsport.readQuantum(self.io, read.file, read.buffer, &read.offset)) {
            .pending => return .yielded,
            .failed => |reason| return self.fail(fiber, reason),
            .complete => {},
        }
        read.file.close(self.io);
        const buffer = read.buffer;
        self.state = if (self.operation == .read_bytes)
            .{ .bytes_value = .{ .buffer = buffer, .materializer = .init(self.allocator, buffer) } }
        else
            .{ .text_value = .{ .buffer = buffer, .materializer = .init(self.allocator, buffer) } };
        return .yielded;
    }

    fn materializeBytes(
        self: *Driver,
        fiber: *Fiber,
        building: *@FieldType(State, "bytes_value"),
    ) MachineError!driver_completion.Progress {
        return switch (try building.materializer.advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |result| complete: {
                building.materializer.deinit();
                self.allocator.free(building.buffer);
                self.state = .complete;
                break :complete .{ .output = result };
            },
        };
    }

    fn materializeText(
        self: *Driver,
        fiber: *Fiber,
        building: *@FieldType(State, "text_value"),
    ) MachineError!driver_completion.Progress {
        return switch (building.materializer.advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return self.failMessage(fiber, .io, .invalid_utf8, "file is not valid UTF-8"),
        }) {
            .pending => .stepped,
            .complete => |result| complete: {
                building.materializer.deinit();
                self.allocator.free(building.buffer);
                self.state = .complete;
                break :complete .{ .output = result };
            },
        };
    }

    // -- metadata -----------------------------------------------------------

    fn inspect(self: *Driver, fiber: *Fiber, followed: bool) MachineError!driver_completion.Progress {
        const info: std.Io.File.Stat = switch (self.resolved.?) {
            .directory => |handle| handle.dir.stat(self.io) catch |err| return self.fail(fiber, fsport.reasonForError(err)),
            .entry => |entry| entry.parent.dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch |err|
                return self.fail(fiber, fsport.reasonForError(err)),
        };
        const kind = fsport.EntryKind.fromHost(info.kind);
        if (followed and kind == .symlink) return self.fail(fiber, .changed);
        const result = if (kind == .file)
            try dict.fromUniquePairs(self.allocator, fiber.releases, &.{
                .{ .{ .symbol = .{ .name = self.symbols.kind } }, .{ .symbol = .{ .name = self.symbols.file } } },
                .{ .{ .symbol = .{ .name = self.symbols.size } }, .{ .int = std.math.cast(i64, info.size) orelse std.math.maxInt(i64) } },
            })
        else
            try dict.fromUniquePairs(self.allocator, fiber.releases, &.{
                .{ .{ .symbol = .{ .name = self.symbols.kind } }, .{ .symbol = .{ .name = self.symbols.entryKind(kind) } } },
            });
        self.state = .complete;
        return .{ .output = result };
    }

    fn testExistence(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const present: i64 = switch (self.resolved.?) {
            .directory => 1,
            .entry => |entry| present: {
                _ = entry.parent.dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => break :present 0,
                    else => return self.fail(fiber, fsport.reasonForError(err)),
                };
                break :present 1;
            },
        };
        self.state = .complete;
        return .{ .output = .{ .int = present } };
    }

    // -- listing ------------------------------------------------------------

    fn beginList(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const dir = switch (self.resolved.?) {
            .directory => |handle| handle.dir.openDir(self.io, ".", .{ .iterate = true }) catch |err|
                return self.fail(fiber, fsport.reasonForError(err)),
            .entry => |entry| entry.parent.dir.openDir(self.io, entry.name, .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch |err| switch (err) {
                error.SymLinkLoop => return self.fail(fiber, .changed),
                else => return self.fail(fiber, fsport.reasonForError(err)),
            },
        };
        self.state = .{ .list_collect = .{
            .dir = dir,
            .iterator = dir.iterate(),
            .entries = .init(self.allocator),
        } };
        return .yielded;
    }

    fn collectEntries(self: *Driver, fiber: *Fiber, collect: *Collect) MachineError!driver_completion.Progress {
        var observed: usize = 0;
        var observed_bytes: usize = 0;
        while (observed < fsport.listing_batch_entries and observed_bytes < fsport.listing_batch_bytes) {
            const entry = collect.iterator.next(self.io) catch |err|
                return self.fail(fiber, fsport.reasonForError(err));
            const item = entry orelse {
                const orderer = try Orderer.init(self.allocator, &collect.entries);
                collect.dir.close(self.io);
                const entries = collect.entries;
                self.state = .{ .list_order = .{ .entries = entries, .orderer = orderer } };
                return .yielded;
            };
            if (std.mem.eql(u8, item.name, ".") or std.mem.eql(u8, item.name, "..")) continue;
            if (!std.unicode.utf8ValidateSlice(item.name)) return self.fail(fiber, .invalid_utf8);
            if (collect.entries.count == self.limits.max_directory_entries) return self.fail(fiber, .limit);
            collect.name_bytes = std.math.add(usize, collect.name_bytes, item.name.len) catch
                return self.fail(fiber, .limit);
            if (collect.name_bytes > self.limits.max_directory_name_bytes) return self.fail(fiber, .limit);
            const kind = if (item.kind == .unknown) classify: {
                const info = collect.dir.statFile(self.io, item.name, .{ .follow_symlinks = false }) catch |err|
                    return self.fail(fiber, fsport.reasonForError(err));
                break :classify fsport.EntryKind.fromHost(info.kind);
            } else fsport.EntryKind.fromHost(item.kind);
            const name = try self.allocator.dupe(u8, item.name);
            collect.entries.append(.{ .name = name, .kind = kind }) catch |err| {
                self.allocator.free(name);
                return err;
            };
            observed += 1;
            observed_bytes += item.name.len;
        }
        return .yielded;
    }

    /// Sorts the listed entries, charging the fiber's work budget. The sorted
    /// pointers are available only after the sort cursor has completed.
    fn orderEntries(self: *Driver, fiber: *Fiber, ordering: *Ordering) MachineError!driver_completion.Progress {
        if (ordering.orderer.advance(fiber.workBudget()) == .pending) return .stepped;
        const values = try self.allocator.alloc(Value, ordering.entries.count);
        const entries = ordering.entries;
        const sorted = ordering.orderer.take();
        self.state = .{ .list_build = .{ .entries = entries, .sorted = sorted, .values = values } };
        return .stepped;
    }

    fn buildEntries(self: *Driver, fiber: *Fiber, build: *Build) MachineError!driver_completion.Progress {
        const work = fiber.workBudget();
        while (!work.exhausted()) {
            if (build.built == build.sorted.len) {
                const entries = build.entries;
                const sorted = build.sorted;
                const values = build.values;
                self.state = .{ .list_result = .{
                    .entries = entries,
                    .sorted = sorted,
                    .values = values,
                    .built = build.built,
                    .materializer = .init(self.allocator, values),
                } };
                return .stepped;
            }
            const entry = build.sorted[build.built];
            if (build.name == null) {
                _ = work.spend();
                build.name = .init(self.allocator, entry.name);
            }
            const name_value = switch (build.name.?.advance(fiber.workBudget()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidUtf8 => return self.fail(fiber, .invalid_utf8),
            }) {
                .pending => return .stepped,
                .complete => |name_value| name_value,
            };
            build.name.?.deinit();
            build.name = null;
            defer fiber.releases.releaseValue(name_value);
            build.values[build.built] = try dict.fromUniquePairs(self.allocator, fiber.releases, &.{
                .{ .{ .symbol = .{ .name = self.symbols.name } }, name_value },
                .{ .{ .symbol = .{ .name = self.symbols.kind } }, .{ .symbol = .{ .name = self.symbols.entryKind(entry.kind) } } },
            });
            build.built += 1;
        }
        return .yielded;
    }

    fn materializeEntries(self: *Driver, fiber: *Fiber, result: *Result) MachineError!driver_completion.Progress {
        return switch (try result.materializer.advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |listing| complete: {
                result.materializer.deinit();
                const entries = result.entries;
                const sorted = result.sorted;
                const values = result.values;
                self.state = .{ .list_release = .{
                    .entries = entries,
                    .sorted = sorted,
                    .values = values,
                    .built = result.built,
                    .result = listing,
                } };
                break :complete .stepped;
            },
        };
    }

    /// Releases the values used to build the listing, one per step, before
    /// the result is published. The listing holds its own references to its
    /// element dictionaries, so these values are no longer needed.
    fn releaseEntries(self: *Driver, fiber: *Fiber, release: *Release) MachineError!driver_completion.Progress {
        const work = fiber.workBudget();
        while (release.index != release.built and work.spend()) {
            fiber.releases.releaseValue(release.values[release.index]);
            release.index += 1;
        }
        if (release.index != release.built) return .yielded;
        self.allocator.free(release.values);
        self.allocator.free(release.sorted);
        const result = release.result;
        const entries = release.entries;
        // The same bounded cleanup states free the entry names, whether the
        // listing completed or was abandoned. Nothing else remains to build.
        self.state = .{ .cleanup_entries = .{ .entries = entries, .iterator = entries.iterator() } };
        return .{ .output = result };
    }

    // -- single-entry mutation ----------------------------------------------

    fn requireEntry(self: *Driver, fiber: *Fiber, resolved: fsport.Resolved) MachineError!@FieldType(fsport.Resolved, "entry") {
        return switch (resolved) {
            .directory => self.fail(fiber, .invalid_path),
            .entry => |entry| entry,
        };
    }

    fn makeDirectory(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const entry = try self.requireEntry(fiber, self.resolved.?);
        entry.parent.dir.createDir(self.io, entry.name, .default_dir) catch |err|
            return self.fail(fiber, fsport.reasonForError(err));
        self.state = .complete;
        return .completed;
    }

    fn makeDirectories(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        switch (self.resolved.?) {
            .directory => {},
            .entry => |entry| entry.parent.dir.createDir(self.io, entry.name, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    const dir = entry.parent.dir.openDir(self.io, entry.name, .{ .follow_symlinks = false }) catch |open_err| return self.fail(fiber, fsport.reasonForError(open_err));
                    dir.close(self.io);
                },
                else => return self.fail(fiber, fsport.reasonForError(err)),
            },
        }
        self.state = .complete;
        return .completed;
    }

    fn beginRemoveTree(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const entry = try self.requireEntry(fiber, self.resolved.?);
        const dir = entry.parent.dir.openDir(self.io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| return self.fail(fiber, fsport.reasonForError(err));
        self.state = .{ .removing_tree = .init(self.io, dir) };
        return .yielded;
    }

    fn removeTreeStep(self: *Driver, fiber: *Fiber, tree: *fsport.TreeRemoval) MachineError!driver_completion.Progress {
        switch (tree.step()) {
            .pending => return .yielded,
            .failed => |reason| return self.fail(fiber, reason),
            .complete => {
                const entry = try self.requireEntry(fiber, self.resolved.?);
                entry.parent.dir.deleteDir(self.io, entry.name) catch |err| switch (err) {
                    error.DirNotEmpty => {
                        tree.restart();
                        return .yielded;
                    },
                    else => return self.fail(fiber, fsport.reasonForError(err)),
                };
                tree.deinit();
                self.state = .complete;
                return .completed;
            },
        }
    }

    const RemoveKind = enum { file, directory };

    fn removeEntry(self: *Driver, fiber: *Fiber, kind: RemoveKind) MachineError!driver_completion.Progress {
        const entry = try self.requireEntry(fiber, self.resolved.?);
        const info = entry.parent.dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch |err|
            return self.fail(fiber, fsport.reasonForError(err));
        switch (kind) {
            .file => {
                if (info.kind == .directory) return self.fail(fiber, .is_directory);
                entry.parent.dir.deleteFile(self.io, entry.name) catch |err|
                    return self.fail(fiber, fsport.reasonForError(err));
            },
            .directory => {
                if (info.kind != .directory) return self.fail(fiber, .not_directory);
                entry.parent.dir.deleteDir(self.io, entry.name) catch |err|
                    return self.fail(fiber, fsport.reasonForError(err));
            },
        }
        self.state = .complete;
        return .completed;
    }

    fn renameEntry(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const source = try self.requireEntry(fiber, self.resolved.?);
        const destination = try self.requireEntry(fiber, self.second.?);
        fsport.renameNoReplace(self.io, source.parent.dir, source.name, destination.parent.dir, destination.name) catch |err|
            return self.fail(fiber, fsport.reasonForError(err));
        self.state = .complete;
        return .completed;
    }

    // -- staged publication -------------------------------------------------

    const StageMode = enum { create, replace, publish };

    fn beginStage(self: *Driver, fiber: *Fiber, mode: StageMode) MachineError!driver_completion.Progress {
        const entry = try self.requireEntry(fiber, self.resolved.?);
        const existing = entry.parent.dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return self.fail(fiber, fsport.reasonForError(err)),
        };
        // A replaced file keeps its permissions through the exchange, and a
        // created file receives the host default.
        const permissions: std.Io.File.Permissions = switch (mode) {
            .create => if (existing != null) return self.fail(fiber, .already_exists) else .default_file,
            .replace, .publish => permissions: {
                const info = existing orelse {
                    if (mode == .replace) return self.fail(fiber, .not_found);
                    break :permissions .default_file;
                };
                if (info.kind != .file) return self.fail(fiber, .not_regular);
                break :permissions info.permissions;
            },
        };
        const staged = switch (fsport.StagedFile.create(self.io, entry.parent.dir, permissions)) {
            .failed => |reason| return self.fail(fiber, reason),
            .staged => |staged| staged,
        };
        if (self.operation == .open_writer) {
            const root = self.root.?;
            self.root = null;
            const target = self.resolved.?;
            self.resolved = null;
            const stream = try @import("../filesystem_stream.zig").Stream.create(self.access, root, target, staged);
            const scope = fiber.scheduling().scope;
            const result = directory.adoptStream(self.access, scope, stream, self.inputs.root) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ScopeClosing => return fiber.fail(.cancelled, "directory scope is closing"),
            };
            self.state = .complete;
            return .{ .output = result };
        }
        self.state = .{ .write = .{ .staged = staged } };
        return .yielded;
    }

    fn writeStep(self: *Driver, fiber: *Fiber, write: *Write) MachineError!driver_completion.Progress {
        switch (fsport.writeQuantum(self.io, write.staged.file.?, self.payload.?.slice(), &write.offset)) {
            .pending => return .yielded,
            .failed => |reason| return self.fail(fiber, reason),
            .complete => {},
        }
        const staged = write.staged;
        self.state = .{ .commit = staged };
        return .yielded;
    }

    /// Commits the staged file. Publication is a separate step, so that the
    /// driver checks for cancellation after the last write and before the
    /// single commit system call.
    fn commitStep(self: *Driver, fiber: *Fiber, staged: *fsport.StagedFile) MachineError!driver_completion.Progress {
        // A copy publishes into its destination entry, and every other staged
        // word publishes into its primary entry.
        const entry = if (self.operation == .copy) self.second.?.entry else self.resolved.?.entry;
        const failed: ?fsport.Reason = switch (self.operation) {
            .replace_bytes, .replace_text => staged.commitExchange(entry.name),
            .publish_bytes, .publish_text => staged.commitReplace(entry.name),
            else => staged.commitNoReplace(entry.name),
        };
        if (failed) |reason| return self.fail(fiber, reason);
        // After an exchange, the displaced original file has the staging
        // name. The mutation has committed in either case, so a failure to
        // dispose of the original is not reported as a failure of the
        // operation.
        if (staged.displaced) staged.dispose();
        self.state = .complete;
        return .completed;
    }

    // -- copy ---------------------------------------------------------------

    fn beginCopy(self: *Driver, fiber: *Fiber) MachineError!driver_completion.Progress {
        const source = switch (self.resolved.?) {
            .directory => return self.fail(fiber, .not_regular),
            .entry => |entry| entry,
        };
        const destination = try self.requireEntry(fiber, self.second.?);
        const existing = destination.parent.dir.statFile(self.io, destination.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return self.fail(fiber, fsport.reasonForError(err)),
        };
        if (existing != null) return self.fail(fiber, .already_exists);
        const file = switch (fsport.openRegularForRead(self.io, source.parent.dir, source.name)) {
            .failed => |reason| return self.fail(fiber, reason),
            .file => |file| file,
        };
        const source_info = switch (fsport.regularFileInfo(self.io, file, self.limits.max_transfer_bytes)) {
            .failed => |reason| {
                file.close(self.io);
                return self.fail(fiber, reason);
            },
            .regular => |info| info,
        };
        const buffer = self.allocator.alloc(u8, fsport.transfer_quantum) catch |err| {
            file.close(self.io);
            return err;
        };
        // The copy receives the source file's permissions, as `cp` does.
        const staged = switch (fsport.StagedFile.create(self.io, destination.parent.dir, source_info.permissions)) {
            .failed => |reason| {
                file.close(self.io);
                self.allocator.free(buffer);
                return self.fail(fiber, reason);
            },
            .staged => |staged| staged,
        };
        self.state = .{ .copy = .{
            .file = file,
            .size = @intCast(source_info.size),
            .staged = staged,
            .buffer = buffer,
        } };
        return .yielded;
    }

    fn copyStep(self: *Driver, fiber: *Fiber, copying: *Copy) MachineError!driver_completion.Progress {
        if (copying.offset == copying.size) {
            var probe: [1]u8 = undefined;
            const extra = copying.file.readPositionalAll(self.io, &probe, copying.size) catch |err|
                return self.fail(fiber, fsport.reasonForError(err));
            if (extra != 0) return self.fail(fiber, .changed);
            copying.file.close(self.io);
            self.allocator.free(copying.buffer);
            const staged = copying.staged;
            self.state = .{ .commit = staged };
            return .yielded;
        }
        // Each step copies at most one transfer chunk, and it charges one unit
        // of work per byte.
        const end = copying.offset + fiber.workBudget().take(@min(fsport.transfer_quantum, copying.size - copying.offset));
        if (end == copying.offset) return .yielded;
        const chunk = copying.buffer[0 .. end - copying.offset];
        const amount = copying.file.readPositionalAll(self.io, chunk, copying.offset) catch |err|
            return self.fail(fiber, fsport.reasonForError(err));
        if (amount != chunk.len) return self.fail(fiber, .changed);
        copying.staged.file.?.writePositionalAll(self.io, chunk, copying.offset) catch |err|
            return self.fail(fiber, fsport.reasonForError(err));
        copying.offset = end;
        return .yielded;
    }

    // -- retirement ---------------------------------------------------------

    /// Performs one bounded step of the driver's final cleanup per call. The
    /// cleanup closes handles, unlinks a staging entry that was not published,
    /// frees the listing storage one entry per step, and releases the
    /// admission permit last.
    pub fn advanceRetirement(
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
        self: *Driver,
    ) bool {
        if (!self.completion.retire(self, releases, allocator)) return false;
        allocator.destroy(self);
        return true;
    }

    pub fn advanceCleanup(self: *Driver, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) bool {
        switch (self.state) {
            .encode_path, .encode_second_path => |*cursor| cursor.deinit(),
            .encode_text => |*encoder| encoder.deinit(),
            .encode_bytes => |*encoder| encoder.deinit(),
            .authorize, .act, .complete => {},
            .waiting_lock => |file| file.close(self.io),
            .removing_tree => |*tree| tree.deinit(),
            .resolve, .resolve_second => |*resolver| resolver.retire(releases),
            .read => |*read| {
                read.file.close(self.io);
                allocator.free(read.buffer);
            },
            .bytes_value => |*building| {
                building.materializer.retire(releases);
                allocator.free(building.buffer);
            },
            .text_value => |*building| {
                building.materializer.retire(releases);
                allocator.free(building.buffer);
            },
            .list_collect => |*collect| {
                collect.dir.close(self.io);
                const entries = collect.entries;
                self.state = .{ .cleanup_entries = .{ .entries = entries, .iterator = entries.iterator() } };
                return false;
            },
            .list_order => |*ordering| {
                ordering.orderer.deinit();
                const entries = ordering.entries;
                self.state = .{ .cleanup_entries = .{ .entries = entries, .iterator = entries.iterator() } };
                return false;
            },
            .list_build => |*build| {
                if (build.name) |*name| name.retire(releases);
                allocator.free(build.sorted);
                const entries = build.entries;
                const values = build.values;
                const built = build.built;
                self.state = .{ .cleanup_values = .{ .values = values, .built = built, .index = 0 } };
                self.pending_entries = entries;
                return false;
            },
            .list_result => |*result| {
                result.materializer.retire(releases);
                allocator.free(result.sorted);
                const entries = result.entries;
                self.state = .{ .cleanup_values = .{ .values = result.values, .built = result.built, .index = 0 } };
                self.pending_entries = entries;
                return false;
            },
            .list_release => |*release| {
                releases.releaseValue(release.result);
                allocator.free(release.sorted);
                const entries = release.entries;
                self.state = .{ .cleanup_values = .{ .values = release.values, .built = release.built, .index = release.index } };
                self.pending_entries = entries;
                return false;
            },
            .write => |*write| write.staged.dispose(),
            .commit => |*staged| staged.dispose(),
            .copy => |*copying| {
                copying.file.close(self.io);
                allocator.free(copying.buffer);
                copying.staged.dispose();
            },
            .cleanup_values => |*cleanup| {
                if (cleanup.index != cleanup.built) {
                    releases.releaseValue(cleanup.values[cleanup.index]);
                    cleanup.index += 1;
                    return false;
                }
                allocator.free(cleanup.values);
                const entries = self.pending_entries.?;
                self.pending_entries = null;
                self.state = .{ .cleanup_entries = .{ .entries = entries, .iterator = entries.iterator() } };
                return false;
            },
            .cleanup_entries => |*cleanup| {
                if (cleanup.iterator.next()) |entry| {
                    allocator.free(entry.name);
                    return false;
                }
                cleanup.entries.retire(releases);
                self.state = .cleanup_done;
                return false;
            },
            .cleanup_done => {},
        }
        if (self.resolved) |*resolved| resolved.deinit(allocator, self.io);
        if (self.second) |*resolved| resolved.deinit(allocator, self.io);
        if (self.root) |root| root.deinit();
        if (self.second_root) |root| root.deinit();
        if (self.payload) |*payload| payload.retire(releases, allocator);
        if (self.path) |path| allocator.free(path);
        if (self.second_path) |path| allocator.free(path);
        self.inputs.deinit(releases);
        self.admission.release();
        return true;
    }
};
