const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Page = @import("../Page.zig");
const loading = @import("loading.zig");
const geometry = @import("geometry.zig");
const js = @import("../js/js.zig");
const selector = @import("../css/selector.zig");
const TreeBuilder = @import("../html/TreeBuilder.zig");
const b = @import("bind.zig");
const events = @import("events.zig");
const tabs = @import("tabs.zig");
const tree = @import("tree.zig");
const url_parser = @import("url.zig");
const Cookies = @import("../Cookies.zig");
const forms = @import("forms.zig");
const collections = @import("collections.zig");
const range = @import("range.zig");
const Interface = @import("interfaces.zig").Interface;
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;
const helpers = js.helpers;
const NativeFn = @import("../js/function.zig").NativeFn;

pub fn accessor(vm: *Vm, page: *Page, i: Interface, name: []const u8, get: NativeFn, set: ?NativeFn, magic: u32) Error!void {
    const o = page.prototype(i);
    const key: Value = .string(try vm.intern(name));
    const g = try vm.newNative(key, get, .{ .magic = magic });
    const s: ?*Object = if (set) |f| try vm.newNative(key, f, .{ .length = 1, .magic = magic }) else null;
    try vm.defineAccessor(o, key, g, s, .{ .configurable = true, .enumerable = true });
}

pub fn method(vm: *Vm, page: *Page, i: Interface, name: []const u8, f: NativeFn, length: u32, magic: u32) Error!void {
    const key: Value = .string(try vm.intern(name));
    try vm.define(page.prototype(i), key, .object(try vm.newNative(key, f, .{ .length = length, .magic = magic })), .{ .writable = true, .configurable = true, .enumerable = true });
}

const Link = enum(u32) { parentNode, parentElement, firstChild, lastChild, previousSibling, nextSibling, firstElementChild, lastElementChild, previousElementSibling, nextElementSibling, ownerDocument, assignedSlot, shadowRoot, host };

fn link(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    return b.wrapOptional(switch (@as(Link, @fromBackingInt(c.native().magic))) {
        .parentNode => n.parent,
        .parentElement => if (n.parent) |p| (if (p.data == .element) p else null) else null,
        .firstChild => n.first_child,
        .lastChild => n.last_child,
        .previousSibling => n.prev,
        .nextSibling => n.next,
        .firstElementChild => if (n.first_child) |f| (if (f.data == .element) f else f.nextElement()) else null,
        .lastElementChild => if (n.last_child) |f| (if (f.data == .element) f else f.prevElement()) else null,
        .previousElementSibling => n.prevElement(),
        .nextElementSibling => n.nextElement(),
        .ownerDocument => if (n.data == .document) null else n.document.root,
        .assignedSlot => if (n.parent != null and n.parent.?.shadow != null) n.flatParent() else null,
        .shadowRoot => if (n.shadow) |s| (if (s.state != null and s.state.?.closed) null else s) else null,
        .host => if (n.isShadowRoot()) n.host else null,
    });
}

pub fn nodeName(vm: *Vm, n: *Node) Error!Value {
    return switch (n.data) {
        .document => b.atom(vm, "#document"),
        .fragment => b.atom(vm, "#document-fragment"),
        .text => b.atom(vm, "#text"),
        .comment => b.atom(vm, "#comment"),
        .doctype => |d| b.atom(vm, d),
        .element => |e| blk: {
            if (e.namespace != .html) break :blk b.atom(vm, e.name);
            var buffer: [64]u8 = undefined;
            if (e.name.len > buffer.len) break :blk b.text(vm, try std.ascii.allocUpperString(b.scratch(vm), e.name));
            break :blk b.atom(vm, std.ascii.upperString(&buffer, e.name));
        },
    };
}

fn getNodeName(vm: *Vm, c: *const Call) Error!Value {
    return nodeName(vm, try b.thisNode(vm, c));
}

fn getNodeType(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    return .int(switch (n.data) {
        .element => 1,
        .text => 3,
        .comment => 8,
        .document => 9,
        .doctype => 10,
        .fragment => 11,
    });
}

fn getData(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    return switch (n.data) {
        .text, .comment => b.text(vm, tree.textOf(n)),
        else => .null,
    };
}

fn setData(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    switch (n.data) {
        .text, .comment => try tree.setData(n, if (c.arg(0) == .null) "" else try b.string(vm, c.arg(0))),
        else => {},
    }
    return .undefined;
}

fn getTextContent(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    switch (n.data) {
        .text, .comment => return b.text(vm, tree.textOf(n)),
        .document, .doctype => return .null,
        else => {},
    }
    if (n.first_child) |only| if (only.next == null and only.data == .text) return b.text(vm, only.data.text.items);
    var out: std.ArrayList(u8) = .empty;
    try n.appendTextContent(b.scratch(vm), &out);
    return b.text(vm, out.items);
}

fn setTextContent(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const text = if (c.arg(0).isNullish()) "" else try b.string(vm, c.arg(0));
    switch (n.data) {
        .text, .comment => try tree.setData(n, text),
        .document, .doctype => {},
        else => try replaceText(vm, n, text),
    }
    return .undefined;
}

pub fn replaceText(vm: *Vm, n: *Node, text: []const u8) Error!void {
    if (n.first_child) |only| if (only.next == null and only.data == .text and text.len > 0 and b.pageOfNode(n).observers.items.len == 0 and only.wrapper == null) {
        return tree.setData(only, text);
    };
    try tree.removeAll(n);
    if (text.len > 0) try tree.insert(vm, n, try n.document.createText(text), null);
}

fn appendChild(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    try tree.insert(vm, n, try b.argNode(vm, c, 0), null);
    return c.arg(0);
}

