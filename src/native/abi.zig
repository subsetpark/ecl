//! The binary interface between ecl and the `ecl-native` SDK. It uses C
//! layout, and both sides must match it exactly.
//!
//! The interface has not been released, so it does not negotiate extra fields
//! at the end of a record or versions of a capability. Every record that
//! carries its size, and every array stride, must match this definition.

const builtin = @import("builtin");

pub const entry_symbol: [:0]const u8 = "ecl_module_abi_v24";
pub const abi_version: u32 = 26;

pub const max_error_message_bytes: u32 = 4096;
pub const max_guest_scalar_bytes: u32 = 4096;
pub const max_builder_slots: u32 = 1024;
/// The largest continuation record that a native callback may keep across
/// yields. A continuation record contains only scalar state, tagged scalar
/// unions, and fixed buffers (the SDK rejects anything else at compile time).
/// The ceiling is large enough for bulk decoding to keep its state without
/// the extension holding any allocation authority.
pub const max_continuation_state_bytes: u32 = 8192;
pub const max_continuation_alignment: u32 = 64;
/// The maximum number of steps in a `read_path` path. Because of this bound,
/// one `read_path` call has bounded cost. For a recursive format, the bound
/// also means that a deeply nested document produces an error after bounded
/// work, instead of unbounded work in the host.
pub const max_read_path_depth: u32 = 64;

pub const CapabilityId = enum(u32) {
    call = 1,
    build_values = 2,
    reschedule = 3,
    ports = 4,
    _,
};

pub const CallResult = enum(u32) {
    complete = 0,
    fail = 1,
    yield = 2,
    _,
};

pub const ErrorKindWire = enum(u32) {
    type = 0,
    shape = 1,
    conform = 2,
    overflow = 3,
    domain = 4,
    parse = 5,
    io = 6,
    user = 7,
    contract = 8,
    _,
};

pub const EntryStatus = enum(u32) {
    descriptor = 0,
    fail = 1,
    _,
};

pub const HostStatus = enum(u32) {
    ok = 0,
    out_of_memory = 1,
    invalid = 2,
    yield_required = 3,
    _,
};

pub const ValueKindWire = enum(u32) {
    int = 0,
    float = 1,
    char = 2,
    symbol = 3,
    list = 5,
    dict = 6,
    port = 7,
    _,
};

pub const Candidate = u64;

pub const InstanceProgress = enum(u32) { complete, pending, failed, out_of_memory, _ };
pub const InstanceTable = extern struct {
    configuration_ptr: [*]const u8,
    configuration_len: u64,
    memory: *const NativeMemory,
    configure_endpoint: *const fn (*anyopaque, *const anyopaque, u32, u64) callconv(.c) InstanceProgress,
};
pub const NativeMemory = extern struct {
    context: *anyopaque,
    allocate: *const fn (*anyopaque, u64) callconv(.c) ?[*]align(64) u8,
    release: *const fn (*anyopaque, [*]align(64) u8, u64) callconv(.c) void,
};
pub const InstanceDefinition = extern struct {
    size: u32 = @sizeOf(InstanceDefinition),
    state_size: u32,
    state_alignment: u32,
    identity: *const anyopaque,
    init_state: StateInitFn,
    initialize: *const fn (*anyopaque, *const InstanceTable, *anyopaque, u32) callconv(.c) InstanceProgress,
    retire: *const fn (*anyopaque, *const InstanceTable, *anyopaque, u32) callconv(.c) bool,
};
pub const InstanceStateFn = *const fn (*anyopaque, *const anyopaque) callconv(.c) ?*anyopaque;

pub const max_port_definitions = 64;
pub const max_port_state_bytes = 1 << 20;
pub const max_port_lanes = 16;
pub const PortCancellation = enum(u32) { close_resource, acknowledge, _ };

