//! The frame machine: a defunctionalized CEK evaluator that runs each fiber,
//! together with failure unwinding to boundaries and the construction of
//! error dicts.
const std = @import("std");
const session_options = @import("session_options");
const value = @import("value.zig");
const heap = @import("heap.zig");
const list = @import("list.zig");
const dict = @import("dict.zig");
const intern = @import("intern.zig");
const spans = @import("spans.zig");
const env = @import("env.zig");
const modules = @import("modules.zig");
const native_call = @import("native_call.zig");
const native_module = @import("native_module.zig");
const reader = @import("reader.zig");
const poll_api = @import("poll.zig");
const turn_core = @import("turn_core.zig");
const kernel_storage = @import("kernel_storage.zig");
const console_api = @import("console.zig");
const standard_streams = @import("standard_streams.zig");
const module_search = @import("module_search.zig");
const external = @import("external.zig");
const scheduler_api = @import("scheduler.zig");
const idioms = @import("idioms.zig");
const binder = @import("binder.zig");
const reflection = @import("reflection.zig");
const error_values = @import("error_value.zig");
const park_api = @import("park.zig");
const resolution_plan = @import("resolution_plan.zig");
const module_lookup = @import("module_lookup.zig");
const load = @import("load.zig");
const failure_driver = @import("failure.zig");
const module_construction = @import("module_construction.zig");
const floor_api = @import("floor.zig");
const SoftFloor = floor_api.SoftFloor;
pub const Value = value.Value;
pub const Header = value.ListHandle;
pub const MachineError = error{ OutOfMemory, Ecl };
/// The trace word that denotes no named activation. A trace word is either a
/// plain interned name or a module-local name qualified by the registration
/// through which it was reached, so `none` is the only value that spells
/// neither.
const no_word: intern.TraceWord = .none;
const max_frame_count = std.math.maxInt(u32);
const FrameIndex = enum(u32) { _ };
const EffectCheckIndex = enum(u32) { _ };
const ApplicationFrameIndex = enum(u32) { _ };
const ApplicationProvenanceNonce = enum(u32) { _ };
var next_application_provenance_nonce: std.atomic.Value(u64) = .init(1);
const fuel_quantum: u32 = 1024;
pub const kernel_poll_quantum: u32 = 65_536;
pub const IdiomMode = enum { automatic, generic_only };
pub const ErrorKind = enum {
    underflow,
    undefined_word,
    type,
    shape,
    conform,
    overflow,
    domain,
    contract,
    parse,
    io,
    cancelled,
    timeout,
    user,
    /// Returns the symbol spelling of the error kind. The spec defines a
    /// closed set of kinds, so this switch has no `else` arm that could
    /// silently accept a new kind. A hyphenated addition would still need its
    /// own arm.
    pub fn symbol(self: ErrorKind) []const u8 {
        return switch (self) {
            .undefined_word => "undefined-word",
            else => @tagName(self),
        };
    }
};
pub const ErrorSite = struct {
    code: *Header,
    index: u32,
};
const OwnedCode = struct {
    header: ?*Header,

    fn retain(header: *Header) OwnedCode {
        heap.incRef(header);
        return .{ .header = header };
    }
    fn initOwned(header: *Header) OwnedCode {
        return .{ .header = header };
    }
    fn borrow(self: *const OwnedCode) *Header {
        return self.header.?;
    }
    fn take(self: *OwnedCode) *Header {
        const header = self.header.?;
        self.header = null;
        return header;
    }
    fn replaceBorrowed(self: *OwnedCode, releases: *heap.ReleaseDomain, header: *Header) void {
        heap.incRef(header);
        releases.releaseHeader(self.header.?);
        self.header = header;
    }
    fn deinit(self: *OwnedCode, releases: *heap.ReleaseDomain) void {
        if (self.header) |header| releases.releaseHeader(header);
        self.header = null;
    }
};
/// An optional dynamically selected quotation, owned by exactly one
/// application frame. The driver continues to own the original quotation.
/// This field is filled only by moving a reference that an Eval already
/// owns.
const ApplicationSelection = struct {
    /// The code of the newest dynamically applied Eval, borrowed until that
    /// Eval completes. Comparing pointers lets an older suspended selection
    /// detect that it is stale without a counter or another owned
    /// reference.
    latest: ?*Header = null,
    owned: ?*Header = null,

    fn selectBorrowed(self: *ApplicationSelection, code: *Header) void {
        self.latest = code;
    }

    /// Moves a reference that an Eval owns into the application frame. The
    /// release of a prior selection here replaces the release that the prior
    /// selection would otherwise have received when its Eval completed. As a
    /// result, tracking the selection adds no reference-count operations to a
    /// successful application.
    fn completeOwned(
        self: *ApplicationSelection,
        releases: *heap.ReleaseDomain,
        code: *Header,
    ) void {
        if (self.latest != code) {
            releases.releaseHeader(code);
            return;
        }
        if (self.owned) |previous| releases.releaseHeader(previous);
        self.owned = code;
    }
    fn takeFailureSite(self: *ApplicationSelection, fallback: *Header) OwnedCode {
        if (self.takeSelected()) |selected| return selected;
        return .retain(fallback);
    }
    fn takeSelected(self: *ApplicationSelection) ?OwnedCode {
        const selected = self.owned orelse return null;
        self.owned = null;
        return .initOwned(selected);
    }
    fn deinit(self: *ApplicationSelection, releases: *heap.ReleaseDomain) void {
        if (self.owned) |selected| releases.releaseHeader(selected);
        self.* = .{};
    }
};
/// An opaque capability that lets a callback consume the candidate of exactly
/// the application that just completed. A generic driver can return it to
/// the machine on a contract failure, but cannot construct or retarget it.
pub const ApplicationContractSite = opaque {};
const ApplicationDepths = struct {
    seeded: usize,
    expected: usize,
    observed: usize,
};
const FailureSite = union(enum) {
    token: ErrorSite,
    contract_quotation: OwnedCode,
    explicit_location: struct {
        source_name: []u8,
        span: reader.Span,
    },

    fn deinit(self: *FailureSite, releases: *heap.ReleaseDomain) void {
        switch (self.*) {
            .token => {},
            .contract_quotation => |*candidate| candidate.deinit(releases),
            .explicit_location => |location| releases.allocator.free(location.source_name),
        }
        self.* = undefined;
    }
};
/// The place where a fiber's root activation runs.
const RootEntry = union(enum) {
    /// A root, by its id: the session root for a root fiber, core for the
    /// bootstrap fiber, and the spawner's root for a task fiber.
    root: env.RootId,
    /// One registered module's own code, with the registrant of the
    /// registration that it was read from.
    module: modules.ModuleRoot,
};
/// The role of a fiber, which determines what the fiber may do. A root fiber
/// runs a host submission or a host-driven load, and it may define words. A
/// task fiber runs in its spawner's root without owning that root, so it may
/// not define words. The bootstrap fiber builds the prelude before any
/// scheduler exists, and while it does so it alone holds the authority to
/// publish into core.
pub const Role = union(enum) {
    bootstrap: env.CorePublisher,
    root: Membership,
    task: Membership,

    /// The scheduler a fiber runs under and the task scope it owns.
    pub const Membership = struct {
        scheduler: *const scheduler_api.WorkerScheduler,
        scope: *scheduler_api.TaskScope,
    };
};

const ErrorDataKey = enum {
    needed,
    available,
    name,
    path,
    seeded,
    observed,
    expected,
    index,
    key,
    left,
    right,
    scope,
    operation,
    root,
    reason,
    @"source-root",
    @"source-path",
    @"destination-root",
    @"destination-path",
    address,
    port,
};
const ErrorData = struct {
    key: union(enum) { builtin: ErrorDataKey, symbol: u32 },
    value: Value,
};
const empty_error_data = ErrorData{ .key = .{ .builtin = .needed }, .value = .{ .int = 0 } };
/// Provenance attached to one filesystem failure. The values are borrowed,
/// and the pending failure retains the values that it records.
const FilesystemErrorData = struct {
    operation: Value,
    reason: Value,
    target: union(enum) {
        single: struct { root: Value, path: Value },
        transfer: struct {
            source_root: Value,
            source_path: Value,
            destination_root: Value,
            destination_path: Value,
        },
    },
};
/// The payload of a pending ECL failure. A Zig error has no payload, so the
/// fiber stores this payload, which needs no allocation, until an unwind
/// builds the language's error dict from it.
pub const EclErr = struct {
    kind: ErrorKind,
    message: [512]u8 = @splat(0),
    message_len: usize = 0,
    word: ?intern.TraceWord = null,
    trace_parent: ?intern.TraceWord = null,
    /// Whether a failure in `word` is reported at its caller. The call site
    /// itself is not kept, because the activation that held it may be
    /// released first.
    word_attribution: env.Attribution = .own,
    /// Whether a failure in `trace_parent` is reported at its caller.
    trace_parent_attribution: env.Attribution = .own,
    site: ?FailureSite = null,
    data: [6]ErrorData = @splat(empty_error_data),
    data_len: usize = 0,
    raised: ?Value = null,
    pub fn init(kind: ErrorKind, message: []const u8) EclErr {
        var result = EclErr{ .kind = kind };
        result.setMessage(message);
        return result;
    }
    fn initFmt(
        kind: ErrorKind,
        comptime format: []const u8,
        args: anytype,
    ) EclErr {
        var result = EclErr{ .kind = kind };
        result.setMessageFmt(format, args);
        return result;
    }
    pub fn text(self: *const EclErr) []const u8 {
        return self.message[0..self.message_len];
    }
    fn addData(self: *EclErr, key: ErrorDataKey, item: Value) void {
        std.debug.assert(self.data_len < self.data.len);
        heap.retainValue(item);
        self.data[self.data_len] = .{ .key = .{ .builtin = key }, .value = item };
        self.data_len += 1;
    }
    fn setMessage(self: *EclErr, message: []const u8) void {
        const fallback = "language error (diagnostic too long)";
        const selected = if (message.len <= self.message.len) message else fallback;
        @memcpy(self.message[0..selected.len], selected);
        self.message_len = selected.len;
    }
    fn setMessageFmt(
        self: *EclErr,
        comptime format: []const u8,
        args: anytype,
    ) void {
        const rendered = std.fmt.bufPrint(&self.message, format, args) catch {
            self.setMessage("language error (diagnostic too long)");
            return;
        };
        self.message_len = rendered.len;
    }
    pub fn retire(self: *EclErr, releases: *heap.ReleaseDomain) void {
        for (self.data[0..self.data_len]) |entry| releases.releaseValue(entry.value);
        if (self.raised) |raised| releases.releaseValue(raised);
        if (self.site) |*site| site.deinit(releases);
        self.site = null;
    }
};

const ErrorValueCursor = error_values.ErrorValueCursor;
const ResolvedTrace = error_values.ResolvedTrace;
pub fn errorValue(
    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    failure: *EclErr,
    resolved: ResolvedTrace,
    location: ?spans.LocatedSpan,
) error{OutOfMemory}!Value {
    var work = poll_api.unbounded();
    // An error always holds `sites`, parallel to its trace, even when both are
    // empty.
    var sites_cursor = error_values.SitesCursor.init(allocator, releases, &.{});
    defer sites_cursor.retire();
    var complete = resolved;
    var sites: ?Value = null;
    defer if (sites) |item| releases.releaseValue(item);
    if (resolved.sites == null and resolved.trace.len == 0) {
        sites = try poll_api.driveFallible(Value, &sites_cursor, .{&work});
        complete.sites = sites;
    }
    var cursor = ErrorValueCursor.init(allocator, failure, complete, location);
    defer cursor.retire(releases);
    return poll_api.driveFallible(Value, &cursor, .{&work});
}
pub fn stringValue(
    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    bytes: []const u8,
) error{OutOfMemory}!Value {
    var materializer = kernel_storage.TextMaterializer.init(allocator, bytes);
    defer materializer.retire(releases);
    var work = poll_api.unbounded();
    return poll_api.driveFallible(Value, &materializer, .{&work});
}
/// How an evaluation holds the code that it runs. Every evaluation resolves
/// each word when execution reaches it, against the definitions that are
/// current at that time.
const Program = union(enum) {
    /// The evaluation owns one reference to its code: top-level source, or a
    /// quotation applied at run time.
    owned,
    /// The enclosing application frame owns the code for its whole
    /// invocation. The frame is beneath this evaluation and outlives it, so
    /// the evaluation borrows the code.
    borrowed,
    /// A definition's body. Its code is borrowed from the definition, which
    /// the evaluation keeps alive by holding the executable's owner.
    definition: *const env.Executable,

    fn release(self: Program, releases: *heap.ReleaseDomain, code: *Header) void {
        switch (self) {
            .owned => releases.releaseHeader(code),
            .definition => |executable| executable.owner().release(releases),
            .borrowed => {},
        }
    }
};
/// The code that a call site points into, held the way its evaluation held
/// it. When a caller stays suspended beneath its callee, the callee borrows
/// the caller's code. When a tail call retires the caller, the caller moves
/// its reference to the callee instead of releasing it. As a result,
/// recording the call site costs no reference-count operation.
const CallerCode = struct {
    code: *Header,
    program: Program,

    fn release(self: CallerCode, releases: *heap.ReleaseDomain) void {
        self.program.release(releases, self.code);
    }
};
/// A word that is about to run, and where its failures are reported.
const EnteredWord = struct {
    word: intern.TraceWord,
    attribution: env.Attribution,
};
/// The named word that an evaluation is traced under, the place where that
/// word was called from, and whether a failure inside it is reported at that
/// call site. Every Eval and application frame stores one, and every call
/// writes one, so the struct is packed into three machine words. The address
/// of the code that holds the call is stored beside its `hold` tag. Only
/// `entered` and `borrowed` set those two fields, and the accessors below
/// read them.
const Activation = struct {
    word: intern.TraceWord,
    /// The address that `hold` refers to: a `*Header` for `borrowed` and
    /// `owned`, a `*const env.Executable` for `definition`, and zero for
    /// `none`.
    origin: usize = 0,
    /// The index of the calling form in that code.
    index: u32 = 0,
    hold: Hold = .none,
    attribution: env.Attribution = .own,
    /// Whether the evaluation that stores this activation is `word`'s own
    /// body, entered by dispatch. A locals binder at the start of that body
    /// is the word's arity check, so its failure is the word's failure. An
    /// activation that was passed on to a quotation or an application
    /// describes a word whose body that code is not.
    body: bool = false,

    /// How the code that holds the call is kept alive. The first three tags
    /// follow `Program`'s order, so recording a caller copies its tag.
    const Hold = enum(u8) {
        /// One header reference, moved from a retired caller.
        owned,
        /// A frame beneath this activation's evaluation keeps the code alive.
        borrowed,
        /// A retired caller's definition, kept alive by the reference to its
        /// owner that this activation holds.
        definition,
        none,
        /// A definition's code that a frame beneath keeps alive, in the
        /// same way that `borrowed` works for a header.
        lent_definition,
    };

    const none: Activation = .{ .word = no_word };

    /// Returns the activation for `word`'s body entered from `caller` at
    /// `index`. The activation takes over the caller's hold on its code.
    inline fn entered(word: intern.TraceWord, attribution: env.Attribution, caller: CallerCode, index: u32) Activation {
        return .{
            .word = word,
            .origin = switch (caller.program) {
                .owned, .borrowed => @intFromPtr(caller.code),
                .definition => |definition| @intFromPtr(definition),
            },
            .index = index,
            .hold = @fromBackingInt(@intCast(@backingInt(caller.program))),
            .attribution = attribution,
            .body = true,
        };
    }

    inline fn traced(self: Activation) ?intern.TraceWord {
        return if (self.word != no_word) self.word else null;
    }

    /// Returns a copy of this activation for code that is not the word's
    /// body.
    inline fn handedOn(self: Activation) Activation {
        var copy = self;
        copy.body = false;
        return copy;
    }

    /// Returns the word whose body the evaluation that stores this
    /// activation is, or `no_word`.
    inline fn bodyOwner(self: Activation) intern.TraceWord {
        return if (self.body) self.word else no_word;
    }

    /// Returns where the word was called. The result is valid while this
    /// activation is alive.
    fn site(self: Activation) ?ErrorSite {
        const code: *Header = switch (self.hold) {
            .none => return null,
            .borrowed, .owned => @ptrFromInt(self.origin),
            .definition, .lent_definition => (@as(*const env.Executable, @ptrFromInt(self.origin))).code(),
        };
        return .{ .code = code, .index = self.index };
    }

    /// Returns a copy of this activation that an evaluation running above
    /// the activation's owner borrows.
    inline fn borrowed(self: Activation) Activation {
        var copy = self.handedOn();
        copy.hold = switch (self.hold) {
            .owned, .borrowed => .borrowed,
            .definition, .lent_definition => .lent_definition,
            .none => .none,
        };
        return copy;
    }

    inline fn release(self: Activation, releases: *heap.ReleaseDomain) void {
        switch (self.hold) {
            .none, .borrowed, .lent_definition => {},
            .owned => releases.releaseHeader(@as(*Header, @ptrFromInt(self.origin))),
            .definition => (@as(*const env.Executable, @ptrFromInt(self.origin))).owner().release(releases),
        }
    }
};
comptime {
    if (@sizeOf(Activation) != 24) @compileError("an activation must remain three words");
    if (@sizeOf(Eval) > 80) @compileError("an evaluation must remain at most 80 bytes: every call copies one");
    // `entered` copies a `Program` tag into a `Hold`.
    const ProgramTag = @typeInfo(Program).@"union".tag_type.?;
    for ([_][]const u8{ "owned", "borrowed", "definition" }) |name| {
        if (@backingInt(@field(Activation.Hold, name)) != @backingInt(@field(ProgramTag, name)))
            @compileError("Activation.Hold must follow Program's tag order");
    }
}
/// A frame index, or none, in one 32-bit word. Every evaluation stores three
/// of these, and an optional would spend a second word on each flag. Frame
/// counts stay below `max_frame_count`, so that value never denotes a
/// frame.
fn MaybeIndex(comptime Index: type) type {
    return enum(u32) {
        none = max_frame_count,
        _,

        const Self = @This();

        inline fn some(index: Index) Self {
            return @fromBackingInt(@intCast(@backingInt(index)));
        }

        inline fn of(index: ?Index) Self {
            return if (index) |found| @fromBackingInt(@intCast(@backingInt(found))) else .none;
        }

        inline fn get(self: Self) ?Index {
            return if (self == .none) null else @fromBackingInt(@backingInt(self));
        }
    };
}
/// What suspending the running evaluation leaves: the activation that an
/// exhausted quotation passes to whatever runs next, and the caller's code,
/// which a retired caller moves rather than releases.
const Suspension = struct {
    inherited: Activation,
    caller: CallerCode,

    fn release(self: Suspension, releases: *heap.ReleaseDomain) void {
        self.inherited.release(releases);
        self.caller.release(releases);
    }
};

const Eval = struct {
    code: *Header,
    program: Program,
    position: union(enum) {
        source: u32,
        // Stores the call site's next source index, but dispatches no caller
        // forms. Its completion frame must run before the caller can resume.
        invocation: u32,
        // A loader retry dispatches only the restored invocation, not the rest
        // of its caller's quotation.
        replay: u32,
        // The replayed word is being resolved. Its existing completion frame
        // is reused when dispatch reaches that invocation again.
        redispatch: u32,
    },

    /// The root this body runs in.
    site: ExecutionSite,
    /// The word that this evaluation is traced under, and that word's call
    /// site. The evaluation owns the activation. Retiring the evaluation
    /// releases it, and an exhausted quotation moves it to whatever runs in
    /// the quotation's place.
    activation: Activation,
    /// The authority to replace the completion provenance of one source
    /// effect check, identified by the check's frame index. A non-tail call
    /// and every application quotation receive no authority, so their
    /// internal tail calls cannot overwrite the control choice that the
    /// checked activation's source made.
    effect_tail: MaybeIndex(EffectCheckIndex) = .none,
    /// The authority for the current generic application's selection
    /// boundary. An iterative continuation creates a new boundary for each
    /// element, and a control quotation that is explicitly tail-transparent
    /// inherits the enclosing boundary.
    application_tail: MaybeIndex(ApplicationFrameIndex) = .none,
    /// The application frame that this Eval was entered from through a
    /// dynamic `apply`, or none. If this Eval completes or transfers tail
    /// control, the code header that it owns becomes that application's
    /// selected quotation.
    application_selection: MaybeIndex(ApplicationFrameIndex) = .none,
    /// Whether `code` is a flattened list. When it is, the fiber's cache of
    /// flattened lists has the record of where its forms were written.
    flattened: bool = false,

    /// Releases what this evaluation owns.
    inline fn release(self: *const Eval, releases: *heap.ReleaseDomain) void {
        self.activation.release(releases);
        self.program.release(releases, self.code);
    }

    /// Returns a copy of this evaluation that holds its own reference to the
    /// code. The copy is traced under no word, because the activation stays
    /// with the original.
    fn untracedCopy(self: Eval) Eval {
        switch (self.program) {
            .owned => heap.incRef(self.code),
            .definition => |executable| executable.owner().retain(),
            .borrowed => {},
        }
        var copy = self;
        copy.activation = .none;
        return copy;
    }

    /// Converts this evaluation's ownership into one code reference, for a
    /// holder that keeps only the quotation. The activation is not included,
    /// because the caller has already released or taken it.
    fn intoCode(self: *const Eval, releases: *heap.ReleaseDomain) *Header {
        switch (self.program) {
            .owned => return self.code,
            .definition => |executable| {
                heap.incRef(self.code);
                executable.owner().release(releases);
                return self.code;
            },
            .borrowed => {
                heap.incRef(self.code);
                return self.code;
            },
        }
    }

    fn nextIndex(self: Eval) u32 {
        return switch (self.position) {
            .source, .invocation, .replay, .redispatch => |index| index,
        };
    }
    fn hasInstructions(self: Eval) bool {
        return switch (self.position) {
            .source, .replay => |index| index < self.code.length(),
            .invocation, .redispatch => false,
        };
    }
    /// Returns the index of the next form to dispatch and moves past it, or
    /// returns null when no form remains. This function tests the position
    /// once, where a separate check and advance would test it twice.
    fn takeInstruction(self: *Eval) ?u32 {
        switch (self.position) {
            .source => |index| {
                if (index >= self.code.length()) return null;
                self.position = .{ .source = index + 1 };
                return index;
            },
            .replay => |index| {
                if (index >= self.code.length()) return null;
                self.position = .{ .redispatch = index + 1 };
                return index;
            },
            .invocation, .redispatch => return null,
        }
    }
    fn rewind(self: *Eval, index: u32) void {
        self.position = switch (self.position) {
            .source => .{ .source = index },
            .invocation, .replay, .redispatch => .{ .replay = index },
        };
    }

    /// Returns the root that this body runs in, which is where its own
    /// definitions are stored.
    fn root(self: Eval) env.RootId {
        return self.site;
    }
};
/// A module construction boundary. The construction body fills the image
/// that `@defm` declared before the body ran, and completion seals and
/// publishes that image.
const ModuleBoundary = struct {
    image: modules.OwnedImage,
    /// The construction body that `@defm` runs, after relinking. A
    /// declaration is module-level only while this is the current activation.
    /// Quotations called by the body may inherit its root, but not its
    /// declaration site.
    root_code: *Header,

    fn deinit(self: ModuleBoundary) void {
        var owned = self.image;
        owned.deinit();
    }
};
const BoundaryMode = union(enum) {
    attempt,
    module: ModuleBoundary,
    /// The boundary of `@load`, around the loaded file's stack-isolated
    /// unit. A failure of that unit is not caught here, and it propagates to
    /// the enclosing unit. The boundary holds the registrant of the unit that
    /// it interrupted, and restores it when the boundary is left.
    load: modules.Registrant,
};
const Boundary = struct {
    mode: BoundaryMode,
    stack_base: u32,
    /// The locals depth on entry. On the normal path, `_dl` restores the
    /// depth. A body that fails never reaches `_dl`, so unwinding restores
    /// this depth instead.
    locals_base: u32,
    /// The floor that this boundary's floor was set over.
    beneath: floor_api.Beneath,
    previous_boundary: ?FrameIndex,
    word: intern.TraceWord,
    fn deinit(self: Boundary) void {
        switch (self.mode) {
            .module => |boundary| boundary.deinit(),
            .attempt, .load => {},
        }
    }
};
const SourceEffectProvenance = struct {
    candidate: OwnedCode,
    frame_index: EffectCheckIndex,
    previous: ?EffectCheckIndex,
};
const EffectProvenance = union(enum) {
    none,
    source: SourceEffectProvenance,
    invocation: ErrorSite,
};
const EffectCheck = struct {
    expected_depth: u32,
    entry_depth: u32,
    inputs: u32,
    outputs: u32,
    word: intern.TraceWord,
    /// How the post-condition compares the observed depth with
    /// `expected_depth`. Consumption on entry is verified in every case.
    result_depth: env.Effect.ResultDepth = .exact,
    provenance: EffectProvenance = .none,

    fn activateSource(
        self: *EffectCheck,
        body: *Header,
        frame_index: EffectCheckIndex,
        previous: ?EffectCheckIndex,
    ) void {
        std.debug.assert(self.provenance == .none);
        self.provenance = .{ .source = .{
            .candidate = .retain(body),
            .frame_index = frame_index,
            .previous = previous,
        } };
    }
    fn replaceSourceCandidate(
        self: *EffectCheck,
        releases: *heap.ReleaseDomain,
        code: *Header,
    ) void {
        switch (self.provenance) {
            .none, .invocation => unreachable,
            .source => self.provenance.source.candidate.replaceBorrowed(releases, code),
        }
    }
    fn restoreActive(self: *const EffectCheck, fiber: *Fiber) void {
        switch (self.provenance) {
            .none, .invocation => {},
            .source => |source| {
                std.debug.assert(fiber.effect_check_index == source.frame_index);
                fiber.effect_check_index = source.previous;
            },
        }
    }
    fn takeCandidate(self: *EffectCheck) ?OwnedCode {
        return switch (self.provenance) {
            .none, .invocation => null,
            .source => .initOwned(self.provenance.source.candidate.take()),
        };
    }
    pub fn deinit(self: *EffectCheck, releases: *heap.ReleaseDomain) void {
        switch (self.provenance) {
            .none, .invocation => {},
            .source => self.provenance.source.candidate.deinit(releases),
        }
        self.provenance = .none;
    }
};
pub const StackWindow = enum(u32) {
    _,

    fn init(depth: usize, seeded: u32) ?StackWindow {
        if (depth < seeded) return null;
        return @fromBackingInt(@intCast(@as(u32, @intCast(depth - seeded))));
    }
    pub fn base(self: StackWindow) u32 {
        return @backingInt(self);
    }
    pub fn observed(self: StackWindow, depth: usize) ?usize {
        const start: usize = self.base();
        if (depth < start) return null;
        return depth - start;
    }
};
pub const ApplicationStep = union(enum) {
    apply: struct {
        quotation: *Header,
        seeded: u32,
        provenance: ApplicationProvenance = .boundary,
        /// How the quotation runs. One frame may launch its quotations
        /// differently each time. For example, a guard runs its tests over a
        /// soft floor and its actions in place.
        launch: Launch,
    },
    /// The callback installed bounded work that will launch a nested inline
    /// application. The machine reinserts this exact application continuation
    /// beneath that work, so the nested application returns to it instead of
    /// replacing it.
    suspend_inline: *const ApplicationSuspension,
    /// The application is finished, and the evaluation that it kept suspended
    /// calls `quotation`. Only an application that `beginKeepingCaller`
    /// launched may return this step.
    call: struct {
        /// The step owns this reference.
        quotation: *Header,
        /// The position of the form that launched the application, which is
        /// the position that the call is made from.
        index: u32,
    },
};
const ApplicationSuspension = opaque {};
/// How an application's quotation accesses the stack beneath it. The three
/// modes differ only in the floor: no floor, a hard floor, or a soft floor
/// that moves down on demand.
pub const Launch = union(enum) {
    /// On the caller's stack, with every value beneath reachable.
    in_place,
    /// Above a hard floor beneath its seeded operands.
    isolated,
    /// Over a soft floor that the application's context owns and keeps in
    /// place until the application resumes. The region above the lowered
    /// floor is the application's window.
    measured: *SoftFloor,
};
/// An opaque capability for one live application frame, which is never
/// dereferenced. The fiber encodes a process-unique nonce together with the
/// frame index, and it validates both before use. Ordinary callers can
/// neither construct nor inspect the capability.
pub const ApplicationProvenanceTarget = opaque {};