fn insertBefore(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    try tree.insert(vm, n, try b.argNode(vm, c, 0), if (c.arg(1).isNullish()) null else try b.argNode(vm, c, 1));
    return c.arg(0);
}

fn removeChild(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const child = try b.argNode(vm, c, 0);
    if (child.parent != n) return b.throwDom(vm, "NotFoundError", "Failed to execute 'removeChild' on 'Node': The node to be removed is not a child of this node.", .{});
    try tree.remove(child);
    return c.arg(0);
}

fn replaceChild(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const new = try b.argNode(vm, c, 0);
    const old = try b.argNode(vm, c, 1);
    if (old.parent != n) return b.throwDom(vm, "NotFoundError", "Failed to execute 'replaceChild' on 'Node': The node to be replaced is not a child of this node.", .{});
    if (new == old) return c.arg(1);
    try replaceWithNode(vm, old, new);
    return c.arg(1);
}

fn replaceWithNode(vm: *Vm, old: *Node, new: *Node) Error!void {
    const parent = old.parent.?;
    if (new.contains(parent)) return b.throwDom(vm, "HierarchyRequestError", "The new child element contains the parent.", .{});
    var next = old.next;
    if (next == new) next = new.next;
    try tree.remove(old);
    if (next) |x| if (x.parent != parent) {
        next = null;
    };
    try tree.insert(vm, parent, new, next);
}

fn cloneNode(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    return b.wrap(try cloneInto(vm, n.document, n, c.arg(0).truthy()));
}

fn cloneInto(vm: *Vm, doc: *dom.Document, n: *Node, deep: bool) Error!*Node {
    const copy = try doc.clone(n, deep);
    try copyStates(n, copy, deep);
    if (doc.page) |p| {
        const page: *Page = @ptrCast(@alignCast(p));
        if (page.definitions.count() > 0) _ = try tree.upgradeTree(vm, &.{ .this = .undefined, .args = &.{try b.wrap(copy)}, .callee = undefined });
    }
    try handlersOf(vm, copy);
    return copy;
}

pub fn handlersOf(vm: *Vm, root: *Node) Error!void {
    var it: ?*Node = root;
    while (it) |n| : (it = n.following(root)) if (n.element()) |e| for (e.attributes.items) |a| {
        if (a.name.len > 2 and a.name[0] == 'o' and a.name[1] == 'n') try events.attributeHandler(vm, n, a.name, a.value);
    };
}

fn copyStates(from: *Node, to: *Node, deep: bool) Allocator.Error!void {
    if (from.state) |s| if (s.value != null or s.checked != null or s.script_done) {
        const t = try to.ensureState();
        t.value = s.value;
        t.checked = s.checked;
        t.script_done = s.script_done;
    };
    if (!deep) return;
    var x = from.first_child;
    var y = to.first_child;
    while (x != null and y != null) : ({
        x = x.?.next;
        y = y.?.next;
    }) try copyStates(x.?, y.?, true);
}

fn contains(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const other = b.nodeFrom(c.arg(0)) orelse return .false;
    return .boolean(n.contains(other));
}

fn hasChildNodes(vm: *Vm, c: *const Call) Error!Value {
    return .boolean((try b.thisNode(vm, c)).first_child != null);
}

fn isConnected(vm: *Vm, c: *const Call) Error!Value {
    return .boolean((try b.thisNode(vm, c)).isConnected());
}

fn getRootNode(vm: *Vm, c: *const Call) Error!Value {
    var top = (try b.thisNode(vm, c)).topmost();
    if (try b.flag(vm, c.arg(0), "composed")) while (top.isShadowRoot()) {
        top = top.host.?.topmost();
    };
    return b.wrap(top);
}

fn isSameNode(_: *Vm, c: *const Call) Error!Value {
    return .boolean(c.this == c.arg(0));
}

fn isEqualNode(vm: *Vm, c: *const Call) Error!Value {
    const other = b.nodeFrom(c.arg(0)) orelse return .false;
    return .boolean(equal(try b.thisNode(vm, c), other));
}

fn equal(x: *const Node, y: *const Node) bool {
    if (std.meta.activeTag(x.data) != std.meta.activeTag(y.data)) return false;
    if (x.element()) |e| {
        const o = y.element().?;
        if (!std.mem.eql(u8, e.name, o.name) or e.namespace != o.namespace or e.attributes.items.len != o.attributes.items.len) return false;
        for (e.attributes.items) |a| if (!std.mem.eql(u8, y.attr(a.name) orelse return false, a.value)) return false;
    } else if (!std.mem.eql(u8, tree.textOf(x), tree.textOf(y))) return false;
    var i = x.first_child;
    var j = y.first_child;
    while (i != null and j != null) : ({
        i = i.?.next;
        j = j.?.next;
    }) if (!equal(i.?, j.?)) return false;
    return i == null and j == null;
}

pub fn comparePosition(n: *Node, other: *Node) u8 {
    if (n == other) return 0;
    const top = n.topmost();
    if (top != other.topmost()) return 1 | 32 | @as(u8, if (@intFromPtr(n) < @intFromPtr(other)) 4 else 2);
    if (n.contains(other)) return 16 | 4;
    if (other.contains(n)) return 8 | 2;
    var x = n;
    while (!x.parent.?.contains(other)) x = x.parent.?;
    var y = other;
    while (y.parent != x.parent) y = y.parent.?;
    var it = x.next;
    while (it) |s| : (it = s.next) if (s == y) return 4;
    return 2;
}

fn compareDocumentPosition(vm: *Vm, c: *const Call) Error!Value {
    return .int(comparePosition(try b.thisNode(vm, c), try b.argNode(vm, c, 0)));
}

