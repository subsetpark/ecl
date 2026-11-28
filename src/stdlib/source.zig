//! Inspection of the declarations in ECL source, without evaluating the
//! source. The inspection uses the same discovery rule as the reader.
const env = @import("../env.zig");
const heap = @import("../heap.zig");
const list = @import("../list.zig");
const machine = @import("../machine.zig");
const reader = @import("../reader.zig");
const value = @import("../value.zig");
const Value = value.Value;

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\Inert inspection of ECL source: what a source declares, found by the reader's discovery rule
    \\without evaluating it.
;

pub const words = [_]env.BuiltinWord{.{
    .name = "declarations",
    .effect = "quotation -- list",
    .doc = "Inspect parsed source without executing it, and return the symbols that immediately precede top-level `@defm` words, in source order. Duplicate names are kept, and each name is reported as it is spelled, without checking the namespace or export rules. Computed names, and declarations inside quotations, lists, dictionaries, strings, or comments, are ignored.",
    .primitive = declarations,
}};

fn declarations(fiber: *machine.Fiber) machine.MachineError!void {
    var forms = try fiber.popQuotation();
    defer forms.deinit();
    try fiber.startDriver(DeclarationsDriver{ .forms = .init(forms.take()) });
}

const DeclarationsDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    forms: heap.Owned(Value),
    scan: reader.DeclarationScan = .{},
    index: usize = 0,
    count: usize = 0,
    // The counting pass determines the allocation size before materialization.
    output: ?heap.Owned(heap.OwnedValueBuffer) = null,

    pub fn advance(fiber: *machine.Fiber, self: *DeclarationsDriver) machine.MachineError!machine.WorkProgress {
        const forms = self.forms.borrow();
        const end = self.index + fiber.workBudget().take(forms.list.length() - self.index);
        while (self.index < end) : (self.index += 1) {
            if (self.scan.feed(list.atUnchecked(forms, self.index))) |name| {
                if (self.output) |*output| {
                    output.borrowMut().appendBorrowed(value.datum(.{ .symbol = .{ .name = name } }));
                } else self.count += 1;
            }
        }
        if (self.index != forms.list.length()) return .stepped;
        if (self.output) |*output| {
            const result = output.borrowMut().takeList();
            self.output = null;
            return .{ .output = result };
        }
        self.output = .init(try .init(fiber.releases, self.count));
        self.index = 0;
        self.scan = .{};
        return .stepped;
    }
};
