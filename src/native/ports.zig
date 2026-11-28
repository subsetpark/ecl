//! The SDK's typed declarations of native ports, and the controller
//! interface that a port's handlers use. The host owns every exchange.
const abi = @import("ecl-native-abi");
const capability = @import("capability.zig");

const declarations = @import("port-declarations");
pub const Cancellation = declarations.Cancellation;

const ControllerState = struct { table: *const abi.ControllerTable, context: *anyopaque, input_view: abi.ValueView = .{ .kind = .list } };
pub const ControllerError = declarations.ControllerError;
const ChildDependency = enum { independent, dependent, inherited };

const ResourceLeaseLifetime = enum { initialization, resource };
pub const ResourceLeaseError = error{ Closed, InvalidValue, Failed };
fn acquireInitializationResource(comptime P: type, callback: ?abi.ResourceLeaseFn, context: *anyopaque, path: []const u64, lifetime: ResourceLeaseLifetime) ResourceLeaseError!*P.StateType {
    if (!@hasDecl(P, "ecl_port_marker")) @compileError("ecl-native: resource lease requires a declared Port type");
    if (path.len > abi.max_read_path_depth) return error.InvalidValue;
    var output: ?*anyopaque = null;
    const status = (callback orelse return error.InvalidValue)(context, P.kindIdentity(), path.ptr, @intCast(path.len), switch (lifetime) {
        .initialization => .initialization,
        .resource => .resource,
    }, &output);
    return switch (status) {
        .ok => @ptrCast(@alignCast(output orelse return error.InvalidValue)),
        .closed => error.Closed,
        .failed => error.Failed,
        .invalid, _ => error.InvalidValue,
    };
}

fn childRequest(comptime P: type, dependency: ChildDependency) abi.MessageBuildRequest {
    if (!@hasDecl(P, "ecl_port_marker")) @compileError("ecl-native: child requires a declared Port type");
    return .{
        .action = .child,
        .kind_identity = P.kindIdentity(),
        .count = @backingInt(switch (dependency) {
            .independent => abi.ChildDependency.independent,
            .dependent => abi.ChildDependency.dependent,
            .inherited => abi.ChildDependency.inherited,
        }),
    };
}

fn require(status: abi.ControllerStatus) ControllerError!void {
    return switch (status) {
        .ok => {},
        .cancelled => error.Cancelled,
        .failed => error.Failed,
        .out_of_memory => error.OutOfMemory,
        .eof, .invalid => error.InvalidValue,
        _ => error.InvalidValue,
    };
}

/// Returns the type of a borrowed controller endpoint. The endpoint's issuer,
/// owner, and direction are fixed at compile time. Its opaque context becomes
/// invalid when the invoking controller returns. `Controller.endpoint` checks
/// the issuing resource and the operation's endpoint set before it returns
/// one.
pub fn Endpoint(comptime P: type, comptime endpoint_name: P.Endpoints.Name) type {
    const spec = P.Endpoints.get(endpoint_name);
    const id = P.Endpoints.id(endpoint_name);
    const owner: abi.EndpointOwner = switch (spec.owner) {
        .resource => .resource,
        .exchange => .exchange,
    };
    const Access = struct {
        fn state(raw: *anyopaque) *ControllerState {
            return @ptrCast(@alignCast(raw));
        }
        fn finish(raw: *anyopaque) ControllerError!void {
            const owned = state(raw);
            if (!owned.table.finish_endpoint(owned.context, owner, id)) return error.InvalidValue;
        }
    };
    if (spec.transport == .bytes) {
        return switch (spec.direction) {
            .input => opaque {
                pub fn read(self: *@This(), bytes: []u8) ControllerError!?usize {
                    if (bytes.len == 0) return error.InvalidValue;
                    const owned = Access.state(self);
                    const result = owned.table.read_bytes(owned.context, owner, id, bytes.ptr, @intCast(@min(bytes.len, 64 * 1024)));
                    if (result.status == .eof) return null;
                    try require(result.status);
                    return result.count;
                }
            },
            .output => opaque {
                /// Writes `bytes`. On success, the host has accepted the whole
                /// slice. On failure, the host may have accepted a prefix, so
                /// the caller must not retry the write automatically.
                pub fn write(self: *@This(), bytes: []const u8) ControllerError!void {
                    const owned = Access.state(self);
                    try require(owned.table.write_bytes(owned.context, owner, id, bytes.ptr, bytes.len));
                }
                pub fn finish(self: *@This()) ControllerError!void {
                    try Access.finish(self);
                }
            },
        };
    }
    return switch (spec.direction) {
        .input => opaque {
            /// Appends a reply sender for this endpoint to the current
            /// builder. The sender grants no authority to write output or to
            /// complete the operation.
            pub fn reply(self: *@This()) ControllerError!void {
                const controller: *Controller = @ptrCast(self);
                try controller.builder().apply(.{ .action = .reply_endpoint, .owner = owner, .endpoint = id });
            }
            /// Receives one message into the controller's received slot, and
            /// returns a view of it, or null at end of file. After end of file,
            /// every later call also returns null. While a received message has
            /// not been consumed, another receive fails.
            pub fn receive(self: *@This()) ControllerError!?*const MessageView {
                const owned = Access.state(self);
                const result = owned.table.receive_event(owned.context, owner, id);
                if (result == .eof) return null;
                try require(result);
                const controller: *Controller = @ptrCast(self);
                return controller.received(&.{}) orelse error.InvalidValue;
            }
        },
        .output => opaque {
            /// Sends the controller's completed message. The builder's message
            /// is consumed only on success.
            pub fn send(self: *@This()) ControllerError!void {
                const controller: *Controller = @ptrCast(self);
                const builder = controller.builder();
                try builder.apply(.{ .action = .send, .owner = owner, .endpoint = id });
            }
            /// Forwards the current received message. The message is consumed
            /// only on success.
            pub fn forward(self: *@This()) ControllerError!void {
                const owned = Access.state(self);
                if (!owned.table.forward_message(owned.context, owner, id))
                    return if (owned.table.cancelled(owned.context)) error.Cancelled else error.Failed;
            }
            pub fn finish(self: *@This()) ControllerError!void {
                try Access.finish(self);
            }
        },
    };
}

/// A read-only view of a value, local to the controller. The view and any text
/// it returns stay valid until the next view lookup or until the controller
/// returns. A port value exposes only its kind.
pub const MessageView = opaque {
    fn wire(self: *const MessageView) *const abi.ValueView {
        return @ptrCast(@alignCast(self));
    }
    pub fn kind(self: *const MessageView) abi.ValueKindWire {
        return self.wire().kind;
    }
    pub fn int(self: *const MessageView) ?i64 {
        return if (self.kind() == .int) @bitCast(self.wire().scalar_bits) else null;
    }
    pub fn float(self: *const MessageView) ?f64 {
        return if (self.kind() == .float) @bitCast(self.wire().scalar_bits) else null;
    }
    pub fn char(self: *const MessageView) ?u21 {
        return if (self.kind() == .char) @intCast(self.wire().scalar_bits) else null;
    }
    pub fn symbol(self: *const MessageView) ?[]const u8 {
        if (self.kind() != .symbol) return null;
        return self.wire().bytes_ptr.?[0..@intCast(self.wire().bytes_len)];
    }
    pub fn isString(self: *const MessageView) bool {
        return self.kind() == .list and self.wire().text == .string;
    }
    pub fn length(self: *const MessageView) ?u64 {
        return switch (self.kind()) {
            .list, .dict => self.wire().aggregate_len,
            else => null,
        };
    }
};

