//! Console primitives for the `io` module, which imports them. The `io`
//! module itself is ECL source built on these primitives and on the standard
//! streams of the `stream` module.
//!
//! The host-backed words call the core implementations directly. Each derived
//! word schedules a fixed quotation in the module where it is defined.
//! Therefore `print` stays `prin "\n" prin` and `debug` stays
//! `prin ": " prin inspect`, and the host primitives are not exposed
//! globally. `eprint` is the only word that writes to the diagnostics stream.
//! It never falls back to standard output, so when a host supplies no
//! diagnostics writer, `eprint` drops the line instead of mixing it into
//! program output. File access is not in this module, because access to
//! console output must never grant filesystem authority that the caller
//! selects. That authority belongs to the `fs` module, whose words take an
//! explicit filesystem root.
const heap = @import("../heap.zig");
const list = @import("../list.zig");
const intern = @import("../intern.zig");
const env = @import("../env.zig");
const machine = @import("../machine.zig");
const prims = @import("../prims.zig");
const kernel_storage = @import("../kernel_storage.zig");

const Fiber = machine.Fiber;
const MachineError = machine.MachineError;
const Value = machine.Value;

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\Host primitives for the `io` module, which builds its public words from them.
;

pub const words = [_]env.BuiltinWord{
    .{
        .name = "pp",
        .effect = "value --",
        .doc = "Print any value and a newline as a diagnostic display. A string or list longer than 256 elements prints as an elision marker with its length, and a matrix prints one row per line.",
        .primitive = prims.ioPp,
    },
    .{
        .name = "prin",
        .effect = "string --",
        .doc = "Write a string to standard output without adding a newline.",
        .primitive = prims.ioPrin,
    },
    .{
        .name = "print",
        .effect = "string --",
        .doc = "Write a string followed by a newline to standard output.",
        .primitive = print,
    },
    .{
        .name = "eprint",
        .effect = "string --",
        .doc = "Write a string followed by a newline to standard error.",
        .primitive = eprint,
    },
    .{
        .name = "inspect",
        .effect = "value -- value",
        .doc = "Pretty-print a value while leaving it on the stack.",
        .primitive = inspect,
    },
    .{
        .name = "debug",
        .effect = "value label -- value",
        .doc = "Print `label`, `\": \"`, and the value's pretty-printed representation plus newline, leaving the value on the stack.",
        .primitive = debug,
    },
    .{
        .name = "stack",
        .effect = "--",
        .doc = "Print each value in the currently visible operand window as a bottom-up indexed display block.",
        .primitive = prims.ioStack,
    },
};

fn print(fiber: *Fiber) MachineError!void {
    return callWithNewline(fiber, "io.core.prin", "io.core.prin");
}

/// Writes a string and a newline to the diagnostics stream (`eprint`). The
/// work is bounded as it is for `prin`: the string is encoded in steps that
/// charge the work budget, and it is written once the encoding is complete.
/// The word does not require a diagnostics writer, because a missing writer
/// is not an error for this word.
fn eprint(fiber: *Fiber) MachineError!void {
    var item = try fiber.popString();
    defer item.deinit();
    const string = item.borrow();
    try fiber.startDriver(EprintDriver{
        .item = .init(item.take()),
        .encoder = .init(.init(fiber.allocator, string)),
    });
}

const EprintDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    item: heap.Owned(Value),
    encoder: heap.Owned(kernel_storage.StringEncoder),

    pub fn advance(fiber: *Fiber, self: *EprintDriver) MachineError!machine.WorkProgress {
        return switch (self.encoder.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCodepoint => return fiber.fail(
                .domain,
                "string contains an invalid Unicode scalar",
            ),
        }) {
            .pending => .stepped,
            .complete => |encoded| completed: {
                defer fiber.allocator.free(encoded);
                try writeDiagnosticsLine(fiber, encoded);
                break :completed .completed;
            },
        };
    }
};

/// Writes one diagnostics line. Diagnostics are serialized with advisory
/// output through the Session's console.
fn writeDiagnosticsLine(fiber: *Fiber, bytes: []const u8) MachineError!void {
    fiber.inherited.runtime().console.writeDiagnostics(bytes, true) catch
        return fiber.fail(.io, "diagnostics stream write failed");
}

fn inspect(fiber: *Fiber) MachineError!void {
    const quotation = try list.fromValues(fiber.allocator, &.{
        .{ .symbol = try fiber.coreWord(try intern.intern("dup")) },
        .{ .symbol = try fiber.coreWord(try intern.intern("io.core.pp")) },
    });
    try fiber.callOwned(quotation.list);
}

fn debug(fiber: *Fiber) MachineError!void {
    var separator = heap.OwnedValue.init(
        fiber.releases,
        try machine.stringValue(fiber.allocator, fiber.releases, ": "),
    );
    defer separator.deinit();
    const quotation = try list.fromValues(fiber.allocator, &.{
        .{ .symbol = try fiber.coreWord(try intern.intern("io.core.prin")) },
        separator.borrow(),
        .{ .symbol = try fiber.coreWord(try intern.intern("io.core.prin")) },
        .{ .symbol = try fiber.coreWord(try intern.intern("io.core.inspect")) },
    });
    try fiber.callOwned(quotation.list);
}

/// Schedules `prin "\n" prin` as an ordinary quotation that runs where it is
/// defined. The body has a fixed size. The quotation takes its own reference
/// to its one heap value before the local owner releases that value.
fn callWithNewline(
    fiber: *Fiber,
    comptime first: []const u8,
    comptime last: []const u8,
) MachineError!void {
    var newline = heap.OwnedValue.init(
        fiber.releases,
        try machine.stringValue(fiber.allocator, fiber.releases, "\n"),
    );
    defer newline.deinit();
    const quotation = try list.fromValues(fiber.allocator, &.{
        .{ .symbol = try fiber.coreWord(try intern.intern(first)) },
        newline.borrow(),
        .{ .symbol = try fiber.coreWord(try intern.intern(last)) },
    });
    try fiber.callOwned(quotation.list);
}
