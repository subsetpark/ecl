//! Clock words that read the scheduler's clock.
//!
//! `now`, `elapsed`, and `sleep` read the single monotonic clock that the
//! scheduler owns. Therefore a program's instants, its sleeps, and every
//! `task.await-for` deadline agree on the current time, even when the host
//! drives a manual clock. `unix` reads the realtime clock. Fixed and anchored
//! clocks are internal inputs for tests. An instant is `{'monotonic ms}`, and
//! a wall timestamp is `{'unix ms}`. The ECL `time` module holds the pure
//! conversions of wall timestamps.
const std = @import("std");
const dict = @import("../dict.zig");
const env = @import("../env.zig");
const intern = @import("../intern.zig");
const machine = @import("../machine.zig");
const value = @import("../value.zig");

const Fiber = machine.Fiber;
const MachineError = machine.MachineError;
const Value = value.Value;

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\Time from the scheduler's clock. `now`, `elapsed`, and `sleep` read the single monotonic
    \\clock that the session's scheduler owns, so a program's instants, its sleeps, and every
    \\`task.await-for` deadline agree on the current time. `unix` reads the process realtime
    \\clock, which is always available to command-line programs.
    \\
    \\Every quantity is a whole number of milliseconds. A monotonic instant is the one-key
    \\dictionary `{monotonic ms}`, counted from the start of the session. A wall timestamp is
    \\`{unix ms}`, counted from 1970-01-01T00:00:00Z. The key identifies the clock, so an instant
    \\passed to a `time` word, or a timestamp passed to `elapsed`, raises `` `type ``. A monotonic
    \\instant has no meaning in another session and has no date. Wall time may jump, so it is not
    \\suitable for scheduling.
;

pub const words = [_]env.BuiltinWord{
    .{ .name = "elapsed", .effect = "instant -- milliseconds", .doc = "Return the monotonic milliseconds from an instant that `now` produced to the present. Any value other than `{monotonic int}` raises `` `type ``.", .primitive = elapsed },
    .{ .name = "now", .effect = "-- instant", .doc = "Read the monotonic clock as `{monotonic ms}`. Successive reads never decrease. The first read in a new session returns a value close to `{monotonic 0}`.", .primitive = now },
    .{ .name = "sleep", .effect = "milliseconds --", .doc = "Park the calling unit until the monotonic clock has advanced by `milliseconds`, a nonnegative integer, and then continue without pushing anything. The unit holds no worker while it is parked, so other runnable work proceeds even on a pool with one worker. The deadline is computed once, before any timer state is created, and a duration of `0` has already expired at that point: the unit yields to the scheduler and resumes on its next turn without starting the timer thread. Cancellation, before or after the timer is registered, wakes the unit with `` `cancelled `` and removes its timer entry. A negative duration raises `` `domain ``, a value that is not an integer raises `` `type ``, and a duration whose deadline lies beyond any instant the clock can report raises `` `overflow ``. All three fail before anything is registered.", .primitive = sleep },
    .{ .name = "unix", .effect = "-- timestamp", .doc = "Read the process realtime clock as `{unix ms}`. Convert with the `time` module. Wall time can jump and must not be used for scheduling deadlines.", .primitive = unix },
};

/// The two clocks that a tagged value can refer to. The tag is the
/// dictionary's only key, so values of the two clocks never compare equal, and
/// a value of one clock is never accepted as a value of the other.
const Domain = enum { unix, monotonic };

/// Returns `{'<domain> milliseconds}`.
fn tagged(fiber: *Fiber, domain: Domain, milliseconds: i64) error{OutOfMemory}!Value {
    const key = try intern.intern(@tagName(domain));
    return dict.fromUniquePairs(fiber.allocator, fiber.releases, &.{
        .{ .{ .symbol = .{ .name = key } }, .{ .int = milliseconds } },
    });
}

/// Returns the milliseconds of `{'<domain> milliseconds}`. Returns null for
/// any other value, including a well-formed value of the other domain, and
/// callers convert null into a `'type` failure.
fn untag(domain: Domain, item: Value) error{OutOfMemory}!?i64 {
    if (item != .dict) return null;
    const header = item.dict;
    if (header.length() != 1) return null;
    const key = dict.keyAt(header, 0);
    if (key != .symbol or key.symbol.name != try intern.intern(@tagName(domain))) return null;
    const payload = dict.valueAt(header, 0);
    if (payload != .int) return null;
    return payload.int;
}

fn now(fiber: *Fiber) MachineError!void {
    const instant = fiber.scheduling().scheduler.monotonicMilliseconds();
    try fiber.pushOwned(try tagged(fiber, .monotonic, instant));
}

fn elapsed(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    const start = (try untag(.monotonic, item.borrow())) orelse
        return fiber.typeError("a {monotonic milliseconds} instant from clock.now");
    const current = fiber.scheduling().scheduler.monotonicMilliseconds();
    const delta = std.math.sub(i64, current, start) catch
        return fiber.fail(.overflow, "clock.elapsed left the millisecond range");
    try fiber.pushOwned(.{ .int = delta });
}

fn unix(fiber: *Fiber) MachineError!void {
    const milliseconds: i64 = switch (fiber.inherited.runtime().wall_clock) {
        .host => |io| std.math.cast(i64, @divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms)) orelse
            return fiber.fail(.overflow, "clock.unix left the millisecond range"),
        .fixed => |timestamp| timestamp,
        .anchored => |base| std.math.add(i64, base, fiber.scheduling().scheduler.monotonicMilliseconds()) catch
            return fiber.fail(.overflow, "clock.unix left the millisecond range"),
    };
    try fiber.pushOwned(try tagged(fiber, .unix, milliseconds));
}

fn sleep(fiber: *Fiber) MachineError!void {
    var item = try fiber.popValue();
    defer item.deinit();
    if (item.borrow() != .int) return fiber.typeError("an integer millisecond duration");
    if (item.borrow().int < 0) return fiber.fail(.domain, "clock.sleep duration must be nonnegative");
    const duration: u63 = @intCast(item.borrow().int);
    // The clock only moves forward, so a deadline that the clock cannot reach
    // now cannot be reached at registration either. Therefore the primitive
    // refuses it before parking.
    fiber.scheduling().scheduler.checkDeadline(duration) catch
        return fiber.fail(.overflow, "clock.sleep deadline lies beyond the clock's range");
    // The scheduler computes the deadline itself at registration, after this
    // primitive returns. A zero duration has already expired at that point, so
    // the fiber parks and is woken on the next scheduler turn without a timer.
    try fiber.park(.{ .sleep = duration });
}