/// A stack for constructing a message, local to the controller. The scalar
/// methods push values, and `list` and `dictionary` replace the last values
/// with one aggregate. Each method finishes its bounded host steps before it
/// returns, and never runs ECL code. Input and text passed to a method are
/// used only during that call. When `send` or `result` fails, the builder
/// keeps the finished message. When it succeeds, it consumes the message and
/// leaves the builder empty. When the controller returns, the host discards
/// the builder's contents.
pub const MessageBuilder = opaque {
    fn state(self: *MessageBuilder) *ControllerState {
        return @ptrCast(@alignCast(self));
    }
    fn apply(self: *MessageBuilder, request: abi.MessageBuildRequest) ControllerError!void {
        const owned = self.state();
        return applyBuild(owned.table, owned.context, &request);
    }
    pub fn int(self: *MessageBuilder, item: i64) ControllerError!void {
        return self.apply(.{ .action = .scalar, .scalar = capability.Scalar.int(item).wire });
    }
    pub fn float(self: *MessageBuilder, item: f64) ControllerError!void {
        return self.apply(.{ .action = .scalar, .scalar = capability.Scalar.float(item).wire });
    }
    pub fn char(self: *MessageBuilder, item: u32) ControllerError!void {
        return self.apply(.{ .action = .scalar, .scalar = capability.Scalar.char(item).wire });
    }
    pub fn symbol(self: *MessageBuilder, bytes: []const u8) ControllerError!void {
        return self.apply(.{ .action = .scalar, .scalar = capability.Scalar.symbol(bytes).wire });
    }
    /// Pushes a list of byte integers copied from `source`, which may hold at
    /// most 65536 bytes. The host owns the copy before this function returns.
    /// The message's size limits still apply.
    pub fn byteList(self: *MessageBuilder, source: []const u8) ControllerError!void {
        return self.apply(.{ .action = .bytes, .scalar = .{ .kind = .list, .bytes_ptr = source.ptr, .bytes_len = source.len } });
    }
    pub fn beginSymbol(self: *MessageBuilder, byte_count: usize) ControllerError!void {
        return self.apply(.{ .action = .symbol_start, .scalar = .{ .kind = .int, .bits = byte_count } });
    }
    /// Appends at most 256 bytes to the symbol that `beginSymbol` started. A
    /// UTF-8 sequence may cross a chunk boundary.
    pub fn symbolChunk(self: *MessageBuilder, source: []const u8) ControllerError!void {
        return self.apply(.{ .action = .symbol_chunk, .scalar = capability.Scalar.symbol(source).wire });
    }
    pub fn endSymbol(self: *MessageBuilder) ControllerError!void {
        return self.apply(.{ .action = .symbol_end });
    }
    pub fn input(self: *MessageBuilder, path: []const u64) ControllerError!void {
        if (path.len > abi.max_read_path_depth) return error.InvalidValue;
        return self.apply(.{ .action = .copy_input, .path = path.ptr, .depth = @intCast(path.len) });
    }
    pub fn received(self: *MessageBuilder, path: []const u64) ControllerError!void {
        if (path.len > abi.max_read_path_depth) return error.InvalidValue;
        return self.apply(.{ .action = .copy_received, .path = path.ptr, .depth = @intCast(path.len) });
    }
    /// Replaces the completed configuration at the top of the stack with a new
    /// child resource of port type `P`. On success, this exchange owns the child
    /// provisionally until ECL code claims the result or the message that
    /// contains it. On failure, the builder keeps the configuration, and the
    /// host cleans up any child that failed. A dependent child closes and
    /// finishes before its parent's backend is destroyed, and transferring the
    /// child to another task scope never removes that dependency.
    pub fn child(self: *MessageBuilder, comptime P: type, dependency: ChildDependency) ControllerError!void {
        return self.apply(childRequest(P, dependency));
    }
    pub fn list(self: *MessageBuilder, count: u32) ControllerError!void {
        return self.apply(.{ .action = .list, .count = count });
    }
    pub fn dictionary(self: *MessageBuilder, pairs: u32) ControllerError!void {
        return self.apply(.{ .action = .dictionary, .count = pairs });
    }
    pub fn result(self: *MessageBuilder) ControllerError!void {
        return self.apply(.{ .action = .result });
    }
    pub fn clear(self: *MessageBuilder) ControllerError!void {
        return self.apply(.{ .action = .clear });
    }
};

/// The interface that a controller handler receives. It is available only on
/// the controller thread. A stream operation may block that private thread,
/// and cancellation interrupts the host's stream waits. No ECL values are
/// accessible through it.
pub const Controller = opaque {
    pub fn instance(self: *Controller, comptime I: type) ?*I.State {
        const owned = self.state();
        return @ptrCast(@alignCast(owned.table.instance_state(owned.context, I.identity()) orelse return null));
    }
    fn state(self: *Controller) *ControllerState {
        return @ptrCast(@alignCast(self));
    }
    pub fn errorData(self: *Controller) *ErrorDataBuilder {
        return @ptrCast(self);
    }
    pub fn builder(self: *Controller) *MessageBuilder {
        return @ptrCast(self);
    }
    pub fn endpoint(self: *Controller, comptime P: type, comptime endpoint_name: P.Endpoints.Name) ControllerError!*Endpoint(P, endpoint_name) {
        const spec = P.Endpoints.get(endpoint_name);
        const owned = self.state();
        if (!owned.table.resolve_endpoint(owned.context, P.kindIdentity(), switch (spec.owner) {
            .resource => .resource,
            .exchange => .exchange,
        }, P.Endpoints.id(endpoint_name), switch (spec.transport) {
            .bytes => .bytes,
            .messages => .messages,
        }, switch (spec.direction) {
            .input => .input,
            .output => .output,
        }))
            return error.InvalidValue;
        return @ptrCast(self);
    }
    /// Returns the parent's native state, borrowed, when this resource was
    /// created as a dependent child of a resource of port type `P`. For a
    /// resource with no parent, an independent child, or a parent of another
    /// kind, it returns null. The pointer stays valid until the child's
    /// cleanup has finished. Native code must synchronize its own shared
    /// access across controller lanes. The function exposes no ECL value,
    /// heap, allocator, or interpreter authority.
    pub fn parent(self: *Controller, comptime P: type) ?*P.StateType {
        comptime if (!@hasDecl(P, "ecl_port_marker")) @compileError("ecl-native: parent requires a declared Port type");
        const owned = self.state();
        const pointer = owned.table.parent_state(owned.context, P.kindIdentity()) orelse return null;
        return @ptrCast(@alignCast(pointer));
    }
    /// Borrows an input resource of port type `P` from the same instance; it
    /// may be called only during initialization. The host holds the lease
    /// until initialization completes or until this resource retires,
    /// according to `lifetime`. Closing the input resource stops new leases and
    /// waits for the admitted ones. Neither the input value nor its native state
    /// may be used after the selected lifetime ends.
    pub fn initializationResource(self: *Controller, comptime P: type, path: []const u64, lifetime: ResourceLeaseLifetime) ResourceLeaseError!*P.StateType {
        const owned = self.state();
        return acquireInitializationResource(P, owned.table.initialization_resource, owned.context, path, lifetime);
    }
    /// Returns the parent's native state, borrowed only for initialization.
    /// This also lets an independent child take native storage that the
    /// parent owns separately. The pointer must not be kept after
    /// initialization; a child that depends on the parent's lifetime must use
    /// `parent()` instead.
    pub fn initializationParent(self: *Controller, comptime P: type) ?*P.StateType {
        comptime if (!@hasDecl(P, "ecl_port_marker")) @compileError("ecl-native: parent requires a declared Port type");
        const owned = self.state();
        return @ptrCast(@alignCast(owned.table.initialization_parent(owned.context, P.kindIdentity()) orelse return null));
    }
    /// Returns a borrowed view into the received message that the controller
    /// owns, or null. The next view lookup invalidates this view. The call does
    /// not change who owns the message.
    pub fn received(self: *Controller, path: []const u64) ?*const MessageView {
        if (path.len > abi.max_read_path_depth) return null;
        const owned = self.state();
        if (!owned.table.received_message(owned.context, path.ptr, @intCast(path.len), &owned.input_view)) return null;
        return @ptrCast(&owned.input_view);
    }
    /// Makes the received message the final result. On success, the result
    /// takes ownership of the message. On failure, the controller keeps it. The
    /// operation still completes only when the controller returns.
    pub fn resultMessage(self: *Controller) ControllerError!void {
        const owned = self.state();
        if (!owned.table.result_message(owned.context)) return if (self.cancelled()) error.Cancelled else error.Failed;
    }
    /// Discards the received message and invalidates its borrowed views. It
    /// returns `InvalidValue` when no message was held. Values that the builder
    /// copied from the message keep their own references.
    pub fn discardMessage(self: *Controller) ControllerError!void {
        const owned = self.state();
        if (!owned.table.discard_message(owned.context)) return error.InvalidValue;
    }
    /// Returns a view of the configuration during `open`, or of the structured
    /// parameters during `run`. In a dictionary, positions alternate between
    /// key and value. A path has at most 64 steps.
    pub fn input(self: *Controller, path: []const u64) ?*const MessageView {
        if (path.len > abi.max_read_path_depth) return null;
        const owned = self.state();
        if (!owned.table.input(owned.context, path.ptr, @intCast(path.len), &owned.input_view)) return null;
        return @ptrCast(&owned.input_view);
    }
    pub fn cancelled(self: *Controller) bool {
        return self.state().table.cancelled(self.state().context);
    }
    /// Acknowledges that an interrupted operation has restored the backend to
    /// a reusable state. The lane stays occupied until its handler returns. It
    /// returns false when the resource is closing, or when this invocation has
    /// no cancellation to recover from.
    pub fn acknowledgeCancellation(self: *Controller) bool {
        const value = self.state();
        return value.table.acknowledge_cancellation(value.context);
    }
    /// Reports allocation failure as the runtime's out-of-memory outcome. The
    /// outcome stays visible through completion and through the endpoints, and
    /// cleanup still waits for every lane.
    pub fn failOutOfMemory(self: *Controller) void {
        const owned = self.state();
        owned.table.fail_allocation(owned.context);
    }
    pub fn fail(self: *Controller, kind: capability.ErrorKind, message: []const u8) void {
        const bounded = capability.boundedErrorMessage(message);
        self.state().table.fail(self.state().context, kind, bounded.ptr, @intCast(bounded.len));
    }
    /// Fails this invocation, and retires its resource after the controller
    /// returns. The failed exchange keeps the output that was already accepted
    /// and its final error. Outstanding operations and dependent children are
    /// then interrupted. The handler must still wait for its native backend
    /// work before it returns. This function does not wait for the resource
    /// synchronously, because it runs on the resource's own controller.
    pub fn failResource(self: *Controller, kind: capability.ErrorKind, message: []const u8) void {
        const bounded = capability.boundedErrorMessage(message);
        const owned = self.state();
        owned.table.fail_resource(owned.context, kind, bounded.ptr, @intCast(bounded.len));
    }
};

