//! The definition words, their annotations, and the reflection words that
//! read a binding's metadata.
const std = @import("std");
const value = @import("value.zig");
const poll = @import("poll.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const intern = @import("intern.zig");
const env = @import("env.zig");
const machine = @import("machine.zig");
const native_module = @import("native_module.zig");
const reflection = @import("reflection.zig");
const formatter = @import("formatter.zig");
const doc_text = @import("doc.zig");
const reader_types = @import("reader_types.zig");
const modules = @import("modules.zig");
const binder = @import("binder.zig");
const Value = value.Value;
const Fiber = machine.Fiber;
const MachineError = machine.MachineError;
const Mode = enum { def, defp, test_declaration };

fn bind(comptime mode: Mode) env.PrimitiveImpl {
    return struct {
        fn run(fiber: *Fiber) MachineError!void {
            return define(fiber, mode);
        }
    }.run;
}

/// Whether `primitive` binds a definition. A stack summary cannot follow such
/// a primitive, because later words may refer to something other than what
/// they referred to when the summary read them.
pub fn binds(primitive: env.PrimitiveImpl) bool {
    return primitive == bind(.def) or primitive == bind(.defp) or primitive == bind(.test_declaration);
}

pub fn install(core: *env.BuildingEnv) error{OutOfMemory}!void {
    const definitions = comptime [_]env.BuiltinWord{
        .{ .name = "def", .primitive = bind(.def), .effect = "... body name --", .doc = "Bind `name` to `body` in the current namespace. Optionally, consume an annotation quotation below the body as binding metadata." },
        .{ .name = "defp", .primitive = bind(.defp), .effect = "... body name --", .doc = "Bind `name` to `body` in the current namespace. This is only valid in a module body, and prevents the binding from being accessed outside of the module image. Optionally, consume an annotation quotation below the body as binding metadata." },
        .{ .name = "test", .primitive = bind(.test_declaration), .effect = "... body name --", .doc = "Create a test binding of `name` to `body` in the module's namespace. The binding is only visible when run in a test session. A test descriptor for the program will be returned when `tests` is run inside the test session." },
        .{ .name = "doc", .primitive = doc, .effect = "name -- string", .doc = "Return the canonical documentation string of `name`." },
        .{ .name = "effect", .primitive = declaredEffect, .effect = "name -- annotation", .doc = "Return the stack effect of `name`, or `()`." },
        .{ .name = "see", .primitive = see, .effect = "name --", .doc = "Print source that recreates `name`'s binding: its combined annotation, when present, its body, `helper` when the body is a helper body, and the `def` or `defp` that binds it. A name that an import created prints as that `import` or `importp`. A builtin or native word has no source body, so it prints its annotation followed by a placeholder." },
    };
    try core.installBuiltins(&definitions);
}

const Annotation = struct {
    effect: ?env.Effect = null,
    effect_value: ?Value = null,
    doc_value: ?*env.DocumentationString = null,
    doc_source: ?Value = null,

    pub fn deinit(self: *Annotation, releases: *heap.ReleaseDomain) void {
        if (self.effect_value) |item| releases.releaseValue(item);
        if (self.doc_source) |item| releases.releaseValue(item);
        self.* = undefined;
    }
};

fn define(fiber: *Fiber, mode: Mode) MachineError!void {
    try fiber.require(2);
    const private = mode == .defp;
    const root = try fiber.definitionRoot();
    if (private and fiber.environment.rootOf(root) != .module)
        return fiber.fail(.domain, "defp/setp are legal only in a module root");
    const name = try fiber.popSymbol();
    var item = try fiber.popValue();
    defer item.deinit();
    const separator = try intern.intern("--");
    const colon = try intern.intern(":");
    var annotation_candidate: ?heap.Owned(Value) = null;
    if (item.borrow() == .list and fiber.available() != 0) {
        const candidate = fiber.visibleOperandBorrowed(fiber.available() - 1);
        if (candidate == .list) {
            heap.retainValue(candidate);
            annotation_candidate = .init(candidate);
        }
    }
    try fiber.startDriver(DefineDriver{
        .mode = mode,
        .root = root,
        .name = name,
        .item = .init(item.take()),
        .separator = separator,
        .colon = colon,
        .annotation = .init(.{}),
        .state = .init(if (annotation_candidate) |*candidate| .{ .scan_annotation = .{
            .candidate = .init(candidate.take()),
        } } else .{ .validate_name = .init(name) }),
    });
}

const DefineDriver = struct {
    mode: Mode,
    root: env.RootId,
    name: u32,
    item: heap.Owned(Value),
    separator: u32,
    colon: u32,
    annotation: heap.Owned(Annotation),
    state: heap.Owned(State),

    const AnnotationScan = struct {
        candidate: heap.Owned(Value),
        index: usize = 0,
        separator_at: ?usize = null,
        colon_at: ?usize = null,
    };
    const AnnotationContext = struct {
        source: heap.Owned(Value),
        separator_at: ?usize,
        effect_end: usize,
        /// The effect's validated shape, once its grammar has been checked.
        shape: ?env.EffectShape = null,
    };
    const State = union(enum) {
        scan_annotation: AnnotationScan,
        validate_annotation: struct {
            context: AnnotationContext,
            document: ?Value,
            /// The cursor that checks the grammar of the effect's elements, until
            /// the check has finished.
            grammar: ?env.EffectGrammar,
        },
        prepare_effect: AnnotationContext,
        copy_effect: struct {
            context: AnnotationContext,
            items: heap.Owned([]Value),
            index: usize = 0,
        },
        materialize_effect: struct {
            context: AnnotationContext,
            items: heap.Owned([]Value),
            materializer: heap.Owned(list.ValueMaterializer),
        },
        validate_name: intern.NamespaceCursor,
        source: struct {
            binding_name: intern.BindingName,
            cursor: @import("spans.zig").SpanArchive.SourceCursor,
        },
        prepare_publish: struct {
            binding_name: intern.BindingName,
            source: ?heap.Owned(reader_types.SourceSlice),
        },
        publishing_session: heap.Owned(modules.Registry.DefineCursor),
        publishing_test: modules.TestDeclarationCursor,

        pub fn deinit(
            self: *State,
            releases: *heap.ReleaseDomain,
            allocator: std.mem.Allocator,
        ) void {
            switch (self.*) {
                .scan_annotation => |*scan| scan.candidate.deinit(releases, allocator),
                .validate_annotation => |*validation| validation.context.source.deinit(releases, allocator),
                .prepare_effect => |*context| context.source.deinit(releases, allocator),
                .copy_effect => |*copy| {
                    copy.items.deinit(releases, allocator);
                    copy.context.source.deinit(releases, allocator);
                },
                .materialize_effect => |*materialization| {
                    materialization.materializer.deinit(releases, allocator);
                    materialization.items.deinit(releases, allocator);
                    materialization.context.source.deinit(releases, allocator);
                },
                .prepare_publish => |*publication| {
                    if (publication.source) |*source| source.deinit(releases, allocator);
                },
                .publishing_session => |*cursor| cursor.deinit(releases, allocator),
                .validate_name, .source, .publishing_test => {},
            }
        }
    };

    fn malformed(fiber: *Fiber) MachineError {
        return fiber.fail(.domain, "malformed definition annotation");
    }

    pub fn advance(fiber: *Fiber, self: *DefineDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        while (!work.exhausted()) switch (self.state.borrowMut().*) {
            .scan_annotation => |*scan| {
                const count: usize = @intCast(scan.candidate.borrow().list.length());
                if (scan.index == count) {
                    if (scan.separator_at == null and scan.colon_at == null) {
                        scan.candidate.deinit(
                            fiber.releases,
                            fiber.allocator,
                        );
                        self.state.borrowMut().* = .{ .validate_name = .init(self.name) };
                        continue;
                    }
                    if (scan.separator_at != null and scan.colon_at != null and
                        scan.separator_at.? > scan.colon_at.?) return malformed(fiber);
                    const effect_end = scan.colon_at orelse count;
                    if (scan.separator_at == null and scan.colon_at.? != 0)
                        return malformed(fiber);
                    const document = if (scan.colon_at) |doc_at| document: {
                        if (count != doc_at + 2) return malformed(fiber);
                        const value_at = list.atUnchecked(scan.candidate.borrow(), doc_at + 1);
                        if (!value_at.isString()) return malformed(fiber);
                        break :document value_at;
                    } else null;
                    const grammar = if (scan.separator_at != null)
                        env.EffectGrammar.init(scan.candidate.borrow().list, effect_end) orelse
                            return malformed(fiber)
                    else
                        null;
                    fiber.discard(1);
                    const source = scan.candidate.take();
                    self.state.borrowMut().* = .{ .validate_annotation = .{
                        .context = .{
                            .source = .init(source),
                            .separator_at = scan.separator_at,
                            .effect_end = effect_end,
                        },
                        .document = document,
                        .grammar = grammar,
                    } };
                    continue;
                }
                const item = list.atUnchecked(scan.candidate.borrow(), scan.index);
                if (item == .symbol and item.symbol.name == self.separator) {
                    if (scan.separator_at != null) return malformed(fiber);
                    scan.separator_at = scan.index;
                } else if (item == .symbol and item.symbol.name == self.colon) {
                    if (scan.colon_at != null) return malformed(fiber);
                    scan.colon_at = scan.index;
                }
                scan.index += 1;
                _ = work.spend();
            },
            .validate_annotation => |*validation| {
                if (validation.grammar) |*grammar| {
                    switch (grammar.advance()) {
                        .pending => _ = work.spend(),
                        .complete => |shape| {
                            validation.context.shape = shape orelse return malformed(fiber);
                            validation.grammar = null;
                        },
                    }
                    continue;
                }
                // The documentation is kept as written. `doc` normalizes it
                // when it is requested, and `see` normalizes it through the
                // formatter.
                if (validation.document) |document| {
                    const doc_value = env.documentation(document.list) orelse return malformed(fiber);
                    heap.retainValue(document);
                    self.annotation.borrowMut().doc_source = document;
                    self.annotation.borrowMut().doc_value = doc_value;
                }
                if (validation.context.separator_at != null) {
                    const context = validation.context;
                    self.state.borrowMut().* = .{ .prepare_effect = context };
                } else {
                    validation.context.source.deinit(
                        fiber.releases,
                        fiber.allocator,
                    );
                    self.state.borrowMut().* = .{ .validate_name = .init(self.name) };
                }
            },
            .prepare_effect => |*context| {
                const items = try fiber.allocator.alloc(Value, context.effect_end);
                const moved = context.*;
                self.state.borrowMut().* = .{ .copy_effect = .{
                    .context = moved,
                    .items = .init(items),
                } };
            },
            .copy_effect => |*copy| {
                if (copy.index == copy.context.effect_end) {
                    const materializer = list.ValueMaterializer.init(
                        fiber.allocator,
                        copy.items.borrow(),
                    );
                    const context = copy.context;
                    const items = copy.items.take();
                    self.state.borrowMut().* = .{ .materialize_effect = .{
                        .context = context,
                        .items = .init(items),
                        .materializer = .init(materializer),
                    } };
                    continue;
                }
                copy.items.borrow()[copy.index] = list.atUnchecked(
                    copy.context.source.borrow(),
                    copy.index,
                );
                copy.index += 1;
                _ = work.spend();
            },
            .materialize_effect => |*materialization| switch (try materialization.materializer.borrowMut().advance(work)) {
                .pending => return .stepped,
                .complete => |effect_value| {
                    self.annotation.borrowMut().effect_value = effect_value;
                    self.annotation.borrowMut().effect = env.ValidatedEffect.fromValidated(
                        effect_value.list,
                        materialization.context.shape.?,
                    );
                    materialization.materializer.deinit(
                        fiber.releases,
                        fiber.allocator,
                    );
                    materialization.items.deinit(fiber.releases, fiber.allocator);
                    materialization.context.source.deinit(
                        fiber.releases,
                        fiber.allocator,
                    );
                    self.state.borrowMut().* = .{ .validate_name = .init(self.name) };
                    return .stepped;
                },
            },
            .validate_name => |*validation| {
                switch (validation.advance()) {
                    .pending => {
                        _ = work.spend();
                        continue;
                    },
                    .complete => |name| {
                        const binding_name = name orelse return fiber.fail(
                            .domain,
                            if (self.mode == .test_declaration)
                                "test requires an unqualified, non-reserved name"
                            else
                                "def/set requires an unqualified, non-reserved name",
                        );
                        if (self.item.borrow() != .list)
                            return fiber.fail(
                                .type,
                                if (self.mode == .test_declaration)
                                    "test expected a list body"
                                else
                                    "def expected a list body; use set for values",
                            );
                        self.state.borrowMut().* = .{ .source = .{
                            .binding_name = binding_name,
                            .cursor = fiber.archive.sourceCursor(self.item.borrow().list),
                        } };
                    },
                }
            },
            .source => |*source_state| switch (source_state.cursor.advance()) {
                .pending => _ = work.spend(),
                .complete => |source| {
                    // A module definition records only its own name. The
                    // qualified spelling depends on the registration through which
                    // a call reaches the definition, so there is nothing to intern
                    // here.
                    self.state.borrowMut().* = .{ .prepare_publish = .{
                        .binding_name = source_state.binding_name,
                        .source = if (source) |owned_source| .init(owned_source) else null,
                    } };
                },
            },
            .prepare_publish => |*publication| {
                if (self.mode == .test_declaration) {
                    const cursor = try fiber.testDeclarationCursor(
                        publication.binding_name,
                        env.quotation(self.item.borrow().list) orelse
                            return fiber.fail(.domain, "test body has an invalid heap representation"),
                        self.annotation.borrow().effect,
                        self.annotation.borrow().doc_value,
                    );
                    if (publication.source) |*source| source.deinit(
                        fiber.releases,
                        fiber.allocator,
                    );
                    self.state.borrowMut().* = .{ .publishing_test = cursor };
                    continue;
                }
                const private = self.mode == .defp;
                const visibility: env.Visibility = if (private) .private else .public;
                const body = env.quotation(self.item.borrow().list) orelse
                    return fiber.fail(.domain, "definition body has an invalid heap representation");
                const attribution: env.Attribution = if (fiber.archive.isHelper(self.item.borrow().list)) .caller else .own;
                var owned_source: ?reader_types.SourceSlice = if (publication.source) |*owned| owned.take() else null;
                defer if (owned_source) |*owned| owned.deinit();
                const source = owned_source;
                const root_kind = fiber.environment.rootOf(self.root);
                switch (root_kind) {
                    // A module stages its definitions until it is sealed.
                    .module => {
                        const image = fiber.stagingImage(self.root) orelse return fiber.fail(
                            .domain,
                            "module definitions are legal only while the module is under construction",
                        );
                        try image.stageDefinition(publication.binding_name, .{ .word = .{
                            .body = body,
                            .source = source,
                            .visibility = visibility,
                            .effect = self.annotation.borrow().effect,
                            .doc = self.annotation.borrow().doc_value,
                            .attribution = attribution,
                        } });
                        return .completed;
                    },
                    .session, .core => {},
                }
                const root: env.DefinitionRoot = if (root_kind == .session) .session else .core;
                const definition = try env.Definition.createSource(
                    fiber.allocator,
                    env.quotationHeader(body),
                    .{
                        .effect = self.annotation.borrow().effect,
                        .doc = self.annotation.borrow().doc_value,
                        .source = source,
                        .root = root,
                        .attribution = attribution,
                    },
                );
                const name = publication.binding_name;
                switch (root_kind) {
                    .session => {
                        // The registry cursor takes the definition's first
                        // reference.
                        self.state.borrowMut().* = .{ .publishing_session = .init(
                            fiber.inherited.registry.defineCursor(name, .{ .definition = definition }),
                        ) };
                    },
                    .core => {
                        const publisher = fiber.corePublisher() orelse {
                            definition.retireStatic(fiber.releases);
                            return fiber.fail(.domain, "core is sealed");
                        };
                        publisher.publish(name, definition) catch |err| {
                            definition.retireStatic(fiber.releases);
                            return switch (err) {
                                error.OutOfMemory => error.OutOfMemory,
                                error.Sealed => fiber.fail(.domain, "core is sealed"),
                                error.Duplicate => fiber.fail(.domain, "a core name is defined once"),
                            };
                        };
                        return .completed;
                    },
                    .module => unreachable,
                }
            },
            .publishing_session => |*cursor| switch (try cursor.borrowMut().advance()) {
                .pending => _ = work.spend(),
                .complete => |outcome| {
                    if (outcome == .introduced) fiber.warnCoreShadowing(cursor.borrow().definedName(), null);
                    return .completed;
                },
            },
            .publishing_test => |*cursor| {
                switch (cursor.advance() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.DuplicateTest => return fiber.fail(.domain, "duplicate test name in module"),
                }) {
                    .pending => _ = work.spend(),
                    .complete => return .completed,
                }
            },
        };
        return .stepped;
    }

    pub const ownership: heap.DriverOwnership = .fields;
};

