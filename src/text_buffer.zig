//! Growable byte storage whose one mutating operation copies its input before
//! it changes the storage.
//!
//! The line editor's edit buffer and the reader's pending submission both
//! return a slice of the bytes they hold, and both grow those bytes. A caller can
//! therefore pass a slice of the storage back into a mutation, and a naive
//! mutation would free that slice while it copies from it. Every container
//! that stores bytes is built on `TextBuffer`, so this is the only code that
//! must handle that case.
const std = @import("std");

/// The largest concatenation, in bytes, that `splice` stages without
/// allocating. Common edits fit: a keystroke, one scalar, a transposed pair of
/// scalars, or a line's trailing newline.
const inline_capacity = 16;

pub const TextBuffer = struct {
    allocator: std.mem.Allocator,
    storage: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) TextBuffer {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *TextBuffer) void {
        self.storage.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn items(self: *const TextBuffer) []const u8 {
        return self.storage.items;
    }
    pub fn len(self: *const TextBuffer) usize {
        return self.storage.items.len;
    }

    /// Removes the range `items()[start..end]`, which must exist. This function
    /// cannot fail, because shortening the storage neither copies caller bytes
    /// nor grows the allocation.
    pub fn remove(self: *TextBuffer, start: usize, end: usize) void {
        if (start > end or end > self.storage.items.len) @panic("invalid text removal range");
        self.storage.replaceRangeAssumeCapacity(start, end - start, &.{});
    }

    /// Replaces `items()[start..end]` with the concatenation of `sources`.
    ///
    /// Every source is copied before the storage is touched, so a source may
    /// be a slice of the very bytes being replaced. Capacity for the result is
    /// reserved before anything is written, so a failure leaves the buffer
    /// exactly as it was rather than half-updated.
    pub fn splice(
        self: *TextBuffer,
        start: usize,
        end: usize,
        sources: []const []const u8,
    ) error{OutOfMemory}!void {
        var total: usize = 0;
        for (sources) |source| total += source.len;
        var inline_storage: [inline_capacity]u8 = undefined;
        const staged = if (total <= inline_capacity)
            inline_storage[0..total]
        else
            try self.allocator.alloc(u8, total);
        defer if (total > inline_capacity) self.allocator.free(staged);
        var offset: usize = 0;
        for (sources) |source| {
            @memcpy(staged[offset..][0..source.len], source);
            offset += source.len;
        }
        try self.storage.ensureTotalCapacity(
            self.allocator,
            self.storage.items.len - (end - start) + total,
        );
        self.storage.replaceRangeAssumeCapacity(start, end - start, staged);
    }
    pub fn takeOwned(self: *TextBuffer) error{OutOfMemory}![]u8 {
        return self.storage.toOwnedSlice(self.allocator);
    }
};