/// Returns the declaration of a native port. The author chooses one of two
/// execution modes, controller or cooperative, and neither mode can obtain the
/// other mode's authority through its borrowed context. For a controller
/// port, the callbacks run in this order:
///
/// 1. `init` constructs bounded initial state before the resource is
///    published.
/// 2. `open` runs before any lane runs.
/// 3. Operation handlers run in lanes. Runs in different lanes may overlap,
///    and runs in the same lane are FIFO.
/// 4. `deinit` runs after every lane run has completed. Cleanup runs even
///    when `open` fails.
///
/// `cancel` may run concurrently with `open` or with an operation handler, so
/// it must be bounded and thread-safe, and it must interrupt backend waits.
/// The optional `shutdown` runs independently of the operation lanes, stops
/// new admission, and finishes before `deinit`. It may run concurrently with
/// operation handlers and with `cancel`, so cancellation must interrupt its
/// waits too.
pub fn Port(comptime execution: union(enum) { controller: type, cooperative: type }) type {
    return switch (execution) {
        .controller => |Spec| ControllerPort(Spec),
        .cooperative => |Spec| CooperativePort(Spec),
    };
}

fn ControllerPort(comptime Spec: type) type {
    const Lane = if (@hasDecl(Spec, "Lane")) Spec.Lane else enum { operation };
    const cancellation: Cancellation = if (@hasDecl(Spec, "cancellation")) Spec.cancellation else .close_resource;
    comptime {
        if (@typeInfo(Lane) != .@"enum") @compileError("ecl-native: Port Lane must be an enum");
        const info = @typeInfo(Lane).@"enum";
        if (info.mode != .exhaustive or info.field_values.len == 0 or info.field_values.len > abi.max_port_lanes)
            @compileError("ecl-native: Port Lane must declare 1 to 16 exhaustive lanes");
        for (info.field_values, 0..) |value, index| if (value != index)
            @compileError("ecl-native: Port Lane values must be contiguous from zero");
        if (cancellation == .acknowledge and (!@hasDecl(Spec, "cancelOperation") or @TypeOf(Spec.cancelOperation) != fn (*Spec.State, Lane) void))
            @compileError("ecl-native: recoverable cancellation requires fn cancelOperation(*State, Lane) void");
        if (@hasDecl(Spec, "shutdown") and @TypeOf(Spec.shutdown) != fn (*Spec.State, *Shutdown) void)
            @compileError("ecl-native: shutdown requires fn (*State, *Shutdown) void");
        for (.{ "State", "name", "init", "open", "cancel", "deinit" }) |name|
            if (!@hasDecl(Spec, name)) @compileError("ecl-native: Port spec requires State, name, init, open, cancel, and deinit");
        if (@sizeOf(Spec.State) == 0 or @sizeOf(Spec.State) > abi.max_port_state_bytes or @alignOf(Spec.State) > 64)
            @compileError("ecl-native: Port State exceeds the supported size or alignment");
        if (@TypeOf(Spec.init) != fn () Spec.State or
            @TypeOf(Spec.open) != fn (*Spec.State, *Controller) void or
            @TypeOf(Spec.cancel) != fn (*Spec.State) void or
            @TypeOf(Spec.deinit) != fn (*Spec.State) void)
            @compileError("ecl-native: Port callbacks have invalid signatures");
    }
    const DeclaredEndpoints = declarations.Endpoints(if (@hasDecl(Spec, "endpoints")) Spec.endpoints else .{});
    const DeclaredOperations = declarations.Operations(Lane, DeclaredEndpoints, if (@hasDecl(Spec, "operations")) Spec.operations else .{});
    const activity_entries = if (@hasDecl(Spec, "activities")) Spec.activities else .{};
    const activity_fields = @typeInfo(@TypeOf(activity_entries)).@"struct".field_names;
    if (activity_fields.len > @import("port-declarations").max_activities) @compileError("ecl-native: at most four resource activities may be declared");
    const activity_definitions = blk: {
        var values: [activity_fields.len]abi.ActivityDefinition = undefined;
        var owned: u64 = 0;
        for (activity_fields, 0..) |field_name, index| {
            values[index] = activityDefinition(Spec.State, DeclaredEndpoints, @field(activity_entries, field_name));
            if (owned & values[index].endpoints != 0) @compileError("ecl-native: resource endpoints belong to one activity");
            owned |= values[index].endpoints;
        }
        break :blk values;
    };
    comptime {
        for (@import("std").meta.tags(DeclaredOperations.Name)) |name| {
            if (@TypeOf(DeclaredOperations.get(name).handler) != fn (*Spec.State, *Controller) void and
                @TypeOf(DeclaredOperations.get(name).handler) != fn (*Spec.State, *Controller) ControllerError!void)
                @compileError("port: handler must accept resource state and controller");
        }
    }
    return opaque {
        pub const Endpoints = declarations.Endpoints(if (@hasDecl(Spec, "endpoints")) Spec.endpoints else .{});
        pub const Operations = declarations.Operations(Lane, Endpoints, if (@hasDecl(Spec, "operations")) Spec.operations else .{});
        pub const ecl_port_marker = void;
        pub const StateType = Spec.State;
        pub const LaneType = Lane;
        pub fn operationMode(comptime _: Operations.Name) abi.OperationMode {
            return .ordinary;
        }
        pub const name = Spec.name;
        // The address of a mutable object identifies the port kind. It stays
        // distinct even when two specs have identical names, or when the
        // linker merges identical callbacks.
        var kind_identity: u8 = 0;
        const activities = activity_definitions;
        fn kindIdentity() *const anyopaque {
            return &kind_identity;
        }
        pub fn definition() abi.PortDefinition {
            return .{ .capacity_failure = if (@hasDecl(Spec, "CapacityFailure")) Spec.CapacityFailure.definition() else null, .activity_count = activities.len, .activities_ptr = if (activities.len == 0) null else &activities, .state_size = @sizeOf(Spec.State), .state_alignment = @alignOf(Spec.State), .name_ptr = name.ptr, .name_len = name.len, .init_state = initState, .initialize = initialize, .execute = execute, .cancel = cancelState, .cleanup = cleanup, .lane_count = @typeInfo(Lane).@"enum".field_names.len, .cancellation = switch (cancellation) {
                .close_resource => .close_resource,
                .acknowledge => .acknowledge,
            }, .cancel_operation = if (cancellation == .acknowledge) cancelOperation else null, .shutdown = if (@hasDecl(Spec, "shutdown")) shutdown else null, .identity = kindIdentity() };
        }
        fn cancelOperation(raw: *anyopaque, lane: u32) callconv(.c) void {
            Spec.cancelOperation(@ptrCast(@alignCast(raw)), @fromBackingInt(@intCast(lane)));
        }
        fn initState(raw: *anyopaque) callconv(.c) void {
            const state: *Spec.State = @ptrCast(@alignCast(raw));
            state.* = Spec.init();
        }
        fn initialize(raw: *anyopaque, table: *const abi.ControllerTable, context: *anyopaque) callconv(.c) void {
            var state: ControllerState = .{ .table = table, .context = context };
            Spec.open(@ptrCast(@alignCast(raw)), @ptrCast(&state));
        }
        fn shutdown(raw: *anyopaque, table: *const abi.ControllerTable, context: *anyopaque) callconv(.c) void {
            var state: ControllerState = .{ .table = table, .context = context };
            Spec.shutdown(@ptrCast(@alignCast(raw)), @ptrCast(&state));
        }
        fn execute(raw: *anyopaque, operation: u32, table: *const abi.ControllerTable, context: *anyopaque) callconv(.c) void {
            var state: ControllerState = .{ .table = table, .context = context };
            inline for (comptime @import("std").meta.tags(Operations.Name)) |operation_name| {
                if (operation == @backingInt(operation_name)) {
                    const handler = Operations.get(operation_name).handler;
                    if (@typeInfo(@TypeOf(handler)).@"fn".return_type.? == void) {
                        handler(@ptrCast(@alignCast(raw)), @ptrCast(&state));
                    } else handler(@ptrCast(@alignCast(raw)), @ptrCast(&state)) catch |err| {
                        const controller: *Controller = @ptrCast(&state);
                        switch (err) {
                            error.Cancelled => if (!controller.cancelled()) controller.fail(.contract, "controller reported cancellation without a request"),
                            error.OutOfMemory => controller.failOutOfMemory(),
                            error.Failed => controller.fail(.io, "port controller transport failed"),
                            error.InvalidValue => controller.fail(.contract, "invalid controller capability or value"),
                        }
                    };
                    return;
                }
            }
            const controller: *Controller = @ptrCast(&state);
            controller.fail(.contract, "unsupported registered operation");
        }
        fn cancelState(raw: *anyopaque) callconv(.c) void {
            Spec.cancel(@ptrCast(@alignCast(raw)));
        }
        fn cleanup(raw: *anyopaque) callconv(.c) void {
            Spec.deinit(@ptrCast(@alignCast(raw)));
        }
    };
}

