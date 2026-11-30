//! The root module of `ecl-native`, the SDK that extension authors use to
//! write native modules in Zig.

const std = @import("std");
pub const abi = @import("ecl-native-abi");
const capability = @import("capability.zig");
const ports = @import("ports.zig");
pub const declarations = @import("port-declarations");
pub const Port = ports.Port;
pub const Controller = ports.Controller;
pub const Activity = ports.Activity;
pub const Shutdown = ports.Shutdown;
pub const Cooperative = ports.Cooperative;
pub const Finalizer = ports.Finalizer;
pub const PreparedFailure = ports.PreparedFailure;
pub const CooperativeProgress = ports.CooperativeProgress;
pub const ControllerError = ports.ControllerError;
pub const MessageView = ports.MessageView;
pub const CapacityFailure = ports.CapacityFailure;
pub const RejectedOpen = ports.RejectedOpen;
pub const RejectionProgress = ports.RejectionProgress;
pub const RejectionResult = ports.RejectionResult;
pub const ErrorDataBuilder = ports.ErrorDataBuilder;
pub const CooperativeErrorDataBuilder = ports.CooperativeErrorDataBuilder;
pub const MessageBuilder = ports.MessageBuilder;
pub const PortCancellation = ports.Cancellation;

pub const Outcome = capability.Outcome;
pub const ErrorKind = capability.ErrorKind;
pub const Kind = capability.Kind;
pub const Scalar = capability.Scalar;
pub const Candidate = capability.Candidate;
pub const ValueView = capability.ValueView;
pub const CursorStep = capability.CursorStep;
pub const DictCursorStep = capability.DictCursorStep;
pub const ListCursor = capability.ListCursor;
pub const NestedStep = capability.NestedStep;
pub const Path = capability.Path;
pub const DictCursor = capability.DictCursor;
pub const BuildValues = capability.BuildValues;
pub const BuildResult = capability.BuildResult;
pub const BuildAppendResult = capability.BuildAppendResult;
pub const BulkKind = abi.BulkKind;
pub const UnitRead = union(enum) { units: struct { count: u32, bytes: bool }, yield_required, invalid };
pub const Reschedule = capability.Reschedule;
pub const CallbackResult = error{ OutOfMemory, InvalidValue }!Outcome;
pub const InstanceProgress = enum { complete, pending };
pub const InstanceResult = error{ OutOfMemory, Failed }!InstanceProgress;

/// The authority to allocate native storage, which the module instance owns.
/// An extension may keep it in its state until the final slice of retirement.
/// It never exposes an interpreter allocator.
pub const NativeMemory = opaque {
    fn wire(self: *const NativeMemory) *const abi.NativeMemory {
        return @ptrCast(@alignCast(self));
    }
    pub fn allocate(self: *const NativeMemory, length: usize) error{OutOfMemory}![]align(64) u8 {
        const handle = self.wire();
        const pointer = handle.allocate(handle.context, length) orelse return error.OutOfMemory;
        return pointer[0..length];
    }
    /// Returns an allocator over native storage, for use with std and with
    /// native dependencies. Its allocations are counted and freed with this
    /// authority's, it supports alignments up to 64 bytes, and it never grants
    /// access to interpreter values or to ownership of heap values.
    pub fn allocator(self: *const NativeMemory) std.mem.Allocator {
        return .{ .ptr = @constCast(self), .vtable = &.{
            .alloc = allocateStorage,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = releaseStorage,
        } };
    }
    fn allocateStorage(raw: *anyopaque, length: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        if (alignment.toByteUnits() > 64) return null;
        const self: *const NativeMemory = @ptrCast(@alignCast(raw));
        return (self.allocate(length) catch return null).ptr;
    }
    fn releaseStorage(raw: *anyopaque, bytes: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *const NativeMemory = @ptrCast(@alignCast(raw));
        self.release(@alignCast(bytes));
    }
    /// Frees a slice that this authority allocated. Release cannot fail.
    pub fn release(self: *const NativeMemory, bytes: []align(64) u8) void {
        const handle = self.wire();
        handle.release(handle.context, bytes.ptr, bytes.len);
    }
};