fn nextApplicationNonce() error{OutOfMemory}!ApplicationProvenanceNonce {
    var next = next_application_provenance_nonce.load(.monotonic);
    while (next <= std.math.maxInt(u32)) {
        if (next_application_provenance_nonce.cmpxchgWeak(
            next,
            next + 1,
            .monotonic,
            .monotonic,
        )) |observed| {
            next = observed;
        } else return @fromBackingInt(@intCast(@as(u32, @intCast(next))));
    }
    return error.OutOfMemory;
}

fn encodeApplicationProvenanceTarget(
    index: ApplicationFrameIndex,
    nonce: ApplicationProvenanceNonce,
) *const ApplicationProvenanceTarget {
    comptime if (@sizeOf(usize) != 8)
        @compileError("application provenance capabilities require a 64-bit target");
    const raw = (@as(usize, @backingInt(nonce)) << 32) |
        @as(usize, @backingInt(index));
    std.debug.assert(raw != 0);
    return @ptrFromInt(raw);
}

/// The current root of an activation, which is where its own definitions are
/// stored. When it is a module's root, it also identifies the module whose
/// code is running. A module word runs in its module's root. Every other
/// word, and every quotation applied as a value, runs in its caller's root.
/// The word itself, not the execution site, determines where the word
/// resolves, what it may register, and whether its call is checked.
pub const ExecutionSite = env.RootId;

/// Returns the execution site of a fiber's root activation, which has no
/// caller to inherit from.
fn rootSite(fiber: *const Fiber) ExecutionSite {
    return switch (fiber.root_entry) {
        .module => |root| root.id,
        .root => |id| id,
    };
}

pub const ApplicationProvenance = union(enum) {
    boundary,
    selected_target: *const ApplicationProvenanceTarget,
};
/// The parts of an application that stay the same across every quotation
/// it runs: the combinator state, how to resume and free that state, and
/// where the quotations run. An application passes this value whole to its
/// frame, and the frame passes it whole to the next application.
pub const ApplicationDriver = struct {
    context: *anyopaque,
    resume_fn: *const fn (*Fiber, *anyopaque, StackWindow, *ApplicationContractSite) MachineError!?ApplicationStep,
    deinit_fn: *const fn (*heap.ReleaseDomain, std.mem.Allocator, *anyopaque) void,
    site: ExecutionSite,
    /// The resolution plan in which a finite iteration records its
    /// quotation's words. It is borrowed from the state that `context`
    /// points to.
    plan: ?*ResolutionPlan = null,

    fn deinit(self: ApplicationDriver, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        self.deinit_fn(releases, allocator, self.context);
    }
};

pub const Application = struct {
    quotation: *Header,
    driver: ApplicationDriver,
    seeded: u32,
    provenance: ApplicationProvenance,

    /// Releases an application that never became a frame.
    fn discard(self: Application, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        self.driver.deinit(releases, allocator);
    }
};

const stack_summary = @import("stack_summary.zig");
const flatten = @import("flatten.zig");

fn ApplicationAdapters(comptime Driver: type) type {
    return struct {
        fn run(
            fiber: *Fiber,
            raw: *anyopaque,
            window: StackWindow,
            site: *ApplicationContractSite,
        ) MachineError!?ApplicationStep {
            const driver: *Driver = @ptrCast(@alignCast(raw));
            return Driver.resumeApplication(fiber, driver, window, site);
        }

        fn deinit(
            releases: *heap.ReleaseDomain,
            allocator: std.mem.Allocator,
            raw: *anyopaque,
        ) void {
            const driver: *Driver = @ptrCast(@alignCast(raw));
            heap.destroyDriver(releases, allocator, driver);
        }

        /// Tears down state that `houseApplication` placed. The fields are
        /// released as usual, and then the storage area is freed or the allocation
        /// is destroyed.
        fn deinitHoused(
            releases: *heap.ReleaseDomain,
            allocator: std.mem.Allocator,
            raw: *anyopaque,
        ) void {
            const driver: *Driver = @ptrCast(@alignCast(raw));
            heap.deinitDriverFields(releases, allocator, driver);
            const housing: *ApplicationHousing(Driver) = @fieldParentPtr("driver", driver);
            if (housing.vacancy) |busy| busy.* = false else allocator.destroy(housing);
        }
    };
}

/// Returns the storage for an application's state as `houseApplication`
/// placed it: either in one of the fiber's inline application storage
/// areas, or in an allocation when every area is taken. The storage records which one it
/// is, so teardown needs no fiber.
fn ApplicationHousing(comptime Driver: type) type {
    return struct {
        /// The occupancy flag of the area that holds this state, which is
        /// cleared to free the area. It is null when the state has its own
        /// allocation.
        vacancy: ?*bool,
        driver: Driver,
    };
}

/// Whether `Driver` may use the fiber's opt-in storage for application state.
/// A driver declares `housed_application` to be constructed in a fiber's
/// inline application storage area instead of by the allocator, and it is
/// then launched only through the handle that `houseApplication` returns.
/// This function checks the declaration, so a driver that outgrows an area
/// or stops owning
/// its fields fails the build.
///
/// An application holds its area for as long as its quotations run, and
/// applications nest. Therefore a fiber has a few areas, and no application
/// is promised one. Correctness never depends on an area being free. Only
/// the number of allocations does.
fn housedApplicationCapable(comptime Driver: type) bool {
    if (!@hasDecl(Driver, "housed_application")) return false;
    if (heap.validateDriverOwnership(Driver) != .fields)
        @compileError(@typeName(Driver) ++ " housed application storage requires field ownership");
    const Housing = ApplicationHousing(Driver);
    if (@sizeOf(Housing) > Fiber.application_storage_len)
        @compileError(std.fmt.comptimePrint("{s} ({d} bytes housed) exceeds the fiber inline application storage ({d} bytes)", .{ @typeName(Driver), @sizeOf(Housing), Fiber.application_storage_len }));
    if (@alignOf(Housing) > Fiber.application_storage_align)
        @compileError(@typeName(Driver) ++ " exceeds the fiber inline application storage alignment");
    return true;
}

/// Returns the handle type for a housed application's state. The handle is
/// opaque, so the only way to obtain one is to house the state.
pub fn HousedApplication(comptime Driver: type) type {
    return opaque {
        const Self = @This();

        /// Returns the application of `quotation` that this state resumes
        /// after. From this point the application owns the state.
        pub fn application(self: *Self, quotation: *Header, site: ExecutionSite, seeded: u32) Application {
            const housing: *ApplicationHousing(Driver) = @ptrCast(@alignCast(self));
            return .{
                .quotation = quotation,
                .driver = .{
                    .context = @ptrCast(&housing.driver),
                    .resume_fn = ApplicationAdapters(Driver).run,
                    .deinit_fn = ApplicationAdapters(Driver).deinitHoused,
                    .site = site,
                },
                .seeded = seeded,
                .provenance = .boundary,
            };
        }
    };
}

pub fn typedApplication(
    driver: anytype,
    quotation: *Header,
    site: ExecutionSite,
    seeded: u32,
) Application {
    const Context = @TypeOf(driver);
    const pointer = switch (@typeInfo(Context)) {
        .pointer => |info| info,
        else => @compileError("application driver must be a pointer"),
    };
    if (pointer.size != .one) @compileError("application driver must be a single-item pointer");
    const Driver = pointer.child;
    if (@hasDecl(Driver, "housed_application"))
        @compileError(@typeName(Driver) ++ " is launched through the handle houseApplication returns");
    const adapters = ApplicationAdapters(Driver);
    return .{
        .quotation = quotation,
        .driver = .{ .context = @ptrCast(driver), .resume_fn = adapters.run, .deinit_fn = adapters.deinit, .site = site },
        .seeded = seeded,
        .provenance = .boundary,
    };
}
const ApplicationMode = union(enum) {
    in_place: StackWindow,
    /// The floor that the application's hard floor was set over.
    isolated: floor_api.Beneath,
    /// The soft floor, which lives in the combinator state that the frame's
    /// context points to. That state stays in place until the application
    /// resumes.
    measured: *SoftFloor,
};
const ApplicationFrame = struct {
    driver: ApplicationDriver,
    mode: ApplicationMode,
    /// The activation that every quotation run by this application is traced
    /// under. The frame owns it, and each launched evaluation borrows it.
    activation: Activation,
    selection: ApplicationSelection,
    provenance_nonce: ?ApplicationProvenanceNonce = null,
    fn deinit(self: ApplicationFrame, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        self.activation.release(releases);
        var selection = self.selection;
        selection.deinit(releases);
        // A measured mode's soft floor belongs to the context, and the context
        // frees it.
        self.driver.deinit(releases, allocator);
    }
};
const Frame = union(enum(u8)) {
    eval: Eval,
    effect_check: EffectCheck,
    application: ApplicationFrame,
    qualified_after_load: load.AfterLoad,
    boundary: Boundary,
    fn deinit(self: Frame, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        switch (self) {
            .eval => |frame| frame.release(releases),
            .effect_check => |owned| {
                var check = owned;
                check.deinit(releases);
            },
            .application => |frame| frame.deinit(releases, allocator),
            .qualified_after_load => |frame| frame.deinit(releases),
            .boundary => |boundary| boundary.deinit(),
        }
    }
};
/// A capability to append one frame, which must be used exactly once.
/// `appendFrame` consumes it only after the frame list has grown
/// successfully. On failure, the caller still owns exactly one capability,
/// and its `deinit` releases the values that the frame holds.
const OwnedFrame = struct {
    frame: ?Frame,

    fn init(frame: Frame) OwnedFrame {
        return .{ .frame = frame };
    }

    fn deinit(
        self: *OwnedFrame,
        releases: *heap.ReleaseDomain,
        allocator: std.mem.Allocator,
    ) void {
        if (self.frame) |frame| frame.deinit(releases, allocator);
        self.frame = null;
    }

    fn take(self: *OwnedFrame) Frame {
        const frame = self.frame.?;
        self.frame = null;
        return frame;
    }
};
comptime {
    // The tagged application mode and the immutable driver identity are worth
    // the extra words, because they make invalid combinations of continuation
    // state unrepresentable. A load-return frame owns the complete
    // continuation of the qualified operation across nested source execution.
    // Keeping that tagged state in the frame makes the ownership of replay
    // versus dispatch unrepresentable as an invalid state, rather than relying
    // on correlated Fiber fields. Every Eval and application frame records its
    // activation's execution site and call site, and the activation is packed
    // into three words to stay within this limit.
    if (@sizeOf(Frame) > 120) @compileError("machine frames must remain at most 120 bytes");
}
/// The kind of combinator that submits a user quotation to idiom
/// recognition where the quotation is applied.
pub const IdiomRequest = enum { each, zip_with, fold, fold1, scan, lex_cmp, stencil };
/// The combinator's generic path, which runs when recognition does not match
/// its quotation.
pub const IdiomFallback = *const fn (*Fiber) MachineError!void;

/// Configuration and services that every spawned fiber inherits. They are
/// kept as one value, so a new inherited service is copied from parent to
/// child with the rest, and no spawn site needs a list of fields to copy.
pub const InheritedContext = struct {
    registry: *modules.Registry,
    test_observation: ?*const modules.TestObservationAccess = null,
    test_execution: ?*const modules.TestExecutionAccess = null,
    native_diagnostics: bool = false,
    tls_trust: ?TlsTrust = null,
    /// The Session's module search path and the files found on it.
    module_search: ?*module_search.Search = null,
    idiom_mode: IdiomMode = .automatic,
    phase: union(enum) { bootstrap, runtime: RuntimeContext },

    fn console(self: *const InheritedContext) ?*console_api.Console {
        return switch (self.phase) {
            .bootstrap => null,
            .runtime => |context| context.console,
        };
    }

    pub fn runtime(self: *const InheritedContext) *const RuntimeContext {
        return switch (self.phase) {
            .runtime => |*context| context,
            .bootstrap => @panic("runtime service requested during prelude construction"),
        };
    }
};

/// The complete runtime services, borrowed from the Session that encloses
/// every fiber and its descendants. Bootstrap evaluation has no runtime
/// services.
const RuntimeContext = struct {
    native_loader: *native_module.Loader,
    console: *console_api.Console,
    host_io: std.Io,
    startup_cwd: []const u8,
    filesystem_access: *external.FilesystemAccess,
    http_access: *@import("http_service.zig").Access,
    wall_clock: WallClock,
    environ: Environ,
    standard_streams: *standard_streams.Devices,
    /// The process arguments following the script, borrowed from the
    /// Session.
    arguments: Value,
};

/// The source of wall-clock time. Wall time is always available at run time.
/// An override is a deterministic input for testing, and it does not depend
/// on permissions. Values are Unix milliseconds.
pub const WallClock = union(enum) {
    host: std.Io,
    fixed: i64,
    anchored: i64,
};

/// Immutable HTTPS verification inputs that every fiber inherits. The CA path
/// is borrowed from storage that the Session owns, and that storage outlives
/// every fiber.
pub const TlsTrust = struct {
    ca_file: []const u8,
    now: std.Io.Timestamp,
};

/// One immutable snapshot of the host environment, captured once when the
/// session is initialized. `getenv` reads only this snapshot, so a program in
/// one session reads one deterministic environment, and no primitive ever
/// races with a host `setenv`.
pub const Environ = @import("startup_environment.zig").View;

/// The state of standard input when the session starts: either data that a
/// program may read through `stream.in`, or the program source itself, which
/// `stream.in` refuses to read.
pub const StandardInput = struct {
    pub const Availability = standard_streams.Availability;
};

pub const ParkRequest = park_api.ParkRequest;
const TaskWaitResume = park_api.TaskWaitResume;
pub const ParkResume = park_api.ParkResume;

/// The result of one step of a work driver. A driver moves an owned result
/// through this value. The fiber destroys the driver before it pushes that
/// value to the stack, so a failure to grow the stack always leaves exactly
/// one owner that can resume.
///
/// `stepped` and `yielded` distinguish progress from surrender, and a yield
/// states why the driver ends its turn. `turn_core` decides what the fiber
/// does in either case.
pub const WorkProgress = union(enum) {
    completed,
    output: Value,
    reserved_output: struct { reservation: StackReservation, value: Value },
    stepped,
    yielded: turn_core.Yield,
    detached,
    failed,
};
const CleanupProgress = struct { complete: bool, consumed: usize };

/// A validated capability for a fixed number of stack pushes that cannot
/// fail. The capability records the expected stack length, so a stale copy
/// fails before it can move a value twice.
pub const StackReservation = struct {
    fiber: *Fiber,
    next_len: usize,
    remaining: usize,

    fn init(fiber: *Fiber, count: usize) StackReservation {
        std.debug.assert(fiber.stack.capacity - fiber.stack.items.len >= count);
        return .{ .fiber = fiber, .next_len = fiber.stack.items.len, .remaining = count };
    }

    fn pushOwned(self: *StackReservation, item: Value) void {
        std.debug.assert(self.remaining != 0);
        std.debug.assert(self.fiber.stack.items.len == self.next_len);
        self.fiber.stack.appendAssumeCapacity(item);
        self.next_len += 1;
        self.remaining -= 1;
    }

    pub fn pushBorrowed(self: *StackReservation, item: Value) void {
        heap.retainValue(item);
        self.pushOwned(item);
    }

    pub fn complete(self: *const StackReservation) bool {
        return self.remaining == 0;
    }

    /// Returns one output, whose stack space is already reserved, as the
    /// driver's completion. No allocation can follow once the result has
    /// been consumed.
    pub fn output(self: StackReservation, item: Value) WorkProgress {
        std.debug.assert(self.remaining == 1);
        return .{ .reserved_output = .{ .reservation = self, .value = item } };
    }
};

/// A validated capability to replace exactly the current top operands.
/// Stack capacity is reserved before this capability is returned.
/// `commitOwned` is the only operation that releases the inputs and moves
/// the completed outputs onto the stack.
const StackReplacement = struct {
    fiber: *Fiber,
    base: usize,
    input_count: usize,
    output_count: usize,

    pub fn commitOwned(self: *StackReplacement, outputs: []const Value) void {
        std.debug.assert(outputs.len == self.output_count);
        std.debug.assert(self.fiber.stack.items.len == self.base + self.input_count);
        for (self.fiber.stack.items[self.base..]) |item| self.fiber.releases.releaseValue(item);
        self.fiber.floor.noteShrink(self.base);
        self.fiber.stack.items.len = self.base;
        for (outputs) |item| self.fiber.stack.appendAssumeCapacity(item);
    }
};

/// A type-erased, owned continuation for native work that must return to the
/// scheduler between bounded steps.
const WorkDriver = struct {
    context: *anyopaque,
    resume_fn: *const fn (*Fiber, *anyopaque) MachineError!WorkProgress,
    deinit_fn: *const fn (*heap.ReleaseDomain, std.mem.Allocator, *anyopaque) void,
    site: ?ErrorSite,

    fn advance(self: WorkDriver, fiber: *Fiber) MachineError!WorkProgress {
        return self.resume_fn(fiber, self.context);
    }

    fn deinit(self: WorkDriver, releases: *heap.ReleaseDomain, allocator: std.mem.Allocator) void {
        self.deinit_fn(releases, allocator, self.context);
    }
};

/// The native continuation that a fiber owns and the scheduler can inspect.
/// A work driver stores its wait request or its delivered result in the same
/// variant, so the fiber cannot hold an unrelated driver and a park request
/// at the same time.
const NativeContinuation = union(enum) {
    idle,
    work: WorkDriver,
    work_park_request: struct { driver: WorkDriver, request: ParkRequest },
    work_park_resume: struct { driver: WorkDriver, result: ParkResume },
    park_request: ParkRequest,
    park_resume: ParkResume,
};

/// Returns the type that a driver's `advance` receives: either the fiber,
/// or the view of the fiber that the machine creates for the driver's own
/// subsystem.
fn DriverAuthority(comptime Driver: type) type {
    return @typeInfo(@TypeOf(Driver.advance)).@"fn".param_types[0] orelse *Fiber;
}

/// Checks at compile time that the holder of `Held` may start `Driver`. A
/// driver may be started only by a holder of the authority that it
/// requests. The public start paths pass `*Fiber`, so a driver that requests
/// a view is refused there at compile time.
fn requireDriverAuthority(comptime Driver: type, comptime Held: type) void {
    const Asked = DriverAuthority(Driver);
    if (Asked != *Fiber and Asked != Held)
        @compileError(@typeName(Driver) ++ " asks for " ++ @typeName(Asked) ++ ", which its starter does not hold");
}

/// Which code checks for cancellation between a driver's steps. The machine
/// checks before every step of an ordinary driver, so no driver body repeats
/// the rule, and a new driver can be cancelled without declaring anything. A
/// driver declares `cancellation = .own` when a step must run despite
/// cancellation, or must do something before it checks. Such a driver then
/// checks where its own protocol allows, or not at all.
pub const DriverCancellation = enum { each_step, own };

/// Checks for cancellation before one step of `Driver`, unless the driver
/// does its own checking. Both places where a step begins, the installed
/// driver's resumption and `runDriverAt`'s first step, call this function.
inline fn pollBeforeStep(comptime Driver: type, fiber: *Fiber) MachineError!void {
    const policy: DriverCancellation = if (@hasDecl(Driver, "cancellation")) Driver.cancellation else .each_step;
    if (policy == .each_step) try fiber.pollKernel();
}

fn WorkDriverAdapters(comptime Driver: type) type {
    return struct {
        fn advance(fiber: *Fiber, raw: *anyopaque) MachineError!WorkProgress {
            const driver: *Driver = @ptrCast(@alignCast(raw));
            try pollBeforeStep(Driver, fiber);
            return Driver.advance(switch (DriverAuthority(Driver)) {
                *Fiber => fiber,
                *Loading => Loading.of(fiber),
                *Unwinding => Unwinding.of(fiber),
                *Construction => Construction.of(fiber),
                else => @compileError(@typeName(Driver) ++ " asks for an authority the machine does not mint"),
            }, driver);
        }

        fn deinit(
            releases: *heap.ReleaseDomain,
            allocator: std.mem.Allocator,
            raw: *anyopaque,
        ) void {
            const driver: *Driver = @ptrCast(@alignCast(raw));
            heap.destroyDriver(releases, allocator, driver);
        }

        /// Tears down a driver stored in the fiber's inline driver storage.
        /// The fields are released as usual, without the destroy, because that
        /// storage was never allocated. The caller, which has the fiber, is
        /// responsible for releasing the storage. `clearWorkDriver` frees it,
        /// and fiber teardown does not, because it invalidates the fiber
        /// immediately afterward.
        fn deinitInline(
            releases: *heap.ReleaseDomain,
            allocator: std.mem.Allocator,
            raw: *anyopaque,
        ) void {
            const driver: *Driver = @ptrCast(@alignCast(raw));
            heap.deinitDriverFields(releases, allocator, driver);
        }
    };
}

/// Whether `Driver` may use the fiber's opt-in inline driver storage. A
/// driver declares `inline_driver` to be constructed in the fiber's inline
/// driver storage instead of by the allocator. This function checks the
/// declaration rather than assuming it, so a driver that outgrows the
/// storage or stops
/// owning its fields fails the build instead of silently falling back to an
/// allocation.
///
/// The compiler cannot check the one rule that decides whether the
/// declaration helps: **declare it on short-lived drivers, never on
/// long-lived ones.** Each fiber has one inline driver storage, and the driver
/// that holds it keeps it until the driver is retired. A driver that spans
/// an iteration would therefore hold the storage for the whole iteration, and
/// every driver started inside the iteration would use the allocator. That
/// is worse than not declaring it at all, and it is invisible, because the
/// declaration still compiles, the storage is still used, and the allocations
/// move rather than disappear. For example, a combinator's own iteration
/// driver should not declare it, and the leaf drivers that the combinator
/// starts for each element should.
fn inlineDriverCapable(comptime Driver: type) bool {
    if (!@hasDecl(Driver, "inline_driver")) return false;
    if (heap.validateDriverOwnership(Driver) != .fields)
        @compileError(@typeName(Driver) ++ " inline driver storage requires field ownership");
    if (@sizeOf(Driver) > Fiber.driver_storage_len)
        @compileError(std.fmt.comptimePrint("{s} ({d} bytes) exceeds the fiber inline driver storage ({d} bytes)", .{ @typeName(Driver), @sizeOf(Driver), Fiber.driver_storage_len }));
    if (@alignOf(Driver) > Fiber.driver_storage_align)
        @compileError(@typeName(Driver) ++ " exceeds the fiber inline driver alignment");
    return true;
}

comptime {
    if (@sizeOf(WorkDriver) > 80) @compileError("WorkDriver exceeds its fixed frame budget");
}

