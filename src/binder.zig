//! Name resolution. A word occurrence's link identifies a cell, and the cell's
//! place records the root that the word was written in. When execution
//! reaches the word, the word is resolved in that root against one view that
//! the caller captured.
//!
//! Nothing resolves a word earlier than that. A definition is published
//! without its body being read, so a word that resolves to nothing fails only
//! when it is called.
const std = @import("std");
const value = @import("value.zig");
const poll = @import("poll.zig");
const intern = @import("intern.zig");
const env = @import("env.zig");
const modules = @import("modules.zig");
const machine = @import("machine.zig");

/// The lookup chain that a miss reports.
pub const LookupChain = machine.LookupChain;

/// Everything that a resolution reads besides the word: the captured view,
/// and the environment that is used to find modules.
pub const Context = struct {
    environment: *env.Env,
    /// The captured view. The holder of the context owns it and releases it
    /// with `deinit`.
    view: modules.View,

    pub fn deinit(self: *Context) void {
        self.view.deinit();
        self.* = undefined;
    }
};

/// Why resolving one word did not produce a definition.
pub const Miss = union(enum) {
    /// Nothing by that name is visible along the chain searched.
    unresolved: LookupChain,
    /// A well-formed qualified name whose module is not registered.
    unregistered_module: UnregisteredModule,
    /// Following name aliases did not reach a definition.
    alias_cycle,
};

/// A qualified name's module that is not registered.
pub const UnregisteredModule = struct { name: intern.ModuleName };

/// The result of resolving one word. A resolved definition is borrowed, and
/// it is valid while the context's view is held.
pub const Outcome = union(enum) {
    resolved: *env.Definition,
    missed: Miss,
};