/// The context of one lifecycle slice, valid only during that slice. Native
/// storage belongs to the issuing instance, and the instance is retired only
/// after every call and every resource reference to it has ended.
pub const InstanceContext = opaque {
    const Adapter = struct { table: *const abi.InstanceTable, context: *anyopaque, budget: u32 };
    fn adapter(self: *InstanceContext) *Adapter {
        return @ptrCast(@alignCast(self));
    }
    pub fn configuration(self: *InstanceContext) []const u8 {
        const table = self.adapter().table;
        return table.configuration_ptr[0..@intCast(table.configuration_len)];
    }
    /// Sets the byte capacity of one resource endpoint. It may be called only
    /// during instance initialization, and the capacity cannot change later.
    /// The capacity must not exceed the maximum that the host set for the
    /// issuing instance.
    pub fn configureEndpoint(self: *InstanceContext, comptime P: type, comptime name: P.Endpoints.Name, capacity: usize) error{ OutOfMemory, Failed }!void {
        const endpoint = comptime P.Endpoints.get(name);
        comptime if (endpoint.owner != .resource or endpoint.transport != .bytes)
            @compileError("ecl-native: instance capacity configures resource byte endpoints");
        const owned = self.adapter();
        switch (owned.table.configure_endpoint(owned.context, P.definition().identity.?, P.Endpoints.id(name), capacity)) {
            .complete => {},
            .out_of_memory => return error.OutOfMemory,
            else => return error.Failed,
        }
    }
    pub fn consume(self: *InstanceContext) bool {
        const state = self.adapter();
        if (state.budget == 0) return false;
        state.budget -= 1;
        return true;
    }
    pub fn allocate(self: *InstanceContext, length: usize) error{OutOfMemory}![]align(64) u8 {
        return self.memory().allocate(length);
    }
    /// Frees storage that this instance allocated. Release cannot fail.
    pub fn release(self: *InstanceContext, bytes: []align(64) u8) void {
        self.memory().release(bytes);
    }
    pub fn memory(self: *InstanceContext) *const NativeMemory {
        return @ptrCast(self.adapter().table.memory);
    }
};

/// Returns the declaration of a module instance with per-instance state.
/// `Lifecycle` supplies `State`, `init()`, `initialize(*State,
/// *InstanceContext)`, and `retire(*State, *InstanceContext)`. Every slice
/// must stop when `consume()` returns false. Retirement also runs after a
/// failed or cancelled initialization, and it returns true only after all
/// extension-owned storage has been released.
pub fn Instance(comptime Lifecycle: type) type {
    return struct {
        pub const State = Lifecycle.State;
        var identity_storage: u8 = 0;
        pub fn identity() *const anyopaque {
            return &identity_storage;
        }
        fn initState(raw: *anyopaque) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(raw));
            state.* = Lifecycle.init();
        }
        fn initialize(raw: *anyopaque, table: *const abi.InstanceTable, context: *anyopaque, budget: u32) callconv(.c) abi.InstanceProgress {
            var adapter: InstanceContext.Adapter = .{ .table = table, .context = context, .budget = budget };
            const progress = Lifecycle.initialize(@ptrCast(@alignCast(raw)), @as(*InstanceContext, @ptrCast(&adapter))) catch |err| return switch (err) {
                error.OutOfMemory => .out_of_memory,
                error.Failed => .failed,
            };
            return switch (progress) {
                .complete => .complete,
                .pending => .pending,
            };
        }
        fn retire(raw: *anyopaque, table: *const abi.InstanceTable, context: *anyopaque, budget: u32) callconv(.c) bool {
            var adapter: InstanceContext.Adapter = .{ .table = table, .context = context, .budget = budget };
            return Lifecycle.retire(@ptrCast(@alignCast(raw)), @as(*InstanceContext, @ptrCast(&adapter)));
        }
        var definition_storage: abi.InstanceDefinition = .{
            .state_size = @sizeOf(State),
            .state_alignment = @alignOf(State),
            .identity = &identity_storage,
            .init_state = initState,
            .initialize = initialize,
            .retire = retire,
        };
        pub fn definition() *const abi.InstanceDefinition {
            if (@TypeOf(Lifecycle.init) != fn () State or
                @TypeOf(Lifecycle.initialize) != fn (*State, *InstanceContext) InstanceResult or
                @TypeOf(Lifecycle.retire) != fn (*State, *InstanceContext) bool)
                @compileError("ecl-native: invalid instance lifecycle signatures");
            if (@sizeOf(State) == 0 or @sizeOf(State) > abi.max_port_state_bytes or @alignOf(State) > 64)
                @compileError("ecl-native: invalid instance state size or alignment");
            return &definition_storage;
        }
    };
}

pub fn factory(comptime name: []const u8, comptime doc: []const u8, comptime P: type) type {
    return portBinding(name, doc, P, .{ .kind = .factory });
}

fn portOperation(comptime P: type, comptime name: P.Operations.Name) type {
    return overload(P.Operations.publicName(name), P.Operations.get(name).doc, .{.{ P, name }});
}