/// The interface that a graceful `shutdown` callback receives. It can stop
/// producers from being admitted, but it cannot read or write stream data.
pub const Shutdown = opaque {
    fn controller(self: *Shutdown) *Controller {
        return @ptrCast(self);
    }
    pub fn instance(self: *Shutdown, comptime I: type) ?*I.State {
        return self.controller().instance(I);
    }
    pub fn input(self: *Shutdown, path: []const u64) ?*const MessageView {
        return self.controller().input(path);
    }
    pub fn cancelled(self: *Shutdown) bool {
        return self.controller().cancelled();
    }
    pub fn fail(self: *Shutdown, kind: capability.ErrorKind, message: []const u8) void {
        self.controller().fail(kind, message);
    }
    pub fn failOutOfMemory(self: *Shutdown) void {
        self.controller().failOutOfMemory();
    }
    /// Stops admitting producers to the input endpoint `name`, and lets the
    /// resource activity drain every byte that was already accepted. This
    /// grants no authority to read or write through an endpoint.
    pub fn finishInput(self: *Shutdown, comptime P: type, comptime name: P.Endpoints.Name) ControllerError!void {
        const spec = comptime P.Endpoints.get(name);
        comptime if (spec.owner != .resource or spec.transport != .bytes or spec.direction != .input)
            @compileError("ecl-native: shutdown finishes resource byte inputs");
        const owned = self.controller().state();
        if (!owned.table.finish_input(owned.context, P.kindIdentity(), P.Endpoints.id(name))) return if (self.cancelled()) error.Cancelled else error.InvalidValue;
    }
};

/// The interface that a resource activity receives. The resource waits for its
/// activities to finish before cleanup. An activity owns only the byte-stream
/// endpoints that it declared, and it can supervise native I/O without
/// borrowing an initialization callback.
pub const Activity = opaque {
    fn controller(self: *Activity) *Controller {
        return @ptrCast(self);
    }
    pub fn instance(self: *Activity, comptime I: type) ?*I.State {
        return self.controller().instance(I);
    }
    pub fn cancelled(self: *Activity) bool {
        return self.controller().cancelled();
    }
    pub fn fail(self: *Activity, kind: capability.ErrorKind, message: []const u8) void {
        self.controller().fail(kind, message);
    }
    /// Fails every stream of the resource, but the resource still admits
    /// operations. Readers receive the output that was already accepted before
    /// they receive the failure. Input that was not yet consumed is discarded.
    pub fn failStreams(self: *Activity, kind: capability.ErrorKind, message: []const u8) void {
        const bounded = capability.boundedErrorMessage(message);
        const owned = self.controller().state();
        owned.table.fail_streams(owned.context, kind, bounded.ptr, @intCast(bounded.len));
    }
    /// Stops admitting new writers to the input endpoint `name`, and lets the
    /// writers and bytes that were already accepted drain. This grants no
    /// access to another activity's stream contents.
    pub fn finishInput(self: *Activity, comptime P: type, comptime name: P.Endpoints.Name) ControllerError!void {
        const spec = comptime P.Endpoints.get(name);
        comptime if (spec.owner != .resource or spec.transport != .bytes or spec.direction != .input)
            @compileError("ecl-native: activity finishes resource byte inputs");
        const owned = self.controller().state();
        if (!owned.table.finish_input(owned.context, P.kindIdentity(), P.Endpoints.id(name))) return if (self.cancelled()) error.Cancelled else error.InvalidValue;
    }
    /// Stops every producer of the output endpoint `name` at once. Readers then
    /// receive the output that was already accepted, followed by end of file. A
    /// write that was admitted and is blocked is interrupted. This grants no
    /// access to stream data.
    pub fn stopOutput(self: *Activity, comptime P: type, comptime name: P.Endpoints.Name) ControllerError!void {
        const spec = comptime P.Endpoints.get(name);
        comptime if (spec.owner != .resource or spec.transport != .bytes or spec.direction != .output)
            @compileError("ecl-native: activity stops resource byte outputs");
        const owned = self.controller().state();
        if (!owned.table.stop_output(owned.context, P.kindIdentity(), P.Endpoints.id(name))) return if (self.cancelled()) error.Cancelled else error.InvalidValue;
    }
    pub fn failResource(self: *Activity, kind: capability.ErrorKind, message: []const u8) void {
        self.controller().failResource(kind, message);
    }
    pub fn failOutOfMemory(self: *Activity) void {
        self.controller().failOutOfMemory();
    }
    pub fn endpoint(self: *Activity, comptime P: type, comptime name: P.Endpoints.Name) ControllerError!*Endpoint(P, name) {
        const spec = comptime P.Endpoints.get(name);
        comptime if (spec.owner != .resource or spec.transport != .bytes) @compileError("ecl-native: activities require resource byte endpoints");
        return self.controller().endpoint(P, name);
    }
};

