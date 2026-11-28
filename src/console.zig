//! The interface between the interpreter and the terminal. It measures the
//! terminal's width, plans which part of a row to draw, escapes bytes that a
//! terminal would act on, and serializes each complete write. Everything that
//! the interpreter must know about a terminal in order to write text to it is
//! in this file, and no code above this file may write to a terminal.
const std = @import("std");
const builtin = @import("builtin");

/// The prompts that the interpreter writes. The interpreter defines every
/// prompt, so prompts are an enumeration instead of runtime bytes that a caller
/// could fill with anything.
pub const Prompt = enum {
    primary,
    continuation,

    pub fn text(self: Prompt) []const u8 {
        return switch (self) {
            .primary => "ecl> ",
            .continuation => ".. ",
        };
    }
};

/// The terminal effects that the line editor may request. They are an
/// enumeration instead of control bytes, so no caller can compose a control
/// sequence of its own.
pub const TerminalAction = enum {
    bell,
    newline,
    clear_screen,

    fn text(self: TerminalAction) []const u8 {
        return switch (self) {
            .bell => "\x07",
            .newline => "\r\n",
            .clear_screen => "\x1b[H\x1b[2J",
        };
    }
};

/// A measured row width. Only `geometry` creates values of this type, so a
/// caller cannot invent a width. Drawing a single row requires a value of this
/// type.
pub const Columns = enum(u16) {
    _,

    /// Returns the number of cells available for buffer text after the
    /// prompt, or null when there are none. One column is kept spare, so that
    /// a full row cannot itself cause the terminal to wrap.
    fn available(self: Columns, prompt: Prompt) ?usize {
        const columns = @backingInt(self);
        const reserved = prompt.text().len + 1;
        return if (columns <= reserved) null else columns - reserved;
    }
};

/// The terminal's row width, or `unavailable` when it could not be measured.
/// There is no fallback width. For example, if the editor assumed eighty
/// columns on a narrower terminal, the row would wrap, and the cursor that
/// `redraw` places by rewriting the row's prefix would be on the wrong line.
/// Therefore a terminal whose width cannot be measured uses the canonical line
/// reader instead of the line editor.
pub const Geometry = union(enum) {
    known: Columns,
    unavailable,
};

/// The text on each side of the cursor. Because the text is split at the
/// cursor, every value of this type describes a cursor that lies between two
/// byte runs. As a result, no separate offset is stored beside the bytes, and
/// no offset can fail to match them.
pub const DisplayView = struct {
    before: []const u8,
    after: []const u8,
};

pub fn geometry() Geometry {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return .unavailable;
    // SAFETY: ioctl writes the complete winsize before the success branch
    // reads it, and `ioctl` is declared as variadic, as libc declares it.
    var size: std.posix.winsize = undefined;
    const handle = std.Io.File.stdout().handle;
    if (builtin.os.tag == .linux) {
        const result = std.os.linux.ioctl(handle, std.os.linux.T.IOCGWINSZ, @intFromPtr(&size));
        if (std.os.linux.errno(result) != .SUCCESS) return .unavailable;
    } else if (std.c.ioctl(handle, std.posix.T.IOCGWINSZ, &size) != 0) return .unavailable;
    return if (size.col == 0) .unavailable else .{ .known = @fromBackingInt(@intCast(size.col)) };
}

/// Returns the part of `view` that fits in one row. The function trims each
/// side, starting from the end farthest from the cursor. It sizes the text with
/// `boundedCells`, and it never includes a unit that does not fit, so a drawn
/// row cannot wrap. This matters because `redraw` places the cursor by
/// rewriting the text before it, and a wrapped row would put that text on a
/// different line.
pub fn planWindow(columns: Columns, prompt: Prompt, view: DisplayView) DisplayView {
    const available = columns.available(prompt) orelse
        return .{ .before = "", .after = "" };
    var start = view.before.len;
    var budget: usize = 0;
    var scalars: usize = 0;
    while (start != 0 and scalars != available) : (scalars += 1) {
        const length = scalarLenBefore(view.before, start);
        const cost = boundedCells(view.before[start - length ..][0..length]);
        if (budget + cost > available) break;
        budget += cost;
        start -= length;
    }
    var end: usize = 0;
    scalars = 0;
    while (end != view.after.len and scalars != available) : (scalars += 1) {
        const length = scalarLenAt(view.after, end);
        const cost = boundedCells(view.after[end..][0..length]);
        if (budget + cost > available) break;
        budget += cost;
        end += length;
    }
    return .{ .before = view.before[start..], .after = view.after[0..end] };
}

