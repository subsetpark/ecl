//! Module search: finds the source files in the directories of the search
//! path. Each search-path entry is a directory, and the search scans it
//! recursively, but skips directories whose names start with a dot. The one
//! exception is a startup directory outside any project: the search reads
//! only the files directly inside it.
//!
//! The search parses every `.ecl` file without running it. The literal
//! top-level module declarations in a file are the modules that the file may
//! register. A file that is too large, cannot be read, or does not parse
//! declares nothing. Nothing in this file loads a module.
//!
//! A scan finds declarations with `reader.DeclarationScan`, the same inert
//! scanner that public source inspection uses. Each step of `ScanCursor`
//! inspects at most one directory entry and reads and parses at most one
//! file. A scan that exceeds a bound still completes with a catalog, which
//! records the reason in `Catalog.failure`. That catalog is published like
//! any other, so every later lookup in the Session reports the same failure
//! instead of scanning again.
const std = @import("std");
const heap = @import("heap.zig");
const reader = @import("reader.zig");
const intern = @import("intern.zig");
const poll = @import("poll.zig");

/// The bounds on one scan. A file larger than `max_file_bytes` declares
/// nothing. If the scan exceeds any of the other bounds, the lookup that
/// started the scan fails, and so does every later lookup, with the reason.
pub const max_file_bytes = 16 * 1024 * 1024;
pub const max_source_bytes = 64 * 1024 * 1024;
pub const max_files = 4096;
pub const max_exports = 65_536;
pub const max_entries = 1_000_000;

/// The index of a file in its catalog. A Session publishes its catalog only
/// once.
pub const FileId = enum(u32) { _ };

const File = struct {
    /// The search-path entry joined with the file's path relative to it.
    path: []u8,
    /// The index of the search-path entry that the file was found under.
    /// Zero is the project root.
    entry: u32,
    /// The module names that the file declares, sorted by id.
    exports: []intern.ModuleName,
    /// Whether a load of the file has completed. After a load completes,
    /// neither a lookup nor `ecl test` loads the file again.
    loaded: std.atomic.Value(bool) = .init(false),
    id: FileId = @fromBackingInt(0),

    fn deinit(self: *File, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.exports);
    }
};

/// One file that the search found: the modules it may register, and its
/// path.
pub const Source = opaque {
    fn file(self: *const Source) *File {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn path(self: *const Source) []const u8 {
        return self.file().path;
    }
    pub fn id(self: *const Source) FileId {
        return self.file().id;
    }
    pub fn declared(self: *const Source) []const intern.ModuleName {
        return self.file().exports;
    }
    pub fn loaded(self: *const Source) bool {
        return self.file().loaded.load(.acquire);
    }
    /// Whether the file declares `name`. The number of declarations is at
    /// most `max_exports`, so this binary search makes at most 17
    /// comparisons.
    pub fn exports(self: *const Source, name: intern.ModuleName) bool {
        const names = self.file().exports;
        var low: usize = 0;
        var high: usize = names.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (names[middle] == name) return true;
            if (@backingInt(names[middle]) < @backingInt(name)) low = middle + 1 else high = middle;
        }
        return false;
    }
};

/// The result of looking up a module name: no file, one file, or the first
/// two of several files that declare the name.
pub const Found = union(enum) {
    none,
    file: *const Source,
    duplicate: [2]*const Source,
};

