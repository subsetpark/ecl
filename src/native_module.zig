//! Loads native modules. This file owns each module's validated descriptor and
//! its native library (the loaded shared library, or the statically linked
//! descriptor), and it tracks the references that keep each instance alive
//! within a Session.
//!
//! A dynamic `.eclmod` library and a descriptor linked into the binary enter
//! the same `LoadCursor`. They differ only in `LibraryPin`: a linked descriptor
//! has no shared library to open or close. A loaded library stays open for the
//! rest of the Session, so there is no native hot reload.
//!
//! Host configuration is copied, validated, and sorted by module name once, in
//! `Owner.initConfigured`. Instance publication finds a module's configuration
//! by binary search over that immutable array. The lookup selects no library,
//! because the ordinary loader finds the library. No extension-facing operation
//! accepts a module name, so an extension can read only its own configuration.
//!
//! The owner moves through three phases, each a distinct type, so that worker
//! code cannot run a later phase early:
//!
//! 1. `Owner` (open). Workers load modules and call native words through
//!    `Loader`.
//! 2. `ClosingOwner`, created by `Owner.closeCalls`. New loads, calls, and port
//!    creation are refused while the Session joins its tasks and resources and
//!    drains retirement.
//! 3. `SettledOwner`, created by `ClosingOwner.settle`. Settling destroys the
//!    port owners, which joins their controllers, drains the release domain,
//!    and then destroys the descriptor and closes the library of every
//!    retired instance. The Session calls it after every other pin holder has
//!    been released.
//!
//! An instance outlives every allocation charged to its native-memory account:
//!
//! 1. What the structure holds. `InstanceState` holds the reference count of
//!    pins, and the bytes in use and the limit, under `memory_mutex`.
//! 2. Who writes it and who reads it. Native definitions, exported
//!    capabilities, call transactions, and native resource and operation
//!    records hold pins. Extension code allocates through the instance's
//!    `abi.NativeMemory` from scheduler workers and controllers.
//! 3. Why the invariant holds.
//!    1. A holder takes its pin before its first allocation;
//!       `ModuleInstance.retainCall` refuses once the owner is closing.
//!    2. A holder frees what it charged before it releases its pin.
//!    3. Releasing the last pin only queues the instance in the release
//!       domain. `InstanceState.advanceRetirement` runs the extension's
//!       `retire` callback in bounded steps, and `allocateNative` and
//!       `resizeNative` fail once the count is zero, so retirement admits no
//!       new allocation.
//!    4. Only `ClosingOwner.settle` destroys the descriptor and closes the
//!       library, and it does so only for instances that have finished
//!       retirement, after it has drained the release domain.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("native-abi");
const native_port = @import("native_port.zig");
const descriptor_api = @import("native_descriptor.zig");
const heap = @import("heap.zig");
const intern = @import("intern.zig");
const poll = @import("poll.zig");

const supported_platform = builtin.os.tag == .macos or
    (builtin.os.tag == .linux and builtin.link_libc and
        !(builtin.abi == .musl and builtin.link_mode == .static));

/// The configuration of a dynamically loaded module, which only the host can
/// set: its startup bytes and its limits. `Owner.initConfigured` copies the
/// input strings. Neither the arguments of an ECL factory nor an extension's
/// callbacks can choose these settings.
pub const Configuration = struct {
    name: []const u8,
    bytes: []const u8 = "",
    memory_limit: usize = 64 * 1024 * 1024,
    port_limits: ?native_port.Limits = null,
};
const OwnedConfiguration = struct {
    name: intern.ModuleName,
    bytes: []u8,
    memory_limit: usize,
    port_limits: ?native_port.Limits,
};

pub const LoadFailure = struct {
    bytes: [512]u8 = @splat(0),
    len: usize = 0,

    pub fn text(self: *const LoadFailure) []const u8 {
        return self.bytes[0..self.len];
    }

    fn init(comptime format: []const u8, args: anytype) LoadFailure {
        var result = LoadFailure{};
        const rendered = std.fmt.bufPrint(&result.bytes, format, args) catch {
            const fallback = "native module load failed (diagnostic too long)";
            @memcpy(result.bytes[0..fallback.len], fallback);
            result.len = fallback.len;
            return result;
        };
        result.len = rendered.len;
        return result;
    }
};

