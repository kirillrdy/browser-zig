const std = @import("std");
const Allocator = std.mem.Allocator;
const css = @import("../css/style.zig");
const net = @import("../net.zig");
const Page = @import("../Page.zig");
const js = @import("../js/js.zig");
const collections = @import("../js/collections.zig");
const b = @import("bind.zig");
const Engine = @import("Engine.zig");
const events = @import("events.zig");
const links = @import("window_links.zig");
const site_data = @import("site_data.zig");
const url_parser = @import("url.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;

pub const max_tabs = 1000;
const max_opened = 20;
const max_name = 1 << 16;
const max_icon_bytes = 1 << 20;
const max_icon_side = 1024;

pub const Tab = struct {
    id: u32,
    link_id: u32,
    group: u32,
    arena: std.heap.ArenaAllocator,
    viewport: css.Viewport,
    pixel_ratio: f32,
    page: ?*Page = null,
    next: ?*Page = null,
    navigation: ?Engine.Navigation = null,
    name: std.ArrayList(u8) = .empty,
    opener: ?*Object = null,
    opened_by: u32 = 0,
    placed_by: u32 = 0,
    history_length: usize = 0,
    is_script_opened: bool = false,
    is_visible: bool = false,
    is_new: bool = true,
    wants_close: bool = false,
    wants_focus: bool = false,
    sessions: std.StringHashMapUnmanaged(Value) = .empty,
    icon: ?*Engine.Resource = null,
    icon_changed: bool = false,

    fn isLive(t: *const Tab) bool {
        return !t.wants_close;
    }
};

pub const State = struct {
    list: std.ArrayList(*Tab) = .empty,
    links: std.ArrayList(*links.Link) = .empty,
    next_id: u32 = 1,
    activated_by: u32 = 0,
    wanted: enum { usual, background, foreground } = .usual,

    pub fn find(s: *const State, id: u32) ?*Tab {
        if (id == 0) return null;
        for (s.list.items) |t| if (t.id == id) return t;
        return null;
    }

    fn newId(s: *State) u32 {
        defer s.next_id += 1;
        return s.next_id;
    }
};

pub fn deinit(e: *Engine) void {
    for (e.tabs.list.items) |t| free(e, t);
    e.tabs.list.deinit(e.gpa);
    e.tabs.links.deinit(e.gpa);
}

fn free(e: *Engine, t: *Tab) void {
    dropIcon(t);
    var sessions = t.sessions.keyIterator();
    while (sessions.next()) |k| e.gpa.free(k.*);
    t.sessions.deinit(e.gpa);
    t.name.deinit(e.gpa);
    t.arena.deinit();
    e.gpa.destroy(t);
}

pub fn trace(e: *Engine, h: *js.Heap) void {
    for (e.tabs.list.items) |t| {
        h.markOptional(t.opener);
        var sessions = t.sessions.valueIterator();
        while (sessions.next()) |v| h.mark(v.*);
    }
}

pub fn topOf(page: *const Page) *const Page {
    var p = page;
    while (p.parent) |x| p = x;
    return p;
}

pub fn isHidden(page: *const Page) bool {
    return !page.is_worker and topOf(page).is_hidden;
}

pub fn isThrottled(page: *const Page) bool {
    return !page.is_worker and topOf(page).is_throttled;
}

pub fn of(page: *const Page) ?*Tab {
    return page.engine.tabs.find(topOf(page).tab);
}

pub fn pixelRatio(page: *const Page) f32 {
    return if (of(page)) |t| t.pixel_ratio else page.engine.pixel_ratio;
}

pub fn create(e: *Engine, viewport: css.Viewport, pixel_ratio: f32) Allocator.Error!*Tab {
    const id = e.tabs.newId();
    const t = try e.gpa.create(Tab);
    errdefer e.gpa.destroy(t);
    t.* = .{ .id = id, .link_id = id, .group = id, .arena = .init(e.gpa), .viewport = viewport, .pixel_ratio = pixel_ratio };
    try e.tabs.list.append(e.gpa, t);
    return t;
}

pub fn load(e: *Engine, t: *Tab, to: Engine.Destination) Error!void {
    stopLoading(t);
    e.vm.enterNative();
    const page = try Page.create(e, null, null, t.viewport);
    t.next = page;
    page.tab = t.id;
    page.is_hidden = !t.is_visible;
    page.is_throttled = page.is_hidden;
    if (std.mem.startsWith(u8, to.url, "about:blank")) if (to.initiator) |from| {
        page.origin_url = try page.keep(from);
    };
    try page.open(to);
}

pub fn stopLoading(t: *Tab) void {
    const page = t.next orelse return;
    t.next = null;
    page.detach();
}

pub fn commit(e: *Engine, t: *Tab) Error!void {
    const page = t.next.?;
    t.next = null;
    if (t.page) |old| {
        try keepApart(e, t, old, page);
        old.detach();
    }
    t.page = page;
    dropIcon(t);
    if (t.is_visible) e.top = page;
}

fn keepApart(e: *Engine, t: *Tab, old: *Page, new: *Page) Error!void {
    if (!try links.mayTouch(old, new) and t.opener == null) t.name.clearRetainingCapacity();
    if (try agrees(old, new)) return;
    t.opener = null;
    t.link_id = e.tabs.newId();
    t.group = t.link_id;
    t.name.clearRetainingCapacity();
}

fn agrees(old: *Page, new: *Page) Error!bool {
    if (new.opener_policy == .none and old.opener_policy != .same_origin) return true;
    return old.opener_policy == new.opener_policy and try links.mayTouch(old, new);
}

pub fn policyOf(headers: []const u8, url: []const u8, a: Allocator) Allocator.Error!Page.OpenerPolicy {
    if (!try @import("workers.zig").isTrusted(a, url)) return .none;
    const text = net.headerOf(headers, "cross-origin-opener-policy") orelse return .none;
    const value = std.mem.trim(u8, text[0 .. std.mem.findScalar(u8, text, ';') orelse text.len], " \t");
    if (std.mem.eql(u8, value, "same-origin")) return .same_origin;
    return if (std.mem.eql(u8, value, "same-origin-allow-popups")) .allows_popups else .none;
}

pub fn close(e: *Engine, t: *Tab) void {
    stopLoading(t);
    if (t.page) |page| {
        if (e.top == page) e.top = null;
        page.detach();
    }
    const i = std.mem.findScalar(*Tab, e.tabs.list.items, t).?;
    _ = e.tabs.list.orderedRemove(i);
    free(e, t);
}

pub fn collect(e: *Engine) Error!void {
    e.vm.enterNative();
    var stored = e.storages.iterator();
    while (stored.next()) |x| {
        const is_used = try rehome(e, x.value_ptr.*, x.key_ptr.*[std.mem.findScalar(u8, x.key_ptr.*, ':').? + 1 ..]);
        if (!is_used and try isIdle(e.vm, x.value_ptr.asObject())) e.storages.removeByPtr(x.key_ptr);
    }
    for (e.tabs.list.items) |t| {
        var sessions = t.sessions.iterator();
        while (sessions.next()) |x| _ = try rehome(e, x.value_ptr.*, x.key_ptr.*);
    }
    e.vm.exception = .undefined;
    for (e.pages.items) |p| if (!p.detached) {
        e.vm.realm = p.realm;
        break;
    };
    e.vm.collect();
    e.reap();
    e.trimCache();
}

fn isIdle(vm: *Vm, map: *Object) Error!bool {
    if (map.cell(collections.MapData).index.count() > 0) return false;
    for ([_][]const u8{ "pending", "workers" }) |name| {
        const inner = try vm.getNamed(.object(map), name);
        if (inner.isObject() and inner.asObject().class == .map and inner.asObject().cell(collections.MapData).index.count() > 0) return false;
    }
    return true;
}

fn rehome(e: *Engine, map: Value, origin: []const u8) Error!bool {
    const home = for (e.pages.items) |p| {
        if (!p.detached and std.mem.eql(u8, try site_data.originOf(e.scratch.allocator(), p.ownUrl()), origin)) break p.realm.get(.map_prototype);
    } else null;
    try map.asObject().setPrototypeRaw(&e.vm.heap, home);
    return home != null;
}

pub fn activate(e: *Engine, wanted: *Tab) Error!void {
    e.top = wanted.page;
    e.activated_at = null;
    for (e.tabs.list.items) |t| if (t != wanted) try setVisible(e, t, false);
    try setVisible(e, wanted, true);
}

fn setVisible(e: *Engine, t: *Tab, is_visible: bool) Error!void {
    if (t.is_visible == is_visible) return;
    t.is_visible = is_visible;
    if (t.next) |page| markHidden(page, !is_visible);
    const page = t.page orelse return;
    markHidden(page, !is_visible);
    for (e.pages.items) |p| {
        if (p.detached or p.is_worker or topOf(p) != page) continue;
        if (is_visible) p.needs_style = true;
        try e.queue(p, fireVisibility);
    }
    page.needs_paint = true;
}

fn markHidden(page: *Page, is_hidden: bool) void {
    page.is_hidden = is_hidden;
    page.is_throttled = is_hidden;
}

fn fireVisibility(page: *Page) Error!void {
    _ = try events.fire(page, try b.wrap(page.document.root), "Event", "visibilitychange", .{ .bubbles = true });
}

pub fn update(e: *Engine) void {
    for (e.tabs.list.items) |t| if (t.page) |page| {
        page.is_throttled = page.is_hidden and !isAudible(e, page);
    };
}

fn isAudible(e: *const Engine, top: *const Page) bool {
    for (e.pages.items) |p| {
        if (p.players.items.len == 0 or p.detached or topOf(p) != top) continue;
        for (p.players.items) |m| if (m.player.running and m.player.has_sound and m.player.volume > 0) return true;
    }
    return false;
}

pub fn request(page: *Page, wanted: Engine.Navigation) void {
    if (page.detached) return;
    const e = page.engine;
    if (of(page)) |t| t.navigation = wanted else e.navigation = wanted;
}

pub fn navigationArena(page: *Page) Allocator {
    const t = of(page) orelse return page.engine.permanent.allocator();
    t.navigation = null;
    _ = t.arena.reset(.retain_capacity);
    return t.arena.allocator();
}

pub const Choice = union(enum) { page: *Page, new: []const u8 };

pub fn choose(page: *Page, name: []const u8) Error!Choice {
    const same = std.ascii.eqlIgnoreCase;
    if (name.len == 0 or same(name, "_self")) return .{ .page = page };
    if (same(name, "_parent")) return .{ .page = page.parent orelse page };
    var top = page;
    while (top.parent) |p| top = p;
    if (same(name, "_top")) return .{ .page = top };
    if (same(name, "_blank")) return .{ .new = "" };
    if (try findFrame(page, top, name)) |p| return .{ .page = p };
    const own = of(page) orelse return .{ .new = name };
    for (page.engine.tabs.list.items) |t| {
        if (t.group != own.group or !t.isLive()) continue;
        const other = t.page orelse continue;
        if (std.mem.eql(u8, t.name.items, name) and try mayNavigate(page, own, t)) return .{ .page = other };
        if (t != own) if (try findFrame(page, other, name)) |p| return .{ .page = p };
    }
    return .{ .new = name };
}

fn mayNavigate(page: *Page, own: *const Tab, t: *const Tab) Error!bool {
    return t == own or t.opened_by == own.id or own.opened_by == t.id or try links.mayTouch(page, t.page.?);
}

fn findFrame(from: *Page, page: *Page, name: []const u8) Error!?*Page {
    for (page.children.items) |child| {
        if (std.mem.eql(u8, nameOf(child), name) and (holds(from, child) or try links.mayTouch(from, page))) return child;
        if (try findFrame(from, child, name)) |found| return found;
    }
    return null;
}

fn holds(outer: *const Page, inner: *const Page) bool {
    var it: ?*const Page = inner;
    while (it) |p| : (it = p.parent) if (p == outer) return true;
    return false;
}

fn nameOf(page: *const Page) []const u8 {
    if (page.parent == null) if (page.engine.tabs.find(page.tab)) |t| return t.name.items;
    if (page.name) |n| return n;
    return if (page.frame_element) |n| n.attr("name") orelse "" else "";
}

fn setName(page: *Page, name: []const u8) Allocator.Error!void {
    const text = name[0..@min(name.len, max_name)];
    if (page.parent == null) if (page.engine.tabs.find(page.tab)) |t| {
        t.name.clearRetainingCapacity();
        return t.name.appendSlice(page.gpa, text);
    };
    const kept = try page.gpa.dupe(u8, text);
    if (page.name) |old| page.gpa.free(old);
    page.name = kept;
}

const Relations = struct { has_opener: bool = false, is_cut: bool = false };

fn relationsOf(node: *const Node) Relations {
    var out: Relations = .{};
    var words = std.mem.tokenizeAny(u8, node.attr("rel") orelse return out, " \t\r\n\x0c");
    while (words.next()) |w| {
        if (std.ascii.eqlIgnoreCase(w, "noopener") or std.ascii.eqlIgnoreCase(w, "noreferrer")) out.is_cut = true;
        if (std.ascii.eqlIgnoreCase(w, "opener")) out.has_opener = true;
    }
    return out;
}

fn baseTarget(node: *const Node) []const u8 {
    const root = node.document.root;
    var it: ?*Node = root.following(root);
    while (it) |n| : (it = n.following(root)) {
        if (n.isTag(.body)) break;
        if (n.isTag(.base)) if (n.attr("target")) |name| return name;
    }
    return "";
}

pub fn follow(page: *Page, node: *Node, wanted_name: ?[]const u8, url: []const u8, post: ?net.Post) Error!void {
    const e = page.engine;
    const name = wanted_name orelse baseTarget(node);
    const wanted = e.tabs.wanted;
    e.tabs.wanted = .usual;
    if (wanted != .usual and post == null and of(page) != null) return openFor(page, url, wanted == .foreground);
    switch (try choose(page, name)) {
        .page => |target| try target.navigateFrom(page, url, post, false),
        .new => |new_name| {
            if (of(page) == null) return (try choose(page, "_top")).page.navigateFrom(page, url, post, false);
            const relations = relationsOf(node);
            if (!try mayLoad(page, url) or !try mayOpen(page)) return;
            e.activated_at = null;
            _ = try start(page, .{
                .url = url,
                .post = post,
                .name = new_name,
                .has_opener = !relations.is_cut and (relations.has_opener or new_name.len > 0),
            });
        },
    }
}

pub fn openFor(page: *Page, url: []const u8, is_foreground: bool) Error!void {
    if (!try mayLoad(page, url) or page.engine.tabs.list.items.len >= max_tabs) return;
    const t = try start(page, .{ .url = url, .is_foreground = is_foreground });
    t.is_script_opened = false;
    t.opened_by = 0;
}

fn mayLoad(page: *Page, url: []const u8) Error!bool {
    const parsed = try url_parser.parse(page.engine.scratch.allocator(), url, null) orelse return false;
    if (std.mem.eql(u8, parsed.scheme, "about:")) return std.mem.eql(u8, parsed.path, "blank");
    if (std.mem.eql(u8, parsed.scheme, "data:") or std.mem.eql(u8, parsed.scheme, "javascript:")) return false;
    return net.mayAccess(page.ownUrl(), url);
}

fn mayOpen(page: *Page) Error!bool {
    const e = page.engine;
    const own = of(page) orelse return false;
    if (!own.is_visible or !e.isActivated() or e.tabs.list.items.len >= max_tabs) return false;
    var opened: usize = 0;
    for (e.tabs.list.items) |t| opened += @intFromBool(t.opened_by == own.id);
    return opened < max_opened and try wasActivated(page);
}

fn wasActivated(page: *Page) Error!bool {
    const id = page.engine.tabs.activated_by;
    if (id == 0) return true;
    for (page.engine.pages.items) |p| if (p.id == id and !p.detached) return holds(page, p) or try links.mayTouch(page, p);
    return false;
}

const Start = struct {
    url: []const u8,
    post: ?net.Post = null,
    name: []const u8 = "",
    has_opener: bool = false,
    is_foreground: bool = true,
};

fn start(from: *Page, options: Start) Error!*Tab {
    const e = from.engine;
    const own = of(from).?;
    const t = try create(e, own.viewport, own.pixel_ratio);
    t.is_script_opened = true;
    t.opened_by = own.id;
    t.placed_by = own.id;
    t.wants_focus = options.is_foreground;
    try t.name.appendSlice(e.gpa, options.name[0..@min(options.name.len, max_name)]);
    if (options.has_opener) {
        t.group = own.group;
        t.opener = (try links.to(e, from)).object;
        try copySessions(e, own, t);
        t.page = try blankPage(from, t);
    }
    const is_blank = options.url.len == 0 or std.mem.startsWith(u8, options.url, "about:blank");
    if (options.has_opener and is_blank) return t;
    const a = t.arena.allocator();
    const to: Engine.Destination = .{
        .url = if (options.url.len == 0) "about:blank" else try a.dupe(u8, options.url),
        .post = if (options.post) |p| .{ .body = try a.dupe(u8, p.body), .content_type = try a.dupe(u8, p.content_type) } else null,
        .initiator = if (is_blank) null else try a.dupe(u8, from.ownUrl()),
        .by_user = true,
    };
    t.navigation = if (options.has_opener) .{ .replace = to } else .{ .push = to };
    return t;
}

fn blankPage(from: *Page, t: *Tab) Error!*Page {
    const page = try Page.create(from.engine, null, null, t.viewport);
    page.tab = t.id;
    page.is_hidden = true;
    page.is_throttled = true;
    page.origin_url = try page.keep(from.ownUrl());
    page.base_url = try page.keep(from.base_url);
    page.images.base_url = page.base_url;
    page.opener_policy = from.opener_policy;
    page.controller = from.controller;
    page.loader.builder = .init(page.document, "");
    while (try page.loader.builder.?.step() != .end) {}
    page.loader.builder = null;
    page.loader.phase = .complete;
    return page;
}

fn copySessions(e: *Engine, from: *Tab, to: *Tab) Error!void {
    var it = from.sessions.iterator();
    while (it.next()) |x| {
        const map = try newSession(e, to, x.key_ptr.*);
        const target = map.asObject().cell(collections.MapData);
        for (x.value_ptr.asObject().cell(collections.MapData).entries.items) |entry| if (entry.key != .empty) try target.put(e.vm, entry.key, entry.value);
    }
}

fn newSession(e: *Engine, t: *Tab, origin: []const u8) Error!Value {
    const vm = e.vm;
    const map: Value = .object(try collections.newMapObject(vm, .map, vm.realm.get(.map_prototype)));
    const kept = try e.gpa.dupe(u8, origin);
    errdefer e.gpa.free(kept);
    try t.sessions.put(e.gpa, kept, map);
    return map;
}

pub fn sessionOf(page: *Page, origin: []const u8) Error!?Value {
    const t = of(page) orelse return null;
    return t.sessions.get(origin) orelse try newSession(page.engine, t, origin);
}

pub fn clearSessions(e: *Engine, origin: []const u8) void {
    for (e.tabs.list.items) |t| if (t.sessions.get(origin)) |map| map.asObject().cell(collections.MapData).clear();
}

pub fn askForIcon(e: *Engine, t: *Tab) Error!void {
    const page = t.page orelse return;
    e.enter(page);
    const a = e.scratch.allocator();
    const url = net.resolve(a, page.base_url, iconAddress(page) orelse return) catch return;
    if (!net.mayAccess(page.ownUrl(), url)) return;
    _ = try e.fetch(.{ .url = url, .destination = .image, .mode = .no_cors }, .{ .page = page, .context = t, .notify = iconLoaded }, true);
}

fn iconAddress(page: *Page) ?[]const u8 {
    const root = page.document.root;
    var found: ?[]const u8 = null;
    var it: ?*Node = root;
    while (it) |n| : (it = n.following(root)) {
        if (!n.isTag(.link)) continue;
        const href = std.mem.trim(u8, n.attr("href") orelse continue, " \t\r\n");
        if (href.len == 0) continue;
        var words = std.mem.tokenizeAny(u8, n.attr("rel") orelse continue, " \t\r\n");
        while (words.next()) |w| if (std.ascii.eqlIgnoreCase(w, "icon")) {
            found = href;
        };
    }
    if (found != null) return found;
    return if (std.ascii.startsWithIgnoreCase(page.url, "http")) "/favicon.ico" else null;
}

fn iconLoaded(context: *anyopaque, r: *Engine.Resource) Error!void {
    const t: *Tab = @ptrCast(@alignCast(context));
    if (!r.ok() or r.body().len > max_icon_bytes) return;
    const image = try r.decodedImage() orelse return;
    if (!((image.natural.width orelse 0) <= max_icon_side and (image.natural.height orelse 0) <= max_icon_side)) return;
    dropIcon(t);
    r.refs += 1;
    t.icon = r;
}

fn dropIcon(t: *Tab) void {
    t.icon_changed = true;
    const r = t.icon orelse return;
    t.icon = null;
    r.release();
}

fn isCut(features: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, features, ", \t\r\n\x0c");
    while (words.next()) |w| {
        const name, const value = std.mem.cutScalar(u8, w, '=') orelse .{ w, "yes" };
        if (!std.ascii.eqlIgnoreCase(name, "noopener") and !std.ascii.eqlIgnoreCase(name, "noreferrer")) continue;
        if (value.len == 0 or std.ascii.eqlIgnoreCase(value, "yes") or std.ascii.eqlIgnoreCase(value, "true")) return true;
        if ((std.fmt.parseInt(i32, value, 10) catch 0) != 0) return true;
    }
    return false;
}

