//! Resumable text conversions for the traversals that kernels run. Each
//! conversion charges its work to the caller's work budget, so it can stop
//! when the budget runs out and continue on a later call.

const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const poll = @import("poll.zig");

const Value = value.Value;

pub const MaterializeResult = poll.Progress(Value);

pub const Utf8MaterializeResult = poll.Progress(Value);

/// A resumable UTF-8 decoder that builds a list of exactly the right size.
/// The first pass computes the codepoint count and the leaf width that holds
/// every codepoint. The second pass fills a list with that representation.
pub const Utf8Materializer = struct {
    pub const owned_disposal: heap.OwnedDisposal = .retire;

    allocator: std.mem.Allocator,
    bytes: []const u8,
    phase: enum { scan, fill, complete } = .scan,
    byte_index: usize = 0,
    value_index: usize = 0,
    count: usize = 0,
    max_codepoint: u32 = 0,
    builder: ?heap.AnyListBuilder = null,

    pub fn init(allocator: std.mem.Allocator, bytes: []const u8) Utf8Materializer {
        return .{ .allocator = allocator, .bytes = bytes };
    }

    pub fn deinit(self: *Utf8Materializer) void {
        std.debug.assert(self.builder == null);
        self.* = undefined;
    }
    pub fn retire(self: *Utf8Materializer, releases: *heap.ReleaseDomain) void {
        if (self.builder) |*builder| builder.retirePartial(releases);
    }

    /// Decodes as much input as the budget allows. Each pass charges one unit
    /// per input byte, one block at a time. Within a block, an ASCII run is
    /// counted or copied as a whole, and only the bytes that begin a multibyte
    /// sequence go through the decoder. A sequence that crosses the end of a
    /// block is decoded together with that block.
    pub fn advance(
        self: *Utf8Materializer,
        work: *poll.WorkBudget,
    ) (error{OutOfMemory} || error{InvalidUtf8})!Utf8MaterializeResult {
        std.debug.assert(self.phase != .complete);
        while (true) {
            switch (self.phase) {
                .scan => {
                    if (self.byte_index == self.bytes.len) {
                        try self.beginFill();
                        continue;
                    }
                    const granted = work.take(self.bytes.len - self.byte_index);
                    if (granted == 0) return .pending;
                    const end = self.byte_index + granted;
                    while (self.byte_index < end) {
                        const ascii = asciiPrefix(self.bytes[self.byte_index..end]);
                        self.count += ascii;
                        self.byte_index += ascii;
                        if (self.byte_index == end) break;
                        const codepoint = try decodeUtf8Codepoint(self.bytes, &self.byte_index);
                        self.max_codepoint = @max(self.max_codepoint, codepoint);
                        self.count += 1;
                    }
                },
                .fill => {
                    if (self.byte_index == self.bytes.len) return self.finish();
                    const granted = work.take(self.bytes.len - self.byte_index);
                    if (granted == 0) return .pending;
                    const end = self.byte_index + granted;
                    while (self.byte_index < end) {
                        const ascii = asciiPrefix(self.bytes[self.byte_index..end]);
                        self.builder.?.writeAscii(self.value_index, self.bytes[self.byte_index..][0..ascii]);
                        self.value_index += ascii;
                        self.byte_index += ascii;
                        if (self.byte_index == end) break;
                        const codepoint = try decodeUtf8Codepoint(self.bytes, &self.byte_index);
                        self.builder.?.writeCodepoint(self.value_index, codepoint);
                        self.value_index += 1;
                    }
                },
                .complete => unreachable,
            }
        }
    }

    fn beginFill(self: *Utf8Materializer) error{OutOfMemory}!void {
        const kind: value.HeapKind = if (self.max_codepoint <= std.math.maxInt(u8))
            .leaf_char1
        else if (self.max_codepoint <= std.math.maxInt(u16))
            .leaf_char2
        else
            .leaf_char4;
        self.builder = try .init(self.allocator, kind, self.count, initialCapacity(self.count));
        self.phase = .fill;
        self.byte_index = 0;
    }

    fn finish(self: *Utf8Materializer) Utf8MaterializeResult {
        const header = self.builder.?.finish();
        self.builder = null;
        self.phase = .complete;
        return .{ .complete = .{ .list = header } };
    }
};