/// Returns an upper bound on the number of cells that `bytes` occupy. Callers
/// use it wherever a wrong width would break the drawing. The width of escapes
/// and of printable ASCII is exact. Every other scalar counts as two cells,
/// because no terminal renders a scalar wider than that.
pub fn boundedCells(bytes: []const u8) usize {
    var index: usize = 0;
    var total: usize = 0;
    while (index != bytes.len) {
        const unit = unitAt(bytes, index);
        total += if (unit.escape)
            escape_cells * unit.len
        else if (bytes[index] < 0x7f)
            1
        else
            // Every remaining scalar counts as the widest width that a
            // terminal renders. Counting too much shows less text, while
            // counting too little wraps the row and moves the cursor.
            // Therefore the bound errs only in the safe direction, and the
            // function needs no width table that could be wrong.
            2;
        index += unit.len;
    }
    return total;
}

/// Returns the byte length of the scalar that starts at `index`, or one for a
/// byte that does not start a scalar. Editing and display use this same
/// division into units, because if they disagreed, a cursor could land inside a
/// drawn unit.
pub fn scalarLenAt(bytes: []const u8, index: usize) usize {
    if (index == bytes.len) return 0;
    return unitAt(bytes, index).len;
}

/// Returns the byte length of the scalar that ends at `index`. A multi-byte
/// length is accepted only when `unitAt`, applied at the scalar's start, returns
/// a unit of exactly that length. As a result, the forward and backward
/// divisions agree on every boundary that they share.
pub fn scalarLenBefore(bytes: []const u8, index: usize) usize {
    var length = @min(@as(usize, 4), index);
    while (length != 0) : (length -= 1) {
        const unit = unitAt(bytes, index - length);
        if (unit.decoded and unit.len == length) return length;
    }
    return @min(@as(usize, 1), index);
}

const escape_cells: usize = "\\xff".len;

/// One unit of terminal output: either a scalar that the terminal can render
/// as a glyph, or bytes that are shown as `\xNN` because writing them would
/// send the terminal a command. Malformed sequences, truncated sequences, C0
/// controls, DEL, and C1 controls are all escaped. Because of C1, validity as
/// UTF-8 cannot be the test: U+0080-U+009F is well-formed two-byte UTF-8, and a
/// terminal in UTF-8 mode may still act on it.
const Fiber = struct { len: usize, decoded: bool, escape: bool };
const escaped_byte: Fiber = .{ .len = 1, .decoded = false, .escape = true };

fn unitAt(bytes: []const u8, index: usize) Fiber {
    const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return escaped_byte;
    if (bytes.len - index < length) return escaped_byte;
    const codepoint = std.unicode.utf8Decode(bytes[index..][0..length]) catch return escaped_byte;
    if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f))
        return .{ .len = length, .decoded = true, .escape = true };
    return .{ .len = length, .decoded = true, .escape = false };
}