pub const MessageBuildAction = enum(u32) { scalar = 0, copy_input = 1, copy_received = 2, list = 3, dictionary = 4, send = 7, result = 8, clear = 9, reply_endpoint = 10, child = 11, advance = 12, error_data = 13, bytes = 14, symbol_start = 15, symbol_chunk = 16, symbol_end = 17, prepare_failure = 18, _ };
pub const ChildDependency = enum(u32) { independent, dependent, inherited, _ };
pub const MessageBuildRequest = extern struct {
    size: u32 = @sizeOf(MessageBuildRequest),
    action: MessageBuildAction,
    count: u32 = 0,
    endpoint: u32 = 0,
    scalar: Scalar = .{ .kind = .int },
    path: ?[*]const u64 = null,
    depth: u32 = 0,
    owner: EndpointOwner = .exchange,
    kind_identity: ?*const anyopaque = null,
};
/// The status of a read or write on a controller stream. A stream operation
/// blocks only the host controller thread that is private to its resource. A
/// read that returns zero bytes denotes end of file or cancellation of the
/// request; a failure is reported through a separate status.
pub const ControllerStatus = enum(u32) { ok, eof, cancelled, failed, out_of_memory, invalid, _ };
pub const ControllerRead = extern struct { status: ControllerStatus, count: u32 = 0 };
pub const ResourceLeaseLifetime = enum(u32) { initialization, resource, _ };
pub const ResourceLeaseStatus = enum(u32) { ok, closed, invalid, failed, _ };
pub const ResourceLeaseFn = *const fn (*anyopaque, *const anyopaque, [*]const u64, u32, ResourceLeaseLifetime, *?*anyopaque) callconv(.c) ResourceLeaseStatus;
pub const ControllerTable = extern struct {
    initialization_resource: ?ResourceLeaseFn = null,
    stop_output: *const fn (*anyopaque, *const anyopaque, u32) callconv(.c) bool,
    finish_input: *const fn (*anyopaque, *const anyopaque, u32) callconv(.c) bool,
    instance_state: InstanceStateFn,
    initialization_parent: InstanceStateFn,
    parent_state: *const fn (*anyopaque, *const anyopaque) callconv(.c) ?*anyopaque,
    build_message: *const fn (*anyopaque, *const MessageBuildRequest) callconv(.c) HostStatus,
    fail_allocation: *const fn (*anyopaque) callconv(.c) void,
    received_message: *const fn (*anyopaque, [*]const u64, u32, *ValueView) callconv(.c) bool,
    forward_message: *const fn (*anyopaque, EndpointOwner, u32) callconv(.c) bool,
    result_message: *const fn (*anyopaque) callconv(.c) bool,
    discard_message: *const fn (*anyopaque) callconv(.c) bool,
    input: *const fn (*anyopaque, [*]const u64, u32, *ValueView) callconv(.c) bool,
    finish_endpoint: *const fn (*anyopaque, EndpointOwner, u32) callconv(.c) bool,
    cancelled: *const fn (*anyopaque) callconv(.c) bool,
    acknowledge_cancellation: *const fn (*anyopaque) callconv(.c) bool,
    fail: *const fn (*anyopaque, ErrorKindWire, [*]const u8, u32) callconv(.c) void,
    fail_streams: *const fn (*anyopaque, ErrorKindWire, [*]const u8, u32) callconv(.c) void,
    fail_resource: *const fn (*anyopaque, ErrorKindWire, [*]const u8, u32) callconv(.c) void,
    resolve_endpoint: *const fn (*anyopaque, *const anyopaque, EndpointOwner, u32, EndpointTransport, EndpointDirection) callconv(.c) bool,
    read_bytes: *const fn (*anyopaque, EndpointOwner, u32, [*]u8, u32) callconv(.c) ControllerRead,
    write_bytes: *const fn (*anyopaque, EndpointOwner, u32, [*]const u8, u64) callconv(.c) ControllerStatus,
    receive_event: *const fn (*anyopaque, EndpointOwner, u32) callconv(.c) ControllerStatus,
};
pub const PortControllerFn = *const fn (*anyopaque, *const ControllerTable, *anyopaque) callconv(.c) void;
pub const PortOperationFn = *const fn (*anyopaque, u32, *const ControllerTable, *anyopaque) callconv(.c) void;
pub const ResourceExecution = enum(u32) { controller, cooperative, _ };
pub const CooperativeProgress = enum(u32) { completed, yielded, parked, _ };
pub const CooperativeBuildStatus = enum(u32) { ok, out_of_memory, invalid, yield_required, parked, _ };
pub const CooperativeTable = extern struct {
    prepared_failure: ?*const fn (*anyopaque) callconv(.c) ?*const anyopaque = null,
    select_failure: ?*const fn (*anyopaque, *const anyopaque) callconv(.c) bool = null,
    initialization_resource: ?ResourceLeaseFn = null,
    instance_state: InstanceStateFn,
    initialization_parent: InstanceStateFn,
    parent_state: @FieldType(ControllerTable, "parent_state"),
    input: @FieldType(ControllerTable, "input"),
    build_message: *const fn (*anyopaque, *const MessageBuildRequest) callconv(.c) CooperativeBuildStatus,
    fail_allocation: @FieldType(ControllerTable, "fail_allocation"),
    cancelled: @FieldType(ControllerTable, "cancelled"),
    fail: @FieldType(ControllerTable, "fail"),
    consume: *const fn (*anyopaque, u32) callconv(.c) bool,
    park: *const fn (*anyopaque, u64) callconv(.c) bool,
    begin_commit: *const fn (*anyopaque) callconv(.c) bool,
    monotonic_milliseconds: ?*const fn (*anyopaque) callconv(.c) i64 = null,
};
pub const CooperativeFn = *const fn (*anyopaque, *const CooperativeTable, *anyopaque) callconv(.c) CooperativeProgress;
pub const CooperativeOperationFn = *const fn (*anyopaque, u32, *const CooperativeTable, *anyopaque) callconv(.c) CooperativeProgress;
pub const CooperativeDefinition = extern struct {
    size: u32 = @sizeOf(CooperativeDefinition),
    initialize: ?CooperativeFn,
    execute: ?CooperativeOperationFn,
    retire_operation: ?CooperativeFn,
    retire: ?CooperativeFn,
};
pub const ActivityDefinition = extern struct {
    size: u32 = @sizeOf(ActivityDefinition),
    endpoints: u64,
    execute: ?PortControllerFn,
};
pub const CapacityFailureDefinition = extern struct {
    size: u32 = @sizeOf(CapacityFailureDefinition),
    state_size: u32,
    state_alignment: u32,
    init_state: ?StateInitFn,
    step: ?CooperativeFn,
    retire: ?*const fn (*anyopaque, *const CooperativeTable, *anyopaque) callconv(.c) bool,
};
pub const PortDefinition = extern struct {
    size: u32 = @sizeOf(PortDefinition),
    state_size: u32,
    state_alignment: u32,
    name_len: u32,
    name_ptr: [*]const u8,
    init_state: ?StateInitFn,
    initialize: ?PortControllerFn,
    execute: ?PortOperationFn,
    cancel: ?StateDeinitFn,
    cleanup: ?StateDeinitFn,
    lane_count: u32 = 1,
    cancellation: PortCancellation = .close_resource,
    cancel_operation: ?*const fn (*anyopaque, u32) callconv(.c) void = null,
    shutdown: ?PortControllerFn = null,
    identity: ?*const anyopaque = null,
    execution: ResourceExecution = .controller,
    cooperative: ?*const CooperativeDefinition = null,
    activity_count: u32 = 0,
    activity_record_size: u32 = @sizeOf(ActivityDefinition),
    activities_ptr: ?[*]const ActivityDefinition = null,
    capacity_failure: ?*const CapacityFailureDefinition = null,
};