test isCut {
    for ([_][]const u8{ "noopener", "width=5, NoReferrer", "noopener=1,left=2", "noopener=yes", "noopener=" }) |x| try std.testing.expect(isCut(x));
    for ([_][]const u8{ "", "noopener=0", "noopener=no", "width=5", "opener", "popup=noopener" }) |x| try std.testing.expect(!isCut(x));
}

pub fn open(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const e = page.engine;
    if (page.detached or of(page) == null) return .null;
    const reference = if (c.arg(0) == .undefined) "" else try b.string(vm, c.arg(0));
    const given = if (c.arg(1) == .undefined) "" else try b.string(vm, c.arg(1));
    const name = if (given.len == 0) "_blank" else given;
    const cut = c.arg(2) != .undefined and isCut(try b.string(vm, c.arg(2)));
    const url = if (reference.len == 0) "" else blk: {
        const parsed = try url_parser.parse(b.scratch(vm), reference, page.base_url) orelse
            return b.throwDom(vm, "SyntaxError", "Failed to execute 'open' on 'Window': Unable to open a window with invalid URL '{s}'.", .{reference});
        break :blk try parsed.format(b.scratch(vm));
    };
    switch (try choose(page, name)) {
        .page => |target| {
            if (url.len > 0) try target.navigateFrom(page, url, null, false);
            if (of(target)) |t| if (e.isActivated() and try wasActivated(page)) {
                t.wants_focus = true;
            };
            return if (cut) .null else links.windowOf(page, target);
        },
        .new => |new_name| {
            if (url.len > 0 and !try mayLoad(page, url) or !try mayOpen(page)) return .null;
            e.activated_at = null;
            const t = try start(page, .{ .url = url, .name = new_name, .has_opener = !cut });
            return if (cut) .null else links.windowOf(page, t.page.?);
        },
    }
}