pub const StartResult = union(enum) {
    loading: LoadCursor,
    failure: LoadFailure,
};

pub const LoadProgress = union(enum) {
    pending,
    loaded: *ModuleInstance,
    failure: LoadFailure,
};

const LibraryPin = union(enum) {
    dynamic: std.DynLib,
    static,

    fn close(self: *LibraryPin) void {
        switch (self.*) {
            .dynamic => |*library| library.close(),
            .static => {},
        }
    }
};

pub const Loading = union(enum) {
    opened: struct {
        loader: *Loader,
        requested: intern.ModuleName,
        library: LibraryPin,
        entry: abi.EntryFn,
    },
    described: struct {
        loader: *Loader,
        requested: intern.ModuleName,
        library: LibraryPin,
        descriptor: *const abi.Descriptor,
    },
    validated: struct {
        loader: *Loader,
        library: LibraryPin,
        descriptor: *descriptor_api.ValidatedDescriptor,
    },
    initialized: struct {
        loader: *Loader,
        library: LibraryPin,
        descriptor: *descriptor_api.ValidatedDescriptor,
    },
    published: *ModuleInstance,
};

/// A cursor that loads one module. It owns the opened native library and the
/// validator that is copying the library's descriptor. One call to `advance`
/// performs at most as much work as the caller's work budget allows. The
/// cursor first validates and copies the whole descriptor, then initializes
/// the instance state in bounded steps, and then publishes the module image
/// in one step. A failure in any phase publishes nothing.
pub const LoadCursor = struct {
    loader: *Loader,
    state: State,

    const State = union(enum) {
        validating: struct {
            library: LibraryPin,
            validator: descriptor_api.ValidateCursor,
        },
        initializing: *ModuleInstance,
        complete,
    };

    fn init(
        loader: *Loader,
        requested: intern.ModuleName,
        library: LibraryPin,
        descriptor: *const abi.Descriptor,
    ) LoadCursor {
        return .{
            .loader = loader,
            .state = .{ .validating = .{
                .library = library,
                .validator = descriptor_api.ValidateCursor.init(
                    loader.state().host,
                    requested,
                    descriptor,
                ),
            } },
        };
    }

    pub fn deinit(self: *LoadCursor) void {
        switch (self.state) {
            .validating => |*validating| {
                validating.validator.deinit();
                validating.library.close();
            },
            .initializing => |instance| instance.releasePin(),
            .complete => {},
        }
        self.state = .complete;
    }

    pub fn advance(self: *LoadCursor, work: *poll.WorkBudget) error{OutOfMemory}!LoadProgress {
        std.debug.assert(self.state != .complete);
        if (self.state == .initializing) {
            const instance = self.state.initializing;
            const state = instance.mutableState();
            const lifecycle = switch (state.lifecycle) {
                .stateless => {
                    self.state = .complete;
                    return .{ .loaded = instance };
                },
                .initializing => |lifecycle| lifecycle,
                .initialized => unreachable,
            };
            const table = state.instanceTable();
            // The extension does not report how much work it used, so the
            // whole grant is charged to the caller's work budget before the
            // extension runs.
            const grant = work.take(256);
            if (grant == 0) return .pending;
            switch (lifecycle.definition.initialize(lifecycle.storage.ptr, &table, state, @intCast(grant))) {
                .pending => return .pending,
                .complete => {
                    const completed = state.lifecycle.initializing;
                    state.lifecycle = .{ .initialized = completed };
                    self.state = .complete;
                    return .{ .loaded = instance };
                },
                .out_of_memory => {
                    self.deinit();
                    return error.OutOfMemory;
                },
                .failed, _ => {
                    self.deinit();
                    return .{ .failure = .init("native instance initialization failed", .{}) };
                },
            }
        }
        const validating = &self.state.validating;
        const progress = validating.validator.advance(work) catch |err| switch (err) {
            error.OutOfMemory => {
                self.deinit();
                return error.OutOfMemory;
            },
            else => {
                const failing_definition = validating.validator.failingDefinition();
                const failure: LoadFailure = if (failing_definition) |index|
                    .init(
                        "native descriptor rejected: {s} at definition {d}",
                        .{ @errorName(err), index },
                    )
                else
                    .init("native descriptor rejected: {s}", .{@errorName(err)});
                self.deinit();
                return .{ .failure = failure };
            },
        };
        return switch (progress) {
            .pending => .pending,
            .complete => |descriptor| complete: {
                const library = validating.library;
                self.state = .complete;
                const validated: Loading = .{ .validated = .{
                    .loader = self.loader,
                    .library = library,
                    .descriptor = descriptor,
                } };
                const initialized = initialize(validated);
                const published = publish(initialized) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.InvalidConfiguration => .{ .failure = .init("native resource policy is incompatible with its descriptor", .{}) },
                };
                self.state = .{ .initializing = published.published };
                break :complete .pending;
            },
        };
    }
};