pub const CapabilityRequirement = extern struct {
    size: u32 = @sizeOf(CapabilityRequirement),
    id: u32,
};

pub const EffectSlot = extern struct {
    size: u32 = @sizeOf(EffectSlot),
    name_ptr: [*]const u8,
    name_len: u64,
};

pub const OperationMode = enum(u32) { ordinary, finalizer, _ };
pub const BindingKind = enum(u32) { call, factory, operation, endpoint, _ };
pub const EndpointTransport = enum(u32) { bytes, messages, _ };
pub const EndpointDirection = enum(u32) { input, output, _ };
pub const EndpointOwner = enum(u32) { resource, exchange, _ };
/// Registration metadata for one operation. It contains private controller
/// selectors and never contains ECL values. The host validates the metadata
/// and turns it into capabilities that belong to the module instance.
pub const OperationBinding = extern struct {
    size: u32 = @sizeOf(OperationBinding),
    resource: u32,
    operation: u32,
    lane: u32,
    endpoints: u64,
    mode: OperationMode = .ordinary,
};
pub const PortBinding = extern struct {
    kind: BindingKind = .call,
    resource: u32 = 0,
    endpoint: u32 = 0,
    transport: EndpointTransport = .bytes,
    direction: EndpointDirection = .input,
    owner: EndpointOwner = .exchange,
    operation_count: u32 = 0,
    operation_record_size: u32 = @sizeOf(OperationBinding),
    operations_ptr: ?[*]const OperationBinding = null,
};