/// The result of one scan. A catalog never changes after it is published.
pub const Catalog = struct {
    allocator: std.mem.Allocator,
    files: []File,
    /// The reason the scan stopped, if it exceeded a bound.
    failure: ?[]u8 = null,

    fn deinit(self: *Catalog) void {
        for (self.files) |*item| item.deinit(self.allocator);
        self.allocator.free(self.files);
        if (self.failure) |text| self.allocator.free(text);
        self.allocator.destroy(self);
    }

    pub fn source(self: *const Catalog, id: FileId) *const Source {
        return @ptrCast(&self.files[@backingInt(id)]);
    }

    /// Returns the files that declare `name`. The work is bounded because
    /// the number of files is at most `max_files` and each file's exports
    /// are capped by `max_exports`.
    pub fn find(self: *const Catalog, name: intern.ModuleName) Found {
        var first: ?*const Source = null;
        for (self.files) |*item| {
            const found: *const Source = @ptrCast(item);
            if (!found.exports(name)) continue;
            if (first) |prior| return .{ .duplicate = .{ prior, found } };
            first = found;
        }
        return if (first) |only| .{ .file = only } else .none;
    }

    /// Records that a file's load completed. `commit` is the authority to do
    /// so, and only a loading lease for the file can create it.
    pub fn markLoaded(self: *const Catalog, commit: @import("modules.zig").ArtifactCommit) void {
        self.files[@backingInt(commit.artifact())].loaded.store(true, .release);
    }

    /// Returns a cursor over the project root's own files that declare a
    /// module, in path order. Files found through `.ecl/packages` or
    /// `ECL_PATH` are not included. These are the files that `ecl test` loads.
    /// Tests are declared only in module bodies. A file that declares no
    /// module is a script, so `ecl test` never runs it.
    pub fn projectSources(self: *const Catalog) ProjectSourceCursor {
        return .{ .catalog = self };
    }
};

pub const ProjectSourceProgress = union(enum) { pending, item: *const Source, complete };
pub const ProjectSourceCursor = struct {
    catalog: *const Catalog,
    index: usize = 0,
    pub fn advance(self: *ProjectSourceCursor) ProjectSourceProgress {
        if (self.index == self.catalog.files.len) return .complete;
        const item = &self.catalog.files[self.index];
        self.index += 1;
        if (item.entry != 0 or item.exports.len == 0) return .pending;
        return .{ .item = @ptrCast(item) };
    }
};

/// A Session's search path and the one catalog scanned from it. Fibers hold
/// borrowed pointers to both for the life of the Session.
pub const Search = struct {
    host: *const heap.HostCleanup,
    io: std.Io,
    entries: [][]u8,
    /// Whether the first entry is a startup directory outside any project.
    /// If so, the search reads only the files directly inside it.
    flat: bool,
    catalog: std.atomic.Value(?*Catalog) = .init(null),

    /// Creates the search path. The project root is `root` if it is given,
    /// and otherwise the nearest ancestor of `start` that contains
    /// `ecl.pkg`. The search path starts with the project root and its
    /// `.ecl/packages` directory. If there is no project, it starts with
    /// `start` alone, searched without recursion. Each `ECL_PATH` entry
    /// follows.
    pub fn init(host: *const heap.HostCleanup, io: std.Io, start: []const u8, root: ?[]const u8, ecl_path: ?[]const u8) error{OutOfMemory}!*Search {
        const allocator = host.allocator();
        var entries: std.ArrayList([]u8) = .empty;
        errdefer {
            for (entries.items) |entry| allocator.free(entry);
            entries.deinit(allocator);
        }
        const project: ?[]u8 = if (root) |explicit| try allocator.dupe(u8, explicit) else try projectRoot(allocator, io, start);
        const first = project orelse try allocator.dupe(u8, start);
        entries.append(allocator, first) catch |err| {
            allocator.free(first);
            return err;
        };
        if (project) |found| {
            const packages = try std.fs.path.join(allocator, &.{ found, ".ecl", "packages" });
            entries.append(allocator, packages) catch |err| {
                allocator.free(packages);
                return err;
            };
        }
        if (ecl_path) |list| {
            var parts = std.mem.splitScalar(u8, list, std.fs.path.delimiter);
            while (parts.next()) |part| {
                if (part.len == 0) continue;
                // The entry is stored as its real path, so that a file that
                // the project root also contains has one spelling. An entry
                // that cannot be resolved is kept as given, and the scan finds
                // nothing in it.
                var real: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const resolved = if (std.Io.Dir.cwd().realPathFile(io, part, &real)) |length| real[0..length] else |_| part;
                const owned = try allocator.dupe(u8, resolved);
                entries.append(allocator, owned) catch |err| {
                    allocator.free(owned);
                    return err;
                };
            }
        }
        const result = try allocator.create(Search);
        result.* = .{ .host = host, .io = io, .flat = project == null, .entries = entries.toOwnedSlice(allocator) catch |err| {
            allocator.destroy(result);
            return err;
        } };
        return result;
    }

    /// Returns the nearest ancestor of `start` that contains `ecl.pkg`, or
    /// null if there is none.
    fn projectRoot(allocator: std.mem.Allocator, io: std.Io, start: []const u8) error{OutOfMemory}!?[]u8 {
        var directory = start;
        while (true) {
            const manifest = try std.fs.path.join(allocator, &.{ directory, "ecl.pkg" });
            defer allocator.free(manifest);
            if (std.Io.Dir.cwd().statFile(io, manifest, .{})) |stat| {
                if (stat.kind == .file) return try allocator.dupe(u8, directory);
            } else |_| {}
            const parent = std.fs.path.dirname(directory) orelse break;
            if (std.mem.eql(u8, parent, directory)) break;
            directory = parent;
        }
        return null;
    }

    pub fn deinit(self: *Search) void {
        const allocator = self.host.allocator();
        if (self.catalog.load(.acquire)) |catalog| catalog.deinit();
        for (self.entries) |entry| allocator.free(entry);
        allocator.free(self.entries);
        allocator.destroy(self);
    }

    /// Returns the published catalog, or null before the first scan
    /// completes.
    pub fn current(self: *const Search) ?*const Catalog {
        return self.catalog.load(.acquire);
    }

    /// Publishes a completed scan, unless another scan was published first,
    /// and returns the published catalog. Takes ownership of `built`, and
    /// frees it if another catalog was published first.
    pub fn publish(self: *Search, built: *Catalog) *const Catalog {
        if (self.catalog.cmpxchgStrong(null, built, .acq_rel, .acquire)) |winner| {
            built.deinit();
            return winner.?;
        }
        return built;
    }

    pub fn scan(self: *const Search) ScanCursor {
        return .{ .search = self };
    }
};