fn doc(fiber: *Fiber) MachineError!void {
    const requested = try fiber.popWord();
    return installLookup(fiber, requested);
}

const ReflectionResolution = union(enum) {
    /// The resolved definition, borrowed for the turn that resolved it.
    resolved: *env.Definition,
    retry: machine.WorkProgress,
};

/// Converts a lookup outcome for a reflection word. Reflection consumes its
/// symbol before resolution. When the symbol's qualified module is not
/// loaded, this function destroys the current driver, and passes the symbol
/// and the primitive call back to the machine's ordinary load-and-retry
/// protocol.
fn resolveForReflection(
    fiber: *Fiber,
    driver: anytype,
    requested: value.Symbol,
    outcome: binder.Outcome,
) MachineError!ReflectionResolution {
    return switch (outcome) {
        .resolved => |definition| .{ .resolved = definition },
        .missed => |miss| switch (miss) {
            .unregistered_module => |module| {
                fiber.retireDriver(driver);
                return .{ .retry = try fiber.retryQualifiedOperandAfterLoad(requested, module) };
            },
            .unresolved => |chain| fiber.undefinedNameIn(requested.name, chain),
            .alias_cycle => fiber.failAliasCycle(requested),
        },
    };
}

/// Starts the lookup for `doc`. Documentation and the declared effect are
/// the only reflection that returns values. No word returns a binding's
/// stored body, because nothing may take a published body out of the root
/// that it resolves against. That is what makes it impossible to move a
/// quotation's words to another root.
fn installLookup(fiber: *Fiber, requested: value.Symbol) MachineError!void {
    try fiber.startDriver(LookupDriver{
        .requested = requested,
        .resolution = .init(try machine.ExplicitLookup.init(fiber, requested)),
    });
}
/// A binding's documentation as written, retained while it is normalized.
/// Definitions keep the documentation unnormalized, and `doc` and `see`
/// normalize it for display.
pub const DocumentNormalization = struct {
    document: heap.Owned(Value),
    normalizer: heap.Owned(doc_text.NormalizeCursor),

    pub fn init(fiber: *Fiber, document: *env.DocumentationString) error{OutOfMemory}!DocumentNormalization {
        const item: Value = .{ .list = env.documentationHeader(document) };
        const normalizer = try doc_text.NormalizeCursor.init(fiber.allocator, item);
        heap.retainValue(item);
        return .{ .document = .init(item), .normalizer = .init(normalizer) };
    }

    /// Advances the normalization. Returns the normalized string, which the
    /// caller owns, once it is done, and null before then.
    pub fn advance(self: *DocumentNormalization, work: *poll.WorkBudget) error{OutOfMemory}!?Value {
        return switch (try self.normalizer.borrowMut().advance(work)) {
            .pending => null,
            .complete => |normalized| normalized,
        };
    }

    pub fn deinit(self: *DocumentNormalization, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        self.normalizer.deinit(releases, allocator);
        self.document.deinit(releases, allocator);
    }
};

const LookupDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    requested: value.Symbol,
    resolution: heap.Owned(machine.ExplicitLookup),
    normalization: heap.Owned(DocumentNormalization) = .none,
    pub fn advance(fiber: *Fiber, self: *LookupDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        while (work.spend()) {
            if (self.normalization.isPresent()) {
                if (try self.normalization.borrowMut().advance(work)) |normalized|
                    return .{ .output = normalized };
            } else switch (self.resolution.borrowMut().advance(fiber)) {
                .pending => {},
                .complete => |outcome| {
                    const resolved = switch (try resolveForReflection(
                        fiber,
                        self,
                        self.requested,
                        outcome,
                    )) {
                        .retry => |progress| return progress,
                        .resolved => |definition| definition,
                    };
                    const document = resolved.doc orelse
                        return fiber.fail(.domain, "binding has no documentation");
                    self.normalization = .init(try .init(fiber, document));
                },
            }
        }
        return .stepped;
    }
};

fn declaredEffect(fiber: *Fiber) MachineError!void {
    const requested = try fiber.popWord();
    try fiber.startDriver(EffectDriver{
        .requested = requested,
        .resolution = .init(try machine.ExplicitLookup.init(fiber, requested)),
    });
}

/// The work driver for `effect`. It resolves a binding and returns its
/// declared effect: the validated annotation words that `see` prints, shared
/// rather than copied. Effects are optional, so a binding without one returns
/// `()`. No declared effect can equal `()`, because even `( -- )` holds its
/// `--`.
const EffectDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    requested: value.Symbol,
    resolution: heap.Owned(machine.ExplicitLookup),
    pub fn advance(fiber: *Fiber, self: *EffectDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        while (work.spend()) switch (self.resolution.borrowMut().advance(fiber)) {
            .pending => {},
            .complete => |outcome| {
                const resolved = switch (try resolveForReflection(fiber, self, self.requested, outcome)) {
                    .retry => |progress| return progress,
                    .resolved => |definition| definition,
                };
                const declared = resolved.effect orelse
                    return .{ .output = try list.fromValues(fiber.allocator, &.{}) };
                declared.retain();
                return .{ .output = .{ .list = declared.header() } };
            },
        };
        return .stepped;
    }
};

