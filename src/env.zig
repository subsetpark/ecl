//! The environment that words resolve in: definitions and their code, name
//! directories, root ids, and the cell table that caches what each written
//! word resolves to.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const poll = @import("poll.zig");
const lexer = @import("lexer.zig");
const list = @import("list.zig");
const intern = @import("intern.zig");
const machine = @import("machine.zig");
const idioms = @import("idioms.zig");
const native_module = @import("native_module.zig");
const reader_types = @import("reader_types.zig");
/// The function type of a builtin primitive: a Zig function compiled into the
/// interpreter. It takes the fiber directly, so it can use the fiber's error
/// helpers. Native extensions do not use this type; they use the
/// native-extension ABI instead.
pub const PrimitiveImpl = *const fn (*machine.Fiber) machine.MachineError!void;

/// A definition in a loaded native module. `instance` is the loaded module
/// instance; a definition that holds a `NativeCallable` holds a pin on the
/// instance, which keeps the module's code loaded. `definition` is the index
/// of the definition within the module. Only the native-module loader can
/// create a `ModuleInstance`.
pub const NativeCallable = struct {
    instance: *native_module.ModuleInstance,
    definition: u32,
};

/// Typed views of a `value.ListHandle` whose kind has been checked for its
/// use. A quotation is any list that is not a dict, task, port, or address. A
/// documentation string is a character string. An effect quotation is a list
/// that has passed effect validation.
pub const Quotation = opaque {};
pub const DocumentationString = opaque {};
pub const EffectQuotation = opaque {};

pub fn quotation(header: *value.ListHandle) ?*Quotation {
    return switch (header.kind()) {
        .generic_spine, .leaf_u8, .leaf_i64, .leaf_f64, .leaf_char1, .leaf_char2, .leaf_char4 => @ptrCast(@alignCast(header)),
        .dict, .task, .port, .address => null,
    };
}

pub fn quotationHeader(body: *const Quotation) *value.ListHandle {
    return @ptrCast(@alignCast(@constCast(body)));
}

pub fn documentation(header: *value.ListHandle) ?*DocumentationString {
    return switch (header.kind()) {
        .leaf_char1, .leaf_char2, .leaf_char4 => @ptrCast(@alignCast(header)),
        .generic_spine, .leaf_u8, .leaf_i64, .leaf_f64, .dict, .task, .port, .address => null,
    };
}

pub fn documentationHeader(document: *const DocumentationString) *value.ListHandle {
    return @ptrCast(@alignCast(@constCast(document)));
}

pub const Visibility = enum { public, private };
/// An effect annotation that has passed validation, with the input and output
/// counts computed from it.
pub const ValidatedEffect = struct {
    quotation: *EffectQuotation,
    /// The number of named elements before `--`. If the part before `--`
    /// contains a row (`...`), the word consumes at least this many values.
    /// Otherwise it consumes exactly this many.
    inputs: u32,
    /// The number of named elements after `--`. If the part after `--` contains
    /// a row (`...`), the word leaves at least this many values. Otherwise it
    /// leaves exactly this many.
    outputs: u32,
    result_depth: ResultDepth = .exact,

    /// How much a call boundary can check about the stack depth after the
    /// word runs. If the part before `--` contains a row, the number of
    /// values the word consumes is unknown, so the result depth cannot be
    /// checked (`unchecked`). If only the part after `--` contains a row, the
    /// boundary can check a minimum depth (`at_least`). With no row, the
    /// boundary checks the exact depth (`exact`).
    pub const ResultDepth = enum { exact, at_least, unchecked };
    pub fn header(self: ValidatedEffect) *value.ListHandle {
        return @ptrCast(@alignCast(self.quotation));
    }
    pub fn retain(self: ValidatedEffect) void {
        heap.incRef(self.header());
    }
    pub fn retire(self: ValidatedEffect, releases: *heap.ReleaseDomain) void {
        releases.releaseHeader(self.header());
    }
    pub fn fromValidated(effect_header: *value.ListHandle, shape: EffectShape) ValidatedEffect {
        const split = shape.split;
        std.debug.assert(effect_header.kind() == .generic_spine and split < effect_header.length());
        return .{
            .quotation = @ptrCast(@alignCast(effect_header)),
            .inputs = @intCast(split - @intFromBool(shape.before_row)),
            .outputs = @intCast(@as(usize, @intCast(effect_header.length())) - split - 1 -
                @intFromBool(shape.after_row)),
            .result_depth = if (shape.before_row)
                .unchecked
            else if (shape.after_row)
                .at_least
            else
                .exact,
        };
    }
    pub fn parse(effect_header: *value.ListHandle) ?ValidatedEffect {
        var cursor = EffectGrammar.init(
            effect_header,
            @intCast(effect_header.length()),
        ) orelse return null;
        const shape = poll.drive(?EffectShape, &cursor, .{}) orelse return null;
        return fromValidated(effect_header, shape);
    }
};

pub const Effect = ValidatedEffect;

/// The maximum nesting depth of an effect. Each element that is itself an
/// effect, such as `(a -- b)`, adds one level.
pub const max_effect_depth = 8;

/// The result of validating one level of an effect. `split` is the index of
/// `--` within the level. `before_row` and `after_row` record whether the part
/// before or after `--` contains a row (`...`). When a part contains a row,
/// its named elements are a minimum count instead of an exact count.
pub const EffectShape = struct {
    split: usize,
    before_row: bool,
    after_row: bool,
};

/// The validation state for one level of an effect. This type holds the only
/// copy of the effect grammar. Two validators use it: `EffectGrammar` checks
/// effect values at run time, and `validateBuiltinEffect` checks builtin
/// effect text at compile time. Because both validators use these rules, they
/// cannot disagree.
///
/// The grammar is as follows. Each element is a word or a nested effect. Each
/// level contains exactly one `--`. The part before `--` and the part after
/// it each contain `...` at most once. A word ending in `:` is a label, and a
/// label is allowed only as the first element of a nested effect. Every
/// element is one item of the list, so the index of `--` in the top level determines
/// the word's arity.
pub const EffectLevel = struct {
    nested: bool,
    index: usize = 0,
    split: ?usize = null,
    before_row: bool = false,
    after_row: bool = false,

    /// Records one word element. Returns false if the word breaks the grammar.
    pub fn admitWord(self: *EffectLevel, spelling: []const u8) bool {
        const index = self.index;
        self.index += 1;
        if (std.mem.eql(u8, spelling, "--")) {
            if (self.split != null) return false;
            self.split = index;
            return true;
        }
        if (std.mem.eql(u8, spelling, lexer.row_token)) {
            const row = if (self.split == null) &self.before_row else &self.after_row;
            if (row.*) return false;
            row.* = true;
            return true;
        }
        // A word that is only `:` is the documentation marker. Only a
        // top-level annotation contains one, and the caller ends the effect
        // before it. So a lone `:` that reaches this function is malformed,
        // and a label must be longer than one byte.
        if (std.mem.endsWith(u8, spelling, ":"))
            return self.nested and index == 0 and spelling.len > 1;
        return true;
    }

    /// Records one nested-effect element. The caller validates the nested effect
    /// as a separate level.
    pub fn admitNested(self: *EffectLevel) void {
        self.index += 1;
    }

    /// Returns the level's shape, or null if the level has no `--`.
    pub fn close(self: EffectLevel) ?EffectShape {
        const split = self.split orelse return null;
        return .{ .split = split, .before_row = self.before_row, .after_row = self.after_row };
    }
};

/// Validates an effect value, one element per call to `advance`. Nested
/// effects are tracked with an explicit stack of frames instead of recursion,
/// so each step does a bounded amount of work.
pub const EffectGrammar = struct {
    // SAFETY: frames below `depth` are initialized; the rest are never read.
    frames: [max_effect_depth]Frame = undefined,
    depth: usize = 1,

    const Frame = struct {
        items: *value.ListHandle,
        end: usize,
        level: EffectLevel,
    };

    /// Starts validating the first `end` elements of `effect`. For a
    /// definition's annotation, the caller passes an `end` that stops before
    /// the documentation marker, so the marker and the docstring are not
    /// validated as elements. Returns null if `effect` is not a generic list.
    pub fn init(effect: *value.ListHandle, end: usize) ?EffectGrammar {
        if (effect.kind() != .generic_spine) return null;
        var grammar: EffectGrammar = .{};
        grammar.frames[0] = .{ .items = effect, .end = end, .level = .{ .nested = false } };
        return grammar;
    }

    /// Validates one element, or closes one level. Completes with the top
    /// level's shape, or with null if any level is malformed.
    pub fn advance(self: *EffectGrammar) poll.Progress(?EffectShape) {
        const frame = &self.frames[self.depth - 1];
        if (frame.level.index == frame.end) {
            const shape = frame.level.close() orelse return .{ .complete = null };
            self.depth -= 1;
            return if (self.depth == 0) .{ .complete = shape } else .pending;
        }
        switch (list.atUnchecked(.{ .list = frame.items }, frame.level.index)) {
            .list => |nested| {
                if (nested.kind() != .generic_spine or self.depth == max_effect_depth)
                    return .{ .complete = null };
                frame.level.admitNested();
                self.frames[self.depth] = .{
                    .items = nested,
                    .end = @intCast(nested.length()),
                    .level = .{ .nested = true },
                };
                self.depth += 1;
            },
            .symbol => |symbol| if (!frame.level.admitWord(intern.get(symbol.name)))
                return .{ .complete = null },
            else => return .{ .complete = null },
        }
        return .pending;
    }
};