fn initialize(loading: Loading) Loading {
    const validated = loading.validated;
    return .{ .initialized = .{
        .loader = validated.loader,
        .library = validated.library,
        .descriptor = validated.descriptor,
    } };
}

fn publish(loading: Loading) error{ OutOfMemory, InvalidConfiguration }!Loading {
    var initialized = loading.initialized;
    const owner = initialized.loader.owner();
    const state_value = owner.state().host.allocator().create(InstanceState) catch |err| {
        initialized.descriptor.deinit();
        initialized.library.close();
        return err;
    };
    state_value.* = .{
        .host = owner.state().host,
        .owner = owner,
        .library = initialized.library,
        .descriptor = initialized.descriptor,
        .memory = .{ .context = state_value, .allocate = InstanceState.allocateNative, .release = InstanceState.releaseNative },
    };
    errdefer {
        initialized.descriptor.deinit();
        initialized.library.close();
        owner.state().host.allocator().destroy(state_value);
    }
    if (owner.state().configuration(initialized.descriptor.name())) |configuration| {
        state_value.configuration = configuration.bytes;
        state_value.memory_limit = configuration.memory_limit;
        if (configuration.port_limits) |limits| {
            state_value.private_ports = owner.state().ports.initInstance(limits, initialized.descriptor) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidLimits => return error.InvalidConfiguration,
            };
        }
    }
    errdefer if (state_value.private_ports) |ports| ports.deinit();
    if (initialized.descriptor.instance()) |definition| {
        const storage = try state_value.host.allocator().alignedAlloc(u8, .@"64", definition.state_size);
        definition.init_state(storage.ptr);
        state_value.lifecycle = .{ .initializing = .{ .definition = definition, .storage = storage } };
    }
    std.Io.Threaded.mutexLockUncancelable(&owner.state().retired_mutex);
    state_value.next = owner.state().instances;
    owner.state().instances = state_value;
    std.Io.Threaded.mutexUnlock(&owner.state().retired_mutex);
    _ = owner.state().live_instances.fetchAdd(1, .monotonic);
    return .{ .published = @ptrCast(state_value) };
}

