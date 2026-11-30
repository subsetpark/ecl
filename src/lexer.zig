//! The lexer's building blocks: a UTF-8 cursor, source spans, diagnostics,
//! and the classification of whole tokens.

const std = @import("std");
const poll = @import("poll.zig");

pub const Span = struct {
    line: u32 = 1,
    col: u32 = 1,
};

/// Storage for one parse diagnostic that needs no allocation. When a message is
/// longer than the fixed buffer, the diagnostic stores a fixed generic message
/// instead, so that the error path never allocates.
pub const Diag = struct {
    span: Span = .{},
    message_buffer: [512]u8 = @splat(0),
    message_len: usize = 0,

    pub fn text(self: *const Diag) []const u8 {
        return self.message_buffer[0..self.message_len];
    }

    pub fn set(self: *Diag, span: Span, message: []const u8) void {
        self.span = span;
        if (message.len > self.message_buffer.len) {
            const fallback = "parse error (diagnostic too long)";
            @memcpy(self.message_buffer[0..fallback.len], fallback);
            self.message_len = fallback.len;
            return;
        }
        @memcpy(self.message_buffer[0..message.len], message);
        self.message_len = message.len;
    }

    pub fn setFmt(
        self: *Diag,
        span: Span,
        comptime format: []const u8,
        args: anytype,
    ) void {
        self.span = span;
        const rendered = std.fmt.bufPrint(&self.message_buffer, format, args) catch {
            self.set(span, "parse error (diagnostic too long)");
            return;
        };
        self.message_len = rendered.len;
    }
};

pub const NumberKind = enum { integer, float };

pub const Classification = union(enum) {
    int: i64,
    float: f64,
    symbol,
    out_of_range: NumberKind,
};

/// Returns the codepoint at the start of `bytes`, and that codepoint's length
/// in bytes. `bytes` must already be valid UTF-8.
pub fn decodeValidated(bytes: []const u8) struct { u21, u3 } {
    const first = bytes[0];
    if (first < 0x80) return .{ first, 1 };
    const length = std.unicode.utf8ByteSequenceLength(first) catch
        @panic("validated UTF-8 reached an invalid start byte");
    const codepoint = std.unicode.utf8Decode(bytes[0..length]) catch
        @panic("validated UTF-8 reached an invalid sequence");
    return .{ codepoint, length };
}