/// Splits builtin effect text into words and parentheses, and skips spaces.
/// It works at compile time.
pub const EffectTokens = struct {
    source: []const u8,
    position: usize = 0,

    pub fn next(self: *EffectTokens) ?[]const u8 {
        while (self.position < self.source.len and self.source[self.position] == ' ') self.position += 1;
        if (self.position == self.source.len) return null;
        const start = self.position;
        if (self.source[start] == '(' or self.source[start] == ')') {
            self.position += 1;
            return self.source[start..self.position];
        }
        while (self.position < self.source.len) : (self.position += 1) switch (self.source[self.position]) {
            ' ', '(', ')' => break,
            else => {},
        };
        return self.source[start..self.position];
    }
};

/// Builds the effect value for builtin effect text. Each parenthesized group
/// becomes a nested list. The text must already have passed
/// `validateBuiltinEffect`. That check bounds the nesting depth and the
/// number of elements in each level, and this function relies on those
/// bounds for its fixed-size buffer.
pub fn builtinEffectValue(
    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    source: []const u8,
) error{OutOfMemory}!value.Value {
    var tokens: EffectTokens = .{ .source = source };
    return buildEffectLevel(allocator, releases, &tokens);
}

fn buildEffectLevel(
    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    tokens: *EffectTokens,
) error{OutOfMemory}!value.Value {
    // SAFETY: only the first `count` items are read or released.
    var items: [max_builtin_effect_tokens]value.Value = undefined;
    var count: usize = 0;
    defer for (items[0..count]) |item| releases.releaseValue(item);
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, ")")) break;
        items[count] = if (std.mem.eql(u8, token, "("))
            try buildEffectLevel(allocator, releases, tokens)
        else
            .{ .symbol = .{ .name = try intern.intern(token) } };
        count += 1;
    }
    return list.fromValuesGeneric(allocator, items[0..count]);
}

/// The maximum number of elements in one level of a builtin word's effect,
/// counting `--`. A fixed bound is acceptable because these effects are text
/// compiled into the interpreter, not user data.
pub const max_builtin_effect_tokens: usize = 16;

/// A builtin word described as plain text: its name, its documentation, its
/// effect, and the primitive that implements it. Core builtins and the words
/// of builtin modules both use this type. The metadata is plain text because
/// these words are compiled in, so there is no loader descriptor to carry it.
pub const BuiltinWord = struct {
    name: []const u8,
    /// Required. Annotations are optional in the language, but this
    /// repository requires every builtin word to have documentation.
    doc: []const u8,
    /// The word's effect as text, such as `a b -- c`, or null if the word has
    /// no fixed effect. When the word is called as a module word, its effect
    /// is checked after any work the primitive deferred has finished, not
    /// when the primitive returns.
    effect: ?[]const u8 = null,
    primitive: PrimitiveImpl,
};

/// A builtin module: its words and its documentation. The documentation is
/// required, as it is for each word. `module-doc` normalizes the text when it
/// reads it, so the text may be wrapped across lines.
pub const BuiltinModule = struct {
    words: []const BuiltinWord,
    doc: []const u8,
};

/// Checks a builtin module at compile time. The module must have at least one
/// word and nonempty documentation, and each word must pass
/// `assertStaticBuiltin`.
pub fn assertStaticBuiltinModule(comptime name: []const u8, comptime module: BuiltinModule) void {
    if (module.words.len == 0) @compileError("embedded builtin module has no words: " ++ name);
    if (module.doc.len == 0) @compileError("empty builtin module documentation: " ++ name);
    for (module.words) |word| assertStaticBuiltin(word);
}

/// Checks a builtin word at compile time. Its name must be a valid, unreserved
/// symbol segment, its documentation must not be empty, and its effect text,
/// if it has one, must be well-formed.
pub fn assertStaticBuiltin(comptime word: BuiltinWord) void {
    assertStaticNamespace(word.name);
    if (word.doc.len == 0) @compileError("empty builtin documentation: " ++ word.name);
    if (word.effect) |effect| validateBuiltinEffect(word.name, effect);
}

/// Checks builtin effect text at compile time against the grammar in
/// `EffectLevel`. It also checks spacing (single spaces between tokens, and no
/// leading or trailing space) and the per-level limit
/// `max_builtin_effect_tokens`.
fn validateBuiltinEffect(comptime name: []const u8, comptime effect: []const u8) void {
    if (effect.len == 0 or effect[0] == ' ' or effect[effect.len - 1] == ' ') {
        @compileError("invalid primitive effect: " ++ name);
    }
    for (effect[1..], effect[0 .. effect.len - 1]) |byte, previous| {
        if (byte == ' ' and previous == ' ') @compileError("invalid primitive effect spacing: " ++ name);
    }
    // SAFETY: levels below `depth` are initialized; the rest are never read.
    var levels: [max_effect_depth]EffectLevel = undefined;
    levels[0] = .{ .nested = false };
    var depth: usize = 1;
    var tokens: EffectTokens = .{ .source = effect };
    while (tokens.next()) |token| {
        const level = &levels[depth - 1];
        if (std.mem.eql(u8, token, ")")) {
            if (depth == 1 or level.close() == null) @compileError("malformed primitive effect: " ++ name);
            depth -= 1;
            continue;
        }
        if (std.mem.eql(u8, token, "(")) {
            level.admitNested();
        } else if (!level.admitWord(token)) @compileError("malformed primitive effect: " ++ name);
        if (level.index > max_builtin_effect_tokens)
            @compileError("primitive effect level is too wide: " ++ name);
        if (std.mem.eql(u8, token, "(")) {
            if (depth == max_effect_depth) @compileError("primitive effect nests too deeply: " ++ name);
            levels[depth] = .{ .nested = true };
            depth += 1;
        }
    }
    if (depth != 1 or levels[0].close() == null) @compileError("malformed primitive effect: " ++ name);
}

/// A definition that a module publishes. It is one of three forms: a word
/// written in ECL source, a native callable, or a builtin primitive.
pub const ModuleDefinitionBody = union(enum) {
    word: struct {
        body: *Quotation,
        source: ?reader_types.SourceSlice = null,
        visibility: Visibility,
        effect: ?ValidatedEffect = null,
        doc: ?*DocumentationString = null,
        attribution: Attribution = .own,
    },
    native: struct {
        callable: NativeCallable,
        effect: ValidatedEffect,
        doc: *DocumentationString,
    },
    /// A builtin primitive published as a word of a module.
    builtin: struct {
        primitive: PrimitiveImpl,
        effect: ?ValidatedEffect = null,
        doc: *DocumentationString,
    },
};

/// Identifies a module for code that runs as that module. `id` is the root
/// id of the module's name. It determines which definitions a call within the
/// module dispatches to, and how diagnostics spell the module's words.
/// `registrant` describes the registration of the module that this root
/// belongs to. A `ModuleRoot` does not refer to a module image.
pub const ModuleRoot = struct {
    id: RootId,
    module: intern.ModuleName,
    registrant: @import("modules.zig").Registrant,

    pub fn name(self: ModuleRoot) intern.ModuleName {
        return self.module;
    }
};

/// The root a definition belongs to. The root also determines how the
/// definition's lifetime is managed. A core definition lives as long as the
/// `Env` and is not reference-counted. Every other definition is
/// reference-counted, and the session's directory or a module image holds one
/// reference to it. A later definition of the same name can remove a
/// definition from every directory while running activations still hold
/// references to it.
///
/// A module definition stores two things by value: the `ModuleRoot` that its
/// activations run as, and its own name within the module. A trace
/// identifies the definition by the module's name together with this name.
pub const DefinitionRoot = union(enum) {
    core,
    session,
    module: struct { root: ModuleRoot, name: intern.BindingName },
};

