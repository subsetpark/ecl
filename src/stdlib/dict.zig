//! Host primitives for the `dict` module, which imports them.
//!
//! The words that read a dict's representation, and the words that rebuild a
//! dict whose size the user controls, call the shared host dict primitives.
//! `update`, which applies a quotation, calls the core combinator
//! implementation. The derived words (`pairs`, `from-pairs`, `map`, ...) are
//! ECL definitions in `dict.ecl`, which re-exports every word here under its
//! public name.
const value = @import("../value.zig");
const heap = @import("../heap.zig");
const list = @import("../list.zig");
const intern = @import("../intern.zig");
const env = @import("../env.zig");
const machine = @import("../machine.zig");
const combinators = @import("../combinators.zig");
const dict_kernels = @import("../kernel_dict.zig");
const dict_storage = @import("../dict.zig");

const Value = value.Value;
const Fiber = machine.Fiber;
const MachineError = machine.MachineError;

/// The module's documentation, which `module-doc` reflects.
pub const doc =
    \\Host primitives for the `dict` module. A failure inside one of them reports its `dict.core`
    \\name.
;

pub const words = [_]env.BuiltinWord{
    .{
        .name = "at-or",
        .effect = "dict keys default -- values",
        .doc = "Return a list indexing into `dict` for each element of `keys`, replacing any missing keys with `default`.",
        .primitive = valuesAtOr,
    },
    .{
        .name = "size",
        .effect = "dict -- count",
        .doc = "Return the number of keys in `dict`.",
        .primitive = dict_kernels.sizeForModule,
    },
    .{
        .name = "keys",
        .effect = "dict -- keys",
        .doc = "Return a list of the keys in `dict`.",
        .primitive = dict_kernels.keysForModule,
    },
    .{
        .name = "vals",
        .effect = "dict -- values",
        .doc = "Return a list of the `values` in `dict`.",
        .primitive = dict_kernels.valsForModule,
    },
    .{
        .name = "get",
        .effect = "dict key default -- value",
        .doc = "Return the value in `dict` at `key`, or `default` if `key` isn't present.",
        .primitive = get,
    },
    .{
        .name = "has?",
        .effect = "dict key -- bool",
        .doc = "Return 1 if `key` is in `dict`.",
        .primitive = dict_kernels.hasForModule,
    },
    .{
        .name = "at",
        .effect = "dict keys -- values",
        .doc = "Return a list indexing into `dict` for each element of `keys`.",
        .primitive = valuesAt,
    },
    .{
        .name = "merge",
        .effect = "left right -- dict",
        .doc = "Merge `left` and `right`. For a key present in both `left` and `right`, `dict` contains the value from `right`.",
        .primitive = dict_kernels.mergeForModule,
    },
    .{
        .name = "associate",
        .effect = "key value -- dict",
        .doc = "Build a one-entry dictionary associating `key` with `value`.",
        .primitive = associate,
    },
    .{
        .name = "from-kvs",
        .effect = "kvs -- dict",
        .doc = "Build a dictionary from a list of key-values arranged like `[k v k v ...]`.",
        .primitive = fromKvs,
    },
    .{
        .name = "zip",
        .effect = "keys values -- dict",
        .doc = "Build a dictionary from key and value lists of equal length.",
        .primitive = dict_kernels.zipForModule,
    },
    .{
        .name = "put",
        .effect = "dict key value -- dict",
        .doc = "Return `dict` with `key` associated with `value`.",
        .primitive = dict_kernels.putForModule,
    },
    .{
        .name = "update",
        .effect = "dict keys (q: value -- value) -- updated",
        .doc = "Return `dict` where `q` has been applied to the values corresponding to each key in `keys`.",
        .primitive = combinators.updateDictKeysForModule,
    },
    .{
        .name = "take",
        .effect = "dict keys -- dict",
        .doc = "Return a dictionary containing only the entries in `dict` corresponding to `keys`, in the order of `keys`. A key that occurs more than once in `keys` takes the position of its first occurrence, and a key absent from `dict` is skipped.",
        .primitive = take,
    },
    .{
        .name = "del",
        .effect = "dict keys -- dict",
        .doc = "Return a dictionary containing the entries in `dict`, less those corresponding to `keys`.",
        .primitive = del,
    },
    .{
        .name = "merge-with",
        .effect = "left right (q: key left-value right-value -- value) -- dict",
        .doc = "Merge `left` and `right`, resolving key collisions with `q`.",
        .primitive = mergeWith,
    },
};

