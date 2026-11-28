//! The final result of an exchange, and the publication of that result to at
//! most one claimant. Every adapter uses this code.
const std = @import("std");
const heap = @import("heap.zig");
const scheduler = @import("scheduler.zig");
const messages = @import("port_messages.zig");
const Publication = @import("port_resource.zig").Publication;
const Failure = @import("port_bytes.zig").Failure;
const diagnostics = @import("port_error_data.zig");
const Value = @import("value.zig").Value;

pub const Terminal = union(enum) { success, cancelled, failed: Failure };
pub const Completion = union(enum) { pending, ready, cancelled, failed: diagnostics.Observation };
pub const Claim = union(enum) { pending, claimed, value: Value, cancelled, failed: diagnostics.Observation };

/// A token for a failure that an extension prepared in advance. The token
/// points into the issuing exchange's result without a reference, and it stays
/// valid until the result is released. The failure's report and diagnostics
/// cannot change after `prepareFailure` creates them.
pub const PreparedFailure = opaque {};
const Choice = struct {
    failure: Failure,
    details: *diagnostics.Owned,
    next: ?*Choice = null,
    fn capability(self: *Choice) *const PreparedFailure {
        return @ptrCast(self);
    }
};
const max_failure_choices = 32;
const State = struct {
    host: *const heap.HostCleanup,
    mutex: std.Io.Mutex = .init,
    phase: union(enum) { running, frozen, terminal: Terminal } = .running,
    details: ?*diagnostics.Owned = null,
    choices: struct { first: ?*Choice = null, last: ?*Choice = null, count: usize = 0, selected: ?*Choice = null } = .{},
    value: union(enum) { available: *messages.Envelope, claimed, discarded, rejected },

    /// Returns the diagnostics of the final failure: those of the selected
    /// prepared failure, or else the replaced diagnostics. The caller must hold
    /// `mutex`.
    fn diagnosticView(self: *const State) ?*const diagnostics.View {
        return if (self.choices.selected) |choice| choice.details.view() else if (self.details) |details| details.view() else null;
    }

    fn capability(self: *State) *Result {
        return @ptrCast(self);
    }
};

