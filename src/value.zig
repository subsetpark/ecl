//! The layouts of values and of heap object headers. Other code relies on
//! these layouts, so they change only by a deliberate design decision.

const std = @import("std");

pub const Tag = enum(u8) {
    int,
    float,
    char,
    symbol,
    list,
    dict,
    task,
    port,
    address,
};

/// The storage representation of a heap object. The representation is fixed
/// when the object is constructed. Adding a member is a design decision,
/// because every dispatch site switches exhaustively over these members.
pub const HeapKind = enum(u8) {
    generic_spine,
    leaf_u8,
    leaf_i64,
    leaf_f64,
    leaf_char1,
    leaf_char2,
    leaf_char4,
    dict,
    task,
    port,
    address,
};

/// The header of a heap object. Its layout is deliberately opaque outside
/// heap.zig. Code outside heap.zig can read only the object's identity and
/// read-only metadata. To construct or modify an object, code needs a
/// capability that heap.zig issues.
pub const Header = opaque {
    pub fn kind(self: *const Header) HeapKind {
        return @import("heap.zig").kind(self);
    }

    pub fn length(self: *const Header) u64 {
        return @import("heap.zig").length(self);
    }
};

/// A handle to a heap list. Each kind of heap value has its own handle type.
/// The handle types have the same representation, but code cannot convert
/// one into another except through heap.zig, which is the only code that
/// creates these handles or converts them back to headers.
pub const ListHandle = opaque {
    pub fn kind(self: *ListHandle) HeapKind {
        return @import("heap.zig").listKind(self);
    }

    pub fn length(self: *ListHandle) u64 {
        return @import("heap.zig").listLength(self);
    }
};

pub const DictHandle = opaque {
    pub fn length(self: *DictHandle) u64 {
        return @import("heap.zig").dictLength(self);
    }
};

pub const TaskHandle = opaque {};

/// The role of a port. All roles have the language's opaque `'port` type.
/// Only a resource or an exchange is a member of a task scope; ports with the
/// other roles are used without task scope membership.
pub const PortVariant = enum {
    factory,
    operation_selector,
    endpoint_selector,
    resource,
    exchange,
    endpoint,
};

/// A handle to a port. A port has identity. Its role, its backend data, and
/// its lifecycle are visible only inside the runtime, so ECL code never
/// receives a file descriptor or a process id.
pub const PortHandle = opaque {};

/// A handle to a task's mailbox. An address gives access to the mailbox and
/// to nothing else. For this reason an address may be sent to places where a
/// task handle may not be sent.
pub const AddressHandle = opaque {};

/// The three lists that store a dict. This type is declared here, next to
/// `Header`, so that equality can read dicts without importing the dict
/// operations, which would create an import cycle.
pub const DictPayload = struct {
    keys: *ListHandle,
    vals: *ListHandle,
    hashes: *ListHandle,
};

/// A symbol: its interned name and its link. The link is set by the reader,
/// or by `symbol`, `intern`, or `qualify` for the activation that built the
/// symbol, and it refers to the name's place in the root where the symbol
/// was written.
///
/// The link is stored in the symbol, not in the enclosing quotation, because
/// each word occurrence is resolved separately when its list runs. This is
/// what makes splicing work: `cat` copies `Value`s, so each occurrence keeps
/// the link it was given.
///
/// The link affects only resolution and is never part of the symbol's
/// identity. Equality, hashing, and printing ignore it. The link adds no
/// size, because `Value` is fixed at 16 bytes and the name uses only four of
/// its eight payload bytes.
pub const Symbol = struct {
    name: u32,
    /// The link, as a bare integer. It holds an `env.CellId`, a locals
    /// operand, or zero, and it may also have `quote_flag` set. It is untyped
    /// here so that `value.zig` does not depend on the environment. Zero
    /// marks a symbol that the interpreter built for its own use, and such a
    /// symbol resolves in core when it runs.
    link: u32 = 0,
};