/// Where a failure inside a word is reported. An `own` word reports a failure
/// at the failing code in its own body. A `caller` word is a helper, such as
/// an assertion, and reports a failure at the code that called it. A
/// definition is `caller` when its body was marked with `helper`.
pub const Attribution = enum(u8) { own, caller };

/// One definition. Its code is fixed (sealed) when the definition is created,
/// and it never changes afterward. Execution, publication, and reflection all
/// read the code through `code`. Creating a definition does not check the
/// words in its body; each word is resolved when execution reaches it.
pub const Definition = struct {
    retirement: heap.ReleaseDomain.Retirement = .{},
    refs: std.atomic.Value(u32) = .init(1),
    allocator: std.mem.Allocator,
    sealed: Code,
    visibility: Visibility = .public,
    effect: ?ValidatedEffect = null,
    doc: ?*DocumentationString = null,
    source: ?reader_types.SourceSlice = null,
    root: DefinitionRoot,
    attribution: Attribution = .own,

    /// The code of a definition: a source quotation, a builtin primitive, or
    /// a native callable.
    pub const Code = union(enum) {
        source: Executable.Storage,
        builtin: PrimitiveImpl,
        native: NativeCallable,
    };

    /// The host code that a definition without a source body runs: a builtin
    /// primitive or a native callable.
    pub const Callback = union(enum) {
        builtin: PrimitiveImpl,
        native: NativeCallable,
    };

    /// The metadata of a new definition. `create` and `createSource` take a
    /// new reference to each reference-counted value in it.
    pub const Metadata = struct {
        visibility: Visibility = .public,
        effect: ?ValidatedEffect = null,
        doc: ?*DocumentationString = null,
        source: ?reader_types.SourceSlice = null,
        root: DefinitionRoot,
        attribution: Attribution = .own,
    };

    /// Creates a definition that runs a host callback. The definition takes
    /// its own reference to each reference-counted metadata value and, for a
    /// native callable, a pin on the module instance.
    pub fn create(
        allocator: std.mem.Allocator,
        callback: Callback,
        metadata: Metadata,
    ) error{OutOfMemory}!*Definition {
        const sealed: Code = switch (callback) {
            .builtin => |primitive| .{ .builtin = primitive },
            .native => |callable| .{ .native = callable },
        };
        const result = try allocate(allocator, sealed, metadata);
        if (callback == .native) callback.native.instance.retain();
        return result;
    }

    /// Creates a definition whose code is the quotation `body`. The
    /// definition takes its own reference to `body` and to each
    /// reference-counted metadata value. The caller keeps its own references.
    pub fn createSource(
        allocator: std.mem.Allocator,
        body: *value.ListHandle,
        metadata: Metadata,
    ) error{OutOfMemory}!*Definition {
        const result = try allocate(allocator, .{ .source = .{ .code = body, .owner = .static } }, metadata);
        // An activation of a reference-counted definition keeps it alive by
        // holding a reference to the definition, so the body's owner is the
        // definition. A core definition is never freed while code runs, so
        // its body's owner stays `.static`.
        if (result.counted()) result.sealed.source.owner = .{ .definition = result };
        heap.incRef(body);
        return result;
    }

    fn allocate(
        allocator: std.mem.Allocator,
        sealed: Code,
        metadata: Metadata,
    ) error{OutOfMemory}!*Definition {
        const result = try allocator.create(Definition);
        if (metadata.effect) |effect| effect.retain();
        if (metadata.doc) |doc| heap.incRef(documentationHeader(doc));
        if (metadata.source) |source| source.retain();
        result.* = .{
            .allocator = allocator,
            .sealed = sealed,
            .visibility = metadata.visibility,
            .effect = metadata.effect,
            .doc = metadata.doc,
            .source = metadata.source,
            .root = metadata.root,
            .attribution = metadata.attribution,
        };
        return result;
    }

    /// Returns the code the definition runs. A source body is returned as an
    /// `Executable` handle.
    pub inline fn code(self: *const Definition) Run {
        return switch (self.sealed) {
            .source => |*storage| .{ .source = Executable.of(storage) },
            .builtin => |primitive| .{ .builtin = primitive },
            .native => |callable| .{ .native = callable },
        };
    }

    /// The code of a definition, in the form that `code` returns. It is the
    /// same as `Code`, except that a source body is an `Executable` handle
    /// instead of the storage itself.
    pub const Run = union(enum) {
        source: *const Executable,
        builtin: PrimitiveImpl,
        native: NativeCallable,
    };

    /// Returns the source quotation that is displayed as the definition's
    /// body, or null for a builtin or native definition.
    pub fn quotationBody(self: *const Definition) ?*value.ListHandle {
        return switch (self.code()) {
            .source => |executable| executable.code(),
            .builtin, .native => null,
        };
    }

    /// Whether the definition is reference-counted. Only core definitions
    /// are not.
    inline fn counted(self: *const Definition) bool {
        return self.root != .core;
    }

    /// Adds one reference. Does nothing for a core definition.
    pub fn retain(self: *Definition) void {
        if (self.counted()) self.hold();
    }

    /// `retain` for a definition that the caller knows is reference-counted.
    inline fn hold(self: *Definition) void {
        const old = self.refs.fetchAdd(1, .monotonic);
        std.debug.assert(old != 0 and old != std.math.maxInt(u32));
    }

    /// Removes one reference. When the last reference is removed, the
    /// definition is scheduled for retirement in `releases`, which frees it
    /// in bounded steps. Does nothing for a core definition.
    pub fn release(self: *Definition, releases: *heap.ReleaseDomain) void {
        if (self.counted()) self.drop(releases);
    }

    /// `release` for a definition that the caller knows is reference-counted.
    inline fn drop(self: *Definition, releases: *heap.ReleaseDomain) void {
        const old = self.refs.fetchSub(1, .release);
        std.debug.assert(old != 0);
        if (old != 1) return;
        _ = self.refs.load(.acquire);
        releases.retire(self, &self.retirement);
    }

    /// Retires a core definition. The `Env` calls this when it tears down
    /// core's directory.
    pub fn retireStatic(self: *Definition, releases: *heap.ReleaseDomain) void {
        std.debug.assert(!self.counted());
        releases.retire(self, &self.retirement);
    }

    /// Frees the definition in one step of constant work. The definition
    /// releases one reference to each value it holds. Each of those values is
    /// retired separately, in its own steps, so this step never walks a
    /// structure whose size depends on the program.
    pub fn advanceRetirement(
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
        self: *Definition,
    ) bool {
        switch (self.sealed) {
            .source => |storage| storage.free(releases),
            .builtin => {},
            .native => |callable| callable.instance.releasePin(),
        }
        self.freeMetadata(releases, allocator);
        return true;
    }

    fn freeMetadata(self: *Definition, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        if (self.effect) |effect| effect.retire(releases);
        if (self.doc) |doc| releases.releaseHeader(documentationHeader(doc));
        if (self.source) |source| {
            var owned = source;
            owned.deinit();
        }
        allocator.destroy(self);
    }
};

/// What a running activation holds to keep its definition alive. A `static`
/// owner needs nothing, because a core definition is never freed while the
/// `Env` exists. For a reference-counted definition, each activation that
/// runs it holds one reference and releases it when the activation ends. A
/// tail call takes the callee's reference before it releases the caller's.
pub const Owner = union(enum) {
    static,
    /// Always a reference-counted definition.
    definition: *Definition,

    // These functions are inline, like `Definition.hold` and
    // `Definition.drop`, because every call of a source word takes and
    // releases its owner.
    pub inline fn retain(self: Owner) void {
        switch (self) {
            .static => {},
            .definition => |definition| definition.hold(),
        }
    }

    pub inline fn release(self: Owner, releases: *heap.ReleaseDomain) void {
        switch (self) {
            .static => {},
            .definition => |definition| definition.drop(releases),
        }
    }

    pub fn eql(self: Owner, other: Owner) bool {
        return switch (self) {
            .static => other == .static,
            .definition => |definition| other == .definition and other.definition == definition,
        };
    }
};