/// The result of one exchange. The exchange owns the result until every
/// reader of the result and the controller have released it. Completing the
/// result neither consumes the value nor drains the transport.
pub const Result = opaque {
    fn state(self: *Result) *State {
        return @ptrCast(@alignCast(self));
    }
    pub fn create(host: *const heap.HostCleanup) error{OutOfMemory}!*Result {
        const owned = try host.allocator().create(State);
        errdefer host.allocator().destroy(owned);
        const initial = try messages.Envelope.empty(host);
        owned.* = .{ .host = host, .value = .{ .available = initial } };
        return owned.capability();
    }
    /// Destroys the result. The owning exchange must first have waited for
    /// every user of the result to finish.
    pub fn release(self: *Result) void {
        const owned = self.state();
        if (owned.value == .available) owned.value.available.release();
        if (owned.details) |details| details.release();
        var choice = owned.choices.first;
        // This loop is bounded because there are at most `max_failure_choices`
        // records. Releasing diagnostics only queues their values for
        // retirement in the issuing release domain, so each release is bounded
        // work.
        while (choice) |current| {
            choice = current.next;
            current.details.release();
            owned.host.allocator().destroy(current);
        }
        owned.host.allocator().destroy(owned);
    }
    /// Replaces the result value with `incoming`, and returns whether it did.
    /// When it returns true, the result owns `incoming`. When it returns false,
    /// the caller still owns `incoming`. The previous value, including any
    /// ports that were not yet published, is released outside the state lock.
    pub fn replace(self: *Result, incoming: *messages.Envelope) bool {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        if (owned.phase != .running or owned.value != .available) {
            std.Io.Threaded.mutexUnlock(&owned.mutex);
            return false;
        }
        const previous = owned.value.available;
        owned.value = .{ .available = incoming };
        std.Io.Threaded.mutexUnlock(&owned.mutex);
        previous.release();
        return true;
    }
    /// Replaces the diagnostics with `incoming`, and returns whether it did.
    /// When it returns true, the result owns `incoming`. When it returns false,
    /// the caller still owns `incoming`. The diagnostics are released only by
    /// `release`, even after closing the exchange has discarded the result
    /// value.
    pub fn replaceDetails(self: *Result, incoming: *diagnostics.Owned) bool {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        if (owned.phase != .running) {
            std.Io.Threaded.mutexUnlock(&owned.mutex);
            return false;
        }
        const previous = owned.details;
        owned.details = incoming;
        std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (previous) |details| details.release();
        return true;
    }
    /// Records a failure that the extension may select later. On success, the
    /// result owns `details`. On failure, the caller still owns `details`. The
    /// report and the diagnostics are both allocated here, before a commit can
    /// call `freeze`, so selecting the failure later never allocates.
    pub fn prepareFailure(self: *Result, failure: Failure, details: *diagnostics.Owned) error{ OutOfMemory, InvalidState, Overflow }!void {
        const owned = self.state();
        const choice = try owned.host.allocator().create(Choice);
        errdefer owned.host.allocator().destroy(choice);
        choice.* = .{ .failure = failure, .details = details };
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (owned.phase != .running) return error.InvalidState;
        if (owned.choices.count == max_failure_choices) return error.Overflow;
        if (owned.choices.last) |last| last.next = choice else owned.choices.first = choice;
        owned.choices.last = choice;
        owned.choices.count += 1;
    }
    pub fn preparedFailure(self: *Result) ?*const PreparedFailure {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (owned.phase != .running) return null;
        return if (owned.choices.last) |choice| choice.capability() else null;
    }
    /// Selects the prepared failure that `token` identifies, and returns it, or
    /// returns null if the token is not one of this result's prepared failures.
    /// Selection does not allocate and does not change any value. The token
    /// comes from an extension, so this function compares it with this
    /// result's own records before it dereferences anything.
    pub fn selectFailure(self: *Result, token: *const PreparedFailure) ?Failure {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (owned.phase != .frozen or owned.choices.selected != null) return null;
        var cursor = owned.choices.first;
        while (cursor) |choice| : (cursor = choice.next) {
            if (choice.capability() != token) continue;
            owned.choices.selected = choice;
            return choice.failure;
        }
        return null;
    }
    /// Fixes the current result value before the operation does work that
    /// cannot be undone, and returns whether it did. The value must contain no
    /// ports. When this function returns false, the current result is
    /// unchanged. After it returns true, nothing may allocate a new result or
    /// publish ports that are attached to the result.
    pub fn freeze(self: *Result) bool {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        if (owned.phase == .terminal or owned.value != .available) {
            std.Io.Threaded.mutexUnlock(&owned.mutex);
            return false;
        }
        const view = owned.value.available.borrow();
        const permitted = view.attachments().len == 0;
        if (permitted) owned.phase = .frozen;
        std.Io.Threaded.mutexUnlock(&owned.mutex);
        view.release();
        return permitted;
    }
    pub fn mutable(self: *Result) bool {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        return owned.phase == .running and owned.value == .available;
    }
    /// Records the final outcome. The caller must call this only after the
    /// controller has returned and has acknowledged any cancellation. The first
    /// call decides the outcome, and later calls cannot change it.
    pub fn complete(self: *Result, terminal: Terminal) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (owned.phase != .terminal) owned.phase = .{ .terminal = terminal };
    }
    pub fn completion(self: *Result) Completion {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        defer std.Io.Threaded.mutexUnlock(&owned.mutex);
        return switch (owned.phase) {
            .running, .frozen => .pending,
            .terminal => |terminal| switch (terminal) {
                .success => .ready,
                .cancelled => .cancelled,
                .failed => |failure| .{ .failed = .{ .report = failure, .details = owned.diagnosticView() } },
            },
        };
    }
    pub fn discard(self: *Result) void {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        const discarded = if (owned.value == .available) owned.value.available else null;
        if (discarded != null) owned.value = .discarded;
        std.Io.Threaded.mutexUnlock(&owned.mutex);
        if (discarded) |item| item.release();
    }
    /// Claims the result value for `scope`. The caller must reserve output
    /// capacity first. On success, the function publishes every port that is
    /// attached to the value and claims the value in one atomic step. On an
    /// allocation failure or a task scope failure, the result keeps the value.
    /// When the claim is rejected, because the outcome is cancellation or
    /// because a port's publication authority was revoked, the value is
    /// discarded. Only one
    /// caller can claim the value, even a value that contains only scalars.
    pub fn claim(self: *Result, scope: *scheduler.TaskScope) error{ OutOfMemory, ScopeClosing, Overflow }!Claim {
        const owned = self.state();
        std.Io.Threaded.mutexLockUncancelable(&owned.mutex);
        const view = if (owned.value == .available) owned.value.available.borrow() else null;
        std.Io.Threaded.mutexUnlock(&owned.mutex);
        defer if (view) |item| item.release();
        var publication: ResultPublication = .{ .state = owned, .view = view };
        defer if (publication.consumed) |item| item.release();
        try Publication.deliver(owned.host, if (view) |item| item.attachments() else &.{}, scope, &publication);
        return publication.result;
    }
};

const ResultPublication = struct {
    state: *State,
    view: ?*messages.View,
    consumed: ?*messages.Envelope = null,
    result: Claim = .pending,
    pub fn lock(self: *@This()) void {
        std.Io.Threaded.mutexLockUncancelable(&self.state.mutex);
    }
    pub fn unlock(self: *@This()) void {
        std.Io.Threaded.mutexUnlock(&self.state.mutex);
    }
    pub fn validate(self: *@This()) bool {
        switch (self.state.phase) {
            .running, .frozen => return false,
            .terminal => |terminal| switch (terminal) {
                .success => {},
                .cancelled => {
                    if (self.state.value == .available) self.reject();
                    self.result = .cancelled;
                    return false;
                },
                .failed => |failure| {
                    self.result = .{ .failed = .{ .report = failure, .details = self.state.diagnosticView() } };
                    return false;
                },
            },
        }
        self.result = switch (self.state.value) {
            .claimed => .claimed,
            .rejected => .cancelled,
            .discarded => .{ .failed = .{ .report = Failure.init(.io, "exchange result was discarded by close") } },
            .available => .pending,
        };
        return self.state.value == .available and self.view != null and self.view.?.observes(self.state.value.available);
    }
    pub fn reject(self: *@This()) void {
        self.consumed = self.state.value.available;
        self.state.value = .rejected;
        self.result = .cancelled;
    }
    pub fn publish(self: *@This()) void {
        const item = self.state.value.available;
        self.result = .{ .value = item.value() };
        heap.retainValue(item.value());
        self.consumed = item;
        self.state.value = .claimed;
    }
};
