//! The host primitive for the `error` module, which imports it. `valid?`
//! checks the same error-dict schema that `raise` enforces, so the two cannot
//! disagree about what an error is.
const env = @import("../env.zig");
const prims = @import("../prims.zig");

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\Host primitive for the `error` module: the error-dict schema that `raise` enforces.
;

pub const words = [_]env.BuiltinWord{
    .{
        .name = "valid?",
        .effect = "value -- bool",
        .doc = "Return 1 when a value satisfies the error dictionary schema that `raise` enforces: a required symbol `` `kind `` and well-typed optional `` `msg ``, `` `word ``, `` `trace ``, and `` `data `` fields. Extra fields are allowed.",
        .primitive = prims.errorValid,
    },
};