const InstanceState = struct {
    host: *const heap.HostCleanup,
    owner: *Owner,
    refs: std.atomic.Value(u32) = .init(1),
    library: LibraryPin,
    descriptor: *descriptor_api.ValidatedDescriptor,
    diagnostic_emitted: std.atomic.Value(bool) = .init(false),
    retired_next: ?*InstanceState = null,
    next: ?*InstanceState = null,
    private_ports: ?*native_port.Owner = null,
    configuration: []const u8 = "",
    memory_limit: usize = 64 * 1024 * 1024,
    memory_used: usize = 0,
    memory_mutex: std.Io.Mutex = .init,
    memory: abi.NativeMemory,
    retirement: heap.ReleaseDomain.Retirement = .{},
    lifecycle: union(enum) {
        stateless,
        initializing: Stateful,
        initialized: Stateful,
    } = .stateless,

    const Stateful = struct {
        definition: abi.InstanceDefinition,
        storage: []align(64) u8,
        endpoint_capacities: [abi.max_port_definitions]?*[64]usize = @splat(null),
    };
    fn portOwner(self: *const InstanceState) *native_port.Owner {
        return self.private_ports orelse self.owner.state().ports;
    }
    fn configureEndpoint(raw: *anyopaque, identity: *const anyopaque, endpoint_id: u32, capacity_wire: u64) callconv(.c) abi.InstanceProgress {
        const self: *InstanceState = @ptrCast(@alignCast(raw));
        const capacity = std.math.cast(usize, capacity_wire) orelse return .failed;
        if (self.refs.load(.acquire) == 0 or endpoint_id >= 64 or capacity == 0 or capacity > self.portOwner().ringCapacityLimit()) return .failed;
        const lifecycle = switch (self.lifecycle) {
            .initializing => |*value| value,
            else => return .failed,
        };
        var kind: u32 = 0;
        while (kind < abi.max_port_definitions) : (kind += 1) {
            const definition = self.descriptor.port(kind) orelse return .failed;
            if (definition.wire.identity != identity) continue;
            const endpoint = self.descriptor.endpoint(kind, @intCast(endpoint_id), .resource) orelse return .failed;
            if (endpoint.transport != .bytes) return .failed;
            const page = lifecycle.endpoint_capacities[kind] orelse allocation: {
                const created = self.host.allocator().create([64]usize) catch return .out_of_memory;
                created.* = @splat(0);
                lifecycle.endpoint_capacities[kind] = created;
                break :allocation created;
            };
            page[endpoint_id] = capacity;
            return .complete;
        }
        return .failed;
    }
    fn instanceTable(self: *InstanceState) abi.InstanceTable {
        return .{ .configuration_ptr = self.configuration.ptr, .configuration_len = self.configuration.len, .memory = &self.memory, .configure_endpoint = configureEndpoint };
    }
    pub fn advanceRetirement(_: *heap.ReleaseDomain, allocator: std.mem.Allocator, self: *InstanceState) bool {
        switch (self.lifecycle) {
            .stateless => {},
            .initializing, .initialized => |lifecycle| {
                const table = self.instanceTable();
                if (!lifecycle.definition.retire(lifecycle.storage.ptr, &table, self, 256)) return false;
                for (lifecycle.endpoint_capacities) |page| if (page) |storage| allocator.destroy(storage);
                allocator.free(lifecycle.storage);
                self.lifecycle = .stateless;
            },
        }
        self.owner.enqueueRetired(self);
        return true;
    }
    fn allocateNative(raw: *anyopaque, size: u64) callconv(.c) ?[*]align(64) u8 {
        const self: *InstanceState = @ptrCast(@alignCast(raw));
        const length = std.math.cast(usize, size) orelse return null;
        if (self.refs.load(.acquire) == 0) return null;
        std.Io.Threaded.mutexLockUncancelable(&self.memory_mutex);
        defer std.Io.Threaded.mutexUnlock(&self.memory_mutex);
        if (length > self.memory_limit - self.memory_used) return null;
        const bytes = self.host.allocator().alignedAlloc(u8, .@"64", length) catch return null;
        self.memory_used += length;
        return bytes.ptr;
    }
    fn resizeNative(self: *InstanceState, bytes: []align(64) u8, length: usize) ?[]align(64) u8 {
        if (self.refs.load(.acquire) == 0) return null;
        std.Io.Threaded.mutexLockUncancelable(&self.memory_mutex);
        defer std.Io.Threaded.mutexUnlock(&self.memory_mutex);
        if (length > bytes.len and length - bytes.len > self.memory_limit - self.memory_used) return null;
        const resized = self.host.allocator().realloc(bytes, length) catch return null;
        self.memory_used = self.memory_used - bytes.len + length;
        return resized;
    }
    fn releaseNative(raw: *anyopaque, bytes: [*]align(64) u8, size: u64) callconv(.c) void {
        const self: *InstanceState = @ptrCast(@alignCast(raw));
        std.Io.Threaded.mutexLockUncancelable(&self.memory_mutex);
        defer std.Io.Threaded.mutexUnlock(&self.memory_mutex);
        self.host.allocator().free(bytes[0..@intCast(size)]);
        self.memory_used -= @intCast(size);
    }
};