fn get(fiber: *Fiber) MachineError!void {
    try fiber.require(3);
    var fallback = try fiber.popValue();
    defer fallback.deinit();
    var key = try fiber.popValue();
    defer key.deinit();
    var dictionary = try fiber.popDict();
    defer dictionary.deinit();
    const cursor = dict_storage.FindCursor.initHeader(fiber.allocator, dictionary.borrow().dict, key.borrow());
    try fiber.startDriver(GetDriver{
        .dictionary = .init(dictionary.take()),
        .key = .init(key.take()),
        .fallback = .init(fallback.take()),
        .cursor = .init(cursor),
    });
}

/// The driver that returns one key's value, or the default. Searching a dict
/// is bounded work over its entries, which justifies a driver. Creating the
/// driver must not cost an allocation, so the driver uses the fiber's inline
/// driver storage.
const GetDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    pub const inline_driver = true;
    dictionary: heap.Owned(Value),
    key: heap.Owned(Value),
    fallback: heap.Owned(Value),
    cursor: heap.Owned(dict_storage.FindCursor),

    pub fn advance(fiber: *Fiber, self: *GetDriver) MachineError!machine.WorkProgress {
        return switch (try self.cursor.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .complete => |found| if (found) |item| present: {
                heap.retainValue(item);
                break :present .{ .output = item };
            } else .{ .output = self.fallback.take() },
        };
    }
};

fn valuesAtOr(fiber: *Fiber) MachineError!void {
    return lookupKeys(fiber, true);
}

fn valuesAt(fiber: *Fiber) MachineError!void {
    return lookupKeys(fiber, false);
}

fn lookupKeys(fiber: *Fiber, comptime with_default: bool) MachineError!void {
    try fiber.require(if (with_default) 3 else 2);
    var fallback: ?heap.OwnedValue = if (with_default) try fiber.popValue() else null;
    defer if (fallback) |*owned| owned.deinit();
    var keys = try fiber.popList();
    defer keys.deinit();
    var dictionary = try fiber.popValue();
    defer dictionary.deinit();
    if (dictionary.borrow() != .dict) return fiber.typeError("a dictionary");
    try fiber.startDriver(DictLookupDriver{
        .dictionary = .init(dictionary.take()),
        .keys = .init(keys.take()),
        .fallback = if (fallback) |*owned| .init(owned.take()) else null,
    });
}

const DictLookupDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    dictionary: heap.Owned(Value),
    keys: heap.Owned(Value),
    fallback: ?heap.Owned(Value),
    output: ?heap.Owned(heap.OwnedValueBuffer) = null,
    cursor: ?heap.Owned(dict_storage.FindCursor) = null,
    index: usize = 0,

    pub fn advance(fiber: *Fiber, self: *DictLookupDriver) MachineError!machine.WorkProgress {
        const count: usize = @intCast(self.keys.borrow().list.length());
        if (self.output == null) self.output = .init(try .init(fiber.releases, count));
        const work = fiber.workBudget();
        while (self.index < count and work.spend()) {
            if (self.cursor == null) self.cursor = .init(dict_storage.FindCursor.initHeader(
                fiber.allocator,
                self.dictionary.borrow().dict,
                list.atUnchecked(self.keys.borrow(), self.index),
            ));
            switch (try self.cursor.?.borrowMut().advance(work)) {
                .pending => {},
                .complete => |found| {
                    self.output.?.borrowMut().appendBorrowed(found orelse if (self.fallback) |*fallback| fallback.borrow() else return fiber.failMissingKey("dict.at could not find the dict key", list.atUnchecked(self.keys.borrow(), self.index)));
                    self.cursor.?.deinit(fiber.releases, fiber.allocator);
                    self.cursor = null;
                    self.index += 1;
                },
            }
        }
        if (self.index != count) return .stepped;
        const result = self.output.?.borrowMut().takeList();
        self.output = null;
        return .{ .output = result };
    }
};

fn associate(fiber: *Fiber) MachineError!void {
    try fiber.require(2);
    var associated_value = try fiber.popValue();
    defer associated_value.deinit();
    var key = try fiber.popValue();
    defer key.deinit();
    const pair = [1]dict_storage.Pair{.{ key.borrow(), associated_value.borrow() }};
    const materializer = try dict_storage.Materializer.init(
        fiber.allocator,
        &pair,
        false,
    );
    try fiber.startDriver(AssociateDriver{
        .key = .init(key.take()),
        .associated_value = .init(associated_value.take()),
        .materializer = .init(materializer),
    });
}

const AssociateDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    key: heap.Owned(Value),
    associated_value: heap.Owned(Value),
    materializer: heap.Owned(dict_storage.Materializer),

    pub fn advance(fiber: *Fiber, self: *AssociateDriver) MachineError!machine.WorkProgress {
        return switch (try self.materializer.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .duplicate_key => unreachable,
            .complete => |dictionary| .{ .output = dictionary },
        };
    }
};

fn fromKvs(fiber: *Fiber) MachineError!void {
    var entries = try fiber.popValue();
    defer entries.deinit();
    if (entries.borrow() != .list) return fiber.typeError("a flat key/value list");
    const count: usize = @intCast(entries.borrow().list.length());
    if (count % 2 != 0) {
        return fiber.fail(.contract, "dict.from-kvs requires an even-length key/value list");
    }
    const flat_pairs = try fiber.allocator.alloc(dict_storage.Pair, count / 2);
    try fiber.startDriver(FromFlatDriver{
        .entries = .init(entries.take()),
        .pairs = .init(flat_pairs),
    });
}

const FromFlatDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    entries: heap.Owned(Value),
    pairs: heap.Owned([]dict_storage.Pair),
    index: usize = 0,
    materializer: ?heap.Owned(dict_storage.Materializer) = null,

    pub fn advance(fiber: *Fiber, self: *FromFlatDriver) MachineError!machine.WorkProgress {
        if (self.materializer == null) {
            const flat_pairs = self.pairs.borrow();
            const end = self.index + fiber.workBudget().take(flat_pairs.len - self.index);
            while (self.index != end) : (self.index += 1) flat_pairs[self.index] = .{
                list.atUnchecked(self.entries.borrow(), self.index * 2),
                list.atUnchecked(self.entries.borrow(), self.index * 2 + 1),
            };
            if (self.index != flat_pairs.len) return .stepped;
            self.materializer = .init(try .init(fiber.allocator, flat_pairs, true));
            return .stepped;
        }
        return switch (try self.materializer.?.borrowMut().advance(fiber.workBudget())) {
            .pending => .stepped,
            .duplicate_key => fiber.fail(.domain, "dict.from-kvs received a duplicate key"),
            .complete => |dictionary| .{ .output = dictionary },
        };
    }
};

fn take(fiber: *Fiber) MachineError!void {
    return selectKeys(fiber, true);
}

fn del(fiber: *Fiber) MachineError!void {
    return selectKeys(fiber, false);
}

fn selectKeys(fiber: *Fiber, keep: bool) MachineError!void {
    try fiber.require(2);
    var selector = try fiber.popList();
    defer selector.deinit();
    var dictionary = try fiber.popDict();
    defer dictionary.deinit();
    const count: usize = @intCast(dictionary.borrow().dict.length());
    const selected = try fiber.allocator.alloc(bool, count);
    // `startDriver` frees the driver's fields when it fails, so `selected` is
    // released here only for a failure before the driver owns it.
    const order = fiber.allocator.alloc(usize, count) catch |err| {
        fiber.allocator.free(selected);
        return err;
    };
    try fiber.startDriver(DictSelectDriver{
        .dictionary = .init(dictionary.take()),
        .selector = .init(selector.take()),
        .selected = .init(selected),
        .order = .init(order),
        .keep = keep,
    });
}

const DictSelectDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;

    const Phase = enum { initialize, find, copy, materialize };

    dictionary: heap.Owned(Value),
    selector: heap.Owned(Value),
    selected: heap.Owned([]bool),
    /// The positions of the selected entries, in the order their keys first
    /// appear in the selector. `take` copies entries in this order.
    order: heap.Owned([]usize),
    keep: bool,
    key_index: usize = 0,
    finder: ?heap.Owned(dict_storage.FindCursor) = null,
    pairs: ?heap.Owned([]dict_storage.Pair) = null,
    materializer: ?heap.Owned(dict_storage.Materializer) = null,
    phase: Phase = .initialize,
    index: usize = 0,
    selected_count: usize = 0,
    destination_index: usize = 0,

    pub fn advance(fiber: *Fiber, self: *DictSelectDriver) MachineError!machine.WorkProgress {
        const work = fiber.workBudget();
        while (!work.exhausted()) switch (self.phase) {
            .initialize => {
                if (self.index == self.selected.borrow().len) {
                    self.index = 0;
                    self.phase = .find;
                    continue;
                }
                self.selected.borrow()[self.index] = false;
                self.index += 1;
                _ = work.spend();
            },
            .find => {
                if (self.finder == null) {
                    if (self.key_index == self.selector.borrow().list.length()) {
                        const count = if (self.keep) self.selected_count else self.selected.borrow().len - self.selected_count;
                        self.pairs = .init(try fiber.allocator.alloc(dict_storage.Pair, count));
                        self.phase = .copy;
                        continue;
                    }
                    self.finder = .init(dict_storage.FindCursor.initHeader(
                        fiber.allocator,
                        self.dictionary.borrow().dict,
                        list.atUnchecked(self.selector.borrow(), self.key_index),
                    ));
                    self.key_index += 1;
                }
                if (work.exhausted()) return .stepped;
                const find_progress = try self.finder.?.borrowMut().advance(work);
                _ = work.spend();
                switch (find_progress) {
                    .pending => {},
                    .complete => {
                        if (self.finder.?.borrow().foundIndex()) |position| {
                            if (!self.selected.borrow()[position]) {
                                self.selected.borrow()[position] = true;
                                self.order.borrow()[self.selected_count] = position;
                                self.selected_count += 1;
                            }
                        }
                        self.finder.?.deinit(fiber.releases, fiber.allocator);
                        self.finder = null;
                    },
                }
            },
            .copy => {
                const limit = if (self.keep) self.selected_count else self.selected.borrow().len;
                if (self.index == limit) {
                    self.materializer = .init(try dict_storage.Materializer.initBorrowedPairs(
                        fiber.allocator,
                        self.pairs.?.borrow(),
                        false,
                    ));
                    self.phase = .materialize;
                    continue;
                }
                const position: ?usize = if (self.keep)
                    self.order.borrow()[self.index]
                else if (self.selected.borrow()[self.index]) null else self.index;
                if (position) |source| {
                    self.pairs.?.borrow()[self.destination_index] = .{
                        dict_storage.keyAt(self.dictionary.borrow().dict, source),
                        dict_storage.valueAt(self.dictionary.borrow().dict, source),
                    };
                    self.destination_index += 1;
                }
                self.index += 1;
                _ = work.spend();
            },
            .materialize => return switch (try self.materializer.?.borrowMut().advance(work)) {
                .pending => .stepped,
                .duplicate_key => unreachable,
                .complete => |result| completed: {
                    self.materializer.?.borrowMut().deinit();
                    self.materializer = null;
                    break :completed .{ .output = result };
                },
            },
        };
        return .stepped;
    }
};

fn mergeWith(fiber: *Fiber) MachineError!void {
    try fiber.require(3);
    var conflict = try fiber.popQuotation();
    defer conflict.deinit();
    var right = try fiber.popDict();
    defer right.deinit();
    var left = try fiber.popDict();
    defer left.deinit();
    const left_count: usize = @intCast(left.borrow().dict.length());
    const right_count: usize = @intCast(right.borrow().dict.length());
    const pairs_buffer = try fiber.allocator.alloc(dict_storage.Pair, left_count + right_count);
    var pairs_locally_owned = true;
    errdefer if (pairs_locally_owned) fiber.allocator.free(pairs_buffer);
    var collision_values = try heap.OwnedValueBuffer.init(fiber.releases, right_count);
    defer collision_values.deinit();
    const state = try fiber.allocator.create(MergeWithState);
    state.* = .{
        .left = .init(left.take()),
        .right = .init(right.take()),
        .quotation = .init(conflict.take().list),
        .pairs = .init(pairs_buffer),
        .collision_values = .init(collision_values.take()),
        .pair_count = left_count,
        .site = fiber.applicationSite(),
        .word = fiber.active_word,
    };
    pairs_locally_owned = false;
    try fiber.startDriver(MergeWithWorkDriver{ .state = .init(state) });
}

const MergeWithPhase = enum { copy_left, merge_right, materialize };

const MergeWithState = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    left: heap.Owned(Value),
    right: heap.Owned(Value),
    quotation: heap.Owned(*value.ListHandle),
    pairs: heap.Owned([]dict_storage.Pair),
    collision_values: heap.Owned(heap.OwnedValueBuffer),
    work: heap.Owned(MergeWithWork) = .init(.between),
    pair_count: usize,
    index: usize = 0,
    collision_index: ?usize = null,
    phase: MergeWithPhase = .copy_left,
    site: machine.ExecutionSite,
    word: intern.TraceWord,
};

const MergeWithWork = union(enum) {
    pub const owned_disposal: heap.OwnedDisposal = .retire;
    finding: dict_storage.FindCursor,
    materializing: dict_storage.Materializer,
    between,

    pub fn retire(self: *MergeWithWork, releases: *heap.ReleaseDomain) void {
        switch (self.*) {
            .finding => |*cursor| cursor.deinit(),
            .materializing => |*materializer| materializer.retire(releases),
            .between => {},
        }
        self.* = .between;
    }
};

