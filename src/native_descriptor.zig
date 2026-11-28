//! Validates the descriptor that a native module exports, in bounded steps, and
//! copies its text and effects into values that the runtime owns.

const std = @import("std");
const abi = @import("native-abi");
const doc = @import("doc.zig");
const env = @import("env.zig");
const heap = @import("heap.zig");
const intern = @import("intern.zig");
const machine = @import("machine.zig");
const storage = @import("kernel_storage.zig");
const list = @import("list.zig");
const poll = @import("poll.zig");
const value = @import("value.zig");

const max_module_name_bytes = 256;
const max_word_name_bytes = 256;
const max_document_bytes = 64 * 1024;
const max_definitions = 4096;
const max_capabilities = 64;
const max_effect_elements = 256;

pub const ValidateError = error{
    OutOfMemory,
    AbiVersionMismatch,
    UnsupportedCapabilityId,
    RecordSizeMismatch,
    RecordAlignmentMismatch,
    CountOverflow,
    CallbackIndexOutOfRange,
    InvalidUtf8,
    EmptyDocumentation,
    InvalidName,
    InvalidEffect,
    DuplicateDefinition,
    InvalidContinuation,
    InvalidPortDefinition,
    InvalidInstanceDefinition,
    ModuleNameMismatch,
    MissingInvoke,
};

pub const ValidatedDefinition = struct {
    name: intern.BindingName,
    doc: *env.DocumentationString,
    effect: env.ValidatedEffect,
    body: union(enum) { call: CallDefinition, port: PortCapability },
};

pub const CallDefinition = struct {
    callback_index: u32,
    continuation_size: u32,
    continuation_alignment: u32,
    init_continuation: ?abi.StateInitFn,
    deinit_continuation: ?abi.StateDeinitFn,
};

pub const OperationChoice = struct {
    resource: u32,
    code: u32,
    lane: u32,
    endpoints: u64,
    mode: @import("port_operation.zig").Mode,
};
pub const PortCapability = union(enum) {
    factory: u32,
    operation: []const OperationChoice,
    endpoint: EndpointDefinition,
};

pub const EndpointDefinition = struct {
    resource: u32,
    id: u6,
    transport: @import("port-declarations").Transport,
    direction: enum { input, output },
    owner: enum { resource, exchange },
};
const EndpointEntry = struct { resource: ?EndpointDefinition = null, exchange: ?EndpointDefinition = null };

pub const CapacityFailureDefinition = struct {
    state_size: u32,
    init_state: abi.StateInitFn,
    step: abi.CooperativeFn,
    retire: *const fn (*anyopaque, *const abi.CooperativeTable, *anyopaque) callconv(.c) bool,
};
pub const PortDefinition = struct {
    wire: abi.PortDefinition,
    capacity_failure: ?CapacityFailureDefinition = null,
    execution: union(enum) {
        controller: struct {
            activities: [@import("port-declarations").max_activities]?struct { endpoints: u64, execute: abi.PortControllerFn } = @splat(null),
            pub fn activityCount(self: @This()) u32 {
                var count: u32 = 0;
                for (self.activities) |entry| if (entry != null) {
                    count += 1;
                };
                return count;
            }
        },
        cooperative: struct {
            initialize: abi.CooperativeFn,
            execute: abi.CooperativeOperationFn,
            retire_operation: abi.CooperativeFn,
            retire: abi.CooperativeFn,
        },
    },
};
const PortDefinitions = [abi.max_port_definitions]?PortDefinition;

fn endpointCapability(binding: abi.PortBinding) EndpointDefinition {
    return .{
        .resource = binding.resource,
        .id = @intCast(binding.endpoint),
        .transport = switch (binding.transport) {
            .bytes => .bytes,
            .messages => .messages,
            _ => unreachable,
        },
        .direction = switch (binding.direction) {
            .input => .input,
            .output => .output,
            _ => unreachable,
        },
        .owner = switch (binding.owner) {
            .resource => .resource,
            .exchange => .exchange,
            _ => unreachable,
        },
    };
}
fn portCapability(allocator: std.mem.Allocator, binding: abi.PortBinding) ValidateError!PortCapability {
    return switch (binding.kind) {
        .factory => .{ .factory = binding.resource },
        .operation => choices: {
            const records = try RecordArray(abi.OperationBinding).init(binding.operations_ptr orelse return error.InvalidPortDefinition, binding.operation_count, binding.operation_record_size);
            const owned = try allocator.alloc(OperationChoice, binding.operation_count);
            errdefer allocator.free(owned);
            for (owned, 0..) |*choice, index| {
                const record = try records.read(index);
                choice.* = .{ .resource = record.resource, .code = record.operation, .lane = record.lane, .endpoints = record.endpoints, .mode = switch (record.mode) {
                    .ordinary => .ordinary,
                    .finalizer => .finalizer,
                    _ => unreachable,
                } };
            }
            break :choices .{ .operation = owned };
        },
        .endpoint => .{ .endpoint = endpointCapability(binding) },
        else => unreachable,
    };
}
fn retireDefinition(allocator: std.mem.Allocator, releases: *heap.ReleaseDomain, definition: ValidatedDefinition) void {
    releases.releaseHeader(env.documentationHeader(definition.doc));
    definition.effect.retire(releases);
    switch (definition.body) {
        .call => {},
        .port => |port| switch (port) {
            .operation => |choices| allocator.free(choices),
            .factory, .endpoint => {},
        },
    }
}