/// Returns the declaration of one exported operation selector that covers
/// several declared resource kinds. Every member is a pair `.{Port,
/// operation}`, and each resource kind occurs exactly once.
pub fn overload(comptime binding_name: []const u8, comptime document: []const u8, comptime members: anytype) type {
    if (!identifier(binding_name) or document.len == 0) @compileError("ecl-native: operation selector requires a name and documentation");
    if (members.len == 0 or members.len > abi.max_port_definitions) @compileError("ecl-native: operation selector requires 1 to 64 resource kinds");
    for (members, 0..) |member, index| {
        const P = member[0];
        const operation: P.Operations.Name = member[1];
        _ = P.Operations.get(operation);
        for (0..index) |prior| if (members[prior][0] == P) @compileError("ecl-native: operation selector repeats a resource kind");
    }
    return struct {
        pub const registered_port_binding = void;
        pub const name = binding_name;
        pub const uses_build_values = false;
        pub const uses_reschedule = false;
        var outputs = makeSlots(.{"capability"});
        var inputs: [0]abi.EffectSlot = .{};
        fn Choices(comptime Ports: anytype) type {
            return struct {
                var records: [members.len]abi.OperationBinding = records: {
                    // SAFETY: every member fills exactly one record before publication.
                    var result: [members.len]abi.OperationBinding = undefined;
                    for (members, 0..) |member, index| {
                        const P = member[0];
                        const operation: P.Operations.Name = member[1];
                        result[index] = .{
                            .resource = resourceIndex(Ports, P),
                            .operation = @backingInt(operation),
                            .lane = @backingInt(P.Operations.lane(operation)),
                            .endpoints = P.Operations.endpointMask(operation),
                            .mode = P.operationMode(operation),
                        };
                    }
                    break :records result;
                };
            };
        }
        pub fn definition(comptime Ports: anytype) abi.Definition {
            return .{ .callback_index = 0, .name_ptr = name.ptr, .name_len = name.len, .doc_ptr = document.ptr, .doc_len = document.len, .input_count = 0, .inputs_ptr = &inputs, .output_count = 1, .outputs_ptr = &outputs, .binding = .{ .kind = .operation, .operation_count = members.len, .operations_ptr = &Choices(Ports).records } };
        }
        pub fn invoke(comptime _: anytype, _: *const abi.HostTable, _: *anyopaque, output: *abi.InvokeResult) void {
            output.* = .{ .tag = .fail, .adapter_status = 2 };
        }
    };
}
fn resourceIndex(comptime Ports: anytype, comptime P: type) u32 {
    for (Ports, 0..) |Declared, index| if (Declared == P) return @intCast(index);
    @compileError("ecl-native: registered capability requires a declared port");
}

fn portEndpoint(comptime P: type, comptime name: P.Endpoints.Name) type {
    const entry = P.Endpoints.get(name);
    return portBinding(P.Endpoints.publicName(name), entry.doc, P, .{
        .kind = .endpoint,
        .endpoint = P.Endpoints.id(name),
        .transport = switch (entry.transport) {
            .bytes => .bytes,
            .messages => .messages,
        },
        .direction = switch (entry.direction) {
            .input => .input,
            .output => .output,
        },
        .owner = switch (entry.owner) {
            .resource => .resource,
            .exchange => .exchange,
        },
    });
}

fn portBinding(comptime binding_name: []const u8, comptime document: []const u8, comptime P: type, comptime metadata: abi.PortBinding) type {
    if (!identifier(binding_name)) @compileError("ecl-native: port binding name must be an identifier");
    if (document.len == 0) @compileError("ecl-native: port binding documentation must not be empty");
    return struct {
        pub const registered_port_binding = void;
        pub const name = binding_name;
        pub const uses_build_values = false;
        pub const uses_reschedule = false;
        var outputs = makeSlots(.{"capability"});
        var inputs: [0]abi.EffectSlot = .{};
        pub fn definition(comptime Ports: anytype) abi.Definition {
            var binding = metadata;
            binding.resource = comptime resourceIndex(Ports, P);
            return .{ .callback_index = 0, .name_ptr = name.ptr, .name_len = name.len, .doc_ptr = document.ptr, .doc_len = document.len, .input_count = 0, .inputs_ptr = &inputs, .output_count = 1, .outputs_ptr = &outputs, .binding = binding };
        }
        pub fn invoke(comptime _: anytype, _: *const abi.HostTable, _: *anyopaque, output: *abi.InvokeResult) void {
            output.* = .{ .tag = .fail, .adapter_status = 2 };
        }
    };
}