/// Optional counters on a root fiber, used to characterize the runtime in
/// release builds. Ordinary runtime and test modules compile every recording
/// branch away. A separate benchmark module enables them, so the counters
/// cannot affect other timing measurements.
pub const RootExecutionMetrics = struct {
    logical_transitions: u64 = 0,
    driver_resumes: u64 = 0,
    application_resumes: u64 = 0,
    scheduler_handoffs: u64 = 0,
    /// The greatest depth that the frame stack reached.
    max_frames: usize = 0,
    /// The number of recognized idiom applications.
    idiom_hits: u64 = 0,
    /// The idiom hits that were phrases continued by following words.
    phrase_hits: u64 = 0,
};

pub const root_execution_metrics_enabled = session_options.instrument_root_execution;

/// Returns a work driver for a primitive that must encode a path argument to
/// bytes before it can act. The encoding and its failure are the same
/// whatever follows, so only the action varies. The ownership order is
/// stated once here rather than copied into each primitive: take the path,
/// take the value, retire the driver, and then act.
pub fn PathActionDriver(
    comptime action: fn (*Fiber, []u8, Value) MachineError!void,
) type {
    return struct {
        const Self = @This();
        pub const ownership: heap.DriverOwnership = .fields;
        path_value: heap.Owned(Value),
        encoder: heap.Owned(kernel_storage.StringEncoder),
        path: ?heap.Owned([]u8) = null,

        fn advance(fiber: *Fiber, self: *Self) MachineError!WorkProgress {
            if (self.path == null) switch (self.encoder.borrowMut().advance(fiber.workBudget()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidCodepoint => return fiber.fail(.domain, "path contains an invalid Unicode scalar"),
            }) {
                .pending => return .stepped,
                .complete => |path| self.path = .init(path),
            };
            const path = self.path.?.take();
            const path_value = self.path_value.take();
            self.path = null;
            fiber.retireDriver(self);
            try action(fiber, path, path_value);
            return .detached;
        }
    };
}

/// The view of the fiber that its module loader uses. It adds the few
/// continuation operations that a load needs and that a primitive must not
/// have. The view is the fiber's own address under an opaque type, so
/// holding one is the authority. Only the machine creates it, and the
/// machine passes it to the loader's entry points and to the drivers that
/// request it in `advance`.
pub const Loading = opaque {
    fn of(target: *Fiber) *Loading {
        return @ptrCast(target);
    }

    pub fn fiber(self: *Loading) *Fiber {
        return @ptrCast(@alignCast(self));
    }

    /// Performs `Fiber.startDriver` for a driver that requests this view.
    pub fn startDriver(self: *Loading, initial: anytype) error{OutOfMemory}!void {
        return self.fiber().startDriverAs(*Loading, initial);
    }

    /// Fails with a parse error located in a source that was never added to
    /// the archive.
    pub fn failAtSource(self: *Loading, message: []const u8, source_name: []const u8, span: reader.Span) MachineError {
        return self.fiber().failAtSource(message, source_name, span);
    }

    /// Ends the fiber on a source that stopped in the middle of a form. A
    /// session reports this as a request for more input rather than as a
    /// failure.
    pub fn finishIncomplete(self: *Loading, incomplete: reader.Incomplete) void {
        self.fiber().finishIncomplete(incomplete);
    }

    /// Opens one `@load` boundary around a source that has been read, which
    /// registers as ordinary code. Takes ownership of `body` on success and on
    /// failure.
    pub fn openLoad(self: *Loading, body: *Header, word: intern.TraceWord) error{OutOfMemory}!void {
        return self.fiber().openLoad(body, word);
    }

    /// Runs `body` as a registering source in place of the running
    /// evaluation. The evaluation resumes through `after` once the body
    /// returns. Takes ownership of `body` and `after` on success and on
    /// failure.
    pub fn enterRegistration(
        self: *Loading,
        body: *Header,
        after: load.AfterLoad,
    ) error{OutOfMemory}!void {
        return self.fiber().enterRegistration(body, after);
    }

    /// Dispatches, by explicit lookup, the word that a completed load was
    /// started for.
    pub fn dispatchAfterLoad(
        self: *Loading,
        word: value.Symbol,
        site: ?ErrorSite,
    ) error{OutOfMemory}!void {
        return self.fiber().dispatchAfterLoad(word, site);
    }
};