const DescriptorState = struct {
    host: *const heap.HostCleanup,
    name: intern.ModuleName,
    doc: *env.DocumentationString,
    definitions: []ValidatedDefinition,
    requirements: []abi.CapabilityRequirement,
    invoke: abi.Invoke,
    callback_count: u32,
    ports: PortDefinitions,
    endpoints: []EndpointEntry,
    instance: ?abi.InstanceDefinition,

    fn deinit(self: *DescriptorState) void {
        const allocator = self.host.allocator();
        const releases = heap.hostDomain(self.host);
        releases.releaseHeader(env.documentationHeader(self.doc));
        for (self.definitions) |definition| {
            retireDefinition(allocator, releases, definition);
        }
        allocator.free(self.definitions);
        allocator.free(self.requirements);
        allocator.free(self.endpoints);
        allocator.destroy(self);
    }
};

/// A native module's descriptor after validation. Only `ValidateCursor` can
/// construct one, and `deinit` releases its contents through the
/// `HostCleanup` that it was created with.
pub const ValidatedDescriptor = opaque {
    fn state(self: *const ValidatedDescriptor) *const DescriptorState {
        return @ptrCast(@alignCast(self));
    }

    pub fn deinit(self: *ValidatedDescriptor) void {
        const mutable: *DescriptorState = @ptrCast(@alignCast(self));
        mutable.deinit();
    }

    pub fn name(self: *const ValidatedDescriptor) intern.ModuleName {
        return self.state().name;
    }

    pub fn documentation(self: *const ValidatedDescriptor) *env.DocumentationString {
        return self.state().doc;
    }

    pub fn definitions(self: *const ValidatedDescriptor) []const ValidatedDefinition {
        return self.state().definitions;
    }

    pub fn requirements(self: *const ValidatedDescriptor) []const abi.CapabilityRequirement {
        return self.state().requirements;
    }

    pub fn invoke(self: *const ValidatedDescriptor) abi.Invoke {
        return self.state().invoke;
    }

    pub fn instance(self: *const ValidatedDescriptor) ?abi.InstanceDefinition {
        return self.state().instance;
    }

    pub fn port(self: *const ValidatedDescriptor, index: u32) ?PortDefinition {
        if (index >= self.state().ports.len) return null;
        return self.state().ports[index];
    }

    pub fn endpoint(self: *const ValidatedDescriptor, kind: u32, id: u6, owner: enum { resource, exchange }) ?EndpointDefinition {
        const index = @as(usize, kind) * 64 + id;
        if (index >= self.state().endpoints.len) return null;
        const entry = self.state().endpoints[index];
        return switch (owner) {
            .resource => entry.resource,
            .exchange => entry.exchange,
        };
    }
};

pub const Progress = union(enum) {
    pending,
    complete: *ValidatedDescriptor,
};

const DocumentBuild = struct {
    host: *const heap.HostCleanup,
    state: State,

    const State = union(enum) {
        materialize: storage.TextMaterializer,
        source: value.Value,
        normalize: struct {
            source: value.Value,
            cursor: doc.NormalizeCursor,
        },
        complete: *env.DocumentationString,
        failed,
        consumed,
    };

    fn init(host: *const heap.HostCleanup, source: []const u8) DocumentBuild {
        return .{
            .host = host,
            .state = .{ .materialize = .init(host.allocator(), source) },
        };
    }

    fn deinit(self: *DocumentBuild) void {
        const releases = heap.hostDomain(self.host);
        switch (self.state) {
            .materialize => |*materializer| materializer.retire(releases),
            .source => |source| releases.releaseValue(source),
            .normalize => |*normalizing| {
                normalizing.cursor.retire(releases);
                releases.releaseValue(normalizing.source);
            },
            .complete => |result| releases.releaseHeader(env.documentationHeader(result)),
            .failed, .consumed => {},
        }
        self.* = undefined;
    }

    /// Performs bounded work, and returns the documentation when it is
    /// complete, or null when the work budget runs out first.
    fn advance(self: *DocumentBuild, work: *poll.WorkBudget) ValidateError!?*env.DocumentationString {
        while (true) switch (self.state) {
            .materialize => |*materializer| switch (try materializer.advance(work)) {
                .pending => return null,
                .complete => |document| {
                    materializer.deinit();
                    self.state = .{ .source = document };
                },
            },
            .source => |source| {
                const normalizer = try doc.NormalizeCursor.init(self.host.allocator(), source);
                self.state = .{ .normalize = .{ .source = source, .cursor = normalizer } };
            },
            .normalize => |*normalizing| switch (try normalizing.cursor.advance(work)) {
                .pending => return null,
                .complete => |normalized| {
                    const source = normalizing.source;
                    normalizing.cursor.deinit();
                    heap.hostDomain(self.host).releaseValue(source);
                    if (normalized.list.length() == 0) {
                        heap.hostDomain(self.host).releaseValue(normalized);
                        self.state = .failed;
                        return error.EmptyDocumentation;
                    }
                    const result = env.documentation(normalized.list).?;
                    self.state = .{ .complete = result };
                    return result;
                },
            },
            .complete => |result| return result,
            .failed, .consumed => unreachable,
        };
    }

    fn take(self: *DocumentBuild) *env.DocumentationString {
        return switch (self.state) {
            .complete => |result| moved: {
                self.state = .consumed;
                break :moved result;
            },
            else => unreachable,
        };
    }
};