pub fn Call(comptime effect_source: []const u8) type {
    const EffectSpec = parseEffect(effect_source);
    return opaque {
        const Self = @This();
        pub const ecl_call_marker = void;
        pub const effect = EffectSpec;

        const AdapterState = struct {
            invocation: capability.Invocation,
            views: [EffectSpec.inputs.len]?capability.ViewState = @splat(null),
            list_cursors: [EffectSpec.inputs.len]?capability.ListCursorState = @splat(null),
            dict_cursors: [EffectSpec.inputs.len]?capability.DictCursorState = @splat(null),
            nested: [EffectSpec.inputs.len]?capability.NestedState = @splat(null),
        };

        fn initAdapter(
            host: *const abi.HostTable,
            context: *anyopaque,
        ) AdapterState {
            return .{ .invocation = .{ .host = host, .context = context } };
        }

        fn loadInputs(adapter_state: *AdapterState) error{ OutOfMemory, InvalidValue }!void {
            for (&adapter_state.views, 0..) |*view, index| {
                view.* = .{
                    .wire = .{ .kind = .int },
                    .invocation = &adapter_state.invocation,
                    .input_index = @intCast(index),
                };
                try capability.requireOk(adapter_state.invocation.host.input(
                    adapter_state.invocation.context,
                    @intCast(index),
                    &view.*.?.wire,
                ));
            }
        }

        fn adapterPointer(adapter_state: *AdapterState) *Self {
            return @ptrCast(@alignCast(adapter_state));
        }

        fn state(self: *Self) *AdapterState {
            return @ptrCast(@alignCast(self));
        }

        pub fn input(self: *Self, comptime index: usize) *const ValueView {
            if (index >= EffectSpec.inputs.len)
                @compileError("ecl-native: input index exceeds the declared effect");
            return @ptrCast(&self.state().views[index].?);
        }

        /// Whether input `index` is a resource of port type `P` from this
        /// instance. A closed resource also counts. The check grants neither
        /// access to the resource's state nor admission.
        pub fn inputIsResource(self: *Self, comptime P: type, comptime index: usize) bool {
            if (index >= EffectSpec.inputs.len) @compileError("ecl-native: input index exceeds the declared effect");
            if (!@hasDecl(P, "ecl_port_marker")) @compileError("ecl-native: resource observation requires a declared Port type");
            const invocation = &self.state().invocation;
            const query = invocation.host.input_resource_kind orelse return false;
            return query(invocation.context, index, P.definition().identity.?);
        }

        pub fn instance(self: *Self, comptime I: type) ?*I.State {
            const invocation = &self.state().invocation;
            const get = invocation.host.instance_state orelse return null;
            return @ptrCast(@alignCast(get(invocation.context, I.identity()) orelse return null));
        }

        /// Copies a bounded run of Unicode scalar values or bytes into the
        /// caller's storage, so no pointer into host storage outlives this
        /// call.
        pub fn readUnits(self: *Self, comptime index: usize, start: u64, output: []u32) error{OutOfMemory}!UnitRead {
            if (index >= EffectSpec.inputs.len) @compileError("input index exceeds effect");
            if (output.len > abi.max_bulk_units) return .invalid;
            var count: u32 = 0;
            var bytes: u32 = 0;
            const invocation = &self.state().invocation;
            return switch ((invocation.host.read_units orelse return .invalid)(invocation.context, index, start, output.ptr, @intCast(output.len), &count, &bytes)) {
                .ok => .{ .units = .{ .count = count, .bytes = bytes != 0 } },
                .yield_required => .yield_required,
                .out_of_memory => error.OutOfMemory,
                else => .invalid,
            };
        }

        pub fn listCursor(self: *Self, comptime index: usize, start: u64) ?*ListCursor {
            if (index >= EffectSpec.inputs.len)
                @compileError("ecl-native: list cursor input exceeds the declared effect");
            const view = &self.state().views[index].?;
            if (view.wire.kind != .list or start > view.wire.aggregate_len) return null;
            return ListCursor.initAdapter(
                &self.state().list_cursors[index],
                &self.state().invocation,
                index,
                view.wire.aggregate_len,
                start,
            );
        }

        pub fn dictCursor(self: *Self, comptime index: usize, start: u64) ?*DictCursor {
            if (index >= EffectSpec.inputs.len)
                @compileError("ecl-native: dictionary cursor input exceeds the declared effect");
            const view = &self.state().views[index].?;
            if (view.wire.kind != .dict or start > view.wire.aggregate_len) return null;
            return DictCursor.initAdapter(
                &self.state().dict_cursors[index],
                &self.state().invocation,
                index,
                view.wire.aggregate_len,
                start,
            );
        }

        /// Reads one value nested inside a declared aggregate input. The path
        /// is the whole position, so it can be stored in continuation state,
        /// and a yield between reads costs nothing. The returned view points
        /// into storage that belongs to the input, and it is valid until the
        /// next read of that input.
        pub fn nested(
            self: *Self,
            comptime index: usize,
            path: []const u64,
        ) NestedStep {
            if (index >= EffectSpec.inputs.len)
                @compileError("ecl-native: nested read input exceeds the declared effect");
            if (path.len > Path.max_depth) return .invalid;
            const slot = &self.state().nested[index];
            slot.* = .{
                .wire = .{ .kind = .int },
                .invocation = &self.state().invocation,
                .input_index = @intCast(index),
            };
            const status = (self.state().invocation.host.read_path orelse
                return .invalid)(
                self.state().invocation.context,
                @intCast(index),
                path.ptr,
                @intCast(path.len),
                &slot.*.?.wire,
            );
            return switch (status) {
                .ok => .{ .item = @ptrCast(&slot.*.?) },
                .yield_required => .yield_required,
                .invalid, .out_of_memory => .invalid,
                _ => .invalid,
            };
        }

        pub fn forward(self: *Self, comptime index: usize) error{ OutOfMemory, InvalidValue }!Candidate {
            if (index >= EffectSpec.inputs.len)
                @compileError("ecl-native: forwarded input exceeds the declared effect");
            var output: abi.Candidate = 0;
            try capability.requireOk(self.state().invocation.host.forward(
                self.state().invocation.context,
                index,
                &output,
            ));
            return @fromBackingInt(@intCast(output));
        }

        /// Forwards a nested input as a candidate, without decoding or
        /// rebuilding it. The candidate is valid only during this call, even
        /// when it denotes a port. A view of a port grants no access to the
        /// port's private backend state.
        pub fn forwardNested(
            self: *Self,
            comptime index: usize,
            path: []const u64,
        ) error{OutOfMemory}!BuildResult {
            if (index >= EffectSpec.inputs.len)
                @compileError("ecl-native: forwarded input exceeds the declared effect");
            if (path.len > Path.max_depth) return .invalid;
            var output: abi.Candidate = 0;
            const invocation = &self.state().invocation;
            return switch ((invocation.host.forward_path orelse return .invalid)(
                invocation.context,
                @intCast(index),
                path.ptr,
                @intCast(path.len),
                &output,
            )) {
                .ok => .{ .candidate = @fromBackingInt(@intCast(output)) },
                .yield_required => .yield_required,
                .out_of_memory => error.OutOfMemory,
                .invalid => .invalid,
                _ => .invalid,
            };
        }

        pub fn complete(self: *Self, outputs: anytype) error{ OutOfMemory, InvalidValue }!Outcome {
            const OutputTuple = @TypeOf(outputs);
            const tuple = switch (@typeInfo(OutputTuple)) {
                .@"struct" => |info| info,
                else => @compileError("ecl-native: complete expects a tuple of outputs"),
            };
            if (!tuple.is_tuple)
                @compileError("ecl-native: complete expects a tuple of outputs");
            if (tuple.field_names.len != EffectSpec.outputs.len)
                @compileError("ecl-native: complete output arity does not match the declared effect");
            var candidates: [EffectSpec.outputs.len]abi.Candidate = undefined;
            inline for (tuple.field_names, 0..) |field_name, index| {
                const candidate = try self.state().invocation.makeCandidate(@field(outputs, field_name));
                candidates[index] = @backingInt(candidate);
            }
            try capability.requireOk(self.state().invocation.host.complete(
                self.state().invocation.context,
                &candidates,
                candidates.len,
            ));
            return .complete;
        }

        pub fn fail(
            self: *Self,
            kind: ErrorKind,
            message: []const u8,
        ) error{ OutOfMemory, InvalidValue }!Outcome {
            const bounded = capability.boundedErrorMessage(message);
            try capability.requireOk(self.state().invocation.host.fail(
                self.state().invocation.context,
                kind,
                bounded.ptr,
                @intCast(bounded.len),
            ));
            return .fail;
        }
    };
}