/// A reference-counted handle to a loaded module instance: its native library and
/// its validated descriptor. A binding can take and release references, but
/// it cannot reach the loader handle, the allocator, or the release domain.
pub const ModuleInstance = opaque {
    fn state(self: *const ModuleInstance) *const InstanceState {
        return @ptrCast(@alignCast(self));
    }

    fn mutableState(self: *ModuleInstance) *InstanceState {
        return @ptrCast(@alignCast(self));
    }

    pub fn retain(self: *ModuleInstance) void {
        const prior = self.mutableState().refs.fetchAdd(1, .monotonic);
        std.debug.assert(prior != 0 and prior != std.math.maxInt(u32));
    }

    pub fn retainCall(self: *ModuleInstance) bool {
        if (self.mutableState().owner.state().phase.load(.acquire) != .open) return false;
        self.retain();
        if (self.mutableState().owner.state().phase.load(.acquire) == .open) return true;
        self.releasePin();
        return false;
    }

    /// Releases one reference to the instance. Releasing the last reference
    /// only adds the instance to the issuing release domain's queue, which
    /// takes constant time, and the release domain then cleans up its state in
    /// bounded steps. Destroying the descriptor and closing the shared library
    /// require `ClosingOwner.settle`, which only the Session can call.
    pub fn releasePin(self: *ModuleInstance) void {
        const state_value = self.mutableState();
        const prior = state_value.refs.fetchSub(1, .release);
        std.debug.assert(prior != 0);
        if (prior != 1) return;
        _ = state_value.refs.load(.acquire);
        heap.hostDomain(state_value.host).retire(state_value, &state_value.retirement);
    }

    pub fn definition(
        self: *const ModuleInstance,
        index: u32,
    ) *const descriptor_api.ValidatedDefinition {
        return &self.state().descriptor.definitions()[index];
    }

    pub fn invoke(self: *const ModuleInstance) abi.Invoke {
        return self.state().descriptor.invoke();
    }

    pub fn requirements(self: *const ModuleInstance) []const abi.CapabilityRequirement {
        return self.state().descriptor.requirements();
    }

    pub fn hasCapability(self: *const ModuleInstance, id: abi.CapabilityId) bool {
        for (self.requirements()) |requirement|
            if (requirement.id == @backingInt(id)) return true;
        return false;
    }

    /// Returns the host table that this instance receives; the instance
    /// receives no other host functions. An optional operation stays null
    /// unless descriptor validation granted the matching capability.
    pub fn restrictHostTable(self: *const ModuleInstance, full: abi.HostTable) abi.HostTable {
        var result = full;
        if (!self.hasCapability(.build_values)) {
            result.build_list_append = null;
            result.build_list_finish = null;
            result.build_dict_append = null;
            result.build_dict_finish = null;
            result.bulk_build = null;
        }
        if (!self.hasCapability(.reschedule)) {
            result.continuation_state = null;
            result.continuation_scratch = null;
            result.consume = null;
            result.request_yield = null;
            result.list_at = null;
            result.dict_at = null;
            result.read_path = null;
            result.forward_path = null;
            result.read_units = null;
        }
        return result;
    }

    /// Allocates native memory and charges it to this instance's memory limit.
    /// The caller must hold a reference to the instance for the allocation's
    /// whole lifetime, and must free the allocation before it releases that
    /// reference.
    pub fn allocateNative(self: *ModuleInstance, length: usize) ?[]align(64) u8 {
        std.debug.assert(length != 0);
        const bytes = InstanceState.allocateNative(self.mutableState(), length) orelse return null;
        return bytes[0..length];
    }

    pub fn releaseNative(self: *ModuleInstance, bytes: []align(64) u8) void {
        InstanceState.releaseNative(self.mutableState(), bytes.ptr, bytes.len);
    }

    /// Resizes a nonempty native allocation, in place or by moving it, and
    /// keeps the bytes that the old and new lengths have in common. Only growth
    /// is charged to the limit, so shrinking never fails because of the limit.
    /// When the resize is refused, the allocation is unchanged.
    pub fn resizeNative(self: *ModuleInstance, bytes: []align(64) u8, length: usize) ?[]align(64) u8 {
        std.debug.assert(bytes.len != 0 and length != 0);
        return InstanceState.resizeNative(self.mutableState(), bytes, length);
    }

    pub fn name(self: *const ModuleInstance) intern.ModuleName {
        return self.state().descriptor.name();
    }

    pub fn portAccess(self: *const ModuleInstance) *native_port.Access {
        if (self.state().private_ports) |ports| return ports.access();
        return self.state().owner.state().ports.access();
    }

    pub fn endpointCapacity(self: *const ModuleInstance, kind: u32, endpoint: u6) usize {
        const state_value = self.state();
        switch (state_value.lifecycle) {
            .initialized => |lifecycle| if (kind < lifecycle.endpoint_capacities.len) {
                if (lifecycle.endpoint_capacities[kind]) |page| {
                    if (page[endpoint] != 0) return page[endpoint];
                }
            },
            .stateless => {},
            .initializing => unreachable,
        }
        return state_value.portOwner().ringCapacityLimit();
    }
    pub fn instanceState(self: *const ModuleInstance, identity: *const anyopaque) ?*anyopaque {
        return switch (self.state().lifecycle) {
            .stateless => null,
            .initializing, .initialized => |lifecycle| if (lifecycle.definition.identity == identity) lifecycle.storage.ptr else null,
        };
    }

    pub fn validated(self: *const ModuleInstance) *const descriptor_api.ValidatedDescriptor {
        return self.state().descriptor;
    }

    pub fn recordDuration(self: *ModuleInstance, nanoseconds: u64) bool {
        if (nanoseconds < 10 * std.time.ns_per_ms) return false;
        return self.mutableState().diagnostic_emitted.cmpxchgStrong(
            false,
            true,
            .acq_rel,
            .acquire,
        ) == null;
    }
};