fn activityMask(comptime EndpointSet: type, comptime endpoints: anytype) u64 {
    var mask: u64 = 0;
    for (endpoints) |name| {
        const selected: EndpointSet.Name = name;
        const endpoint = EndpointSet.get(selected);
        if (endpoint.owner != .resource or endpoint.transport != .bytes) @compileError("ecl-native: activities require resource byte endpoints");
        const bit = @as(u64, 1) << EndpointSet.id(selected);
        if (mask & bit != 0) @compileError("ecl-native: duplicate activity endpoint");
        mask |= bit;
    }
    return mask;
}
fn activityDefinition(comptime State: type, comptime EndpointSet: type, comptime entry: anytype) abi.ActivityDefinition {
    if (@TypeOf(entry.handler) != fn (*State, *Activity) void and @TypeOf(entry.handler) != fn (*State, *Activity) ControllerError!void)
        @compileError("ecl-native: activity handler requires resource state and activity context");
    const Bridge = struct {
        fn invoke(raw: *anyopaque, table: *const abi.ControllerTable, context: *anyopaque) callconv(.c) void {
            var state: ControllerState = .{ .table = table, .context = context };
            const activity: *Activity = @ptrCast(&state);
            if (@typeInfo(@TypeOf(entry.handler)).@"fn".return_type.? == void) entry.handler(@as(*State, @ptrCast(@alignCast(raw))), activity) else entry.handler(@as(*State, @ptrCast(@alignCast(raw))), activity) catch |err| switch (err) {
                error.OutOfMemory => activity.failOutOfMemory(),
                error.Cancelled => if (!activity.cancelled()) activity.fail(.contract, "activity reported cancellation without a request"),
                error.Failed => activity.fail(.io, "native activity failed"),
                error.InvalidValue => activity.fail(.contract, "invalid activity capability or value"),
            };
        }
    };
    return .{ .endpoints = activityMask(EndpointSet, entry.endpoints), .execute = Bridge.invoke };
}

pub const CooperativeProgress = enum { completed, yielded, parked };
const CooperativeState = struct { table: *const abi.CooperativeTable, context: *anyopaque, input_view: abi.ValueView = .{ .kind = .list } };

/// The interface that a cooperative callback receives, valid only during one
/// invocation. The ABI table that backs it has no blocking streams, no
/// sends, and no synchronous child initialization.
pub const Cooperative = opaque {
    fn state(self: *Cooperative) *CooperativeState {
        return @ptrCast(@alignCast(self));
    }
    pub fn consume(self: *Cooperative, units: u32) bool {
        const owned = self.state();
        return owned.table.consume(owned.context, units);
    }
    /// Returns the Session's monotonic time in milliseconds, from the same
    /// clock that `park` uses, which may be a manual clock that the host
    /// configured. This grants no authority to change the clock.
    pub fn monotonicMilliseconds(self: *Cooperative) ControllerError!i64 {
        const owned = self.state();
        const query = owned.table.monotonic_milliseconds orelse return error.InvalidValue;
        return query(owned.context);
    }
    /// Sets a timer deadline `milliseconds` from now, and returns whether it
    /// succeeded. The callback may return `parked` only after this function
    /// succeeds. Cancellation wakes the parked invocation, so that its own
    /// unwinding can finish.
    pub fn park(self: *Cooperative, milliseconds: u63) bool {
        const owned = self.state();
        return owned.table.park(owned.context, milliseconds);
    }
    pub fn input(self: *Cooperative, path: []const u64) ?*const MessageView {
        if (path.len > abi.max_read_path_depth) return null;
        const owned = self.state();
        if (!owned.table.input(owned.context, path.ptr, @intCast(path.len), &owned.input_view)) return null;
        return @ptrCast(&owned.input_view);
    }
    pub fn instance(self: *Cooperative, comptime I: type) ?*I.State {
        const owned = self.state();
        return @ptrCast(@alignCast(owned.table.instance_state(owned.context, I.identity()) orelse return null));
    }
    pub fn parent(self: *Cooperative, comptime P: type) ?*P.StateType {
        comptime if (!@hasDecl(P, "ecl_port_marker")) @compileError("ecl-native: parent requires a declared Port type");
        const owned = self.state();
        return @ptrCast(@alignCast(owned.table.parent_state(owned.context, P.kindIdentity()) orelse return null));
    }
    /// Borrows an input resource of port type `P` from the same instance; it
    /// may be called only during initialization. The host holds the lease
    /// until initialization completes or until this resource retires,
    /// according to `lifetime`. Closing the input resource stops new leases and
    /// waits for the admitted ones. Neither the input value nor its native state
    /// may be used after the selected lifetime ends.
    pub fn initializationResource(self: *Cooperative, comptime P: type, path: []const u64, lifetime: ResourceLeaseLifetime) ResourceLeaseError!*P.StateType {
        const owned = self.state();
        return acquireInitializationResource(P, owned.table.initialization_resource, owned.context, path, lifetime);
    }
    /// Returns the parent's native state, borrowed only for initialization. An
    /// independent child may also use it. The pointer becomes invalid when
    /// initialization completes, fails, or is cancelled, so operations and
    /// cleanup must not keep it.
    pub fn initializationParent(self: *Cooperative, comptime P: type) ?*P.StateType {
        comptime if (!@hasDecl(P, "ecl_port_marker")) @compileError("ecl-native: parent requires a declared Port type");
        const owned = self.state();
        return @ptrCast(@alignCast(owned.table.initialization_parent(owned.context, P.kindIdentity()) orelse return null));
    }
    pub fn cancelled(self: *Cooperative) bool {
        const owned = self.state();
        return owned.table.cancelled(owned.context);
    }
    pub fn fail(self: *Cooperative, kind: capability.ErrorKind, message: []const u8) void {
        const bounded = capability.boundedErrorMessage(message);
        const owned = self.state();
        owned.table.fail(owned.context, kind, bounded.ptr, @intCast(bounded.len));
    }
    pub fn failOutOfMemory(self: *Cooperative) void {
        const owned = self.state();
        owned.table.fail_allocation(owned.context);
    }
    pub fn errorData(self: *Cooperative) *CooperativeErrorDataBuilder {
        return @ptrCast(self);
    }
    pub fn builder(self: *Cooperative) *CooperativeBuilder {
        return @ptrCast(self);
    }
};