fn see(fiber: *Fiber) MachineError!void {
    const requested = try fiber.popWord();
    try fiber.startDriver(try SeeDriver.init(fiber, requested));
}

const SeeDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    requested: value.Symbol,
    actions: heap.Owned(reflection.ActionPlan),
    state: heap.Owned(State),

    const Context = struct {
        resolved: heap.Owned(machine.Reflected),
        /// The alias that the requested word found, when the word refers to
        /// an import rather than to a definition of its own.
        alias: ?env.Alias = null,
        /// The binding's documentation, normalized.
        document: heap.Owned(Value) = .none,

        fn deinit(
            self: *Context,
            releases: *heap.ReleaseDomain,
            allocator: std.mem.Allocator,
        ) void {
            self.document.deinit(releases, allocator);
            self.resolved.deinit(releases, allocator);
        }
    };
    const State = union(enum) {
        resolve: heap.Owned(machine.ExplicitLookup),
        normalize: struct { context: Context, normalization: DocumentNormalization },
        plan: struct {
            context: Context,
            step: u8,
            requirement_index: usize,
            requirement_separator: bool,
        },
        render: Context,
        /// The formatting step. The cursor reads `source`, which outlives the
        /// cursor.
        format: struct { context: Context, source: heap.Owned([]u8), cursor: heap.Owned(formatter.Cursor) },
        write: struct { context: Context, rendered: heap.Owned([]u8) },

        pub fn deinit(
            self: *State,
            releases: *heap.ReleaseDomain,
            allocator: std.mem.Allocator,
        ) void {
            switch (self.*) {
                .resolve => |*cursor| cursor.deinit(releases, allocator),
                .normalize => |*normalize| {
                    normalize.normalization.deinit(releases, allocator);
                    normalize.context.deinit(releases, allocator);
                },
                .plan => |*plan| plan.context.deinit(releases, allocator),
                .render => |*context| context.deinit(releases, allocator),
                .format => |*format_state| {
                    format_state.cursor.deinit(releases, allocator);
                    format_state.source.deinit(releases, allocator);
                    format_state.context.deinit(releases, allocator);
                },
                .write => |*write| {
                    write.rendered.deinit(releases, allocator);
                    write.context.deinit(releases, allocator);
                },
            }
        }
    };

    fn init(fiber: *Fiber, requested: value.Symbol) error{OutOfMemory}!SeeDriver {
        return .{
            .requested = requested,
            .actions = .init(reflection.ActionPlan.init(fiber.allocator)),
            .state = .init(.{ .resolve = .init(
                try machine.ExplicitLookup.init(fiber, requested),
            ) }),
        };
    }
    fn add(self: *SeeDriver, action: reflection.Action) error{OutOfMemory}!void {
        try self.actions.borrowMut().add(action);
    }

    fn advancePlan(
        self: *SeeDriver,
        plan: *@FieldType(State, "plan"),
    ) error{OutOfMemory}!void {
        const resolved = plan.context.resolved.borrow();
        if (plan.context.alias) |alias| {
            try self.add(.{ .bytes = "`" });
            try self.add(.{ .name = intern.moduleId(alias.module) });
            try self.add(.{ .bytes = " (" });
            try self.add(.{ .name = intern.bindingId(alias.binding) });
            try self.add(.{ .bytes = switch (alias.visibility) {
                .public => ") import",
                .private => ") importp",
            } });
            plan.step = 7;
        }
        switch (plan.step) {
            // The annotation is written in pieces, so that the
            // documentation keeps its line breaks. The effect words are
            // rendered canonically, and the string is rendered as prose.
            0 => if (plan.context.document.isPresent()) {
                try self.add(.{ .bytes = "(" });
                if (resolved.definition.effect) |effect| {
                    const header = effect.header();
                    const count: usize = @intCast(header.length());
                    var index: usize = 0;
                    while (index < count) : (index += 1) {
                        try self.add(.{ .value = list.atUnchecked(.{ .list = header }, index) });
                        try self.add(.{ .bytes = " " });
                    }
                }
                try self.add(.{ .bytes = ": " });
                try self.add(.{ .document = plan.context.document.borrow() });
                try self.add(.{ .bytes = ")" });
            } else if (resolved.definition.effect) |effect|
                try self.add(.{ .value = .{ .list = effect.header() } }),
            1 => if (resolved.definition.doc != null or resolved.definition.effect != null)
                try self.add(.{ .bytes = " " }),
            2 => switch (resolved.definition.code()) {
                .source => if (resolved.definition.source) |source|
                    try self.add(.{ .bytes = source.bytes() })
                else
                    try self.add(.{ .value = .{ .list = resolved.definition.quotationBody().? } }),
                .builtin => try self.add(.{ .bytes = "<primitive>" }),
                .native => try self.add(.{ .bytes = "<native:" }),
            },
            3 => switch (resolved.definition.code()) {
                .native => try self.add(.{ .trace_word = resolved.trace_word }),
                else => {},
            },
            4 => switch (resolved.definition.code()) {
                .native => try self.add(.{ .bytes = ">" }),
                else => {},
            },
            5 => switch (resolved.definition.code()) {
                .native => try self.add(.{ .bytes = " requires " }),
                else => {},
            },
            6 => {
                const requirements = switch (resolved.definition.code()) {
                    .native => |callable| callable.instance.requirements(),
                    else => &.{},
                };
                if (plan.requirement_index != requirements.len) {
                    if (plan.requirement_index != 0 and !plan.requirement_separator) {
                        try self.add(.{ .bytes = ", " });
                        plan.requirement_separator = true;
                        return;
                    }
                    try self.add(.{ .bytes = native_module.capabilityName(
                        requirements[plan.requirement_index].id,
                    ) });
                    plan.requirement_index += 1;
                    plan.requirement_separator = false;
                    return;
                }
            },
            7 => {
                self.actions.borrowMut().finish();
                const context = plan.context;
                self.state.borrowMut().* = .{ .render = context };
                return;
            },
            else => unreachable,
        }
        plan.step += 1;
    }

    pub fn advance(fiber: *Fiber, self: *SeeDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        while (work.spend()) switch (self.state.borrowMut().*) {
            .resolve => |*cursor| switch (cursor.borrowMut().advance(fiber)) {
                .pending => {},
                .complete => |outcome| {
                    // Rendering spans turns, so the driver retains the
                    // definition that it reads.
                    const resolved = machine.Reflected.hold(fiber, switch (try resolveForReflection(
                        fiber,
                        self,
                        self.requested,
                        outcome,
                    )) {
                        .retry => |progress| return progress,
                        .resolved => |definition| definition,
                    }, self.requested.name);
                    const alias = cursor.borrow().entryAlias();
                    cursor.deinit(fiber.releases, fiber.allocator);
                    var context: Context = .{ .resolved = .init(resolved), .alias = alias };
                    // An import is shown as the `import` that created it, so
                    // the target's documentation is not needed.
                    const document = (if (alias == null) resolved.definition.doc else null) orelse {
                        self.state.borrowMut().* = .{ .plan = .{
                            .context = context,
                            .step = 0,
                            .requirement_index = 0,
                            .requirement_separator = false,
                        } };
                        continue;
                    };
                    const normalization = DocumentNormalization.init(fiber, document) catch |err| {
                        context.deinit(fiber.releases, fiber.allocator);
                        return err;
                    };
                    self.state.borrowMut().* = .{ .normalize = .{ .context = context, .normalization = normalization } };
                },
            },
            .normalize => |*normalize| if (try normalize.normalization.advance(work)) |normalized| {
                normalize.normalization.deinit(fiber.releases, fiber.allocator);
                var context = normalize.context;
                context.document = .init(normalized);
                self.state.borrowMut().* = .{ .plan = .{
                    .context = context,
                    .step = 0,
                    .requirement_index = 0,
                    .requirement_separator = false,
                } };
            },
            .plan => |*plan| try self.advancePlan(plan),
            .render => |*context| switch (try self.actions.borrowMut().advance(work)) {
                .pending => {},
                .complete => |source| {
                    var owned_source: heap.Owned([]u8) = .init(source);
                    const cursor = formatter.Cursor.init(fiber.allocator, source) catch |err| {
                        owned_source.deinit(fiber.releases, fiber.allocator);
                        return err;
                    };
                    const moved = context.*;
                    self.state.borrowMut().* = .{ .format = .{
                        .context = moved,
                        .source = owned_source,
                        .cursor = .init(cursor),
                    } };
                },
            },
            .format => |*format_state| switch (format_state.cursor.borrowMut().advance(work) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // The reflection plan emits only canonical values that the
                // reader accepts, and fixed binding descriptors. A failure
                // here would mean that those two producers disagree, which no
                // user program can cause.
                error.InvalidUtf8, error.InvalidSource => unreachable,
            }) {
                .pending => {},
                .complete => |formatted| {
                    const context = format_state.context;
                    format_state.cursor.deinit(fiber.releases, fiber.allocator);
                    format_state.source.deinit(fiber.releases, fiber.allocator);
                    var owned_formatted: heap.Owned([]u8) = .init(formatted);
                    // On failure the state still holds the context, and the
                    // driver's cleanup releases it.
                    const rendered = appendBindingForm(fiber.allocator, formatted, context, self.requested.name) catch |err| {
                        owned_formatted.deinit(fiber.releases, fiber.allocator);
                        return err;
                    };
                    if (rendered.ptr != formatted.ptr) owned_formatted.deinit(fiber.releases, fiber.allocator);
                    self.state.borrowMut().* = .{ .write = .{
                        .context = context,
                        .rendered = .init(rendered),
                    } };
                },
            },
            .write => |*write| {
                fiber.inherited.runtime().console.writeOutput(write.rendered.borrow(), false) catch return writeFailure(fiber);
                return .completed;
            },
        };
        return .stepped;
    }
};

