const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("../Page.zig");
const geometry = @import("geometry.zig");
const TreeBuilder = @import("../html/TreeBuilder.zig");
const js = @import("../js/js.zig");
const helpers = js.helpers;
const b = @import("bind.zig");
const tree = @import("tree.zig");
const forms = @import("forms.zig");
const nodes = @import("nodes.zig");
const elements = @import("elements.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;
const HostClass = js.object.HostClass;

pub const Point = struct {
    node: *Node,
    offset: u32,

    pub fn eql(x: Point, y: Point) bool {
        return x.node == y.node and x.offset == y.offset;
    }
};

pub const Range = struct {
    page: *Page,
    start: Point,
    end: Point,
    object: ?*Object = null,

    pub fn isCollapsed(r: *const Range) bool {
        return r.start.eql(r.end);
    }

    pub fn setStart(r: *Range, p: Point) void {
        r.start = p;
        if (p.node.topmost() != r.end.node.topmost() or order(p, r.end) == .gt) r.end = p;
        r.page.selectionMoved(r);
    }

    pub fn setEnd(r: *Range, p: Point) void {
        r.end = p;
        if (p.node.topmost() != r.start.node.topmost() or order(r.start, p) == .gt) r.start = p;
        r.page.selectionMoved(r);
    }

    fn trace(o: *Object, h: *js.Heap) void {
        const r: *Range = @ptrCast(@alignCast(o.data.host.ptr.?));
        if (r.page.window) |w| h.markCell(w);
    }

    fn finalize(o: *Object, gpa: Allocator) void {
        const r: *Range = @ptrCast(@alignCast(o.data.host.ptr.?));
        for (r.page.ranges.items, 0..) |x, i| if (x == r) {
            _ = r.page.ranges.swapRemove(i);
            break;
        };
        gpa.destroy(r);
    }
};

const class: HostClass = .{ .name = "Range", .trace = Range.trace, .finalize = Range.finalize };

pub fn length(n: *const Node) u32 {
    switch (n.data) {
        .text, .comment => return @intCast(forms.utf16Length(tree.textOf(n))),
        else => {},
    }
    var count: u32 = 0;
    var it = n.first_child;
    while (it) |c| : (it = c.next) count += 1;
    return count;
}

pub fn indexOf(n: *const Node) u32 {
    var count: u32 = 0;
    var it = n.prev;
    while (it) |c| : (it = c.prev) count += 1;
    return count;
}

pub fn childAt(n: *Node, offset: u32) ?*Node {
    var it = n.first_child;
    var i = offset;
    while (it) |c| : (it = c.next) {
        if (i == 0) return c;
        i -= 1;
    }
    return null;
}

pub fn order(x: Point, y: Point) std.math.Order {
    if (x.node == y.node) return std.math.order(x.offset, y.offset);
    const position = nodes.comparePosition(x.node, y.node);
    if (position & 16 != 0) {
        var child = y.node;
        while (child.parent != x.node) child = child.parent.?;
        return if (indexOf(child) < x.offset) .gt else .lt;
    }
    if (position & 8 != 0) return if (order(y, x) == .gt) .lt else .gt;
    return if (position & 4 != 0) .lt else .gt;
}

pub fn create(page: *Page, start: Point, end: Point) Error!*Range {
    const vm = page.engine.vm;
    const r = try page.gpa.create(Range);
    r.* = .{ .page = page, .start = start, .end = end };
    const o = try vm.newObjectWith(page.prototype(.Range), .platform);
    o.data = .{ .host = .{ .class = &class, .ptr = r } };
    r.object = o;
    try page.ranges.append(page.arena.allocator(), r);
    return r;
}

pub fn construct(vm: *Vm, _: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const p: Point = .{ .node = page.document.root, .offset = 0 };
    return .object((try create(page, p, p)).object.?);
}

pub fn createRange(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const p: Point = .{ .node = n, .offset = 0 };
    return .object((try create(b.pageOfNode(n), p, p)).object.?);
}

fn from(v: Value) ?*Range {
    return @ptrCast(@alignCast(b.hostPointer(v, &class) orelse return null));
}

fn this(vm: *Vm, c: *const Call) Error!*Range {
    return from(c.this) orelse vm.throwType("Illegal invocation", .{});
}

fn pointArgument(vm: *Vm, c: *const Call, i: usize) Error!Point {
    const n = try b.argNode(vm, c, i);
    const offset = try vm.toUint32(c.arg(i + 1));
    if (offset > length(n)) return b.throwDom(vm, "IndexSizeError", "There is no child at offset {d}.", .{offset});
    return .{ .node = n, .offset = offset };
}

const Property = enum(u32) { startContainer, startOffset, endContainer, endOffset, collapsed, commonAncestorContainer };

fn get(vm: *Vm, c: *const Call) Error!Value {
    const r = try this(vm, c);
    return switch (@as(Property, @fromBackingInt(c.native().magic))) {
        .startContainer => b.wrap(r.start.node),
        .startOffset => .from(r.start.offset),
        .endContainer => b.wrap(r.end.node),
        .endOffset => .from(r.end.offset),
        .collapsed => .boolean(r.isCollapsed()),
        .commonAncestorContainer => b.wrap(commonAncestor(r)),
    };
}

fn commonAncestor(r: *const Range) *Node {
    var n = r.start.node;
    while (!n.contains(r.end.node)) n = n.parent orelse return n;
    return n;
}

const Set = enum(u32) { setStart, setEnd, setStartBefore, setStartAfter, setEndBefore, setEndAfter, selectNode, selectNodeContents, collapse };

fn set(vm: *Vm, c: *const Call) Error!Value {
    const r = try this(vm, c);
    const kind: Set = @fromBackingInt(c.native().magic);
    switch (kind) {
        .setStart => r.setStart(try pointArgument(vm, c, 0)),
        .setEnd => r.setEnd(try pointArgument(vm, c, 0)),
        .collapse => {
            if (c.arg(0).truthy()) r.end = r.start else r.start = r.end;
            r.page.selectionMoved(r);
        },
        .selectNodeContents => {
            const n = try b.argNode(vm, c, 0);
            r.start = .{ .node = n, .offset = 0 };
            r.setEnd(.{ .node = n, .offset = length(n) });
        },
        else => {
            const n = try b.argNode(vm, c, 0);
            const parent = n.parent orelse return b.throwDom(vm, "InvalidNodeTypeError", "the given Node has no parent.", .{});
            const at = indexOf(n);
            switch (kind) {
                .setStartBefore => r.setStart(.{ .node = parent, .offset = at }),
                .setStartAfter => r.setStart(.{ .node = parent, .offset = at + 1 }),
                .setEndBefore => r.setEnd(.{ .node = parent, .offset = at }),
                .setEndAfter => r.setEnd(.{ .node = parent, .offset = at + 1 }),
                else => {
                    r.start = .{ .node = parent, .offset = at };
                    r.setEnd(.{ .node = parent, .offset = at + 1 });
                },
            }
        },
    }
    return .undefined;
}

fn cloneRange(vm: *Vm, c: *const Call) Error!Value {
    const r = try this(vm, c);
    return .object((try create(r.page, r.start, r.end)).object.?);
}

fn compareBoundaryPoints(vm: *Vm, c: *const Call) Error!Value {
    const r = try this(vm, c);
    const other = from(c.arg(1)) orelse return vm.throwType("parameter 2 is not of type 'Range'.", .{});
    const how = try vm.toUint32(c.arg(0));
    const mine = if (how == 0 or how == 3) r.start else r.end;
    const theirs = if (how == 0 or how == 1) other.start else other.end;
    return .int(switch (order(mine, theirs)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    });
}

fn comparePoint(vm: *Vm, c: *const Call) Error!Value {
    const r = try this(vm, c);
    const p = try pointArgument(vm, c, 0);
    const side: i32 = if (order(p, r.start) == .lt) -1 else if (order(p, r.end) == .gt) 1 else 0;
    return if (c.native().magic == 1) .boolean(side == 0) else .int(side);
}

fn intersectsNode(vm: *Vm, c: *const Call) Error!Value {
    const r = try this(vm, c);
    const n = try b.argNode(vm, c, 0);
    const parent = n.parent orelse return .true;
    const at = indexOf(n);
    return .boolean(order(.{ .node = parent, .offset = at }, r.end) == .lt and order(.{ .node = parent, .offset = at + 1 }, r.start) == .gt);
}

pub fn deleteContents(vm: *Vm, r: *Range) Error!void {
    if (r.isCollapsed()) return;
    const start = r.start;
    const end = r.end;
    if (start.node == end.node and start.node.data == .text) {
        try nodes.replaceData(vm, start.node, start.offset, end.offset - start.offset, "");
        return;
    }
    const a = b.scratch(vm);
    var doomed: std.ArrayList(*Node) = .empty;
    const top = commonAncestor(r);
    var it: ?*Node = top;
    while (it) |n| {
        const parent = n.parent;
        const inside = n != top and parent != null and order(.{ .node = parent.?, .offset = indexOf(n) }, start) != .lt and order(.{ .node = parent.?, .offset = indexOf(n) + 1 }, end) != .gt;
        if (inside) {
            try doomed.append(a, n);
            it = n.followingSkippingChildren(top);
        } else it = n.following(top);
    }
    var after = start;
    if (!start.node.contains(end.node)) {
        var n = start.node;
        while (n.parent) |p| {
            if (p.contains(end.node)) break;
            n = p;
        }
        if (n.parent) |p| after = .{ .node = p, .offset = indexOf(n) + 1 };
    }
    if (start.node.data == .text) try nodes.replaceData(vm, start.node, start.offset, std.math.maxInt(u32), "");
    for (doomed.items) |n| try tree.remove(n);
    if (end.node.data == .text and end.node != start.node) try nodes.replaceData(vm, end.node, 0, end.offset, "");
    after.offset = @min(after.offset, length(after.node));
    r.start = after;
    r.end = after;
    r.page.selectionMoved(r);
}

fn deleteCall(vm: *Vm, c: *const Call) Error!Value {
    try deleteContents(vm, try this(vm, c));
    return .undefined;
}

fn copyContents(vm: *Vm, r: *const Range) Error!*Node {
    const doc = r.start.node.document;
    const out = try doc.createNode(.fragment);
    if (r.isCollapsed()) return out;
    if (r.start.node == r.end.node and r.start.node.data == .text) {
        const whole = tree.textOf(r.start.node);
        out.append(try doc.createText(whole[forms.byteOffset(whole, r.start.offset)..forms.byteOffset(whole, r.end.offset)]));
        return out;
    }
    const top = commonAncestor(r);
    var child = top.first_child;
    while (child) |n| : (child = n.next) if (try copyPart(vm, r, n)) |copy| out.append(copy);
    return out;
}

fn copyPart(vm: *Vm, r: *const Range, n: *Node) Error!?*Node {
    const doc = n.document;
    const parent = n.parent.?;
    const at = indexOf(n);
    if (order(.{ .node = parent, .offset = at }, r.end) != .lt or order(.{ .node = parent, .offset = at + 1 }, r.start) != .gt) return null;
    if (order(.{ .node = parent, .offset = at }, r.start) != .lt and order(.{ .node = parent, .offset = at + 1 }, r.end) != .gt) return try doc.clone(n, true);
    if (n.data == .text) {
        const whole = tree.textOf(n);
        const first = if (n == r.start.node) forms.byteOffset(whole, r.start.offset) else 0;
        const last = if (n == r.end.node) forms.byteOffset(whole, r.end.offset) else whole.len;
        return try doc.createText(whole[first..last]);
    }
    const copy = try doc.clone(n, false);
    var child = n.first_child;
    while (child) |x| : (child = x.next) if (try copyPart(vm, r, x)) |part| copy.append(part);
    return copy;
}

fn takeContents(vm: *Vm, c: *const Call) Error!Value {
    const r = try this(vm, c);
    const copy = try copyContents(vm, r);
    if (c.native().magic == 1) try deleteContents(vm, r);
    return b.wrap(copy);
}

pub fn insert(vm: *Vm, r: *Range, n: *Node) Error!void {
    const p = r.start;
    const collapsed = r.isCollapsed();
    const last = if (n.data == .fragment) n.last_child else n;
    if (p.node.data == .text) {
        const parent = p.node.parent orelse return b.throwDom(vm, "HierarchyRequestError", "This Range's start text node has no parent.", .{});
        const rest = if (p.offset == 0) p.node else try nodes.split(vm, p.node, p.offset);
        try tree.insert(vm, parent, n, rest);
    } else try tree.insert(vm, p.node, n, childAt(p.node, p.offset));
    if (collapsed) if (last) |l| {
        r.end = .{ .node = l.parent.?, .offset = indexOf(l) + 1 };
    };
}

fn insertNode(vm: *Vm, c: *const Call) Error!Value {
    try insert(vm, try this(vm, c), try b.argNode(vm, c, 0));
    return .undefined;
}

fn surroundContents(vm: *Vm, c: *const Call) Error!Value {
    const r = try this(vm, c);
    const n = try b.argNode(vm, c, 0);
    const copy = try copyContents(vm, r);
    try deleteContents(vm, r);
    try tree.insert(vm, n, copy, null);
    try insert(vm, r, n);
    return .undefined;
}

fn createContextualFragment(vm: *Vm, c: *const Call) Error!Value {
    const r = try this(vm, c);
    var context = r.start.node;
    if (context.data != .element) context = context.parent orelse context;
    const doc = context.document;
    if (context.data != .element or context.isTag(.html)) context = try doc.createElement("body");
    const fragment = try b.wrap(try TreeBuilder.parseFragment(doc, context, try r.page.arena.allocator().dupe(u8, try b.argString(vm, c, 0))));
    _ = try tree.upgradeTree(vm, &.{ .this = .undefined, .args = &.{fragment}, .callee = undefined });
    return fragment;
}

pub fn text(a: Allocator, r: *const Range) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const top = commonAncestor(r);
    var it: ?*Node = top;
    while (it) |n| : (it = n.following(top)) {
        if (n.data != .text) continue;
        const whole = n.data.text.items;
        const end_point: Point = .{ .node = n, .offset = length(n) };
        if (order(end_point, r.start) == .lt) continue;
        if (order(.{ .node = n, .offset = 0 }, r.end) == .gt) break;
        const first = if (n == r.start.node) forms.byteOffset(whole, r.start.offset) else 0;
        const last = if (n == r.end.node) forms.byteOffset(whole, r.end.offset) else whole.len;
        if (last > first) try out.appendSlice(a, whole[first..last]);
    }
    return out.items;
}