pub fn word(
    comptime word_name: []const u8,
    comptime word_documentation: []const u8,
    comptime callback_fn: anytype,
) type {
    // All of a module's word declarations share one comptime evaluation
    // budget, so the quota is set here in the factory, before the enclosing
    // module is evaluated.
    @setEvalBranchQuota(100_000);
    if (word_documentation.len == 0) @compileError("ecl-native: word documentation must not be empty");
    if (!identifier(word_name)) @compileError("ecl-native: word name must be a nonempty identifier");
    const Callback = @TypeOf(callback_fn);
    const function = switch (@typeInfo(Callback)) {
        .@"fn" => |info| info,
        else => @compileError("ecl-native: callback must be a function"),
    };
    if (function.is_generic or function.attrs.varargs)
        @compileError("ecl-native: callback must be non-generic and non-variadic");
    if (function.param_types.len == 0 or function.param_types[0] == null)
        @compileError("ecl-native: callback first parameter must be *ecl.Call(\"inputs -- outputs\")");
    const First = function.param_types[0].?;
    const first_pointer = switch (@typeInfo(First)) {
        .pointer => |pointer| pointer,
        else => @compileError("ecl-native: callback first parameter must be *ecl.Call(\"inputs -- outputs\")"),
    };
    if (first_pointer.size != .one or !@hasDecl(first_pointer.child, "ecl_call_marker"))
        @compileError("ecl-native: callback first parameter must be *ecl.Call(\"inputs -- outputs\")");
    if (function.return_type == null or function.return_type.? != CallbackResult)
        @compileError("ecl-native: callback return type must be ecl.CallbackResult");
    var build_values = false;
    var reschedule = false;
    var RescheduleType: type = void;
    for (function.param_types[1..]) |maybe_parameter_type| {
        const parameter_type = maybe_parameter_type orelse @compileError("ecl-native: callback capabilities must have concrete types");
        if (parameter_type == *BuildValues) {
            if (build_values) @compileError("ecl-native: callback declares a capability more than once");
            if (reschedule)
                @compileError("ecl-native: BuildValues must precede Reschedule");
            build_values = true;
        } else if (isReschedulePointer(parameter_type)) {
            if (reschedule) @compileError("ecl-native: callback declares a capability more than once");

            reschedule = true;
            RescheduleType = @typeInfo(parameter_type).pointer.child;
        } else {
            @compileError("ecl-native: callback parameter is not a supported capability");
        }
    }
    const CallbackValue = callback_fn;
    const WordName = word_name;
    const WordDocumentation = word_documentation;
    const NativeCallType = first_pointer.child;
    const UsesBuildValues = build_values;
    const UsesReschedule = reschedule;
    const NativeRescheduleType = RescheduleType;
    return struct {
        pub const callback = CallbackValue;
        pub const name = WordName;
        pub const documentation = WordDocumentation;
        pub const NativeCall = NativeCallType;
        pub const uses_build_values = UsesBuildValues;
        pub const uses_reschedule = UsesReschedule;

        var input_slots_storage = makeSlots(NativeCall.effect.inputs);
        var output_slots_storage = makeSlots(NativeCall.effect.outputs);

        pub fn definition(index: u32) abi.Definition {
            return .{
                .callback_index = index,
                .name_ptr = name.ptr,
                .name_len = name.len,
                .doc_ptr = documentation.ptr,
                .doc_len = documentation.len,
                .input_count = input_slots_storage.len,
                .inputs_ptr = &input_slots_storage,
                .output_count = output_slots_storage.len,
                .outputs_ptr = &output_slots_storage,
                .continuation_size = if (uses_reschedule)
                    NativeRescheduleType.continuation_size
                else
                    0,
                .continuation_alignment = if (uses_reschedule)
                    NativeRescheduleType.continuation_alignment
                else
                    0,
                .init_continuation = if (uses_reschedule)
                    NativeRescheduleType.initState
                else
                    null,
                .deinit_continuation = if (uses_reschedule)
                    NativeRescheduleType.deinitState
                else
                    null,
            };
        }

        pub fn invoke(
            comptime _: anytype,
            host: *const abi.HostTable,
            context: *anyopaque,
            output: *abi.InvokeResult,
        ) void {
            var call_state = NativeCall.initAdapter(host, context);
            NativeCall.loadInputs(&call_state) catch |err| {
                writeAdapterFailure(host, context, output, err);
                return;
            };
            const call = NativeCall.adapterPointer(&call_state);
            var reschedule_state: if (uses_reschedule) NativeRescheduleType.AdapterState else void = if (uses_reschedule)
                NativeRescheduleType.initAdapter(&call_state.invocation) catch {
                    output.* = .{ .tag = .fail, .adapter_status = 1 };
                    return;
                }
            else {};
            // SAFETY: every callback parameter is initialized by the exhaustive capability dispatch below.
            var arguments: std.meta.ArgsTuple(Callback) = undefined;
            arguments[0] = call;
            inline for (function.param_types[1..], 1..) |parameter_type, index| {
                const T = parameter_type.?;
                if (comptime T == *BuildValues) arguments[index] = @ptrCast(&call_state.invocation) else arguments[index] = NativeRescheduleType.adapterPointer(&reschedule_state);
            }
            const result = @call(.auto, callback, arguments);
            const outcome = result catch |err| switch (err) {
                error.OutOfMemory => {
                    output.* = .{ .tag = .fail, .adapter_status = 1 };
                    return;
                },
                error.InvalidValue => {
                    writeAdapterFailure(host, context, output, error.InvalidValue);
                    return;
                },
            };
            output.* = .{ .tag = @fromBackingInt(@intCast(@backingInt(outcome))) };
        }
    };
}