const OwnerState = struct {
    ports: *native_port.Owner,
    host: *const heap.HostCleanup,
    phase: std.atomic.Value(OwnerPhase) = .init(.open),
    live_instances: std.atomic.Value(u32) = .init(0),
    retired_mutex: std.Io.Mutex = .init,
    retired_first: ?*InstanceState = null,
    retired_last: ?*InstanceState = null,
    instances: ?*InstanceState = null,
    configurations: []OwnedConfiguration = &.{},
    fn configuration(self: *const OwnerState, name: intern.ModuleName) ?OwnedConfiguration {
        var start: usize = 0;
        var end = self.configurations.len;
        while (start < end) {
            const middle = start + (end - start) / 2;
            const item = self.configurations[middle];
            if (item.name == name) return item;
            if (@backingInt(item.name) < @backingInt(name)) start = middle + 1 else end = middle;
        }
        return null;
    }
};

const OwnerPhase = enum(u8) { open, closing, settled };

/// The Session's native module owner. It creates instances and holds the
/// head of the intrusive list of every instance. Code that runs on a worker
/// can load and adopt instances through `Loader`, but it cannot close the
/// owner or reclaim instances.
pub const Owner = opaque {
    fn state(self: *Owner) *OwnerState {
        return @ptrCast(@alignCast(self));
    }

    pub fn initConfigured(host: *const heap.HostCleanup, limits: native_port.Limits, configurations: []const Configuration) error{ OutOfMemory, InvalidLimits, InvalidConfiguration }!*Owner {
        const owned = try host.allocator().alloc(OwnedConfiguration, configurations.len);
        var copied: usize = 0;
        errdefer {
            for (owned[0..copied]) |configuration| host.allocator().free(configuration.bytes);
            host.allocator().free(owned);
        }
        for (configurations, 0..) |configuration, index| {
            if (configuration.memory_limit == 0) return error.InvalidConfiguration;
            if (configuration.port_limits) |port_limits| try port_limits.validateInstance();
            const name = intern.internModuleName(configuration.name) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidName => error.InvalidConfiguration,
            };
            owned[index] = .{ .name = name, .bytes = try host.allocator().dupe(u8, configuration.bytes), .memory_limit = configuration.memory_limit, .port_limits = configuration.port_limits };
            copied += 1;
        }
        std.mem.sort(OwnedConfiguration, owned, {}, struct {
            fn less(_: void, left: OwnedConfiguration, right: OwnedConfiguration) bool {
                return @backingInt(left.name) < @backingInt(right.name);
            }
        }.less);
        for (owned, 0..) |configuration, index| {
            if (index != 0 and owned[index - 1].name == configuration.name) return error.InvalidConfiguration;
        }
        const state_value = try host.allocator().create(OwnerState);
        errdefer host.allocator().destroy(state_value);
        state_value.* = .{ .host = host, .ports = try native_port.Owner.init(host, limits), .configurations = owned };
        return ownerFromState(state_value);
    }

    /// Returns the loader, which is the only native module capability that
    /// worker fibers receive. The loader can open and validate a native library,
    /// but it cannot settle or destroy this owner.
    pub fn loader(self: *Owner) *Loader {
        return @ptrCast(self);
    }

    /// Closes the owner to new loads and calls, which is the first phase of
    /// Session shutdown. Afterward, no loader can create a new instance while
    /// the scheduler waits for existing transactions to finish.
    pub fn closeCalls(self: *Owner) *ClosingOwner {
        const prior = self.state().phase.cmpxchgStrong(
            .open,
            .closing,
            .acq_rel,
            .acquire,
        );
        std.debug.assert(prior == null);
        self.state().ports.closeCreation();
        return @ptrCast(self);
    }

    fn enqueueRetired(self: *Owner, instance: *InstanceState) void {
        const owner_state = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owner_state.retired_mutex);
        std.debug.assert(instance.retired_next == null);
        if (owner_state.retired_last) |last|
            last.retired_next = instance
        else
            owner_state.retired_first = instance;
        owner_state.retired_last = instance;
        std.Io.Threaded.mutexUnlock(&owner_state.retired_mutex);
    }

    fn popRetired(self: *Owner) ?*InstanceState {
        const owner_state = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owner_state.retired_mutex);
        defer std.Io.Threaded.mutexUnlock(&owner_state.retired_mutex);
        const instance = owner_state.retired_first orelse return null;
        owner_state.retired_first = instance.retired_next;
        if (owner_state.retired_first == null) owner_state.retired_last = null;
        instance.retired_next = null;
        return instance;
    }
};