/// The body of a source definition. It has two parts: the body's quotation,
/// which also holds the body's literals and the record of where its words
/// came from in the source, and the owner that an activation running the body
/// must hold. Each word in the body is resolved when execution reaches it.
///
/// This type is opaque. Its storage is embedded in a `Definition`, and code
/// reaches the storage only through this handle, so only definition creation
/// can make one.
pub const Executable = opaque {
    const Storage = struct {
        code: *value.ListHandle,
        owner: Owner,

        fn free(self: Storage, releases: *heap.ReleaseDomain) void {
            releases.releaseHeader(self.code);
        }
    };

    fn of(held: *const Storage) *const Executable {
        return @ptrCast(held);
    }

    inline fn storage(self: *const Executable) *const Storage {
        return @ptrCast(@alignCast(self));
    }

    /// The quotation that this body runs.
    pub inline fn code(self: *const Executable) *value.ListHandle {
        return self.storage().code;
    }

    /// What an activation running this body must hold.
    pub inline fn owner(self: *const Executable) Owner {
        return self.storage().owner;
    }
};

/// One name's entry in a directory: either a definition, or an alias to a
/// name in a module. Each binding or lookup of an alias looks up the target
/// name again through the registry. So an alias fixes which module and name it
/// refers to, but not which definition that name currently has.
pub const Entry = union(enum) {
    definition: *Definition,
    alias: Alias,

    pub fn retain(self: Entry) void {
        switch (self) {
            .definition => |definition| definition.retain(),
            .alias => {},
        }
    }

    pub fn release(self: Entry, releases: *heap.ReleaseDomain) void {
        switch (self) {
            .definition => |definition| definition.release(releases),
            .alias => {},
        }
    }
};

/// An alias from a name to `module.binding`. Each binding or lookup of the
/// alias looks up `module.binding` again.
pub const Alias = struct {
    module: intern.ModuleName,
    binding: intern.BindingName,
    visibility: Visibility = .public,
};

/// A directory that maps names to entries. A session or image directory is
/// never modified after readers can reach it.
pub const NameMap = poll.FixedMap(intern.BindingName, Entry);

/// Core's directory. It is filled only while core is being built. Core never
/// imports or aliases names, so its entries are always definitions.
pub const CoreMap = poll.FixedMap(intern.BindingName, *Definition);

/// A module name and its root id. Words written in the module record this id
/// as their root. The `Env` issues one id per module name, and the name keeps
/// that id for the `Env`'s whole lifetime.
pub const ModuleIdentity = struct {
    name: intern.ModuleName,
    id: RootId,
};

/// The capability to publish definitions into core while core is being
/// built. Only `BuildingEnv.corePublisher` creates one. After core is sealed,
/// `publish` fails with `error.Sealed`.
pub const CorePublisher = enum(usize) {
    invalid = 0,
    _,

    fn init(state: *EnvState) CorePublisher {
        return @fromBackingInt(@intCast(@intFromPtr(state)));
    }

    fn target(self: CorePublisher) *EnvState {
        std.debug.assert(self != .invalid);
        return @ptrFromInt(@backingInt(self));
    }

    pub const Error = error{ OutOfMemory, Sealed, Duplicate };

    /// Publishes a core definition under `name`. Each core name can be
    /// published only once, for two reasons. First, a core definition is not
    /// reference-counted, so a replaced one could not be reclaimed. Second,
    /// code that has already resolved a core name must keep running the same
    /// definition.
    pub fn publish(self: CorePublisher, name: intern.BindingName, definition: *Definition) Error!void {
        const state = self.target();
        if (state.core_sealed) return error.Sealed;
        return state.publishCore(name, definition);
    }

    /// The release domain that definitions retire into.
    pub fn releaseDomain(self: CorePublisher) *heap.ReleaseDomain {
        return heap.hostDomain(self.target().host);
    }
};

comptime {
    heap.requireOpaqueMutation(CorePublisher);
    heap.requireOpaqueMutation(CellPublisher);
}

/// The capability to write the cells of one `Env`. The registry claims it
/// once, through `Env.claimCells`. The cells cache what words resolve to in
/// that registry's snapshots. The registry calls every method while it
/// holds its writer lock, and that lock keeps two cell writes from happening
/// at the same time.
pub const CellPublisher = enum(usize) {
    invalid = 0,
    _,

    fn target(self: CellPublisher) *EnvState {
        std.debug.assert(self != .invalid);
        return @ptrFromInt(@backingInt(self));
    }

    /// Stores `definition` in cell `id`. The caller has resolved the cell's
    /// word to `definition`.
    pub fn fill(self: CellPublisher, id: CellId, definition: *Definition) void {
        self.target().word_cells.content(@backingInt(id)).store(definition);
    }

    /// Stores `definition`, or null, in the cell for the word `name` written
    /// at the session's top level, if that cell exists.
    pub fn define(self: CellPublisher, name: intern.BindingName, definition: ?*Definition) void {
        const state = self.target();
        state.word_cells.storeNamed(state.session_record.id, name, definition);
    }

    /// Sets up to `count` cells to null, starting at id `from`, and skips the
    /// cells that a module registration cannot change. Returns the id to
    /// continue from, or null when every issued cell has been visited. The
    /// registry calls this repeatedly so that each step does bounded work.
    pub fn emptyRegistered(self: CellPublisher, from: u32, count: u32) ?u32 {
        const state = self.target();
        return state.word_cells.emptyRegistered(state.core_record.id, from, count);
    }
};

/// A stable number that identifies a root. A word's cell records the root the
/// word was written in as a `RootId`, not as a pointer. The value zero
/// (`none`) means that the word was not written in any root, and such a word
/// resolves in core.
///
/// The `Env` issues ids in increasing order and never reuses one. It issues
/// one id for core, one for the session, and one for each module name. A
/// module name keeps the same id no matter how many times the module is
/// registered.
pub const RootId = enum(u32) { none = 0, _ };

/// The number of low bits of a `RootId` that the root index uses as its
/// index.
pub const id_bits: u5 = 24;

/// The root that a `RootId` refers to.
pub const Root = union(enum) {
    /// Core only. Id zero, for a word written in no root, also refers to
    /// core.
    core,
    /// The session's top-level directory.
    session,
    /// Whichever module is registered under this name at the time execution
    /// reaches the word.
    module: intern.ModuleName,
};

/// Identifies one cell in the session's `Env`. A linked word occurrence
/// stores its cell id in its link field. Ids start at 1, are never reused,
/// and are always below `value.quote_flag`.
pub const CellId = enum(u32) { _ };

/// Where a linked word was written: the root the word resolves in, and the
/// word's interned name.
pub const Place = struct {
    root: RootId,
    name: u32,
};

/// The cached resolution of a word, stored in the word's cell.
///
/// `definition` is the definition that the word's place currently resolves
/// to, or null. Null means that the cache is empty, and the word must be
/// resolved by a lookup in the registry's snapshots. `primitive` holds the
/// primitive when the definition is a builtin that does not belong to a
/// module, and null otherwise. Dispatch calls a primitive found there
/// directly, without loading the definition.
///
/// A cell does not own the definition it points to. A directory or a module
/// image owns it.
///
/// Writers and readers: only two kinds of code write a cell. The registry
/// writes cells while it holds its writer lock, and the bootstrap fiber
/// writes cells while it is the only fiber. Any fiber reads cells during a
/// turn, without taking a lock.
///
/// Why a reader never uses a freed definition: a definition is freed only
/// after its owners are reclaimed, and the registry reclaims them through
/// the epoch scheme in `snapshot.Publisher`. That scheme's proof also covers
/// cells, provided that every load and store of a cell field is sequentially
/// consistent. The proof relies on two pairs of operations:
///
/// 1. In one critical section, the registry replaces a snapshot and stores
///    into a cell. Later, an epoch flip loads the reader counts to decide
///    whether superseded snapshots can be reclaimed.
/// 2. A turn increments its epoch's reader count. Later, the turn loads a
///    definition from a cell.
///
/// Each pair is a store followed by a load of a different atomic.
/// Sequential consistency places all four operations in one total order. In
/// that order, either the turn's load comes after the registry's store, so
/// the turn loads the new value, or the flip's load comes after the
/// turn's increment, so the flip loads a nonzero reader count for the
/// turn's epoch and does not reclaim anything the turn may hold. In both cases, a turn never holds a
/// definition after its last owner has been reclaimed.
///
/// Why the two fields can be read separately: `store` writes `definition`
/// first and `primitive` second. Dispatch reads `primitive` first and
/// `definition` second. Each field, read alone, holds a value that was
/// current at some point. If dispatch reads the new `primitive`, a later
/// read of `definition` also returns the new definition, because the new
/// definition was stored first.
pub const CellContent = struct {
    primitive: std.atomic.Value(?PrimitiveImpl) = .init(null),
    definition: std.atomic.Value(?*Definition) = .init(null),

    /// Stores `definition` and the matching `primitive` in the cell.
    fn store(self: *CellContent, definition: ?*Definition) void {
        const primitive: ?PrimitiveImpl = if (definition) |found| switch (found.sealed) {
            .builtin => |code| if (found.root == .module) null else code,
            .source, .native => null,
        } else null;
        self.definition.store(definition, .seq_cst);
        self.primitive.store(primitive, .seq_cst);
    }
};