fn writeAdapterFailure(
    host: *const abi.HostTable,
    context: *anyopaque,
    output: *abi.InvokeResult,
    err: error{ OutOfMemory, InvalidValue },
) void {
    switch (err) {
        error.OutOfMemory => output.* = .{ .tag = .fail, .adapter_status = 1 },
        error.InvalidValue => {
            const message = "native SDK capability argument was rejected";
            _ = host.fail(context, .domain, message.ptr, message.len);
            output.* = .{ .tag = .fail, .adapter_status = 0 };
        },
    }
}

/// How a module reaches its host. The host finds a dynamically loaded
/// extension through the ABI entry symbol, so each binary may contain at most
/// one such module. A module linked into the host is given to the loader as a
/// descriptor, and it must not export the symbol. Because of this, one binary
/// can contain several statically linked modules.
pub const Linkage = enum { dynamic, static };

fn portBindingCount(comptime Ports: anytype) usize {
    var count: usize = 0;
    for (Ports) |P| {
        for (std.meta.tags(P.Operations.Name)) |name| if (P.Operations.exported(name)) {
            count += 1;
        };
        count += P.Endpoints.count;
    }
    return count;
}

fn portBindings(comptime Ports: anytype) [portBindingCount(Ports)]type {
    var bindings: [portBindingCount(Ports)]type = undefined;
    var index: usize = 0;
    for (Ports) |P| {
        for (std.meta.tags(P.Operations.Name)) |name| {
            if (!P.Operations.exported(name)) continue;
            bindings[index] = portOperation(P, name);
            index += 1;
        }
        for (std.meta.tags(P.Endpoints.Name)) |name| {
            bindings[index] = portEndpoint(P, name);
            index += 1;
        }
    }
    return bindings;
}