fn normalize(vm: *Vm, c: *const Call) Error!Value {
    const top = try b.thisNode(vm, c);
    var it: ?*Node = top;
    while (it) |n| {
        it = n.following(top);
        if (n.data != .text) continue;
        if (n.data.text.items.len == 0) {
            it = n.followingSkippingChildren(top);
            try tree.remove(n);
            continue;
        }
        while (n.next) |next| {
            if (next.data != .text) break;
            const joined = try std.mem.concat(b.scratch(vm), u8, &.{ n.data.text.items, next.data.text.items });
            try tree.setData(n, joined);
            try tree.remove(next);
        }
        it = n.following(top);
    }
    return .undefined;
}

fn getBaseURI(vm: *Vm, c: *const Call) Error!Value {
    return b.text(vm, b.pageOfNode(try b.thisNode(vm, c)).base_url);
}

fn getChildNodes(vm: *Vm, c: *const Call) Error!Value {
    return collections.cached(try b.thisNode(vm, c), .child_nodes);
}

fn getChildren(vm: *Vm, c: *const Call) Error!Value {
    return collections.cached(try b.thisNode(vm, c), .children);
}

fn childElementCount(vm: *Vm, c: *const Call) Error!Value {
    var n: i32 = 0;
    var it = (try b.thisNode(vm, c)).first_child;
    while (it) |x| : (it = x.next) if (x.data == .element) {
        n += 1;
    };
    return .int(n);
}

fn argsToNode(vm: *Vm, doc: *dom.Document, args: []const Value) Error!*Node {
    if (args.len == 1) {
        if (b.nodeFrom(args[0])) |n| return n;
        return doc.createText(try b.string(vm, args[0]));
    }
    const fragment = try doc.createNode(.fragment);
    for (args) |a| {
        if (b.nodeFrom(a)) |n| {
            try tree.insert(vm, fragment, n, null);
        } else fragment.append(try doc.createText(try b.string(vm, a)));
    }
    return fragment;
}

const Edit = enum(u32) { append, prepend, before, after, replace_with, replace_children };

fn edit(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const kind: Edit = @fromBackingInt(c.native().magic);
    if (kind == .replace_children) {
        const fragment = if (c.args.len > 0) try argsToNode(vm, n.document, c.args) else null;
        try tree.removeAll(n);
        if (fragment) |f| try tree.insert(vm, n, f, null);
        return .undefined;
    }
    if (c.args.len == 0 and kind != .replace_with) return .undefined;
    switch (kind) {
        .append => try tree.insert(vm, n, try argsToNode(vm, n.document, c.args), null),
        .prepend => {
            const new = try argsToNode(vm, n.document, c.args);
            try tree.insert(vm, n, new, n.first_child);
        },
        .before, .after => {
            const parent = n.parent orelse return .undefined;
            var reference: ?*Node = if (kind == .before) n else n.next;
            while (reference) |r| : (reference = r.next) {
                for (c.args) |a| {
                    if (b.nodeFrom(a) == r) break;
                } else break;
            }
            const new = try argsToNode(vm, n.document, c.args);
            try tree.insert(vm, parent, new, reference);
        },
        .replace_with => {
            if (n.parent == null) return .undefined;
            if (c.args.len == 0) {
                try tree.remove(n);
            } else {
                const new = try argsToNode(vm, n.document, c.args);
                if (new == n) return .undefined;
                if (n.parent) |parent| {
                    if (new.data == .fragment and new.first_child != null and n.parent == null) try tree.insert(vm, parent, new, null) else try replaceWithNode(vm, n, new);
                }
            }
        },
        .replace_children => unreachable,
    }
    return .undefined;
}

fn removeSelf(vm: *Vm, c: *const Call) Error!Value {
    try tree.remove(try b.thisNode(vm, c));
    return .undefined;
}

pub fn parseSelector(vm: *Vm, text: []const u8) Error![]const selector.Selector {
    const engine = b.engineOf(vm);
    if (engine.selectors.get(text)) |list| return list;
    const a = engine.permanent.allocator();
    const key = try a.dupe(u8, text);
    const list = (try selector.parseList(a, key)) orelse return b.throwDom(vm, "SyntaxError", "'{s}' is not a valid selector.", .{text});
    try engine.selectors.put(a, key, list);
    return list;
}

fn simpleKind(list: []const selector.Selector) ?selector.Simple {
    if (list.len != 1 or list[0].compounds.len != 1 or list[0].compounds[0].parts.len != 1 or list[0].pseudo_element != .none) return null;
    return switch (list[0].compounds[0].parts[0]) {
        .id, .class, .type => list[0].compounds[0].parts[0],
        else => null,
    };
}

pub fn firstMatch(top: *Node, list: []const selector.Selector) ?*Node {
    if (simpleKind(list)) |s| if (s == .id) {
        if (top.data == .document) return elementById(top.document, s.id);
    };
    if (list.len == 1 and top.data == .document) {
        const context: selector.Context = .{ .anchor = top };
        for (list[0].compounds[0].parts) |*part| {
            const name, const value = switch (part.*) {
                .class => |v| .{ "class", v },
                .attribute => |a| if (a.op == .equals and !a.ignore_case) .{ a.name, a.value } else continue,
                else => continue,
            };
            switch (top.document.index.find(top.document, name, value)) {
                .unknown => continue,
                .none => return null,
                .only => |n| return if (selector.matchesIn(&list[0], n, context)) n else null,
            }
        }
    }
    var search: selector.Search = .init(list, top, .{ .anchor = top, .scope = if (top.isShadowRoot()) top else null });
    return search.next();
}

pub fn elementById(doc: *dom.Document, id: []const u8) ?*Node {
    if (!doc.mayHaveId(id)) return null;
    if (doc.ids.get(id)) |n| {
        if (n.document == doc) if (n.attr("id")) |v| if (std.mem.eql(u8, v, id) and n.topmost() == doc.root) return n;
        _ = doc.ids.remove(id);
    }
    const n = forms.findById(doc.root, id) orelse return null;
    doc.ids.put(doc.arena, n.attr("id").?, n) catch {};
    return n;
}