pub const Fiber = struct {
    const TerminalState = union(enum) {
        evaluating,
        pending: EclErr,
        unwinding,
        failed: Value,
        incomplete: reader.Incomplete,
        exit: u8,

        fn deinit(self: *TerminalState, releases: *heap.ReleaseDomain) void {
            switch (self.*) {
                .pending => |*failure| failure.retire(releases),
                .failed => |item| releases.releaseValue(item),
                .evaluating, .unwinding, .incomplete, .exit => {},
            }
            self.* = .evaluating;
        }
    };

    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    frames: std.ArrayList(Frame) = .empty,
    stack: std.ArrayList(Value),
    environment: *env.Env,
    /// The handle that finds the content of `environment`'s cells.
    cells: env.WordCells,
    inherited: InheritedContext,
    archive: *spans.SpanArchive,
    cancelled: *const std.atomic.Value(bool),
    fuel: u32 = fuel_quantum,
    /// The fiber's work budget for one turn. Cursors that do this fiber's
    /// work charge it through `Fiber.workBudget`, and exhausting it ends the
    /// turn. Only the start of the next turn refills it.
    kernel_budget: poll_api.WorkBudget = .init(kernel_poll_quantum),
    polls: u64 = 0,
    root_execution_metrics: if (root_execution_metrics_enabled) RootExecutionMetrics else void = if (root_execution_metrics_enabled) .{} else {},
    /// The cached stack summaries of the source words that this fiber's
    /// summaries called.
    bodies: stack_summary.Bodies = .{},
    /// The cached stack summaries of the quotations that this fiber
    /// applied.
    summaries: stack_summary.Cache = .{},
    /// The cache of flattened lists made from the code lists that this fiber
    /// ran.
    flattened: flatten.Cache = .{},
    entry_base: usize,
    /// The lowest depth that a word may reach, and the depth that `require`
    /// compares against.
    floor: floor_api.StackFloor = .{},
    boundary_index: ?FrameIndex = null,
    /// The innermost active source effect check. Effect-check frames form
    /// an intrusive chain, so that a nested check restores exactly its
    /// predecessor.
    effect_check_index: ?EffectCheckIndex = null,
    terminal: TerminalState = .evaluating,
    role: Role,
    root_entry: RootEntry,
    native: NativeContinuation = .idle,
    current: ?Eval = null,
    active_index: u32 = 0,
    active_word: intern.TraceWord = no_word,
    /// The registrant of the running unit: the file that a load is reading,
    /// the standard library while an embedded module loads, and `ordinary`
    /// otherwise. A load sets it when it enters its unit and restores it when
    /// it leaves.
    registrant: modules.Registrant = .ordinary,
    /// Scratch space for spelling one qualified trace word in a diagnostic
    /// message. A module-local word's qualified spelling is never interned,
    /// so there is no stored string to point at. Every path writes this
    /// buffer before it reads it. The buffer is zeroed rather than left
    /// `undefined`, so no default here can become a read of uninitialized
    /// bytes.
    word_scratch: [intern.trace_word_bytes]u8 = @splat(0),
    /// Storage for the one work driver that a fiber runs at a time.
    /// `installDriver` accepts a driver only in the `idle` or `yielded`
    /// state, so a second live driver is not representable. However, a
    /// driver that has detached but not yet destroyed itself can still hold
    /// the storage when the next driver starts, and the next driver then uses
    /// the allocator. Correctness never depends on the storage being free. Only
    /// the number of allocations does.
    driver_storage: [driver_storage_len]u8 align(driver_storage_align),
    driver_storage_busy: bool = false,
    /// Storage for the state of applications that opt in. See
    /// `housedApplicationCapable`.
    application_storage: [application_storage_count]ApplicationStorage,
    /// The locals. The declared values are stored here for the length of
    /// the quotation body that introduced them, and never on the operand
    /// stack. Therefore a body's declared stack effect describes its operands
    /// alone, and an ordinary form between two local reads needs no stack
    /// shuffling to reach past them. Reads are relative to the top: the last
    /// local introduced has index 0.
    locals: std.ArrayList(Value) = .empty,
    pub fn init(
        allocator: std.mem.Allocator,
        releases: *heap.ReleaseDomain,
        stack: std.ArrayList(Value),
        environment: *env.Env,
        archive: *spans.SpanArchive,
        inherited: InheritedContext,
        cancelled: *const std.atomic.Value(bool),
        role: Role,
        root_entry: RootEntry,
    ) Fiber {
        return .{
            .allocator = allocator,
            .releases = releases,
            .stack = stack,
            .environment = environment,
            .cells = environment.wordCells(),
            .archive = archive,
            .inherited = inherited,
            .cancelled = cancelled,
            .role = role,
            .root_entry = root_entry,
            .entry_base = stack.items.len,
            // SAFETY: this field supplies storage only. `driver_storage_busy` is the
            // only field that records whether a driver is stored here, and every
            // read of the storage goes through `acquireInlineDriver`, which writes the
            // whole driver before the pointer escapes.
            .driver_storage = undefined,
            // SAFETY: this field supplies storage only. An area's `busy` flag is
            // the only field that records whether state is stored there, and
            // `houseApplication` writes the whole state before the pointer escapes.
            .application_storage = @splat(.{ .bytes = undefined }),
        };
    }

    /// Returns the scheduler that this fiber runs under and the task scope
    /// that it owns. Only the bootstrap fiber has neither, and it runs no word
    /// that calls this function.
    pub fn scheduling(self: *const Fiber) Role.Membership {
        return switch (self.role) {
            .root, .task => |membership| membership,
            .bootstrap => @panic("scheduler requested during prelude construction"),
        };
    }

    /// Moves the top operand out of the fiber without interpreting stack
    /// boundaries. Scheduler teardown uses this after evaluation has stopped.
    fn takeStackOwned(self: *Fiber) ?Value {
        return self.stack.pop();
    }

    /// Returns the root of the fiber's root activation: the session root for
    /// a root fiber, core for the bootstrap fiber, the spawner's root for a
    /// task fiber, or the module's root for a fiber that runs a registered
    /// module's code. A loaded source other than an embedded module is linked
    /// in this root.
    pub fn lexicalRoot(self: *Fiber) env.RootId {
        return switch (self.root_entry) {
            .root => |id| id,
            .module => |root| root.id,
        };
    }

    /// Replaces a stopped root fiber's operands with the values of a stable,
    /// borrowed checkpoint. The code that produced the checkpoint reserved the
    /// capacity.
    pub fn restoreStackBorrowedAssumeCapacity(self: *Fiber, checkpoint: []const Value) void {
        for (self.stack.items) |item| self.releases.releaseValue(item);
        self.stack.clearRetainingCapacity();
        std.debug.assert(self.stack.capacity >= checkpoint.len);
        var reservation = StackReservation.init(self, checkpoint.len);
        for (checkpoint) |item| reservation.pushBorrowed(item);
        std.debug.assert(reservation.complete());
    }
    pub fn takeStack(self: *Fiber) std.ArrayList(Value) {
        const result = self.stack;
        self.stack = .empty;
        return result;
    }
    pub fn takeError(self: *Fiber) ?Value {
        return switch (self.terminal) {
            .failed => |item| result: {
                self.terminal = .evaluating;
                break :result item;
            },
            else => null,
        };
    }
    pub fn takeSourceIncomplete(self: *Fiber) ?reader.Incomplete {
        return switch (self.terminal) {
            .incomplete => |value_incomplete| result: {
                self.terminal = .evaluating;
                break :result value_incomplete;
            },
            else => null,
        };
    }
    pub fn exitStatus(self: *const Fiber) ?u8 {
        return switch (self.terminal) {
            .exit => |status| status,
            else => null,
        };
    }
    pub fn hasRequestedExit(self: *const Fiber) bool {
        return self.terminal == .exit;
    }
    fn pendingFailureOptional(self: *Fiber) ?*EclErr {
        return switch (self.terminal) {
            .pending => |*failure| failure,
            else => null,
        };
    }
    fn pendingFailure(self: *Fiber) *EclErr {
        return self.pendingFailureOptional() orelse unreachable;
    }
    fn hasPendingFailure(self: *const Fiber) bool {
        return self.terminal == .pending;
    }
    fn installPendingFailure(self: *Fiber, failure: EclErr) void {
        std.debug.assert(self.terminal == .evaluating);
        self.terminal = .{ .pending = failure };
    }
    fn takePendingForUnwind(self: *Fiber) EclErr {
        return switch (self.terminal) {
            .pending => |failure| result: {
                self.terminal = .unwinding;
                break :result failure;
            },
            else => unreachable,
        };
    }
    fn finishUnwindCaught(self: *Fiber) void {
        std.debug.assert(self.terminal == .unwinding);
        self.terminal = .evaluating;
    }
    fn finishUnwindFailed(self: *Fiber, error_value: Value) void {
        std.debug.assert(self.terminal == .unwinding);
        self.terminal = .{ .failed = error_value };
    }
    fn finishIncomplete(self: *Fiber, value_incomplete: reader.Incomplete) void {
        std.debug.assert(self.terminal == .evaluating);
        self.terminal = .{ .incomplete = value_incomplete };
    }
    fn requestExit(self: *Fiber, status: u8) void {
        std.debug.assert(self.terminal == .evaluating);
        self.terminal = .{ .exit = status };
    }
    pub fn hasParkRequest(self: *const Fiber) bool {
        return self.native == .park_request or self.native == .work_park_request;
    }
    pub fn parkRequest(self: *const Fiber) ?ParkRequest {
        return switch (self.native) {
            .park_request => |request| request,
            .work_park_request => |state| state.request,
            else => null,
        };
    }
    pub fn takeParkRequest(self: *Fiber) ?ParkRequest {
        return switch (self.native) {
            .park_request => |request| result: {
                self.native = .idle;
                break :result request;
            },
            .work_park_request => |state| result: {
                self.native = .{ .work = state.driver };
                break :result state.request;
            },
            else => null,
        };
    }
    fn installParkRequest(self: *Fiber, request: ParkRequest) void {
        self.native = switch (self.native) {
            .idle => .{ .park_request = request },
            .work => |driver| .{ .work_park_request = .{ .driver = driver, .request = request } },
            else => unreachable,
        };
    }
    pub fn installParkResume(self: *Fiber, result: ParkResume) void {
        self.native = switch (self.native) {
            .idle => .{ .park_resume = result },
            .work => |driver| .{ .work_park_resume = .{ .driver = driver, .result = result } },
            else => unreachable,
        };
    }
    fn takeParkResume(self: *Fiber) ?ParkResume {
        return switch (self.native) {
            .park_resume => |result| delivery: {
                self.native = .idle;
                break :delivery result;
            },
            .work_park_resume => |state| delivery: {
                self.native = .{ .work = state.driver };
                break :delivery state.result;
            },
            else => null,
        };
    }
    fn workDriver(self: *Fiber) ?*WorkDriver {
        return switch (self.native) {
            .work => |*driver| driver,
            .work_park_request => |*state| &state.driver,
            .work_park_resume => |*state| &state.driver,
            else => null,
        };
    }
    fn takeWorkDriver(self: *Fiber) ?WorkDriver {
        return switch (self.native) {
            .work => |driver| result: {
                self.native = .idle;
                break :result driver;
            },
            .work_park_request => |state| result: {
                state.request.deinit(self.releases);
                self.native = .idle;
                break :result state.driver;
            },
            .work_park_resume => |state| result: {
                state.result.deinit(self.releases);
                self.native = .idle;
                break :result state.driver;
            },
            else => null,
        };
    }
    /// Returns the kind of the innermost saved frame, or null when no frame
    /// is saved.
    fn topFrameTag(self: *const Fiber) ?std.meta.Tag(Frame) {
        const frames = self.frames.items;
        return if (frames.len == 0) null else std.meta.activeTag(frames[frames.len - 1]);
    }
    /// Removes the innermost saved frame, which must be a `tag`, and returns
    /// its payload. This avoids popping the whole frame, which would copy the
    /// union's largest variant.
    fn popFrame(self: *Fiber, comptime tag: std.meta.Tag(Frame)) @FieldType(Frame, @tagName(tag)) {
        const payload = @field(self.frames.items[self.frames.items.len - 1], @tagName(tag));
        self.frames.items.len -= 1;
        return payload;
    }
    fn hasWorkDriver(self: *const Fiber) bool {
        return self.native == .work or self.native == .work_park_request or
            self.native == .work_park_resume;
    }
    /// Advances the scheduler-owned teardown of everything user-sized that
    /// the fiber holds. Each unit of `budget` retires at most one
    /// continuation, operand, or native owner. `deinit` releases the array
    /// storage after this cursor reports that it is complete.
    pub fn advanceSchedulerTeardown(self: *Fiber, budget: usize) CleanupProgress {
        std.debug.assert(budget != 0);
        var consumed: usize = 0;
        while (consumed != budget) {
            switch (self.native) {
                .work, .work_park_request, .work_park_resume => {
                    const driver = self.takeWorkDriver().?;
                    driver.deinit(self.releases, self.allocator);
                    consumed += 1;
                    continue;
                },
                .park_request => |request| {
                    self.native = .idle;
                    request.deinit(self.releases);
                    consumed += 1;
                    continue;
                },
                .park_resume => |result| {
                    self.native = .idle;
                    result.deinit(self.releases);
                    consumed += 1;
                    continue;
                },
                .idle => {},
            }
            if (self.current) |current| {
                self.current = null;
                current.release(self.releases);
                consumed += 1;
                continue;
            }
            if (self.frames.pop()) |frame| {
                self.deinitPoppedFrame(frame);
                consumed += 1;
                continue;
            }
            if (self.stack.pop()) |item| {
                self.releases.releaseValue(item);
                consumed += 1;
                continue;
            }
            switch (self.terminal) {
                .pending, .failed => {
                    self.terminal.deinit(self.releases);
                    consumed += 1;
                    continue;
                },
                .evaluating, .unwinding, .incomplete, .exit => {},
            }
            self.boundary_index = null;
            self.floor.set(0, null);
            return .{ .complete = true, .consumed = consumed };
        }
        return .{ .complete = false, .consumed = consumed };
    }
    pub fn inAttempt(self: *const Fiber) bool {
        var index = self.boundary_index;
        while (index) |frame_index| {
            const boundary = self.frames.items[@backingInt(frame_index)].boundary;
            if (boundary.mode == .attempt) return true;
            index = boundary.previous_boundary;
        }
        return false;
    }
    /// Returns the directory whose names `words` lists from where this
    /// activation runs: the session root's top-level directory, or the
    /// directory of the running module's current registration.
    pub fn visibleNameRoot(self: *Fiber) reflection.VisibleNameRoot {
        return switch (self.environment.rootOf(self.currentRoot())) {
            .module => |name| {
                var view = self.inherited.registry.view();
                const generation = view.moduleFind(name) orelse {
                    view.deinit();
                    return .core;
                };
                return .{ .image = .{ .entries = generation.entries(), .view = view } };
            },
            .core => .core,
            .session => .{ .session = self.inherited.registry.view() },
        };
    }

    /// Returns the image under construction whose root is `root`, found
    /// through the open module boundaries. That image is the only place where
    /// the root's staged names are written.
    pub fn stagingImage(self: *Fiber, root: env.RootId) ?*modules.OwnedImage {
        var index = self.boundary_index;
        while (index) |frame_index| {
            const boundary = &self.frames.items[@backingInt(frame_index)].boundary;
            switch (boundary.mode) {
                .module => |*module| {
                    if (module.image.root().id == root) return &module.image;
                },
                .attempt, .load => {},
            }
            index = boundary.previous_boundary;
        }
        return null;
    }
    /// Whether a module construction is open anywhere in this fiber's frame
    /// stack. Unlike the test that `testDeclarationCursor` applies, which
    /// requires the construction boundary to be the top frame, this test
    /// counts a construction at any depth. A helper word that the body calls,
    /// and an `@attempt` nested in the body, are still part of the
    /// construction, so a body cannot hide a task launch inside code that it
    /// defines first.
    pub fn inModuleConstruction(self: *const Fiber) bool {
        var index = self.boundary_index;
        while (index) |frame_index| {
            const boundary = self.frames.items[@backingInt(frame_index)].boundary;
            if (boundary.mode == .module) return true;
            index = boundary.previous_boundary;
        }
        return false;
    }

    /// The size of the inline driver storage. It fits the largest driver that
    /// opts in, which is a numeric reduction, and `inlineDriverCapable` checks
    /// it.
    const driver_storage_len = 648;
    const driver_storage_align = 16;

    /// The size of each inline application storage area. It fits the
    /// application states that opt in, and `housedApplicationCapable` checks it.
    const application_storage_len = 224;
    const application_storage_align = 8;
    const application_storage_count = 4;
    const ApplicationStorage = struct {
        busy: bool = false,
        bytes: [application_storage_len]u8 align(application_storage_align),
    };

    /// Stores `initial` for the length of its application, either in a free
    /// inline application storage area or, when none is free, in an
    /// allocation. This function takes ownership of `initial`, so a failed allocation retires
    /// the state.
    pub fn houseApplication(self: *Fiber, initial: anytype) error{OutOfMemory}!*HousedApplication(@TypeOf(initial)) {
        const Driver = @TypeOf(initial);
        if (comptime !housedApplicationCapable(Driver))
            @compileError(@typeName(Driver) ++ " does not declare housed_application");
        const Housing = ApplicationHousing(Driver);
        for (&self.application_storage) |*storage| {
            if (storage.busy) continue;
            storage.busy = true;
            const housing: *Housing = @ptrCast(@alignCast(&storage.bytes));
            housing.* = .{ .vacancy = &storage.busy, .driver = initial };
            return @ptrCast(housing);
        }
        var pending = initial;
        const housing = self.allocator.create(Housing) catch |err| {
            heap.deinitDriverFields(self.releases, self.allocator, &pending);
            return err;
        };
        housing.* = .{ .vacancy = null, .driver = pending };
        return @ptrCast(housing);
    }

    fn acquireInlineDriver(self: *Fiber, comptime Driver: type) ?*Driver {
        if (self.driver_storage_busy) return null;
        self.driver_storage_busy = true;
        return @ptrCast(@alignCast(&self.driver_storage));
    }

    fn ownsInlineDriver(self: *const Fiber, driver: *const anyopaque) bool {
        return @intFromPtr(driver) == @intFromPtr(&self.driver_storage);
    }

    fn releaseInlineDriver(self: *Fiber) void {
        std.debug.assert(self.driver_storage_busy);
        self.driver_storage_busy = false;
    }

    pub fn deinit(self: *Fiber) void {
        self.bodies.deinit(self.allocator);
        self.summaries.deinit(self.allocator, self.releases);
        if (self.current) |current| current.release(self.releases);
        while (self.frames.pop()) |frame| self.deinitPoppedFrame(frame);
        self.frames.deinit(self.allocator);
        for (self.stack.items) |item| self.releases.releaseValue(item);
        self.stack.deinit(self.allocator);
        self.terminal.deinit(self.releases);
        switch (self.native) {
            .idle => {},
            .work => |driver| driver.deinit(self.releases, self.allocator),
            .work_park_request => |state| {
                state.request.deinit(self.releases);
                state.driver.deinit(self.releases, self.allocator);
            },
            .work_park_resume => |state| {
                state.result.deinit(self.releases);
                state.driver.deinit(self.releases, self.allocator);
            },
            .park_request => |request| request.deinit(self.releases),
            .park_resume => |result| result.deinit(self.releases),
        }
        for (self.locals.items) |item| self.releases.releaseValue(item);
        self.locals.deinit(self.allocator);
        // This runs after every evaluation, frame, driver, and failure that
        // could hold a flattened list's code has been released.
        self.flattened.deinit(self.allocator, self.releases);
        self.* = undefined;
    }

    fn deinitPoppedFrame(self: *Fiber, popped: Frame) void {
        var frame = popped;
        if (frame == .effect_check) frame.effect_check.restoreActive(self);
        // A load that fails leaves its unit. Therefore the enclosing unit's
        // registrant is restored, and the failed unit's registrant is
        // dropped.
        switch (frame) {
            .qualified_after_load => |after| self.registrant = after.outer,
            .boundary => |boundary| if (boundary.mode == .load) {
                self.registrant = boundary.mode.load;
            },
            .eval, .effect_check, .application => {},
        }
        // An unwind pops a measured frame before it restores the boundary's
        // floor. Nothing requires operands in between, but the pointer must
        // not outlive the state that the frame's context owns.
        if (frame == .application and frame.application.mode == .measured and
            self.floor.soft == frame.application.mode.measured)
            self.floor.restore(frame.application.mode.measured.beneath);
        frame.deinit(self.releases, self.allocator);
    }

    pub fn beginNativeTiming(self: *const Fiber) ?i128 {
        if (!self.inherited.native_diagnostics) return null;
        const io = self.inherited.runtime().host_io;
        return std.Io.Clock.awake.now(io).nanoseconds;
    }

    /// Reports that a definition or import of `name` shadows the public core
    /// word of that name, either for top-level code or within `module`. The
    /// warning is advisory: the binding is kept either way, `core.name` still
    /// reaches core, and a failed write changes nothing.
    pub fn warnCoreShadowing(self: *Fiber, name: intern.BindingName, module: ?intern.ModuleName) void {
        if (!self.environment.isPublicCoreName(name)) return;
        const console = self.inherited.console() orelse return;
        const spelling = intern.get(intern.bindingId(name));
        const P = console_api.Console.Piece;
        settleAdvisoryDiagnostic(if (module) |owner| console.writeDiagnosticPieces(&.{
            P{ .literal = "warning: module `" },
            P{ .untrusted = intern.get(intern.moduleId(owner)) },
            P{ .literal = "` defines `" },
            P{ .untrusted = spelling },
            P{ .literal = "`, shadowing the core word within the module; `core." },
            P{ .untrusted = spelling },
            P{ .literal = "` still reaches it" },
        }) else console.writeDiagnosticPieces(&.{
            P{ .literal = "warning: `" },
            P{ .untrusted = spelling },
            P{ .literal = "` now shadows the core word for top-level code; `core." },
            P{ .untrusted = spelling },
            P{ .literal = "` still reaches it" },
        }));
    }

    fn settleAdvisoryDiagnostic(result: error{WriteFailed}!void) void {
        if (result) |_| {} else |err| switch (err) {
            error.WriteFailed => {},
        }
    }

    /// Reports a native call that ran longer than its quantum, after the call
    /// returns. Native code cannot be preempted, and this optional report
    /// does not change that: it provides no sandboxing and does not reduce
    /// instructions. The default path does not read the clock at all.
    pub fn finishNativeTiming(
        self: *Fiber,
        instance: *native_module.ModuleInstance,
        started: ?i128,
    ) void {
        const start = started orelse return;
        const io = self.inherited.runtime().host_io;
        const end = std.Io.Clock.awake.now(io).nanoseconds;
        const elapsed: u64 = @intCast(@max(end - start, 0));
        if (!instance.recordDuration(elapsed)) return;
        var buffer: [256]u8 = undefined;
        const line = std.fmt.bufPrint(
            &buffer,
            "native module `{s}` returned after an over-quantum slice ({d} ns)\n",
            .{ intern.get(intern.moduleId(instance.name())), elapsed },
        ) catch return;
        if (self.inherited.console()) |console| {
            settleAdvisoryDiagnostic(console.writeDiagnostics(line, false));
        }
    }
    pub fn currentRoot(self: *const Fiber) env.RootId {
        return self.current.?.root();
    }
    /// Links words written into the root `root`. A word written in a
    /// module's root refers to the module by name.
    pub fn rootLinker(self: *Fiber, root: env.RootId) env.SymbolLinker {
        return self.environment.linker(root);
    }
    /// Returns the word `name` as the running activation would have written
    /// it, linked in that activation's root.
    pub fn linkedWord(self: *Fiber, name: u32) error{OutOfMemory}!value.Symbol {
        const linker = self.rootLinker(self.currentRoot());
        return .{ .name = name, .link = try linker.link(name) };
    }
    /// Returns the word `name` linked to core, as for a word that the
    /// implementation builds for itself. The word refers to core's binding
    /// wherever it runs.
    pub fn coreWord(self: *Fiber, name: u32) error{OutOfMemory}!value.Symbol {
        const linker = self.environment.linker(self.environment.coreRootId());
        return .{ .name = name, .link = try linker.link(name) };
    }
    /// Returns the authority that publishes a definition made in core: the
    /// bootstrap fiber's authority, and null for any other fiber.
    pub fn corePublisher(self: *const Fiber) ?env.CorePublisher {
        return switch (self.role) {
            .bootstrap => |publisher| publisher,
            .root, .task => null,
        };
    }
    /// Returns the root that a definition, removal, or import writes. Fails
    /// inside a task, because a task runs in its spawner's root without
    /// owning it.
    pub fn definitionRoot(self: *Fiber) MachineError!env.RootId {
        const root = self.currentRoot();
        // A task runs in its spawner's root without owning it. A module
        // root accepts definitions only while its construction stages them,
        // and the definition word checks that.
        if (self.role == .task and root == self.environment.sessionRootId()) return self.fail(
            .domain,
            "definitions are not legal inside a task; a task runs in its spawner's root without owning it",
        );
        return root;
    }
    /// Returns the source name attached to the occurrence being dispatched.
    /// The archive keeps the returned bytes for at least as long as the
    /// current code header, which the activation retains across any driver
    /// that this call starts. Returns null for code built at run time, which
    /// has no archive entry.
    pub fn activeSourceName(self: *const Fiber) ?[]const u8 {
        const current = self.current orelse return null;
        const site = self.written(current.code, self.active_index);
        const located = self.archive.locate(site.code, site.index) orelse
            return null;
        return located.source_name;
    }
    /// Returns the module whose code is running, or null when the current
    /// root is not a module's root.
    pub fn currentModule(self: *const Fiber) ?intern.ModuleName {
        return switch (self.environment.rootOf(self.currentRoot())) {
            .module => |name| name,
            .core, .session => null,
        };
    }
    /// Begins publishing one first-class test into the candidate image owned
    /// by the immediately enclosing module-construction boundary. The boundary
    /// must be the top frame, which distinguishes the construction body's
    /// direct root from quotations or child fibers that only inherit its
    /// root.
    pub fn testDeclarationCursor(
        self: *Fiber,
        name: intern.BindingName,
        body: *env.Quotation,
        effect: ?env.ValidatedEffect,
        doc: ?*env.DocumentationString,
    ) MachineError!modules.TestDeclarationCursor {
        const boundary_index = self.boundary_index orelse
            return self.fail(.domain, "test is legal only at a direct module construction root");
        if (@backingInt(boundary_index) + 1 != self.frames.items.len)
            return self.fail(.domain, "test is legal only at a direct module construction root");
        const frame = &self.frames.items[@backingInt(boundary_index)];
        if (frame.* != .boundary or frame.boundary.mode != .module)
            return self.fail(.domain, "test is legal only at a direct module construction root");
        const candidate = &frame.boundary.mode.module.image;
        if (self.current.?.code != frame.boundary.mode.module.root_code)
            return self.fail(.domain, "test is legal only at a direct module construction root");
        if (self.currentRoot() != candidate.root().id)
            return self.fail(.domain, "test is legal only at a direct module construction root");
        if (self.inherited.test_execution == null)
            return .discard();
        return candidate.testDeclarationCursor(name, body, effect, doc);
    }
    /// Returns the execution site that a combinator's quotation runs at,
    /// captured when the quotation launches.
    pub fn applicationSite(self: *const Fiber) ExecutionSite {
        return self.current.?.site;
    }
    fn installDriver(self: *Fiber, context: anytype) void {
        const Context = @TypeOf(context);
        const pointer = switch (@typeInfo(Context)) {
            .pointer => |info| info,
            else => @compileError("work driver context must be a pointer"),
        };
        if (pointer.size != .one) @compileError("work driver context must be a single-item pointer");
        const Driver = pointer.child;
        const adapters = WorkDriverAdapters(Driver);
        const installed = WorkDriver{
            .context = @ptrCast(context),
            .resume_fn = adapters.advance,
            .deinit_fn = if (comptime inlineDriverCapable(Driver))
                (if (self.ownsInlineDriver(context)) adapters.deinitInline else adapters.deinit)
            else
                adapters.deinit,
            .site = if (self.current) |current| .{
                .code = current.code,
                .index = self.active_index,
            } else null,
        };
        std.debug.assert(self.native == .idle);
        self.native = .{ .work = installed };
    }
    /// Installs a fully initialized, heap-allocated continuation whose type
    /// explicitly requires construction at a stable address, and takes
    /// ownership of it. Ordinary drivers use `startDriver`, which handles
    /// allocation failure as well as installation.
    pub fn adoptDriver(self: *Fiber, context: anytype) void {
        return self.adoptDriverAs(*Fiber, context);
    }
    fn adoptDriverAs(self: *Fiber, comptime Held: type, context: anytype) void {
        const Driver = @typeInfo(@TypeOf(context)).pointer.child;
        comptime requireDriverAuthority(Driver, Held);
        if (!@hasDecl(Driver, "address_stable_driver"))
            @compileError("adoptDriver requires an address-stable driver declaration");
        _ = comptime heap.validateDriverOwnership(Driver);
        self.installDriver(context);
    }
    /// Allocates and installs a continuation as one ownership transfer. The
    /// driver values accepted here opt into ownership derived from their
    /// fields, so an allocation failure retires the uninstalled value without
    /// a separate cleanup path.
    pub fn startDriver(self: *Fiber, initial: anytype) error{OutOfMemory}!void {
        return self.startDriverAs(*Fiber, initial);
    }
    fn startDriverAs(self: *Fiber, comptime Held: type, initial: anytype) error{OutOfMemory}!void {
        const Driver = @TypeOf(initial);
        comptime requireDriverAuthority(Driver, Held);
        switch (comptime heap.validateDriverOwnership(Driver)) {
            .fields, .bounded_retirement => {},
            .self_owned => @compileError("self-owned drivers require address-stable construction"),
        }
        var pending = initial;
        if (comptime inlineDriverCapable(Driver)) {
            if (self.acquireInlineDriver(Driver)) |storage| {
                storage.* = pending;
                self.installDriver(storage);
                return;
            }
        }
        const driver = self.allocator.create(Driver) catch |err| {
            heap.deinitDriverFields(self.releases, self.allocator, &pending);
            return err;
        };
        driver.* = pending;
        self.installDriver(driver);
    }

    /// Starts a driver by running its first step immediately, and installs
    /// the driver only when that step leaves work for a later step. The step
    /// charges the same work budget, and a failure is reported at the same
    /// site, as it would be from the machine loop. As a result, a driver whose
    /// work fits in the rest of the turn costs no installation and no round
    /// trip through the loop. A driver started here completes or steps. It
    /// never detaches or parks, because it has not been installed.
    pub fn runDriver(self: *Fiber, initial: anytype) MachineError!void {
        var pending = initial;
        return self.runDriverAt(&pending);
    }

    /// Performs `runDriver` on a driver that its caller built in place. The
    /// function takes ownership of the driver's fields exactly as `runDriver`
    /// does, without copying the driver.
    pub fn runDriverAt(self: *Fiber, pending: anytype) MachineError!void {
        const Driver = @typeInfo(@TypeOf(pending)).pointer.child;
        if (!turn_core.mayDispatch(self.kernel_budget)) return self.startDriver(pending.*);
        const progress = first: {
            pollBeforeStep(Driver, self) catch |err| break :first err;
            break :first Driver.advance(self, pending);
        } catch |err| {
            heap.deinitDriverFields(self.releases, self.allocator, pending);
            return err;
        };
        switch (progress) {
            .stepped => return self.startDriver(pending.*),
            .output => |item| {
                heap.deinitDriverFields(self.releases, self.allocator, pending);
                return self.pushOwned(item);
            },
            .completed => heap.deinitDriverFields(self.releases, self.allocator, pending),
            .yielded, .reserved_output, .detached, .failed => unreachable,
        }
    }

    /// Destroys a driver that may be stored in the fiber's inline driver
    /// storage. A driver that opts into inline storage must retire itself through this
    /// function rather than `heap.destroyDriver`, which would pass the storage's
    /// memory to the allocator.
    fn finishDriver(self: *Fiber, driver: anytype) void {
        const Driver = @typeInfo(@TypeOf(driver)).pointer.child;
        if (comptime inlineDriverCapable(Driver)) {
            if (self.ownsInlineDriver(driver)) {
                heap.deinitDriverFields(self.releases, self.allocator, driver);
                self.releaseInlineDriver();
                return;
            }
        }
        heap.destroyDriver(self.releases, self.allocator, driver);
    }
    /// Moves the top `count` operands into the fiber's locals, with the first
    /// declared local ending on top. The machine owns the operand stack, so
    /// the move is implemented here, and the primitive keeps only its
    /// validation.
    fn bindLocals(self: *Fiber, count: usize) error{OutOfMemory}!void {
        try self.locals.ensureUnusedCapacity(self.allocator, count);
        const base = self.stack.items.len - count;
        var remaining = count;
        while (remaining != 0) {
            remaining -= 1;
            self.locals.appendAssumeCapacity(self.stack.items[base + remaining]);
        }
        self.stack.shrinkRetainingCapacity(base);
    }

    fn readLocal(self: *Fiber, index: usize) error{OutOfMemory}!void {
        const depth = self.locals.items.len;
        try self.pushBorrowed(self.locals.items[depth - 1 - index]);
    }

    fn unbindLocals(self: *Fiber, count: usize) void {
        for (0..count) |_| {
            const item = self.locals.pop().?;
            self.releases.releaseValue(item);
        }
    }

    /// Detaches the installed continuation and destroys it. Every driver that
    /// has finished its own work ends this way. Because every driver goes
    /// through this one function, the inline driver storage never reaches the
    /// allocator.
    pub fn retireDriver(self: *Fiber, driver: anytype) void {
        self.detachWorkDriver(driver);
        self.finishDriver(driver);
    }
    /// Removes the currently installed type-erased continuation without
    /// calling its destructor. A driver that replaces itself calls this before
    /// it destroys its concrete state and installs its typed successor.
    pub fn detachWorkDriver(self: *Fiber, context: anytype) void {
        const driver = self.takeWorkDriver().?;
        std.debug.assert(driver.context == @as(*anyopaque, @ptrCast(context)));
    }
    /// Charges one finished application continuation to the fiber's fuel,
    /// exactly as fetching a form does. A body that dispatches nothing still
    /// spends fuel here, so an empty iteration reaches the point where fuel
    /// runs out, the fiber checks for cancellation, and the turn ends. The
    /// continuation itself never ends a turn. Instead, the same bound that
    /// limits a run of forms also limits a run of resumed continuations.
    pub fn chargeContinuationStep(self: *Fiber) void {
        self.fuel -|= 1;
    }

    /// Returns the step that proves this callback installed the work that will
    /// launch its nested inline application. The machine validates the proof
    /// against the driver that is still installed before it preserves the
    /// parent frame.
    pub fn suspendInlineApplication(self: *Fiber) ApplicationStep {
        const driver = self.workDriver() orelse unreachable;
        return .{ .suspend_inline = @ptrCast(driver.context) };
    }
    /// Starts the ordinary qualified-name loader without executing or importing
    /// an export. The caller supplies an initialized root fiber and drives it
    /// through `runInitializedRoot`. Reflection and completion use this same
    /// path.
    pub fn loadModuleOnly(self: *Fiber, name: intern.ModuleName) MachineError!void {
        self.active_word = .plain(intern.moduleId(name));
        try self.autoLoadModule(name, .{
            .qualified = intern.moduleId(name),
            .continuation = .load_only,
        });
    }

    /// Retries a reflection primitive after loading the module of its
    /// qualified operand. The primitive already consumed its symbol before it
    /// found that the module is not loaded. This function restores that
    /// operand, including its link, rewinds the primitive call, and then uses
    /// the same load-and-retry protocol as executable dispatch.
    pub fn retryQualifiedOperandAfterLoad(
        self: *Fiber,
        requested: value.Symbol,
        module: binder.UnregisteredModule,
    ) MachineError!WorkProgress {
        try self.replayOperand(requested);
        try self.autoLoadModule(module.name, .{
            .qualified = requested.name,
            .continuation = .replay,
        });
        return .detached;
    }
    /// Starts an automatic load of the module `name`. A completed load
    /// registers the module before it resumes the tagged qualified operation.
    /// The requested spelling also identifies a misspelled export in the final
    /// undefined-word error.
    fn autoLoadModule(
        self: *Fiber,
        name: intern.ModuleName,
        request: load.QualifiedLoadRequest,
    ) MachineError!void {
        return load.autoLoadModule(.of(self), name, request);
    }
    pub fn loadSourceOnly(self: *Fiber, source: *const module_search.Source) MachineError!void {
        return load.loadSource(.of(self), source);
    }

    /// Fails when `name` is reserved for the standard library and the running
    /// unit is not loading the standard library. Standard-library names are
    /// reserved, like `core`, because only embedded loading registers them, so
    /// a standard-library name refers to the same module in every root, whether
    /// or not the module has loaded. User registration or removal under such a
    /// name fails with `'domain`.
    pub fn refuseReservedModule(self: *Fiber, name: intern.ModuleName) MachineError!void {
        if (self.registrant == .standard_library) return;
        if (module_lookup.embeddedLibrary(name) == null) return;
        return self.failFmt(
            .domain,
            "module name `{s}` is reserved for the standard library",
            .{intern.get(intern.moduleId(name))},
        );
    }

    /// Returns a lookup of the module `name` in a view that the lookup
    /// holds.
    pub fn moduleLookup(self: *Fiber, name: intern.ModuleName) module_lookup.HeldModuleLookup {
        const view = self.inherited.registry.view();
        return .{ .view = view, .cursor = view.moduleCursor(name) };
    }

    /// Fails when a load of a found file tries to register a module that the
    /// file does not declare. The load of a found file, including any `@load`
    /// it makes, registers only the modules that the file declares. Any other
    /// unit may register any name.
    pub fn refuseUnexportedModule(self: *Fiber, name: intern.ModuleName) MachineError!void {
        const source = self.registrant.foundSource() orelse return;
        if (source.exports(name)) return;
        return self.failFmt(
            .domain,
            "module `{s}` is not declared by its source file `{s}`",
            .{ intern.get(intern.moduleId(name)), source.path() },
        );
    }
    /// Parses and runs `source`. Takes ownership of `source` on success and on
    /// failure.
    pub fn parseSourceOwned(self: *Fiber, source: []u8) MachineError!void {
        return load.parseSource(.of(self), source);
    }
    /// Implements `path @load`. The file runs as a stack-isolated unit on an
    /// empty stack.
    pub fn loadFileOwned(self: *Fiber, path: []u8, path_value: Value) MachineError!void {
        return load.loadFile(.of(self), path, path_value, self.active_word);
    }
    /// Records the path or URL that caused the failure being raised, which is
    /// the shape that every host I/O error reports. This function keeps
    /// `ErrorDataKey` private while it lets a builtin module attach the one
    /// datum that the module owns.
    pub fn addErrorPath(self: *Fiber, path: Value) void {
        self.pendingFailure().addData(.path, path);
    }
    /// Attaches the stable data that every capability-gated filesystem failure
    /// holds: the public operation, the filesystem root and the path (or both
    /// ends of a transfer), and a portable reason symbol from a closed set.
    pub fn addErrorFilesystem(self: *Fiber, data: FilesystemErrorData) void {
        const failure = self.pendingFailure();
        failure.addData(.operation, data.operation);
        switch (data.target) {
            .single => |single| {
                failure.addData(.root, single.root);
                failure.addData(.path, single.path);
            },
            .transfer => |transfer| {
                failure.addData(.@"source-root", transfer.source_root);
                failure.addData(.@"source-path", transfer.source_path);
                failure.addData(.@"destination-root", transfer.destination_root);
                failure.addData(.@"destination-path", transfer.destination_path);
            },
        }
        failure.addData(.reason, data.reason);
    }
    /// Attaches the `'reason` symbol, from a closed set, that a capability
    /// refusal reports, so programs branch on the symbol rather than the
    /// message.
    pub fn addErrorReason(self: *Fiber, reason: Value) void {
        self.pendingFailure().addData(.reason, reason);
    }
    /// Returns the failure for an unset variable in `getenv`. An unset
    /// variable raises an error that holds the requested name, and it never
    /// produces an empty string.
    pub fn unsetEnvironVariable(
        self: *Fiber,
        name: []const u8,
        name_value: Value,
    ) MachineError {
        const failure = self.failFmt(.io, "environment variable `{s}` is not set", .{name});
        self.pendingFailure().addData(.name, name_value);
        return failure;
    }
    /// Resolves one environment variable against the session snapshot.
    pub fn environLookup(self: *Fiber, name: []const u8) Environ.LookupCursor {
        const entries: []const Environ.Entry =
            self.inherited.runtime().environ.entries;
        return .{ .entries = entries, .name = name };
    }
    /// Returns the failure for a resolution miss. The failure reports the
    /// reference that the program actually wrote, including a dotted reference
    /// whose module never loaded, together with the lookup chain that was
    /// searched.
    pub fn undefinedWordIn(self: *Fiber, word: u32, chain: LookupChain) MachineError {
        const failure = self.failFmt(.undefined_word, "undefined word `{s}`", .{intern.get(word)});
        self.pendingFailure().addData(.name, .{ .symbol = .{ .name = word } });
        self.addLookupChain(chain) catch return error.OutOfMemory;
        return failure;
    }
    /// Returns the same failure as `undefinedWordIn`, for a name that is not
    /// the word currently being traced. The active word becomes the requested
    /// name, so the diagnostic reports the name that was requested.
    pub fn undefinedNameIn(self: *Fiber, name: u32, chain: LookupChain) MachineError {
        self.active_word = .plain(name);
        return self.undefinedWordIn(name, chain);
    }
    fn addLookupChain(self: *Fiber, chain: LookupChain) error{OutOfMemory}!void {
        const named = try intern.intern(chain.spelling());
        self.pendingFailure().addData(.scope, .{ .symbol = .{ .name = named } });
    }
    pub fn available(self: *const Fiber) usize {
        return self.stack.items.len - self.floor.base;
    }
    pub inline fn require(self: *Fiber, count: usize) MachineError!void {
        // The hot path makes one comparison. `guard` is the stack base unless
        // the innermost soft floor has returned originals above it.
        if (count > self.stack.items.len - self.floor.guard) return self.requireAcross(count);
    }
    noinline fn requireAcross(self: *Fiber, count: usize) MachineError!void {
        @branchHint(.cold);
        if (!try floor_api.cover(self, count)) return self.failUnderflow(count);
    }
    noinline fn failUnderflow(self: *Fiber, count: usize) MachineError {
        @branchHint(.cold);
        return self.failUnderflowOf(self.activeWordName(), count);
    }
    /// Returns the failure of a locals binder that cannot take its values.
    /// The reader lowered the binder into the reserved `_ll`, which refers to
    /// nothing that a program wrote. When the binder opens a word's body, it
    /// is that word's arity check, so the word fails as a primitive would: the
    /// word is the failing word, and its body activation, which never got past
    /// entry, is not repeated in the trace. When the binder opens any other
    /// quotation, there is no word to report, and the binding itself fails.
    noinline fn failBinding(self: *Fiber, count: usize) MachineError {
        @branchHint(.cold);
        const current = &self.current.?;
        const owner = current.activation.bodyOwner();
        self.active_word = owner;
        if (owner == no_word) return self.failUnderflowOf("local binding", count);
        const attribution = current.activation.attribution;
        current.activation.release(self.releases);
        current.activation = .none;
        const failure = self.failUnderflowOf(self.activeWordName(), count);
        // A helper's arity check fails at its caller. The call site was
        // released together with the activation, so the report omits a
        // position instead.
        self.pendingFailure().word_attribution = attribution;
        return failure;
    }
    fn failUnderflowOf(self: *Fiber, subject: []const u8, count: usize) MachineError {
        const failure = self.failFmt(
            .underflow,
            "{s} needs {d} stack value{s}, but found {d}",
            .{
                subject,
                count,
                if (count == 1) "" else "s",
                self.available(),
            },
        );
        self.pendingFailure().addData(.needed, .{ .int = @intCast(count) });
        self.pendingFailure().addData(.available, .{ .int = @intCast(self.available()) });
        return failure;
    }
    /// Fails the way an operand check that is short by `count` values
    /// fails.
    pub fn failShort(self: *Fiber, count: usize) MachineError {
        return self.failUnderflow(count);
    }
    pub fn popValue(self: *Fiber) MachineError!heap.OwnedValue {
        try self.require(1);
        return .init(self.releases, self.takeStackOwned().?);
    }
    /// Pops the top operand in the form that a list built at run time stores
    /// (see `value.datum`). Every word that moves a stack value into a list
    /// element pops it this way.
    pub fn popDatum(self: *Fiber) MachineError!heap.OwnedValue {
        try self.require(1);
        return .init(self.releases, value.datum(self.takeStackOwned().?));
    }
    /// Pops the top two operands, after one underflow check, and returns the
    /// lower one first.
    pub fn popPair(self: *Fiber) MachineError!struct { heap.OwnedValue, heap.OwnedValue } {
        try self.require(2);
        const right = self.takeStackOwned().?;
        const left = self.takeStackOwned().?;
        return .{ .init(self.releases, left), .init(self.releases, right) };
    }
    fn popChecked(
        self: *Fiber,
        comptime expected: []const u8,
        comptime accepts: fn (Value) bool,
    ) MachineError!heap.OwnedValue {
        var item = try self.popValue();
        errdefer item.deinit();
        if (!accepts(item.borrow())) return self.typeError(expected);
        return item;
    }
    pub fn popList(self: *Fiber) MachineError!heap.OwnedValue {
        return self.popChecked("a list", struct {
            fn accepts(item: Value) bool {
                return item == .list;
            }
        }.accepts);
    }
    pub fn popDict(self: *Fiber) MachineError!heap.OwnedValue {
        return self.popChecked("a dict", struct {
            fn accepts(item: Value) bool {
                return item == .dict;
            }
        }.accepts);
    }
    pub fn popQuotation(self: *Fiber) MachineError!heap.OwnedValue {
        return self.popChecked("a quotation/list", struct {
            fn accepts(item: Value) bool {
                return item == .list;
            }
        }.accepts);
    }
    pub fn popString(self: *Fiber) MachineError!heap.OwnedValue {
        return self.popChecked("a string", struct {
            fn accepts(item: Value) bool {
                return item.isString();
            }
        }.accepts);
    }
    /// Pops a symbol operand with its link as written, which an explicit
    /// lookup resolves in the symbol's own root.
    pub fn popWord(self: *Fiber) MachineError!value.Symbol {
        var item = try self.popValue();
        defer item.deinit();
        return switch (item.borrow()) {
            .symbol => |word| .{ .name = word.name, .link = env.unquoted(word.link) },
            else => self.typeError("a symbol name"),
        };
    }
    pub fn popSymbol(self: *Fiber) MachineError!u32 {
        var item = try self.popValue();
        defer item.deinit();
        return switch (item.borrow()) {
            .symbol => |name| name.name,
            else => self.typeError("a symbol name"),
        };
    }
    pub fn discard(self: *Fiber, count: usize) void {
        std.debug.assert(self.available() >= count);
        self.floor.noteShrink(self.stack.items.len - count);
        for (0..count) |_| self.releases.releaseValue(self.takeStackOwned().?);
    }
    pub fn reserveStack(self: *Fiber, count: usize) error{OutOfMemory}!StackReservation {
        try self.stack.ensureUnusedCapacity(self.allocator, count);
        return .init(self, count);
    }
    pub fn reserveStackReplacement(
        self: *Fiber,
        input_count: usize,
        output_count: usize,
    ) error{OutOfMemory}!StackReplacement {
        std.debug.assert(self.available() >= input_count);
        const base = self.stack.items.len - input_count;
        try self.stack.ensureTotalCapacity(self.allocator, base + output_count);
        return .{
            .fiber = self,
            .base = base,
            .input_count = input_count,
            .output_count = output_count,
        };
    }
    pub fn nativeInputBorrowed(self: *const Fiber, input_count: usize, index: usize) Value {
        std.debug.assert(index < input_count and self.available() >= input_count);
        return self.stack.items[self.stack.items.len - input_count + index];
    }
    /// Returns one value in the currently visible operand window, counting
    /// from the bottom. Checkpoint cursors retain the returned borrowed value
    /// before they yield. No raw stack storage escapes this function.
    pub fn visibleOperandBorrowed(self: *const Fiber, index: usize) Value {
        std.debug.assert(index < self.available());
        return self.stack.items[self.floor.base + index];
    }
    /// Pushes `item` and takes ownership of it. On success the stack owns
    /// it. If the stack cannot grow, the release domain owns the item and
    /// retires it in constant time.
    pub inline fn pushOwned(self: *Fiber, item: Value) error{OutOfMemory}!void {
        // A push is a capacity test and a store. Only growth makes a call.
        const stack = &self.stack;
        if (stack.items.len == stack.capacity) return self.pushOwnedGrowing(item);
        stack.appendAssumeCapacity(item);
    }
    fn pushOwnedGrowing(self: *Fiber, item: Value) error{OutOfMemory}!void {
        self.stack.append(self.allocator, item) catch {
            self.releases.releaseValue(item);
            return error.OutOfMemory;
        };
    }
    /// Pushes `item` into a stack position that this primitive freed by
    /// popping, so the push cannot grow the stack. Takes ownership of `item`.
    pub fn pushIntoFreed(self: *Fiber, item: Value) void {
        self.stack.appendAssumeCapacity(item);
    }
    pub fn pushBorrowed(self: *Fiber, item: Value) error{OutOfMemory}!void {
        heap.retainValue(item);
        return self.pushOwned(item);
    }
    /// Places the pending failure at `code[index]`, the position that the
    /// failing path ran in place of, unless an inner position already holds
    /// it.
    pub fn setFailureSite(self: *Fiber, code: *Header, index: u32) void {
        if (self.pendingFailureOptional()) |pending| if (pending.site == null) {
            pending.site = .{ .token = .{ .code = code, .index = index } };
        };
    }
    /// Makes the evaluation that `beginKeepingCaller` suspended current again,
    /// at the form that launched the application. The application's own frame
    /// must already have been popped.
    fn resumeKeptCaller(self: *Fiber, index: u32) void {
        self.current = self.popFrame(.eval);
        self.active_index = index;
    }
    /// Reports the pending failure of an application that `beginKeepingCaller`
    /// launched at the form that launched it, as a failure of that form.
    pub fn failKeptCaller(self: *Fiber, index: u32) void {
        self.resumeKeptCaller(index);
        self.setFailureSite(self.current.?.code, index);
    }
    pub fn setWorkDriverSite(self: *Fiber, code: *Header, index: u32) void {
        if (self.workDriver()) |driver| driver.site = .{ .code = code, .index = index };
    }

    /// Installs a park request. Every parking word goes through this
    /// function.
    pub fn park(self: *Fiber, request: ParkRequest) MachineError!void {
        self.installParkRequest(request);
    }

    /// Whether the words after a phrase head continue a recognized phrase. When
    /// they do, the phrase has already run in their place.
    pub fn continuesPhrase(self: *Fiber, first_entry: u16) MachineError!bool {
        return idioms.applyHeaded(self, first_entry);
    }
    /// Returns the forms after the dispatching word in its own code, when the
    /// word was dispatched from a source position and `count` forms follow it.
    /// A word reached any other way, such as an invocation or a replay, has no
    /// phrase after it.
    pub fn followingForms(self: *const Fiber, count: u32) ?FollowingForms {
        const current = if (self.current) |*running| running else return null;
        const next = switch (current.position) {
            .source => |index| index,
            .invocation, .replay, .redispatch => return null,
        };
        if (next == 0 or next - 1 != self.active_index) return null;
        if (@as(u64, next) + count > current.code.length()) return null;
        return .{ .code = current.code, .start = next };
    }
    const FollowingForms = struct {
        code: *Header,
        start: u32,

        pub fn at(self: FollowingForms, offset: u32) Value {
            return list.atUnchecked(.{ .list = self.code }, self.start + offset);
        }
    };
    /// Consumes `count` following forms that a recognized phrase executed.
    pub fn skipFollowingForms(self: *Fiber, count: u32) void {
        const current = &self.current.?;
        current.position = .{ .source = current.position.source + count };
    }
    /// Releases the current activation when a phrase runs to the end of its
    /// code. Such a phrase finishes the code as a tail call would, so the
    /// code's own word no longer appears in a trace.
    pub fn commitPhraseTrace(self: *Fiber) void {
        const current = &self.current.?;
        if (current.nextIndex() >= current.code.length()) {
            current.activation.release(self.releases);
            current.activation = .none;
        }
    }
    /// Traces the pending failure through `word`, the definition whose frame
    /// the failing path omitted, unless an inner definition is already
    /// recorded.
    fn setFailureTraceParent(self: *Fiber, word: intern.TraceWord, attribution: env.Attribution) void {
        if (self.pendingFailureOptional()) |pending| if (pending.trace_parent == null) {
            pending.trace_parent = word;
            pending.trace_parent_attribution = attribution;
        };
    }
    fn takePrimitiveFailure(self: *Fiber) ?EclErr {
        if (!self.hasPendingFailure()) return null;
        const failure = self.takePendingForUnwind();
        self.finishUnwindCaught();
        return failure;
    }
    fn installPrimitiveFailure(self: *Fiber, failure_value: EclErr) MachineError {
        self.installPendingFailure(failure_value);
        if (self.pendingFailure().word == null and self.active_word != no_word) {
            self.pendingFailure().word = self.active_word;
        }
        return error.Ecl;
    }
    pub fn continueWithIdiom(self: *Fiber, request: IdiomRequest, fallback: IdiomFallback) MachineError!void {
        return idioms.tryApply(self, request, fallback);
    }
    /// Returns the active word as a diagnostic spells it. A module-local word
    /// has no single interned spelling, so the spelling is written into the
    /// fiber's scratch buffer, and the returned slice is valid until the next
    /// call.
    pub fn activeWordName(self: *Fiber) []const u8 {
        if (self.active_word == no_word) return "evaluation";
        return self.active_word.render(&self.word_scratch);
    }
    pub fn fail(self: *Fiber, kind: ErrorKind, message: []const u8) MachineError {
        self.installPendingFailure(EclErr.init(kind, message));
        if (self.active_word != no_word) self.pendingFailure().word = self.active_word;
        return error.Ecl;
    }
    /// Fails with the error data of a port observation. Diagnostic views are
    /// bounded and hold no capability. Their values must be retained before
    /// the driver that produced the observation releases its resource or
    /// exchange.
    pub fn failWithErrorData(self: *Fiber, observation: @import("port_error_data.zig").Observation) MachineError {
        const report = switch (observation.report) {
            .out_of_memory => return error.OutOfMemory,
            .report => |report| report,
        };
        const failure = self.fail(report.kind, report.message[0..report.len]);
        const pending = self.pendingFailure();
        comptime {
            if (@import("port_error_data.zig").max_entries + 2 > @typeInfo(@FieldType(EclErr, "data")).array.len)
                @compileError("native diagnostics must reserve space for source diagnostics");
        }
        if (observation.details) |details| for (0..details.len()) |index| {
            const item = details.value(index);
            heap.retainValue(item);
            pending.data[pending.data_len] = .{ .key = .{ .symbol = details.key(index) }, .value = item };
            pending.data_len += 1;
        };
        return failure;
    }
    fn failAtSource(
        self: *Fiber,
        message: []const u8,
        source_name: []const u8,
        span: reader.Span,
    ) MachineError {
        const owned_source_name = self.allocator.dupe(u8, source_name) catch
            return error.OutOfMemory;
        const failure = self.fail(.parse, message);
        self.pendingFailure().site = .{ .explicit_location = .{
            .source_name = owned_source_name,
            .span = span,
        } };
        return failure;
    }
    pub fn failFmt(
        self: *Fiber,
        kind: ErrorKind,
        comptime format: []const u8,
        args: anytype,
    ) MachineError {
        self.installPendingFailure(EclErr.initFmt(kind, format, args));
        if (self.active_word != no_word) self.pendingFailure().word = self.active_word;
        return error.Ecl;
    }
    pub fn typeError(self: *Fiber, expected: []const u8) MachineError {
        return self.failFmt(
            .type,
            "{s} expected {s}",
            .{ self.activeWordName(), expected },
        );
    }
    /// Raises a language error at a zero-based logical data index. Kernels
    /// call this only after locating the first failing element.
    pub fn failAtIndex(
        self: *Fiber,
        kind: ErrorKind,
        message: []const u8,
        index: usize,
    ) MachineError {
        const failure = self.fail(kind, message);
        self.pendingFailure().addData(.index, .{ .int = @intCast(index) });
        return failure;
    }
    /// Raises a `` `domain `` failure for a dict lookup that missed. The
    /// failure holds the key that was not found.
    pub fn failMissingKey(self: *Fiber, message: []const u8, key: Value) MachineError {
        const failure = self.fail(.domain, message);
        self.pendingFailure().addData(.key, key);
        return failure;
    }
    /// Reports the two leading-axis lengths that failed to conform.
    pub fn conformError(self: *Fiber, left: usize, right: usize) MachineError {
        const failure = self.failFmt(
            .conform,
            "{s} cannot conform leading axes {d} and {d}",
            .{ self.activeWordName(), left, right },
        );
        self.pendingFailure().addData(.left, .{ .int = @intCast(left) });
        self.pendingFailure().addData(.right, .{ .int = @intCast(right) });
        return failure;
    }
    pub fn applicationContractError(
        self: *Fiber,
        opaque_site: *ApplicationContractSite,
        quotation: *Header,
        expected: Value,
        depths: ApplicationDepths,
        index: ?usize,
    ) MachineError {
        const failure = if (index) |element_index|
            self.failFmt(
                .contract,
                "{s} quotation at element {d} violated its stack effect; expected final depth {d} from {d} seeded value{s}, observed {d}",
                .{
                    self.activeWordName(),
                    element_index,
                    depths.expected,
                    depths.seeded,
                    if (depths.seeded == 1) "" else "s",
                    depths.observed,
                },
            )
        else
            self.failFmt(
                .contract,
                "{s} quotation violated its stack effect; expected final depth {d} from {d} seeded value{s}, observed {d}",
                .{
                    self.activeWordName(),
                    depths.expected,
                    depths.seeded,
                    if (depths.seeded == 1) "" else "s",
                    depths.observed,
                },
            );
        self.pendingFailure().addData(.expected, expected);
        self.pendingFailure().addData(.seeded, .{ .int = @intCast(depths.seeded) });
        self.pendingFailure().addData(.observed, .{ .int = @intCast(depths.observed) });
        if (index) |element_index| {
            self.pendingFailure().addData(.index, .{ .int = @intCast(element_index) });
        }
        const site: *ApplicationSelection = @ptrCast(@alignCast(opaque_site));
        self.pendingFailure().site = .{ .contract_quotation = site.takeFailureSite(quotation) };
        return failure;
    }
    /// Checks for cancellation at a safe point. A flat loop calls this between
    /// bounded chunks. Kernels never create threads or make scheduling
    /// decisions themselves.
    pub fn pollKernel(self: *Fiber) MachineError!void {
        self.polls += 1;
        if (self.cancelled.load(.acquire)) {
            @branchHint(.cold);
            return self.failCancelled();
        }
    }
    /// Installs the cancellation failure. This function is out of line,
    /// because the check is inlined wherever a driver step begins, and almost
    /// no check takes this path.
    noinline fn failCancelled(self: *Fiber) MachineError {
        return self.fail(.cancelled, "unit cancelled");
    }
    /// Charges logical work against the fiber's single work budget for the
    /// turn. The remainder is stored on the fiber, so ragged recursion and
    /// consecutive short loops cannot avoid the 65,536-element cancellation
    /// bound by resetting a local index. Each call charges at most one quantum.
    /// A block that reaches the end of the budget checks for cancellation
    /// before it runs, and it exhausts the turn.
    pub fn advanceKernel(self: *Fiber, amount: usize) MachineError!void {
        _ = try self.chargeKernel(amount);
    }
    /// Returns the amount that a typed cursor may still charge before the turn
    /// ends. A loop bounds its next half-open range by this amount, so that the
    /// range it commits to is a range that the budget can pay for, rather than
    /// reaching the end of the budget in the middle of a chunk.
    pub fn remainingKernelBudget(self: *const Fiber) usize {
        return self.kernel_budget.remaining;
    }
    /// Returns the result for a step that may have installed a park request.
    /// The fiber parks if the step installed one, and otherwise it has more of
    /// its own work to do.
    pub fn afterStep(self: *const Fiber) WorkProgress {
        return if (self.hasParkRequest()) .{ .yielded = .park } else .stepped;
    }
    /// Returns the fiber's work budget for work done on its behalf in this
    /// turn. A cursor charges it directly and passes the same pointer to any
    /// cursor that it drives, so nested work cannot begin a quantum of its own.
    /// The machine handles exhaustion after the driver returns.
    pub fn workBudget(self: *Fiber) *poll_api.WorkBudget {
        return &self.kernel_budget;
    }
    /// Checks for cancellation when a cancellable completion's last charge
    /// ended the turn, before the completion passes control on. Committed
    /// delivery and failure cleanup must not call this function.
    pub fn pollCancellableCompletion(self: *Fiber) MachineError!void {
        if (turn_core.completionPolls(self.workBudget().*)) try self.pollKernel();
    }
    /// Charges work that has already been committed, such as an inline kernel
    /// block that cannot stop part way. A charge that reaches the end of the
    /// turn's work budget checks for cancellation and leaves the budget
    /// exhausted, so it never begins a second quantum within the same turn.
    fn chargeKernel(self: *Fiber, amount: usize) MachineError!bool {
        std.debug.assert(amount <= kernel_poll_quantum);
        if (amount == 0) return false;
        if (comptime root_execution_metrics_enabled)
            self.root_execution_metrics.logical_transitions += amount;
        if (!turn_core.charge(&self.kernel_budget, amount)) return false;
        try self.pollKernel();
        return true;
    }
    /// Applies a quotation inline and takes ownership of its header. Its words
    /// are resolved when execution reaches them.
    pub fn callOwned(self: *Fiber, quotation: *Header) error{OutOfMemory}!void {
        return self.callProgramOwned(quotation, .owned);
    }

    /// Runs `quotation` inline with the caller, and resolves one form at a
    /// time.
    pub fn callProgramOwned(self: *Fiber, quotation: *Header, program: Program) error{OutOfMemory}!void {
        std.debug.assert(program == .owned);
        const site = self.current.?.site;
        const application_tail = self.tailApplicationIndex();
        // An application that selects its quotation for a contract is found
        // through that quotation's own code, so the quotation runs as written.
        const flattened = if (application_tail == .none) flatten.of(self, site, quotation) catch {
            self.releases.releaseHeader(quotation);
            return error.OutOfMemory;
        } else null;
        const effect_tail = self.replaceTailEffectCandidate(quotation);
        if (application_tail.get()) |application_index| {
            const frame = &self.frames.items[@backingInt(application_index)];
            std.debug.assert(frame.* == .application);
            frame.application.selection.selectBorrowed(quotation);
        }
        const inherited = self.suspendCurrent() catch {
            self.releases.releaseHeader(quotation);
            return error.OutOfMemory;
        };
        const code = if (flattened) |record| run: {
            heap.incRef(record.code);
            record.enter(self.frames.items.len + 1);
            self.releases.releaseHeader(quotation);
            break :run record.code;
        } else quotation;
        self.current = .{
            .code = code,
            .program = program,
            .position = .{ .source = 0 },
            .site = site,
            .activation = inherited,
            .effect_tail = effect_tail,
            .application_tail = application_tail,
            .application_selection = application_tail,
            .flattened = flattened != null,
        };
    }

    /// Replaces the source effect check's candidate with `code`, so that the
    /// completion contract follows the tail control that the source wrote.
    /// Generic application machinery deliberately does not call this function,
    /// because its continuation restarts once per element and must not add a
    /// pair of atomic code-header operations to that hot path.
    fn replaceTailEffectCandidate(self: *Fiber, code: *Header) MaybeIndex(EffectCheckIndex) {
        const current = if (self.current) |*running| running else return .none;
        const check_index = current.effect_tail.get() orelse return .none;
        if (!self.isSourceTailPosition(current)) return .none;
        std.debug.assert(self.effect_check_index == check_index);
        const frame = &self.frames.items[@backingInt(check_index)];
        std.debug.assert(frame.* == .effect_check);
        frame.effect_check.replaceSourceCandidate(self.releases, code);
        return current.effect_tail;
    }

    /// Passes one application's authority through ordinary tail word dispatch
    /// without changing its selected quotation. Only a dynamic `apply` marks
    /// code for an ownership transfer into the candidate.
    fn tailApplicationIndex(self: *Fiber) MaybeIndex(ApplicationFrameIndex) {
        const current = if (self.current) |*running| running else return .none;
        if (current.application_tail == .none) return .none;
        if (!self.isSourceTailPosition(current)) return .none;
        return current.application_tail;
    }

    fn validateApplicationProvenanceTarget(
        self: *Fiber,
        target: *const ApplicationProvenanceTarget,
    ) ?ApplicationFrameIndex {
        const raw = @intFromPtr(target);
        const raw_index: u32 = @truncate(raw);
        const raw_nonce: u32 = @truncate(raw >> 32);
        if (raw_nonce == 0 or raw_index >= self.frames.items.len) return null;
        const index: ApplicationFrameIndex = @fromBackingInt(@intCast(raw_index));
        const frame = &self.frames.items[@backingInt(index)];
        if (frame.* != .application) return null;
        const nonce = frame.application.provenance_nonce orelse return null;
        if (@backingInt(nonce) != raw_nonce) return null;
        return index;
    }

    /// Captures the current tail-selection boundary for trusted control code
    /// that must suspend through bounded native work before it can launch the
    /// quotation that it selected. The frame owns the nonce. Moving the frame
    /// preserves the nonce, and retiring the frame makes the handle stale.
    pub fn applicationProvenanceTarget(
        self: *Fiber,
    ) error{OutOfMemory}!?*const ApplicationProvenanceTarget {
        const index = self.tailApplicationIndex().get() orelse return null;
        const frame = &self.frames.items[@backingInt(index)];
        std.debug.assert(frame.* == .application);
        if (frame.application.provenance_nonce == null)
            frame.application.provenance_nonce = try nextApplicationNonce();
        return encodeApplicationProvenanceTarget(index, frame.application.provenance_nonce.?);
    }

    /// Retires an exhausted Eval and takes ownership of it. A dynamically
    /// applied quotation moves the header that it already owns into the
    /// application frame, and every other Eval is released as usual. This delays
    /// one existing release, but it adds no retain and release pair.
    fn retireCompletedEval(self: *Fiber, current: *const Eval) void {
        current.activation.release(self.releases);
        self.retireCompletedCode(current);
    }
    /// Performs `retireCompletedEval` for an evaluation whose activation has
    /// already been passed on, so only its code remains to retire.
    inline fn retireCompletedCode(self: *Fiber, current: *const Eval) void {
        if (current.application_selection.get()) |application_index| {
            const frame = &self.frames.items[@backingInt(application_index)];
            std.debug.assert(frame.* == .application);
            frame.application.selection.completeOwned(self.releases, current.intoCode(self.releases));
        } else {
            current.program.release(self.releases, current.code);
        }
    }

    /// Whether the evaluation is at a tail position of its source. Locals that
    /// the reader lowered end in a `_dl` operation. That cleanup must run after
    /// the final form that the source wrote, but it does not make a final
    /// control transfer non-tail. This exact reserved epilogue is the only
    /// continuation shape that receives this exception.
    fn isSourceTailPosition(self: *const Fiber, current: *const Eval) bool {
        const length = current.code.length();
        if (current.nextIndex() == length) return true;
        if (length - current.nextIndex() == 1) {
            const drop = list.atUnchecked(.{ .list = current.code }, current.nextIndex());
            // A quoted copy of the operation pushes itself rather than dropping
            // locals.
            if (drop != .symbol or env.isQuoted(drop.symbol.link) or drop.symbol.name != self.environment.localsWords().drop) return false;
            const count = env.localOperand(drop.symbol.link) orelse return false;
            return count <= self.locals.items.len;
        }
        return false;
    }
    /// Starts one quotation application. This function takes ownership of
    /// `application.context` on every path. The application's callback either
    /// returns null, when it has finished, or moves that same ownership into
    /// the next application.
    pub fn beginApplication(self: *Fiber, application: Application, launch: Launch) MachineError!void {
        return self.launchApplication(.fresh, application, launch, .none);
    }
    /// Starts an application as `beginApplication` does, but keeps the running
    /// evaluation suspended beneath it even when that evaluation has no forms
    /// left. The application can then end with a `call` step, which the
    /// evaluation makes as if the application had never run. Therefore a call
    /// in tail position remains a tail call, and it receives the evaluation's
    /// tail authority.
    pub fn beginKeepingCaller(self: *Fiber, application: Application, launch: Launch) MachineError!void {
        return self.launchApplication(.keeping_caller, application, launch, .none);
    }
    /// Launches an application by pushing its frame and starting its first
    /// quotation. Takes ownership of `application` and `inherited` on every
    /// path.
    fn launchApplication(
        self: *Fiber,
        /// A fresh application suspends the running evaluation and takes the
        /// activation that it passes on. A relaunch brings its frame's
        /// activation. An application that keeps its caller suspends the
        /// running evaluation without retiring it.
        comptime kind: enum { fresh, keeping_caller, relaunch },
        application: Application,
        launch: Launch,
        /// A relaunch's activation, which is moved into the frame on every
        /// path.
        inherited: Activation,
    ) MachineError!void {
        self.require(application.seeded) catch |err| {
            inherited.release(self.releases);
            application.discard(self.releases, self.allocator);
            return err;
        };
        const base = StackWindow.init(self.stack.items.len, application.seeded) orelse unreachable;
        const provenance_target: ?ApplicationFrameIndex = switch (application.provenance) {
            .boundary => null,
            .selected_target => |target| self.validateApplicationProvenanceTarget(target) orelse {
                inherited.release(self.releases);
                application.discard(self.releases, self.allocator);
                return self.fail(.domain, "application provenance target is stale or foreign");
            },
        };
        const select_initial = application.provenance != .boundary;
        // An application that selects its quotation for a contract is found
        // through that quotation's own code, so the quotation runs as written.
        const flattened = if (select_initial) null else flatten.of(self, application.driver.site, application.quotation) catch {
            inherited.release(self.releases);
            application.discard(self.releases, self.allocator);
            return error.OutOfMemory;
        };
        const activation = switch (kind) {
            .relaunch => inherited,
            .fresh => if (self.current != null) self.suspendCurrent() catch {
                application.discard(self.releases, self.allocator);
                return error.OutOfMemory;
            } else Activation.none,
            .keeping_caller => kept: {
                const lent = self.lentPastFlattened(&self.current.?);
                self.pushCurrent() catch {
                    application.discard(self.releases, self.allocator);
                    return error.OutOfMemory;
                };
                break :kept lent;
            },
        };
        // From here the frame owns the activation, so a failed append
        // releases the activation with the rest of the frame.
        const lent = activation.borrowed();
        const application_index: ApplicationFrameIndex = @fromBackingInt(@intCast(@as(u32, @intCast(self.frames.items.len))));
        // The frame is built in place, as `pushCurrent` builds an evaluation,
        // because a frame assembled separately would be copied whole into the
        // array.
        const new_frame = self.frames.addOne(self.allocator) catch {
            activation.release(self.releases);
            application.discard(self.releases, self.allocator);
            return error.OutOfMemory;
        };
        new_frame.* = .{ .application = .{
            .driver = application.driver,
            .mode = switch (launch) {
                .in_place => .{ .in_place = base },
                .isolated => .{ .isolated = self.floor.beneath() },
                .measured => |floor| .{ .measured = floor },
            },
            .activation = activation,
            .selection = .{},
        } };
        self.noteFrameDepth();
        switch (launch) {
            .in_place => {},
            .isolated => self.floor.set(base.base(), null),
            .measured => |floor| self.floor.enter(floor, base.base()),
        }
        if (select_initial) {
            const target = provenance_target.?;
            const frame = &self.frames.items[@backingInt(target)];
            std.debug.assert(frame.* == .application);
            frame.application.selection.selectBorrowed(application.quotation);
        }
        // The combinator state that the frame holds keeps the quotation for
        // the whole invocation, so each application borrows it. A flattened
        // list is held by the evaluation that runs it, because the cache that
        // made it may release it first.
        if (flattened) |record| {
            heap.incRef(record.code);
            record.enter(self.frames.items.len + 1);
        }
        self.current = .{
            .code = if (flattened) |record| record.code else application.quotation,
            .program = if (flattened != null) .owned else .borrowed,
            .flattened = flattened != null,
            .position = .{ .source = 0 },
            .site = application.driver.site,
            .activation = lent,
            .application_tail = .some(provenance_target orelse application_index),
            .application_selection = if (select_initial) .some(provenance_target.?) else .none,
        };
    }
    /// Opens a construction boundary for `@defm`. The name has already been
    /// validated. The body is evaluated against a new image, and completion
    /// publishes that image under the name. The image retains `doc`, and the
    /// caller keeps its own reference.
    pub fn moduleOwned(
        self: *Fiber,
        name: intern.ModuleName,
        body_header: *Header,
        doc: ?*env.DocumentationString,
        registrant: modules.Registrant,
    ) MachineError!void {
        return module_construction.begin(.of(self), name, body_header, doc, registrant);
    }
    /// Opens one construction boundary and takes ownership of the body. On
    /// success the boundary owns the body, and on every failure this function
    /// releases it. The image is consumed only once the boundary owns it.
    fn openImageBoundary(
        self: *Fiber,
        candidate: *modules.OwnedImage,
        word: intern.TraceWord,
        body_header: *Header,
    ) MachineError!void {
        const site: ExecutionSite = candidate.root().id;
        const dropped = self.suspendCurrent() catch {
            self.releases.releaseHeader(body_header);
            return error.OutOfMemory;
        };
        dropped.release(self.releases);
        if (self.frames.items.len >= max_frame_count) {
            self.releases.releaseHeader(body_header);
            return error.OutOfMemory;
        }
        try self.openBoundary(
            .{ .module = .{
                .image = candidate.move(),
                .root_code = body_header,
            } },
            @intCast(self.stack.items.len),
            word,
            body_header,
        );
        self.current = .{
            .code = body_header,
            .program = .owned,
            .position = .{ .source = 0 },
            .site = site,
            .activation = .none,
        };
    }
    /// Returns the context that an explicit lookup resolves under: the current
    /// view, which the context owns, and the environment that this fiber uses
    /// to find modules.
    fn resolutionContext(self: *Fiber) binder.Context {
        return .{
            .environment = self.environment,
            .view = self.inherited.registry.view(),
        };
    }

    /// Returns the cell of `word`. That is the cell that the word's link
    /// identifies, or, for a word that the implementation built for itself,
    /// the cell of the word's name written in core, which is the place such a
    /// word resolves in. As a result, every word that runs has a cell, and one
    /// rule resolves every word.
    pub fn cellOf(self: *Fiber, word: value.Symbol) error{OutOfMemory}!env.CellId {
        return switch (env.wordTarget(word.link)) {
            .cell => |id| id,
            // A lowered locals operation that is passed as a value is a
            // name like any other.
            .unlinked, .local => @fromBackingInt(try self.environment.linker(self.environment.coreRootId()).link(word.name)),
        };
    }

    /// Returns the definition that `word` refers to now, for a reader that
    /// examines the word before it runs. The result is the definition that
    /// the word's cell holds, or, when the cell is empty, the definition that
    /// one resolution against the current view finds, which the registry is
    /// asked to store in the cell. The turn keeps the definition alive,
    /// because the turn is a reader of the directory that owns it. Unlike
    /// dispatch, this function never loads a module: a word whose module is
    /// not registered returns null, and the reader treats it as a word it
    /// knows nothing about.
    pub inline fn denoted(self: *Fiber, word: value.Symbol) error{OutOfMemory}!?*env.Definition {
        if (env.isCell(word.link)) if (self.cells.of(word.link).definition.load(.seq_cst)) |definition| return definition;
        return self.resolveDenoted(word);
    }

    noinline fn resolveDenoted(self: *Fiber, word: value.Symbol) error{OutOfMemory}!?*env.Definition {
        // A word that is not linked to its cell may still have a cell whose
        // definition is cached. Reading it here keeps this path as fast as
        // dispatch; only an empty cell costs a directory walk.
        const cell = try self.cellOf(word);
        if (self.cells.of(@backingInt(cell)).definition.load(.seq_cst)) |definition| return definition;
        var lookup: ExplicitLookup = .{ .cell = cell };
        defer lookup.deinit();
        return switch (poll_api.drive(binder.Outcome, &lookup, .{self})) {
            .resolved => |definition| definition,
            .missed => null,
        };
    }

    /// Returns the trace word of `word` when the word currently refers to a
    /// builtin of core or of the standard library, and to `primitive` when
    /// one is given. Idiom recognition trusts only such words. Returns null
    /// for anything else.
    pub fn trustedBuiltin(self: *Fiber, word: value.Symbol, primitive: ?env.PrimitiveImpl) error{OutOfMemory}!?intern.TraceWord {
        if (binder.executableWord(.{ .symbol = word }) == null) return null;
        const definition = try self.denoted(word) orelse return null;
        if (definition.root == .session or (definition.root == .module and !ofStandardLibrary(definition))) return null;
        const code = definition.code();
        if (code != .builtin or (primitive != null and code.builtin != primitive.?)) return null;
        return definitionTraceWord(definition, word.name);
    }

    /// Returns what a stack summary reads of one word. A summary reads its
    /// words before the quotation runs, which may be while no evaluation is
    /// current, and regardless of where the quotation runs.
    pub fn summaryTarget(self: *Fiber, word: value.Symbol) error{OutOfMemory}!SummaryTarget {
        if (binder.executableWord(.{ .symbol = word }) == null) return .none;
        const definition = try self.denoted(word) orelse return .none;
        // This is checked after the cell is read, because a summary made of
        // words read on both sides of a store would be cached under a counter
        // value that outlasts the store. A walk that began earlier fails its
        // own closing check.
        if (self.inherited.registry.publishing()) return .none;
        // A checked call's failure reports the depth that it found, and only
        // the call itself can report that.
        const root = modules.definitionModule(definition);
        if (crossesChecked(self.environment, root, word)) return .none;
        return switch (definition.code()) {
            .native => .none,
            .builtin => |primitive| .{ .builtin = .{ .primitive = primitive, .effect = definition.effect } },
            .source => |executable| .{ .source = .{
                .definition = definition,
                .code = executable.code(),
                .root = root,
                .trace_word = definitionTraceWord(definition, word.name),
                .attribution = definition.attribution,
            } },
        };
    }

    /// Returns the current publication counter. A summary is valid when all
    /// of its resolutions were read under this value and it is still current
    /// at the end of the walk.
    pub fn currentPublication(self: *const Fiber) u64 {
        return self.inherited.registry.currentPublication();
    }

    /// Returns the plan of the finite iteration that applies the running
    /// code, when that code is the combinator's own quotation.
    fn applicationPlan(self: *Fiber) ?*ResolutionPlan {
        const current = &self.current.?;
        const index = current.application_tail.get() orelse return null;
        const plan = switch (self.frames.items[@backingInt(index)]) {
            .application => |application| application.driver.plan orelse return null,
            else => return null,
        };
        return if (plan.code == current.code) plan else null;
    }

    /// Returns the running finite iteration's entry for the position that is
    /// executing now, created on first use, or null when no plan applies.
    pub fn planEntry(self: *Fiber) error{OutOfMemory}!?*PlanEntry {
        const plan = self.applicationPlan() orelse return null;
        return try plan.entry(self.allocator, self.active_index);
    }

    /// Runs a lowered locals operation, which either binds the top `operand`
    /// values, reads local `operand`, or drops `operand` locals. The reader
    /// computed the operand, so the checks only protect against a word that
    /// was built or moved by hand.
    fn localOperation(self: *Fiber, name: u32, operand: u32) MachineError!void {
        const locals = self.environment.localsWords();
        self.active_word = .plain(name);
        if (name == locals.get) {
            if (operand >= self.locals.items.len) return self.fail(.domain, "_gl index is out of bounds");
            return self.readLocal(operand);
        }
        if (name == locals.load) {
            if (operand > self.stack.items.len - self.floor.guard and !try floor_api.cover(self, operand))
                return self.failBinding(operand);
            return self.bindLocals(operand);
        }
        if (name == locals.drop) {
            if (operand > self.locals.items.len) return self.fail(.domain, "_dl count exceeds the live locals");
            return self.unbindLocals(operand);
        }
        if (name == locals.guard) return self.guardFlattened(operand);
        if (name == locals.recheck) return self.recheckFlattened();
        if (name == locals.@"test") return self.beginFlattenedTest(operand);
        if (name == locals.choose) return self.chooseFlattened(operand);
        return self.fail(.domain, "a locals operand on a word that is not a locals operation");
    }

    /// Returns the number of evaluations that the fiber has, running and
    /// suspended. A flattened list's record uses this height to record entry
    /// and to decide retirement.
    pub fn height(self: *const Fiber) usize {
        return self.frames.items.len + @intFromBool(self.current != null);
    }

    /// Runs the guard at the start of a flattened phrase. The guard holds when
    /// the phrase may run as flattened, which requires three conditions:
    ///
    /// 1. The list was flattened in the current publication.
    /// 2. The values that the expansion takes from the stack are above the
    ///    floor. For an `if`, they must also be values that no enclosing soft
    ///    floor would have to admit, because a test does not consume them.
    /// 3. The phrase is not a tail application that must receive the
    ///    evaluation's tail authority.
    ///
    /// Otherwise the phrase runs as it was written: its operands are pushed,
    /// its expansion is skipped, and its word is dispatched from here.
    fn guardFlattened(self: *Fiber, row: u32) MachineError!void {
        const current = &self.current.?;
        const record = self.flattened.record(current.code) orelse
            return self.fail(.domain, "a flattened phrase's guard outside a flattened list");
        if (row >= record.guards.len) return self.fail(.domain, "a flattened phrase's guard has no entry");
        const guard = record.guards[row];
        const owed = guard.tail and (current.effect_tail != .none or current.application_tail != .none);
        const present = if (guard.held) self.available() >= guard.needed else floor_api.reachable(self, guard.needed);
        if (!owed and record.publication == self.currentPublication() and present) return;
        const after = switch (current.position) {
            .source => |index| index,
            .invocation, .replay, .redispatch => return self.fail(.domain, "a flattened list was resumed at a guard"),
        };
        // An operand is a literal, or a read of a local that holds a literal.
        for (record.operands[guard.operands_start..][0..guard.operands_len]) |operand| {
            const read = if (operand == .symbol) env.localOperand(operand.symbol.link) else null;
            if (read) |index| try self.localOperation(operand.symbol.name, index) else try self.pushBorrowed(operand);
        }
        self.current.?.position = .{ .source = after + guard.skip };
        return self.executeWord(guard.word);
    }

    /// Returns the `nth` word that an evaluation is traced under, innermost
    /// first, or null past the last. An evaluation of a list as written has
    /// one such word, its activation. An evaluation of a flattened list stands
    /// for the evaluations of every list written in it: first each word
    /// inlined around the current form, and then its own word. A word is in
    /// the trace when an evaluation of one of its lists would still exist. At
    /// a failing form the innermost one always exists. Otherwise only one with
    /// forms left would exist, because the others would have passed their
    /// activation on.
    fn tracedUnder(self: *const Fiber, evaluation: *const Eval, form: u32, suspended: bool, nth: usize) ?TraceEntry {
        const record = (if (evaluation.flattened) self.flattened.recordOf(evaluation.code) else null) orelse
            return if (nth == 0) Unwinding.traceEntry(evaluation.activation) else null;
        if (form >= record.origins.len) return if (nth == 0) Unwinding.traceEntry(evaluation.activation) else null;
        const origin = record.origins[form];
        var visible = !suspended or origin.continues;
        var word = origin.word;
        var seen: usize = 0;
        while (word != flatten.no_word) {
            const inlined = record.chain[word];
            if (visible) {
                if (seen == nth) return .{
                    .word = inlined.word,
                    .site = .{ .code = inlined.code, .index = inlined.index },
                    .attribution = inlined.attribution,
                };
                seen += 1;
            }
            visible = inlined.call_continues;
            word = inlined.outer;
        }
        return if (visible and seen == nth) Unwinding.traceEntry(evaluation.activation) else null;
    }

    /// Runs the check after each quotation of a flattened cleave or spread,
    /// whose expansion depends on the quotations' summaries. A publication
    /// since the list was flattened may have changed what the quotation that
    /// just ran did, so the phrase fails as a cleave running by its summaries
    /// fails.
    fn recheckFlattened(self: *Fiber) MachineError!void {
        const record = self.flattened.record(self.current.?.code) orelse
            return self.fail(.domain, "a flattened phrase's check outside a flattened list");
        if (record.publication == self.currentPublication()) return;
        const origin = record.origins[self.active_index];
        const word = list.atUnchecked(.{ .list = origin.code }, origin.index);
        if (word == .symbol) self.active_word = .plain(word.symbol.name);
        return stack_summary.failDefinitionsChanged(self);
    }

    /// Begins the test of a flattened `if`. The test runs on copies of its
    /// `consumed` inputs, and a local holds the stack depth beneath the copies
    /// until `chooseFlattened` reads it.
    fn beginFlattenedTest(self: *Fiber, consumed: usize) MachineError!void {
        const depth = self.stack.items.len;
        try self.locals.ensureUnusedCapacity(self.allocator, 1);
        try floor_api.copyInputs(self, depth, consumed);
        self.locals.appendAssumeCapacity(.{ .int = @intCast(depth) });
    }

    /// Ends the test of a flattened `if` and calls the branch that the test
    /// chose. `row` is the phrase's guard, whose operands are the test and the
    /// two branches. The stack depth differs from the test's summary only if
    /// a word that the test calls was redefined with another effect, and the
    /// phrase then fails as an `if` running by its test's summary fails.
    fn chooseFlattened(self: *Fiber, row: u32) MachineError!void {
        const record = self.flattened.record(self.current.?.code) orelse
            return self.fail(.domain, "a flattened phrase's choice outside a flattened list");
        if (row >= record.guards.len) return self.fail(.domain, "a flattened phrase's choice has no entry");
        const guard = record.guards[row];
        self.active_word = .plain(guard.word.name);
        const depth: usize = @intCast(self.locals.items[self.locals.items.len - 1].int);
        self.unbindLocals(1);
        if (self.stack.items.len != depth + 1) return stack_summary.failDefinitionsChanged(self);
        var result = try self.popValue();
        defer result.deinit();
        const selected = switch (result.borrow()) {
            .int => |integer| if (integer == 0 or integer == 1) integer == 1 else return self.typeError("a 0/1 bool"),
            else => return self.typeError("a 0/1 bool"),
        };
        // A branch is a literal, or a read of a local that holds a literal.
        const operand = record.operands[guard.operands_start + @as(u32, if (selected) 1 else 2)];
        const read = if (operand == .symbol) env.localOperand(operand.symbol.link) else null;
        const branch = if (read) |index| self.locals.items[self.locals.items.len - 1 - index] else operand;
        heap.retainValue(branch);
        return self.callOwned(branch.list);
    }

    /// Returns where a form that the machine is running was written. A
    /// flattened list's forms came from the list that it was made from and the
    /// quotations in that list.
    fn written(self: *const Fiber, code: *Header, index: u32) ErrorSite {
        const record = self.flattened.recordOf(code) orelse return .{ .code = code, .index = index };
        if (index >= record.origins.len) return .{ .code = code, .index = index };
        const origin = record.origins[index];
        return .{ .code = origin.code, .index = origin.index };
    }

    /// Runs a word occurrence. The occurrence runs the definition that its
    /// cell holds, or, when the cell is empty, the result of a lookup against
    /// the current view, done in bounded steps, that may load a module.
    /// `dispatch` pushes a quoted occurrence instead of calling this function,
    /// and `execute` removes the quote flag before it calls this function.
    pub fn executeWord(self: *Fiber, word: value.Symbol) MachineError!void {
        std.debug.assert(!env.isQuoted(word.link));
        if (env.localOperand(word.link)) |operand| return self.localOperation(word.name, operand);
        self.active_word = .plain(word.name);
        if (env.isCell(word.link)) if (self.cells.of(word.link).definition.load(.seq_cst)) |definition|
            return invokeDefinition(self, definition, word);
        return self.executeUnfilled(word);
    }

    /// Runs a word whose cell is empty, or that has no link. The word runs the
    /// definition in its cell if the cell has been filled by now, and otherwise
    /// the result of a lookup.
    noinline fn executeUnfilled(self: *Fiber, word: value.Symbol) MachineError!void {
        const linked: value.Symbol = .{ .name = word.name, .link = @backingInt(try self.cellOf(word)) };
        if (self.cells.of(linked.link).definition.load(.seq_cst)) |definition|
            return invokeDefinition(self, definition, linked);
        const site: ?ErrorSite = if (self.current) |current| .{ .code = current.code, .index = self.active_index } else null;
        try self.startDriver(LookupDispatchDriver{ .word = linked, .site = site, .lookup = .init(try .init(self, linked)) });
    }

    /// Returns the failure for a word whose aliases never reach a
    /// definition.
    pub fn failAliasCycle(self: *Fiber, word: value.Symbol) MachineError {
        self.active_word = .plain(word.name);
        return self.failFmt(.domain, "the aliases from `{s}` never reach a definition", .{intern.get(word.name)});
    }

    pub fn raiseOwned(self: *Fiber, raised: Value) MachineError {
        self.installPendingFailure(EclErr.init(.user, "raised error"));
        if (self.active_word != no_word) self.pendingFailure().word = self.active_word;
        self.pendingFailure().raised = raised;
        return error.Ecl;
    }
    /// Opens one `@attempt` boundary and takes ownership of the body. On
    /// success the boundary owns the body, and on every failure this function
    /// releases it.
    pub fn attemptOwned(self: *Fiber, body: *Header) error{OutOfMemory}!void {
        const invoker = self.current.?;
        const word = self.active_word;
        const dropped = self.suspendCurrent() catch {
            self.releases.releaseHeader(body);
            return error.OutOfMemory;
        };
        dropped.release(self.releases);
        if (self.frames.items.len >= max_frame_count) {
            self.releases.releaseHeader(body);
            return error.OutOfMemory;
        }
        // The body runs in its invoker's root with its invoker's right to
        // define. A failure restores the stack but not the environment, so a
        // definition that the body made survives the failure, as I/O does.
        const site = invoker.site;
        try self.openBoundary(
            .attempt,
            @intCast(self.stack.items.len),
            word,
            body,
        );
        self.current = .{
            .code = body,
            .program = .owned,
            .position = .{ .source = 0 },
            .site = site,
            .activation = .none,
        };
    }
    /// Opens one `@load` boundary around a source that has been read, and
    /// takes ownership of the body. On success the boundary owns the body, and
    /// on every failure this function releases it. The body keeps its
    /// invoker's authority to define, so a file loaded at top level defines
    /// into the session.
    fn openLoad(
        self: *Fiber,
        body: *Header,
        word: intern.TraceWord,
    ) error{OutOfMemory}!void {
        const invoker = self.current.?;
        const dropped = self.suspendCurrent() catch {
            self.releases.releaseHeader(body);
            return error.OutOfMemory;
        };
        dropped.release(self.releases);
        if (self.frames.items.len >= max_frame_count) {
            self.releases.releaseHeader(body);
            return error.OutOfMemory;
        }
        const site = invoker.site;
        // The body keeps the invoker's registrant, because a nested load made
        // while a found file registers is still part of that file's
        // registration.
        try self.openBoundary(.{ .load = self.registrant }, @intCast(self.stack.items.len), word, body);
        self.current = .{
            .code = body,
            .program = .owned,
            .position = .{ .source = 0 },
            .site = site,
            .activation = .none,
        };
    }
    /// Opens one stack boundary: the frame that records where to return to,
    /// and the base that its operands start from. The boundary modes differ in
    /// what they record and what runs inside them, never in how the boundary
    /// is opened. The caller performs the frame-count check, because what it
    /// must release on refusal differs. After that point, this function
    /// releases the body on failure.
    fn openBoundary(
        self: *Fiber,
        mode: BoundaryMode,
        stack_base: u32,
        word: intern.TraceWord,
        quotation: *Header,
    ) error{OutOfMemory}!void {
        const index: FrameIndex = @fromBackingInt(@intCast(@as(u32, @intCast(self.frames.items.len))));
        var continuation = OwnedFrame.init(.{ .boundary = .{
            .mode = mode,
            .stack_base = stack_base,
            .locals_base = @intCast(self.locals.items.len),
            .beneath = self.floor.beneath(),
            .previous_boundary = self.boundary_index,
            .word = word,
        } });
        defer continuation.deinit(self.releases, self.allocator);
        self.appendFrame(&continuation) catch {
            self.releases.releaseHeader(quotation);
            return error.OutOfMemory;
        };
        self.boundary_index = index;
        self.floor.set(stack_base, null);
    }
    inline fn noteFrameDepth(self: *Fiber) void {
        if (comptime root_execution_metrics_enabled) {
            const metrics = &self.root_execution_metrics;
            metrics.max_frames = @max(metrics.max_frames, self.frames.items.len);
        }
    }
    fn appendFrame(self: *Fiber, owned: *OwnedFrame) error{OutOfMemory}!void {
        try self.frames.append(self.allocator, owned.frame.?);
        _ = owned.take();
        self.noteFrameDepth();
    }
    fn enterRegistration(self: *Fiber, body: *Header, after: load.AfterLoad) error{OutOfMemory}!void {
        var saved = after;
        saved.outer = self.registrant;
        var continuation = OwnedFrame.init(.{ .qualified_after_load = saved });
        defer continuation.deinit(self.releases, self.allocator);
        const site = self.current.?.site;
        const dropped = (if (after.request.preservesCaller())
            self.suspendCurrentForQualifiedLoad()
        else
            self.suspendCurrent()) catch {
            self.releases.releaseHeader(body);
            return error.OutOfMemory;
        };
        dropped.release(self.releases);
        self.appendFrame(&continuation) catch {
            self.releases.releaseHeader(body);
            return error.OutOfMemory;
        };
        self.registrant = after.registrant;
        self.current = .{
            .code = body,
            .program = .owned,
            .position = .{ .source = 0 },
            .site = site,
            .activation = .none,
        };
    }
    fn dispatchAfterLoad(self: *Fiber, word: value.Symbol, site: ?ErrorSite) error{OutOfMemory}!void {
        self.active_word = .plain(word.name);
        try self.startDriver(LookupDispatchDriver{ .word = word, .site = site, .lookup = .init(try .init(self, word)) });
        if (site) |at| self.setWorkDriverSite(at.code, at.index);
    }
    fn replayOperand(self: *Fiber, requested: value.Symbol) error{OutOfMemory}!void {
        try self.pushBorrowed(.{ .symbol = requested });
        self.current.?.rewind(self.active_index);
    }
    /// Closes the construction boundary on top after its body has run, and
    /// returns the image that it held. When the body left values on its stack,
    /// this function closes the boundary and fails instead.
    fn closeModuleBoundary(self: *Fiber) MachineError!modules.OwnedImage {
        const boundary = self.popFrame(.boundary);
        self.boundary_index = boundary.previous_boundary;
        self.floor.restore(boundary.beneath);
        self.active_word = boundary.word;
        const observed = self.stack.items.len - boundary.stack_base;
        if (observed != 0) {
            boundary.deinit();
            return self.failFmt(
                .domain,
                "@defm body left {d} value{s} on its stack; a module body defines words and keeps no state",
                .{ observed, if (observed == 1) "" else "s" },
            );
        }
        releaseCurrent(self);
        return boundary.mode.module.image;
    }
    /// Pushes the completion frame before calling implementation code that is
    /// not ECL source. The saved caller keeps the source alive for the check's
    /// diagnostic site. The invocation activation supplies the execution
    /// context, but it cannot dispatch the caller's next form. Therefore
    /// drivers, parks, and nested quotations finish before the ordinary frame
    /// resumer checks the outputs. An allocation failure leaves the caller
    /// unchanged.
    fn beginInvocation(self: *Fiber, effect: env.Effect, word: intern.TraceWord) MachineError!void {
        if (self.current.?.position == .redispatch) {
            const index = self.current.?.position.redispatch;
            self.current.?.position = .{ .invocation = index };
            return;
        }
        var check = try prepareEffectCheck(self, effect, word);
        try self.frames.ensureUnusedCapacity(self.allocator, 2);
        var caller = self.current.?;
        check.provenance = .{ .invocation = .{
            .code = caller.code,
            .index = self.active_index,
        } };
        var invocation = caller.untracedCopy();
        invocation.position = .{ .invocation = caller.nextIndex() };
        if (!self.isSourceTailPosition(&caller)) {
            invocation.effect_tail = .none;
            invocation.application_tail = .none;
        }
        // The selection follows the invoked tail quotation. Resuming the
        // caller later must not overwrite that selection with its original
        // body.
        caller.application_selection = .none;
        self.frames.appendAssumeCapacity(.{ .eval = caller });
        self.frames.appendAssumeCapacity(.{ .effect_check = check });
        self.noteFrameDepth();
        self.current = invocation;
    }
    /// Suspends a non-tail continuation. An exhausted anonymous quotation
    /// passes on the activation of its named trace owner, so that inline
    /// control does not erase the activation that selected it. The caller owns
    /// the returned activation.
    fn suspendCurrent(self: *Fiber) error{OutOfMemory}!Activation {
        const current = &self.current.?;
        if (current.hasInstructions()) {
            const lent = self.lentPastFlattened(current);
            try self.pushCurrent();
            return lent;
        }
        const inherited = self.handedPastFlattened(current) orelse current.activation.handedOn();
        self.retireCompletedCode(current);
        self.current = null;
        return inherited;
    }
    /// Returns the activation that an exhausted evaluation of a flattened list
    /// passes on when its last form ran inside an inlined word, or null when
    /// it passes on its own activation as any evaluation does. Without
    /// flattening, the word's body would have been the evaluation that is
    /// exhausted here, and the activation passed on would be the word's. The
    /// evaluation's own activation would have ended when the word was entered
    /// from a list with nothing left: it would have been released, or, for a
    /// helper leaving its body, given to the word with the helper's call site.
    /// The returned activation owns its call site's code, because the list
    /// that kept that code is being retired.
    fn handedPastFlattened(self: *Fiber, current: *Eval) ?Activation {
        if (!current.flattened) return null;
        const record = self.flattened.record(current.code) orelse return null;
        if (self.active_index >= record.origins.len) return null;
        const word = record.origins[self.active_index].word;
        if (word == flatten.no_word) return null;
        const inlined = record.chain[word];
        const own = current.activation;
        current.activation = .none;
        if (own.attribution == .caller and own.site() != null) {
            var moved = own.handedOn();
            moved.word = inlined.word;
            moved.attribution = inlined.attribution;
            return moved;
        }
        own.release(self.releases);
        heap.incRef(inlined.code);
        return .{
            .word = inlined.word,
            .origin = @intFromPtr(inlined.code),
            .index = inlined.index,
            .hold = .owned,
            .attribution = inlined.attribution,
        };
    }
    /// Returns the activation that a suspended evaluation passes on even
    /// though it has forms left. A flattened list keeps running after a form
    /// that ended every list it was written in, and only forms that the
    /// rewrite inserted follow. Without flattening, the evaluations of those
    /// lists would have been exhausted there and would have passed their
    /// activation on. Therefore this evaluation lets the next evaluation
    /// borrow the activation, and keeps it for the quotations still to come.
    fn lentPastFlattened(self: *Fiber, current: *const Eval) Activation {
        if (!current.flattened) return .none;
        const record = self.flattened.record(current.code) orelse return .none;
        if (self.active_index >= record.origins.len) return .none;
        const origin = record.origins[self.active_index];
        if (origin.continues) return .none;
        // The innermost word whose lists end here: either an inlined word,
        // whose activation exists only in the record, or the evaluation's own
        // word.
        if (origin.word == flatten.no_word) return current.activation.borrowed();
        const inlined = record.chain[origin.word];
        return .{
            .word = inlined.word,
            .origin = @intFromPtr(inlined.code),
            .index = inlined.index,
            .hold = .borrowed,
            .attribution = inlined.attribution,
        };
    }
    /// Performs `suspendCurrent` for a word that is about to run, and records
    /// where the word was called. When the caller stays suspended, the callee
    /// borrows the caller's code. When the caller has no forms left, it moves
    /// its reference to the call site instead of releasing it, so a tail call
    /// costs no extra reference-count operation. The caller of this function
    /// owns both parts of the result.
    fn suspendCaller(self: *Fiber) error{OutOfMemory}!Suspension {
        const current = &self.current.?;
        const code = current.code;
        if (current.hasInstructions()) {
            const lent = self.lentPastFlattened(current);
            try self.pushCurrent();
            return .{ .inherited = lent, .caller = .{ .code = code, .program = .borrowed } };
        }
        // The evaluation is read in place. Retiring an exhausted caller
        // releases nothing here, so copying the evaluation out would be the
        // whole cost of the call.
        const inherited = self.handedPastFlattened(current) orelse current.activation;
        if (current.application_selection != .none) {
            // The selection takes the evaluation's reference. The call site
            // needs its own reference, because a later selection can replace
            // this one.
            heap.incRef(code);
            self.retireCompletedCode(current);
            self.current = null;
            return .{ .inherited = inherited, .caller = .{ .code = code, .program = .owned } };
        }
        const program = current.program;
        self.current = null;
        return .{ .inherited = inherited, .caller = .{ .code = code, .program = program } };
    }
    fn pushCurrent(self: *Fiber) error{OutOfMemory}!void {
        // The frame is built in place, because an appended frame would be a
        // stack temporary copied into the array.
        const current = &self.current.?;
        const frame = try self.frames.addOne(self.allocator);
        frame.* = .{ .eval = current.* };
        self.noteFrameDepth();
        self.current = null;
    }
    /// Suspends the current evaluation for a module load from source, which
    /// nests inside the requesting evaluation. This function preserves even an
    /// exhausted caller, because after publication the qualified request still
    /// needs its resolution root, its home, and its continuation, and only the
    /// word that is eventually dispatched may consume the tail position.
    fn suspendCurrentForQualifiedLoad(self: *Fiber) error{OutOfMemory}!Activation {
        const current = self.current.?;
        try self.frames.append(self.allocator, .{ .eval = current });
        self.noteFrameDepth();
        self.current = null;
        return .none;
    }
};

