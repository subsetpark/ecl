//! Public behavior of unit constructor boundaries.
//!
//! A constructed unit starts with an empty stack, except that a `@give` child
//! starts with the ports it was given. A caller that wants a unit to start with
//! values builds them into the body. When a body underflows at the boundary,
//! the underflow error states that it did.
//!
//! Every test here goes through the ordinary `Session` interface. Nothing
//! inspects interpreter representation.
const runtime_fixture = @import("runtime_fixture.zig");
const std = @import("std");
const session = @import("../session.zig");

fn expectOk(runtime: *session.Session, source: []const u8) !void {
    switch (try runtime.runUnit("unit-input-test.ecl", source)) {
        .ok => {},
        .incomplete => return error.UnexpectedIncomplete,
        .err => |failure| {
            defer runtime.release(failure);
            var rendered = try runtime.renderValue(failure);
            defer rendered.deinit();
            std.log.err("unexpected language error: {s}", .{rendered.bytes()});
            return error.UnexpectedLanguageError;
        },
    }
}

/// Runs one source, checks the values it left, and then pops them. The session
/// stack persists across submissions, so every case must start and end with an
/// empty stack.
fn expectStack(runtime: *session.Session, source: []const u8, expected: []const u8) !void {
    try expectOk(runtime, source);
    {
        var display = try runtime.stackDisplay();
        defer display.deinit();
        try std.testing.expectEqualStrings(expected, display.bytes());
    }
    while (runtime.stackItems().len != 0) try expectOk(runtime, "pop");
}

fn expectErrorContains(
    runtime: *session.Session,
    source: []const u8,
    needles: []const []const u8,
) !void {
    const failure = switch (try runtime.runUnit("unit-input-test.ecl", source)) {
        .err => |item| item,
        .ok, .incomplete => return error.ExpectedLanguageError,
    };
    defer runtime.release(failure);
    var rendered = try runtime.renderValue(failure);
    defer rendered.deinit();
    for (needles) |needle| std.testing.expect(
        std.mem.indexOf(u8, rendered.bytes(), needle) != null,
    ) catch |failed| {
        std.log.err("error {s} lacked {s}", .{ rendered.bytes(), needle });
        return failed;
    };
    while (runtime.stackItems().len != 0) try expectOk(runtime, "pop");
}

test "unit boundaries: every constructor checks its operands" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();

    try expectErrorContains(&runtime, "@attempt", &.{"underflow"});
    try expectErrorContains(&runtime, "3 @attempt", &.{"type"});
    try expectErrorContains(&runtime, "`m @defm", &.{"underflow"});
    try expectErrorContains(&runtime, "3 `m @defm", &.{"type"});
    try expectErrorContains(&runtime, "3 @load", &.{"type"});
    try expectErrorContains(&runtime, "3 @spawn", &.{"type"});
    try expectErrorContains(&runtime, "[1] 3 @each", &.{"type"});
    try expectErrorContains(&runtime, "[] 3 @give", &.{"type"});
}

test "unit boundaries: initial values reach every unit constructor in list order" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();

    try expectStack(&runtime, "(10 3 -) @attempt", "{ok [7]}");
    try expectStack(&runtime, "(10 3 -) @spawn task.await", "{ok [7]}");
    try expectStack(&runtime, "10 3 pair (-) cat @attempt", "{ok [7]}");
    // In each child stack, the element is the deepest value, beneath the values
    // that the body pushes.
    try expectStack(&runtime, "[1 2] (10 -) @each", "[-9 -8]");
    // The given ports are the child's whole initial stack.
    try expectStack(&runtime, "[] (stack) @give task.await", "{ok (())}");
    try expectStack(&runtime, "(7) @attempt", "{ok [7]}");
    try expectStack(&runtime, "() @attempt", "{ok ()}");
}

test "unit boundaries: a constructed unit starts on an empty stack" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();

    // The body cannot reach the caller's 9, so it underflows at its own
    // boundary.
    try expectStack(
        &runtime,
        "9 (1 +) @attempt nip `err at `msg at",
        "\"+ needs 2 stack values, but found 1\"",
    );
    try expectErrorContains(&runtime, "9 (1 +) `missing @defm", &.{
        "kind underflow",
        "+ needs 2 stack values, but found 1\"",
        "trace (`+)",
    });
    try expectErrorContains(&runtime, "9 (1 +) @spawn task.await `err at raise", &.{
        "kind underflow",
        "+ needs 2 stack values, but found 1\"",
    });
    // `@each` is prelude code built on `@spawn`, so each child starts with only
    // its element.
    try expectErrorContains(&runtime, "9 [1] (+) @each", &.{
        "kind underflow",
        "+ needs 2 stack values, but found 1\"",
        "trace (`+)",
    });
}

test "unit boundaries: large bodies preserve order and postconditions" {
    var runtime_inputs = try runtime_fixture.Fixture.init();
    defer runtime_inputs.deinit();
    var runtime = try session.Session.init(std.testing.allocator, &.{}, runtime_inputs.inputs(.{}), .default, .evaluate);
    defer runtime.deinit();

    // The 512 values built into a body are pushed in list order, so adding
    // pairwise from the top still reaches the deepest value.
    try expectStack(&runtime, "512 range (511 (+) times) cat @attempt `ok at", "[130816]");
    // One body initializes every child of a fan-out in the same way.
    try expectStack(&runtime, "64 range (1 +) @each len", "64");
    // The body holds more values than one scheduler step copies, so the list
    // order must be kept across the step boundary. Popping all values but the
    // deepest leaves the first element of the list.
    try expectStack(&runtime, "300 range (299 (pop) times) cat @attempt `ok at", "[0]");
    // A child's element also stays deepest, beneath the 300 values that its
    // body pushes.
    try expectStack(&runtime, "[7] 300 range (300 (pop) times) cat @each", "[7]");
}