pub fn requestClose(t: *Tab, page: *const Page) void {
    if (t.is_script_opened or (t.history_length <= 1 and page.entries.items.len <= 1)) t.wants_close = true;
}

fn closeOwn(vm: *Vm, _: *const Call) Error!Value {
    const page = b.pageOf(vm);
    if (page.parent != null or page.detached) return .undefined;
    if (of(page)) |t| requestClose(t, page);
    return .undefined;
}

fn getName(vm: *Vm, _: *const Call) Error!Value {
    return b.text(vm, nameOf(b.pageOf(vm)));
}

fn putName(vm: *Vm, c: *const Call) Error!Value {
    try setName(b.pageOf(vm), try b.string(vm, c.arg(0)));
    return .undefined;
}

fn getClosed(vm: *Vm, _: *const Call) Error!Value {
    const page = b.pageOf(vm);
    if (page.detached) return .true;
    return .boolean(if (of(page)) |t| t.wants_close else false);
}

fn getOpener(vm: *Vm, _: *const Call) Error!Value {
    const page = b.pageOf(vm);
    if (page.parent != null) return .null;
    const o = (of(page) orelse return .null).opener orelse return .null;
    return if (links.isOpen(o)) .object(o) else .null;
}

fn putOpener(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    if (c.arg(0) == .null) {
        if (page.parent == null) if (of(page)) |t| {
            t.opener = null;
        };
        return .undefined;
    }
    _ = try vm.defineOwn(page.realm.global, try vm.keyFrom("opener"), .data(c.arg(0), .data));
    return .undefined;
}

pub fn install(vm: *Vm, page: *Page) Error!void {
    const w = page.realm.global;
    for ([_]struct { []const u8, js.Vm.NativeOptions, @import("../js/function.zig").NativeFn }{ .{ "open", .{}, open }, .{ "close", .{}, closeOwn } }) |x| {
        const key = try vm.keyFrom(x[0]);
        try vm.define(w, key, .object(try vm.newNative(key, x[2], x[1])), .data);
    }
    const Accessor = struct { []const u8, @import("../js/function.zig").NativeFn, ?@import("../js/function.zig").NativeFn };
    for ([_]Accessor{ .{ "name", getName, putName }, .{ "opener", getOpener, putOpener }, .{ "closed", getClosed, null } }) |x| {
        const key = try vm.keyFrom(x[0]);
        const setter = if (x[2]) |f| try vm.newNative(key, f, .{}) else null;
        try vm.defineAccessor(w, key, try vm.newNative(key, x[1], .{}), setter, .{ .configurable = true, .enumerable = true });
    }
}
