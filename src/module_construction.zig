//! Module construction. This file relinks the body of a `@defm`, seals the
//! image that the body fills, and registers the sealed image.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const intern = @import("intern.zig");
const spans = @import("spans.zig");
const env = @import("env.zig");
const modules = @import("modules.zig");
const machine = @import("machine.zig");
const Header = value.ListHandle;
const Fiber = machine.Fiber;
const Construction = machine.Construction;
const MachineError = machine.MachineError;
const WorkProgress = machine.WorkProgress;

/// Starts the construction of a module for `@defm`. The caller must already
/// have validated `name`. The body runs against a new, empty image. When the
/// body finishes, the image is registered under `name` with `registrant`,
/// which is the set of module names that the unit running `@defm` may
/// register.
///
/// Ownership: the image takes its own reference to `doc`, and the caller
/// keeps its reference. This function takes ownership of `body_header` on
/// success and on failure.
pub fn begin(
    via: *Construction,
    name: intern.ModuleName,
    body_header: *Header,
    doc: ?*env.DocumentationString,
    registrant: modules.Registrant,
) MachineError!void {
    const fiber = via.fiber();
    var body = heap.Owned(*Header).init(body_header);
    defer body.deinit(fiber.releases, fiber.allocator);
    const registry = fiber.inherited.registry;
    const word = fiber.active_word;
    const identity = try fiber.environment.moduleRoot(name);
    var candidate = try registry.createImage(identity, registrant);
    errdefer candidate.deinit();
    if (doc) |document| candidate.document(document);
    // Every word in the body must refer to the module's root, so the body is
    // relinked. A specialized leaf holds no symbol and no nested list, so it
    // opens the boundary unchanged in this step. Any other body has a size
    // that the program determines, so relinking it is resumable scheduler
    // work. The driver holds the candidate image and the source body until
    // the relinked copy is finished and the boundary can open.
    if (body.borrow().kind() != .generic_spine)
        return via.openImageBoundary(&candidate, word, body.take());
    var cursor = heap.Owned(spans.SpanArchive.RelinkCursor).init(
        try fiber.archive.relinkCursor(body.take(), fiber.rootLinker(identity.id)),
    );
    defer cursor.deinit(fiber.releases, fiber.allocator);
    try via.startDriver(ConstructionDriver{
        .state = .init(.{ .relink = .{
            .image = .init(candidate.move()),
            .cursor = .init(cursor.take()),
        } }),
        .word = word,
    });
}

/// Advances one registration by one step. A refusal from the registry
/// becomes a language failure.
fn advanceRegistration(
    fiber: *Fiber,
    cursor: *modules.Registry.RegistrationCursor,
) MachineError!WorkProgress {
    return switch (cursor.advance() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReservedName => return fiber.fail(.domain, "module name `core` is reserved for the core qualifier"),
    }) {
        .pending => .stepped,
        .complete => .completed,
    };
}

/// The part of opening a module construction whose size the program
/// determines: relinking the body.
///
/// The work is proportional to what the program wrote, so it may not finish
/// within one scheduler step. Meanwhile, this driver holds the candidate
/// image and the source body in its fields. Therefore, if the fiber is
/// abandoned at any point, the driver's fields release both, and nothing is
/// published.
const ConstructionDriver = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .fields;
    const State = union(enum) {
        /// The relink cursor owns the source body. The candidate image waits
        /// for the relinked copy that it will run.
        relink: struct {
            image: heap.Owned(modules.OwnedImage),
            cursor: heap.Owned(spans.SpanArchive.RelinkCursor),
        },
        /// The boundary is open. The next step checks for completion.
        opened,

        pub fn deinit(
            self: *State,
            releases: *heap.ReleaseDomain,
            allocator: std.mem.Allocator,
        ) void {
            switch (self.*) {
                .relink => |*relink| {
                    relink.cursor.deinit(releases, allocator);
                    relink.image.deinit(releases, allocator);
                },
                .opened => {},
            }
            self.* = undefined;
        }
    };

    state: heap.Owned(State),
    /// The word that started the construction. The driver stores it because
    /// the boundary opens in a later step than the step that dispatched the
    /// word.
    word: intern.TraceWord,

    pub fn advance(via: *Construction, self: *ConstructionDriver) MachineError!WorkProgress {
        const fiber = via.fiber();
        switch (self.state.borrowMut().*) {
            .relink => |*relink| {
                const progress = try relink.cursor.borrowMut().advance(fiber.workBudget());
                const copy = switch (progress) {
                    .pending => return .stepped,
                    .complete => |header| header,
                };
                relink.cursor.deinit(fiber.releases, fiber.allocator);
                // `openImageBoundary` takes ownership of the copy on success
                // and on failure. It takes ownership of the image only once the
                // boundary holds it, so on failure the image stays here and the
                // state's `deinit` releases it.
                try via.openImageBoundary(relink.image.borrowMut(), self.word, copy);
                relink.image.deinit(fiber.releases, fiber.allocator);
                self.state.borrowMut().* = .opened;
                return .stepped;
            },
            .opened => {
                try fiber.pollCancellableCompletion();
                return .completed;
            },
        }
    }
};