/// Returns the output of `see` for a definition with a source body: the
/// formatted annotation and body, followed on the same line by the binding
/// form that recreates the definition, such as `` `name def ``. The binding
/// form is added after formatting because the formatter would put a
/// navigation header above a top-level definition. A builtin or native word
/// has no source body, and an import is already shown as its `import`, so
/// for those words the function returns `formatted` itself. Otherwise the
/// caller owns the new buffer and still owns `formatted`. `requested` is the
/// word that `see` was given.
fn appendBindingForm(
    allocator: std.mem.Allocator,
    formatted: []u8,
    context: SeeDriver.Context,
    requested: u32,
) error{OutOfMemory}![]u8 {
    const definition = context.resolved.borrow().definition;
    if (context.alias != null or definition.code() != .source) return formatted;
    // A module definition records its own name. A core or session
    // definition is found under the requested word, whose spelling may carry
    // the `core.` qualifier.
    const name: u32 = switch (definition.root) {
        .module => |module| intern.bindingId(module.name),
        .core, .session => switch (intern.spelling(requested)) {
            .core => |binding| intern.bindingId(binding),
            .qualified => |parts| intern.bindingId(parts.binding),
            .plain, .malformed => requested,
        },
    };
    const body = std.mem.trimEnd(u8, formatted, "\n");
    return std.mem.concat(allocator, u8, &.{
        body,
        if (definition.attribution == .caller) " helper `" else " `",
        intern.get(name),
        switch (definition.visibility) {
            .public => " def\n",
            .private => " defp\n",
        },
    });
}

fn writeFailure(fiber: *Fiber) MachineError {
    return fiber.fail(.io, "standard output write failed");
}