fn querySelector(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    return b.wrapOptional(firstMatch(n, try parseSelector(vm, try b.argString(vm, c, 0))));
}

fn querySelectorAll(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const list = try parseSelector(vm, try b.argString(vm, c, 0));
    const context: selector.Context = .{ .anchor = n, .scope = if (n.isShadowRoot()) n else null };
    if (list.len == 1 and n.data == .document) {
        for (list[0].compounds[0].parts) |*part| {
            const name, const value = switch (part.*) {
                .class => |v| .{ "class", v },
                .attribute => |a| if (a.op == .equals and !a.ignore_case) .{ a.name, a.value } else continue,
                else => continue,
            };
            switch (n.document.index.find(n.document, name, value)) {
                .unknown => continue,
                .none => return collections.static(b.pageOfNode(n), &.{}),
                .only => |only| {
                    if (selector.matchesIn(&list[0], only, context)) {
                        const single = [1]*Node{only};
                        return collections.static(b.pageOfNode(n), &single);
                    }
                    return collections.static(b.pageOfNode(n), &.{});
                },
            }
        }
    }
    var out: std.ArrayList(*Node) = .empty;
    const a = b.scratch(vm);
    var search: selector.Search = .init(list, n, context);
    while (search.next()) |x| try out.append(a, x);
    return collections.static(b.pageOfNode(n), out.items);
}

fn matchesSelector(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return .boolean(selector.matchesAny(try parseSelector(vm, try b.argString(vm, c, 0)), n, .{ .anchor = n }));
}

fn closest(vm: *Vm, c: *const Call) Error!Value {
    const start = try b.thisElement(vm, c);
    const list = try parseSelector(vm, try b.argString(vm, c, 0));
    var it: ?*Node = start;
    while (it) |n| : (it = n.parent) if (n.data == .element and selector.matchesAny(list, n, .{ .anchor = start })) return b.wrap(n);
    return .null;
}

fn getElementById(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const id = try b.string(vm, c.arg(0));
    if (n.data == .document) return b.wrapOptional(elementById(n.document, id));
    return b.wrapOptional(forms.findById(n, id));
}

const By = enum(u32) { tag, class, name, tag_ns };

fn getElementsBy(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const kind: By = @fromBackingInt(c.native().magic);
    const text = try b.argString(vm, c, if (kind == .tag_ns) 1 else 0);
    return collections.live(n, switch (kind) {
        .tag, .tag_ns => .{ .tag = try b.pageOfNode(n).keep(text) },
        .class => .{ .class = try b.pageOfNode(n).keep(text) },
        .name => .{ .name = try b.pageOfNode(n).keep(text) },
    });
}

fn thisDocument(vm: *Vm, c: *const Call) Error!*dom.Document {
    const n = try b.thisNode(vm, c);
    return if (n.data == .document) n.document else vm.throwType("Illegal invocation", .{});
}

fn createElement(vm: *Vm, c: *const Call) Error!Value {
    const doc = try thisDocument(vm, c);
    const raw = try b.argString(vm, c, 0);
    if (raw.len == 0 or !(std.ascii.isAlphabetic(raw[0]) or raw[0] == '_' or raw[0] == ':' or raw[0] >= 0x80) or std.mem.findAny(u8, raw, " \t\r\n<>/=\"'") != null) return b.throwDom(vm, "InvalidCharacterError", "The tag name provided ('{s}') is not a valid name.", .{raw});
    const page = b.pageOfNode(doc.root);
    const name = try page.keep(try std.ascii.allocLowerString(b.scratch(vm), raw));
    return b.wrap(try tree.createElement(page, doc, name));
}

pub const namespaces = [_]struct { dom.Namespace, []const u8 }{
    .{ .html, "http://www.w3.org/1999/xhtml" },
    .{ .svg, "http://www.w3.org/2000/svg" },
    .{ .mathml, "http://www.w3.org/1998/Math/MathML" },
};

fn createElementNS(vm: *Vm, c: *const Call) Error!Value {
    const doc = try thisDocument(vm, c);
    const uri = if (c.arg(0).isNullish()) "" else try b.string(vm, c.arg(0));
    const page = b.pageOfNode(doc.root);
    const name = try page.keep(try b.argString(vm, c, 1));
    for (namespaces) |n| if (std.mem.eql(u8, n[1], uri)) {
        if (n[0] == .html) return b.wrap(try tree.createElement(page, doc, name));
        const local = if (std.mem.findScalar(u8, name, ':')) |i| name[i + 1 ..] else name;
        return b.wrap(try doc.createForeign(n[0], local));
    };
    return b.wrap(try doc.createForeign(.none, name));
}

fn createTextNode(vm: *Vm, c: *const Call) Error!Value {
    return b.wrap(try (try thisDocument(vm, c)).createText(try b.string(vm, c.arg(0))));
}

fn createComment(vm: *Vm, c: *const Call) Error!Value {
    const doc = try thisDocument(vm, c);
    return b.wrap(try doc.createComment(try b.pageOfNode(doc.root).keep(try b.string(vm, c.arg(0)))));
}

fn createDocumentFragment(vm: *Vm, c: *const Call) Error!Value {
    return b.wrap(try (try thisDocument(vm, c)).createNode(.fragment));
}

fn createEvent(vm: *Vm, c: *const Call) Error!Value {
    return events.createLegacy(vm, try b.argString(vm, c, 0));
}