fn ChunkedMaterializer(
    comptime Source: type,
    comptime Builder: type,
    comptime Context: type,
    comptime Ops: type,
) type {
    return struct {
        const Self = @This();
        pub const owned_disposal: heap.OwnedDisposal = .retire;
        allocator: std.mem.Allocator,
        source: []const Source,
        context: Context,
        builder: ?Builder = null,
        index: usize = 0,
        complete: bool = false,

        pub fn init(allocator: std.mem.Allocator, source: []const Source, context: Context) Self {
            return .{ .allocator = allocator, .source = source, .context = context };
        }
        pub fn deinit(self: *Self) void {
            std.debug.assert(self.builder == null);
            self.* = undefined;
        }
        pub fn retire(self: *Self, releases: *heap.ReleaseDomain) void {
            if (self.builder) |*builder| builder.retirePartial(releases);
        }
        pub fn advance(self: *Self, work: *poll.WorkBudget) error{OutOfMemory}!MaterializeResult {
            std.debug.assert(!self.complete);
            if (self.builder == null)
                self.builder = try Ops.begin(self.allocator, self.source, self.context);
            const end = self.index + work.take(self.source.len - self.index);
            Ops.fill(&self.builder.?, self.source, &self.index, end);
            if (self.index != self.source.len) return .pending;
            const result = Ops.finish(&self.builder.?);
            self.builder = null;
            self.complete = true;
            return .{ .complete = result };
        }
    };
}

const ByteStringOps = struct {
    fn begin(
        allocator: std.mem.Allocator,
        source: []const u8,
        _: void,
    ) error{OutOfMemory}!heap.ListBuilder(.leaf_char1) {
        return .init(allocator, source.len, initialCapacity(source.len));
    }
    fn fill(
        builder: *heap.ListBuilder(.leaf_char1),
        source: []const u8,
        index: *usize,
        end: usize,
    ) void {
        @memcpy(builder.items()[index.*..end], source[index.*..end]);
        index.* = end;
    }
    fn finish(builder: *heap.ListBuilder(.leaf_char1)) Value {
        return .{ .list = builder.finish() };
    }
};

const ByteStringChunked = ChunkedMaterializer(
    u8,
    heap.ListBuilder(.leaf_char1),
    void,
    ByteStringOps,
);
pub const ByteStringMaterializer = struct {
    pub const owned_disposal: heap.OwnedDisposal = .retire;

    inner: ByteStringChunked,
    pub fn init(allocator: std.mem.Allocator, source: []const u8) ByteStringMaterializer {
        return .{ .inner = .init(allocator, source, {}) };
    }
    pub fn deinit(self: *ByteStringMaterializer) void {
        self.inner.deinit();
        self.* = undefined;
    }
    pub fn retire(self: *ByteStringMaterializer, releases: *heap.ReleaseDomain) void {
        self.inner.retire(releases);
    }
    pub fn advance(self: *ByteStringMaterializer, work: *poll.WorkBudget) error{OutOfMemory}!MaterializeResult {
        return self.inner.advance(work);
    }
};

/// A resumable form of the language's text convention. Valid UTF-8 is decoded
/// to Unicode scalar values. When the bytes are not valid UTF-8, the
/// materializer starts again and maps each byte to one character.
pub const TextMaterializer = struct {
    pub const owned_disposal: heap.OwnedDisposal = .retire;

    allocator: std.mem.Allocator,
    bytes: []const u8,
    state: union(enum) {
        utf8: Utf8Materializer,
        raw: ByteStringMaterializer,
    },

    pub fn init(allocator: std.mem.Allocator, bytes: []const u8) TextMaterializer {
        return .{
            .allocator = allocator,
            .bytes = bytes,
            .state = .{ .utf8 = .init(allocator, bytes) },
        };
    }
    pub fn deinit(self: *TextMaterializer) void {
        switch (self.state) {
            inline else => |*materializer| materializer.deinit(),
        }
        self.* = undefined;
    }
    pub fn retire(self: *TextMaterializer, releases: *heap.ReleaseDomain) void {
        switch (self.state) {
            inline else => |*materializer| materializer.retire(releases),
        }
    }
    pub fn advance(self: *TextMaterializer, work: *poll.WorkBudget) error{OutOfMemory}!Utf8MaterializeResult {
        switch (self.state) {
            .utf8 => |*materializer| return materializer.advance(work) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidUtf8 => {
                    materializer.deinit();
                    self.state = .{ .raw = .init(self.allocator, self.bytes) };
                    return self.state.raw.advance(work);
                },
            },
            .raw => |*materializer| return materializer.advance(work),
        }
    }
};

pub const StringEncodeResult = poll.Progress([]u8);

