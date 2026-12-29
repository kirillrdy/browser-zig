const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("../Page.zig");
const selector = @import("../css/selector.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const tree = @import("tree.zig");
const forms = @import("forms.zig");
const nodes = @import("nodes.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;
const HostClass = js.object.HostClass;

pub const Filter = union(enum) {
    static,
    child_nodes,
    children,
    tag: []const u8,
    class: []const u8,
    name: []const u8,
    forms,
    images,
    links,
    scripts,
    anchors,
    options,
    selected_options,
    controls,
    rows,
    cells,
    bodies,
    labels,

    fn matches(f: Filter, n: *Node, root: *Node) bool {
        return switch (f) {
            .static => false,
            .child_nodes => true,
            .children => n.data == .element,
            .tag => |t| if (n.element()) |e| (std.mem.eql(u8, t, "*") or (if (e.namespace == .html) std.ascii.eqlIgnoreCase(t, e.name) else std.mem.eql(u8, t, e.name))) else false,
            .class => |c| blk: {
                const own = n.attr("class") orelse break :blk false;
                var words = std.mem.tokenizeAny(u8, c, " \t\r\n\x0c");
                var any = false;
                while (words.next()) |w| {
                    any = true;
                    if (!selector.hasWord(own, w)) break :blk false;
                }
                break :blk any;
            },
            .name => |v| std.mem.eql(u8, n.attr("name") orelse return false, v),
            .forms => n.isTag(.form),
            .images => n.isTag(.img),
            .links => (n.isTag(.a) or n.isTag(.area)) and n.attr("href") != null,
            .scripts => n.isTag(.script),
            .anchors => n.isTag(.a) and n.attr("name") != null,
            .options => n.isTag(.option),
            .selected_options => n.isTag(.option) and n == forms.selectedOption(root),
            .controls => switch (n.tag() orelse return false) {
                .input => forms.inputType(n) != .image and isOwned(n, root),
                .button, .fieldset, .object, .output, .select, .textarea => isOwned(n, root),
                else => n.isCustomControl() and isOwned(n, root),
            },
            .rows => n.isTag(.tr),
            .cells => n.isTag(.td) or n.isTag(.th),
            .bodies => n.isTag(.tbody),
            .labels => n.isTag(.label) and forms.labelled(n) == root,
        };
    }

    fn isOwned(n: *Node, root: *Node) bool {
        return root.isTag(.fieldset) or forms.formOf(n) == root;
    }

    fn isShallow(f: Filter) bool {
        return switch (f) {
            .child_nodes, .children, .cells, .bodies => true,
            else => false,
        };
    }
};

pub const List = struct {
    page: *Page,
    root: ?*Node,
    filter: Filter,
    version: u32 = 0,
    valid: bool = false,
    items: std.ArrayList(*Node) = .empty,

    fn refresh(l: *List) Allocator.Error![]const *Node {
        const root = l.root orelse return l.items.items;
        if (l.filter == .static) return l.items.items;
        const version = root.document.version;
        if (l.valid and l.version == version and !l.page.parsing) return l.items.items;
        l.valid = true;
        l.version = version;
        l.items.clearRetainingCapacity();
        const gpa = l.page.gpa;
        if (l.filter.isShallow()) {
            var it = root.first_child;
            while (it) |n| : (it = n.next) if (l.filter.matches(n, root)) try l.items.append(gpa, n);
        } else {
            const top = if (l.filter == .labels or (l.filter == .controls and root.isTag(.form))) root.topmost() else root;
            var it: ?*Node = top.following(top);
            while (it) |n| : (it = n.following(top)) if (l.filter.matches(n, root)) try l.items.append(gpa, n);
        }
        return l.items.items;
    }

    fn trace(o: *Object, h: *js.Heap) void {
        const l: *List = @ptrCast(@alignCast(o.data.host.ptr.?));
        if (l.page.window) |w| h.markCell(w);
    }

    fn finalize(o: *Object, gpa: Allocator) void {
        const l: *List = @ptrCast(@alignCast(o.data.host.ptr.?));
        l.items.deinit(gpa);
        gpa.destroy(l);
    }

    fn get(vm: *Vm, o: *Object, key: Value) Error!?Value {
        const l: *List = @ptrCast(@alignCast(o.data.host.ptr.?));
        if (key.isInt()) {
            const items = try l.refresh();
            const i: usize = @intCast(key.asInt());
            return if (i < items.len) try b.wrap(items[i]) else null;
        }
        if (!key.isString() or !l.isNamed()) return null;
        if (key == vm.name(.length) or key == vm.name(.constructor)) return null;
        const name = try b.string(vm, key);
        if (name.len == 0) return null;
        for (try l.refresh()) |n| {
            for ([_][]const u8{ "id", "name" }) |a| if (n.attr(a)) |v| if (std.mem.eql(u8, v, name)) return try b.wrap(n);
        }
        return null;
    }

    fn isNamed(l: *const List) bool {
        return switch (l.filter) {
            .static, .child_nodes, .name, .labels => false,
            else => true,
        };
    }

    fn keys(_: *Vm, o: *Object, out: *std.ArrayList(Value)) Error!void {
        const l: *List = @ptrCast(@alignCast(o.data.host.ptr.?));
        for (0..(try l.refresh()).len) |i| try out.append(l.page.gpa, .int(@intCast(i)));
    }
};

const list_class: HostClass = .{ .name = "NodeList", .get = List.get, .keys = List.keys, .trace = List.trace, .finalize = List.finalize };

fn make(page: *Page, root: ?*Node, filter: Filter) Error!struct { Value, *List } {
    const vm = page.engine.vm;
    const l = try page.gpa.create(List);
    l.* = .{ .page = page, .root = root, .filter = filter };
    const interface: @import("interfaces.zig").Interface = switch (filter) {
        .static, .child_nodes, .name, .labels => .NodeList,
        .options => .HTMLOptionsCollection,
        else => .HTMLCollection,
    };
    const o = try vm.newObjectWith(page.prototype(interface), .host);
    o.data = .{ .host = .{ .class = &list_class, .ptr = l } };
    return .{ .object(o), l };
}

pub fn static(page: *Page, items: []const *Node) Error!Value {
    const v, const l = try make(page, null, .static);
    try l.items.appendSlice(page.gpa, items);
    return v;
}

pub fn controls(owner: *Node) Error!Value {
    return .object(try controlsObject(owner));
}

fn controlsObject(owner: *Node) Error!*Object {
    const s = try owner.ensureState();
    if (s.controls) |o| return @ptrCast(@alignCast(o));
    const page = b.pageOfNode(owner);
    const o = (try live(owner, .controls)).asObject();
    try page.wrappers.append(page.arena.allocator(), o);
    s.controls = o;
    return o;
}

pub fn formProperty(vm: *Vm, o: *Object, key: Value) Error!?Value {
    const node: *Node = @ptrCast(@alignCast(o.data.host.ptr.?));
    if (!node.isTag(.form) or !(key.isInt() or key.isString())) return null;
    return List.get(vm, try controlsObject(node), key);
}

pub fn live(root: *Node, filter: Filter) Error!Value {
    return (try make(b.pageOfNode(root), root, filter))[0];
}

pub fn cached(root: *Node, comptime filter: std.meta.Tag(Filter)) Error!Value {
    const page = b.pageOfNode(root);
    const wrapper = (try b.wrap(root)).asObject();
    const vm = page.engine.vm;
    const key: Value = .symbol(page.engine.private[if (filter == .child_nodes) 0 else 1]);
    if (wrapper.shape.find(key)) |e| return wrapper.slot(e.slot).*;
    const v = try live(root, @unionInit(Filter, @tagName(filter), {}));
    try vm.define(wrapper, key, v, .method);
    return v;
}

fn thisList(vm: *Vm, c: *const Call) Error!*List {
    return @ptrCast(@alignCast(b.hostPointer(c.this, &list_class) orelse return vm.throwType("Illegal invocation", .{})));
}

fn length(vm: *Vm, c: *const Call) Error!Value {
    return .int(@intCast((try (try thisList(vm, c)).refresh()).len));
}

fn item(vm: *Vm, c: *const Call) Error!Value {
    const items = try (try thisList(vm, c)).refresh();
    const i = try vm.toUint32(c.arg(0));
    return if (i < items.len) b.wrap(items[i]) else .null;
}

fn namedItem(vm: *Vm, c: *const Call) Error!Value {
    const l = try thisList(vm, c);
    const name = try b.string(vm, c.arg(0));
    for (try l.refresh()) |n| for ([_][]const u8{ "id", "name" }) |a| if (n.attr(a)) |v| if (std.mem.eql(u8, v, name)) return b.wrap(n);
    return .null;
}

fn forEach(vm: *Vm, c: *const Call) Error!Value {
    const l = try thisList(vm, c);
    if (!Vm.isCallable(c.arg(0))) return vm.throwType("parameter 1 is not of type 'Function'.", .{});
    var i: usize = 0;
    while (true) : (i += 1) {
        const items = try l.refresh();
        if (i >= items.len) return .undefined;
        _ = try vm.call(c.arg(0), c.arg(1), &.{ try b.wrap(items[i]), .int(@intCast(i)), c.this });
    }
}

const Tokens = struct { node: *Node, attribute: []const u8 };

fn tokensOf(vm: *Vm, v: Value) Error!Tokens {
    if (v.isObject() and v.asObject().class == .host and v.asObject().data.host.class == &tokens_class) {
        const o = v.asObject();
        const node: *Node = @ptrCast(@alignCast(o.data.host.ptr.?));
        const attribute = o.shape.find(.symbol(b.engineOf(vm).private[2]));
        const kind = if (attribute) |a| o.slot(a.slot).* else Value.int(0);
        return .{ .node = node, .attribute = if (kind == Value.int(2)) "sandbox" else if (kind == Value.int(1)) "rel" else "class" };
    }
    return vm.throwType("Illegal invocation", .{});
}

fn tokensGet(vm: *Vm, o: *Object, key: Value) Error!?Value {
    if (!key.isInt()) return null;
    const t = try tokensOf(vm, .object(o));
    return tokenAt(vm, t, @intCast(key.asInt()));
}

fn tokenAt(vm: *Vm, t: Tokens, index: usize) Error!?Value {
    const words = try split(vm, t.node.attr(t.attribute) orelse "");
    return if (index < words.len) try b.text(vm, words[index]) else null;
}

const tokens_class: HostClass = .{ .name = "DOMTokenList", .get = tokensGet, .trace = b.node_class.trace };

pub fn tokenList(vm: *Vm, node: *Node, which: u2) Error!Value {
    const page = b.pageOfNode(node);
    const wrapper = (try b.wrap(node)).asObject();
    const slot: usize = switch (which) {
        0 => 3,
        1 => 4,
        else => 7,
    };
    const key: Value = .symbol(page.engine.private[slot]);
    if (wrapper.shape.find(key)) |e| return wrapper.slot(e.slot).*;
    const o = try vm.newObjectWith(page.prototype(.DOMTokenList), .host);
    o.data = .{ .host = .{ .class = &tokens_class, .ptr = node } };
    try vm.define(o, .symbol(page.engine.private[2]), .int(which), .constant);
    try vm.define(wrapper, key, .object(o), .method);
    return .object(o);
}

fn split(vm: *Vm, text: []const u8) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const a = b.scratch(vm);
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n\x0c");
    outer: while (it.next()) |w| {
        for (out.items) |o| if (std.mem.eql(u8, o, w)) continue :outer;
        try out.append(a, w);
    }
    return out.items;
}

fn checkToken(vm: *Vm, v: Value) Error![]const u8 {
    const token = try b.string(vm, v);
    if (token.len == 0) return b.throwDom(vm, "SyntaxError", "The token provided must not be empty.", .{});
    if (std.mem.findAny(u8, token, " \t\r\n\x0c") != null) return b.throwDom(vm, "InvalidCharacterError", "The token provided ('{s}') contains HTML space characters, which are not valid in tokens.", .{token});
    return token;
}

const Change = enum(u32) { add, remove, toggle, replace, contains };

fn changeTokens(vm: *Vm, c: *const Call) Error!Value {
    const t = try tokensOf(vm, c.this);
    const current = t.node.attr(t.attribute) orelse "";
    const kind: Change = @fromBackingInt(c.native().magic);
    if (kind == .contains) return .boolean(selector.hasWord(current, try b.string(vm, c.arg(0))));
    const a = b.scratch(vm);
    var words: std.ArrayList([]const u8) = .empty;
    try words.appendSlice(a, try split(vm, current));
    var result: Value = .undefined;
    switch (kind) {
        .contains => unreachable,
        .add => {
            var changed = false;
            for (c.args) |v| {
                const token = try checkToken(vm, v);
                if (indexOf(words.items, token) != null) continue;
                try words.append(a, token);
                changed = true;
            }
            if (!changed and t.node.attr(t.attribute) != null) return .undefined;
        },
        .remove => {
            var changed = false;
            for (c.args) |v| if (indexOf(words.items, try checkToken(vm, v))) |i| {
                _ = words.orderedRemove(i);
                changed = true;
            };
            if (!changed) return .undefined;
        },
        .toggle => {
            const token = try checkToken(vm, c.arg(0));
            const at = indexOf(words.items, token);
            const want = if (c.arg(1) == .undefined) at == null else c.arg(1).truthy();
            result = .boolean(want);
            if (want == (at != null)) return result;
            if (at) |i| _ = words.orderedRemove(i) else try words.append(a, token);
        },
        .replace => {
            const old = try checkToken(vm, c.arg(0));
            const new = try checkToken(vm, c.arg(1));
            const at = indexOf(words.items, old) orelse return .false;
            if (indexOf(words.items, new)) |other| {
                if (other != at) _ = words.orderedRemove(at);
            } else words.items[at] = new;
            result = .true;
        },
    }
    try tree.setAttribute(t.node, t.attribute, try std.mem.join(a, " ", words.items));
    return result;
}

fn indexOf(words: []const []const u8, token: []const u8) ?usize {
    for (words, 0..) |w, i| if (std.mem.eql(u8, w, token)) return i;
    return null;
}

fn tokensValue(vm: *Vm, c: *const Call) Error!Value {
    const t = try tokensOf(vm, c.this);
    return b.text(vm, t.node.attr(t.attribute) orelse "");
}

fn setTokensValue(vm: *Vm, c: *const Call) Error!Value {
    const t = try tokensOf(vm, c.this);
    try tree.setAttribute(t.node, t.attribute, try b.string(vm, c.arg(0)));
    return .undefined;
}

fn tokensLength(vm: *Vm, c: *const Call) Error!Value {
    const t = try tokensOf(vm, c.this);
    return .int(@intCast((try split(vm, t.node.attr(t.attribute) orelse "")).len));
}

fn tokensItem(vm: *Vm, c: *const Call) Error!Value {
    return (try tokenAt(vm, try tokensOf(vm, c.this), try vm.toUint32(c.arg(0)))) orelse .null;
}

fn tokensForEach(vm: *Vm, c: *const Call) Error!Value {
    const t = try tokensOf(vm, c.this);
    for (try split(vm, t.node.attr(t.attribute) orelse ""), 0..) |w, i| _ = try vm.call(c.arg(0), c.arg(1), &.{ try b.text(vm, w), .int(@intCast(i)), c.this });
    return .undefined;
}

fn tokensSupports(vm: *Vm, c: *const Call) Error!Value {
    const t = try tokensOf(vm, c.this);
    const token = try b.string(vm, c.arg(0));
    if (std.mem.eql(u8, t.attribute, "sandbox")) {
        for ([_][]const u8{
            "allow-downloads",                         "allow-forms",                              "allow-modals",                            "allow-orientation-lock",
            "allow-pointer-lock",                      "allow-popups",                             "allow-popups-to-escape-sandbox",          "allow-presentation",
            "allow-same-origin",                       "allow-scripts",                            "allow-storage-access-by-user-activation", "allow-top-navigation",
            "allow-top-navigation-by-user-activation", "allow-top-navigation-to-custom-protocols",
        }) |k| if (std.ascii.eqlIgnoreCase(token, k)) return .true;
        return .false;
    }
    if (std.mem.eql(u8, t.attribute, "rel")) {
        for ([_][]const u8{
            "alternate",  "author",     "bookmark", "canonical",     "dns-prefetch", "external", "help",
            "icon",       "license",    "manifest", "modulepreload", "next",         "nofollow", "noopener",
            "noreferrer", "opener",     "pingback", "preconnect",    "prefetch",     "preload",  "prev",
            "search",     "stylesheet", "tag",
        }) |k| if (std.ascii.eqlIgnoreCase(token, k)) return .true;
        return .false;
    }
    return vm.throwType("DOMTokenList has no supported tokens.", .{});
}

const data_class: HostClass = .{ .name = "DOMStringMap", .get = dataGet, .set = dataSet, .delete = dataDelete, .keys = dataKeys, .trace = b.node_class.trace };

fn dataName(vm: *Vm, key: Value) Error!?[]const u8 {
    if (key.isSymbol()) return null;
    const name = try b.string(vm, try vm.keyToValue(key));
    var out: std.ArrayList(u8) = .empty;
    const a = b.scratch(vm);
    try out.appendSlice(a, "data-");
    for (name) |c| {
        if (std.ascii.isUpper(c)) try out.append(a, '-');
        try out.append(a, std.ascii.toLower(c));
    }
    return out.items;
}

fn dataGet(vm: *Vm, o: *Object, key: Value) Error!?Value {
    const node: *Node = @ptrCast(@alignCast(o.data.host.ptr.?));
    return try b.text(vm, node.attr((try dataName(vm, key)) orelse return null) orelse return null);
}

fn dataSet(vm: *Vm, o: *Object, key: Value, v: Value) Error!bool {
    const node: *Node = @ptrCast(@alignCast(o.data.host.ptr.?));
    try tree.setAttribute(node, (try dataName(vm, key)) orelse return false, try b.string(vm, v));
    return true;
}

fn dataDelete(vm: *Vm, o: *Object, key: Value) Error!bool {
    const node: *Node = @ptrCast(@alignCast(o.data.host.ptr.?));
    try tree.setAttribute(node, (try dataName(vm, key)) orelse return false, null);
    return true;
}

fn dataKeys(vm: *Vm, o: *Object, out: *std.ArrayList(Value)) Error!void {
    const node: *Node = @ptrCast(@alignCast(o.data.host.ptr.?));
    const a = b.scratch(vm);
    for (node.element().?.attributes.items) |attribute| {
        if (!std.mem.startsWith(u8, attribute.name, "data-")) continue;
        var name: std.ArrayList(u8) = .empty;
        var upper = false;
        for (attribute.name[5..]) |c| {
            if (c == '-') {
                upper = true;
                continue;
            }
            try name.append(a, if (upper) std.ascii.toUpper(c) else c);
            upper = false;
        }
        try out.append(vm.gpa, try vm.keyFrom(name.items));
    }
}

pub fn dataset(vm: *Vm, node: *Node) Error!Value {
    const o = try vm.newObjectWith(b.pageOfNode(node).prototype(.DOMStringMap), .host);
    o.data = .{ .host = .{ .class = &data_class, .ptr = node } };
    return .object(o);
}

pub fn attributeObject(vm: *Vm, node: *Node, name: []const u8) Error!Value {
    const value = node.attr(name) orelse return .null;
    const o = try vm.newObjectWith(b.pageOfNode(node).prototype(.Attr), .object);
    const local = if (std.mem.findScalar(u8, name, ':')) |i| name[i + 1 ..] else name;
    const fields = [_]struct { []const u8, Value }{
        .{ "name", try b.atom(vm, name) },       .{ "localName", try b.atom(vm, local) },
        .{ "value", try b.text(vm, value) },     .{ "nodeName", try b.atom(vm, name) },
        .{ "nodeValue", try b.text(vm, value) }, .{ "textContent", try b.text(vm, value) },
        .{ "namespaceURI", .null },              .{ "prefix", .null },
        .{ "ownerElement", try b.wrap(node) },   .{ "nodeType", .int(2) },
        .{ "specified", .true },
    };
    for (fields) |f| try vm.define(o, try vm.keyFrom(f[0]), f[1], .data);
    return .object(o);
}

const attributes_class: HostClass = .{ .name = "NamedNodeMap", .get = attributesGet, .keys = attributesKeys, .trace = b.node_class.trace };

fn attributesGet(vm: *Vm, o: *Object, key: Value) Error!?Value {
    const node: *Node = @ptrCast(@alignCast(o.data.host.ptr.?));
    const list = node.element().?.attributes.items;
    if (key.isInt()) {
        const i: usize = @intCast(key.asInt());
        return if (i < list.len) try attributeObject(vm, node, list[i].name) else null;
    }
    if (!key.isString() or key == vm.name(.length)) return null;
    const v = try attributeObject(vm, node, try b.string(vm, key));
    return if (v == .null) null else v;
}

fn attributesKeys(vm: *Vm, o: *Object, out: *std.ArrayList(Value)) Error!void {
    const node: *Node = @ptrCast(@alignCast(o.data.host.ptr.?));
    for (0..node.element().?.attributes.items.len) |i| try out.append(vm.gpa, .int(@intCast(i)));
}

pub fn attributes(vm: *Vm, node: *Node) Error!Value {
    const o = try vm.newObjectWith(b.pageOfNode(node).prototype(.NamedNodeMap), .host);
    o.data = .{ .host = .{ .class = &attributes_class, .ptr = node } };
    return .object(o);
}

fn attributesNode(vm: *Vm, v: Value) Error!*Node {
    return @ptrCast(@alignCast(b.hostPointer(v, &attributes_class) orelse return vm.throwType("Illegal invocation", .{})));
}

fn attributesLength(vm: *Vm, c: *const Call) Error!Value {
    return .int(@intCast((try attributesNode(vm, c.this)).element().?.attributes.items.len));
}

fn attributesItem(vm: *Vm, c: *const Call) Error!Value {
    const node = try attributesNode(vm, c.this);
    if (c.native().magic == 1) return attributeObject(vm, node, try b.string(vm, c.arg(0)));
    const list = node.element().?.attributes.items;
    const i = try vm.toUint32(c.arg(0));
    return if (i < list.len) attributeObject(vm, node, list[i].name) else .null;
}

fn iterable(vm: *Vm, page: *Page, i: @import("interfaces.zig").Interface, full: bool) Error!void {
    const array = Value.object(vm.realm.get(.array_prototype));
    const p = page.prototype(i);
    try vm.define(p, vm.wellKnown(.iterator), .object(vm.realm.get(.array_values)), .method);
    if (full) for ([_][]const u8{ "values", "keys", "entries" }) |n| try vm.define(p, try vm.keyFrom(n), try vm.getNamed(array, n), .method);
}

pub fn install(vm: *Vm, page: *Page) Error!void {
    for ([_]@import("interfaces.zig").Interface{ .NodeList, .HTMLCollection }) |i| {
        try nodes.accessor(vm, page, i, "length", length, null, 0);
        try nodes.method(vm, page, i, "item", item, 1, 0);
        try iterable(vm, page, i, i == .NodeList);
    }
    try nodes.method(vm, page, .NodeList, "forEach", forEach, 1, 0);
    try nodes.method(vm, page, .HTMLCollection, "namedItem", namedItem, 1, 0);
    for (std.enums.values(Change)) |k| try nodes.method(vm, page, .DOMTokenList, @tagName(k), changeTokens, 1, @backingInt(k));
    try nodes.accessor(vm, page, .DOMTokenList, "value", tokensValue, setTokensValue, 0);
    try nodes.accessor(vm, page, .DOMTokenList, "length", tokensLength, null, 0);
    try nodes.method(vm, page, .DOMTokenList, "item", tokensItem, 1, 0);
    try nodes.method(vm, page, .DOMTokenList, "forEach", tokensForEach, 1, 0);
    try nodes.method(vm, page, .DOMTokenList, "supports", tokensSupports, 1, 0);
    try nodes.method(vm, page, .DOMTokenList, "toString", tokensValue, 0, 0);
    try iterable(vm, page, .DOMTokenList, true);
    try nodes.accessor(vm, page, .NamedNodeMap, "length", attributesLength, null, 0);
    try nodes.method(vm, page, .NamedNodeMap, "item", attributesItem, 1, 0);
    try nodes.method(vm, page, .NamedNodeMap, "getNamedItem", attributesItem, 1, 1);
    try iterable(vm, page, .NamedNodeMap, false);
}