/// A cursor that resolves one word occurrence. The kind of the word's
/// spelling was decided when the name was interned, so a resolution does not
/// scan the spelling. Instead, it begins at the lookup that the spelling's
/// kind selects.
pub const Resolver = struct {
    pub const Progress = poll.Progress(Outcome);

    name: u32,
    root: env.Root,
    spelling: intern.Spelling,
    phase: Phase = .begin,
    work: Work = .none,
    /// The module and binding of the current qualified lookup. The target is
    /// first the word's own spelling, and then each alias that the resolver
    /// follows.
    target: ?Target = null,
    /// The saved hop for Brent's cycle detection over alias hops. A hop that
    /// repeats the saved hop proves a cycle, and the saved hop moves forward
    /// at each power of two. Because of this, an acyclic chain of any length
    /// still resolves.
    saved_hop: ?Target = null,
    hops: u64 = 0,
    hop_power: u64 = 1,
    /// The alias that the word's own spelling found, when the first entry
    /// that the resolver reached was an alias rather than a definition.
    /// Aliases that the resolver follows after the first are not recorded.
    entry_alias: ?env.Alias = null,
    /// Whether the resolver has followed an alias yet.
    followed_alias: bool = false,

    const Target = struct { module: intern.ModuleName, binding: intern.BindingName };

    const Phase = enum {
        begin,
        acquire,
        export_lookup,
        core_lookup,
        own_acquire,
        own_lookup,
        complete,
    };

    const Work = union(enum) {
        none,
        acquisition: modules.ModuleCursor,
        own_acquisition: modules.ModuleCursor,
        export_lookup: env.NameMap.RawLookupCursor,
        core_lookup: env.CoreMap.RawLookupCursor,

        fn deinit(self: *Work) void {
            switch (self.*) {
                .none, .acquisition, .own_acquisition, .export_lookup, .core_lookup => {},
            }
            self.* = .none;
        }
    };

    /// Creates a resolver for the word whose cell is `id`, in the root and
    /// with the spelling of that cell's place.
    pub fn init(context: *const Context, id: env.CellId) Resolver {
        const environment = context.environment;
        const place = environment.place(id);
        return .{
            .name = place.name,
            .root = environment.rootOf(place.root),
            .spelling = environment.spelling(id),
        };
    }

    pub fn deinit(self: *Resolver) void {
        self.work.deinit();
        self.* = undefined;
    }

    fn finish(self: *Resolver, outcome: Outcome) Progress {
        self.work.deinit();
        self.phase = .complete;
        return .{ .complete = outcome };
    }

    fn miss(self: *Resolver, reason: Miss) Progress {
        return self.finish(.{ .missed = reason });
    }

    fn found(self: *Resolver, definition: *env.Definition) Progress {
        return self.finish(.{ .resolved = definition });
    }

    fn plainChain(self: *const Resolver) LookupChain {
        return switch (self.root) {
            .core => .core,
            .session => .session,
            .module => .module,
        };
    }

    /// Begins the plain lookup of the word's own name in its root.
    fn beginPlain(self: *Resolver, context: *const Context) Progress {
        const binding: intern.BindingName = @fromBackingInt(self.name);
        switch (self.root) {
            .core => return self.beginCore(context, binding),
            .session => {
                const entry = context.view.sessionFind(binding) orelse return self.beginCore(context, binding);
                return self.follow(context, entry, false);
            },
            .module => |name| {
                self.work = .{ .own_acquisition = context.view.moduleCursor(name) };
                self.phase = .own_acquire;
                return .pending;
            },
        }
    }

    fn beginCore(self: *Resolver, context: *const Context, binding: intern.BindingName) Progress {
        self.work = .{ .core_lookup = context.environment.coreLookup(binding) };
        self.phase = .core_lookup;
        return .pending;
    }

    /// Follows one directory entry. A definition entry resolves to that
    /// definition, and an alias entry resolves as the qualified name that the
    /// alias records.
    fn follow(self: *Resolver, context: *const Context, entry: env.Entry, require_public: bool) Progress {
        switch (entry) {
            .definition => |definition| {
                if (require_public and definition.visibility != .public)
                    return self.miss(.{ .unresolved = .qualified });
                return self.found(definition);
            },
            .alias => |alias| return self.followAlias(context, alias, require_public),
        }
    }

    fn followAlias(self: *Resolver, context: *const Context, alias: env.Alias, require_public: bool) Progress {
        if (require_public and alias.visibility != .public)
            return self.miss(.{ .unresolved = .qualified });
        if (!self.followed_alias) self.entry_alias = alias;
        self.followed_alias = true;
        // `core` is a root, not a registered module, so an alias into it
        // resolves the same way that the spelling `core.x` does.
        if (intern.isReservedRegistryBytes(intern.get(intern.moduleId(alias.module)))) {
            self.work.deinit();
            self.root = .core;
            return self.beginCore(context, alias.binding);
        }
        const target: Target = .{ .module = alias.module, .binding = alias.binding };
        self.target = target;
        const hop = target;
        if (self.saved_hop) |saved| if (std.meta.eql(saved, hop)) return self.miss(.alias_cycle);
        self.hops += 1;
        if (self.hops == self.hop_power) {
            self.saved_hop = hop;
            self.hop_power *|= 2;
            self.hops = 0;
        }
        return self.beginAcquire(context);
    }

    fn beginAcquire(self: *Resolver, context: *const Context) Progress {
        self.work.deinit();
        self.work = .{ .acquisition = context.view.moduleCursor(self.target.?.module) };
        self.phase = .acquire;
        return .pending;
    }

    pub fn advance(self: *Resolver, context: *const Context) Progress {
        return switch (self.phase) {
            .begin => switch (self.spelling) {
                .plain => self.beginPlain(context),
                .core => |binding| core: {
                    self.root = .core;
                    break :core self.beginCore(context, binding);
                },
                .qualified => |parts| qualified: {
                    self.target = .{ .module = parts.module, .binding = parts.binding };
                    break :qualified self.beginAcquire(context);
                },
                .malformed => self.miss(.{ .unresolved = .qualified }),
            },
            .acquire => switch (self.work.acquisition.advance()) {
                .pending => .pending,
                .complete => |maybe_generation| {
                    self.work.deinit();
                    const generation = maybe_generation orelse return self.miss(.{ .unregistered_module = .{
                        .name = self.target.?.module,
                    } });
                    self.work = .{ .export_lookup = generation.lookupCursor(self.target.?.binding) };
                    self.phase = .export_lookup;
                    return .pending;
                },
            },
            .export_lookup => switch (self.work.export_lookup.advance()) {
                .pending => .pending,
                .complete => |maybe_entry| {
                    const entry = maybe_entry orelse return self.miss(.{ .unresolved = .qualified });
                    return self.follow(context, entry, true);
                },
            },
            .core_lookup => switch (self.work.core_lookup.advance()) {
                .pending => .pending,
                .complete => |maybe_definition| {
                    const definition = maybe_definition orelse return self.miss(.{ .unresolved = self.plainChain() });
                    // A private core binding is reachable only from core's own
                    // definitions, and never by a plain or qualified word.
                    if (definition.visibility == .private) return self.miss(.{ .unresolved = self.plainChain() });
                    return self.found(definition);
                },
            },
            .own_acquire => switch (self.work.own_acquisition.advance()) {
                .pending => .pending,
                .complete => |maybe_generation| {
                    self.work.deinit();
                    const binding: intern.BindingName = @fromBackingInt(self.name);
                    const generation = maybe_generation orelse return self.beginCore(context, binding);
                    self.work = .{ .export_lookup = generation.lookupCursor(binding) };
                    self.phase = .own_lookup;
                    return .pending;
                },
            },
            .own_lookup => switch (self.work.export_lookup.advance()) {
                .pending => .pending,
                .complete => |maybe_entry| {
                    const entry = maybe_entry orelse {
                        self.work.deinit();
                        return self.beginCore(context, @fromBackingInt(self.name));
                    };
                    return self.follow(context, entry, false);
                },
            },
            .complete => unreachable,
        };
    }
};

/// Returns the word occurrence that `form` executes as, or null when the form
/// is data: a non-symbol value, a quoted symbol, or a lowered locals
/// operation.
pub fn executableWord(form: value.Value) ?value.Symbol {
    const word = switch (form) {
        .symbol => |symbol| symbol,
        else => return null,
    };
    if (env.isQuoted(word.link)) return null;
    if (env.localOperand(word.link) != null) return null;
    return word;
}
