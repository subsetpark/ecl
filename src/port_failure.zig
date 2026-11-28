//! The final failure of a port operation: either allocation failure, or a
//! domain error with a bounded message.
/// Returns a failure type whose domain errors have kind `Kind`. Allocation
/// failure has its own tag, so it stays a runtime failure while the result
/// crosses threads, and it cannot be mistaken for a domain error symbol. A
/// message longer than 4096 bytes is truncated at a UTF-8 character boundary.
pub fn Failure(comptime Kind: type) type {
    return union(enum) {
        const Self = @This();
        out_of_memory,
        report: struct { kind: Kind, message: [4096]u8, len: u32 },

        pub fn init(kind: Kind, message: []const u8) Self {
            var length = @min(message.len, 4096);
            if (length < message.len) while (length != 0 and message[length] & 0xc0 == 0x80) {
                length -= 1;
            };
            // SAFETY: only the initialized prefix is exposed through len.
            var result: Self = .{ .report = .{ .kind = kind, .message = undefined, .len = @intCast(length) } };
            @memcpy(result.report.message[0..length], message[0..length]);
            return result;
        }
    };
}