pub fn module(comptime spec: anytype) type {
    const Ports = if (@hasField(@TypeOf(spec), "ports")) spec.ports else .{};
    const explicit_words = if (@hasField(@TypeOf(spec), "words")) spec.words else .{};
    @setEvalBranchQuota(1000 + (explicit_words.len + portBindingCount(Ports)) * (explicit_words.len + portBindingCount(Ports)) * 16);
    if (!moduleIdentifier(spec.name)) @compileError("ecl-native: module name must contain nonempty identifier segments");
    if (spec.doc.len == 0) @compileError("ecl-native: module documentation must not be empty");
    const module_linkage: Linkage = if (@hasField(@TypeOf(spec), "linkage")) spec.linkage else .dynamic;
    const words = explicit_words ++ portBindings(Ports);
    const word_count = words.len;
    inline for (words, 0..) |Word, index| {
        inline for (0..index) |prior_index| {
            const Prior = words[prior_index];
            if (std.mem.eql(u8, Word.name, Prior.name))
                @compileError("ecl-native: module contains a duplicate word name");
        }
    }
    const ModuleName = spec.name;
    const ModuleDocumentation = spec.doc;
    const Words = words;
    if (Ports.len > abi.max_port_definitions) @compileError("ecl-native: too many port definitions");
    inline for (Ports, 0..) |P, index| {
        if (!identifier(P.name)) @compileError("ecl-native: port name must be an identifier");
        inline for (0..index) |prior_index| {
            const prior = Ports[prior_index];
            if (std.mem.eql(u8, P.name, prior.name))
                @compileError("ecl-native: module contains a duplicate port name");
        }
    }
    const uses_build_values = uses: {
        var result = false;
        for (words) |Word| result = result or Word.uses_build_values;
        break :uses result;
    };
    const uses_reschedule = uses: {
        var result = false;
        for (words) |Word| result = result or Word.uses_reschedule;
        break :uses result;
    };
    const requirement_count: usize = 1 +
        @as(usize, @intFromBool(uses_build_values)) +
        @as(usize, @intFromBool(uses_reschedule)) + @as(usize, @intFromBool(Ports.len != 0));
    return struct {
        const Self = @This();
        var definitions_storage = definitions: {
            var result: [word_count]abi.Definition = undefined;
            for (Words, 0..) |Word, index| result[index] = if (@hasDecl(Word, "registered_port_binding")) Word.definition(Ports) else Word.definition(index);
            break :definitions result;
        };
        var ports_storage = definitions: {
            // SAFETY: every declared port contributes exactly one initialized record.
            var result: [Ports.len]abi.PortDefinition = undefined;
            for (Ports, 0..) |P, index| result[index] = P.definition();
            break :definitions result;
        };
        var requirements_storage = requirements: {
            var result: [requirement_count]abi.CapabilityRequirement = undefined;
            result[0] = .{ .id = @backingInt(abi.CapabilityId.call) };
            if (uses_build_values)
                result[1] = .{ .id = @backingInt(abi.CapabilityId.build_values) };
            if (uses_reschedule)
                result[1 + @as(usize, @intFromBool(uses_build_values))] = .{
                    .id = @backingInt(abi.CapabilityId.reschedule),
                };
            if (Ports.len != 0) result[requirement_count - 1] = .{ .id = @backingInt(abi.CapabilityId.ports) };
            break :requirements result;
        };
        // The entry point returns this descriptor graph after its stack frame
        // is gone. Declaring the storage mutable forces it into data symbols
        // that live as long as the binary, on every target.
        var descriptor_storage = abi.Descriptor{
            .module_name_ptr = ModuleName.ptr,
            .module_name_len = ModuleName.len,
            .module_doc_ptr = ModuleDocumentation.ptr,
            .module_doc_len = ModuleDocumentation.len,
            .definition_count = definitions_storage.len,
            .definitions_ptr = &definitions_storage,
            .capability_count = requirements_storage.len,
            .capabilities_ptr = &requirements_storage,
            .callback_count = definitions_storage.len,
            .invoke = invoke,
            .port_count = Ports.len,
            .ports_ptr = &ports_storage,
            .instance = if (@hasField(@TypeOf(spec), "instance")) spec.instance.definition() else null,
        };

        pub fn descriptor() *const abi.Descriptor {
            return &descriptor_storage;
        }

        pub fn invoke(
            host: *const abi.HostTable,
            context: *anyopaque,
            callback_index: u32,
            output: *abi.InvokeResult,
        ) callconv(.c) void {
            inline for (Words, 0..) |Word, index| if (callback_index == index) {
                Word.invoke(Ports, host, context, output);
                return;
            };
            output.* = .{ .tag = .fail, .adapter_status = 2 };
        }

        pub fn entryPoint(output: *abi.EntryResult) callconv(.c) void {
            output.* = .{ .status = .descriptor, .descriptor = descriptor() };
        }

        comptime {
            // Only a dynamically loaded extension exports the ABI entry
            // symbol, so several statically linked modules can coexist in one
            // binary without a symbol collision.
            if (module_linkage == .dynamic)
                @export(&entryPoint, .{ .name = abi.entry_symbol });
        }
    };
}

