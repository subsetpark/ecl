//! Installs the kernel words. `install` defines the core kernel families in
//! core. The random draws and `str.format` are not installed here, because
//! their modules export them under qualified names.
//!
//! Each kernel family declares its operations as one enum in `kernel_support`,
//! and the family's installer iterates that same enum. Each kernel's own code
//! decides how an operation runs for a given operand shape. A typed operand
//! shape runs through `support.Kernel`, and the source audit enforces this.
//! For every other shape, the kernel's code states why it does not use
//! `support.Kernel`.
const std = @import("std");
const env = @import("env.zig");
pub const support = @import("kernel_support.zig");
pub const storage = @import("kernel_storage.zig");
pub const numeric = @import("kernel_numeric.zig");
const sequence = @import("kernel_sequence.zig");
const order = @import("kernel_order.zig");
const dict_kernels = @import("kernel_dict.zig");
const text = @import("kernel_text.zig");
pub const random = @import("kernel_random.zig");
pub const flat = @import("kernel_flat.zig");

pub const Registry = struct {
    pub const entries = @import("idioms.zig").registry;
};

// The first word of every idiom must be a kernel word. Only the kernel families
// bind their primitives through `support.headed`, and only a primitive bound
// that way checks whether the following words continue an idiom. An idiom that
// starts with any other word would therefore never be recognized.
comptime {
    @setEvalBranchQuota(100_000);
    const families = .{
        support.BinaryOp,
        support.UnaryOp,
        support.SequenceOp,
        support.OrderOp,
        support.DictOp,
        support.TextOp,
    };
    for (Registry.entries) |entry| {
        if (entry.following.len == 0) continue;
        var kernel = false;
        for (families) |Family| {
            for (std.meta.tags(Family)) |operation| {
                if (std.mem.eql(u8, operation.spelling(), entry.source_word.?)) kernel = true;
            }
        }
        if (!kernel) @compileError("phrase head is not a kernel word: " ++ entry.source_word.?);
    }
}

pub fn install(core: *env.BuildingEnv) error{OutOfMemory}!void {
    try numeric.install(core);
    try sequence.install(core);
    try order.install(core);
    try dict_kernels.install(core);
    try text.install(core);
}
