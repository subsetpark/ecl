//! The record that one finite-iteration call keeps for the word positions of
//! its quotation. The record is stored so that no step does work in proportion
//! to the length of the quotation.
const std = @import("std");
const heap = @import("heap.zig");
const value = @import("value.zig");
const machine = @import("machine.zig");
const Value = value.Value;
const Header = value.ListHandle;
const IdiomRequest = machine.IdiomRequest;

/// The record for one word position of the quotation. When the word at that
/// position submits a phrase to idiom recognition, the record holds the first
/// phrase that the word submitted during the latest publication it ran in,
/// together with the result of recognition. Otherwise the record is null.
pub const PlanEntry = ?OfferedMatch;

/// The idiom registry entry whose pattern a submitted phrase matched, or none,
/// together with the values that the match captured from the phrase. Whether
/// the entry applies still depends on the operands of each application.
pub const OfferedMatch = struct {
    /// The kind of recognition that the phrase was submitted to. This is
    /// recorded because a word dispatched at one position may submit the same
    /// phrase to a different kind of recognition.
    request: IdiomRequest,
    /// The phrase, which this record retains. Because the record holds a
    /// reference, a later phrase at the same address is this same phrase.
    phrase: *Header,
    entry: ?u16,
    constant: ?Value,
    active_word: ?u32,
    active_index: ?u32,
    /// The publication that was current when the phrase's words were read.
    /// A match describes what the words referred to at that time, so the
    /// match is valid only while this publication is still current.
    publication: u64,
};

/// The record that one finite-iteration call keeps for the words of its
/// quotation. For each word that submits a phrase, the plan stores the idiom
/// match, and every later application in the same publication reuses it. Each
/// word is still resolved when execution reaches it, so a redefinition made
/// while the call runs takes effect from the call's next element.
pub const ResolutionPlan = struct {
    /// The quotation, borrowed because the combinator holds it for the whole
    /// call.
    code: *Header,
    /// The entries, allocated when the first entry is requested.
    tree: ?*PlanTree = null,

    pub fn init(code: *Header) ResolutionPlan {
        return .{ .code = code };
    }

    /// Returns the entry for word position `index`, and creates it on first
    /// use.
    pub fn entry(self: *ResolutionPlan, allocator: std.mem.Allocator, index: u32) error{OutOfMemory}!*PlanEntry {
        const tree = self.tree orelse made: {
            const fresh = try allocator.create(PlanTree);
            fresh.* = .{ .allocator = allocator, .depth = PlanTree.depthFor(self.code.length()) };
            self.tree = fresh;
            break :made fresh;
        };
        return tree.entry(index);
    }

    /// Passes the entries to the release domain, which frees them one page or
    /// one node per step.
    pub fn retire(self: *ResolutionPlan, releases: *heap.ReleaseDomain, _: std.mem.Allocator) void {
        const tree = self.tree orelse return;
        self.tree = null;
        releases.retire(tree, &tree.retirement);
    }
};

/// A plan's entries, indexed by word position. The entries are stored in pages
/// of `page_len` entries under nodes with `fanout` children, with as many node
/// levels as the quotation's length needs. The first entry request that needs
/// a node or a page allocates and clears it, which is a constant amount of
/// work. As a result, no step does work in proportion to the length of the
/// quotation, and a plan has no fixed capacity.
const PlanTree = struct {
    const page_bits = 4;
    const page_len = 1 << page_bits;
    const fanout_bits = 6;
    const fanout = 1 << fanout_bits;
    /// The number of node levels that covers any u32 position.
    const max_depth = (32 - page_bits + fanout_bits - 1) / fanout_bits;
    const Page = [page_len]PlanEntry;
    /// An interior node. A node one level above the pages holds pages, and
    /// any higher node holds nodes.
    const Node = struct {
        nodes: [fanout]?*Node = @splat(null),
        pages: [fanout]?*Page = @splat(null),
    };

    allocator: std.mem.Allocator,
    /// The number of node levels above the pages, or zero when one page
    /// covers the quotation.
    depth: u8,
    root_page: ?*Page = null,
    root_node: ?*Node = null,
    retirement: heap.ReleaseDomain.Retirement = .{},
    /// The path that retirement is descending, with one node per level.
    // SAFETY: only the first `stack_len` frames are read, each written first.
    stack: [max_depth]struct { node: *Node, next: u8 } = undefined,
    stack_len: u8 = 0,
    retiring: bool = false,

    fn depthFor(length: u64) u8 {
        if (length <= page_len) return 0;
        const bits: u8 = @intCast(64 - @clz(length - 1));
        return @intCast((bits - page_bits + fanout_bits - 1) / fanout_bits);
    }

    fn page(self: *PlanTree, slot: *?*Page) error{OutOfMemory}!*Page {
        if (slot.*) |held| return held;
        const fresh = try self.allocator.create(Page);
        fresh.* = @splat(null);
        slot.* = fresh;
        return fresh;
    }

    fn node(self: *PlanTree, slot: *?*Node) error{OutOfMemory}!*Node {
        if (slot.*) |held| return held;
        const fresh = try self.allocator.create(Node);
        fresh.* = .{};
        slot.* = fresh;
        return fresh;
    }

    fn entry(self: *PlanTree, index: u32) error{OutOfMemory}!*PlanEntry {
        const offset = index & (page_len - 1);
        if (self.depth == 0) return &(try self.page(&self.root_page))[offset];
        var current = try self.node(&self.root_node);
        var level = self.depth;
        while (level != 1) : (level -= 1) {
            const shift: u5 = @intCast(page_bits + fanout_bits * (level - 1));
            current = try self.node(&current.nodes[(index >> shift) & (fanout - 1)]);
        }
        return &(try self.page(&current.pages[(index >> page_bits) & (fanout - 1)]))[offset];
    }

    fn retirePage(self: *PlanTree, releases: *heap.ReleaseDomain, held: *Page) void {
        for (held) |*planned| {
            if (planned.*) |candidate| releases.releaseHeader(candidate.phrase);
        }
        self.allocator.destroy(held);
    }

    /// Retires one page or one node edge per call. Returns true when the
    /// tree has been freed.
    pub fn advanceRetirement(releases: *heap.ReleaseDomain, _: std.mem.Allocator, self: *PlanTree) bool {
        if (!self.retiring) {
            self.retiring = true;
            if (self.root_page) |held| self.retirePage(releases, held);
            if (self.root_node) |held| {
                self.stack[0] = .{ .node = held, .next = 0 };
                self.stack_len = 1;
            }
            return false;
        }
        if (self.stack_len == 0) {
            self.allocator.destroy(self);
            return true;
        }
        const top = &self.stack[self.stack_len - 1];
        if (top.next == fanout) {
            self.allocator.destroy(top.node);
            self.stack_len -= 1;
            return false;
        }
        const child = top.next;
        top.next += 1;
        if (self.stack_len == self.depth) {
            if (top.node.pages[child]) |held| self.retirePage(releases, held);
        } else if (top.node.nodes[child]) |held| {
            self.stack[self.stack_len] = .{ .node = held, .next = 0 };
            self.stack_len += 1;
        }
        return false;
    }
};