/// The handle a fiber uses to find a cell's content from a word's link.
/// Finding the content takes one leading-zero count, one load of a shelf
/// address that never changes once it is set, and one index computation.
pub const WordCells = struct {
    shelves: *const [@bitSizeOf(u32)]std.atomic.Value(usize),

    /// Returns the content of the cell that `link` identifies. `link` must be
    /// a cell id: nonzero, and with no flag bits set.
    pub inline fn of(self: WordCells, link: u32) *const CellContent {
        const biased = link + CellTable.first_id_bias;
        // The table stores a shelf's address before it issues any id on that
        // shelf. An id reaches another thread only inside a symbol, and the
        // symbol is handed to that thread through synchronization that orders
        // the address store before this load. So a monotonic load is enough.
        const base = self.shelves[@clz(biased)].load(.monotonic);
        return @ptrFromInt(base +% @as(usize, biased) * @sizeOf(CellContent));
    }
};

/// The cells of one `Env`. There is one cell for each distinct place (root
/// and name). Cells are only appended. A cell is never moved, and it is never
/// freed before the `Env` is torn down.
///
/// Each cell has two parts, stored under the same id in separate arrays:
///
/// - The content (`CellContent`), which dispatch reads. It is sixteen bytes,
///   so four cells' content fits in one cache line.
/// - The `Cell` record, which holds the place, the spelling kind, and the
///   trie links. Only lookup and cell creation read it.
///
/// Both arrays are split into shelves. Each shelf is twice the size of the
/// previous one, so the table grows by adding a shelf and never moves an
/// existing shelf. An id is decoded into a shelf and an offset from the
/// position of its highest set bit. A cell is fully written before its id is
/// returned.
///
/// Code finds or creates the cell for a place while it holds `mutex`. The
/// registry also takes `mutex` while it holds its writer lock. No code takes
/// the registry's writer lock while it holds `mutex`, so the two locks cannot
/// deadlock.
///
/// The cell for a place is found through a hash trie that is threaded
/// through the cells themselves. Each cell is the root of up to four
/// subtrees. A search descends by successive two-bit digits of the hash of
/// the root and name. Because of this, nothing is ever rehashed or moved.
const CellTable = struct {
    const first_shelf_bits = 6;
    const first_id_bias = 1 << first_shelf_bits;
    const shelf_count = @bitSizeOf(u32) - @clz(value.quote_flag) - first_shelf_bits;

    const Cell = struct {
        place: Place,
        /// The ids of the cells at the roots of the four subtrees below this
        /// cell, or zero where a subtree is empty.
        children: [4]u32 = @splat(0),
        /// The kind of spelling that the place's name has as a word: plain,
        /// `core.`-qualified, otherwise qualified, or malformed. It is copied
        /// from the interned name when the cell is created.
        spelling: intern.Spelling,
    };

    mutex: std.Io.Mutex = .init,
    shelves: [shelf_count]std.atomic.Value(?[*]Cell) = @splat(.init(null)),
    /// One entry per content shelf, indexed by the leading-zero count of the
    /// biased ids that the shelf holds. Each entry is the shelf's address
    /// minus the offset of the shelf's first biased id. Adding a biased id
    /// multiplied by `@sizeOf(CellContent)` to the entry gives the address of
    /// that id's content.
    contents: [@bitSizeOf(u32)]std.atomic.Value(usize) = @splat(.init(0)),
    /// The id that the next new cell receives.
    next: u32 = 1,
    /// The id of the cell at the root of the trie, or zero if there are no
    /// cells yet.
    head: u32 = 0,

    comptime {
        // The largest id below the flag bits must fall in the last shelf.
        if (coordinates(value.quote_flag - 1).shelf != shelf_count - 1)
            @compileError("cell shelves do not cover the link's id space");
    }

    /// Decodes an id into its shelf index and its offset within that shelf.
    fn coordinates(raw: u32) struct { shelf: usize, offset: usize } {
        const biased = raw + first_id_bias;
        const top: u5 = @intCast(@bitSizeOf(u32) - 1 - @clz(biased));
        return .{ .shelf = top - first_shelf_bits, .offset = biased - (@as(u32, 1) << top) };
    }

    /// The number of cells in shelf `shelf`.
    fn shelfLength(shelf: usize) usize {
        return @as(usize, 1) << @intCast(shelf + first_shelf_bits);
    }

    fn reader(self: *const CellTable) WordCells {
        return .{ .shelves = &self.contents };
    }

    /// Returns the `Cell` record for id `raw`. This table must have issued
    /// `raw`.
    fn at(self: *const CellTable, raw: u32) *Cell {
        const where = coordinates(raw);
        return &self.shelves[where.shelf].load(.acquire).?[where.offset];
    }

    /// Returns the content for id `raw`, for writing.
    fn content(self: *const CellTable, raw: u32) *CellContent {
        return @constCast(self.reader().of(raw));
    }

    fn hash(root: RootId, name: u32) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&[2]u32{ @backingInt(root), name }));
    }

    /// Returns a pointer to the trie link where the cell for `root` and
    /// `name` is, or where it would be inserted. The link holds zero if there
    /// is no such cell yet. The caller must hold `mutex`.
    fn named(self: *CellTable, root: RootId, name: u32) *u32 {
        var link: *u32 = &self.head;
        var digits = hash(root, name);
        while (link.* != 0) : (digits <<= 2) {
            const cell = self.at(link.*);
            if (cell.place.root == root and cell.place.name == name) break;
            link = &cell.children[@intCast(digits >> 62)];
        }
        return link;
    }

    /// Returns the id of the cell for `place`, and creates the cell if it does
    /// not exist. Fails with `OutOfMemory` if allocation fails or if every id
    /// below the flag bits has been issued.
    fn findOrCreate(self: *CellTable, allocator: std.mem.Allocator, place: Place) error{OutOfMemory}!CellId {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        const link = self.named(place.root, place.name);
        if (link.* != 0) return @fromBackingInt(link.*);
        const raw = self.next;
        if (raw >= value.quote_flag) return error.OutOfMemory;
        const where = coordinates(raw);
        const shelf = self.shelves[where.shelf].load(.acquire) orelse fresh: {
            const length = shelfLength(where.shelf);
            const cells = try allocator.alloc(Cell, length);
            errdefer allocator.free(cells);
            const contents = try allocator.alloc(CellContent, length);
            @memset(contents, .{});
            self.shelves[where.shelf].store(cells.ptr, .release);
            // This shelf holds the biased ids from `length` up to
            // `2 * length - 1`. All of them have the same leading-zero count
            // as `raw + first_id_bias`, so that count indexes the entry.
            self.contents[@clz(raw + first_id_bias)].store(
                @intFromPtr(contents.ptr) -% length * @sizeOf(CellContent),
                .release,
            );
            break :fresh cells.ptr;
        };
        shelf[where.offset] = .{ .place = place, .spelling = intern.spelling(place.name) };
        self.next = raw + 1;
        link.* = raw;
        return @fromBackingInt(raw);
    }

    /// Stores `definition`, or null, in the cell for `root` and `name`, if
    /// that cell exists.
    fn storeNamed(self: *CellTable, root: RootId, name: intern.BindingName, definition: ?*Definition) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        const raw = self.named(root, intern.bindingId(name)).*;
        if (raw != 0) self.content(raw).store(definition);
    }

    /// Sets up to `count` cells to null, starting at id `from`. It skips core
    /// cells, because a module registration cannot change what they resolve
    /// to. A core cell is a cell whose word is spelled with `core.`, wherever
    /// it was written, or a cell whose word is a plain name written in core.
    /// A registration can change what any other cell resolves to. Returns the
    /// id to continue from, or null once every issued cell has been visited.
    fn emptyRegistered(self: *CellTable, core: RootId, from: u32, count: u32) ?u32 {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        const end = @min(self.next, from +| count);
        for (from..end) |raw| {
            const cell = self.at(@intCast(raw));
            const of_core = switch (cell.spelling) {
                .core => true,
                .plain => cell.place.root == core,
                .qualified, .malformed => false,
            };
            if (!of_core) self.content(@intCast(raw)).store(null);
        }
        return if (end == self.next) null else end;
    }

    fn deinit(self: *CellTable, allocator: std.mem.Allocator) void {
        for (&self.shelves, 0..) |*shelf, index| if (shelf.load(.acquire)) |cells| {
            const length = shelfLength(index);
            allocator.free(cells[0..length]);
            const base = self.contents[@clz(@as(u32, @intCast(length)))].load(.monotonic);
            const contents: [*]CellContent = @ptrFromInt(base +% length * @sizeOf(CellContent));
            allocator.free(contents[0..length]);
        };
        self.* = undefined;
    }
};

