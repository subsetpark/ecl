//! The manifest of the embedded standard library.
//!
//! Every standard-library module is compiled into the binary. Therefore the
//! automatic module loader checks this table before it reads the filesystem.
//! That order is required behavior for two reasons. First, a file such as
//! `csv.ecl` on `ECL_PATH` must not silently replace a standard-library
//! module. Second, `import` of a standard-library word must work when
//! `ECL_PATH` is unset and the working directory cannot be read.
//!
//! These module names are reserved. An attempt by a user program to register
//! a module under one of them fails with `'domain`
//! (`Fiber.refuseReservedModule`).
const std = @import("std");
const abi = @import("native-abi");
const env = @import("env.zig");
const json_module = @import("stdlib/json.zig");
const http_module = @import("stdlib/http.zig");
const gzip_module = @import("stdlib/gzip.zig");
const hash_module = @import("stdlib/hash.zig");
const tar_module = @import("stdlib/tar.zig");
const io_module = @import("stdlib/io.zig");
const dict_module = @import("stdlib/dict.zig");
const error_core = @import("stdlib/error.zig");
const rand_module = @import("stdlib/rand.zig");
const fs_module = @import("stdlib/fs.zig");
const clock_module = @import("stdlib/clock.zig");
const port_core = @import("stdlib/port.zig");
const task_module = @import("task_prims.zig");
const str_core = @import("stdlib/str.zig");
const stream_core = @import("stdlib/stream.zig");
const host_module = @import("stdlib/host.zig");
const source_module = @import("stdlib/source.zig");

/// The form in which one embedded module is stored. Each variant contains
/// everything that its publication path needs, so no loader has to complete a
/// partial entry.
pub const Entry = union(enum) {
    /// ECL source, which is read and evaluated in the same way as a module
    /// file.
    source: Source,
    /// A first-party native module linked into the interpreter binary. It is
    /// published through the same descriptor and capability contract as an
    /// external native module. The only difference is the library pin: the
    /// module is part of the binary, so there is no shared library to open or
    /// close.
    native: *const abi.Descriptor,
    /// Builtin primitives published under a module name. This form is used
    /// only for authority that the native-extension SDK deliberately does not
    /// provide, such as an allocator, sockets, or TLS. No external module may
    /// hold that authority, and no ECL program can express it.
    builtin: env.BuiltinModule,
};

/// Embedded ECL source, together with the provenance name that errors raised
/// inside it report. The name is enclosed in angle brackets because it is not
/// a path that can be read.
pub const Source = struct {
    name: []const u8,
    text: []const u8,
};

const Module = struct {
    name: []const u8,
    entry: Entry,
};

