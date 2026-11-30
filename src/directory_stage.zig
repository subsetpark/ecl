//! A private staging directory that is later published under its destination
//! name, with a rollback that does not allocate. Every directory operation is
//! relative to the parent directory handle that the stage holds.
const std = @import("std");
const heap = @import("heap.zig");
const external = @import("external.zig");
const fs = @import("filesystem_port.zig");
const Identity = @import("resource_issuer.zig").Identity;

const State = struct {
    issuer: *Identity,
    access: *external.FilesystemAccess,
    io: std.Io,
    parent: std.Io.Dir,
    destination: []u8,
    name: [24]u8,
    phase: union(enum) { private: fs.TreeRemoval, published: std.Io.Dir },
    retirement: heap.ReleaseDomain.Retirement = .{},

    fn destroy(self: *State) void {
        const issuer = self.issuer;
        self.parent.close(self.io);
        issuer.allocator().free(self.destination);
        issuer.allocator().destroy(self);
        issuer.release();
    }

    pub fn advanceRetirement(_: *heap.ReleaseDomain, _: std.mem.Allocator, self: *State) bool {
        return fromState(self).cleanupStep();
    }
};

fn fromState(state: *State) *Stage {
    return @ptrCast(state);
}

pub const Stage = opaque {
    fn state(self: *Stage) *State {
        return @ptrCast(@alignCast(self));
    }

    /// Creates a private staging directory next to `destination` in `parent`.
    /// On failure, nothing is created at the destination. On success, the stage
    /// owns its parent and staging directory handles and a copy of the
    /// destination name.
    pub fn create(access: *external.FilesystemAccess, parent: std.Io.Dir, destination: []const u8) !*Stage {
        if ((fs.classifyPath(destination) catch return error.InvalidPath) != .entry or
            std.mem.indexOfScalar(u8, destination, '/') != null or destination.len > std.Io.Dir.max_name_bytes)
            return error.InvalidPath;
        const issuer = fs.resourceIssuer(access);
        const allocator = issuer.allocator();
        const io = fs.hostIo(access);
        const owned = try allocator.create(State);
        errdefer allocator.destroy(owned);
        const target = try allocator.dupe(u8, destination);
        errdefer allocator.free(target);
        const parent_copy = try parent.openDir(io, ".", .{});
        errdefer parent_copy.close(io);
        var name: [24]u8 = undefined;
        var attempts: usize = 0;
        while (attempts < 4) : (attempts += 1) {
            _ = fs.stagingDirectoryName(io, &name);
            parent_copy.createDir(io, &name, .fromMode(0o700)) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            break;
        }
        if (attempts == 4) return error.PathAlreadyExists;
        errdefer parent_copy.deleteDir(io, &name) catch |err| std.log.err("directory staging rollback: {s}", .{@errorName(err)});
        const dir = try parent_copy.openDir(io, &name, .{ .iterate = true, .follow_symlinks = false });
        issuer.retain();
        owned.* = .{ .issuer = issuer, .access = access, .io = io, .parent = parent_copy, .destination = target, .name = name, .phase = .{ .private = .init(io, dir) } };
        return fromState(owned);
    }

    pub fn directory(self: *Stage) std.Io.Dir {
        return switch (self.state().phase) {
            .private => |*tree| tree.root,
            .published => |dir| dir,
        };
    }

    /// Publishes the staging directory under the destination name, and returns
    /// null on success or the failure reason. Before it calls this function, the
    /// owning resource must stop admitting operations and wait for its leases
    /// and dependent directories to finish. On failure, the stage still holds
    /// the unpublished directory.
    pub fn commit(self: *Stage) ?fs.Reason {
        const owned = self.state();
        const dir = switch (owned.phase) {
            .private => |*tree| tree.root,
            .published => return null,
        };
        fs.renameNoReplace(owned.io, owned.parent, &owned.name, owned.parent, owned.destination) catch |err| return fs.reasonForError(err);
        owned.phase = .{ .published = dir };
        return null;
    }

    /// Performs one bounded step of cleanup, and returns whether cleanup is
    /// complete. When it returns true, the stage has been destroyed. A step
    /// does not allocate, so cleanup can finish even when publication failed
    /// because memory was exhausted.
    pub fn cleanupStep(self: *Stage) bool {
        const owned = self.state();
        switch (owned.phase) {
            .published => |dir| dir.close(owned.io),
            .private => |*tree| {
                switch (tree.step()) {
                    .pending => return false,
                    .failed => |reason| std.log.err("directory staging cleanup: {s}", .{reason.message()}),
                    .complete => owned.parent.deleteDir(owned.io, &owned.name) catch |err| switch (err) {
                        error.DirNotEmpty => {
                            tree.restart();
                            return false;
                        },
                        error.FileNotFound => {},
                        else => std.log.err("directory staging cleanup: {s}", .{@errorName(err)}),
                    },
                }
                tree.deinit();
            },
        }
        owned.destroy();
        return true;
    }

    /// Hands a stage that no resource has adopted to the issuing Session's
    /// release domain, which then owns it.
    pub fn retire(self: *Stage) void {
        const owned = self.state();
        fs.retireHandle(owned.access, owned, &owned.retirement);
    }
};