pub const Definition = extern struct {
    size: u32 = @sizeOf(Definition),
    callback_index: u32,
    name_ptr: [*]const u8,
    name_len: u64,
    doc_ptr: [*]const u8,
    doc_len: u64,
    input_count: u32,
    input_record_size: u32 = @sizeOf(EffectSlot),
    inputs_ptr: [*]const EffectSlot,
    output_count: u32,
    output_record_size: u32 = @sizeOf(EffectSlot),
    outputs_ptr: [*]const EffectSlot,
    continuation_size: u32 = 0,
    continuation_alignment: u32 = 0,
    init_continuation: ?StateInitFn = null,
    deinit_continuation: ?StateDeinitFn = null,
    binding: PortBinding = .{},
};

pub const ValueView = extern struct {
    size: u32 = @sizeOf(ValueView),
    kind: ValueKindWire,
    scalar_bits: u64 = 0,
    aggregate_len: u64 = 0,
    text: enum(u32) { none = 0, string = 1, _ } = .none,
    reserved: u32 = 0,
    bytes_ptr: ?[*]const u8 = null,
    bytes_len: u64 = 0,
};

pub const Scalar = extern struct {
    size: u32 = @sizeOf(Scalar),
    kind: ValueKindWire,
    bits: u64 = 0,
    bytes_ptr: ?[*]const u8 = null,
    bytes_len: u64 = 0,
};

pub const InvokeResult = extern struct {
    size: u32 = @sizeOf(InvokeResult),
    tag: CallResult,
    adapter_status: u64 = 0,
};

pub const InputFn = *const fn (
    call_context: *anyopaque,
    index: u32,
    output: *ValueView,
) callconv(.c) HostStatus;
pub const ForwardFn = *const fn (
    call_context: *anyopaque,
    index: u32,
    output: *Candidate,
) callconv(.c) HostStatus;
pub const ScalarFn = *const fn (
    call_context: *anyopaque,
    scalar: *const Scalar,
    output: *Candidate,
) callconv(.c) HostStatus;
pub const BuildListAppendFn = *const fn (
    call_context: *anyopaque,
    slot: u32,
    item_count: u64,
    item: Candidate,
) callconv(.c) HostStatus;
pub const BuildListFinishFn = *const fn (
    call_context: *anyopaque,
    slot: u32,
    item_count: u64,
    output: *Candidate,
) callconv(.c) HostStatus;
pub const BuildDictAppendFn = *const fn (
    call_context: *anyopaque,
    slot: u32,
    entry_count: u64,
    key: Candidate,
    item: Candidate,
) callconv(.c) HostStatus;
pub const BuildDictFinishFn = *const fn (
    call_context: *anyopaque,
    slot: u32,
    entry_count: u64,
    output: *Candidate,
) callconv(.c) HostStatus;
pub const ListAtFn = *const fn (
    call_context: *anyopaque,
    input_index: u32,
    item_index: u64,
    output: *ValueView,
) callconv(.c) HostStatus;
pub const DictAtFn = *const fn (
    call_context: *anyopaque,
    input_index: u32,
    item_index: u64,
    key_output: *ValueView,
    value_output: *ValueView,
) callconv(.c) HostStatus;
/// Reads one value nested inside a declared aggregate input. `path` holds one
/// step for each level below the input: a step into a list is the element's
/// index, and a step into a dict addresses entry `n`'s key as `2 * n` and its
/// value as `2 * n + 1`. An empty path addresses the input itself. The path is
/// at most `max_read_path_depth` steps long, and the work budget is charged
/// once for each step taken.
pub const ReadPathFn = *const fn (
    call_context: *anyopaque,
    input_index: u32,
    path_ptr: [*]const u64,
    path_len: u32,
    output: *ValueView,
) callconv(.c) HostStatus;
/// Stores a reference to the value that `path` addresses in the current
/// call's candidate table. The path has the same form and bound as in
/// `read_path`. The candidate grants no authority over any backend.
pub const ForwardPathFn = *const fn (
    call_context: *anyopaque,
    input_index: u32,
    path_ptr: [*]const u64,
    path_len: u32,
    output: *Candidate,
) callconv(.c) HostStatus;
pub const CompleteFn = *const fn (
    call_context: *anyopaque,
    outputs: [*]const Candidate,
    output_count: u32,
) callconv(.c) HostStatus;
pub const FailFn = *const fn (
    call_context: *anyopaque,
    kind: ErrorKindWire,
    message_ptr: [*]const u8,
    message_len: u32,
) callconv(.c) HostStatus;
pub const StateInitFn = *const fn (state: *anyopaque) callconv(.c) void;
pub const StateDeinitFn = *const fn (state: *anyopaque) callconv(.c) void;
pub const ContinuationStateFn = *const fn (
    call_context: *anyopaque,
    output: *?*anyopaque,
) callconv(.c) HostStatus;
pub const ConsumeFn = *const fn (
    call_context: *anyopaque,
    units: u32,
) callconv(.c) HostStatus;
pub const RequestYieldFn = *const fn (call_context: *anyopaque) callconv(.c) HostStatus;
pub const ScratchAction = enum(u32) { observe, resize, _ };
/// Returns or resizes the call's scratch bytes. A resize keeps the bytes that
/// the old and new lengths have in common. If the host cannot resize, it
/// returns `out_of_memory` and changes nothing.
pub const ContinuationScratchFn = *const fn (
    call_context: *anyopaque,
    action: ScratchAction,
    length: u64,
    output_ptr: *?[*]align(64) u8,
    output_len: *u64,
) callconv(.c) HostStatus;