pub const Console = struct {
    output: *std.Io.Writer,
    diagnostics: *std.Io.Writer,
    output_mutex: std.Io.Mutex = .init,
    diagnostics_mutex: std.Io.Mutex = .init,

    pub fn init(output: *std.Io.Writer, diagnostics: *std.Io.Writer) Console {
        return .{ .output = output, .diagnostics = diagnostics };
    }

    /// Returns the mutex that guards the diagnostics writer. When the output
    /// and diagnostics writers are the same writer, both use one mutex, so a
    /// write to one stream cannot overlap a write to the other.
    fn diagnosticsMutex(self: *Console) *std.Io.Mutex {
        return if (self.output == self.diagnostics) &self.output_mutex else &self.diagnostics_mutex;
    }

    pub fn writeOutput(self: *Console, bytes: []const u8, newline: bool) error{WriteFailed}!void {
        const writer = self.output;
        std.Io.Threaded.mutexLockUncancelable(&self.output_mutex);
        defer std.Io.Threaded.mutexUnlock(&self.output_mutex);
        writer.writeAll(bytes) catch return error.WriteFailed;
        if (newline) writer.writeByte('\n') catch return error.WriteFailed;
        writer.flush() catch return error.WriteFailed;
    }

    pub fn writeDiagnostics(self: *Console, bytes: []const u8, newline: bool) error{WriteFailed}!void {
        const writer = self.diagnostics;
        std.Io.Threaded.mutexLockUncancelable(self.diagnosticsMutex());
        defer std.Io.Threaded.mutexUnlock(self.diagnosticsMutex());
        writer.writeAll(bytes) catch return error.WriteFailed;
        if (newline) writer.writeByte('\n') catch return error.WriteFailed;
        writer.flush() catch return error.WriteFailed;
    }

    /// One piece of a diagnostic line: either fixed text, or text from a
    /// program, which is escaped like every other displayed byte.
    pub const Piece = union(enum) { literal: []const u8, untrusted: []const u8 };

    /// Writes `pieces` as one diagnostic line while holding the diagnostics
    /// mutex, so a concurrent writer cannot interleave with it. Each untrusted
    /// piece is escaped, so a name that a program chose cannot send the
    /// terminal a control sequence.
    pub fn writeDiagnosticPieces(self: *Console, pieces: []const Piece) error{WriteFailed}!void {
        const writer = self.diagnostics;
        std.Io.Threaded.mutexLockUncancelable(self.diagnosticsMutex());
        defer std.Io.Threaded.mutexUnlock(self.diagnosticsMutex());
        for (pieces) |piece| switch (piece) {
            .literal => |text| writer.writeAll(text) catch return error.WriteFailed,
            .untrusted => |text| try writeDisplay(writer, text),
        };
        writer.writeByte('\n') catch return error.WriteFailed;
        writer.flush() catch return error.WriteFailed;
    }

    /// Writes a terminal effect. No operation takes control bytes, so no
    /// caller can compose a control sequence of its own.
    pub fn signal(self: *Console, action: TerminalAction) error{WriteFailed}!void {
        return self.writeOutput(action.text(), false);
    }

    pub fn writePrompt(self: *Console, prompt: Prompt) error{WriteFailed}!void {
        return self.writeOutput(prompt.text(), false);
    }

    /// Redraws one prompt row from raw buffer bytes. This function chooses
    /// the visible window, escapes it, and places the cursor. Callers supply
    /// the text on each side of the cursor and need no knowledge of terminals.
    ///
    /// The function draws the row in three steps:
    ///
    /// 1. It writes the prompt and the whole window.
    /// 2. It erases the rest of the row.
    /// 3. It returns to the start of the row and writes the prompt and the text
    ///    before the cursor again.
    ///
    /// As a result, the terminal computes the cursor's column itself. This is
    /// correct only while the row cannot wrap. `planWindow` guarantees that,
    /// because it sizes the window with an upper bound on every unit's width.
    pub fn redraw(
        self: *Console,
        columns: Columns,
        prompt: Prompt,
        view: DisplayView,
    ) error{WriteFailed}!void {
        const window = planWindow(columns, prompt, view);
        const before = window.before;
        const after = window.after;
        const writer = self.output;
        std.Io.Threaded.mutexLockUncancelable(&self.output_mutex);
        defer std.Io.Threaded.mutexUnlock(&self.output_mutex);
        writer.writeByte('\r') catch return error.WriteFailed;
        writer.writeAll(prompt.text()) catch return error.WriteFailed;
        try writeDisplay(writer, before);
        try writeDisplay(writer, after);
        writer.writeAll("\x1b[0K") catch return error.WriteFailed;
        writer.writeByte('\r') catch return error.WriteFailed;
        writer.writeAll(prompt.text()) catch return error.WriteFailed;
        try writeDisplay(writer, before);
        writer.flush() catch return error.WriteFailed;
    }

    pub fn writeCandidates(self: *Console, candidates: []const []const u8) error{WriteFailed}!void {
        const writer = self.output;
        std.Io.Threaded.mutexLockUncancelable(&self.output_mutex);
        defer std.Io.Threaded.mutexUnlock(&self.output_mutex);
        writer.writeAll("\r\n") catch return error.WriteFailed;
        for (candidates, 0..) |candidate, index| {
            if (index != 0) writer.writeAll("  ") catch return error.WriteFailed;
            try writeDisplay(writer, candidate);
        }
        writer.writeAll("\r\n") catch return error.WriteFailed;
        writer.flush() catch return error.WriteFailed;
    }
};