const MergeWithApplication = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    state: heap.Owned(*MergeWithState),

    fn application(self: *MergeWithApplication) machine.Application {
        const state = self.state.borrow();
        return machine.typedApplication(self, state.quotation.borrow(), state.site, 3);
    }

    pub fn resumeApplication(
        fiber: *Fiber,
        self: *MergeWithApplication,
        window: machine.StackWindow,
        _: *machine.ApplicationContractSite,
    ) MachineError!?machine.ApplicationStep {
        fiber.active_word = self.state.borrow().word;
        fiber.chargeContinuationStep();
        const observed = window.observed(fiber.stack.items.len) orelse 0;
        if (observed != 1)
            return fiber.fail(.contract, "dict.merge-with quotation must return one value");
        var result = try fiber.popValue();
        const state = self.state.borrow();
        state.collision_values.borrowMut().appendOwned(result.take());
        const values = state.collision_values.borrow().values();
        state.pairs.borrow()[state.collision_index.?][1] = values[values.len - 1];
        state.collision_index = null;
        state.index += 1;
        try fiber.startDriver(MergeWithWorkDriver{ .state = .init(self.state.take()) });
        return null;
    }
};

const MergeWithWorkDriver = struct {
    pub const ownership: heap.DriverOwnership = .fields;
    state: heap.Owned(*MergeWithState),

    /// The driver handles its own cancellation: it sets the active word before
    /// it polls, so that a cancellation is attributed to that word.
    pub const cancellation: machine.DriverCancellation = .own;

    pub fn advance(fiber: *Fiber, self: *MergeWithWorkDriver) MachineError!machine.WorkProgress {
        fiber.active_word = self.state.borrow().word;
        try fiber.pollKernel();
        const work = fiber.workBudget();
        const state = self.state.borrow();
        while (!work.exhausted()) switch (state.phase) {
            .copy_left => {
                const count: usize = @intCast(state.left.borrow().dict.length());
                if (state.index == count) {
                    state.phase = .merge_right;
                    state.index = 0;
                    continue;
                }
                state.pairs.borrow()[state.index] = .{
                    dict_storage.keyAt(state.left.borrow().dict, state.index),
                    dict_storage.valueAt(state.left.borrow().dict, state.index),
                };
                state.index += 1;
                _ = work.spend();
            },
            .merge_right => {
                const count: usize = @intCast(state.right.borrow().dict.length());
                if (state.index == count) {
                    const materializer: dict_storage.Materializer = try .init(fiber.allocator, state.pairs.borrow()[0..state.pair_count], false);
                    state.work.borrowMut().* = .{ .materializing = materializer };
                    state.phase = .materialize;
                    continue;
                }
                const key = dict_storage.keyAt(state.right.borrow().dict, state.index);
                if (state.work.borrowMut().* != .finding) state.work.borrowMut().* = .{
                    .finding = dict_storage.FindCursor.initHeader(
                        fiber.allocator,
                        state.left.borrow().dict,
                        key,
                    ),
                };
                switch (try state.work.borrowMut().finding.advance(work)) {
                    .pending => _ = work.spend(),
                    .complete => {
                        const found = state.work.borrowMut().finding.foundIndex();
                        state.work.borrowMut().retire(fiber.releases);
                        const right_value = dict_storage.valueAt(state.right.borrow().dict, state.index);
                        if (found) |destination| {
                            state.collision_index = destination;
                            var stack = try fiber.reserveStack(3);
                            stack.pushBorrowed(key);
                            stack.pushBorrowed(state.pairs.borrow()[destination][1]);
                            stack.pushBorrowed(right_value);
                            const application_state = try fiber.allocator.create(MergeWithApplication);
                            application_state.* = .{ .state = .init(self.state.take()) };
                            try fiber.beginApplication(application_state.application(), .isolated);
                            return .completed;
                        }
                        state.pairs.borrow()[state.pair_count] = .{ key, right_value };
                        state.pair_count += 1;
                        state.index += 1;
                    },
                }
            },
            .materialize => return switch (try state.work.borrowMut().materializing.advance(work)) {
                .pending => .stepped,
                .duplicate_key => unreachable,
                .complete => |result| completed: {
                    state.work.borrowMut().retire(fiber.releases);
                    break :completed .{ .output = result };
                },
            },
        };
        return .stepped;
    }
};
