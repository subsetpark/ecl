//! The public interface of the reader. It re-exports the declarations of
//! `reader_cursor.zig`, which holds the only reader implementation.
const types = @import("reader_types.zig");
const implementation = @import("reader_cursor.zig");

pub const Value = types.Value;
pub const Span = types.Span;
pub const Diag = types.Diag;
pub const Error = types.Error;
pub const Incomplete = types.Incomplete;
pub const SpanTable = types.SpanTable;
pub const SourceSlice = types.SourceSlice;
pub const Parsed = types.Parsed;
pub const ReadResult = types.HostReadResult;
pub const ReadCursor = implementation.ReadCursor;
pub const ReadProgress = implementation.ReadProgress;

/// The source accumulated for a submission that the user has partly typed. It
/// is the only interface that reports the lexical context at a position inside
/// that source. A caller that needs to know whether a position is in a string,
/// a character literal, or a comment queries the reader's tokenizer through
/// this type, instead of scanning the source with a second scanner.
pub const PendingSubmission = implementation.PendingSubmission;

/// Whether `bytes` spells `@defm`, the module constructor. The operands of
/// `@defm` end with a literal module name.
fn isRegistrationWord(bytes: []const u8) bool {
    const std = @import("std");
    return std.mem.eql(u8, bytes, "@defm");
}

/// A scanner that finds module declarations among top-level forms that have
/// already been parsed. The caller passes each form to `feed` once, in source
/// order. The scanner finds a declaration only when a quoted symbol
/// immediately precedes `@defm`. It does not find declarations inside nested
/// quotations, and it does not find computed names. The scanner returns names
/// verbatim, including duplicates, because the consumer's schema validates
/// namespaces and exports. The scanner owns no values, evaluates nothing, and
/// does not descend into nested lists.
pub const DeclarationScan = struct {
    /// The interned name of the previous form when that form is a quoted
    /// symbol, and null otherwise. A registration's name is written as a
    /// quoted symbol immediately before `@defm`.
    previous_quoted: ?u32 = null,

    pub fn feed(self: *DeclarationScan, form: Value) ?u32 {
        const intern = @import("intern.zig");
        const value_module = @import("value.zig");
        const declared = self.previous_quoted;
        const quoted = form == .symbol and value_module.isQuotedLink(form.symbol.link);
        self.previous_quoted = if (quoted) form.symbol.name else null;
        if (form == .symbol and !quoted and isRegistrationWord(intern.get(form.symbol.name))) return declared;
        return null;
    }
};

/// Reads a whole source synchronously, by advancing a `ReadCursor` until the
/// read completes. Callers on the scheduler instead keep a `ReadCursor` and
/// advance it in bounded steps.
pub const read = implementation.read;
pub const readCode = implementation.readCode;