/// Links each symbol occurrence that a reader produces to the root it was
/// written in. A reader that does not link symbols has no `SymbolLinker`, and
/// every symbol it produces resolves in core.
pub const SymbolLinker = struct {
    state: *EnvState,
    root: RootId,

    /// Returns the link for the word `name` written in this linker's root.
    /// The link is the id of the place's cell. The cell is created the first
    /// time the place is linked.
    pub fn link(self: SymbolLinker, name: u32) error{OutOfMemory}!u32 {
        const id = try self.state.word_cells.findOrCreate(
            self.state.host.allocator(),
            .{ .root = self.root, .name = name },
        );
        return @backingInt(id);
    }
};

/// One issued root id and the root it refers to. A root record is fully
/// written before its id is registered, and it never changes afterward. The
/// `Env` owns every root record until teardown.
const RootRecord = struct {
    id: RootId,
    root: Root,
};

/// The root record for one module name. It is created the first time the name
/// is used, and it stays at the same address until the `Env` is torn down.
const ModuleRootRecord = struct {
    record: RootRecord,
    /// The module records at the tops of the four subtrees below this one, in
    /// the trie that finds a module's record by name. They are read and written
    /// only while `EnvState.modules_mutex` is held. A search descends by
    /// successive two-bit digits of the name's hash, so nothing is rehashed
    /// or moved.
    children: [4]?*ModuleRootRecord = @splat(null),
    /// The module record created before this one. Teardown follows this chain
    /// to free every module record.
    previous: ?*ModuleRootRecord = null,
};

/// A three-level radix table indexed by the low 24 bits of an id. Each page is
/// installed once and kept until the table is torn down, so a reader
/// needs no lock, and a lookup is three atomic loads. Ids are never reused.
fn RadixTable(comptime Id: type, comptime Item: type) type {
    return struct {
        const Self = @This();
        const radix = 256;
        const Leaf = struct {
            entries: [radix]std.atomic.Value(?*Item) = @splat(.init(null)),
        };
        const Branch = struct {
            leaves: [radix]std.atomic.Value(?*Leaf) = @splat(.init(null)),
        };

        mutex: std.Io.Mutex = .init,
        next: std.atomic.Value(u32) = .init(1),
        branches: [radix]std.atomic.Value(?*Branch) = @splat(.init(null)),

        const max_id: u32 = (1 << id_bits) - 1;

        fn coordinates(id: Id) struct { usize, usize, usize } {
            const raw = @backingInt(id);
            std.debug.assert(raw != 0 and raw <= max_id);
            return .{
                @intCast((raw >> 16) & 0xff),
                @intCast((raw >> 8) & 0xff),
                @intCast(raw & 0xff),
            };
        }

        /// Returns the entry for `id`, or null if no entry is registered.
        fn get(self: *const Self, id: Id) ?*Item {
            if (@backingInt(id) > max_id) return null;
            const branch_index, const leaf_index, const entry_index = coordinates(id);
            const branch = self.branches[branch_index].load(.acquire) orelse return null;
            const leaf = branch.leaves[leaf_index].load(.acquire) orelse return null;
            return leaf.entries[entry_index].load(.acquire);
        }

        /// Issues the next id and installs `entry` under it. If a page on the
        /// path to the new id is missing, this function releases the lock,
        /// allocates the page, takes the lock again, and checks the path
        /// again, because another thread may have installed the page or
        /// taken the id in the meantime.
        fn register(
            self: *Self,
            allocator: std.mem.Allocator,
            entry: *Item,
        ) error{OutOfMemory}!Id {
            var branch_candidate: ?*Branch = null;
            var leaf_candidate: ?*Leaf = null;
            defer {
                if (branch_candidate) |unused| allocator.destroy(unused);
                if (leaf_candidate) |unused| allocator.destroy(unused);
            }

            while (true) {
                std.Io.Threaded.mutexLockUncancelable(&self.mutex);
                const raw = self.next.load(.monotonic);
                const id: Id = @fromBackingInt(@intCast(@min(raw, max_id)));
                const branch_index, const leaf_index, _ = coordinates(id);
                const present = self.branches[branch_index].load(.acquire);
                const needs_branch = present == null and branch_candidate == null;
                const needs_leaf = leaf_candidate == null and
                    (present == null or present.?.leaves[leaf_index].load(.acquire) == null);
                if (raw > max_id or !(needs_branch or needs_leaf)) break;
                std.Io.Threaded.mutexUnlock(&self.mutex);
                if (needs_branch) {
                    branch_candidate = try allocator.create(Branch);
                    branch_candidate.?.* = .{};
                }
                if (needs_leaf) {
                    leaf_candidate = try allocator.create(Leaf);
                    leaf_candidate.?.* = .{};
                }
            }
            defer std.Io.Threaded.mutexUnlock(&self.mutex);
            const raw = self.next.load(.monotonic);
            if (raw > max_id) return error.OutOfMemory;
            const id: Id = @fromBackingInt(@intCast(raw));
            const branch_index, const leaf_index, const entry_index = coordinates(id);
            const branch = self.branches[branch_index].load(.acquire) orelse installed: {
                const chosen = branch_candidate.?;
                branch_candidate = null;
                self.branches[branch_index].store(chosen, .release);
                break :installed chosen;
            };
            const leaf = branch.leaves[leaf_index].load(.acquire) orelse installed: {
                const chosen = leaf_candidate.?;
                leaf_candidate = null;
                branch.leaves[leaf_index].store(chosen, .release);
                break :installed chosen;
            };
            std.debug.assert(leaf.entries[entry_index].load(.acquire) == null);
            leaf.entries[entry_index].store(entry, .release);
            self.next.store(raw + 1, .monotonic);
            std.debug.assert(raw >> id_bits == 0);
            return id;
        }

        fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            for (&self.branches) |*branch_pointer| if (branch_pointer.load(.acquire)) |branch| {
                for (&branch.leaves) |*leaf_pointer| if (leaf_pointer.load(.acquire)) |leaf|
                    allocator.destroy(leaf);
                allocator.destroy(branch);
            };
            self.* = .{};
        }
    };
}
const RootIndex = RadixTable(RootId, RootRecord);

/// When the reader lowers `|...|` locals syntax into operations, each
/// operation stores its count or index in the link field with this flag set.
/// There is one operation each for binding, reading, and dropping locals. A
/// link with this flag set does not refer to a place. Cell ids are always
/// below this flag.
pub const local_operand_flag: u32 = 1 << 30;

/// The flag that marks a quoted occurrence; see `value.quote_flag`. Cell ids
/// are always below it. A locals operation has this flag only after it has
/// been stored as data. Running a quoted locals operation pushes the
/// operation itself instead of performing it.
pub const quote_flag: u32 = value.quote_flag;

/// Whether an occurrence is quoted.
pub const isQuoted = value.isQuotedLink;

/// Returns the link of an occurrence with the quote flag cleared.
pub fn unquoted(raw: u32) u32 {
    return if (isQuoted(raw)) raw & ~quote_flag else raw;
}

/// Returns the link field for a locals operation whose count or index is
/// `operand`.
pub fn localOperandLink(operand: u32) u32 {
    std.debug.assert(operand < quote_flag);
    return local_operand_flag | operand;
}

/// Returns the count or index stored in a locals operation's link, or null if
/// the link is not a locals operation. The quote flag is cleared from the
/// result, so a quoted copy of an operation decodes to the same operand.
pub fn localOperand(raw: u32) ?u32 {
    if (raw & local_operand_flag == 0) return null;
    return raw & ~(local_operand_flag | quote_flag);
}

/// What a word's link refers to.
pub const WordTarget = union(enum) {
    /// The interpreter built this word for its own use and did not link it.
    /// It resolves in core.
    unlinked,
    /// A lowered locals operation, with its count or index.
    local: u32,
    /// The id of the cell that records where the word was written.
    cell: CellId,
};

/// Whether `link` is a cell id: nonzero, and with no flag bits set.
pub inline fn isCell(link: u32) bool {
    return link -% 1 < quote_flag - 1;
}

/// Returns what an occurrence's link refers to. A quoted occurrence has the
/// same target as an unquoted one: the quote flag changes how the occurrence
/// runs, not where its name resolves.
pub fn wordTarget(raw_occurrence: u32) WordTarget {
    const raw = unquoted(raw_occurrence);
    if (raw == 0) return .unlinked;
    if (localOperand(raw)) |operand| return .{ .local = operand };
    return .{ .cell = @fromBackingInt(raw) };
}