/// A message builder for cooperative callbacks. A scalar method completes at
/// once. A symbol, copy, or aggregate method only begins bounded construction,
/// and `advance` must finish that construction before the next method call.
/// A symbol passed to `symbol` holds at most 256 bytes. Construction survives
/// callback yields, and its owner retires it on every path that completes or
/// cancels the operation.
pub const CooperativeBuilder = opaque {
    fn state(self: *CooperativeBuilder) *CooperativeState {
        return @ptrCast(@alignCast(self));
    }
    fn apply(self: *CooperativeBuilder, request: abi.MessageBuildRequest) ControllerError!void {
        const owned = self.state();
        return applyBuild(owned.table, owned.context, &request);
    }
    pub fn int(self: *CooperativeBuilder, value: i64) ControllerError!void {
        return self.apply(.{ .action = .scalar, .scalar = capability.Scalar.int(value).wire });
    }
    pub fn float(self: *CooperativeBuilder, value: f64) ControllerError!void {
        return self.apply(.{ .action = .scalar, .scalar = capability.Scalar.float(value).wire });
    }
    pub fn char(self: *CooperativeBuilder, value: u32) ControllerError!void {
        return self.apply(.{ .action = .scalar, .scalar = capability.Scalar.char(value).wire });
    }
    pub fn symbol(self: *CooperativeBuilder, bytes: []const u8) ControllerError!void {
        return self.apply(.{ .action = .scalar, .scalar = capability.Scalar.symbol(bytes).wire });
    }
    /// Pushes a list of byte integers copied from `source`, which may hold at
    /// most 65536 bytes. The host owns the copy before this function returns.
    /// The message's size limits still apply.
    pub fn byteList(self: *CooperativeBuilder, source: []const u8) ControllerError!void {
        return self.apply(.{ .action = .bytes, .scalar = .{ .kind = .list, .bytes_ptr = source.ptr, .bytes_len = source.len } });
    }
    pub fn beginSymbol(self: *CooperativeBuilder, byte_count: usize) ControllerError!void {
        return self.apply(.{ .action = .symbol_start, .scalar = .{ .kind = .int, .bits = byte_count } });
    }
    /// Appends at most 256 bytes to the symbol that `beginSymbol` started. A
    /// UTF-8 sequence may cross a chunk boundary.
    pub fn symbolChunk(self: *CooperativeBuilder, source: []const u8) ControllerError!void {
        return self.apply(.{ .action = .symbol_chunk, .scalar = capability.Scalar.symbol(source).wire });
    }
    pub fn endSymbol(self: *CooperativeBuilder) ControllerError!void {
        return self.apply(.{ .action = .symbol_end });
    }
    pub fn input(self: *CooperativeBuilder, path: []const u64) ControllerError!void {
        if (path.len > abi.max_read_path_depth) return error.InvalidValue;
        return self.apply(.{ .action = .copy_input, .path = path.ptr, .depth = @intCast(path.len) });
    }
    pub fn list(self: *CooperativeBuilder, count: u32) ControllerError!void {
        return self.apply(.{ .action = .list, .count = count });
    }
    pub fn dictionary(self: *CooperativeBuilder, pairs: u32) ControllerError!void {
        return self.apply(.{ .action = .dictionary, .count = pairs });
    }
    /// Makes the finished message the operation's result. When the operation
    /// completes, the host also advances any pending publication of the result.
    pub fn result(self: *CooperativeBuilder) ControllerError!void {
        return self.apply(.{ .action = .result });
    }
    pub fn clear(self: *CooperativeBuilder) ControllerError!void {
        return self.apply(.{ .action = .clear });
    }
    /// Begins replacing the configuration at the top of the stack with a child
    /// resource of port type `P`, which this exchange owns provisionally.
    /// `advance` then validates and initializes the child, and waits for it,
    /// without blocking a controller thread. On failure, the builder keeps its
    /// private construction state until cleanup.
    pub fn child(self: *CooperativeBuilder, comptime P: type, dependency: ChildDependency) ControllerError!void {
        return self.apply(childRequest(P, dependency));
    }
    /// Advances the construction that the last method began. The callback must
    /// return `yielded` or `parked` when this function does. Only `completed`
    /// allows the next construction method. While a child is being
    /// initialized, parking uses a registered readiness wait, so it neither
    /// polls nor needs a timer.
    pub fn advance(self: *CooperativeBuilder) ControllerError!CooperativeProgress {
        const owned = self.state();
        return switch (owned.table.build_message(owned.context, &.{ .action = .advance })) {
            .ok => .completed,
            .yield_required => .yielded,
            .parked => .parked,
            .out_of_memory => error.OutOfMemory,
            else => if (owned.table.cancelled(owned.context)) error.Cancelled else error.Failed,
        };
    }
};

fn applyBuild(table: anytype, context: *anyopaque, request: *const abi.MessageBuildRequest) ControllerError!void {
    return switch (table.build_message(context, request)) {
        .ok => {},
        .out_of_memory => error.OutOfMemory,
        else => if (table.cancelled(context)) error.Cancelled else error.Failed,
    };
}

/// A token for a failure that one finalizer invocation prepared in advance.
/// The failure cannot change after it is prepared. The token may be kept only
/// until the operation's retirement completes.
pub const PreparedFailure = opaque {};
/// The interface that a finalizer callback receives. A finalizer runs only
/// after earlier work and dependent children have finished. It must prepare
/// and advance the complete result before it calls `beginCommit`.
pub const Finalizer = opaque {
    fn cooperative(self: *Finalizer) *Cooperative {
        return @ptrCast(self);
    }
    pub fn consume(self: *Finalizer, units: u32) bool {
        return self.cooperative().consume(units);
    }
    pub fn input(self: *Finalizer, path: []const u64) ?*const MessageView {
        return self.cooperative().input(path);
    }
    pub fn instance(self: *Finalizer, comptime I: type) ?*I.State {
        return self.cooperative().instance(I);
    }
    pub fn parent(self: *Finalizer, comptime P: type) ?*P.StateType {
        return self.cooperative().parent(P);
    }
    pub fn cancelled(self: *Finalizer) bool {
        return self.cooperative().cancelled();
    }
    pub fn fail(self: *Finalizer, kind: capability.ErrorKind, message: []const u8) void {
        self.cooperative().fail(kind, message);
    }
    pub fn failOutOfMemory(self: *Finalizer) void {
        self.cooperative().failOutOfMemory();
    }
    pub fn errorData(self: *Finalizer) *CooperativeErrorDataBuilder {
        return @ptrCast(self);
    }
    pub fn builder(self: *Finalizer) *FinalizerBuilder {
        return @ptrCast(self);
    }
    /// Turns the diagnostic dictionary at the top of the builder into a
    /// prepared failure. The finalizer must advance construction before it
    /// obtains the failure's token with `preparedFailure`. One finalizer
    /// invocation may prepare at most 32 failures.
    pub fn prepareFailure(self: *Finalizer, kind: capability.ErrorKind, message: []const u8) ControllerError!void {
        const bounded = capability.boundedErrorMessage(message);
        return self.cooperative().builder().apply(.{ .action = .prepare_failure, .count = @backingInt(kind), .scalar = capability.Scalar.symbol(bounded).wire });
    }
    pub fn preparedFailure(self: *Finalizer) ControllerError!*const PreparedFailure {
        const owned = self.cooperative().state();
        const query = owned.table.prepared_failure orelse return error.InvalidValue;
        return @ptrCast(query(owned.context) orelse return error.InvalidValue);
    }
    /// Selects a failure that was already prepared, after `beginCommit`. This
    /// does not allocate, and it accepts only a token that this invocation
    /// issued.
    pub fn failPrepared(self: *Finalizer, failure: *const PreparedFailure) ControllerError!void {
        const owned = self.cooperative().state();
        const select = owned.table.select_failure orelse return error.InvalidValue;
        if (!select(owned.context, failure)) return error.InvalidValue;
    }
    pub fn beginCommit(self: *Finalizer) ControllerError!void {
        const owned = self.cooperative().state();
        if (!owned.table.begin_commit(owned.context)) return if (self.cancelled()) error.Cancelled else error.InvalidValue;
    }
};

/// The result builder for a finalizer. It can build only values that contain
/// no ports: a finalizer cannot create descendants or transport endpoints.
/// After the commit begins, the host refuses every further change to the
/// result.
pub const FinalizerBuilder = opaque {
    fn builder(self: *FinalizerBuilder) *CooperativeBuilder {
        return @ptrCast(self);
    }
    pub fn int(self: *FinalizerBuilder, value: i64) ControllerError!void {
        return self.builder().int(value);
    }
    pub fn float(self: *FinalizerBuilder, value: f64) ControllerError!void {
        return self.builder().float(value);
    }
    pub fn char(self: *FinalizerBuilder, value: u32) ControllerError!void {
        return self.builder().char(value);
    }
    pub fn symbol(self: *FinalizerBuilder, value: []const u8) ControllerError!void {
        return self.builder().symbol(value);
    }
    pub fn byteList(self: *FinalizerBuilder, source: []const u8) ControllerError!void {
        return self.builder().byteList(source);
    }
    pub fn beginSymbol(self: *FinalizerBuilder, byte_count: usize) ControllerError!void {
        return self.builder().beginSymbol(byte_count);
    }
    pub fn symbolChunk(self: *FinalizerBuilder, source: []const u8) ControllerError!void {
        return self.builder().symbolChunk(source);
    }
    pub fn endSymbol(self: *FinalizerBuilder) ControllerError!void {
        return self.builder().endSymbol();
    }
    pub fn input(self: *FinalizerBuilder, value: []const u64) ControllerError!void {
        return self.builder().input(value);
    }
    pub fn list(self: *FinalizerBuilder, value: u32) ControllerError!void {
        return self.builder().list(value);
    }
    pub fn dictionary(self: *FinalizerBuilder, value: u32) ControllerError!void {
        return self.builder().dictionary(value);
    }
    pub fn result(self: *FinalizerBuilder) ControllerError!void {
        return self.builder().result();
    }
    pub fn clear(self: *FinalizerBuilder) ControllerError!void {
        return self.builder().clear();
    }
    pub fn advance(self: *FinalizerBuilder) ControllerError!CooperativeProgress {
        return self.builder().advance();
    }
};