/// The maximum number of scalar units that one bulk operation copies.
pub const max_bulk_units: u32 = 256;
pub const BulkKind = enum(u32) { integers, floats, char1, char2, char4, values, _ };
pub const BulkAction = enum(u32) { append, append_candidate, finish, append_text_span, _ };
pub const ReadUnitsFn = *const fn (*anyopaque, u32, u64, [*]u32, u32, *u32, *u32) callconv(.c) HostStatus;
pub const BulkBuildFn = *const fn (*anyopaque, u32, BulkAction, BulkKind, u64, u32, [*]u64, u32, *Candidate) callconv(.c) HostStatus;

pub const HostTable = extern struct {
    size: u32 = @sizeOf(HostTable),
    input: InputFn,
    forward: ForwardFn,
    scalar: ScalarFn,
    complete: CompleteFn,
    fail: FailFn,
    continuation_state: ?ContinuationStateFn,
    consume: ?ConsumeFn,
    request_yield: ?RequestYieldFn,
    list_at: ?ListAtFn,
    dict_at: ?DictAtFn,
    read_path: ?ReadPathFn,
    build_list_append: ?BuildListAppendFn,
    build_list_finish: ?BuildListFinishFn,
    build_dict_append: ?BuildDictAppendFn,
    build_dict_finish: ?BuildDictFinishFn,
    forward_path: ?ForwardPathFn = null,
    read_units: ?ReadUnitsFn = null,
    bulk_build: ?BulkBuildFn = null,
    instance_state: ?InstanceStateFn = null,
    input_resource_kind: ?*const fn (*anyopaque, u32, *const anyopaque) callconv(.c) bool = null,
    continuation_scratch: ?ContinuationScratchFn = null,
};

pub const Invoke = *const fn (
    host: *const HostTable,
    call_context: *anyopaque,
    callback_index: u32,
    output: *InvokeResult,
) callconv(.c) void;

pub const Descriptor = extern struct {
    size: u32 = @sizeOf(Descriptor),
    abi_version: u32 = abi_version,
    module_name_ptr: [*]const u8,
    module_name_len: u64,
    module_doc_ptr: [*]const u8,
    module_doc_len: u64,
    definition_count: u32,
    definition_record_size: u32 = @sizeOf(Definition),
    definitions_ptr: [*]const Definition,
    capability_count: u32,
    capability_record_size: u32 = @sizeOf(CapabilityRequirement),
    capabilities_ptr: [*]const CapabilityRequirement,
    callback_count: u32,
    invoke: ?Invoke,
    port_count: u32 = 0,
    port_record_size: u32 = @sizeOf(PortDefinition),
    ports_ptr: ?[*]const PortDefinition = null,
    instance: ?*const InstanceDefinition = null,
};

pub const EntryResult = extern struct {
    size: u32 = @sizeOf(EntryResult),
    status: EntryStatus,
    descriptor: ?*const Descriptor = null,
    message_ptr: ?[*]const u8 = null,
    message_len: u64 = 0,
};

pub const EntryFn = *const fn (output: *EntryResult) callconv(.c) void;