/// The initial capacity of core's directory.
const core_capacity_hint: usize = 2048;

/// The state behind an `Env` handle.
const EnvState = struct {
    host: *const heap.HostCleanup,
    /// Core's directory. It is filled while core is built, and it is never
    /// modified after core is sealed.
    core: CoreMap,
    core_sealed: bool = false,
    core_record: RootRecord,
    session_record: RootRecord,
    /// The module record at the top of the module trie, or null if no module
    /// name has been used yet.
    modules_head: ?*ModuleRootRecord = null,
    /// The module record created most recently. Following `previous` from it
    /// reaches every module record.
    modules_last: ?*ModuleRootRecord = null,
    modules_mutex: std.Io.Mutex = .init,
    roots: RootIndex = .{},
    word_cells: CellTable = .{},
    cells_claimed: bool = false,
    locals_words: intern.LocalsWords,
    idiom_names: idioms.Names,

    fn publishCore(self: *EnvState, name: intern.BindingName, definition: *Definition) CorePublisher.Error!void {
        // Core is a fixed input, and `core_capacity_hint` leaves ample room
        // for it. A full table therefore means a defect in bootstrap, not a
        // condition that can happen at run time.
        if (self.core.count() * 2 >= self.core.buckets.len) return error.OutOfMemory;
        var lookup = self.core.rawLookup(name);
        const existing = poll.drive(?*Definition, &lookup, .{});
        if (existing != null) return error.Duplicate;
        var put = self.core.putCursor(name, definition);
        _ = poll.drive(bool, &put, .{});
        // Only the bootstrap fiber exists while core is built, so this store
        // cannot race with any reader or any other writer. A private
        // definition is not stored in the cell, because a word with that
        // name does not resolve to a private definition.
        if (definition.visibility == .public) self.word_cells.storeNamed(self.core_record.id, name, definition);
    }
};

/// The environment of one session: core, the root ids, and the cell table.
/// `Env` is an opaque handle to an `EnvState`. `deinit` sets the handle to
/// `consumed`.
pub const Env = enum(usize) {
    consumed = 0,
    _,

    fn privateState(self: *const Env) *EnvState {
        std.debug.assert(self.* != .consumed);
        return @ptrFromInt(@backingInt(self.*));
    }

    pub fn init(host_owner: *heap.HostOwner) error{OutOfMemory}!Env {
        const host = host_owner.cleanup();
        const allocator = host.allocator();
        const locals_words = try intern.LocalsWords.create();
        const idiom_names = try idioms.Names.create();
        var core_init = CoreMap.initCursor(allocator, core_capacity_hint);
        errdefer core_init.deinit();
        const core = while (true) switch (try core_init.advance()) {
            .pending => {},
            .complete => |map| break map,
        };
        const backing = allocator.create(EnvState) catch |err| {
            var owned = core;
            owned.deinit();
            return err;
        };
        backing.* = .{
            .host = host,
            .core = core,
            .locals_words = locals_words,
            .idiom_names = idiom_names,
            .core_record = .{ .id = .none, .root = .core },
            .session_record = .{ .id = .none, .root = .session },
        };
        errdefer {
            backing.roots.deinit(allocator);
            backing.core.deinit();
            allocator.destroy(backing);
        }
        // Core and the session each need a nonzero id. A word linked to
        // either one records that id, and id zero means "no root".
        backing.core_record.id = try backing.roots.register(allocator, &backing.core_record);
        backing.session_record.id = try backing.roots.register(allocator, &backing.session_record);
        return @fromBackingInt(@intCast(@intFromPtr(backing)));
    }

    pub fn deinit(self: *Env) void {
        const backing = self.privateState();
        const allocator = backing.host.allocator();
        const releases = heap.hostDomain(backing.host);
        var entries = backing.core.rawEntries();
        while (true) switch (entries.advance()) {
            .pending => {},
            .item => |entry| entry.value.retireStatic(releases),
            .complete => break,
        };
        // Finish every pending retirement before freeing the `Env`'s own
        // storage. Retiring a definition can release headers, and destroying
        // a header can access cells that the `Env` owns.
        backing.host.drain();
        backing.core.deinit();
        var issued = backing.modules_last;
        while (issued) |record| {
            issued = record.previous;
            allocator.destroy(record);
        }
        backing.roots.deinit(allocator);
        backing.word_cells.deinit(allocator);
        allocator.destroy(backing);
        self.* = .consumed;
    }

    pub fn coreRootId(self: *const Env) RootId {
        return self.privateState().core_record.id;
    }

    pub fn sessionRootId(self: *const Env) RootId {
        return self.privateState().session_record.id;
    }

    /// Returns the root of module `name`, and creates it on first use. The
    /// root is kept until teardown. Every registration of the name, and all
    /// code that runs as that module, uses the same root.
    pub fn moduleRoot(self: *Env, name: intern.ModuleName) error{OutOfMemory}!ModuleIdentity {
        const backing = self.privateState();
        const allocator = backing.host.allocator();
        std.Io.Threaded.mutexLockUncancelable(&backing.modules_mutex);
        defer std.Io.Threaded.mutexUnlock(&backing.modules_mutex);
        var link: *?*ModuleRootRecord = &backing.modules_head;
        var digits = std.hash.Wyhash.hash(0, std.mem.asBytes(&name));
        while (link.*) |module| : (digits <<= 2) {
            if (module.record.root.module == name) return .{ .name = name, .id = module.record.id };
            link = &module.children[@intCast(digits >> 62)];
        }
        const module = try allocator.create(ModuleRootRecord);
        errdefer allocator.destroy(module);
        module.* = .{
            .record = .{ .id = .none, .root = .{ .module = name } },
            .previous = backing.modules_last,
        };
        // The record is fully written before it has an id. `register` is the
        // only place where an id becomes visible to lock-free readers of the
        // root index. Other code finds the root only through the trie,
        // and the trie holds the record only after `register` returns.
        module.record.id = try backing.roots.register(allocator, &module.record);
        backing.modules_last = module;
        link.* = module;
        return .{ .name = name, .id = module.record.id };
    }

    /// The release domain that definitions retire into.
    pub fn releaseDomain(self: *const Env) *heap.ReleaseDomain {
        return heap.hostDomain(self.privateState().host);
    }

    /// Returns a linker for words written in the root that `root` identifies.
    pub fn linker(self: *const Env, root: RootId) SymbolLinker {
        return .{ .state = self.privateState(), .root = root };
    }

    /// Returns where the word with cell id `id` was written. This is an array
    /// index: it needs no hash and no lock.
    pub fn place(self: *const Env, id: CellId) Place {
        return self.privateState().word_cells.at(@backingInt(id)).place;
    }

    /// Returns the handle a fiber uses to read this `Env`'s cells.
    pub fn wordCells(self: *const Env) WordCells {
        return self.privateState().word_cells.reader();
    }

    /// Returns the only capability to write this `Env`'s cells. The registry
    /// calls this once.
    pub fn claimCells(self: *Env) CellPublisher {
        const backing = self.privateState();
        std.debug.assert(!backing.cells_claimed);
        backing.cells_claimed = true;
        return @fromBackingInt(@intCast(@intFromPtr(backing)));
    }

    /// Returns the spelling kind of the word with cell id `id`.
    pub fn spelling(self: *const Env, id: CellId) intern.Spelling {
        return self.privateState().word_cells.at(@backingInt(id)).spelling;
    }

    /// Returns the root that a root id refers to.
    pub fn rootOf(self: *const Env, id: RootId) Root {
        if (id == .none) return .core;
        return self.privateState().roots.get(id).?.root;
    }

    /// Starts one lookup in core's directory. No lock is needed: core is never
    /// modified after it is sealed, and before that only the bootstrap fiber
    /// writes it.
    pub fn coreLookup(self: *const Env, name: intern.BindingName) CoreMap.RawLookupCursor {
        return self.privateState().core.rawLookup(name);
    }

    /// Whether `name` is a public core word. A definition of the same name in
    /// another root shadows the core word for code written in that root. This
    /// is one probe of core's sealed directory.
    pub fn isPublicCoreName(self: *const Env, name: intern.BindingName) bool {
        var cursor = self.coreLookup(name);
        while (true) switch (cursor.advance()) {
            .pending => {},
            .complete => |found| return if (found) |definition| definition.visibility == .public else false,
        };
    }

    /// Returns a cursor over core's entries.
    pub fn coreEntries(self: *const Env) CoreMap.RawEntryCursor {
        return self.privateState().core.rawEntries();
    }

    /// The reserved words that implement locals. They can be bound without a
    /// lookup in any root.
    pub fn localsWords(self: *const Env) intern.LocalsWords {
        return self.privateState().locals_words;
    }

    /// The interned names of the words that idiom recognition compares
    /// against.
    pub fn idiomNames(self: *const Env) *const idioms.Names {
        return &self.privateState().idiom_names;
    }

    /// Creates an `Env` together with the one capability that can build its
    /// core.
    pub fn initBuilding(host_owner: *heap.HostOwner) error{OutOfMemory}!struct { Env, BuildingEnv } {
        const environment = try init(host_owner);
        return .{ environment, BuildingEnv.init(environment) };
    }
};