/// Starts sealing the module whose construction boundary is the top frame,
/// after its body has run. The boundary closes and passes its image to the
/// sealing driver. A module body defines words and keeps no state. Therefore,
/// if the body left values on the operand stack above the boundary's floor,
/// closing the boundary fails before anything is sealed.
pub fn startSeal(via: *Construction) MachineError!void {
    var image = try via.closeBoundary();
    const group = image.groupCursor();
    try via.startDriver(ModuleSealDriver{ .image = .init(image.move()), .phase = .init(.{ .group = group }) });
}

/// Turns a module's staged names into its directory, warns about the core
/// words that the directory shadows, and passes the sealed image to
/// registration. The image owns every staged definition, so after a failure
/// the image is the only thing that this driver must release.
const ModuleSealDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    // Fields are released from last to first, because the phase holds a
    // borrowed pointer into the image.
    image: heap.Owned(modules.OwnedImage),
    phase: heap.Owned(Phase),

    const Phase = union(enum) {
        group: modules.GroupCursor,
        shadows: env.NameMap.RawEntryCursor,

        pub fn deinit(self: *Phase) void {
            switch (self.*) {
                .group => |*cursor| cursor.deinit(),
                .shadows => {},
            }
            self.* = undefined;
        }
    };

    pub fn advance(via: *Construction, self: *ModuleSealDriver) MachineError!WorkProgress {
        const fiber = via.fiber();
        const work = fiber.workBudget();
        while (work.spend()) switch (self.phase.borrowMut().*) {
            .group => |*cursor| switch (cursor.advance() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Duplicate => return fiber.failFmt(
                    .domain,
                    "the name `{s}` is introduced more than once in this module",
                    .{intern.get(intern.bindingId(cursor.duplicate.?))},
                ),
            }) {
                .pending => {},
                .complete => {
                    cursor.deinit();
                    self.phase.borrowMut().* = .{ .shadows = self.image.borrowMut().entries() };
                },
            },
            .shadows => |*entries| switch (entries.advance()) {
                .pending => {},
                .item => |entry| {
                    const owned = self.image.borrowMut();
                    // A standard-library module shadows core words
                    // deliberately, so it gets no warning.
                    if (owned.registrant() != .standard_library)
                        fiber.warnCoreShadowing(entry.key, owned.moduleName());
                },
                .complete => {
                    var built = self.image.take();
                    fiber.retireDriver(self);
                    var sealed = heap.Owned(modules.SealedImage).init(built.seal());
                    errdefer sealed.deinit(fiber.releases, fiber.allocator);
                    const driver = try fiber.allocator.create(ModuleCompletionDriver);
                    // From here, the cursor owns the sealed image. Nothing
                    // after this point can fail.
                    driver.* = .{
                        .cursor = .init(fiber.inherited.registry.registrationCursor(sealed.take())),
                    };
                    via.adoptDriver(driver);
                    return .detached;
                },
            },
        };
        return .stepped;
    }
};

/// Registers a sealed image with the registry, as resumable work.
const ModuleCompletionDriver = struct {
    pub const address_stable_driver = {};
    pub const ownership: heap.DriverOwnership = .fields;
    cursor: heap.Owned(modules.Registry.RegistrationCursor),

    pub fn advance(fiber: *Fiber, self: *ModuleCompletionDriver) MachineError!WorkProgress {
        return advanceRegistration(fiber, self.cursor.borrowMut());
    }
};
