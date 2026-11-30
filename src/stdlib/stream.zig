//! Host primitives for the `stream` module, which imports them. The
//! primitives return the three standard streams as endpoints, and they
//! perform the byte-stream operations that every endpoint supports. The
//! byte-stream operations are defined in `port.zig`, because they use the
//! same endpoint and transfer code as the message words there.
const env = @import("../env.zig");
const machine = @import("../machine.zig");
const port_words = @import("port.zig");
const streams = @import("../standard_streams.zig");

const Fiber = machine.Fiber;
const MachineError = machine.MachineError;

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\Host primitives for the `stream` module, which builds its public words from them.
;

pub const words = [_]env.BuiltinWord{
    .{
        .name = "in",
        .effect = "-- stream",
        .doc = "Return the standard input stream.",
        .primitive = input,
    },
    .{
        .name = "out",
        .effect = "-- stream",
        .doc = "Return the standard output stream.",
        .primitive = output,
    },
    .{
        .name = "err",
        .effect = "-- stream",
        .doc = "Return the standard error stream.",
        .primitive = diagnostics,
    },
    .{ .name = "read", .effect = "stream max -- bytes", .doc = "Read at most `max` bytes from `stream`. The read parks until data is available or the stream reaches the end of input.", .primitive = port_words.read },
    .{ .name = "read-line", .effect = "stream -- bytes", .doc = "Read through the next newline and return those bytes, including \\n.", .primitive = port_words.readLine },
    .{ .name = "write", .effect = "stream bytes --", .doc = "Write `bytes` to `stream`.", .primitive = port_words.write },
};

fn input(fiber: *Fiber) MachineError!void {
    return device(fiber, .input);
}
fn output(fiber: *Fiber) MachineError!void {
    return device(fiber, .output);
}
fn diagnostics(fiber: *Fiber) MachineError!void {
    return device(fiber, .diagnostics);
}

fn device(fiber: *Fiber, which: streams.Device) MachineError!void {
    const item = fiber.inherited.runtime().standard_streams.value(which) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ProgramSource => return fiber.fail(.io, "stdin is the program source"),
    };
    try fiber.pushBorrowed(item);
}