const EffectBuild = struct {
    host: *const heap.HostCleanup,
    definition: abi.Definition,
    tokens: []value.Value,
    state: State = .{ .inputs = .{} },

    const ElementState = struct {
        index: usize = 0,
        work: union(enum) {
            next,
            inserting: intern.InternInsertionCursor,
        } = .next,
    };
    const State = union(enum) {
        inputs: ElementState,
        separator,
        outputs: ElementState,
        materialize: list.GenericValueMaterializer,
        materialized: value.Value,
        complete: env.ValidatedEffect,
        failed,
        consumed,
    };

    fn init(host: *const heap.HostCleanup, definition: abi.Definition) ValidateError!EffectBuild {
        const count = std.math.add(
            usize,
            @as(usize, definition.input_count),
            @as(usize, definition.output_count),
        ) catch return error.CountOverflow;
        if (definition.input_count > max_effect_elements or definition.output_count > max_effect_elements)
            return error.CountOverflow;
        const token_count = std.math.add(usize, count, 1) catch return error.CountOverflow;
        return .{
            .host = host,
            .definition = definition,
            .tokens = try host.allocator().alloc(value.Value, token_count),
        };
    }

    fn deinit(self: *EffectBuild) void {
        const releases = heap.hostDomain(self.host);
        switch (self.state) {
            .materialize => |*materializer| materializer.retire(releases),
            .materialized => |item| releases.releaseValue(item),
            .complete => |effect| effect.retire(releases),
            .inputs, .separator, .outputs, .failed, .consumed => {},
        }
        self.host.allocator().free(self.tokens);
        self.* = undefined;
    }

    /// Performs bounded work, and returns the effect when it is complete, or
    /// null when the work budget runs out first.
    fn advance(self: *EffectBuild, work: *poll.WorkBudget) ValidateError!?env.ValidatedEffect {
        // The materializer charges the work budget for its own steps, so this
        // loop does not charge it again for them.
        while (self.state == .materialize or work.spend()) switch (self.state) {
            .inputs => |*elements| {
                if (try self.advanceElement(elements, true)) self.state = .separator;
            },
            .separator => {
                self.tokens[self.definition.input_count] = .{ .symbol = .{ .name = try intern.intern("--") } };
                self.state = .{ .outputs = .{} };
            },
            .outputs => |*elements| {
                if (try self.advanceElement(elements, false)) {
                    self.state = .{ .materialize = .init(self.host.allocator(), self.tokens) };
                }
            },
            .materialize => |*materializer| switch (try materializer.advance(work)) {
                .pending => return null,
                .complete => |item| {
                    materializer.deinit();
                    self.state = .{ .materialized = item };
                },
            },
            .materialized => |item| {
                // A native call takes exactly its declared inputs and returns
                // exactly its declared outputs, so an effect that contains a
                // row (`...`) is rejected.
                const parsed = env.ValidatedEffect.parse(item.list) orelse null;
                if (parsed == null or parsed.?.result_depth != .exact) {
                    heap.hostDomain(self.host).releaseValue(item);
                    self.state = .failed;
                    return error.InvalidEffect;
                }
                self.state = .{ .complete = parsed.? };
                return parsed.?;
            },
            .complete => |effect| return effect,
            .failed, .consumed => unreachable,
        };
        return null;
    }

    fn advanceElement(self: *EffectBuild, elements: *ElementState, input: bool) ValidateError!bool {
        const index = elements.index;
        const count = if (input) self.definition.input_count else self.definition.output_count;
        if (index == count) return true;
        const base = if (input) self.definition.inputs_ptr else self.definition.outputs_ptr;
        const stride = if (input) self.definition.input_record_size else self.definition.output_record_size;
        switch (elements.work) {
            .inserting => |*inserter| return switch (try inserter.advance()) {
                .pending => false,
                .complete => |id| complete: {
                    const token_index = if (input)
                        elements.index
                    else
                        @as(usize, self.definition.input_count) + 1 + elements.index;
                    self.tokens[token_index] = .{ .symbol = .{ .name = id } };
                    elements.index += 1;
                    elements.work = .next;
                    break :complete false;
                },
            },
            .next => {
                const records = try RecordArray(abi.EffectSlot).init(base, count, stride);
                const record = try records.read(index);
                try validateRecordSize(record.size, @sizeOf(abi.EffectSlot));
                const bytes = guestUtf8(record.name_ptr, record.name_len, max_word_name_bytes) catch
                    return error.InvalidEffect;
                if (bytes.len == 0) return error.InvalidEffect;
                elements.work = .{ .inserting = intern.insertionCursor(bytes) };
                return false;
            },
        }
    }

    fn take(self: *EffectBuild) env.ValidatedEffect {
        return switch (self.state) {
            .complete => |effect| moved: {
                self.state = .consumed;
                break :moved effect;
            },
            else => unreachable,
        };
    }
};