/// One scan of the search path. Each call to `advance` inspects at most one
/// directory entry, and reads and parses at most one file, whose size is
/// bounded.
pub const ScanCursor = struct {
    search: *const Search,
    entry: u32 = 0,
    walk: ?Walk = null,
    files: std.ArrayList(File) = .empty,
    source_bytes: usize = 0,
    export_count: usize = 0,
    visited: usize = 0,

    const Walk = struct {
        directory: std.Io.Dir,
        walker: std.Io.Dir.SelectiveWalker,
    };

    pub const owned_disposal: heap.OwnedDisposal = .deinit;

    pub fn deinit(self: *ScanCursor) void {
        const allocator = self.search.host.allocator();
        self.closeWalk();
        for (self.files.items) |*item| item.deinit(allocator);
        self.files.deinit(allocator);
        self.* = undefined;
    }

    fn io(self: *const ScanCursor) std.Io {
        return self.search.io;
    }

    fn closeWalk(self: *ScanCursor) void {
        if (self.walk) |*walk| {
            walk.walker.deinit();
            walk.directory.close(self.io());
        }
        self.walk = null;
    }

    /// Advances the scan by one step. Completes with a catalog, which the
    /// caller owns until it publishes the catalog.
    pub fn advance(self: *ScanCursor) error{OutOfMemory}!poll.Progress(*Catalog) {
        const allocator = self.search.host.allocator();
        const host_io = self.io();
        if (self.walk == null) {
            if (self.entry == self.search.entries.len) return .{ .complete = try self.finish(null) };
            const entry = self.search.entries[self.entry];
            const directory = std.Io.Dir.cwd().openDir(host_io, entry, .{ .iterate = true }) catch {
                // An entry that is absent or is not a directory contributes
                // no files.
                self.entry += 1;
                return .pending;
            };
            const walker = directory.walkSelectively(allocator) catch |err| {
                directory.close(host_io);
                return err;
            };
            self.walk = .{ .directory = directory, .walker = walker };
            return .pending;
        }
        const walk = &self.walk.?;
        const found = walk.walker.next(host_io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A directory that cannot be read contributes no files. The
            // walker has already left it.
            else => return .pending,
        } orelse {
            self.closeWalk();
            self.entry += 1;
            return .pending;
        };
        self.visited += 1;
        if (self.visited > max_entries)
            return .{ .complete = try self.failFmt("module search inspected more than 1000000 directory entries", .{}) };
        switch (found.kind) {
            .directory => {
                if (found.basename.len != 0 and found.basename[0] == '.') return .pending;
                if (self.entry == 0 and self.search.flat) return .pending;
                walk.walker.enter(host_io, found) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
                return .pending;
            },
            .file => {},
            else => return .pending,
        }
        const name = found.path;
        if (!std.mem.endsWith(u8, name, ".ecl")) return .pending;
        const text = walk.directory.readFileAlloc(host_io, name, allocator, .limited(max_file_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A file that is too large or cannot be read declares nothing.
            error.StreamTooLong => return self.add(name, &.{}),
            else => return self.add(name, &.{}),
        };
        defer allocator.free(text);
        self.source_bytes += text.len;
        if (self.source_bytes > max_source_bytes)
            return .{ .complete = try self.failFmt("module search sources exceed 64 MiB at `{s}`", .{name}) };
        var diag: reader.Diag = .{};
        var forms = switch (reader.read(self.search.host, name, text, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A file that does not parse declares nothing. Loading the file
            // reports the parse error.
            else => return self.add(name, &.{}),
        }) {
            .complete => |complete| complete,
            .incomplete => return self.add(name, &.{}),
        };
        defer forms.deinit();
        var names: std.ArrayList(intern.ModuleName) = .empty;
        defer names.deinit(allocator);
        var scanner: reader.DeclarationScan = .{};
        for (forms.values()) |form| if (scanner.feed(form)) |symbol| {
            const module = intern.moduleName(symbol) catch continue;
            for (names.items) |prior| {
                if (prior == module) break;
            } else try names.append(allocator, module);
        };
        return self.add(name, names.items);
    }

    fn add(self: *ScanCursor, relative: []const u8, names: []const intern.ModuleName) error{OutOfMemory}!poll.Progress(*Catalog) {
        const allocator = self.search.host.allocator();
        if (self.files.items.len == max_files)
            return .{ .complete = try self.failFmt("module search found more than 4096 files at `{s}`", .{relative}) };
        self.export_count += names.len;
        if (self.export_count > max_exports)
            return .{ .complete = try self.failFmt("module search found more than 65536 module declarations at `{s}`", .{relative}) };
        const path = try std.fs.path.join(allocator, &.{ self.search.entries[self.entry], relative });
        errdefer allocator.free(path);
        // Two search-path entries can contain the same file, for example
        // when an entry lies beneath the project root. The file is recorded
        // only once.
        for (self.files.items) |prior| if (std.mem.eql(u8, prior.path, path)) {
            allocator.free(path);
            self.export_count -= names.len;
            return .pending;
        };
        const exports = try allocator.dupe(intern.ModuleName, names);
        errdefer allocator.free(exports);
        std.mem.sort(intern.ModuleName, exports, {}, struct {
            fn less(_: void, a: intern.ModuleName, b: intern.ModuleName) bool {
                return @backingInt(a) < @backingInt(b);
            }
        }.less);
        try self.files.append(allocator, .{ .path = path, .entry = self.entry, .exports = exports });
        return .pending;
    }

    fn failFmt(self: *ScanCursor, comptime format: []const u8, args: anytype) error{OutOfMemory}!*Catalog {
        const text = try std.fmt.allocPrint(self.search.host.allocator(), format, args);
        return self.finish(text);
    }

    /// Returns a catalog of the files found, sorted by entry and then by
    /// path. This order determines which two files a duplicate declaration
    /// reports. Takes ownership of `failure`.
    fn finish(self: *ScanCursor, failure: ?[]u8) error{OutOfMemory}!*Catalog {
        const allocator = self.search.host.allocator();
        errdefer if (failure) |text| allocator.free(text);
        self.closeWalk();
        const result = try allocator.create(Catalog);
        errdefer allocator.destroy(result);
        const files = try self.files.toOwnedSlice(allocator);
        std.mem.sort(File, files, {}, struct {
            fn less(_: void, a: File, b: File) bool {
                if (a.entry != b.entry) return a.entry < b.entry;
                return std.mem.order(u8, a.path, b.path) == .lt;
            }
        }.less);
        for (files, 0..) |*item, index| item.id = @fromBackingInt(@intCast(index));
        result.* = .{ .allocator = allocator, .files = files, .failure = failure };
        return result;
    }
};

comptime {
    heap.requireSingleHostCapability(Search);
}