fn CooperativePort(comptime Spec: type) type {
    const Lane = enum { operation };
    const EndpointSet = declarations.Endpoints(.{});
    const OperationSet = declarations.Operations(Lane, EndpointSet, Spec.operations);
    comptime {
        for (.{ "State", "name", "init", "open", "retireOperation", "retire", "operations" }) |name|
            if (!@hasDecl(Spec, name)) @compileError("ecl-native: cooperative Port requires State, name, init, open, retireOperation, retire, and operations");
        if (@sizeOf(Spec.State) == 0 or @sizeOf(Spec.State) > abi.max_port_state_bytes or @alignOf(Spec.State) > 64)
            @compileError("ecl-native: Port State exceeds the supported size or alignment");
        if (@TypeOf(Spec.init) != fn () Spec.State or
            @TypeOf(Spec.retireOperation) != fn (*Spec.State, *Cooperative) CooperativeProgress or
            @TypeOf(Spec.retire) != fn (*Spec.State, *Cooperative) CooperativeProgress)
            @compileError("ecl-native: cooperative Port callbacks have invalid signatures");
        if (@TypeOf(Spec.open) != fn (*Spec.State, *Cooperative) CooperativeProgress and
            @TypeOf(Spec.open) != fn (*Spec.State, *Cooperative) ControllerError!CooperativeProgress)
            @compileError("ecl-native: cooperative initialization requires cooperative context");
        for (@import("std").meta.tags(OperationSet.Name)) |name|
            validateCooperativeHandler(Spec.State, OperationSet.get(name).handler);
    }
    return opaque {
        pub const ecl_port_marker = void;
        pub const StateType = Spec.State;
        pub const LaneType = Lane;
        pub const Endpoints = EndpointSet;
        pub const Operations = OperationSet;
        pub fn operationMode(comptime operation: Operations.Name) abi.OperationMode {
            return if (@typeInfo(@TypeOf(Operations.get(operation).handler)).@"fn".param_types[1].? == *Finalizer) .finalizer else .ordinary;
        }
        pub const name = Spec.name;
        var identity: u8 = 0;
        fn kindIdentity() *const anyopaque {
            return &identity;
        }
        const callbacks: abi.CooperativeDefinition = .{ .initialize = initialize, .execute = execute, .retire_operation = retireOperation, .retire = retire };
        pub fn definition() abi.PortDefinition {
            return .{
                .capacity_failure = if (@hasDecl(Spec, "CapacityFailure")) Spec.CapacityFailure.definition() else null,
                .state_size = @sizeOf(Spec.State),
                .state_alignment = @alignOf(Spec.State),
                .name_ptr = name.ptr,
                .name_len = name.len,
                .init_state = initState,
                .initialize = null,
                .execute = null,
                .cancel = null,
                .cleanup = null,
                .cancellation = .acknowledge,
                .identity = kindIdentity(),
                .execution = .cooperative,
                .cooperative = &callbacks,
            };
        }
        fn initState(raw: *anyopaque) callconv(.c) void {
            const state: *Spec.State = @ptrCast(@alignCast(raw));
            state.* = Spec.init();
        }
        fn initialize(raw: *anyopaque, table: *const abi.CooperativeTable, context: *anyopaque) callconv(.c) abi.CooperativeProgress {
            return invoke(Spec.open, raw, table, context);
        }
        fn execute(raw: *anyopaque, code: u32, table: *const abi.CooperativeTable, context: *anyopaque) callconv(.c) abi.CooperativeProgress {
            inline for (comptime @import("std").meta.tags(Operations.Name)) |operation| {
                if (code == @backingInt(operation)) return invoke(Operations.get(operation).handler, raw, table, context);
            }
            table.fail(context, .contract, "unsupported registered operation", "unsupported registered operation".len);
            return .completed;
        }
        fn retireOperation(raw: *anyopaque, table: *const abi.CooperativeTable, context: *anyopaque) callconv(.c) abi.CooperativeProgress {
            return invoke(Spec.retireOperation, raw, table, context);
        }
        fn retire(raw: *anyopaque, table: *const abi.CooperativeTable, context: *anyopaque) callconv(.c) abi.CooperativeProgress {
            return invoke(Spec.retire, raw, table, context);
        }
        fn invoke(comptime handler: anytype, raw: *anyopaque, table: *const abi.CooperativeTable, context: *anyopaque) abi.CooperativeProgress {
            var state: CooperativeState = .{ .table = table, .context = context };
            const call: *Cooperative = @ptrCast(&state);
            const Context = @typeInfo(@TypeOf(handler)).@"fn".param_types[1].?;
            const typed_call: Context = @ptrCast(&state);
            const progress = if (@typeInfo(@TypeOf(handler)).@"fn".return_type.? == CooperativeProgress)
                handler(@as(*Spec.State, @ptrCast(@alignCast(raw))), typed_call)
            else
                handler(@as(*Spec.State, @ptrCast(@alignCast(raw))), typed_call) catch |err| blk: {
                    switch (err) {
                        error.OutOfMemory => call.failOutOfMemory(),
                        error.Cancelled => if (!call.cancelled()) call.fail(.contract, "cooperative callback reported cancellation without a request"),
                        error.Failed => call.fail(.io, "cooperative resource operation failed"),
                        error.InvalidValue => call.fail(.contract, "invalid cooperative capability or value"),
                    }
                    break :blk CooperativeProgress.completed;
                };
            return switch (progress) {
                .completed => .completed,
                .yielded => .yielded,
                .parked => .parked,
            };
        }
    };
}

fn validateCooperativeHandler(comptime State: type, comptime handler: anytype) void {
    if (@TypeOf(handler) != fn (*State, *Cooperative) CooperativeProgress and
        @TypeOf(handler) != fn (*State, *Cooperative) ControllerError!CooperativeProgress and
        @TypeOf(handler) != fn (*State, *Finalizer) CooperativeProgress and
        @TypeOf(handler) != fn (*State, *Finalizer) ControllerError!CooperativeProgress)
        @compileError("ecl-native: cooperative handler requires resource state and cooperative context");
}

/// A builder for diagnostic data, with bounded size and no ports. The
/// controller must call `seal` before it reports the failure.
pub const ErrorDataBuilder = opaque {
    fn builder(self: *ErrorDataBuilder) *MessageBuilder {
        return @ptrCast(self);
    }
    pub fn int(self: *ErrorDataBuilder, value: i64) ControllerError!void {
        return self.builder().int(value);
    }
    pub fn float(self: *ErrorDataBuilder, value: f64) ControllerError!void {
        return self.builder().float(value);
    }
    pub fn char(self: *ErrorDataBuilder, value: u32) ControllerError!void {
        return self.builder().char(value);
    }
    pub fn symbol(self: *ErrorDataBuilder, value: []const u8) ControllerError!void {
        return self.builder().symbol(value);
    }
    pub fn byteList(self: *ErrorDataBuilder, source: []const u8) ControllerError!void {
        return self.builder().byteList(source);
    }
    pub fn beginSymbol(self: *ErrorDataBuilder, byte_count: usize) ControllerError!void {
        return self.builder().beginSymbol(byte_count);
    }
    pub fn symbolChunk(self: *ErrorDataBuilder, source: []const u8) ControllerError!void {
        return self.builder().symbolChunk(source);
    }
    pub fn endSymbol(self: *ErrorDataBuilder) ControllerError!void {
        return self.builder().endSymbol();
    }
    pub fn input(self: *ErrorDataBuilder, value: []const u64) ControllerError!void {
        return self.builder().input(value);
    }
    pub fn list(self: *ErrorDataBuilder, value: u32) ControllerError!void {
        return self.builder().list(value);
    }
    pub fn dictionary(self: *ErrorDataBuilder, value: u32) ControllerError!void {
        return self.builder().dictionary(value);
    }
    pub fn clear(self: *ErrorDataBuilder) ControllerError!void {
        return self.builder().clear();
    }
    pub fn seal(self: *ErrorDataBuilder) ControllerError!void {
        return self.builder().apply(.{ .action = .error_data });
    }
};