pub const ValidateCursor = struct {
    host: *const heap.HostCleanup,
    requested: intern.ModuleName,
    descriptor_ptr: *const abi.Descriptor,
    state: State = .header,
    failure_definition: ?u32 = null,

    const Allocated = struct {
        descriptor: abi.Descriptor,
        ports: PortDefinitions,
        requirements: []abi.CapabilityRequirement,
        definitions: []ValidatedDefinition,
        endpoints: []EndpointEntry,
    };
    const ModuleArtifacts = struct {
        descriptor: abi.Descriptor,
        ports: PortDefinitions,
        name: intern.ModuleName,
        doc: *env.DocumentationString,
        requirements: []abi.CapabilityRequirement,
        capability_index: usize = 0,
        definitions: []ValidatedDefinition,
        endpoints: []EndpointEntry,
        definition_index: usize = 0,
        endpoint_masks: [abi.max_port_definitions]u64 = @splat(0),
        resource_endpoint_masks: [abi.max_port_definitions]u64 = @splat(0),
        binding_index: usize = 0,
        activity_index: usize = 0,
    };
    const DefinitionBuild = struct {
        module: ModuleArtifacts,
        definition: abi.Definition,
        name: intern.NamespaceName,
    };
    const State = union(enum) {
        header,
        endpoint_storage: struct { allocated: Allocated, next: usize = 0 },
        module_name: Allocated,
        module_doc: struct {
            allocated: Allocated,
            name: intern.ModuleName,
            builder: DocumentBuild,
        },
        capabilities: ModuleArtifacts,
        definition: ModuleArtifacts,
        definition_doc: struct {
            build: DefinitionBuild,
            builder: DocumentBuild,
        },
        definition_effect_init: struct {
            build: DefinitionBuild,
            doc: *env.DocumentationString,
        },
        definition_effect: struct {
            build: DefinitionBuild,
            doc: *env.DocumentationString,
            builder: EffectBuild,
        },
        finish: ModuleArtifacts,
        complete,
        failed,
    };

    pub fn init(
        host: *const heap.HostCleanup,
        requested: intern.ModuleName,
        descriptor: *const abi.Descriptor,
    ) ValidateCursor {
        return .{ .host = host, .requested = requested, .descriptor_ptr = descriptor };
    }

    pub fn deinit(self: *ValidateCursor) void {
        self.cleanup();
        self.* = undefined;
    }

    pub fn failingDefinition(self: *const ValidateCursor) ?u32 {
        return self.failure_definition;
    }

    pub fn advance(self: *ValidateCursor, work: *poll.WorkBudget) ValidateError!Progress {
        std.debug.assert(self.state != .complete and self.state != .failed);
        // The documentation and effect builders charge the work budget for
        // their own steps, so this loop does not charge it for those states.
        while (switch (self.state) {
            .module_doc, .definition_doc, .definition_effect => true,
            else => work.spend(),
        }) switch (self.state) {
            .header => self.validateHeader() catch |err| return self.reject(err, null),
            .endpoint_storage => |*storage_state| {
                if (storage_state.next == storage_state.allocated.endpoints.len) {
                    const allocated = storage_state.allocated;
                    self.state = .{ .module_name = allocated };
                } else {
                    storage_state.allocated.endpoints[storage_state.next] = .{};
                    storage_state.next += 1;
                }
            },
            .module_name => |allocated| self.validateModuleName(allocated) catch |err|
                return self.reject(err, null),
            .module_doc => |*module_doc| {
                const completed = module_doc.builder.advance(work) catch |err|
                    return self.reject(err, null);
                if (completed == null) return .pending;
                const allocated = module_doc.allocated;
                const name = module_doc.name;
                const document = module_doc.builder.take();
                module_doc.builder.deinit();
                self.state = .{ .capabilities = .{
                    .descriptor = allocated.descriptor,
                    .ports = allocated.ports,
                    .name = name,
                    .doc = document,
                    .requirements = allocated.requirements,
                    .definitions = allocated.definitions,
                    .endpoints = allocated.endpoints,
                } };
            },
            .capabilities => |*module| self.validateCapability(module) catch |err|
                return self.reject(err, null),
            .definition => |*module| self.prepareDefinition(module) catch |err|
                return self.reject(err, @intCast(module.definition_index)),
            .definition_doc => |*definition_doc| {
                const definition_index = definition_doc.build.module.definition_index;
                const completed = definition_doc.builder.advance(work) catch |err|
                    return self.reject(err, @intCast(definition_index));
                if (completed == null) return .pending;
                const build = definition_doc.build;
                const document = definition_doc.builder.take();
                definition_doc.builder.deinit();
                self.state = .{ .definition_effect_init = .{
                    .build = build,
                    .doc = document,
                } };
            },
            .definition_effect_init => |initializing| {
                const builder = EffectBuild.init(self.host, initializing.build.definition) catch |err|
                    return self.reject(err, @intCast(initializing.build.module.definition_index));
                self.state = .{ .definition_effect = .{
                    .build = initializing.build,
                    .doc = initializing.doc,
                    .builder = builder,
                } };
            },
            .definition_effect => |*definition_effect| {
                const definition_index = definition_effect.build.module.definition_index;
                const completed = definition_effect.builder.advance(work) catch |err|
                    return self.reject(err, @intCast(definition_index));
                if (completed == null) return .pending;
                var module = definition_effect.build.module;
                const definition = definition_effect.build.definition;
                const name = definition_effect.build.name;
                const document = definition_effect.doc;
                const body: @FieldType(ValidatedDefinition, "body") = if (definition.binding.kind == .call) .{ .call = .{
                    .callback_index = definition.callback_index,
                    .continuation_size = definition.continuation_size,
                    .continuation_alignment = definition.continuation_alignment,
                    .init_continuation = definition.init_continuation,
                    .deinit_continuation = definition.deinit_continuation,
                } } else .{ .port = portCapability(self.host.allocator(), definition.binding) catch |err| return self.reject(err, @intCast(definition_index)) };
                const effect = definition_effect.builder.take();
                definition_effect.builder.deinit();
                module.definitions[module.definition_index] = .{
                    .name = name,
                    .doc = document,
                    .effect = effect,
                    .body = body,
                };
                module.definition_index += 1;
                self.state = .{ .definition = module };
            },
            .finish => return self.finish() catch |err| self.reject(err, null),
            .complete, .failed => unreachable,
        };
        return .pending;
    }

    fn validateHeader(self: *ValidateCursor) ValidateError!void {
        const declared_size = self.descriptor_ptr.size;
        try validateRecordSize(declared_size, @sizeOf(abi.Descriptor));
        const descriptor = self.descriptor_ptr.*;
        if (descriptor.abi_version != abi.abi_version) return error.AbiVersionMismatch;
        if (descriptor.instance) |instance| {
            try validateRecordSize(instance.size, @sizeOf(abi.InstanceDefinition));
            if (instance.state_size == 0 or instance.state_size > abi.max_port_state_bytes or
                instance.state_alignment == 0 or instance.state_alignment > 64 or
                !std.math.isPowerOfTwo(instance.state_alignment)) return error.InvalidInstanceDefinition;
        }
        if (descriptor.definition_count > max_definitions or
            descriptor.capability_count > max_capabilities)
            return error.CountOverflow;
        _ = try RecordArray(abi.Definition).init(
            descriptor.definitions_ptr,
            descriptor.definition_count,
            descriptor.definition_record_size,
        );
        _ = try RecordArray(abi.CapabilityRequirement).init(
            descriptor.capabilities_ptr,
            descriptor.capability_count,
            descriptor.capability_record_size,
        );
        if (descriptor.invoke == null)
            return error.MissingInvoke;
        if (descriptor.port_count > abi.max_port_definitions) return error.CountOverflow;
        try validateRecordSize(descriptor.port_record_size, @sizeOf(abi.PortDefinition));
        var ports: PortDefinitions = @splat(null);
        if (descriptor.port_count != 0) {
            const records = try RecordArray(abi.PortDefinition).init(
                descriptor.ports_ptr orelse return error.InvalidPortDefinition,
                descriptor.port_count,
                descriptor.port_record_size,
            );
            for (0..descriptor.port_count) |index| {
                var port = try records.read(index);
                if (port.state_size == 0 or port.state_size > abi.max_port_state_bytes or
                    port.state_alignment == 0 or port.state_alignment > 64 or
                    !std.math.isPowerOfTwo(port.state_alignment) or
                    port.identity == null or port.init_state == null or
                    port.lane_count == 0 or port.lane_count > abi.max_port_lanes) return error.InvalidPortDefinition;
                const capacity_failure: ?CapacityFailureDefinition = if (port.capacity_failure) |failure| blk: {
                    try validateRecordSize(failure.size, @sizeOf(abi.CapacityFailureDefinition));
                    if (failure.state_size == 0 or failure.state_size > abi.max_port_state_bytes or
                        failure.state_alignment == 0 or failure.state_alignment > 64 or !std.math.isPowerOfTwo(failure.state_alignment)) return error.InvalidPortDefinition;
                    break :blk .{
                        .state_size = failure.state_size,
                        .init_state = failure.init_state orelse return error.InvalidPortDefinition,
                        .step = failure.step orelse return error.InvalidPortDefinition,
                        .retire = failure.retire orelse return error.InvalidPortDefinition,
                    };
                } else null;
                port.capacity_failure = null;
                const execution: @FieldType(PortDefinition, "execution") = switch (port.execution) {
                    .controller => blk: {
                        if (port.initialize == null or port.execute == null or port.cancel == null or port.cleanup == null or port.cooperative != null)
                            return error.InvalidPortDefinition;
                        switch (port.cancellation) {
                            .close_resource => if (port.cancel_operation != null) return error.InvalidPortDefinition,
                            .acknowledge => if (port.cancel_operation == null) return error.InvalidPortDefinition,
                            _ => return error.InvalidPortDefinition,
                        }
                        var controller: @FieldType(@FieldType(PortDefinition, "execution"), "controller") = .{};
                        if (port.activity_count > @import("port-declarations").max_activities) return error.InvalidPortDefinition;
                        if (port.activity_count != 0) {
                            const activities = try RecordArray(abi.ActivityDefinition).init(port.activities_ptr orelse return error.InvalidPortDefinition, port.activity_count, port.activity_record_size);
                            var owned_endpoints: u64 = 0;
                            for (0..port.activity_count) |activity_index| {
                                const activity = try activities.read(activity_index);
                                try validateRecordSize(activity.size, @sizeOf(abi.ActivityDefinition));
                                if (activity.endpoints & owned_endpoints != 0) return error.InvalidPortDefinition;
                                owned_endpoints |= activity.endpoints;
                                controller.activities[activity_index] = .{ .endpoints = activity.endpoints, .execute = activity.execute orelse return error.InvalidPortDefinition };
                            }
                        } else if (port.activities_ptr != null) return error.InvalidPortDefinition;
                        break :blk .{ .controller = controller };
                    },
                    .cooperative => blk: {
                        if (port.initialize != null or port.execute != null or port.cancel != null or port.cleanup != null or
                            port.cancel_operation != null or port.shutdown != null or port.activity_count != 0 or port.activities_ptr != null or port.lane_count != 1 or port.cancellation != .acknowledge)
                            return error.InvalidPortDefinition;
                        const callbacks = port.cooperative orelse return error.InvalidPortDefinition;
                        try validateRecordSize(callbacks.size, @sizeOf(abi.CooperativeDefinition));
                        break :blk .{ .cooperative = .{
                            .initialize = callbacks.initialize orelse return error.InvalidPortDefinition,
                            .execute = callbacks.execute orelse return error.InvalidPortDefinition,
                            .retire_operation = callbacks.retire_operation orelse return error.InvalidPortDefinition,
                            .retire = callbacks.retire orelse return error.InvalidPortDefinition,
                        } };
                    },
                    _ => return error.InvalidPortDefinition,
                };
                const name = try guestUtf8(port.name_ptr, port.name_len, max_word_name_bytes);
                const symbol = intern.internNamespace(name) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.InvalidName => error.InvalidName,
                };
                const owned_name = intern.get(intern.namespaceId(symbol));
                for (ports[0..index]) |prior| {
                    if (prior.?.wire.identity == port.identity) return error.InvalidPortDefinition;
                    if (std.mem.eql(u8, prior.?.wire.name_ptr[0..prior.?.wire.name_len], owned_name)) return error.DuplicateDefinition;
                }
                port.name_ptr = owned_name.ptr;
                ports[index] = .{ .wire = port, .execution = execution, .capacity_failure = capacity_failure };
            }
        }
        const requirements = try self.host.allocator().alloc(
            abi.CapabilityRequirement,
            descriptor.capability_count,
        );
        errdefer self.host.allocator().free(requirements);
        const definitions = try self.host.allocator().alloc(
            ValidatedDefinition,
            descriptor.definition_count,
        );
        errdefer self.host.allocator().free(definitions);
        const endpoints = try self.host.allocator().alloc(EndpointEntry, @as(usize, descriptor.port_count) * 64);
        self.state = .{ .endpoint_storage = .{ .allocated = .{
            .descriptor = descriptor,
            .ports = ports,
            .requirements = requirements,
            .definitions = definitions,
            .endpoints = endpoints,
        } } };
    }

    fn validateModuleName(self: *ValidateCursor, allocated: Allocated) ValidateError!void {
        const bytes = try guestUtf8(
            allocated.descriptor.module_name_ptr,
            allocated.descriptor.module_name_len,
            max_module_name_bytes,
        );
        const name = intern.internModuleName(bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidName => return error.InvalidName,
        };
        if (name != self.requested) return error.ModuleNameMismatch;
        const document = try guestUtf8(
            allocated.descriptor.module_doc_ptr,
            allocated.descriptor.module_doc_len,
            max_document_bytes,
        );
        self.state = .{ .module_doc = .{
            .allocated = allocated,
            .name = name,
            .builder = .init(self.host, document),
        } };
    }

    fn validateCapability(self: *ValidateCursor, module: *ModuleArtifacts) ValidateError!void {
        if (module.capability_index == module.descriptor.capability_count) {
            if (module.descriptor.port_count != 0 and !hasCapability(module, .ports)) return error.InvalidPortDefinition;
            const moved = module.*;
            self.state = .{ .definition = moved };
            return;
        }
        const records = try RecordArray(abi.CapabilityRequirement).init(
            module.descriptor.capabilities_ptr,
            module.descriptor.capability_count,
            module.descriptor.capability_record_size,
        );
        const requirement = try records.read(module.capability_index);
        try validateRecordSize(requirement.size, @sizeOf(abi.CapabilityRequirement));
        switch (@as(abi.CapabilityId, @fromBackingInt(@intCast(requirement.id)))) {
            .call, .build_values, .reschedule, .ports => {},
            _ => return error.UnsupportedCapabilityId,
        }
        module.requirements[module.capability_index] = requirement;
        module.capability_index += 1;
    }

    fn prepareDefinition(self: *ValidateCursor, module: *ModuleArtifacts) ValidateError!void {
        if (module.definition_index == module.descriptor.definition_count) {
            if (module.binding_index < module.definitions.len) {
                switch (module.definitions[module.binding_index].body) {
                    .call => {},
                    .port => |binding| switch (binding) {
                        .operation => |choices| for (choices) |operation| {
                            if (operation.endpoints & ~module.endpoint_masks[operation.resource] != 0) return error.InvalidPortDefinition;
                        },
                        .factory, .endpoint => {},
                    },
                }
                module.binding_index += 1;
                return;
            }
            if (module.activity_index < module.descriptor.port_count) {
                const index = module.activity_index;
                if (module.ports[index].?.execution == .controller) {
                    for (module.ports[index].?.execution.controller.activities) |maybe_activity| if (maybe_activity) |activity| {
                        if (activity.endpoints & ~module.resource_endpoint_masks[index] != 0) return error.InvalidPortDefinition;
                        for (0..64) |endpoint_index| {
                            if (activity.endpoints & (@as(u64, 1) << @as(u6, @intCast(endpoint_index))) == 0) continue;
                            if (module.endpoints[index * 64 + endpoint_index].resource.?.transport != .bytes) return error.InvalidPortDefinition;
                        }
                    };
                }
                module.activity_index += 1;
                return;
            }
            const moved = module.*;
            self.state = .{ .finish = moved };
            return;
        }
        const records = try RecordArray(abi.Definition).init(
            module.descriptor.definitions_ptr,
            module.descriptor.definition_count,
            module.descriptor.definition_record_size,
        );
        const definition = try records.read(module.definition_index);
        try validateRecordSize(definition.size, @sizeOf(abi.Definition));
        if (definition.binding.kind == .call and definition.callback_index >= module.descriptor.callback_count)
            return error.CallbackIndexOutOfRange;
        try validatePortBinding(module, definition);
        const has_continuation = definition.continuation_size != 0 or
            definition.continuation_alignment != 0 or
            definition.init_continuation != null or definition.deinit_continuation != null;
        if (has_continuation) {
            if (definition.continuation_size == 0 or
                definition.continuation_size > abi.max_continuation_state_bytes or
                definition.continuation_alignment == 0 or
                definition.continuation_alignment > abi.max_continuation_alignment or
                !std.math.isPowerOfTwo(definition.continuation_alignment) or
                definition.init_continuation == null or definition.deinit_continuation == null or
                !hasCapability(module, .reschedule))
                return error.InvalidContinuation;
        }
        _ = try RecordArray(abi.EffectSlot).init(
            definition.inputs_ptr,
            definition.input_count,
            definition.input_record_size,
        );
        _ = try RecordArray(abi.EffectSlot).init(
            definition.outputs_ptr,
            definition.output_count,
            definition.output_record_size,
        );
        const name_bytes = try guestUtf8(definition.name_ptr, definition.name_len, max_word_name_bytes);
        const name = intern.internNamespace(name_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidName => return error.InvalidName,
        };
        for (module.definitions[0..module.definition_index]) |prior|
            if (prior.name == name) return error.DuplicateDefinition;
        const document = try guestUtf8(definition.doc_ptr, definition.doc_len, max_document_bytes);
        const moved = module.*;
        self.state = .{ .definition_doc = .{
            .build = .{ .module = moved, .definition = definition, .name = name },
            .builder = .init(self.host, document),
        } };
    }

    fn hasCapability(module: *const ModuleArtifacts, id: abi.CapabilityId) bool {
        for (module.requirements[0..module.capability_index]) |requirement|
            if (requirement.id == @backingInt(id)) return true;
        return false;
    }

    fn validatePortBinding(module: *ModuleArtifacts, definition: abi.Definition) ValidateError!void {
        const binding = definition.binding;
        switch (binding.kind) {
            .call => return,
            .factory, .operation, .endpoint => {},
            _ => return error.InvalidPortDefinition,
        }
        if (!hasCapability(module, .ports) or (binding.kind != .operation and binding.resource >= module.descriptor.port_count) or
            definition.input_count != 0 or definition.output_count != 1 or
            definition.continuation_size != 0 or definition.continuation_alignment != 0 or
            definition.init_continuation != null or definition.deinit_continuation != null)
            return error.InvalidPortDefinition;
        switch (binding.kind) {
            .factory => {},
            .operation => {
                if (binding.operation_count == 0 or binding.operation_count > abi.max_port_definitions) return error.InvalidPortDefinition;
                const records = try RecordArray(abi.OperationBinding).init(binding.operations_ptr orelse return error.InvalidPortDefinition, binding.operation_count, binding.operation_record_size);
                var seen: u64 = 0;
                for (0..binding.operation_count) |index| {
                    const operation = try records.read(index);
                    try validateRecordSize(operation.size, @sizeOf(abi.OperationBinding));
                    if (operation.resource >= module.descriptor.port_count) return error.InvalidPortDefinition;
                    const bit = @as(u64, 1) << @as(u6, @intCast(operation.resource));
                    if (seen & bit != 0) return error.InvalidPortDefinition;
                    seen |= bit;
                    if (operation.lane >= module.ports[operation.resource].?.wire.lane_count) return error.InvalidPortDefinition;
                    switch (operation.mode) {
                        .ordinary => {},
                        .finalizer => if (module.ports[operation.resource].?.execution != .cooperative) return error.InvalidPortDefinition,
                        _ => return error.InvalidPortDefinition,
                    }
                }
            },
            .endpoint => {
                if (module.ports[binding.resource].?.execution != .controller) return error.InvalidPortDefinition;
                if (binding.endpoint >= 64) return error.InvalidPortDefinition;
                switch (binding.transport) {
                    .bytes, .messages => {},
                    _ => return error.InvalidPortDefinition,
                }
                switch (binding.direction) {
                    .input, .output => {},
                    _ => return error.InvalidPortDefinition,
                }
                const mask = switch (binding.owner) {
                    .resource => &module.resource_endpoint_masks[binding.resource],
                    .exchange => &module.endpoint_masks[binding.resource],
                    _ => return error.InvalidPortDefinition,
                };
                const bit = @as(u64, 1) << @as(u6, @intCast(binding.endpoint));
                if (mask.* & bit != 0) return error.DuplicateDefinition;
                mask.* |= bit;
                const endpoint_value = endpointCapability(binding);
                const entry = &module.endpoints[@as(usize, binding.resource) * 64 + binding.endpoint];
                switch (endpoint_value.owner) {
                    .resource => entry.resource = endpoint_value,
                    .exchange => entry.exchange = endpoint_value,
                }
            },
            .call => unreachable,
            _ => unreachable,
        }
    }

    fn finish(self: *ValidateCursor) ValidateError!Progress {
        const module = self.state.finish;
        const invoke = module.descriptor.invoke orelse return error.MissingInvoke;
        const state = try self.host.allocator().create(DescriptorState);
        state.* = .{
            .host = self.host,
            .name = module.name,
            .doc = module.doc,
            .definitions = module.definitions,
            .requirements = module.requirements,
            .invoke = invoke,
            .callback_count = module.descriptor.callback_count,
            .ports = module.ports,
            .endpoints = module.endpoints,
            .instance = if (module.descriptor.instance) |instance| instance.* else null,
        };
        self.state = .complete;
        return .{ .complete = @ptrCast(state) };
    }

    fn reject(self: *ValidateCursor, err: ValidateError, definition: ?u32) ValidateError {
        self.failure_definition = definition;
        self.cleanup();
        self.state = .failed;
        return err;
    }

    fn cleanup(self: *ValidateCursor) void {
        const releases = heap.hostDomain(self.host);
        switch (self.state) {
            .header, .complete, .failed => {},
            .endpoint_storage => |*initializing| self.cleanupAllocated(&initializing.allocated),
            .module_name => |*allocated| self.cleanupAllocated(allocated),
            .module_doc => |*module_doc| {
                module_doc.builder.deinit();
                self.cleanupAllocated(&module_doc.allocated);
            },
            .capabilities => |*module| self.cleanupModule(module, releases),
            .definition => |*module| self.cleanupModule(module, releases),
            .definition_doc => |*definition_doc| {
                definition_doc.builder.deinit();
                self.cleanupModule(&definition_doc.build.module, releases);
            },
            .definition_effect_init => |*initializing| {
                releases.releaseHeader(env.documentationHeader(initializing.doc));
                self.cleanupModule(&initializing.build.module, releases);
            },
            .definition_effect => |*definition_effect| {
                definition_effect.builder.deinit();
                releases.releaseHeader(env.documentationHeader(definition_effect.doc));
                self.cleanupModule(&definition_effect.build.module, releases);
            },
            .finish => |*module| self.cleanupModule(module, releases),
        }
    }

    fn cleanupAllocated(self: *ValidateCursor, allocated: *Allocated) void {
        self.host.allocator().free(allocated.endpoints);
        self.host.allocator().free(allocated.definitions);
        self.host.allocator().free(allocated.requirements);
    }

    fn cleanupModule(
        self: *ValidateCursor,
        module: *ModuleArtifacts,
        releases: *heap.ReleaseDomain,
    ) void {
        releases.releaseHeader(env.documentationHeader(module.doc));
        self.host.allocator().free(module.endpoints);
        for (module.definitions[0..module.definition_index]) |definition| {
            retireDefinition(self.host.allocator(), releases, definition);
        }
        self.host.allocator().free(module.definitions);
        self.host.allocator().free(module.requirements);
    }
};