/// Why a turn returned. `exhausted` means that the turn's work budget or the
/// fiber's fuel ran out while work was still runnable, so the fiber can
/// continue at once.
/// `yielded` means that the fiber stopped for something outside itself (a
/// wait, settlement, unfinished cleanup, or backpressure), so its executor
/// should let other work run.
const RunStatus = enum { completed, exhausted, yielded, parked };

/// The largest number of ports that one `@give` moves. Validation can
/// resume, but preparation and commit run inside `spawn` and cannot yield,
/// so the count has a fixed limit. The limit has three effects. First, it
/// keeps the phases that must be atomic inside one scheduler step. Second,
/// it lets the transfer cursor hold its ports in fixed storage. Third, it
/// lets the commit push the ports onto the child's stack in constant work.
/// Typical calls move one port.
pub const max_given_ports: usize = 16;

/// Starts a fiber on code that resolves one form at a time: top-level
/// source, or a task's body.
pub fn initialize(fiber: *Fiber, code: *Header) void {
    const program: Program = .owned;
    std.debug.assert(fiber.frames.items.len == 0);
    std.debug.assert(fiber.terminal == .evaluating);
    std.debug.assert(fiber.current == null);
    // Nothing is running, so every flattened list on the waiting chain can be
    // destroyed.
    fiber.flattened.sweep(fiber.allocator, fiber.releases, 0);
    heap.incRef(code);
    fiber.current = .{
        .code = code,
        .program = program,
        .position = .{ .source = 0 },
        .site = rootSite(fiber),
        .activation = .none,
    };
}

