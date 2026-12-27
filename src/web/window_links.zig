const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("../Page.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const Engine = @import("Engine.zig");
const site_data = @import("site_data.zig");
const tabs = @import("tabs.zig");
const url_parser = @import("url.zig");
const window = @import("window.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;
const HostClass = js.object.HostClass;

pub const Link = struct {
    engine: *Engine,
    tab: u32 = 0,
    page: u32 = 0,
    parent: u32 = 0,
    node: ?*Node = null,
    object: *Object,
    location: ?*Object = null,

    fn tabOf(l: *const Link) ?*tabs.Tab {
        if (l.node != null) return null;
        for (l.engine.tabs.list.items) |t| if (t.link_id == l.tab) return t;
        return null;
    }

    fn pageOf(l: *const Link) ?*Page {
        const node = l.node orelse {
            if (l.page != 0) return l.pageAt(l.page);
            const t = l.tabOf() orelse return null;
            return if (t.wants_close) null else t.page;
        };
        if (l.pageAt(l.parent) == null) return null;
        return if (node.isConnected()) Page.childOf(node) else null;
    }

    fn pageAt(l: *const Link, id: u32) ?*Page {
        for (l.engine.pages.items) |p| if (p.id == id) return if (p.detached) null else p;
        return null;
    }
};

pub const link_class: HostClass = .{ .name = "WindowProxy", .get = getProperty, .set = setProperty, .delete = deleteProperty, .keys = listKeys, .trace = traceLink, .finalize = finalizeLink };
const location_class: HostClass = .{ .name = "Location", .get = getLocation, .set = setLocation, .delete = refuseDelete, .trace = traceLocation };

fn linkOf(o: *const Object) *Link {
    return @ptrCast(@alignCast(o.data.host.ptr.?));
}

fn traceLink(o: *Object, h: *js.Heap) void {
    if (o.data.host.ptr == null) return;
    h.markOptional(linkOf(o).location);
}

fn traceLocation(o: *Object, h: *js.Heap) void {
    if (o.data.host.ptr == null) return;
    h.markCell(linkOf(o).object);
}

fn finalizeLink(o: *Object, gpa: Allocator) void {
    if (o.data.host.ptr == null) return;
    const l = linkOf(o);
    const list = &l.engine.tabs.links;
    if (std.mem.findScalar(*Link, list.items, l)) |i| _ = list.swapRemove(i);
    gpa.destroy(l);
}

fn newHost(vm: *Vm, class: *const HostClass) Error!*Object {
    const o = try vm.newObjectWith(null, .host);
    o.data = .{ .host = .{ .class = class, .ptr = null } };
    o.shape = try o.shape.toDictionary(&vm.heap, null);
    o.extensible = false;
    return o;
}

pub fn to(e: *Engine, page: *const Page) Error!*Link {
    const node = if (page.parent != null) page.frame_element else null;
    const parent = if (node != null) page.parent.?.id else 0;
    const tab = if (node != null) 0 else if (e.tabs.find(page.tab)) |t| t.link_id else 0;
    const own = if (node == null and tab == 0) page.id else 0;
    for (e.tabs.links.items) |l| if (l.tab == tab and l.page == own and l.parent == parent and l.node == node) return l;
    const o = try newHost(e.vm, &link_class);
    try e.tabs.links.ensureUnusedCapacity(e.gpa, 1);
    const l = try e.gpa.create(Link);
    l.* = .{ .engine = e, .tab = tab, .page = own, .parent = parent, .node = node, .object = o };
    e.tabs.links.appendAssumeCapacity(l);
    o.data.host.ptr = l;
    return l;
}

pub fn windowOf(viewer: *const Page, page: *Page) Error!Value {
    const w = page.window orelse return .null;
    if (tabs.topOf(viewer) == tabs.topOf(page) and try mayTouch(viewer, page)) return .object(w);
    return .object((try to(page.engine, page)).object);
}

pub fn isOpen(o: *const Object) bool {
    return linkOf(o).pageOf() != null;
}

pub fn reach(o: *const Object) ?*Page {
    if (o.data.host.ptr == null) return null;
    const l = linkOf(o);
    const page = l.pageOf() orelse return null;
    const viewer = b.pageOf(l.engine.vm);
    return if (mayTouch(viewer, page) catch false) page else null;
}

pub fn creatorOf(page: *const Page) *const Page {
    var p = page;
    while (p.origin_url == null and std.mem.startsWith(u8, p.url, "about:")) p = p.parent orelse break;
    return p;
}

pub fn mayTouch(viewer: *const Page, page: *const Page) Allocator.Error!bool {
    if (creatorOf(viewer) == creatorOf(page)) return true;
    var arena: std.heap.ArenaAllocator = .init(viewer.gpa);
    defer arena.deinit();
    const own = viewer.ownUrl();
    const other = page.ownUrl();
    const origin = try site_data.originOf(arena.allocator(), own);
    if (!std.mem.eql(u8, origin, "null") and !std.mem.eql(u8, origin, "file:")) return std.mem.eql(u8, origin, try site_data.originOf(arena.allocator(), other));
    const inherits = viewer.origin_url != null or page.origin_url != null;
    return inherits and !std.mem.startsWith(u8, own, "about:") and std.mem.eql(u8, own, other);
}

fn refuse(vm: *Vm, what: []const u8) Error {
    const origin = try site_data.originOf(b.scratch(vm), b.pageOf(vm).ownUrl());
    return b.throwDom(vm, "SecurityError", "{s}: Blocked a frame with origin \"{s}\" from accessing a cross-origin frame.", .{ what, origin });
}

const Open = enum { window, self, frames, closed, close, focus, blur, postMessage, location, top, parent, opener, length, then };

fn openName(vm: *Vm, key: Value) Error!?Open {
    return if (key.isString()) std.meta.stringToEnum(Open, try b.string(vm, key)) else null;
}

fn isQuiet(vm: *Vm, key: Value) bool {
    for ([_]Vm.WellKnown{ .toStringTag, .hasInstance, .isConcatSpreadable }) |s| if (key == vm.wellKnown(s)) return true;
    return false;
}

fn getProperty(vm: *Vm, o: *Object, key: Value) Error!?Value {
    const l = linkOf(o);
    const viewer = b.pageOf(vm);
    const page = l.pageOf();
    const is_own = if (page) |p| try mayTouch(viewer, p) else false;
    if (try openName(vm, key)) |name| switch (name) {
        .window, .self, .frames => return .object(o),
        .closed => return .boolean(page == null),
        .close => return try method(vm, o, "close", closeLink),
        .focus => return try method(vm, o, "focus", focusLink),
        .blur => return try method(vm, o, "blur", js.helpers.returnUndefined),
        .postMessage => return try method(vm, o, "postMessage", postToLink),
        .location => if (page != null and !is_own) return try locationOf(vm, l),
        .top => return try windowOf(viewer, @constCast(tabs.topOf(page orelse return .null))),
        .parent => return try windowOf(viewer, (page orelse return .null).parent orelse page.?),
        .opener => return if (tabs.of(page orelse return .null)) |t| (if (page.?.parent == null and t.opener != null and isOpen(t.opener.?)) try seen(viewer, t.opener.?) else .null) else .null,
        .length => return .int(if (page) |p| @intCast(p.children.items.len) else 0),
        .then => if (!is_own) return .undefined,
    };
    const p = page orelse return .undefined;
    if (!is_own) {
        if (isQuiet(vm, key)) return .undefined;
        if (key.isInt() and key.asInt() < p.children.items.len) return try windowOf(viewer, p.children.items[@intCast(key.asInt())]);
        return refuse(vm, "Failed to read a named property from 'Window'");
    }
    const global = p.window orelse return .undefined;
    if (!try vm.hasProperty(global, key)) return null;
    const v = try vm.getFrom(global, key, .object(global));
    if (v == Value.object(global)) return .object(o);
    return if (isLink(v)) try seen(viewer, v.asObject()) else v;
}

fn isLink(v: Value) bool {
    if (!v.isObject()) return false;
    const o = v.asObject();
    return o.class == .host and o.data.host.class == &link_class;
}

fn seen(viewer: *const Page, o: *Object) Error!Value {
    const page = linkOf(o).pageOf() orelse return .null;
    return windowOf(viewer, page);
}

fn method(vm: *Vm, o: *Object, name: []const u8, f: @import("../js/function.zig").NativeFn) Error!Value {
    return .object(try vm.newNative(try vm.keyFrom(name), f, .{ .captures = .{ .object(o), .undefined, .undefined } }));
}

fn setProperty(vm: *Vm, o: *Object, key: Value, value: Value) Error!bool {
    const page = linkOf(o).pageOf() orelse return true;
    if (try openName(vm, key) == .location) {
        try navigate(vm, page, value, false);
        return true;
    }
    if (!try mayTouch(b.pageOf(vm), page)) return refuse(vm, "Failed to set a named property on 'Window'");
    try vm.setProperty(.object(page.window orelse return true), key, value, false);
    return true;
}

fn deleteProperty(vm: *Vm, o: *Object, key: Value) Error!bool {
    const page = linkOf(o).pageOf() orelse return true;
    if (!try mayTouch(b.pageOf(vm), page)) return refuse(vm, "Failed to delete a named property from 'Window'");
    if (page.window) |w| _ = try vm.deleteOwn(w, key);
    return true;
}

fn listKeys(vm: *Vm, o: *Object, list: *std.ArrayList(Value)) Error!void {
    const page = linkOf(o).pageOf() orelse return;
    if (try mayTouch(b.pageOf(vm), page)) return if (page.window) |w| vm.ownKeys(w, list);
    for (std.enums.values(Open)) |name| try list.append(vm.gpa, try vm.keyFrom(@tagName(name)));
}

fn captured(c: *const Call) *Link {
    return linkOf(c.native().captures[0].asObject());
}

fn closeLink(_: *Vm, c: *const Call) Error!Value {
    const l = captured(c);
    const t = l.tabOf() orelse return .undefined;
    if (t.page) |page| tabs.requestClose(t, page);
    return .undefined;
}

fn focusLink(vm: *Vm, c: *const Call) Error!Value {
    const page = captured(c).pageOf() orelse return .undefined;
    const own = tabs.of(b.pageOf(vm)) orelse return .undefined;
    if (own.is_visible and b.engineOf(vm).isActivated()) tabs.of(page).?.wants_focus = true;
    return .undefined;
}

fn postToLink(vm: *Vm, c: *const Call) Error!Value {
    const page = captured(c).pageOf() orelse return .undefined;
    return window.post(vm, page, c);
}

fn navigate(vm: *Vm, page: *Page, value: Value, replaces: bool) Error!void {
    const from = b.pageOf(vm);
    const text = try b.string(vm, value);
    const url = try url_parser.parse(b.scratch(vm), text, from.base_url) orelse return b.throwDom(vm, "SyntaxError", "'{s}' is not a valid URL.", .{text});
    try page.navigateFrom(from, try url.format(b.scratch(vm)), null, replaces);
}

fn locationOf(vm: *Vm, l: *Link) Error!Value {
    if (l.location) |o| return .object(o);
    const o = try newHost(vm, &location_class);
    o.data.host.ptr = l;
    l.location = o;
    return .object(o);
}

fn getLocation(vm: *Vm, o: *Object, key: Value) Error!?Value {
    if (isQuiet(vm, key)) return .undefined;
    if (key.isString()) {
        const name = try b.string(vm, key);
        if (std.mem.eql(u8, name, "then")) return .undefined;
        if (std.mem.eql(u8, name, "replace")) return try method(vm, o, "replace", replaceLocation);
    }
    return refuse(vm, "Failed to read a named property from 'Location'");
}

fn setLocation(vm: *Vm, o: *Object, key: Value, value: Value) Error!bool {
    if (!key.isString() or !std.mem.eql(u8, try b.string(vm, key), "href")) return refuse(vm, "Failed to set a named property on 'Location'");
    if (linkOf(o).pageOf()) |page| try navigate(vm, page, value, false);
    return true;
}

fn refuseDelete(vm: *Vm, _: *Object, _: Value) Error!bool {
    return refuse(vm, "Failed to delete a named property from 'Location'");
}

fn replaceLocation(vm: *Vm, c: *const Call) Error!Value {
    if (captured(c).pageOf()) |page| try navigate(vm, page, c.arg(0), true);
    return .undefined;
}