/// An exact byte view of an ordinary ECL integer list. A packed byte leaf is
/// borrowed through a retained typed reader. Any other list representation
/// that holds the same values is copied into an owned, validated buffer. As a
/// result, a consumer never depends on the representation that produced the
/// bytes.
pub const ByteVector = union(enum) {
    borrowed: heap.LeafReader(.leaf_u8),
    allocated: []u8,

    pub const owned_disposal: heap.OwnedDisposal = .retire;

    pub fn bytes(self: *const ByteVector) []const u8 {
        return switch (self.*) {
            .borrowed => |*reader| reader.slice(),
            .allocated => |bytes_value| bytes_value,
        };
    }

    pub fn retire(
        self: *ByteVector,
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
    ) void {
        switch (self.*) {
            .borrowed => |*reader| reader.release(releases),
            .allocated => |bytes_value| allocator.free(bytes_value),
        }
        // SAFETY: The switch above has released the union's active resource.
        // Setting the value to undefined prevents an accidental second
        // disposal through it.
        self.* = undefined;
    }
};

pub const ByteVectorEncodeResult = poll.Progress(ByteVector);

/// A resumable converter that validates an ordinary integer list as bytes. A
/// packed byte list completes without allocation. Every other representation
/// is checked and copied one item per charged step.
pub const ByteVectorEncoder = struct {
    pub const owned_disposal: heap.OwnedDisposal = .deinit;

    allocator: std.mem.Allocator,
    source: Value,
    index: usize = 0,
    output: ?[]u8 = null,
    invalid_index: ?usize = null,
    complete: bool = false,

    pub fn init(allocator: std.mem.Allocator, source: Value) ByteVectorEncoder {
        std.debug.assert(source == .list);
        return .{ .allocator = allocator, .source = source };
    }

    pub fn deinit(self: *ByteVectorEncoder) void {
        if (self.output) |output| self.allocator.free(output);
        self.* = undefined;
    }

    pub fn advance(
        self: *ByteVectorEncoder,
        work: *poll.WorkBudget,
    ) (error{OutOfMemory} || error{InvalidByte})!ByteVectorEncodeResult {
        std.debug.assert(!self.complete);
        if (self.source.list.kind() == .leaf_u8) {
            self.complete = true;
            return .{ .complete = .{
                .borrowed = heap.LeafReader(.leaf_u8).acquire(self.source.list),
            } };
        }
        const count: usize = @intCast(self.source.list.length());
        if (self.output == null) self.output = try self.allocator.alloc(u8, count);
        const end = self.index + work.take(count - self.index);
        while (self.index != end) : (self.index += 1) {
            const item = list.atUnchecked(self.source, self.index);
            if (item != .int or item.int < 0 or item.int > std.math.maxInt(u8)) {
                self.invalid_index = self.index;
                return error.InvalidByte;
            }
            self.output.?[self.index] = @intCast(item.int);
        }
        if (self.index != count) return .pending;
        const output = self.output.?;
        self.output = null;
        self.complete = true;
        return .{ .complete = .{ .allocated = output } };
    }
};