/// A builder for diagnostic data, with bounded size and no ports. The callback
/// must call `seal` before it reports the failure.
pub const CooperativeErrorDataBuilder = opaque {
    fn builder(self: *CooperativeErrorDataBuilder) *CooperativeBuilder {
        return @ptrCast(self);
    }
    pub fn int(self: *CooperativeErrorDataBuilder, value: i64) ControllerError!void {
        return self.builder().int(value);
    }
    pub fn float(self: *CooperativeErrorDataBuilder, value: f64) ControllerError!void {
        return self.builder().float(value);
    }
    pub fn char(self: *CooperativeErrorDataBuilder, value: u32) ControllerError!void {
        return self.builder().char(value);
    }
    pub fn symbol(self: *CooperativeErrorDataBuilder, value: []const u8) ControllerError!void {
        return self.builder().symbol(value);
    }
    pub fn byteList(self: *CooperativeErrorDataBuilder, source: []const u8) ControllerError!void {
        return self.builder().byteList(source);
    }
    pub fn beginSymbol(self: *CooperativeErrorDataBuilder, byte_count: usize) ControllerError!void {
        return self.builder().beginSymbol(byte_count);
    }
    pub fn symbolChunk(self: *CooperativeErrorDataBuilder, source: []const u8) ControllerError!void {
        return self.builder().symbolChunk(source);
    }
    pub fn endSymbol(self: *CooperativeErrorDataBuilder) ControllerError!void {
        return self.builder().endSymbol();
    }
    pub fn input(self: *CooperativeErrorDataBuilder, value: []const u64) ControllerError!void {
        return self.builder().input(value);
    }
    pub fn list(self: *CooperativeErrorDataBuilder, value: u32) ControllerError!void {
        return self.builder().list(value);
    }
    pub fn dictionary(self: *CooperativeErrorDataBuilder, value: u32) ControllerError!void {
        return self.builder().dictionary(value);
    }
    pub fn clear(self: *CooperativeErrorDataBuilder) ControllerError!void {
        return self.builder().clear();
    }
    pub fn seal(self: *CooperativeErrorDataBuilder) ControllerError!void {
        return self.builder().apply(.{ .action = .error_data });
    }
    pub fn advance(self: *CooperativeErrorDataBuilder) ControllerError!CooperativeProgress {
        return self.builder().advance();
    }
};

pub const RejectionProgress = enum { yielded, completed };
pub const RejectionResult = ControllerError!RejectionProgress;

/// The interface for an opening that was already rejected. Through it, the
/// module may report its own validation and admission diagnostics. It cannot
/// create or acquire resources.
pub const RejectedOpen = opaque {
    fn cooperative(self: *RejectedOpen) *Cooperative {
        return @ptrCast(self);
    }
    pub fn input(self: *RejectedOpen, path: []const u64) ?*const MessageView {
        return self.cooperative().input(path);
    }
    pub fn instance(self: *RejectedOpen, comptime I: type) ?*I.State {
        return self.cooperative().instance(I);
    }
    pub fn consume(self: *RejectedOpen, units: u32) bool {
        return self.cooperative().consume(units);
    }
    pub fn cancelled(self: *RejectedOpen) bool {
        return self.cooperative().cancelled();
    }
    pub fn fail(self: *RejectedOpen, kind: capability.ErrorKind, message: []const u8) void {
        self.cooperative().fail(kind, message);
    }
    pub fn failOutOfMemory(self: *RejectedOpen) void {
        self.cooperative().failOutOfMemory();
    }
    pub fn errorData(self: *RejectedOpen) *RejectedErrorDataBuilder {
        return @ptrCast(self);
    }
};
pub const RejectedErrorDataBuilder = opaque {
    fn builder(self: *RejectedErrorDataBuilder) *CooperativeErrorDataBuilder {
        return @ptrCast(self);
    }
    pub fn int(self: *RejectedErrorDataBuilder, value: i64) ControllerError!void {
        return self.builder().int(value);
    }
    pub fn float(self: *RejectedErrorDataBuilder, value: f64) ControllerError!void {
        return self.builder().float(value);
    }
    pub fn char(self: *RejectedErrorDataBuilder, value: u32) ControllerError!void {
        return self.builder().char(value);
    }
    pub fn symbol(self: *RejectedErrorDataBuilder, value: []const u8) ControllerError!void {
        return self.builder().symbol(value);
    }
    pub fn byteList(self: *RejectedErrorDataBuilder, source: []const u8) ControllerError!void {
        return self.builder().byteList(source);
    }
    pub fn beginSymbol(self: *RejectedErrorDataBuilder, byte_count: usize) ControllerError!void {
        return self.builder().beginSymbol(byte_count);
    }
    pub fn symbolChunk(self: *RejectedErrorDataBuilder, source: []const u8) ControllerError!void {
        return self.builder().symbolChunk(source);
    }
    pub fn endSymbol(self: *RejectedErrorDataBuilder) ControllerError!void {
        return self.builder().endSymbol();
    }
    pub fn input(self: *RejectedErrorDataBuilder, value: []const u64) ControllerError!void {
        return self.builder().input(value);
    }
    pub fn list(self: *RejectedErrorDataBuilder, count: u32) ControllerError!void {
        return self.builder().list(count);
    }
    pub fn dictionary(self: *RejectedErrorDataBuilder, count: u32) ControllerError!void {
        return self.builder().dictionary(count);
    }
    pub fn clear(self: *RejectedErrorDataBuilder) ControllerError!void {
        return self.builder().clear();
    }
    pub fn seal(self: *RejectedErrorDataBuilder) ControllerError!void {
        return self.builder().seal();
    }
    pub fn advance(self: *RejectedErrorDataBuilder) ControllerError!RejectionProgress {
        return switch (try self.builder().advance()) {
            .completed => .completed,
            .yielded => .yielded,
            .parked => error.InvalidValue,
        };
    }
};
pub fn CapacityFailure(comptime Spec: type) type {
    comptime {
        if (@sizeOf(Spec.State) == 0 or @sizeOf(Spec.State) > abi.max_port_state_bytes or @alignOf(Spec.State) > 64)
            @compileError("ecl-native: invalid capacity failure state size or alignment");
        if (@TypeOf(Spec.init) != fn () Spec.State or
            @TypeOf(Spec.step) != fn (*Spec.State, *RejectedOpen) RejectionResult or
            @TypeOf(Spec.retire) != fn (*Spec.State, *RejectedOpen) bool)
            @compileError("ecl-native: invalid capacity failure lifecycle signatures");
    }
    return opaque {
        const wire: abi.CapacityFailureDefinition = .{
            .state_size = @sizeOf(Spec.State),
            .state_alignment = @alignOf(Spec.State),
            .init_state = initialize,
            .step = step,
            .retire = retire,
        };
        pub fn definition() *const abi.CapacityFailureDefinition {
            return &wire;
        }
        fn initialize(raw: *anyopaque) callconv(.c) void {
            const state: *Spec.State = @ptrCast(@alignCast(raw));
            state.* = Spec.init();
        }
        fn step(raw: *anyopaque, table: *const abi.CooperativeTable, context: *anyopaque) callconv(.c) abi.CooperativeProgress {
            var state: CooperativeState = .{ .table = table, .context = context };
            const rejected: *RejectedOpen = @ptrCast(&state);
            const progress = Spec.step(@ptrCast(@alignCast(raw)), rejected) catch |err| {
                switch (err) {
                    error.OutOfMemory => rejected.failOutOfMemory(),
                    error.Cancelled => if (!rejected.cancelled()) rejected.fail(.contract, "rejection cancelled without a request"),
                    error.Failed => rejected.fail(.io, "opening rejection failed"),
                    error.InvalidValue => rejected.fail(.contract, "invalid opening rejection operation"),
                }
                return .completed;
            };
            return switch (progress) {
                .completed => .completed,
                .yielded => .yielded,
            };
        }
        fn retire(raw: *anyopaque, table: *const abi.CooperativeTable, context: *anyopaque) callconv(.c) bool {
            var state: CooperativeState = .{ .table = table, .context = context };
            return Spec.retire(@ptrCast(@alignCast(raw)), @ptrCast(&state));
        }
    };
}
