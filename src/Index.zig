//! Finds elements of a document by the value of an attribute, for pages that ask for that again and again.
//! It is kept up to date as the document changes, and only answers when it is certain.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const Node = dom.Node;

const Index = @This();

names: [4]Name = @splat(.{}),
is_active: bool = false,
/// Has a bit for the length of every indexed name, as most attributes can be told apart by that.
lengths: u64 = 0,

const wanted = 8;

const FastStringContext = struct {
    pub fn hash(_: FastStringContext, s: []const u8) u64 {
        var h: u64 = 0xcbf29ce484222325;
        for (s) |c| h = (h ^ c) *% 0x100000001b3;
        return h ^ (h >> 32);
    }
    pub fn eql(_: FastStringContext, a: []const u8, b: []const u8) bool {
        return a.len == b.len and (a.ptr == b.ptr or std.mem.eql(u8, a, b));
    }
};

const Name = struct {
    text: []const u8 = "",
    is_class: bool = false,
    asked: u32 = 0,
    values: ?std.HashMapUnmanaged([]const u8, Holder, FastStringContext, 80) = null,

    fn change(n: *Name, arena: Allocator, node: *Node, value: []const u8, change_by: Change) void {
        if (n.values == null) return;
        if (!n.is_class) return n.changeOne(arena, node, value, change_by);
        var words = std.mem.tokenizeAny(u8, value, whitespace);
        while (words.next()) |w| n.changeOne(arena, node, w, change_by);
    }

    fn changeOne(n: *Name, arena: Allocator, node: *Node, value: []const u8, change_by: Change) void {
        const values = &n.values.?;
        switch (change_by) {
            .add => {
                const e = values.getOrPut(arena, value) catch return n.forget();
                if (!e.found_existing) e.value_ptr.* = .{ .node = node, .count = 1 } else {
                    e.value_ptr.node = if (e.value_ptr.count == 0) node else null;
                    e.value_ptr.count += 1;
                }
            },
            .remove => {
                const h = values.getPtr(value) orelse return n.forget();
                if (h.count == 0) return n.forget();
                h.count -= 1;
                h.node = null;
            },
        }
    }

    fn forget(n: *Name) void {
        n.* = .{};
    }
};

const Change = enum { add, remove };

/// `node` is only known while it is the only one with the value.
const Holder = struct { node: ?*Node, count: u32 };

fn bitFor(name: []const u8) u64 {
    return @as(u64, 1) << @intCast(@min(name.len, 63));
}

pub const Answer = union(enum) { unknown, none, only: *Node };

const whitespace = " \t\r\n\x0c";

pub fn find(x: *Index, doc: *dom.Document, name: []const u8, value: []const u8) Answer {
    if (value.len == 0) return .unknown;
    const n = for (&x.names) |*n| {
        if (dom.same(n.text, name)) break n;
    } else blk: {
        const n = for (&x.names) |*n| {
            if (n.text.len == 0) break n;
        } else return .unknown;
        n.* = .{ .text = name, .is_class = std.mem.eql(u8, name, "class") };
        break :blk n;
    };
    if (n.values == null) {
        n.asked += 1;
        if (n.asked < wanted) return .unknown;
        n.values = .empty;
        x.is_active = true;
        x.lengths |= bitFor(name);
        var it: ?*Node = doc.root;
        while (it) |node| : (it = node.following(doc.root)) if (node.attr(name)) |v| n.change(doc.arena, node, v, .add);
        if (n.values == null) return .unknown;
    }
    const h = n.values.?.get(value) orelse return .none;
    if (h.count == 0) return .none;
    return .{ .only = h.node orelse return .unknown };
}

/// Takes a tree that has just become part of the document, or is about to leave it.
pub fn treeChanged(x: *Index, doc: *dom.Document, root: *Node, by: Change) void {
    if (!x.is_active or root.scope != .document) return;
    x.treeChangedConnected(doc, root, by);
}

pub fn treeChangedConnected(x: *Index, doc: *dom.Document, root: *Node, by: Change) void {
    if (!x.is_active) return;
    var it: ?*Node = root;
    while (it) |node| : (it = node.following(root)) {
        const e = node.element() orelse continue;
        for (e.attributes.items) |a| if (x.lengths & bitFor(a.name) != 0) for (&x.names) |*n| {
            if (n.values != null and dom.same(n.text, a.name)) n.change(doc.arena, node, a.value, by);
        };
    }
}

pub fn attributeChanged(x: *Index, node: *Node, name: []const u8, old: ?[]const u8, new: ?[]const u8) void {
    if (x.lengths & bitFor(name) == 0) return;
    const n = for (&x.names) |*n| {
        if (n.values != null and dom.same(n.text, name)) break n;
    } else return;
    if (node.scope != .document) return;
    if (old) |v| n.change(node.document.arena, node, v, .remove);
    if (new) |v| n.change(node.document.arena, node, v, .add);
}

test "an index follows the document" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try dom.Document.create(a);
    const list = try doc.createElement("ul");
    doc.root.append(list);
    var items: [20]*Node = undefined;
    for (&items, 0..) |*item, i| {
        item.* = try doc.createElement("li");
        try item.*.setAttribute(a, "class", if (i == 3) "one  only" else "one");
        try item.*.setAttribute(a, "data-id", try std.fmt.allocPrint(a, "{d}", .{i}));
        list.append(item.*);
    }
    const x = &doc.index;
    for (0..wanted - 1) |_| for ([_][]const u8{ "class", "data-id" }) |name| try std.testing.expectEqual(Answer.unknown, x.find(doc, name, "5"));
    try std.testing.expectEqual(Answer{ .only = items[5] }, x.find(doc, "data-id", "5"));
    try std.testing.expectEqual(Answer.none, x.find(doc, "data-id", "50"));
    try std.testing.expectEqual(Answer.unknown, x.find(doc, "class", "one"));
    try std.testing.expectEqual(Answer{ .only = items[3] }, x.find(doc, "class", "only"));
    items[5].remove();
    try std.testing.expectEqual(Answer.none, x.find(doc, "data-id", "5"));
    list.insertBefore(items[5], items[0]);
    try std.testing.expectEqual(Answer{ .only = items[5] }, x.find(doc, "data-id", "5"));
    try items[6].setAttribute(a, "data-id", "5");
    try std.testing.expectEqual(Answer.unknown, x.find(doc, "data-id", "5"));
    items[5].removeAttribute("data-id");
    try std.testing.expectEqual(Answer.unknown, x.find(doc, "data-id", "5"));
    try std.testing.expectEqual(Answer.none, x.find(doc, "data-id", "6"));
    try items[3].setAttribute(a, "class", "one");
    try std.testing.expectEqual(Answer.none, x.find(doc, "class", "only"));
    list.remove();
    try std.testing.expectEqual(Answer.none, x.find(doc, "class", "one"));
}