/// A resumable UTF-8 encoder for language strings that allocates a buffer of
/// exactly the right size. The first pass counts the bytes and validates the
/// scalar values, and the second pass writes the bytes. Each codepoint of each
/// pass takes one unit from the caller's work budget, and moving from one pass
/// to the next takes nothing. On completion, the buffer moves to the caller.
/// `deinit` frees an unfinished buffer.
pub const StringEncoder = struct {
    allocator: std.mem.Allocator,
    string: Value,
    phase: enum { count, fill, complete } = .count,
    index: usize = 0,
    byte_count: usize = 0,
    output: ?[]u8 = null,
    written: usize = 0,

    pub fn init(allocator: std.mem.Allocator, string: Value) StringEncoder {
        std.debug.assert(string.isString());
        return .{ .allocator = allocator, .string = string };
    }

    pub fn deinit(self: *StringEncoder) void {
        if (self.output) |output| self.allocator.free(output);
        self.* = undefined;
    }

    pub fn advance(
        self: *StringEncoder,
        work: *poll.WorkBudget,
    ) (error{OutOfMemory} || error{InvalidCodepoint})!StringEncodeResult {
        return self.advanceLimited(work, std.math.maxInt(usize)) catch |err| switch (err) {
            error.Overflow => error.OutOfMemory,
            else => |failure| failure,
        };
    }

    /// Encodes as much of the string as the budget allows, and fails with
    /// `error.Overflow` when the byte count exceeds `limit`. Each pass charges
    /// one unit per character, one block at a time. When the string stores one
    /// byte per character, its ASCII runs are counted or copied as a whole.
    /// Every other character is encoded separately.
    pub fn advanceLimited(self: *StringEncoder, work: *poll.WorkBudget, limit: usize) (error{ OutOfMemory, InvalidCodepoint, Overflow })!StringEncodeResult {
        std.debug.assert(self.phase != .complete);
        if (self.byte_count > limit) return error.Overflow;
        const count: usize = @intCast(self.string.list.length());
        const narrow: ?[]const u8 = if (self.string.list.kind() == .leaf_char1) heap.chars8(self.string.list)[0..count] else null;
        while (self.index != count) {
            const granted = work.take(count - self.index);
            if (granted == 0) return .pending;
            const end = self.index + granted;
            while (self.index != end) {
                if (narrow) |chars| {
                    const ascii = asciiPrefix(chars[self.index..end]);
                    if (ascii != 0) {
                        switch (self.phase) {
                            .count => {
                                if (ascii > limit - self.byte_count) return error.Overflow;
                                self.byte_count += ascii;
                            },
                            .fill => {
                                @memcpy(self.output.?[self.written..][0..ascii], chars[self.index..][0..ascii]);
                                self.written += ascii;
                            },
                            .complete => unreachable,
                        }
                        self.index += ascii;
                        continue;
                    }
                }
                const codepoint = list.atUnchecked(self.string, self.index).char;
                var encoded: [4]u8 = undefined;
                const encoded_len = std.unicode.utf8Encode(
                    value.unicodeScalar(codepoint) orelse return error.InvalidCodepoint,
                    &encoded,
                ) catch
                    return error.InvalidCodepoint;
                switch (self.phase) {
                    .count => {
                        if (encoded_len > limit - self.byte_count) return error.Overflow;
                        self.byte_count += encoded_len;
                    },
                    .fill => {
                        @memcpy(self.output.?[self.written..][0..encoded_len], encoded[0..encoded_len]);
                        self.written += encoded_len;
                    },
                    .complete => unreachable,
                }
                self.index += 1;
            }
        }
        switch (self.phase) {
            .count => {
                self.output = try self.allocator.alloc(u8, self.byte_count);
                self.phase = .fill;
                self.index = 0;
                return self.advanceLimited(work, limit);
            },
            .fill => {
                std.debug.assert(self.written == self.output.?.len);
                const output = self.output.?;
                self.output = null;
                self.phase = .complete;
                return .{ .complete = output };
            },
            .complete => unreachable,
        }
    }
};

/// Returns the length of the ASCII run at the start of `bytes`, which is the
/// number of bytes before the first byte at or above 0x80. The function tests
/// sixteen bytes at a time.
pub fn asciiPrefix(bytes: []const u8) usize {
    const lanes = 16;
    const Lane = @Vector(lanes, u8);
    var index: usize = 0;
    while (bytes.len - index >= lanes) : (index += lanes) {
        const lane: Lane = bytes[index..][0..lanes].*;
        if (@reduce(.Max, lane) >= 0x80) break;
    }
    while (index != bytes.len and bytes[index] < 0x80) index += 1;
    return index;
}

test "asciiPrefix finds the first non-ASCII byte across lane boundaries" {
    try std.testing.expectEqual(@as(usize, 0), asciiPrefix(""));
    try std.testing.expectEqual(@as(usize, 3), asciiPrefix("abc"));
    try std.testing.expectEqual(@as(usize, 0), asciiPrefix("\xc3\xa9a"));
    var buffer: [40]u8 = @splat('a');
    try std.testing.expectEqual(@as(usize, 40), asciiPrefix(&buffer));
    buffer[17] = 0x80;
    try std.testing.expectEqual(@as(usize, 17), asciiPrefix(&buffer));
    buffer[17] = 'b';
    buffer[39] = 0xff;
    try std.testing.expectEqual(@as(usize, 39), asciiPrefix(&buffer));
}

pub fn decodeUtf8Codepoint(bytes: []const u8, index: *usize) error{InvalidUtf8}!u32 {
    const length = std.unicode.utf8ByteSequenceLength(bytes[index.*]) catch
        return error.InvalidUtf8;
    if (length > bytes.len - index.*) return error.InvalidUtf8;
    const codepoint = std.unicode.utf8Decode(bytes[index.*..][0..length]) catch
        return error.InvalidUtf8;
    index.* += length;
    return codepoint;
}

fn initialCapacity(used: usize) usize {
    var result: usize = 4;
    while (result < @max(used, 1)) result = std.math.mul(usize, result, 2) catch return used;
    return result;
}