fn assertWireField(comptime T: type) void {
    switch (@typeInfo(T)) {
        .int, .float, .bool, .void, .@"opaque" => {},
        .@"enum" => |enumeration| if (enumeration.mode == .exhaustive)
            @compileError("native ABI wire enums must have a non-exhaustive `_` tag: " ++ @typeName(T)),
        .pointer => |pointer| {
            if (pointer.size == .slice)
                @compileError("native ABI records cannot contain Zig slices");
            assertWireField(pointer.child);
        },
        .optional => |optional| switch (@typeInfo(optional.child)) {
            .pointer => assertWireField(optional.child),
            else => @compileError("native ABI optionals must be pointer-shaped"),
        },
        .@"fn" => |function| {
            const CallingConvention = @TypeOf(function.attrs.@"callconv");
            const convention: CallingConvention.Tag = function.attrs.@"callconv";
            const c_convention: CallingConvention.Tag = builtin.target.cCallingConvention().?;
            if (convention != c_convention or
                function.is_generic or function.attrs.varargs)
                @compileError("native ABI callbacks must be non-generic C functions");
            inline for (function.param_types) |parameter_type| {
                assertWireField(parameter_type orelse @compileError("native ABI callbacks require concrete parameters"));
            }
            if (function.return_type) |Return| assertWireField(Return);
        },
        .@"struct" => |record| {
            if (record.layout != .@"extern")
                @compileError("native ABI nested records must use extern layout");
            inline for (record.field_types) |field_type| assertWireField(field_type);
        },
        else => @compileError("native ABI records contain a non-wire field type: " ++ @typeName(T)),
    }
}

fn assertRecord(comptime T: type, comptime expected_size: usize, comptime expected_alignment: usize) void {
    const record = switch (@typeInfo(T)) {
        .@"struct" => |info| info,
        else => @compileError("native ABI record must be a struct"),
    };
    if (record.layout != .@"extern") @compileError("native ABI record must use extern layout");
    inline for (record.field_types) |field_type| assertWireField(field_type);
    if (@sizeOf(T) != expected_size or @alignOf(T) != expected_alignment)
        @compileError("native ABI record layout changed: " ++ @typeName(T));
}

comptime {
    @setEvalBranchQuota(16000);
    if (@sizeOf(usize) != 8) @compileError("native ABI supports 64-bit targets only");

    assertRecord(CapabilityRequirement, 8, 4);
    assertRecord(EffectSlot, 24, 8);
    assertRecord(Definition, 136, 8);
    assertRecord(PortBinding, 40, 8);
    assertRecord(OperationBinding, 32, 8);
    assertRecord(ValueView, 48, 8);
    assertRecord(Scalar, 32, 8);
    assertRecord(InvokeResult, 16, 8);
    assertRecord(HostTable, 176, 8);
    assertRecord(Descriptor, 112, 8);
    assertRecord(PortDefinition, 136, 8);
    assertRecord(CapacityFailureDefinition, 40, 8);
    assertRecord(ActivityDefinition, 24, 8);
    assertRecord(CooperativeDefinition, 40, 8);
    assertRecord(CooperativeTable, 120, 8);
    assertRecord(MessageBuildRequest, 72, 8);
    assertRecord(ControllerTable, 184, 8);
    assertRecord(InstanceTable, 32, 8);
    assertRecord(NativeMemory, 24, 8);
    assertRecord(InstanceDefinition, 48, 8);
    assertRecord(ControllerRead, 8, 4);
    assertRecord(EntryResult, 32, 8);

    if (@offsetOf(Definition, "callback_index") != 4 or
        @offsetOf(Definition, "name_ptr") != 8 or
        @offsetOf(Definition, "inputs_ptr") != 48 or
        @offsetOf(Definition, "outputs_ptr") != 64)
        @compileError("native ABI Definition offsets changed");
    if (@offsetOf(Descriptor, "module_name_ptr") != 8 or
        @offsetOf(Descriptor, "definitions_ptr") != 48 or
        @offsetOf(Descriptor, "capabilities_ptr") != 64 or
        @offsetOf(Descriptor, "invoke") != 80)
        @compileError("native ABI Descriptor offsets changed");

    // The SDK does not import machine.zig, so it cannot share the runtime's
    // error kinds directly. This list is fixed, and its names do not change,
    // so the runtime can check its mapping back from wire kinds exhaustively.
    const expected_error_names = [_][]const u8{
        "type", "shape", "conform", "overflow", "domain", "parse", "io", "user", "contract",
    };
    const field_names = @typeInfo(ErrorKindWire).@"enum".field_names;
    if (field_names.len != expected_error_names.len)
        @compileError("native ABI author error-kind set changed");
    for (field_names, expected_error_names) |field_name, expected|
        if (!sameBytes(field_name, expected)) @compileError("native ABI author error-kind mapping changed");
}

fn sameBytes(comptime left: []const u8, comptime right: []const u8) bool {
    if (left.len != right.len) return false;
    inline for (left, right) |a, b| if (a != b) return false;
    return true;
}