/// Installs one borrowed Session source as the root fiber's first scheduled
/// work. The source bytes need to stay alive only until
/// `runInitializedRoot` returns, because driver teardown is completed
/// before that blocking call exits.
pub fn initializeSource(
    fiber: *Fiber,
    source_name: []const u8,
    source: []const u8,
) error{OutOfMemory}!void {
    var empty = heap.OwnedValue.init(
        fiber.releases,
        try list.fromValuesGeneric(fiber.allocator, &.{}),
    );
    defer empty.deinit();
    initialize(fiber, empty.borrow().list);
    try load.sessionSource(.of(fiber), source_name, source);
}

pub fn runSlice(fiber: *Fiber) MachineError!RunStatus {
    // Each turn begins with one full work budget. The charge that exhausted
    // the previous budget already checked for cancellation, and a driver's
    // step checks before it charges.
    fiber.kernel_budget = turn_core.beginTurn(kernel_poll_quantum);
    // The turn is a reader of the registry's snapshots, so a definition
    // that this turn reads from one stays valid until the turn ends, whether
    // or not it is replaced.
    const turn = fiber.inherited.registry.enterTurn();
    defer turn.deinit();
    const status = loop(fiber) catch |err| switch (err) {
        error.Ecl => return error.Ecl,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (comptime root_execution_metrics_enabled) {
        if (status != .completed) fiber.root_execution_metrics.scheduler_handoffs += 1;
    }
    return status;
}

/// Makes the next entry into the fiber check for cancellation before it runs
/// a ready fiber's first form.
pub fn armCancellationBeforeDispatch(fiber: *Fiber) void {
    fiber.fuel = 0;
}

pub fn run(fiber: *Fiber, code: *Header) MachineError!void {
    initialize(fiber, code);
    while (true) {
        const status = try runSlice(fiber);
        _ = fiber.releases.advance(kernel_poll_quantum);
        switch (status) {
            .completed => return,
            .exhausted, .yielded => {},
            .parked => unreachable,
        }
    }
}

fn loop(self: *Fiber) MachineError!RunStatus {
    var first_step = true;
    while (true) {
        // Completion and output delivery may also spend the last unit. The
        // loop must never enter another driver, continuation, or Eval with an
        // empty work budget.
        if (!turn_core.mayDispatch(self.kernel_budget)) return .exhausted;
        // Admission reserves progress, not a whole quantum of allocation
        // after memory pressure rises. The fiber completes at least one
        // transition before it yields, so a waiter that was granted admission
        // cannot repeatedly lose its turn. Cancellation must continue through
        // failure and terminal cleanup.
        if (!first_step and !self.cancelled.load(.acquire) and
            self.releases.evaluationBackpressured()) return .yielded;
        first_step = false;
        switch (self.native) {
            // Nothing native is pending, so no cleanup, resumption, park
            // request, or work driver comes before the next evaluation step.
            .idle => {},
            else => {
                if (self.native == .park_resume or self.native == .work_park_resume) {
                    resumePark(self) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Ecl => {
                            try startFailure(self);
                            continue;
                        },
                    };
                }
                if (self.hasParkRequest()) return .parked;
                if (self.workDriver()) |driver_ptr| {
                    const driver = driver_ptr.*;
                    if (comptime root_execution_metrics_enabled)
                        self.root_execution_metrics.driver_resumes += 1;
                    const progress = driver.advance(self) catch |err| {
                        // This is `setFailureSite`'s rule, written inline,
                        // because calling the function here made the run loop's
                        // stack frame larger.
                        if (err == error.Ecl and self.pendingFailure().site == null) {
                            if (driver.site) |site| self.pendingFailure().site = .{ .token = site };
                        }
                        clearWorkDriver(self);
                        switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Ecl => {
                                try startFailure(self);
                                continue;
                            },
                        }
                    };
                    switch (progress) {
                        inline .stepped, .yielded => |_, tag| {
                            const outcome: turn_core.Outcome = switch (tag) {
                                .stepped => .stepped,
                                .yielded => .{ .yielded = progress.yielded },
                                else => comptime unreachable,
                            };
                            const decision = turn_core.afterDriver(
                                outcome,
                                &self.kernel_budget,
                                self.hasParkRequest(),
                            ) catch @panic("driver outcome contradicts its park request");
                            if (decision.poll_cancellation) self.pollKernel() catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                error.Ecl => {
                                    try startFailure(self);
                                    continue;
                                },
                            };
                            switch (decision.action) {
                                .resume_driver => continue,
                                .end_turn => return .exhausted,
                                .surrender => return .yielded,
                                .park => return .parked,
                            }
                        },
                        .completed => {
                            clearWorkDriver(self);
                            continue;
                        },
                        .output => |item| {
                            clearWorkDriver(self);
                            try self.pushOwned(item);
                            continue;
                        },
                        .reserved_output => |reserved| {
                            clearWorkDriver(self);
                            var destination = reserved.reservation;
                            destination.pushOwned(reserved.value);
                            continue;
                        },
                        // The driver destroyed and detached itself before calling a
                        // continuation, which may have installed its successor.
                        .detached => continue,
                        .failed => {
                            clearWorkDriver(self);
                            return error.Ecl;
                        },
                    }
                }
            },
        }
        if (self.hasRequestedExit()) {
            return .completed;
        }
        if (self.current == null) {
            const resumed = resumeFrames(self) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Ecl => {
                    try startFailure(self);
                    continue;
                },
            };
            if (!resumed) return .completed;
        }
        // Fuel exhaustion is checked before another continuation, an owned
        // driver, or an exhausted Eval runs. A body that dispatched nothing
        // spent its fuel in its continuation.
        if (self.fuel == 0) {
            self.polls += 1;
            self.fuel = fuel_quantum;
            if (self.cancelled.load(.acquire)) {
                self.active_word = no_word;
                self.installPendingFailure(EclErr.init(.cancelled, "unit cancelled"));
                try startFailure(self);
                continue;
            }
            return .exhausted;
        }
        // A frame continuation may replace its native-stack tail with an
        // owned driver. That driver must run before the loop dispatches the
        // parent Eval, which `resumeFrames` may also have restored.
        if (self.hasWorkDriver()) continue;
        const current = &self.current.?;
        const index = current.takeInstruction() orelse {
            self.retireCompletedEval(current);
            self.current = null;
            continue;
        };
        poll(self) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Ecl => {
                try startFailure(self);
                continue;
            },
        };
        self.active_index = index;
        if (comptime root_execution_metrics_enabled)
            self.root_execution_metrics.logical_transitions += 1;
        // A word whose cell is filled runs the definition in the cell. A
        // quoted or lowered occurrence is dispatched as a form, as is every
        // other value, and a word with an empty cell or no cell is resolved
        // when it is dispatched. The turn keeps the definition read here
        // alive until the code that runs it holds its own reference.
        const dispatched = resolved: {
            const form = formAt(current.code, index);
            if (form == .symbol and env.isCell(form.symbol.link)) {
                const cell = self.cells.of(form.symbol.link);
                if (cell.primitive.load(.seq_cst)) |primitive|
                    break :resolved invokeBuiltin(self, .plain(form.symbol.name), primitive);
                if (cell.definition.load(.seq_cst)) |definition|
                    break :resolved invokeDefinition(self, definition, form.symbol);
            }
            break :resolved dispatch(self, form);
        };
        dispatched catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Ecl => {
                if (self.current) |failed| self.setFailureSite(failed.code, self.active_index);
                try startFailure(self);
                continue;
            },
        };
    }
}