const modules = [_]Module{
    .{ .name = "port", .entry = .{ .source = .{
        .name = "<stdlib:port>",
        .text = @embedFile("stdlib/port.ecl"),
    } } },
    .{ .name = "port.core", .entry = .{ .builtin = .{ .words = &port_core.words, .doc = port_core.doc } } },
    .{ .name = "task", .entry = .{ .builtin = .{ .words = &task_module.words, .doc = task_module.doc } } },
    .{ .name = "dict", .entry = .{ .source = .{
        .name = "<stdlib:dict>",
        .text = @embedFile("stdlib/dict.ecl"),
    } } },
    .{ .name = "dict.core", .entry = .{ .builtin = .{ .words = &dict_module.words, .doc = dict_module.doc } } },
    .{ .name = "error", .entry = .{ .source = .{
        .name = "<stdlib:error>",
        .text = @embedFile("stdlib/error.ecl"),
    } } },
    .{ .name = "error.core", .entry = .{ .builtin = .{ .words = &error_core.words, .doc = error_core.doc } } },
    .{ .name = "result", .entry = .{ .source = .{
        .name = "<stdlib:result>",
        .text = @embedFile("stdlib/result.ecl"),
    } } },
    .{ .name = "str", .entry = .{ .source = .{
        .name = "<stdlib:str>",
        .text = @embedFile("stdlib/str.ecl"),
    } } },
    .{ .name = "str.core", .entry = .{ .builtin = .{ .words = &str_core.words, .doc = str_core.doc } } },
    .{ .name = "io", .entry = .{ .source = .{
        .name = "<stdlib:io>",
        .text = @embedFile("stdlib/io.ecl"),
    } } },
    .{ .name = "io.core", .entry = .{ .builtin = .{ .words = &io_module.words, .doc = io_module.doc } } },
    .{ .name = "stream", .entry = .{ .source = .{
        .name = "<stdlib:stream>",
        .text = @embedFile("stdlib/stream.ecl"),
    } } },
    .{ .name = "stream.core", .entry = .{ .builtin = .{ .words = &stream_core.words, .doc = stream_core.doc } } },
    .{ .name = "csv", .entry = .{ .source = .{
        .name = "<stdlib:csv>",
        .text = @embedFile("stdlib/csv.ecl"),
    } } },
    .{ .name = "json", .entry = .{ .builtin = .{ .words = &json_module.words, .doc = json_module.doc } } },
    .{ .name = "host", .entry = .{ .builtin = .{ .words = &host_module.words, .doc = host_module.doc } } },
    .{ .name = "source", .entry = .{ .builtin = .{ .words = &source_module.words, .doc = source_module.doc } } },
    .{ .name = "table", .entry = .{ .source = .{
        .name = "<stdlib:table>",
        .text = @embedFile("stdlib/table.ecl"),
    } } },
    .{ .name = "http", .entry = .{ .builtin = .{ .words = &http_module.words, .doc = http_module.doc } } },
    .{ .name = "http.server", .entry = .{ .source = .{
        .name = "<stdlib:http.server>",
        .text = @embedFile("stdlib/http/server.ecl"),
    } } },
    .{ .name = "http.request", .entry = .{ .source = .{
        .name = "<stdlib:http.request>",
        .text = @embedFile("stdlib/http/request.ecl"),
    } } },
    .{ .name = "http.response", .entry = .{ .source = .{
        .name = "<stdlib:http.response>",
        .text = @embedFile("stdlib/http/response.ecl"),
    } } },
    .{ .name = "proc", .entry = .{ .source = .{
        .name = "<stdlib:proc>",
        .text = @embedFile("stdlib/proc.ecl"),
    } } },
    .{ .name = "proc.core", .entry = .{ .native = @import("bundled-proc").Extension.descriptor() } },
    .{ .name = "fs", .entry = .{ .builtin = .{ .words = &fs_module.words, .doc = fs_module.doc } } },
    .{ .name = "net", .entry = .{ .source = .{
        .name = "<stdlib:net>",
        .text = @embedFile("stdlib/net.ecl"),
    } } },
    .{ .name = "net.core", .entry = .{ .native = @import("bundled-net").Extension.descriptor() } },
    .{ .name = "path", .entry = .{ .source = .{
        .name = "<stdlib:path>",
        .text = @embedFile("stdlib/path.ecl"),
    } } },
    .{ .name = "gzip", .entry = .{ .builtin = .{ .words = &gzip_module.words, .doc = gzip_module.doc } } },
    .{ .name = "hash", .entry = .{ .builtin = .{ .words = &hash_module.words, .doc = hash_module.doc } } },
    .{ .name = "tar", .entry = .{ .source = .{
        .name = "<stdlib:tar>",
        .text = @embedFile("stdlib/tar.ecl"),
    } } },
    .{ .name = "tar.core", .entry = .{ .builtin = .{ .words = &tar_module.words, .doc = tar_module.doc } } },
    .{ .name = "clock", .entry = .{ .builtin = .{ .words = &clock_module.words, .doc = clock_module.doc } } },
    .{ .name = "time", .entry = .{ .source = .{
        .name = "<stdlib:time>",
        .text = @embedFile("stdlib/time.ecl"),
    } } },
    .{ .name = "agent", .entry = .{ .source = .{
        .name = "<stdlib:agent>",
        .text = @embedFile("stdlib/agent.ecl"),
    } } },
    .{ .name = "rand", .entry = .{ .builtin = .{ .words = &rand_module.words, .doc = rand_module.doc } } },
    .{ .name = "test.default", .entry = .{ .source = .{
        .name = "<stdlib:test.default>",
        .text = @embedFile("stdlib/test/default.ecl"),
    } } },
};

comptime {
    @setEvalBranchQuota(100000);
    for (modules, 0..) |module, index| {
        env.assertStaticModuleName(module.name);
        for (modules[0..index]) |prior| {
            if (std.mem.eql(u8, prior.name, module.name))
                @compileError("duplicate embedded module: " ++ module.name);
        }
        switch (module.entry) {
            .source => |source| {
                if (source.text.len == 0)
                    @compileError("embedded module source is empty: " ++ module.name);
                if (source.name.len == 0)
                    @compileError("embedded module provenance is empty: " ++ module.name);
            },
            .native => {},
            .builtin => |builtin| env.assertStaticBuiltinModule(module.name, builtin),
        }
    }
}

/// Returns the embedded module whose name is `name`, or null if there is
/// none. The table is a fixed list built at compile time, so this scan is
/// bounded by its length and does not charge a work budget.
pub fn find(name: []const u8) ?Entry {
    for (modules) |module| {
        if (std.mem.eql(u8, module.name, name)) return module.entry;
    }
    return null;
}

/// Returns every embedded module name, in manifest order. Reflection and
/// tests list the standard library through this function instead of
/// repeating the list.
pub fn names() [modules.len][]const u8 {
    var result: [modules.len][]const u8 = undefined;
    for (modules, &result) |module, *target| target.* = module.name;
    return result;
}