fn toText(vm: *Vm, c: *const Call) Error!Value {
    return b.text(vm, try text(b.scratch(vm), try this(vm, c)));
}

fn rects(vm: *Vm, c: *const Call) Error!Value {
    const r = try this(vm, c);
    const list = try geometry.rectsOfRange(r.page, b.scratch(vm), r);
    if (c.native().magic == 1) {
        const out = try vm.newArray(&.{});
        for (list) |x| try out.push(&vm.heap, try elements.rectObject(vm, r.page, x.x, x.y, x.width, x.height));
        return .object(out);
    }
    if (list.len == 0) return elements.rectObject(vm, r.page, 0, 0, 0, 0);
    var all = list[0];
    for (list[1..]) |x| all = all.join(x);
    return elements.rectObject(vm, r.page, all.x, all.y, all.width, all.height);
}

pub fn inserted(page: *Page, n: *Node) void {
    const parent = n.parent.?;
    const at = indexOf(n);
    for (page.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| if (p.node == parent and p.offset > at) {
        p.offset += 1;
    };
}

pub fn removing(page: *Page, n: *Node) void {
    const parent = n.parent.?;
    const at = indexOf(n);
    for (page.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| {
        if (n.contains(p.node)) {
            p.* = .{ .node = parent, .offset = at };
        } else if (p.node == parent and p.offset > at) p.offset -= 1;
    };
}

pub fn replaced(page: *Page, n: *Node, start: usize, len: usize, new: usize) void {
    for (page.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| {
        if (p.node != n or p.offset <= start) continue;
        p.offset = @intCast(if (p.offset <= start +| len) start else p.offset - len + new);
    };
}

pub fn dataChanged(page: *Page, n: *Node) void {
    if (page.range_adjusted) return;
    for (page.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| if (p.node == n) {
        p.offset = 0;
    };
}

pub fn split(page: *Page, n: *Node, rest: *Node, offset: usize) void {
    for (page.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| if (p.node == n and p.offset > offset) {
        p.* = .{ .node = rest, .offset = p.offset - @as(u32, @intCast(offset)) };
    };
}

const selection_class: HostClass = .{ .name = "Selection", .trace = traceSelection };

fn traceSelection(o: *Object, h: *js.Heap) void {
    const page: *Page = @ptrCast(@alignCast(o.data.host.ptr.?));
    if (page.window) |w| h.markCell(w);
}

pub fn selectionOf(vm: *Vm, page: *Page) Error!Value {
    if (page.selection_object) |o| return .object(o);
    const o = try vm.newObjectWith(page.prototype(.Selection), .platform);
    o.data = .{ .host = .{ .class = &selection_class, .ptr = page } };
    page.selection_object = o;
    return .object(o);
}

fn thisPage(vm: *Vm, c: *const Call) Error!*Page {
    return @ptrCast(@alignCast(b.hostPointer(c.this, &selection_class) orelse return vm.throwType("Illegal invocation", .{})));
}

pub fn select(page: *Page, anchor: Point, focus: Point) Error!void {
    const backward = order(anchor, focus) == .gt;
    const start = if (backward) focus else anchor;
    const end = if (backward) anchor else focus;
    if (page.selection) |r| if (r.start.eql(start) and r.end.eql(end) and page.selection_backward == backward) return;
    page.selection = try create(page, start, end);
    page.selection_backward = backward;
    page.selectionMoved(page.selection.?);
}

pub fn clearSelection(page: *Page) void {
    const r = page.selection orelse return;
    page.selectionMoved(r);
    page.selection = null;
}

pub fn anchorOf(page: *const Page) Point {
    return if (page.selection_backward) page.selection.?.end else page.selection.?.start;
}

pub fn focusOf(page: *const Page) Point {
    return if (page.selection_backward) page.selection.?.start else page.selection.?.end;
}

const SelectionProperty = enum(u32) { anchorNode, anchorOffset, focusNode, focusOffset, baseNode, baseOffset, extentNode, extentOffset, isCollapsed, rangeCount, type, direction };

fn getSelection(vm: *Vm, c: *const Call) Error!Value {
    const page = try thisPage(vm, c);
    const which: SelectionProperty = @fromBackingInt(c.native().magic);
    const r = page.selection orelse return switch (which) {
        .anchorNode, .focusNode, .baseNode, .extentNode => .null,
        .isCollapsed => .true,
        .type => b.atom(vm, "None"),
        .direction => b.atom(vm, "none"),
        else => .int(0),
    };
    return switch (which) {
        .anchorNode, .baseNode => b.wrap(anchorOf(page).node),
        .anchorOffset, .baseOffset => .from(anchorOf(page).offset),
        .focusNode, .extentNode => b.wrap(focusOf(page).node),
        .focusOffset, .extentOffset => .from(focusOf(page).offset),
        .isCollapsed => .boolean(r.isCollapsed()),
        .rangeCount => .int(1),
        .type => b.atom(vm, if (r.isCollapsed()) "Caret" else "Range"),
        .direction => b.atom(vm, if (page.selection_backward) "backward" else "forward"),
    };
}

const Action = enum(u32) { getRangeAt, addRange, removeRange, removeAllRanges, empty, collapse, setPosition, collapseToStart, collapseToEnd, extend, setBaseAndExtent, selectAllChildren, deleteFromDocument, containsNode, toString, modify };

fn act(vm: *Vm, c: *const Call) Error!Value {
    const page = try thisPage(vm, c);
    switch (@as(Action, @fromBackingInt(c.native().magic))) {
        .getRangeAt => {
            const r = page.selection orelse return b.throwDom(vm, "IndexSizeError", "0 is not a valid index.", .{});
            return .object(r.object.?);
        },
        .addRange => {
            const r = from(c.arg(0)) orelse return vm.throwType("parameter 1 is not of type 'Range'.", .{});
            if (page.selection != null or r.start.node.document != page.document) return .undefined;
            page.selection = r;
            page.selection_backward = false;
            page.selectionMoved(r);
        },
        .removeRange, .removeAllRanges, .empty => clearSelection(page),
        .collapse, .setPosition => {
            if (c.arg(0).isNullish()) {
                clearSelection(page);
                return .undefined;
            }
            const p = try pointArgument(vm, c, 0);
            if (p.node.document == page.document) try select(page, p, p);
        },
        .collapseToStart, .collapseToEnd => |kind| {
            const r = page.selection orelse return b.throwDom(vm, "InvalidStateError", "There is no selection.", .{});
            const p = if (kind == .collapseToStart) r.start else r.end;
            try select(page, p, p);
        },
        .extend => {
            if (page.selection == null) return b.throwDom(vm, "InvalidStateError", "This Selection object doesn't have any Ranges.", .{});
            try select(page, anchorOf(page), try pointArgument(vm, c, 0));
        },
        .setBaseAndExtent => {
            const anchor = try pointArgument(vm, c, 0);
            try select(page, anchor, try pointArgument(vm, c, 2));
        },
        .selectAllChildren => {
            const n = try b.argNode(vm, c, 0);
            try select(page, .{ .node = n, .offset = 0 }, .{ .node = n, .offset = length(n) });
        },
        .deleteFromDocument => if (page.selection) |r| try deleteContents(vm, r),
        .containsNode => {
            const r = page.selection orelse return .false;
            const n = try b.argNode(vm, c, 0);
            const parent = n.parent orelse return .false;
            const before = order(.{ .node = parent, .offset = indexOf(n) }, r.start);
            const after = order(.{ .node = parent, .offset = indexOf(n) + 1 }, r.end);
            if (c.arg(1).truthy()) return .boolean(order(.{ .node = parent, .offset = indexOf(n) }, r.end) != .gt and order(.{ .node = parent, .offset = indexOf(n) + 1 }, r.start) != .lt);
            return .boolean(before != .lt and after != .gt);
        },
        .toString => return if (page.selection) |r| b.text(vm, try text(b.scratch(vm), r)) else vm.name(.empty),
        .modify => {
            const forward = !std.mem.eql(u8, try b.string(vm, c.arg(1)), "backward") and !std.mem.eql(u8, try b.string(vm, c.arg(1)), "left");
            if (page.selection == null) return .undefined;
            const to = @import("editing.zig").step(page, focusOf(page), forward) orelse return .undefined;
            try select(page, if (std.mem.eql(u8, try b.string(vm, c.arg(0)), "extend")) anchorOf(page) else to, to);
        },
    }
    return .undefined;
}

pub fn install(vm: *Vm, page: *Page) Error!void {
    for (std.enums.values(Property)) |p| try nodes.accessor(vm, page, .Range, @tagName(p), get, null, @backingInt(p));
    for (std.enums.values(Set)) |p| try nodes.method(vm, page, .Range, @tagName(p), set, if (p == .setStart or p == .setEnd) 2 else 1, @backingInt(p));
    try nodes.method(vm, page, .Range, "cloneRange", cloneRange, 0, 0);
    try nodes.method(vm, page, .Range, "detach", helpers.returnUndefined, 0, 0);
    try nodes.method(vm, page, .Range, "compareBoundaryPoints", compareBoundaryPoints, 2, 0);
    try nodes.method(vm, page, .Range, "comparePoint", comparePoint, 2, 0);
    try nodes.method(vm, page, .Range, "isPointInRange", comparePoint, 2, 1);
    try nodes.method(vm, page, .Range, "intersectsNode", intersectsNode, 1, 0);
    try nodes.method(vm, page, .Range, "deleteContents", deleteCall, 0, 0);
    try nodes.method(vm, page, .Range, "cloneContents", takeContents, 0, 0);
    try nodes.method(vm, page, .Range, "extractContents", takeContents, 0, 1);
    try nodes.method(vm, page, .Range, "insertNode", insertNode, 1, 0);
    try nodes.method(vm, page, .Range, "surroundContents", surroundContents, 1, 0);
    try nodes.method(vm, page, .Range, "createContextualFragment", createContextualFragment, 1, 0);
    try nodes.method(vm, page, .Range, "toString", toText, 0, 0);
    try nodes.method(vm, page, .Range, "getBoundingClientRect", rects, 0, 0);
    try nodes.method(vm, page, .Range, "getClientRects", rects, 0, 1);
    for ([_][]const u8{ "START_TO_START", "START_TO_END", "END_TO_END", "END_TO_START" }, 0..) |name, i| {
        for ([_]*Object{ page.prototype(.Range), page.constructors[@backingInt(@import("interfaces.zig").Interface.Range)].? }) |o| try js.helpers.constant(vm, o, name, .int(@intCast(i)));
    }
    for (std.enums.values(SelectionProperty)) |p| try nodes.accessor(vm, page, .Selection, @tagName(p), getSelection, null, @backingInt(p));
    for (std.enums.values(Action)) |p| try nodes.method(vm, page, .Selection, @tagName(p), act, 0, @backingInt(p));
}