fn clearWorkDriver(fiber: *Fiber) void {
    const driver = fiber.takeWorkDriver() orelse return;
    const inline_storage = fiber.ownsInlineDriver(driver.context);
    driver.deinit(fiber.releases, fiber.allocator);
    // A driver that finishes by returning a result is torn down here rather
    // than retiring itself, so this is the other place where the inline
    // driver storage is freed. Without this, an inline driver that completed this way would
    // hold the storage for the rest of the fiber's life, and every later driver
    // would allocate.
    if (inline_storage) fiber.releaseInlineDriver();
}

fn resumePark(self: *Fiber) MachineError!void {
    const delivery = self.takeParkResume().?;
    switch (delivery) {
        .task_wait => |wait| return resumeTaskWait(self, wait),
        .sleep => |sleep| {
            // A successful timer wait resumes the driver that requested it, as a
            // successful wait for external readiness does.
            if (sleep == .elapsed) return;
            // A work driver's park owns backend state across the wait. Its
            // cleanup must go through the ordinary driver destructor before the
            // failure is raised, because the failure unwinder requires that no
            // native continuation still owns the operands or the external
            // registration that the unwinder is abandoning.
            clearWorkDriver(self);
            return switch (sleep) {
                .elapsed => unreachable,
                .cancelled => self.fail(.cancelled, "unit cancelled while sleeping"),
                .io => self.fail(.io, "could not start the scheduler timer service"),
                .overflow => self.fail(.overflow, "sleep deadline lies beyond the clock's range"),
                .out_of_memory => error.OutOfMemory,
            };
        },
        .external => |ready| switch (ready) {
            .wake => {},
            .timeout => {
                clearWorkDriver(self);
                return self.fail(.timeout, "host operation deadline expired");
            },
            .cancelled => {
                clearWorkDriver(self);
                return self.fail(.cancelled, "unit cancelled while awaiting host readiness");
            },
            .io => {
                clearWorkDriver(self);
                return self.fail(.io, "could not start a scheduler wait service");
            },
            .out_of_memory => {
                clearWorkDriver(self);
                return error.OutOfMemory;
            },
        },
        .mailbox => |ready| switch (ready) {
            .ready => {},
            .cancelled => {
                clearWorkDriver(self);
                return self.fail(.cancelled, "unit cancelled while awaiting a message");
            },
            .io => {
                clearWorkDriver(self);
                return self.fail(.io, "could not start a scheduler wait service");
            },
            .out_of_memory => {
                clearWorkDriver(self);
                return error.OutOfMemory;
            },
        },
        .scope_closed => |status| self.requestExit(status),
    }
}

fn resumeTaskWait(self: *Fiber, wait: TaskWaitResume) MachineError!void {
    switch (wait) {
        .outcome => |outcome| try self.pushOwned(outcome),
        .indexed => |indexed| {
            var window = self.reserveStack(2) catch {
                self.releases.releaseValue(indexed.outcome);
                return error.OutOfMemory;
            };
            window.pushOwned(.{ .int = indexed.index });
            window.pushOwned(indexed.outcome);
        },
        .timeout => {
            clearWorkDriver(self);
            var timeout = EclErr.init(.timeout, "task wait timed out");
            defer timeout.retire(self.releases);
            const failure = try errorValue(
                self.allocator,
                self.releases,
                &timeout,
                .{},
                null,
            );
            try self.pushOwned(try outcomeDict(
                self.allocator,
                self.releases,
                "err",
                failure,
            ));
        },
        .cancelled => {
            clearWorkDriver(self);
            return self.fail(.cancelled, "unit cancelled while awaiting a task");
        },
        .io => {
            clearWorkDriver(self);
            return self.fail(.io, "could not start a scheduler wait service");
        },
        .overflow => {
            clearWorkDriver(self);
            return self.fail(.overflow, "task.await-for deadline lies beyond the clock's range");
        },
        .out_of_memory => {
            clearWorkDriver(self);
            return error.OutOfMemory;
        },
    }
}

/// Returns the form at `index`. Code is nearly always a generic spine of
/// forms, but a list with any other representation also runs.
fn formAt(code: *Header, index: u32) Value {
    return if (code.kind() == .generic_spine)
        heap.valuesConst(code)[index]
    else
        list.atUnchecked(.{ .list = code }, index);
}

fn poll(self: *Fiber) MachineError!void {
    self.fuel -= 1;
}
inline fn dispatch(self: *Fiber, form: Value) MachineError!void {
    const word = switch (form) {
        .symbol => |reference| reference,
        .int, .float, .char, .list, .dict, .task, .port, .address => return self.pushBorrowed(form),
    };
    // A quoted occurrence pushes its symbol, linked as written and without
    // the quote flag. This is the value that `(x) first` pushes.
    if (env.isQuoted(word.link))
        return self.pushBorrowed(.{ .symbol = .{ .name = word.name, .link = env.unquoted(word.link) } });
    try self.executeWord(word);
}

/// Runs a builtin under `trace_word`, and translates its failure payload in
/// the same way as every other resolved execution.
fn invokeBuiltin(self: *Fiber, trace_word: intern.TraceWord, primitive: env.PrimitiveImpl) MachineError!void {
    self.active_word = trace_word;
    primitive(self) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Ecl => {
            const failure_value = self.takePrimitiveFailure() orelse
                EclErr.init(.domain, "builtin primitive returned error.Ecl without a failure payload");
            return self.installPrimitiveFailure(failure_value);
        },
    };
    if (self.takePrimitiveFailure()) |failure_value| {
        return self.installPrimitiveFailure(failure_value);
    }
}
/// The work driver that resolves one word that has a cell against the
/// current view, in bounded steps, and invokes the definition that it
/// finds.
const LookupDispatchDriver = struct {
    word: value.Symbol,
    site: ?ErrorSite,
    lookup: heap.Owned(ExplicitLookup),

    /// The driver is started once per explicitly looked-up word, so it uses
    /// the inline driver storage.
    pub const inline_driver = true;
    pub const ownership: heap.DriverOwnership = .fields;

    /// The driver resolves and invokes one word without a cancellation
    /// check of its own.
    pub const cancellation: DriverCancellation = .own;

    fn advance(fiber: *Fiber, self: *LookupDispatchDriver) MachineError!WorkProgress {
        const work = fiber.workBudget();
        while (work.spend()) switch (self.lookup.borrowMut().advance(fiber)) {
            .pending => {},
            .complete => |outcome| {
                const word = self.word;
                switch (outcome) {
                    .resolved => |definition| {
                        // The turn keeps the definition alive after the view
                        // is released, and the invocation retains what it keeps.
                        const site = self.site;
                        fiber.retireDriver(self);
                        // A module load ran other code in between, so the
                        // form being dispatched is the form at which this
                        // lookup began. The entered word records that form
                        // as its call site.
                        if (site) |at| if (fiber.current) |current| if (current.code == at.code) {
                            fiber.active_index = at.index;
                        };
                        try invokeDefinition(fiber, definition, word);
                        return .detached;
                    },
                    .missed => |miss| {
                        const site = self.site;
                        fiber.retireDriver(self);
                        fiber.active_word = .plain(word.name);
                        switch (miss) {
                            // A load may make the word resolvable, so the word
                            // is dispatched again once the module is registered.
                            .unregistered_module => |module| try fiber.autoLoadModule(module.name, .{
                                .qualified = word.name,
                                .continuation = .{ .dispatch = .{ .word = word, .site = site } },
                            }),
                            .unresolved => |chain| return fiber.undefinedWordIn(word.name, chain),
                            .alias_cycle => return fiber.failAliasCycle(word),
                        }
                        return .detached;
                    },
                }
            },
        };
        return .stepped;
    }
};

/// A cursor for one explicit lookup of a word. The result is the definition
/// that the word's cell holds, or, when the cell is empty, the definition
/// that a resolution against the current view finds, which the registry is
/// then asked to store in the cell. Dispatch of a word with an empty cell,
/// `execute`, and reflection look words up this way. The result is borrowed
/// for the turn that produced it.
/// The lookup that the reflection words `doc`, `effect`, and `see` use. It
/// always resolves the word through the directories rather than reading the
/// definition cached in the word's cell, so that every reflection word reads
/// the same source: the directory entry that the word reaches, and the
/// definition behind it. A completed lookup stores the definition in the
/// cell, as dispatch does, so that a later call of the word finds it there.
pub const ExplicitLookup = struct {
    cell: env.CellId,
    resolution: ?struct {
        context: binder.Context,
        resolver: binder.Resolver,
    } = null,

    pub fn init(fiber: *Fiber, word: value.Symbol) error{OutOfMemory}!ExplicitLookup {
        return .{ .cell = try fiber.cellOf(word) };
    }

    /// Returns the alias that the word's own spelling found, or null when the
    /// word reached a definition directly. The lookup must have completed.
    pub fn entryAlias(self: *const ExplicitLookup) ?env.Alias {
        return self.resolution.?.resolver.entry_alias;
    }

    pub fn deinit(self: *ExplicitLookup) void {
        if (self.resolution) |*resolution| {
            resolution.resolver.deinit();
            resolution.context.deinit();
        }
        self.* = undefined;
    }

    pub fn advance(self: *ExplicitLookup, fiber: *Fiber) binder.Resolver.Progress {
        const resolution = if (self.resolution) |*resolving| resolving else {
            const context = fiber.resolutionContext();
            self.resolution = .{ .context = context, .resolver = .init(&context, self.cell) };
            return .pending;
        };
        const progress = resolution.resolver.advance(&resolution.context);
        switch (progress) {
            .complete => |outcome| switch (outcome) {
                .resolved => |definition| fiber.inherited.registry.fillCell(&resolution.context.view, self.cell, definition),
                .missed => {},
            },
            .pending => {},
        }
        return progress;
    }
};

/// A definition that an explicit lookup selected, held while reflection
/// reads it.
pub const Reflected = struct {
    definition: *env.Definition,
    trace_word: intern.TraceWord,
    releases: *heap.ReleaseDomain,

    /// Retains a definition across turns. Until this call, only the turn
    /// that resolved the definition kept it alive.
    pub fn hold(fiber: *Fiber, definition: *env.Definition, name: u32) Reflected {
        definition.retain();
        return .{
            .definition = definition,
            .trace_word = definitionTraceWord(definition, name),
            .releases = fiber.releases,
        };
    }

    pub fn deinit(self: *Reflected) void {
        self.definition.release(self.releases);
        self.* = undefined;
    }
};

/// What a stack summary reads of one word.
pub const SummaryTarget = union(enum) {
    /// A word that a summary cannot read: unresolved, native, or behind a
    /// checked module boundary.
    none,
    builtin: struct { primitive: env.PrimitiveImpl, effect: ?env.ValidatedEffect },
    source: Source,

    pub const Source = struct {
        definition: *const env.Definition,
        code: *Header,
        /// The word's module, whose root its body runs in, or null for a
        /// word that runs in its caller's root.
        root: ?modules.ModuleRoot,
        /// The trace word that an activation of the word is traced
        /// under, which also identifies the word that a failure inside it
        /// is reported for.
        trace_word: intern.TraceWord,
        attribution: env.Attribution,
    };
};

/// Whether a definition belongs to a standard-library module.
inline fn ofStandardLibrary(definition: *const env.Definition) bool {
    return switch (definition.root) {
        .core, .session => false,
        .module => |module| module.root.registrant == .standard_library,
    };
}

/// Whether a call by `word` of a definition whose module root is `root` enters
/// that module under a check of the definition's declared effect. That is
/// the case when the word was written anywhere other than that module,
/// wherever the word runs. A standard-library word is never checked, because
/// its effect is reflective metadata, and its arity failures are those of
/// the code that it runs.
inline fn crossesChecked(environment: *const env.Env, root: ?modules.ModuleRoot, word: value.Symbol) bool {
    const owner = root orelse return false;
    if (owner.registrant == .standard_library) return false;
    const written: env.RootId = switch (env.wordTarget(word.link)) {
        .cell => |id| environment.place(id).root,
        .unlinked, .local => environment.coreRootId(),
    };
    return written != owner.id;
}

/// Returns the trace word that identifies a called definition. A module's
/// definition is identified by the module's name and the definition's own
/// name there, during construction as well as after. Any other definition
/// is identified by the name that the call used.
fn definitionTraceWord(definition: *const env.Definition, name: u32) intern.TraceWord {
    return switch (definition.root) {
        .core, .session => .plain(name),
        .module => |module| .moduleLocal(module.root.name(), module.name),
    };
}