fn validateRecordSize(size: u32, expected: u32) ValidateError!void {
    if (size != expected) return error.RecordSizeMismatch;
}

/// Returns text that a native module passed to the host, after checking it.
/// Every piece of module text enters the host through this function. The caller
/// chooses only the maximum length. This function checks the pointer for null,
/// checks that the length fits in `usize`, and checks that the bytes are valid
/// UTF-8.
pub fn guestUtf8(
    pointer: ?[*]const u8,
    length: u64,
    maximum: usize,
) ValidateError![]const u8 {
    const len = std.math.cast(usize, length) orelse return error.CountOverflow;
    if (len > maximum) return error.CountOverflow;
    if (len == 0) return "";
    const bytes = (pointer orelse return error.InvalidUtf8)[0..len];
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return bytes;
}

fn RecordArray(comptime T: type) type {
    return struct {
        pointer: [*]const T,
        count: usize,
        stride: usize,

        fn init(pointer: [*]const T, count_wire: u32, stride_wire: u32) ValidateError!@This() {
            try validateRecordSize(stride_wire, @sizeOf(T));
            if (count_wire == 0) return .{ .pointer = pointer, .count = 0, .stride = @sizeOf(T) };
            if (stride_wire % @alignOf(T) != 0 or @intFromPtr(pointer) % @alignOf(T) != 0)
                return error.RecordAlignmentMismatch;
            const count: usize = count_wire;
            const stride: usize = stride_wire;
            const last_offset = std.math.mul(usize, count - 1, stride) catch
                return error.CountOverflow;
            _ = std.math.add(usize, last_offset, @sizeOf(T)) catch return error.CountOverflow;
            return .{ .pointer = pointer, .count = count, .stride = stride };
        }

        fn read(self: @This(), index: usize) ValidateError!T {
            if (index >= self.count) return error.CountOverflow;
            const offset = std.math.mul(usize, self.stride, index) catch
                return error.CountOverflow;
            const address = std.math.add(usize, @intFromPtr(self.pointer), offset) catch
                return error.CountOverflow;
            const record: *const T = @ptrFromInt(address);
            const declared_size = record.size;
            try validateRecordSize(declared_size, @sizeOf(T));
            return record.*;
        }
    };
}

pub fn mapErrorKind(kind: abi.ErrorKindWire) ?machine.ErrorKind {
    return switch (kind) {
        .type => .type,
        .shape => .shape,
        .conform => .conform,
        .overflow => .overflow,
        .contract => .contract,
        .domain => .domain,
        .parse => .parse,
        .io => .io,
        .user => .user,
        _ => null,
    };
}

comptime {
    const info = @typeInfo(abi.ErrorKindWire).@"enum";
    for (info.field_names, info.field_values) |field_name, field_value| {
        const wire: abi.ErrorKindWire = @fromBackingInt(@intCast(field_value));
        if (!std.mem.eql(u8, @tagName(mapErrorKind(wire).?), field_name))
            @compileError("native error-kind mapping no longer matches machine.ErrorKind");
    }
}