comptime {
    heap.requireOpaqueHostRoot(Env, EnvState);
    heap.requireOpaqueMutation(BuildingEnv);
}

/// A typestate capability that exists only while publishing into core is
/// allowed. `finish` consumes the capability and seals core.
pub const BuildingEnv = enum(usize) {
    invalid = 0,
    _,

    fn init(environment: Env) BuildingEnv {
        return @fromBackingInt(@backingInt(environment));
    }

    fn target(self: BuildingEnv) Env {
        std.debug.assert(self != .invalid);
        return @fromBackingInt(@backingInt(self));
    }

    /// A builtin word that was checked at compile time. Only this factory can
    /// pair a word's written metadata with its validated effect, so
    /// installation at run time never accepts a word that was not checked.
    const StaticBuiltin = opaque {
        const Data = struct {
            definition: BuiltinWord,
        };

        fn init(comptime definition: BuiltinWord) *const StaticBuiltin {
            const data = comptime blk: {
                assertStaticBuiltin(definition);
                break :blk Data{ .definition = definition };
            };
            return @ptrCast(&data);
        }

        fn install(self: *const StaticBuiltin, builder: *BuildingEnv) error{OutOfMemory}!void {
            const data: *const Data = @ptrCast(@alignCast(self));
            const definition = data.definition;
            const install_name = intern.internReservedNamespace(definition.name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidName => unreachable,
            };
            var environment = builder.target();
            const state = environment.privateState();
            const allocator = state.host.allocator();
            const releases = heap.hostDomain(state.host);
            const document_value = try machine.stringValue(allocator, releases, definition.doc);
            defer releases.releaseValue(document_value);
            const effect_value: ?value.Value = if (definition.effect) |source|
                try builtinEffectValue(allocator, releases, source)
            else
                null;
            defer if (effect_value) |item| releases.releaseValue(item);
            const created = try Definition.create(allocator, .{ .builtin = definition.primitive }, .{
                // `assertStaticBuiltin` already checked this effect text
                // against the same grammar at compile time, so parsing
                // cannot fail.
                .effect = if (effect_value) |item| ValidatedEffect.parse(item.list).? else null,
                .doc = documentation(document_value.list).?,
                .root = .core,
            });
            state.publishCore(install_name, created) catch |err| {
                created.retireStatic(releases);
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.Sealed, error.Duplicate => unreachable,
                };
            };
        }
    };

    /// Installs one builtin word into core.
    pub fn installBuiltin(self: *BuildingEnv, comptime definition: BuiltinWord) error{OutOfMemory}!void {
        return StaticBuiltin.init(definition).install(self);
    }

    /// Installs builtin words into core. Duplicate names are rejected at
    /// compile time.
    pub fn installBuiltins(self: *BuildingEnv, comptime definitions: []const BuiltinWord) error{OutOfMemory}!void {
        const descriptors = comptime blk: {
            @setEvalBranchQuota(100_000);
            var result: [definitions.len]*const StaticBuiltin = undefined;
            for (definitions, 0..) |definition, index| {
                for (definitions[0..index]) |prior| {
                    if (std.mem.eql(u8, prior.name, definition.name)) {
                        @compileError("duplicate builtin namespace name: " ++ definition.name);
                    }
                }
                result[index] = StaticBuiltin.init(definition);
            }
            break :blk result;
        };
        for (descriptors) |descriptor| {
            try descriptor.install(self);
        }
    }

    /// Returns the `Env` under construction, for the bootstrap fiber that
    /// evaluates the prelude in it. The returned `Env` cannot publish into
    /// core; only this capability can.
    pub fn runtime(self: *const BuildingEnv) Env {
        return self.target();
    }

    /// Returns the capability that the bootstrap fiber uses to publish the
    /// prelude's definitions into core while it evaluates them. The
    /// capability fails once core is sealed.
    pub fn corePublisher(self: *BuildingEnv) CorePublisher {
        var environment = self.target();
        return .init(environment.privateState());
    }

    /// Seals core and invalidates this capability.
    pub fn finish(self: *BuildingEnv) void {
        var environment = self.target();
        environment.privateState().core_sealed = true;
        self.* = .invalid;
    }
};

/// Checks at compile time that `name` is a valid builtin name: a valid symbol
/// segment that is not reserved.
pub fn assertStaticNamespace(comptime name: []const u8) void {
    if (intern.isReservedBytes(name) or !lexer.validSymbolSegment(name)) {
        @compileError("invalid builtin namespace name: " ++ name);
    }
}

/// Checks at compile time that `name` is a valid embedded module name: one or
/// more segments separated by dots, where each segment is a valid symbol
/// segment that is not reserved.
pub fn assertStaticModuleName(comptime name: []const u8) void {
    @setEvalBranchQuota(10_000);
    if (name.len == 0) @compileError("embedded module name must be nonempty");
    var segment_start: usize = 0;
    for (name, 0..) |byte, index| {
        if (byte != '.') continue;
        if (index == segment_start or
            intern.isReservedBytes(name[segment_start..index]) or
            !lexer.validSymbolSegment(name[segment_start..index]))
        {
            @compileError("invalid embedded module name: " ++ name);
        }
        segment_start = index + 1;
    }
    if (segment_start == name.len or
        intern.isReservedBytes(name[segment_start..]) or
        !lexer.validSymbolSegment(name[segment_start..]))
    {
        @compileError("invalid embedded module name: " ++ name);
    }
}

test "env: a module name keeps one root id, issued monotonically" {
    var host = heap.HostOwner.init(std.testing.allocator);
    defer host.cleanup().drain();
    var container = try Env.init(&host);
    defer container.deinit();

    const issued = RootIndex.radix + 3;
    var previous: u32 = @backingInt(container.sessionRootId());
    for (0..issued) |index| {
        var spelling: [24]u8 = undefined;
        const name = try intern.internModuleName(try std.fmt.bufPrint(&spelling, "scope-probe-{d}", .{index}));
        const identity = try container.moduleRoot(name);
        // Asking again for the same name returns the id it received first.
        try std.testing.expectEqual(identity, try container.moduleRoot(name));
        try std.testing.expectEqual(name, identity.name);
        const id = identity.id;
        try std.testing.expectEqual(Root{ .module = name }, container.rootOf(id));
        const raw = @backingInt(id);
        try std.testing.expect(raw != 0);
        try std.testing.expect(raw <= RootIndex.max_id);
        try std.testing.expect(raw > previous);
        previous = raw;
    }
}

test "env: a root and name link to one cell below the flag bits" {
    var host = heap.HostOwner.init(std.testing.allocator);
    defer host.cleanup().drain();
    var container = try Env.init(&host);
    defer container.deinit();

    const session = container.linker(container.sessionRootId());
    // Use enough names to fill the first shelves of the table and start
    // later ones.
    var names: [1000]u32 = undefined;
    for (&names, 0..) |*name, index| {
        var spelled: [16]u8 = undefined;
        name.* = try intern.intern(try std.fmt.bufPrint(&spelled, "cell-test-{d}", .{index}));
    }
    var previous: u32 = 0;
    for (names) |name| {
        const link = try session.link(name);
        try std.testing.expect(link > previous);
        try std.testing.expect(link < value.quote_flag);
        try std.testing.expectEqual(WordTarget{ .cell = @fromBackingInt(link) }, wordTarget(link | quote_flag));
        previous = link;
    }
    for (names) |name| {
        const link = try session.link(name);
        try std.testing.expect(link <= previous);
        const written = container.place(@fromBackingInt(link));
        try std.testing.expectEqual(container.sessionRootId(), written.root);
        try std.testing.expectEqual(name, written.name);
    }
    // The same name written in a different root gets a different cell.
    const other_root = try container.linker(container.coreRootId()).link(names[0]);
    try std.testing.expect(other_root > previous);
    try std.testing.expectEqual(container.coreRootId(), container.place(@fromBackingInt(other_root)).root);
}