/// Invokes one definition. A module word's declared effect is a contract,
/// which is checked when `crossesChecked` reports that the call enters its
/// module.
fn invokeDefinition(self: *Fiber, definition: *env.Definition, word: value.Symbol) MachineError!void {
    const name = word.name;
    // One read of the root determines both where the word runs and what
    // it is traced as. `definitionTraceWord` applies the same rule for
    // other readers.
    var root: ?modules.ModuleRoot = null;
    var trace_word: intern.TraceWord = .plain(name);
    switch (definition.root) {
        // A builtin that belongs to no module has no effect boundary. This
        // is the common case, and the builtin runs directly.
        .core, .session => switch (definition.code()) {
            .builtin => |primitive| return invokeBuiltin(self, trace_word, primitive),
            else => {},
        },
        .module => |module| {
            root = module.root;
            trace_word = .moduleLocal(module.root.name(), module.name);
        },
    }
    self.active_word = trace_word;
    const checked = crossesChecked(self.environment, root, word);
    const cross_home_effect = if (checked) definition.effect else null;
    switch (definition.code()) {
        .source => |executable| try enterBody(self, executable, .{ .word = trace_word, .attribution = definition.attribution }, root, cross_home_effect),
        .builtin => |primitive| {
            // A declared effect is the called word's contract, so its check
            // reports that word, and a failure inside the builtin reports that
            // word too.
            if (cross_home_effect) |effect| try self.beginInvocation(effect, trace_word);
            try invokeBuiltin(self, trace_word, primitive);
        },
        .native => |callable| {
            if (checked) {
                const effect = cross_home_effect orelse
                    return self.fail(.domain, "module word has no effect declaration");
                try self.beginInvocation(effect, trace_word);
            }
            try native_call.begin(self, callable);
        },
    }
}

pub const LookupChain = enum {
    /// The session's directory, then core.
    session,
    /// A module image's own definitions, then core.
    module,
    /// Core alone, which is what a word written in core resolves against.
    core,
    /// A registered module's exports, reached through a dotted name.
    qualified,

    fn spelling(self: LookupChain) []const u8 {
        return switch (self) {
            .session => "session",
            .module => "module",
            .core => "core",
            .qualified => "qualified",
        };
    }
};

pub const PlanEntry = resolution_plan.PlanEntry;
pub const ResolutionPlan = resolution_plan.ResolutionPlan;
pub const HeldModuleLookup = module_lookup.HeldModuleLookup;

/// Suspends the caller and makes `executable` the running evaluation, under
/// a check of `effect` when one is given. The callee's owner is retained
/// before the caller can retire, because in tail position the caller's
/// executable may hold the callee's last reference.
fn enterBody(
    self: *Fiber,
    executable: *const env.Executable,
    word: EnteredWord,
    resolved_root: ?modules.ModuleRoot,
    effect: ?env.Effect,
) MachineError!void {
    // A module word runs in its module's root, and any other word runs at
    // its caller's execution site.
    const site: ExecutionSite = if (resolved_root) |root| root.id else self.current.?.site;
    // This variable is separate from `effect`, rather than an optional of
    // its own, because an optional would be copied whole on every call that
    // has no effect.
    // SAFETY: read only when `effect` is present, which sets it first.
    var effect_check: EffectCheck = undefined;
    if (effect) |declared| effect_check = try prepareEffectCheck(self, declared, word.word);
    // The owner is retained before the turn can end, because a definition
    // read from a word's cell is kept alive only by the turn, and the
    // evaluation outlives the turn.
    executable.owner().retain();
    var entered = false;
    defer if (!entered) executable.owner().release(self.releases);
    // A body under an effect check is found through its own code when the
    // check fails, so it runs as written.
    const flattened = if (effect == null) try flatten.of(self, site, executable.code()) else null;
    if (flattened) |record| record.hold(executable.owner());
    var effect_tail = self.replaceTailEffectCandidate(executable.code());
    const application_tail = self.tailApplicationIndex();
    const call_index = self.active_index;
    const suspension = self.suspendCaller() catch return error.OutOfMemory;
    // The word's own activation replaces any activation that a retired
    // quotation passed on, because a tail call does not keep its caller's
    // frame. When the tail call leaves a helper's body, the word takes the
    // helper's call site in place of its own, because its own call site is
    // inside the body whose failures belong to the helper's caller.
    const activation = if (suspension.inherited.attribution == .caller and suspension.inherited.site() != null) inherited: {
        suspension.caller.release(self.releases);
        var moved = suspension.inherited;
        moved.word = word.word;
        moved.attribution = word.attribution;
        moved.body = true;
        break :inherited moved;
    } else entered: {
        suspension.inherited.release(self.releases);
        break :entered Activation.entered(word.word, word.attribution, suspension.caller, call_index);
    };
    var installed = false;
    defer if (!installed) activation.release(self.releases);
    if (effect != null) {
        const check_index: EffectCheckIndex = @fromBackingInt(@intCast(@as(u32, @intCast(self.frames.items.len))));
        effect_check.activateSource(executable.code(), check_index, self.effect_check_index);
        var continuation = OwnedFrame.init(.{ .effect_check = effect_check });
        defer continuation.deinit(self.releases, self.allocator);
        try self.appendFrame(&continuation);
        self.effect_check_index = check_index;
        effect_tail = .some(check_index);
    }
    installed = true;
    if (flattened) |record| {
        // The record holds the definition for as long as its list can run,
        // so the evaluation holds only the list. `entered` stays false, and
        // the retain above is released.
        heap.incRef(record.code);
        record.enter(self.frames.items.len + 1);
        self.current = .{
            .code = record.code,
            .program = .owned,
            .position = .{ .source = 0 },
            .site = site,
            .activation = activation,
            .effect_tail = effect_tail,
            .application_tail = application_tail,
            .flattened = true,
        };
        return;
    }
    entered = true;
    self.current = .{
        .code = executable.code(),
        .program = .{ .definition = executable },
        .position = .{ .source = 0 },
        .site = site,
        .activation = activation,
        .effect_tail = effect_tail,
        .application_tail = application_tail,
    };
}
fn prepareEffectCheck(
    self: *Fiber,
    declared: env.Effect,
    word: intern.TraceWord,
) MachineError!EffectCheck {
    // Inputs beneath a soft floor count, because the word admits them as
    // originals, like any operand check across the floor.
    if (self.available() < declared.inputs) _ = try floor_api.cover(self, declared.inputs);
    const available: u32 = @intCast(self.available());
    if (available < declared.inputs) {
        self.active_word = word;
        const failure = self.failFmt(
            .contract,
            "{s} declared {d} input{s}, but found {d}",
            .{ self.activeWordName(), declared.inputs, if (declared.inputs == 1) "" else "s", available },
        );
        self.pendingFailure().addData(.seeded, .{ .int = available });
        self.pendingFailure().addData(.observed, .{ .int = available });
        return failure;
    }
    return .{
        .expected_depth = @intCast(self.stack.items.len - declared.inputs + declared.outputs),
        .entry_depth = available,
        .inputs = declared.inputs,
        .outputs = declared.outputs,
        .result_depth = declared.result_depth,
        .word = word,
    };
}
fn resumeFrames(self: *Fiber) MachineError!bool {
    while (self.fuel != 0) switch (self.topFrameTag() orelse return false) {
        .eval => {
            const continuation = self.popFrame(.eval);
            self.current = continuation;
            return true;
        },
        .effect_check => {
            const owned = self.popFrame(.effect_check);
            var check = owned;
            defer check.deinit(self.releases);
            try finishEffectCheck(self, &check);
        },
        .application => {
            const continuation = self.popFrame(.application);
            var application_selection = continuation.selection;
            defer application_selection.deinit(self.releases);
            // The popped frame's activation. It is moved into the next frame
            // when the application continues, and released on every other path.
            const activation = continuation.activation;
            const launch: Launch, const base: StackWindow = switch (continuation.mode) {
                .in_place => |window| .{ .in_place, window },
                .isolated => |isolated| blk: {
                    const window: StackWindow = @fromBackingInt(@intCast(@as(u32, @intCast(self.floor.base))));
                    self.floor.restore(isolated);
                    break :blk .{ .isolated, window };
                },
                .measured => |floor| blk: {
                    // The window is the region above the lowered floor. The
                    // driver's finalize reads it while the floor beneath is active.
                    const window: StackWindow = @fromBackingInt(@intCast(@as(u32, @intCast(floor.floor))));
                    self.floor.restore(floor.beneath);
                    break :blk .{ .{ .measured = floor }, window };
                },
            };
            if (comptime root_execution_metrics_enabled)
                self.root_execution_metrics.application_resumes += 1;
            const driver = continuation.driver;
            const next = driver.resume_fn(
                self,
                driver.context,
                base,
                @ptrCast(&application_selection),
            ) catch |err| {
                // An application that restored its caller fails as that
                // caller, which reports its own words.
                if (self.current == null) if (activation.traced()) |word| self.setFailureTraceParent(word, activation.attribution);
                activation.release(self.releases);
                driver.deinit(self.releases, self.allocator);
                return err;
            };
            if (next) |step| switch (step) {
                .apply => |application| {
                    try self.launchApplication(.relaunch, .{
                        .quotation = application.quotation,
                        .driver = driver,
                        .seeded = application.seeded,
                        .provenance = application.provenance,
                    }, application.launch, activation);
                    return true;
                },
                .suspend_inline => |suspension| {
                    const installed = self.workDriver() orelse {
                        activation.release(self.releases);
                        driver.deinit(self.releases, self.allocator);
                        return self.fail(.domain, "application suspension has no installed work");
                    };
                    // A frame resumed over a soft floor suspends in place. The
                    // floor beneath is active again, and the frame determines how
                    // whatever it applies next is launched.
                    if (launch == .isolated or
                        @intFromPtr(suspension) != @intFromPtr(installed.context))
                    {
                        activation.release(self.releases);
                        driver.deinit(self.releases, self.allocator);
                        clearWorkDriver(self);
                        return self.fail(.domain, "application suspension is stale or foreign");
                    }
                    var suspended = OwnedFrame.init(.{ .application = .{
                        .driver = driver,
                        .mode = .{ .in_place = base },
                        .activation = activation,
                        .selection = application_selection,
                        .provenance_nonce = continuation.provenance_nonce,
                    } });
                    application_selection = .{};
                    defer suspended.deinit(self.releases, self.allocator);
                    try self.appendFrame(&suspended);
                    return true;
                },
                .call => |call| {
                    activation.release(self.releases);
                    driver.deinit(self.releases, self.allocator);
                    self.resumeKeptCaller(call.index);
                    try self.callOwned(call.quotation);
                    return true;
                },
            };
            activation.release(self.releases);
            driver.deinit(self.releases, self.allocator);
            // Native work installed by an application continuation is the
            // continuation's tail. The loop does not resume later continuation
            // frames until that owned work has produced its stack result. A
            // continuation that installed nothing has charged its fuel, and the
            // next frame is resumed only while fuel remains.
            if (self.hasWorkDriver()) return true;
        },
        .qualified_after_load => {
            const continuation = self.popFrame(.qualified_after_load);
            self.registrant = continuation.outer;
            // Source loading temporarily replaces the caller's evaluation.
            // A replay request resumes at its restored primitive operands, and
            // a dispatch request resumes the exact stored word without replay.
            if (continuation.request.preservesCaller()) {
                const caller = self.frames.pop().?;
                self.current = switch (caller) {
                    .eval => |evaluation| evaluation,
                    else => unreachable,
                };
            }
            if (try load.verifyAfterLoad(.of(self), continuation)) return true;
        },
        .boundary => {
            if (self.frames.items[self.frames.items.len - 1].boundary.mode == .module) {
                try module_construction.startSeal(.of(self));
                return true;
            }
            const boundary = self.popFrame(.boundary);
            std.debug.assert(@backingInt(self.boundary_index.?) == self.frames.items.len);
            self.boundary_index = boundary.previous_boundary;
            self.floor.restore(boundary.beneath);
            self.active_word = boundary.word;
            switch (boundary.mode) {
                .attempt => {
                    defer boundary.deinit();
                    try finishAttempt(self, boundary.stack_base);
                    return true;
                },
                .module => unreachable,
                .load => |outer| {
                    self.registrant = outer;
                    try finishLoad(self, boundary.stack_base);
                },
            }
        },
    };
    // Even if this was the last frame, the fiber must check for
    // cancellation and yield before it reports completion.
    return true;
}
fn finishEffectCheck(self: *Fiber, check: *EffectCheck) MachineError!void {
    check.restoreActive(self);
    const observed = self.stack.items.len;
    switch (check.result_depth) {
        .unchecked => return,
        .exact => if (observed == check.expected_depth) return,
        .at_least => if (observed >= check.expected_depth) return,
    }
    self.active_word = check.word;
    const observed_relative = observed - self.floor.base;
    const failure = self.failFmt(
        .contract,
        "{s} declared ({d} -- {s}{d}); seeded {d}, observed {d}",
        .{
            self.activeWordName(),
            check.inputs,
            if (check.result_depth == .at_least) "at least " else "",
            check.outputs,
            check.entry_depth,
            observed_relative,
        },
    );
    self.pendingFailure().addData(.seeded, .{ .int = check.entry_depth });
    self.pendingFailure().addData(.observed, .{ .int = @intCast(observed_relative) });
    if (check.provenance == .invocation)
        self.pendingFailure().site = .{ .token = check.provenance.invocation };
    if (check.takeCandidate()) |candidate|
        self.pendingFailure().site = .{ .contract_quotation = candidate };
    return failure;
}
/// Finishes one `@load` boundary. Like a module body, a loaded file defines
/// words and keeps no stack state, so this function fails when operands
/// remain in the boundary's window.
fn finishLoad(self: *Fiber, base: u32) MachineError!void {
    const observed = self.stack.items.len - base;
    if (observed != 0) return self.failFmt(
        .domain,
        "@load file left {d} value{s} on its stack; a loaded file defines words and keeps no state",
        .{ observed, if (observed == 1) "" else "s" },
    );
}
fn finishAttempt(self: *Fiber, base: u32) MachineError!void {
    // The attempt's stack becomes the outcome's list, so each value enters
    // the list as data (`value.datum`). The operands are released once they
    // are materialized.
    for (self.stack.items[base..]) |*item| item.* = value.datum(item.*);
    try self.startDriver(AttemptResultDriver.init(
        self.allocator,
        base,
        self.stack.items[base..],
    ));
}
const AttemptResultDriver = struct {
    allocator: std.mem.Allocator,
    base: usize,
    materializer: heap.Owned(list.ValueMaterializer),
    results: ?heap.Owned(Value) = null,
    phase: enum { materialize, release, outcome } = .materialize,

    fn init(
        allocator: std.mem.Allocator,
        base: u32,
        values: []const Value,
    ) AttemptResultDriver {
        return .{
            .allocator = allocator,
            .base = base,
            .materializer = .init(.init(allocator, values)),
        };
    }
    fn advance(fiber: *Fiber, self: *AttemptResultDriver) MachineError!WorkProgress {
        const work = fiber.workBudget();
        while (!work.exhausted()) switch (self.phase) {
            .materialize => switch (try self.materializer.borrowMut().advance(work)) {
                .pending => return .stepped,
                .complete => |results| {
                    self.results = .init(results);
                    self.phase = .release;
                    return .stepped;
                },
            },
            .release => {
                if (fiber.stack.items.len == self.base) {
                    self.phase = .outcome;
                    continue;
                }
                fiber.releases.releaseValue(fiber.stack.pop().?);
                _ = work.spend();
            },
            .outcome => {
                const results = self.results.?.take();
                self.results = null;
                const outcome = try outcomeDict(self.allocator, fiber.releases, "ok", results);
                return .{ .output = outcome };
            },
        };
        return .stepped;
    }
    pub const ownership: heap.DriverOwnership = .fields;
};
pub fn outcomeDict(
    allocator: std.mem.Allocator,
    releases: *heap.ReleaseDomain,
    name: []const u8,
    payload: Value,
) error{OutOfMemory}!Value {
    defer releases.releaseValue(payload);
    const key = try intern.intern(name);
    return dict.fromUniquePairs(allocator, releases, &.{.{ .{ .symbol = .{ .name = key } }, payload }});
}
fn startFailure(self: *Fiber) error{OutOfMemory}!void {
    std.debug.assert(self.hasPendingFailure());
    // Failure entry also owns the native tail, so the tail must be detached
    // before the frame unwinder can replace it with the failure driver.
    clearWorkDriver(self);
    return failure_driver.start(.of(self));
}

/// The view of the fiber that module construction uses. It adds access to
/// the construction boundary that holds the image being built. Only the
/// machine creates it, as with `Loading`.
pub const Construction = opaque {
    fn of(target: *Fiber) *Construction {
        return @ptrCast(target);
    }

    pub fn fiber(self: *Construction) *Fiber {
        return @ptrCast(@alignCast(self));
    }

    /// Performs `Fiber.startDriver` for a driver that requests this view.
    pub fn startDriver(self: *Construction, initial: anytype) error{OutOfMemory}!void {
        return self.fiber().startDriverAs(*Construction, initial);
    }

    /// Performs `Fiber.adoptDriver` for a driver that requests this view.
    pub fn adoptDriver(self: *Construction, context: anytype) void {
        self.fiber().adoptDriverAs(*Construction, context);
    }

    /// Opens one construction boundary and takes ownership of the body. On
    /// success the boundary owns the body, and on every failure the body is
    /// released. The image is consumed only once the boundary owns it.
    pub fn openImageBoundary(self: *Construction, candidate: *modules.OwnedImage, word: intern.TraceWord, body: *Header) MachineError!void {
        return self.fiber().openImageBoundary(candidate, word, body);
    }

    /// Closes the construction boundary on top after its body has run, and
    /// returns the image that it held. A module body defines words and keeps
    /// no stack state, so when operands remain in the boundary's window, this
    /// function closes the boundary and fails.
    pub fn closeBoundary(self: *Construction) MachineError!modules.OwnedImage {
        return self.fiber().closeModuleBoundary();
    }
};

/// One activation as a failure's trace records it: the word, where it was
/// called, and where its failures are reported. The site is borrowed from
/// code that the fiber's frames keep alive until the unwind.
pub const TraceEntry = struct {
    word: intern.TraceWord,
    site: ?ErrorSite,
    attribution: env.Attribution,
};
/// The view of the fiber that its failure driver uses. It adds what
/// building and delivering an error value needs from the continuation: the
/// activation trace, the pending failure, and the unwind itself. Only the
/// machine creates it, as with `Loading`.
pub const Unwinding = opaque {
    fn of(target: *Fiber) *Unwinding {
        return @ptrCast(target);
    }

    pub fn fiber(self: *Unwinding) *Fiber {
        return @ptrCast(@alignCast(self));
    }

    /// Performs `Fiber.adoptDriver` for a driver that requests this view.
    pub fn adoptDriver(self: *Unwinding, context: anytype) void {
        self.fiber().adoptDriverAs(*Unwinding, context);
    }

    /// Moves the pending failure out. From this point the fiber is
    /// unwinding.
    pub fn takeFailure(self: *Unwinding) EclErr {
        return self.fiber().takePendingForUnwind();
    }

    /// Returns the `nth` word that the running evaluation is traced under,
    /// innermost first, or null past the last.
    pub fn currentTrace(self: *Unwinding, nth: usize) ?TraceEntry {
        const current = if (self.fiber().current) |*running| running else return null;
        return self.fiber().tracedUnder(current, self.fiber().active_index, false, nth);
    }

    /// Returns the `nth` word that saved frame `index` is traced under, when
    /// the frame is a traced evaluation, or null past the last.
    pub fn frameTrace(self: *Unwinding, index: usize, nth: usize) ?TraceEntry {
        return switch (self.fiber().frames.items[index]) {
            .eval => |*frame| trace: {
                const next = frame.nextIndex();
                break :trace self.fiber().tracedUnder(frame, if (next == 0) 0 else next - 1, true, nth);
            },
            .effect_check, .application, .qualified_after_load, .boundary => null,
        };
    }

    fn traceEntry(activation: Activation) ?TraceEntry {
        return .{
            .word = activation.traced() orelse return null,
            .site = activation.site(),
            .attribution = activation.attribution,
        };
    }

    /// Returns a cursor that locates where a failure is reported: the failing
    /// token, or the call site that a helper's failure is attributed to.
    pub fn locateSite(self: *Unwinding, site: ErrorSite) spans.SpanArchive.LocateCursor {
        const origin = self.fiber().written(site.code, site.index);
        return self.fiber().archive.locateCursor(origin.code, origin.index);
    }

    /// Returns where the failure happened: either the location, when it is
    /// already known, or a cursor that finds it in the archive.
    pub fn locate(self: *Unwinding, failure: *const EclErr) union(enum) {
        locating: spans.SpanArchive.LocateCursor,
        located: ?spans.LocatedSpan,
    } {
        const archive = self.fiber().archive;
        const site = failure.site orelse return .{ .located = null };
        return switch (site) {
            .token => |token| token: {
                const origin = self.fiber().written(token.code, token.index);
                break :token .{ .locating = archive.locateCursor(origin.code, origin.index) };
            },
            .contract_quotation => |candidate| .{ .locating = archive.locateQuotationCursor(candidate.borrow()) },
            .explicit_location => |location| .{ .located = .{
                .source_name = location.source_name,
                .span = location.span,
            } },
        };
    }

    pub fn beginUnwind(self: *Unwinding) Unwind {
        return .{ .phase = .{ .nearest = self.fiber().boundary_index } };
    }

    /// Ends an uncaught unwind. The fiber has failed with `error_value`,
    /// which it now owns.
    pub fn finishFailed(self: *Unwinding, error_value: Value) void {
        self.fiber().finishUnwindFailed(error_value);
    }

    /// Ends a caught unwind, after which the fiber evaluates again.
    pub fn finishCaught(self: *Unwinding) void {
        self.fiber().finishUnwindCaught();
    }
};

/// A cursor that unwinds a fiber to the boundary that catches its failure, or
/// to the fiber's entry. It releases the running evaluation first, then the
/// saved frames, locals, and operands, one per step, and last the floor and
/// the boundary beneath. The cursor owns nothing, because the fiber owned
/// everything that it removes.
pub const Unwind = struct {
    const Target = union(enum) {
        uncaught: struct { stack_base: usize },
        caught: struct {
            boundary_index: FrameIndex,
            stack_base: usize,
            locals_base: usize,
            beneath: floor_api.Beneath,
            previous_boundary: ?FrameIndex,
        },

        fn frameTarget(self: Target) usize {
            return switch (self) {
                .uncaught => 0,
                .caught => |caught| @as(usize, @backingInt(caught.boundary_index)) + 1,
            };
        }
        fn localsTarget(self: Target) usize {
            return switch (self) {
                .uncaught => 0,
                .caught => |caught| caught.locals_base,
            };
        }
        fn stackTarget(self: Target) usize {
            return switch (self) {
                .uncaught => |uncaught| uncaught.stack_base,
                .caught => |caught| caught.stack_base,
            };
        }
        fn beneath(self: Target) floor_api.Beneath {
            return switch (self) {
                .uncaught => .{ .hard = 0 },
                .caught => |caught| caught.beneath,
            };
        }
        fn previousBoundary(self: Target) ?FrameIndex {
            return switch (self) {
                .uncaught => null,
                .caught => |caught| caught.previous_boundary,
            };
        }
    };

    const Progress = enum { pending, uncaught, caught };

    phase: union(enum) {
        /// The boundary that is being examined to decide whether it
        /// catches the failure.
        nearest: ?FrameIndex,
        current: Target,
        frames: Target,
        boundary: Target,
        locals: Target,
        stack: Target,
    },

    /// Advances one step: examines one boundary, or releases one frame,
    /// local, or operand.
    pub fn advance(self: *Unwind, via: *Unwinding) Progress {
        const fiber = via.fiber();
        switch (self.phase) {
            .nearest => |*nearest| {
                const boundary_index = nearest.* orelse {
                    self.phase = .{ .current = .{ .uncaught = .{
                        .stack_base = fiber.entry_base,
                    } } };
                    return .pending;
                };
                const boundary = fiber.frames.items[@backingInt(boundary_index)].boundary;
                if (boundary.mode == .attempt and !fiber.cancelled.load(.acquire)) {
                    self.phase = .{ .current = .{ .caught = .{
                        .boundary_index = boundary_index,
                        .stack_base = boundary.stack_base,
                        .locals_base = boundary.locals_base,
                        .beneath = boundary.beneath,
                        .previous_boundary = boundary.previous_boundary,
                    } } };
                } else nearest.* = boundary.previous_boundary;
            },
            .current => |target| {
                releaseCurrent(fiber);
                self.phase = .{ .frames = target };
            },
            .frames => |target| {
                if (fiber.frames.items.len != target.frameTarget()) {
                    fiber.deinitPoppedFrame(fiber.frames.pop().?);
                } else self.phase = .{ .boundary = target };
            },
            .boundary => |target| {
                if (target == .caught) fiber.deinitPoppedFrame(fiber.frames.pop().?);
                self.phase = .{ .locals = target };
            },
            .locals => |target| {
                const depth = @min(target.localsTarget(), fiber.locals.items.len);
                if (fiber.locals.items.len != depth) {
                    fiber.releases.releaseValue(fiber.locals.pop().?);
                } else self.phase = .{ .stack = target };
            },
            .stack => |target| {
                const depth = @min(target.stackTarget(), fiber.stack.items.len);
                if (fiber.stack.items.len != depth) {
                    fiber.releases.releaseValue(fiber.stack.pop().?);
                    return .pending;
                }
                fiber.floor.restore(target.beneath());
                fiber.boundary_index = target.previousBoundary();
                return switch (target) {
                    .uncaught => .uncaught,
                    .caught => .caught,
                };
            },
        }
        return .pending;
    }
};
fn releaseCurrent(self: *Fiber) void {
    if (self.current) |current| current.release(self.releases);
    self.current = null;
}