fn importNode(vm: *Vm, c: *const Call) Error!Value {
    const doc = try thisDocument(vm, c);
    return b.wrap(try cloneInto(vm, doc, try b.argNode(vm, c, 0), c.arg(1).truthy()));
}

fn adoptNode(vm: *Vm, c: *const Call) Error!Value {
    const doc = try thisDocument(vm, c);
    const n = try b.argNode(vm, c, 0);
    try tree.remove(n);
    if (n.document != doc) {
        const holder = try doc.createNode(.fragment);
        try tree.insert(vm, holder, n, null);
        try tree.remove(n);
    }
    return c.arg(0);
}

pub fn constructText(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return vm.throwType("Illegal constructor", .{});
    const page = b.pageOf(vm);
    const value = if (c.args.len > 0) try b.string(vm, c.arg(0)) else "";
    const kind: Interface = @fromBackingInt(@intCast(c.native().magic));
    return b.wrap(if (kind == .Text) try page.document.createText(value) else try page.document.createComment(try page.keep(value)));
}

pub fn constructFragment(vm: *Vm, _: *const Call) Error!Value {
    return b.wrap(try b.pageOf(vm).document.createNode(.fragment));
}

pub fn constructDocument(vm: *Vm, _: *const Call) Error!Value {
    return b.wrap((try newDocument(b.pageOf(vm))).root);
}

pub fn newDocument(page: *Page) Allocator.Error!*dom.Document {
    const doc: *dom.Document = try .create(page.arena.allocator());
    doc.page = page;
    return doc;
}

fn createHTMLDocument(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const title = if (c.args.len > 0) try b.string(vm, c.arg(0)) else "";
    const doc = try TreeBuilder.parse(page.arena.allocator(), try std.fmt.allocPrint(page.arena.allocator(), "<!doctype html><title>{s}</title><body>", .{title}));
    doc.setPage(page);
    return b.wrap(doc.root);
}

pub fn parseDocument(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const a = page.arena.allocator();
    const text = try a.dupe(u8, try b.argString(vm, c, 0));
    const kind = try b.string(vm, c.arg(1));
    if (std.mem.eql(u8, kind, "text/html")) {
        const doc = try TreeBuilder.parse(a, text);
        doc.setPage(page);
        return b.wrap(doc.root);
    }
    const doc = try newDocument(page);
    const holder = try doc.createElement("div");
    const parsed = try TreeBuilder.parseFragment(doc, holder, text);
    while (parsed.first_child) |n| if (n.data == .element) doc.root.append(n) else n.remove();
    return b.wrap(doc.root);
}

const DocumentLink = enum(u32) { documentElement, head, body, scrollingElement, activeElement, defaultView, currentScript, doctype };

fn documentLink(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const doc = n.document;
    var html = doc.root.first_child;
    while (html) |x| : (html = x.next) if (x.data == .element) break;
    const page = b.pageOfNode(n);
    switch (@as(DocumentLink, @fromBackingInt(c.native().magic))) {
        .documentElement, .scrollingElement => return b.wrapOptional(html),
        .head, .body => |which| {
            var it = (html orelse return .null).first_child;
            while (it) |x| : (it = x.next) if (x.isTag(if (which == .head) .head else .body) or (which == .body and x.isTag(.frameset))) return b.wrap(x);
            return .null;
        },
        .activeElement => {
            var focused = doc.focused;
            if (n.isShadowRoot()) {
                while (focused) |f| : (focused = f.topmost().host) if (f.topmost() == n) return b.wrap(f);
                return .null;
            }
            while (focused) |f| {
                const top = f.topmost();
                if (!top.isShadowRoot()) return b.wrap(f);
                focused = top.host;
            }
            var it = (html orelse return .null).first_child;
            while (it) |x| : (it = x.next) if (x.isTag(.body)) return b.wrap(x);
            return .null;
        },
        .defaultView => return if (doc.has_view and !page.detached) .object(page.window.?) else .null,
        .currentScript => return b.wrapOptional(page.current_script),
        .doctype => {
            var it = doc.root.first_child;
            while (it) |x| : (it = x.next) if (x.data == .doctype) return b.wrap(x);
            return .null;
        },
    }
}

fn setBody(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const new = try b.argNode(vm, c, 0);
    if (n.document.find(.body)) |old| try replaceWithNode(vm, old, new) else if (n.document.find(.html)) |h| try tree.insert(vm, h, new, null);
    return .undefined;
}

fn getTitle(vm: *Vm, c: *const Call) Error!Value {
    const doc = try thisDocument(vm, c);
    return b.text(vm, (try doc.title(b.scratch(vm))) orelse "");
}

fn setTitle(vm: *Vm, c: *const Call) Error!Value {
    const doc = try thisDocument(vm, c);
    const text = try b.string(vm, c.arg(0));
    const node = doc.find(.title) orelse blk: {
        const head = doc.find(.head) orelse return .undefined;
        const t = try doc.createElement("title");
        try tree.insert(vm, head, t, null);
        break :blk t;
    };
    try replaceText(vm, node, text);
    return .undefined;
}

const DocumentText = enum(u32) { readyState, URL, documentURI, characterSet, charset, inputEncoding, contentType, compatMode, visibilityState, referrer, dir, designMode, domain, lastModified };

fn documentText(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const page = b.pageOfNode(n);
    return switch (@as(DocumentText, @fromBackingInt(c.native().magic))) {
        .readyState => b.atom(vm, if (n.document == page.document) page.readyState() else "complete"),
        .URL, .documentURI => b.text(vm, if (n.document == page.document) page.url else "about:blank"),
        .characterSet, .charset, .inputEncoding => b.atom(vm, "UTF-8"),
        .contentType => b.atom(vm, "text/html"),
        .compatMode => b.atom(vm, if (n.document.quirks) "BackCompat" else "CSS1Compat"),
        .visibilityState => b.atom(vm, if (tabs.isHidden(page)) "hidden" else "visible"),
        .referrer, .dir => vm.name(.empty),
        .designMode => b.atom(vm, "off"),
        .domain => {
            const uri = std.Uri.parse(page.url) catch return vm.name(.empty);
            var buffer: [256]u8 = undefined;
            return b.text(vm, if (uri.host) |h| (h.toRaw(&buffer) catch "") else "");
        },
        .lastModified => b.atom(vm, "01/01/2026 00:00:00"),
    };
}