/// The bit of a link that marks a quoted occurrence. The reader sets it for
/// `` `x ``. When a quoted occurrence runs, it pushes its symbol with the
/// link but without the flag, which is the same value that `(x) first`
/// pushes. Like the rest of the link, the flag is not part of the symbol's
/// identity, so the occurrence is still the symbol `x` as data. The flag is
/// declared here, not in `env`, so that the reader can set it without
/// depending on the environment. Cell ids and locals operands are always
/// smaller than this bit, and `env.local_operand_flag` is a higher bit, so no
/// other part of a link uses it.
pub const quote_flag: u32 = 1 << 29;

/// Whether an occurrence's link marks it as quoted. No other part of a link
/// uses this bit: cell ids and locals operands are smaller than it, and the
/// locals flag is a higher bit.
pub fn isQuotedLink(link: u32) bool {
    return link & quote_flag != 0;
}

/// Returns the list element that a stack value becomes when a word stores it
/// at run time. Every value except a symbol pushes itself when the list
/// runs. A bare symbol would run as a word, so it is stored as a quoted
/// occurrence with its link unchanged, and the list then pushes the symbol.
///
/// This is the only rule that makes a runtime value into data wherever it is
/// stored. `cons`, the collecting combinators, every dict entry, and every
/// list that native code builds for itself (`exports`, an error's `trace`,
/// `json.parse`) apply it. Copies between lists (`cat`, `rest`, `reverse`,
/// and so on) keep each occurrence as it was written. Code is written or
/// parsed instead, and `effect` returns an annotation as it was written. To
/// run a symbol that a list pushes, a program uses `execute`.
pub fn datum(item: Value) Value {
    return switch (item) {
        .symbol => |word| .{ .symbol = .{ .name = word.name, .link = word.link | quote_flag } },
        else => item,
    };
}

pub const Value = union(Tag) {
    int: i64,
    float: f64,
    char: u32,
    symbol: Symbol,
    list: *ListHandle,
    dict: *DictHandle,
    task: *TaskHandle,
    port: *PortHandle,
    address: *AddressHandle,

    pub fn tag(self: Value) Tag {
        return std.meta.activeTag(self);
    }

    pub fn heapHeader(self: Value) ?*Header {
        return switch (self) {
            .int, .float, .char, .symbol => null,
            .list => |header| @import("heap.zig").headerFromList(header),
            .dict => |header| @import("heap.zig").headerFromDict(header),
            .task => |header| @import("heap.zig").headerFromTask(header),
            .port => |header| @import("heap.zig").headerFromPort(header),
            .address => |header| @import("heap.zig").headerFromAddress(header),
        };
    }

    pub fn isNumber(self: Value) bool {
        return self == .int or self == .float;
    }

    /// Whether the value is a string: a list stored as a char leaf of any
    /// width.
    pub fn isString(self: Value) bool {
        if (self != .list) return false;
        return switch (self.list.kind()) {
            .leaf_char1, .leaf_char2, .leaf_char4 => true,
            .generic_spine, .leaf_u8, .leaf_i64, .leaf_f64, .dict, .task, .port, .address => false,
        };
    }
};

/// Returns `codepoint` as a Unicode scalar value, or null if it is not one.
/// A Unicode scalar value is a codepoint that UTF-8 can encode: at most
/// 0x10FFFF, and not a surrogate. Every operation that produces a char
/// checks its integer through this function.
pub fn unicodeScalar(codepoint: u64) ?u21 {
    if (codepoint > 0x10ffff or (codepoint >= 0xd800 and codepoint <= 0xdfff)) return null;
    return @intCast(codepoint);
}

comptime {
    if (@sizeOf(Value) != 16) @compileError("Value must remain exactly 16 bytes");
    if (@typeInfo(HeapKind).@"enum".field_names.len != 11)
        @compileError("HeapKind dispatch count changed; update every exhaustive representation switch");
}