/// The capability to load native modules, which code on a worker may use. It
/// deliberately has no operation that settles or destroys the owner.
pub const Loader = opaque {
    fn state(self: *Loader) *OwnerState {
        return @ptrCast(@alignCast(self));
    }

    fn owner(self: *Loader) *Owner {
        return @ptrCast(self);
    }

    pub fn startDynamic(
        self: *Loader,
        requested: intern.ModuleName,
        path: []const u8,
    ) error{OutOfMemory}!StartResult {
        if (self.state().phase.load(.acquire) != .open) return .{ .failure = .init(
            "native module loading is closed during Session shutdown",
            .{},
        ) };
        if (comptime !supported_platform) return .{ .failure = .init(
            "native module `{s}` is authoritative but dynamic loading requires the system loader (and a dynamically linked libc host on Linux)",
            .{path},
        ) };
        const terminated = try self.state().host.allocator().dupeSentinel(u8, path, 0);
        defer self.state().host.allocator().free(terminated);
        var library = std.DynLib.openZ(terminated.ptr) catch |err| return .{ .failure = .init(
            "cannot open native module `{s}`: {s}; opening a native library executes arbitrary trusted code before ECL can inspect its descriptor",
            .{ path, @errorName(err) },
        ) };
        const entry = library.lookup(abi.EntryFn, abi.entry_symbol) orelse {
            library.close();
            return .{ .failure = .init(
                "native module `{s}` is missing entry symbol `{s}`",
                .{ path, abi.entry_symbol },
            ) };
        };
        return self.startOpened(.{ .opened = .{
            .loader = self,
            .requested = requested,
            .library = .{ .dynamic = library },
            .entry = entry,
        } });
    }

    pub fn startStatic(
        self: *Loader,
        requested: intern.ModuleName,
        descriptor: *const abi.Descriptor,
    ) StartResult {
        if (self.state().phase.load(.acquire) != .open) return .{ .failure = .init(
            "static native module loading is closed during Session shutdown",
            .{},
        ) };
        return self.startDescribed(.{ .described = .{
            .loader = self,
            .requested = requested,
            .library = .static,
            .descriptor = descriptor,
        } });
    }

    fn startOpened(self: *Loader, loading: Loading) StartResult {
        var opened = loading.opened;
        var entry_result = abi.EntryResult{ .status = .fail };
        opened.entry(&entry_result);
        if (entry_result.size != @sizeOf(abi.EntryResult)) {
            opened.library.close();
            return .{ .failure = .init(
                "native module entry failed: invalid result record size",
                .{},
            ) };
        }
        const accepted = switch (entry_result.status) {
            .descriptor => entry_result.descriptor != null,
            .fail => false,
            _ => false,
        };
        if (!accepted) {
            // The message can point into the shared library's memory, so the
            // diagnostic is copied before the library is closed, because
            // closing it unloads it on some platforms.
            const failure: LoadFailure = if (entry_result.message_ptr) |pointer|
                if (descriptor_api.guestUtf8(
                    pointer,
                    entry_result.message_len,
                    abi.max_error_message_bytes,
                )) |message|
                    .init("native module entry failed: {s}", .{message})
                else |_|
                    .init(
                        "native module entry failed: entry point returned no valid UTF-8 diagnostic",
                        .{},
                    )
            else
                .init("native module entry failed: entry point returned no descriptor", .{});
            opened.library.close();
            return .{ .failure = failure };
        }
        return self.startDescribed(.{ .described = .{
            .loader = opened.loader,
            .requested = opened.requested,
            .library = opened.library,
            .descriptor = entry_result.descriptor.?,
        } });
    }

    fn startDescribed(self: *Loader, loading: Loading) StartResult {
        const described = loading.described;
        return .{ .loading = .init(
            self,
            described.requested,
            described.library,
            described.descriptor,
        ) };
    }
};