fn isHidden(vm: *Vm, c: *const Call) Error!Value {
    return .boolean(tabs.isHidden(b.pageOfNode(try b.thisNode(vm, c))) != (c.native().magic == 1));
}

fn listOf(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const kinds = [_]collections.Filter{ .forms, .images, .links, .scripts, .anchors };
    return collections.live(n, kinds[c.native().magic]);
}

fn elementFromPoint(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const page = b.pageOfNode(n);
    const hit = (try geometry.hitTest(page, try b.float(vm, c.arg(0)), try b.float(vm, c.arg(1)))) orelse return if (c.native().magic == 1) .object(try vm.newArray(&.{})) else .null;
    var it = hit;
    if (n.data == .document) while (it.topmost().isShadowRoot()) {
        it = it.topmost().host.?;
    };
    if (c.native().magic == 0) return b.wrap(it);
    const list = try vm.newArray(&.{});
    var x: ?*Node = it;
    while (x) |e| : (x = e.parent) if (e.data == .element) try list.push(&vm.heap, try b.wrap(e));
    return .object(list);
}

fn write(vm: *Vm, c: *const Call) Error!Value {
    const doc = try thisDocument(vm, c);
    const page = b.pageOfNode(doc.root);
    var out: std.ArrayList(u8) = .empty;
    for (c.args) |a| try out.appendSlice(page.arena.allocator(), try b.string(vm, a));
    if (c.native().magic == 1) try out.append(page.arena.allocator(), '\n');
    try loading.write(page, out.items);
    return .undefined;
}

fn execCommand(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOfNode(try b.thisNode(vm, c));
    return .boolean(try @import("editing.zig").command(page, try b.string(vm, c.arg(0)), if (c.arg(2).isNullish()) "" else try b.string(vm, c.arg(2))));
}

fn getSelection(vm: *Vm, c: *const Call) Error!Value {
    return range.selectionOf(vm, b.pageOfNode(try b.thisNode(vm, c)));
}

fn textLength(vm: *Vm, c: *const Call) Error!Value {
    return .from(@as(u32, @intCast(forms.utf16Length(tree.textOf(try b.thisNode(vm, c))))));
}

fn substringData(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const text = tree.textOf(n);
    const start = try vm.toUint32(c.arg(0));
    const len = try vm.toUint32(c.arg(1));
    if (start > forms.utf16Length(text)) return b.throwDom(vm, "IndexSizeError", "The offset is greater than the node's length.", .{});
    return b.text(vm, text[forms.byteOffset(text, start)..forms.byteOffset(text, @as(usize, start) + len)]);
}

const Splice = enum(u32) { append, insert, delete, replace };

fn spliceData(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const text = tree.textOf(n);
    const total = forms.utf16Length(text);
    var start: usize = total;
    var len: usize = 0;
    var new: []const u8 = "";
    switch (@as(Splice, @fromBackingInt(c.native().magic))) {
        .append => new = try b.string(vm, c.arg(0)),
        .insert => {
            start = try vm.toUint32(c.arg(0));
            new = try b.string(vm, c.arg(1));
        },
        .delete => {
            start = try vm.toUint32(c.arg(0));
            len = try vm.toUint32(c.arg(1));
        },
        .replace => {
            start = try vm.toUint32(c.arg(0));
            len = try vm.toUint32(c.arg(1));
            new = try b.string(vm, c.arg(2));
        },
    }
    if (start > total) return b.throwDom(vm, "IndexSizeError", "The offset is greater than the node's length.", .{});
    try replaceData(vm, n, start, len, new);
    return .undefined;
}

pub fn replaceData(vm: *Vm, n: *Node, start: usize, len: usize, new: []const u8) Error!void {
    const text = tree.textOf(n);
    const from = forms.byteOffset(text, start);
    const to = forms.byteOffset(text, start + len);
    const result = try std.mem.concat(b.scratch(vm), u8, &.{ text[0..from], new, text[to..] });
    const page = b.pageOfNode(n);
    if (page.ranges.items.len > 0) range.replaced(page, n, start, len, forms.utf16Length(new));
    page.range_adjusted = true;
    defer page.range_adjusted = false;
    try tree.setData(n, result);
}

fn splitText(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    return b.wrap(try split(vm, n, try vm.toUint32(c.arg(0))));
}

pub fn split(vm: *Vm, n: *Node, offset: usize) Error!*Node {
    const text = tree.textOf(n);
    const at = forms.byteOffset(text, offset);
    const rest = try n.document.createText(text[at..]);
    if (n.parent) |p| {
        try tree.insert(vm, p, rest, n.next);
        range.split(b.pageOfNode(n), n, rest, offset);
    }
    try replaceData(vm, n, offset, std.math.maxInt(u32), "");
    return rest;
}

fn wholeText(vm: *Vm, c: *const Call) Error!Value {
    var n = try b.thisNode(vm, c);
    while (n.prev) |p| if (p.data == .text) {
        n = p;
    } else break;
    var out: std.ArrayList(u8) = .empty;
    var it: ?*Node = n;
    while (it) |x| : (it = x.next) if (x.data == .text) try out.appendSlice(b.scratch(vm), x.data.text.items) else break;
    return b.text(vm, out.items);
}