fn isReschedulePointer(comptime CandidateType: type) bool {
    return switch (@typeInfo(CandidateType)) {
        .pointer => |pointer| pointer.size == .one and
            switch (@typeInfo(pointer.child)) {
                .@"opaque", .@"struct", .@"union", .@"enum" => @hasDecl(pointer.child, "ecl_reschedule_marker"),
                else => false,
            },
        else => false,
    };
}

fn parseEffect(comptime source: []const u8) type {
    const counts = effectCounts(source);
    const InputNames = effectSide(source, true, counts.inputs);
    const OutputNames = effectSide(source, false, counts.outputs);
    return struct {
        pub const text = source;
        pub const inputs = InputNames;
        pub const outputs = OutputNames;
    };
}

const EffectCounts = struct { inputs: usize, outputs: usize };

fn effectCounts(comptime source: []const u8) EffectCounts {
    var separator_count: usize = 0;
    var before = true;
    var inputs: usize = 0;
    var outputs: usize = 0;
    var prior: [64][]const u8 = undefined;
    var prior_count: usize = 0;
    var iterator = std.mem.tokenizeAny(u8, source, " \t\r\n");
    while (iterator.next()) |token| {
        if (std.mem.eql(u8, token, "--")) {
            separator_count += 1;
            before = false;
            continue;
        }
        // A native `complete` requires the exact output tuple. The row token
        // `...` exists to leave the stack after `--` unchecked, so it has no
        // meaning here, and it is rejected rather than treated as a slot name.
        if (std.mem.eql(u8, token, "..."))
            @compileError("ecl-native: effect rows are exact; `...` is not a native slot");
        if (!identifier(token)) @compileError("ecl-native: effect contains a non-identifier slot");
        for (prior[0..prior_count]) |seen| if (std.mem.eql(u8, seen, token))
            @compileError("ecl-native: effect contains a duplicate slot name");
        if (prior_count == prior.len) @compileError("ecl-native: effect contains too many slots");
        prior[prior_count] = token;
        prior_count += 1;
        if (before) inputs += 1 else outputs += 1;
    }
    if (separator_count != 1)
        @compileError("ecl-native: effect must contain exactly one -- separator");
    return .{ .inputs = inputs, .outputs = outputs };
}

fn effectSide(
    comptime source: []const u8,
    comptime want_inputs: bool,
    comptime count: usize,
) [count][]const u8 {
    var result: [count][]const u8 = undefined;
    var output_index: usize = 0;
    var before = true;
    var iterator = std.mem.tokenizeAny(u8, source, " \t\r\n");
    while (iterator.next()) |token| {
        if (std.mem.eql(u8, token, "--")) {
            before = false;
        } else if (before == want_inputs) {
            result[output_index] = token;
            output_index += 1;
        }
    }
    return result;
}

fn makeSlots(comptime names: anytype) [names.len]abi.EffectSlot {
    var result: [names.len]abi.EffectSlot = undefined;
    for (names, 0..) |name, index| result[index] = .{
        .name_ptr = name.ptr,
        .name_len = name.len,
    };
    return result;
}

fn moduleIdentifier(bytes: []const u8) bool {
    var components = std.mem.splitScalar(u8, bytes, '.');
    while (components.next()) |component| if (!identifier(component)) return false;
    return true;
}

fn identifier(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    if (!asciiAlpha(bytes[0]) and bytes[0] != '_') return false;
    for (bytes[1..]) |byte|
        if (!asciiAlpha(byte) and !std.ascii.isDigit(byte) and byte != '_' and byte != '-') return false;
    return true;
}

fn asciiAlpha(byte: u8) bool {
    return std.ascii.isAlphabetic(byte);
}

pub const WorkQuantum = @import("port-declarations").WorkQuantum;