/// The owner during Session shutdown. Only `Owner.closeCalls` can create it,
/// and it does so after it has stopped the creation of new calls and
/// instances.
pub const ClosingOwner = opaque {
    fn owner(self: *ClosingOwner) *Owner {
        return @ptrCast(self);
    }

    pub fn settle(self: *ClosingOwner) *SettledOwner {
        const owner_value = self.owner();
        std.debug.assert(owner_value.state().phase.load(.acquire) == .closing);
        var next = owner_value.state().instances;
        while (next) |instance| {
            if (instance.private_ports) |ports| ports.deinit();
            next = instance.next;
        }
        owner_value.state().ports.deinit();
        owner_value.state().host.drain();
        while (owner_value.popRetired()) |instance| {
            const allocator = instance.host.allocator();
            instance.descriptor.deinit();
            instance.library.close();
            allocator.destroy(instance);
            const prior = owner_value.state().live_instances.fetchSub(1, .release);
            std.debug.assert(prior != 0);
        }
        std.debug.assert(owner_value.state().live_instances.load(.acquire) == 0);
        owner_value.state().phase.store(.settled, .release);
        return @ptrCast(self);
    }
};

/// The owner after it has been settled, which only the Session holds. Once
/// this value exists, no instance can be created or retired.
pub const SettledOwner = opaque {
    pub fn deinit(self: *SettledOwner) void {
        const state_value: *OwnerState = @ptrCast(@alignCast(self));
        std.debug.assert(state_value.phase.load(.acquire) == .settled);
        const allocator = state_value.host.allocator();
        for (state_value.configurations) |configuration| allocator.free(configuration.bytes);
        allocator.free(state_value.configurations);
        allocator.destroy(state_value);
    }
};

fn ownerFromState(state_value: *OwnerState) *Owner {
    return @ptrCast(state_value);
}

pub fn capabilityName(id: u32) []const u8 {
    return switch (@as(abi.CapabilityId, @fromBackingInt(@intCast(id)))) {
        .call => "call",
        .build_values => "build-values",
        .reschedule => "reschedule",
        .ports => "ports",
        _ => "unknown",
    };
}