/// A cursor over UTF-8 source that tracks its line and column. Columns count
/// Unicode scalar values, because the language treats text as codepoints. The
/// source must already be valid UTF-8 when the cursor is created.
pub const Cursor = struct {
    source: []const u8,
    index: usize = 0,
    line: u32 = 1,
    col: u32 = 1,

    pub fn init(source: []const u8) Cursor {
        return .{ .source = source };
    }

    pub fn atEnd(self: *const Cursor) bool {
        return self.index == self.source.len;
    }

    pub fn span(self: *const Cursor) Span {
        return .{ .line = self.line, .col = self.col };
    }

    pub fn byteIndex(self: *const Cursor) usize {
        return self.index;
    }

    pub fn peek(self: *const Cursor) ?u21 {
        if (self.atEnd()) return null;
        return decodeValidated(self.source[self.index..])[0];
    }

    /// Advances over at most `limit` bytes of plain string text, which is ASCII
    /// other than the double quote, the backslash, and the newline. Because
    /// these bytes are single-byte codepoints and are not newlines, the column
    /// advances by the byte count and the line does not change. Returns the
    /// number of bytes that the cursor advanced.
    pub fn skipStringRun(self: *Cursor, limit: usize) usize {
        const end = @min(self.source.len, self.index + limit);
        var index = self.index;
        while (index != end) : (index += 1) {
            const byte = self.source[index];
            if (byte >= 0x80 or byte == '"' or byte == '\\' or byte == '\n') break;
        }
        const passed = index - self.index;
        self.index = index;
        self.col += @intCast(passed);
        return passed;
    }

    pub fn bump(self: *Cursor) ?u21 {
        if (self.atEnd()) return null;
        const codepoint, const length = decodeValidated(self.source[self.index..]);
        self.index += length;
        if (codepoint == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return codepoint;
    }
};

pub fn classify(token: []const u8) Classification {
    var cursor = ClassifyCursor.init(token);
    return poll.drive(Classification, &cursor, .{});
}

/// The spellings of the slots, which are the implicit locals. A slot's position
/// is its index in this array plus one. None of these spellings is a valid
/// symbol, so no symbol can have the same spelling as a slot.
pub const slot_spellings = [_][]const u8{ ".x", ".y", ".z" };

/// Returns the slot's position, 1 through 3, or null when the token is not a
/// slot.
pub fn slotPosition(token: []const u8) ?u2 {
    for (slot_spellings, 1..) |spelling, position|
        if (std.mem.eql(u8, token, spelling)) return @intCast(position);
    return null;
}

/// The token `...` in a stack effect. The after part of a stack effect either
/// lists only named items or consists of exactly this token. This token
/// declares a fixed before row and a variable after row.
pub const row_token = "...";

pub fn validSymbolSegment(token: []const u8) bool {
    var cursor = SymbolCursor.initSegment(token);
    return poll.drive(bool, &cursor, .{});
}

/// Whether a spelling, printed without delimiters, reads back as the same
/// symbol. A spelling that would lex as a number, as a display marker, or as
/// anything other than one bare symbol token must be printed delimited, as
/// `'...'`.
pub fn spellingReadsBare(spelling: []const u8) bool {
    var cursor = SymbolCursor.initSource(spelling);
    if (!poll.drive(bool, &cursor, .{})) return false;
    if (std.mem.indexOfScalar(u8, spelling, '\'') != null) return false;
    if (spelling.len >= 2 and spelling[0] == '<' and spelling[spelling.len - 1] == '>') return false;
    return classify(spelling) == .symbol;
}

pub const SymbolProgress = poll.Progress(bool);

/// The two symbol grammars.
///
/// - A *spelling* is the name itself. It consists of segments joined by `.`.
///   Each segment is nonempty and contains no `'` and no control characters,
///   and it is otherwise unrestricted.
/// - *Source* is the way a token writes a spelling. A bare segment contains
///   only codepoints of the scalar symbol class. Alternatively, a segment may
///   be delimited as `'...'`. Inside the delimiters, only `'`, `.`, and
///   control characters have a special meaning.
pub const SymbolGrammar = enum { spelling, source };

pub const SymbolCursor = struct {
    token: []const u8,
    grammar: SymbolGrammar,
    allow_dots: bool = true,
    index: usize = 0,
    segment_len: usize = 0,
    delimited: bool = false,
    /// Whether a delimiting `'` has just closed a segment. When it has, only
    /// `.` or the end of the token may follow.
    closed: bool = false,

    pub fn init(token: []const u8) SymbolCursor {
        return .{ .token = token, .grammar = .spelling };
    }
    pub fn initSource(token: []const u8) SymbolCursor {
        return .{ .token = token, .grammar = .source };
    }
    pub fn initSegment(token: []const u8) SymbolCursor {
        return .{ .token = token, .grammar = .source, .allow_dots = false };
    }
    /// Creates a cursor that accepts one segment of a spelling, which is the
    /// form that a binding name must have.
    pub fn initSpellingSegment(token: []const u8) SymbolCursor {
        return .{ .token = token, .grammar = .spelling, .allow_dots = false };
    }
    pub fn advance(self: *SymbolCursor) SymbolProgress {
        // `...` is the only dotted name that the language itself defines: it
        // denotes the anonymous after row of a stack effect. It lexes as an
        // ordinary symbol, so an annotation needs no special reader mode. It
        // is rejected as a single segment, which reserves it from use as a
        // binding name.
        if (std.mem.eql(u8, self.token, row_token)) return .{ .complete = self.allow_dots };
        if (self.index == self.token.len) return .{ .complete = !self.delimited and self.segment_len != 0 };
        const byte = self.token[self.index];
        const codepoint: u21 = if (byte < 0x80) codepoint: {
            self.index += 1;
            break :codepoint byte;
        } else codepoint: {
            const sequence_len = std.unicode.utf8ByteSequenceLength(byte) catch
                return .{ .complete = false };
            const end = self.index + sequence_len;
            if (end > self.token.len) return .{ .complete = false };
            const decoded = std.unicode.utf8Decode(self.token[self.index..end]) catch
                return .{ .complete = false };
            self.index = end;
            break :codepoint decoded;
        };
        if (codepoint == '.') {
            if (!self.allow_dots or self.segment_len == 0) return .{ .complete = false };
            self.segment_len = 0;
            self.closed = false;
            return .pending;
        }
        if (self.closed) return .{ .complete = false };
        if (codepoint == '\'') {
            if (self.grammar == .spelling) return .{ .complete = false };
            if (self.delimited) {
                if (self.segment_len == 0) return .{ .complete = false };
                self.delimited = false;
                self.closed = true;
                return .pending;
            }
            if (self.segment_len != 0) return .{ .complete = false };
            self.delimited = true;
            return .pending;
        }
        if (isControl(codepoint)) return .{ .complete = false };
        if (!self.delimited and self.grammar == .source and classifyScalar(codepoint) != .symbol)
            return .{ .complete = false };
        self.segment_len += 1;
        return .pending;
    }
};

fn isControl(codepoint: u21) bool {
    return codepoint < 0x20 or codepoint == 0x7f;
}

pub const ClassifyProgress = poll.Progress(Classification);
/// A cursor that classifies one whole token as an integer, a float, or a
/// symbol. Source literals and string-to-number conversions both use it, so
/// the two always agree on what a spelling denotes.
///
/// Each call to `advance` consumes one byte of the token. A decimal float
/// keeps only a bounded prefix of its significant digits, together with a
/// sticky flag that records whether any discarded digit is nonzero. When the
/// token ends, `finishFloat` writes that prefix and an adjusted exponent into
/// a bounded buffer and rounds to binary64 once. As a result, the conversion
/// never rescans a token whose length the user controls, and it never scales
/// a significand and an exponent that were rounded separately. The explicit
/// exponent saturates at a limit that grows with the token's length, so a
/// long fraction and an exponent that cancels it still denote the same value.
pub const ClassifyCursor = struct {
    token: []const u8,
    unsigned: []const u8,
    negative: bool,
    index: usize = 0,
    hex: bool,
    decimal_valid: bool = true,
    decimal_any: bool = false,
    decimal_previous_digit: bool = false,
    magnitude: u64 = 0,
    magnitude_overflow: bool = false,
    float_valid: bool = true,
    dot_seen: bool = false,
    exponent_seen: bool = false,
    mantissa_before: usize = 0,
    mantissa_after: usize = 0,
    exponent_digits: usize = 0,
    exponent_sign_seen: bool = false,
    exponent_negative: bool = false,
    explicit_exponent: i128 = 0,
    // Correct binary64 rounding needs at most 768 significant decimal digits,
    // plus a flag that records whether any discarded digit is nonzero. The
    // standard library's float parser uses the same bound.
    significand: [768]u8,
    significand_digits: usize = 0,
    total_significant: usize = 0,
    sticky: bool = false,

    pub fn init(token: []const u8) ClassifyCursor {
        var unsigned = token;
        var negative = false;
        if (unsigned.len > 1 and (unsigned[0] == '+' or unsigned[0] == '-')) {
            negative = unsigned[0] == '-';
            unsigned = unsigned[1..];
        }
        const hex = std.mem.startsWith(u8, unsigned, "0x");
        return .{
            .token = token,
            .unsigned = if (hex) unsigned[2..] else unsigned,
            .negative = negative,
            .hex = hex,
            // SAFETY: code reads only the prefix whose length is
            // significand_digits, and advance writes each byte before it
            // extends that prefix.
            .significand = undefined,
        };
    }
    fn finishInteger(self: *ClassifyCursor) Classification {
        if (self.magnitude_overflow) return .{ .out_of_range = .integer };
        if (self.negative) {
            const min_magnitude = @as(u64, std.math.maxInt(i64)) + 1;
            if (self.magnitude == min_magnitude) return .{ .int = std.math.minInt(i64) };
            if (self.magnitude > std.math.maxInt(i64)) return .{ .out_of_range = .integer };
            return .{ .int = -@as(i64, @intCast(self.magnitude)) };
        }
        if (self.magnitude > std.math.maxInt(i64)) return .{ .out_of_range = .integer };
        return .{ .int = @intCast(self.magnitude) };
    }
    fn finishFloat(self: *ClassifyCursor) Classification {
        if (!self.float_valid or self.mantissa_before == 0 or
            (self.dot_seen and self.mantissa_after == 0) or
            (self.exponent_seen and self.exponent_digits == 0) or
            (!self.dot_seen and !self.exponent_seen)) return .symbol;
        if (self.significand_digits == 0) return .{ .float = if (self.negative) -0.0 else 0.0 };
        const omitted = self.total_significant - self.significand_digits;
        var exponent = (if (self.exponent_negative) -self.explicit_exponent else self.explicit_exponent) -
            @as(i128, @intCast(self.mantissa_after)) + @as(i128, @intCast(omitted));
        // The float parser reads only this bounded buffer, never the original
        // token, whose size the user controls. The buffer reserves room for a
        // sign, a sticky digit, 'e', and a signed i128 exponent.
        var buffer: [768 + 43]u8 = undefined;
        var index: usize = 0;
        if (self.negative) {
            buffer[index] = '-';
            index += 1;
        }
        @memcpy(buffer[index..][0..self.significand_digits], self.significand[0..self.significand_digits]);
        index += self.significand_digits;
        if (self.sticky) {
            buffer[index] = '1';
            index += 1;
            exponent -= 1;
        }
        const suffix = std.fmt.bufPrint(buffer[index..], "e{d}", .{exponent}) catch
            @panic("normalized decimal exceeded its bounded scratch buffer");
        const number = std.fmt.parseFloat(f64, buffer[0 .. index + suffix.len]) catch
            @panic("normalized decimal has invalid syntax");
        return if (std.math.isFinite(number)) .{ .float = number } else .{ .out_of_range = .float };
    }
    pub fn advance(self: *ClassifyCursor) ClassifyProgress {
        if (std.mem.eql(u8, self.token, "inf") or std.mem.eql(u8, self.token, "+inf"))
            return .{ .complete = .{ .float = std.math.inf(f64) } };
        if (std.mem.eql(u8, self.token, "-inf"))
            return .{ .complete = .{ .float = -std.math.inf(f64) } };
        if (self.index == self.unsigned.len) {
            if (self.hex)
                return .{ .complete = if (self.unsigned.len != 0 and self.decimal_valid)
                    self.finishInteger()
                else
                    .symbol };
            if (self.decimal_valid and self.decimal_any and self.decimal_previous_digit)
                return .{ .complete = self.finishInteger() };
            return .{ .complete = self.finishFloat() };
        }
        const byte = self.unsigned[self.index];
        self.index += 1;
        if (self.hex) {
            const digit = std.fmt.charToDigit(byte, 16) catch {
                self.decimal_valid = false;
                return .pending;
            };
            self.magnitude = std.math.mul(u64, self.magnitude, 16) catch overflow: {
                self.magnitude_overflow = true;
                break :overflow self.magnitude;
            };
            if (!self.magnitude_overflow) self.magnitude = std.math.add(u64, self.magnitude, digit) catch overflow: {
                self.magnitude_overflow = true;
                break :overflow self.magnitude;
            };
            return .pending;
        }
        if (std.ascii.isDigit(byte)) {
            self.decimal_any = true;
            self.decimal_previous_digit = true;
            if (!self.magnitude_overflow) {
                self.magnitude = std.math.mul(u64, self.magnitude, 10) catch overflow: {
                    self.magnitude_overflow = true;
                    break :overflow self.magnitude;
                };
                if (!self.magnitude_overflow) self.magnitude = std.math.add(u64, self.magnitude, byte - '0') catch overflow: {
                    self.magnitude_overflow = true;
                    break :overflow self.magnitude;
                };
            }
            if (self.exponent_seen) {
                self.exponent_digits += 1;
                // Beyond this bound, no mantissa in this token can bring the
                // exponent back into the binary64 range. The i128 type also
                // ensures that the accumulation and the later adjustments by
                // usize-sized counts cannot overflow.
                const limit = @as(i128, @intCast(self.token.len)) + 1024;
                self.explicit_exponent = @min(limit, self.explicit_exponent * 10 + byte - '0');
            } else {
                if (self.dot_seen) self.mantissa_after += 1 else self.mantissa_before += 1;
                if (byte != '0' or self.significand_digits != 0) {
                    self.total_significant += 1;
                    if (self.significand_digits < self.significand.len) {
                        self.significand[self.significand_digits] = byte;
                        self.significand_digits += 1;
                    } else if (byte != '0') self.sticky = true;
                }
            }
            return .pending;
        }
        if (byte == '_') {
            if (!self.decimal_previous_digit) self.decimal_valid = false;
            self.decimal_previous_digit = false;
            self.float_valid = false;
            return .pending;
        }
        self.decimal_valid = false;
        if (!self.exponent_seen and byte == '.' and !self.dot_seen) {
            self.dot_seen = true;
            return .pending;
        }
        if (!self.exponent_seen and (byte == 'e' or byte == 'E')) {
            self.exponent_seen = true;
            return .pending;
        }
        if (self.exponent_seen and self.exponent_digits == 0 and !self.exponent_sign_seen and
            (byte == '+' or byte == '-'))
        {
            self.exponent_sign_seen = true;
            self.exponent_negative = byte == '-';
            return .pending;
        }
        self.float_valid = false;
        return .pending;
    }
};

pub const ScalarClass = enum {
    symbol,
    whitespace,
    separator,
    delimiter,
    terminator,
    dispatch,
};

/// Returns the class of `codepoint` in the scalar grammar. The reader and every
/// validated name type share this grammar. Token scanning treats dispatch
/// characters specially only at the start of a token, and symbol validation
/// rejects them at any position.
pub fn classifyScalar(codepoint: u21) ScalarClass {
    if (isWhitespace(codepoint)) return .whitespace;
    return switch (codepoint) {
        ',' => .separator,
        '(', ')', '[', ']', '{', '}', '"', '#' => .delimiter,
        ';', '|' => .terminator,
        '\'', '\\', '`' => .dispatch,
        else => .symbol,
    };
}

pub fn isTokenBoundary(codepoint: u21) bool {
    return switch (classifyScalar(codepoint)) {
        .whitespace, .separator, .delimiter => true,
        .symbol, .terminator, .dispatch => false,
    };
}

pub fn isWhitespace(codepoint: u21) bool {
    return switch (codepoint) {
        0x0009...0x000d,
        0x0020,
        0x0085,
        0x00a0,
        0x1680,
        0x2000...0x200a,
        0x2028,
        0x2029,
        0x202f,
        0x205f,
        0x3000,
        => true,
        else => false,
    };
}
