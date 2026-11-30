//! Looks up modules by name. This file finds the embedded standard-library
//! module that reserves a module name, and it defines a registry lookup that
//! holds the view it reads.
const heap = @import("heap.zig");
const intern = @import("intern.zig");
const modules = @import("modules.zig");
const poll_api = @import("poll.zig");
const stdlib = @import("stdlib.zig");

/// Returns the embedded standard-library module whose name is `name`, or null
/// if there is none. A lookup by module name checks this before it checks the
/// registry.
pub fn embeddedLibrary(name: intern.ModuleName) ?stdlib.Entry {
    return stdlib.find(intern.get(intern.moduleId(name)));
}

/// A lookup by module name that holds the view it reads. A primitive uses it
/// when no view from a resolution is available to it.
pub const HeldModuleLookup = struct {
    view: modules.View,
    cursor: modules.ModuleCursor,
    pub const owned_disposal: heap.OwnedDisposal = .deinit;

    /// Advances the lookup by one bounded step. The generation it completes
    /// with is borrowed from `view`, so it is valid only while `view` is held.
    /// The caller may take `view` out of this lookup before it releases the
    /// rest.
    pub fn advance(self: *HeldModuleLookup) poll_api.Progress(?modules.Generation) {
        return self.cursor.advance();
    }

    pub fn deinit(self: *HeldModuleLookup) void {
        self.view.deinit();
        self.* = undefined;
    }
};