/// Returns the length of the longest prefix of `bytes` that does not end
/// inside a scalar. As a result, a bounded buffer that was cut off by overflow
/// never shows half of a multibyte character.
pub fn completeUtf8Len(bytes: []const u8) usize {
    var start = bytes.len;
    var back: usize = 0;
    while (start > 0 and back < 3 and bytes[start - 1] & 0xC0 == 0x80) : (back += 1) start -= 1;
    if (start == 0) return bytes.len;
    const length = std.unicode.utf8ByteSequenceLength(bytes[start - 1]) catch return bytes.len;
    return if (bytes.len - (start - 1) < length) start - 1 else bytes.len;
}

/// Writes `bytes`, and shows every byte that a terminal would act on as
/// `\xNN`.
pub fn writeDisplay(writer: *std.Io.Writer, bytes: []const u8) error{WriteFailed}!void {
    var index: usize = 0;
    while (index != bytes.len) {
        const unit = unitAt(bytes, index);
        if (unit.escape) {
            for (bytes[index..][0..unit.len]) |byte|
                writer.print("\\x{x:0>2}", .{byte}) catch return error.WriteFailed;
        } else {
            writer.writeAll(bytes[index..][0..unit.len]) catch return error.WriteFailed;
        }
        index += unit.len;
    }
}

test "completeUtf8Len cuts only at a scalar boundary" {
    const text = "ab\u{e9}";
    try std.testing.expectEqual(@as(usize, 4), completeUtf8Len(text));
    try std.testing.expectEqual(@as(usize, 2), completeUtf8Len(text[0..3]));
    try std.testing.expectEqual(@as(usize, 0), completeUtf8Len(""));
}

test "console serializes a complete writer use" {
    var bytes: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var diagnostics = std.Io.Writer.Discarding.init(&.{});
    var console = Console.init(&writer, &diagnostics.writer);
    try console.writeOutput("whole", false);
    try console.redraw(@fromBackingInt(@intCast(40)), .primary, .{ .before = "ab", .after = "c" });
    try console.writeCandidates(&.{ "one", "two" });
    try std.testing.expectEqualStrings(
        "whole\recl> abc\x1b[0K\recl> ab\r\none  two\r\n",
        writer.buffered(),
    );
}

test "console escapes every byte a terminal would act on" {
    var bytes: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var diagnostics = std.Io.Writer.Discarding.init(&.{});
    var console = Console.init(&writer, &diagnostics.writer);
    // A C0 control before the cursor, a malformed byte after it, and a C1
    // control inside a candidate name are all escaped by the same rule.
    try console.redraw(@fromBackingInt(@intCast(40)), .continuation, .{ .before = "\x1b[2J", .after = "\xff" });
    try console.writeCandidates(&.{ "\u{9b}2J", "plain" });
    try std.testing.expectEqualStrings(
        "\r.. \\x1b[2J\\xff\x1b[0K\r.. \\x1b[2J\r\n\\xc2\\x9b2J  plain\r\n",
        writer.buffered(),
    );
}

test "console accepts discard writers and propagates real write failures" {
    var output = std.Io.Writer.Discarding.init(&.{});
    var diagnostics = std.Io.Writer.Discarding.init(&.{});
    var console = Console.init(&output.writer, &diagnostics.writer);
    try console.writeOutput("output", true);
    try console.writeDiagnostics("diagnostic", true);
    var failed_output = std.Io.Writer.fixed(&.{});
    var failed_diagnostics = std.Io.Writer.fixed(&.{});
    var failing = Console.init(&failed_output, &failed_diagnostics);
    try std.testing.expectError(error.WriteFailed, failing.writeOutput("output", false));
    try std.testing.expectError(error.WriteFailed, failing.writeDiagnostics("diagnostic", false));
}

test "diagnostic pieces escape untrusted text only" {
    var output = std.Io.Writer.Discarding.init(&.{});
    var bytes: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var console = Console.init(&output.writer, &writer);
    try console.writeDiagnosticPieces(&.{
        .{ .literal = "m `" },
        .{ .untrusted = "a\xc2\x9b2J" },
        .{ .literal = "`" },
    });
    try std.testing.expectEqualStrings("m `a\\xc2\\x9b2J`\n", writer.buffered());
}