fn doctypeName(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    return if (n.data == .doctype) b.atom(vm, n.data.doctype) else .undefined;
}

fn emptyText(vm: *Vm, _: *const Call) Error!Value {
    return vm.name(.empty);
}

fn implementation(vm: *Vm, _: *const Call) Error!Value {
    return .object(try vm.newObjectWith(b.pageOf(vm).prototype(.DOMImplementation), .object));
}

fn getCookie(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOfNode(try b.thisNode(vm, c));
    const a = b.scratch(vm);
    const url = try urlForCookies(page, a) orelse return vm.name(.empty);
    return b.text(vm, try page.engine.cookies.get(a, &url, try cookieAccess(page)));
}

fn setCookie(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOfNode(try b.thisNode(vm, c));
    const text = try b.string(vm, c.arg(0));
    const url = try urlForCookies(page, b.scratch(vm)) orelse return .undefined;
    try page.engine.cookies.set(&url, text, try cookieAccess(page));
    return .undefined;
}

fn urlForCookies(page: *Page, a: std.mem.Allocator) Error!?url_parser.Url {
    const url = try url_parser.parse(a, page.ownUrl(), null) orelse return null;
    return if (std.mem.startsWith(u8, url.scheme, "http")) url else null;
}

fn cookieAccess(page: *Page) Error!Cookies.Access {
    return .{ .is_script = true, .site = if (try page.isThirdParty()) .cross else .same };
}

pub fn install(vm: *Vm, page: *Page) Error!void {
    for ([_]Link{ .parentNode, .parentElement, .firstChild, .lastChild, .previousSibling, .nextSibling, .ownerDocument }) |l| try accessor(vm, page, .Node, @tagName(l), link, null, @backingInt(l));
    for ([_]Interface{ .Element, .Document, .DocumentFragment }) |i| {
        try accessor(vm, page, i, "firstElementChild", link, null, @backingInt(Link.firstElementChild));
        try accessor(vm, page, i, "lastElementChild", link, null, @backingInt(Link.lastElementChild));
        try accessor(vm, page, i, "children", getChildren, null, 0);
        try accessor(vm, page, i, "childElementCount", childElementCount, null, 0);
        try method(vm, page, i, "append", edit, 0, @backingInt(Edit.append));
        try method(vm, page, i, "prepend", edit, 0, @backingInt(Edit.prepend));
        try method(vm, page, i, "replaceChildren", edit, 0, @backingInt(Edit.replace_children));
        try method(vm, page, i, "querySelector", querySelector, 1, 0);
        try method(vm, page, i, "querySelectorAll", querySelectorAll, 1, 0);
        if (i != .Element) try method(vm, page, i, "getElementById", getElementById, 1, 0);
        if (i != .DocumentFragment) {
            try method(vm, page, i, "getElementsByTagName", getElementsBy, 1, @backingInt(By.tag));
            try method(vm, page, i, "getElementsByTagNameNS", getElementsBy, 2, @backingInt(By.tag_ns));
            try method(vm, page, i, "getElementsByClassName", getElementsBy, 1, @backingInt(By.class));
        }
    }
    for ([_]Interface{ .Element, .CharacterData }) |i| {
        try accessor(vm, page, i, "previousElementSibling", link, null, @backingInt(Link.previousElementSibling));
        try accessor(vm, page, i, "nextElementSibling", link, null, @backingInt(Link.nextElementSibling));
        try accessor(vm, page, i, "assignedSlot", link, null, @backingInt(Link.assignedSlot));
    }
    for ([_]Interface{ .Element, .CharacterData, .DocumentType }) |i| {
        try method(vm, page, i, "before", edit, 0, @backingInt(Edit.before));
        try method(vm, page, i, "after", edit, 0, @backingInt(Edit.after));
        try method(vm, page, i, "replaceWith", edit, 0, @backingInt(Edit.replace_with));
        try method(vm, page, i, "remove", removeSelf, 0, 0);
    }
    try accessor(vm, page, .Element, "shadowRoot", link, null, @backingInt(Link.shadowRoot));
    try accessor(vm, page, .ShadowRoot, "host", link, null, @backingInt(Link.host));
    try accessor(vm, page, .Node, "nodeName", getNodeName, null, 0);
    try accessor(vm, page, .Node, "nodeType", getNodeType, null, 0);
    try accessor(vm, page, .Node, "nodeValue", getData, setData, 0);
    try accessor(vm, page, .CharacterData, "data", getData, setData, 0);
    try accessor(vm, page, .Node, "textContent", getTextContent, setTextContent, 0);
    try accessor(vm, page, .Node, "childNodes", getChildNodes, null, 0);
    try accessor(vm, page, .Node, "isConnected", isConnected, null, 0);
    try accessor(vm, page, .Node, "baseURI", getBaseURI, null, 0);
    try method(vm, page, .Node, "appendChild", appendChild, 1, 0);
    try method(vm, page, .Node, "insertBefore", insertBefore, 2, 0);
    try method(vm, page, .Node, "removeChild", removeChild, 1, 0);
    try method(vm, page, .Node, "replaceChild", replaceChild, 2, 0);
    try method(vm, page, .Node, "cloneNode", cloneNode, 0, 0);
    try method(vm, page, .Node, "contains", contains, 1, 0);
    try method(vm, page, .Node, "hasChildNodes", hasChildNodes, 0, 0);
    try method(vm, page, .Node, "getRootNode", getRootNode, 0, 0);
    try method(vm, page, .Node, "isSameNode", isSameNode, 1, 0);
    try method(vm, page, .Node, "isEqualNode", isEqualNode, 1, 0);
    try method(vm, page, .Node, "compareDocumentPosition", compareDocumentPosition, 1, 0);
    try method(vm, page, .Node, "normalize", normalize, 0, 0);
    const constants = [_]struct { []const u8, i32 }{
        .{ "ELEMENT_NODE", 1 },                   .{ "ATTRIBUTE_NODE", 2 },                  .{ "TEXT_NODE", 3 },
        .{ "CDATA_SECTION_NODE", 4 },             .{ "PROCESSING_INSTRUCTION_NODE", 7 },     .{ "COMMENT_NODE", 8 },
        .{ "DOCUMENT_NODE", 9 },                  .{ "DOCUMENT_TYPE_NODE", 10 },             .{ "DOCUMENT_FRAGMENT_NODE", 11 },
        .{ "DOCUMENT_POSITION_DISCONNECTED", 1 }, .{ "DOCUMENT_POSITION_PRECEDING", 2 },     .{ "DOCUMENT_POSITION_FOLLOWING", 4 },
        .{ "DOCUMENT_POSITION_CONTAINS", 8 },     .{ "DOCUMENT_POSITION_CONTAINED_BY", 16 },
    };
    for (constants) |k| for ([_]*Object{ page.prototype(.Node), page.constructors[@backingInt(Interface.Node)].? }) |o| try helpers.constant(vm, o, k[0], .int(k[1]));

    try accessor(vm, page, .CharacterData, "length", textLength, null, 0);
    try method(vm, page, .CharacterData, "substringData", substringData, 2, 0);
    try method(vm, page, .CharacterData, "appendData", spliceData, 1, @backingInt(Splice.append));
    try method(vm, page, .CharacterData, "insertData", spliceData, 2, @backingInt(Splice.insert));
    try method(vm, page, .CharacterData, "deleteData", spliceData, 2, @backingInt(Splice.delete));
    try method(vm, page, .CharacterData, "replaceData", spliceData, 3, @backingInt(Splice.replace));
    try method(vm, page, .Text, "splitText", splitText, 1, 0);
    try accessor(vm, page, .Text, "wholeText", wholeText, null, 0);
    try accessor(vm, page, .DocumentType, "name", doctypeName, null, 0);
    for ([_][]const u8{ "publicId", "systemId" }) |n| try accessor(vm, page, .DocumentType, n, emptyText, null, 0);

    for (std.enums.values(DocumentLink)) |l| try accessor(vm, page, .Document, @tagName(l), documentLink, if (l == .body) setBody else null, @backingInt(l));
    try accessor(vm, page, .ShadowRoot, "activeElement", documentLink, null, @backingInt(DocumentLink.activeElement));
    for (std.enums.values(DocumentText)) |l| try accessor(vm, page, .Document, @tagName(l), documentText, if (l == .designMode or l == .domain) helpers.returnUndefined else null, @backingInt(l));
    for ([_][]const u8{ "forms", "images", "links", "scripts", "anchors" }, 0..) |n, i| try accessor(vm, page, .Document, n, listOf, null, @intCast(i));
    try accessor(vm, page, .Document, "title", getTitle, setTitle, 0);
    try accessor(vm, page, .Document, "cookie", getCookie, setCookie, 0);
    try accessor(vm, page, .Document, "hidden", isHidden, null, 0);
    try accessor(vm, page, .Document, "implementation", implementation, null, 0);
    try method(vm, page, .DOMImplementation, "createHTMLDocument", createHTMLDocument, 0, 0);
    try method(vm, page, .DOMImplementation, "hasFeature", helpers.returnTrue, 0, 0);
    try method(vm, page, .Document, "createElement", createElement, 1, 0);
    try method(vm, page, .Document, "createElementNS", createElementNS, 2, 0);
    try method(vm, page, .Document, "createTextNode", createTextNode, 1, 0);
    try method(vm, page, .Document, "createComment", createComment, 1, 0);
    try method(vm, page, .Document, "createDocumentFragment", createDocumentFragment, 0, 0);
    try method(vm, page, .Document, "createEvent", createEvent, 1, 0);
    try method(vm, page, .Document, "importNode", importNode, 1, 0);
    try method(vm, page, .Document, "adoptNode", adoptNode, 1, 0);
    try method(vm, page, .Document, "getElementsByName", getElementsBy, 1, @backingInt(By.name));
    try method(vm, page, .Document, "hasFocus", isHidden, 0, 1);
    try method(vm, page, .Document, "write", write, 1, 0);
    try method(vm, page, .Document, "writeln", write, 1, 1);
    for ([_][]const u8{ "open", "close" }) |n| try method(vm, page, .Document, n, helpers.returnUndefined, 0, 0);
    try method(vm, page, .Document, "execCommand", execCommand, 1, 0);
    try method(vm, page, .Document, "queryCommandSupported", helpers.returnFalse, 1, 0);
    try method(vm, page, .Document, "queryCommandEnabled", helpers.returnFalse, 1, 0);
    try method(vm, page, .Document, "queryCommandState", helpers.returnFalse, 1, 0);
    for ([_]Interface{ .Document, .ShadowRoot }) |i| {
        try method(vm, page, i, "elementFromPoint", elementFromPoint, 2, 0);
        try method(vm, page, i, "elementsFromPoint", elementFromPoint, 2, 1);
        try method(vm, page, i, "getSelection", getSelection, 0, 0);
    }
    try method(vm, page, .Document, "createRange", range.createRange, 0, 0);
    try method(vm, page, .Document, "caretRangeFromPoint", @import("caret.zig").rangeFromPoint, 0, 0);
    try method(vm, page, .Element, "matches", matchesSelector, 1, 0);
    try method(vm, page, .Element, "webkitMatchesSelector", matchesSelector, 1, 0);
    try method(vm, page, .Element, "closest", closest, 1, 0);
    try events.installHandlers(vm, page.prototype(.Document), .document);
}
