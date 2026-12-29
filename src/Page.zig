const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = @import("Arena.zig");
const dom = @import("dom.zig");
const Node = dom.Node;
const net = @import("net.zig");
const Cookies = @import("Cookies.zig");
const css = @import("css/style.zig");
const Cascade = @import("css/cascade.zig");
const css_parser = @import("css/parser.zig");
const Image = @import("Image.zig");
const layout = @import("layout.zig");
const Builder = @import("layout/Builder.zig");
const TreeBuilder = @import("html/TreeBuilder.zig");
const js = @import("js/js.zig");
const Value = js.Value;
const Object = js.Object;
const Heap = js.Heap;
const Error = js.Vm.Error;
const b = @import("web/bind.zig");
const canvas = @import("web/canvas.zig");
const Engine = @import("web/Engine.zig");
const events = @import("web/events.zig");
const forms = @import("web/forms.zig");
const geometry = @import("web/geometry.zig");
const interfaces = @import("web/interfaces.zig");
const loading = @import("web/loading.zig");
const links = @import("web/window_links.zig");
const media = @import("web/media.zig");
const range = @import("web/range.zig");
const tabs = @import("web/tabs.zig");
const threads = @import("web/threads/threads.zig");
const tree_ops = @import("web/tree.zig");
const url_parser = @import("web/url.zig");
const workers = @import("web/workers.zig");
const window_bindings = @import("web/window.zig");

const Page = @This();

pub const Entry = struct { url: []const u8, state: Value, scroll: [2]f32 = .{ 0, 0 } };
pub const FrameCallback = struct { id: i32, callback: Value };
pub const Rect = geometry.Rect;
pub const OpenerPolicy = enum { none, allows_popups, same_origin };

gpa: Allocator,
engine: *Engine,
arena: Arena,
rules_arena: Arena,
style_arena: Arena,
layout_arena: Arena,
scratch: Arena,
realm: *js.Realm,
id: u32,
is_worker: bool = false,
is_ending: bool = false,
is_starting: bool = false,
bypasses_cache: bool = false,
prefers_cache: bool = false,
sources: std.StringHashMapUnmanaged(net.Response) = .empty,
context: ?*const @import("web/threads/Thread.zig").Context = null,
origin_url: ?[]const u8 = null,
fonts: @import("font/WebFonts.zig") = undefined,
fonts_queued: bool = false,
controller: ?*Page = null,
window: ?*Object = null,
document: *dom.Document,
parent: ?*Page = null,
frame_element: ?*Node = null,
children: std.ArrayList(*Page) = .empty,
url: []const u8 = "about:blank",
base_url: []const u8 = "about:blank",
title: []const u8 = "",
viewport: css.Viewport,
started: f64,
detached: bool = false,
tab: u32 = 0,
is_hidden: bool = false,
is_throttled: bool = false,
name: ?[]const u8 = null,
opener_policy: OpenerPolicy = .none,

listeners: events.Listeners = .{},
listened: std.ArrayList(*events.Listeners) = .empty,
event_prototypes: []*Object = &.{},
event_count: usize = 0,
prototypes: [interfaces.count]*Object = undefined,
prototype_count: usize = 0,
constructors: [interfaces.count]?*Object = @splat(null),
wrappers: std.ArrayList(*Object) = .empty,
retained: std.ArrayList(*Page) = .empty,
observers: std.ArrayList(*tree_ops.Observer) = .empty,
notify_observers: Value = .undefined,
prelude: Value = .undefined,
definitions: std.StringHashMapUnmanaged(*tree_ops.Definition) = .empty,
definition_waiters: std.StringHashMapUnmanaged(*Object) = .empty,
ranges: std.ArrayList(*range.Range) = .empty,
range_adjusted: bool = false,
selection: ?*range.Range = null,
selection_backward: bool = false,
selection_object: ?*Object = null,
contexts: std.ArrayList(*canvas.Context) = .empty,
internals: std.ArrayList(*@import("web/internals.zig")) = .empty,
linked_controls: std.ArrayList(*Node) = .empty,
has_custom_controls: bool = false,
players: std.ArrayList(*media.Media) = .empty,
frame_callbacks: std.ArrayList(FrameCallback) = .empty,
frame_id: i32 = 0,
geometry_observer: Value = .undefined,
has_geometry_observers: bool = false,
entries: std.ArrayList(Entry) = .empty,
entry: usize = 0,

cascade: Cascade,
needs_rules: bool = true,
needs_style: bool = true,
needs_layout: bool = true,
needs_paint: bool = true,
frame_only: bool = false,
dirty_frame: ?*Page = null,
has_new_frame: bool = false,
rebuild: bool = true,
title_changed: bool = false,
generation: u32 = 0,
layout_size: usize = 0,
tree: layout.Tree = .{},
images: Image.Store = .{},
scroll: [2]f32 = .{ 0, 0 },
focus_value: ?[]const u8 = null,

current_script: ?*Node = null,
parsing: bool = false,
loader: loading.Loader = .{},

const home_page = @embedFile("home.html");

pub fn create(engine: *Engine, parent: ?*Page, frame: ?*Node, viewport: css.Viewport) Error!*Page {
    return createAs(engine, parent, frame, viewport, false);
}

pub fn createWorker(engine: *Engine, url: []const u8) Error!*Page {
    return createWorkerAs(engine, url, null);
}

pub fn createDedicated(engine: *Engine, context: *const @import("web/threads/Thread.zig").Context) Error!*Page {
    const page = try createWorkerAs(engine, context.url, context);
    page.is_starting = true;
    return page;
}

fn createWorkerAs(engine: *Engine, url: []const u8, context: ?*const @import("web/threads/Thread.zig").Context) Error!*Page {
    const page = try createAs(engine, null, null, .{ .width = 0, .height = 0 }, true);
    page.url = try page.keep(url);
    page.base_url = page.url;
    page.context = context;
    if (context) |x| page.origin_url = x.origin_url;
    const vm = engine.vm;
    const is_trusted = try workers.isTrusted(engine.scratch.allocator(), page.ownUrl());
    _ = try vm.call(try vm.getNamed(page.prelude, "becomeWorker"), .undefined, &.{ .boolean(context != null), .boolean(is_trusted) });
    return page;
}

fn createAs(engine: *Engine, parent: ?*Page, frame: ?*Node, viewport: css.Viewport, is_worker: bool) Error!*Page {
    const gpa = engine.gpa;
    const vm = engine.vm;
    const page = try gpa.create(Page);
    page.* = .{
        .gpa = gpa,
        .engine = engine,
        .arena = .init(gpa),
        .rules_arena = .init(gpa),
        .style_arena = .init(gpa),
        .layout_arena = .init(gpa),
        .scratch = .init(gpa),
        .realm = undefined,
        .id = engine.nextPage(),
        .is_worker = is_worker,
        .document = undefined,
        .parent = parent,
        .frame_element = frame,
        .viewport = viewport,
        .started = engine.now(),
        .cascade = undefined,
    };
    page.cascade = .init(page.style_arena.allocator());
    page.cascade.rules_arena = page.rules_arena.allocator();
    page.fonts = .{ .arena = page.arena.allocator(), .lib = engine.lib, .context = page, .wants = @import("web/fonts.zig").wanted };
    page.cascade.fallback.fonts = &page.fonts;
    page.cascade.viewport = viewport;
    page.cascade.provider = .{ .context = page, .sheets = loading.shadowSheets };
    page.images.source = .{ .context = page, .request = loading.requestImage };
    page.images.recent = try page.arena.allocator().create(Image.Store.Recent);
    page.images.recent.?.* = .{ .arena = page.arena.allocator() };
    const saved: ?*js.Realm = if (vm.has_realm) vm.realm else null;
    defer if (saved) |s| {
        vm.realm = s;
    };
    page.realm = try js.newRealm(vm);
    vm.realm = page.realm;
    page.realm.host = page;
    try engine.pages.append(gpa, page);
    const w = page.realm.global;
    w.class = .platform;
    w.data = .{ .host = .{ .class = &b.window_class, .ptr = page } };
    page.engine.vm.heap.registerFinalizer(w);
    page.window = w;
    try page.setDocument("about:blank");
    try page.entries.append(gpa, .{ .url = page.url, .state = .null });
    try interfaces.install(vm, page);
    try w.setPrototypeRaw(&vm.heap, page.prototype(.Window));
    page.notify_observers = .object(try vm.newNative(vm.name(.empty), tree_ops.notifyObservers, .{}));
    const code = engine.prelude orelse blk: {
        const code = try vm.compileScript(@embedFile("web/prelude.js"), .{ .url = "browser:prelude" });
        engine.prelude = code;
        break :blk code;
    };
    const setup = try vm.runCode(code, page.realm.this);
    page.prelude = try vm.call(setup, .undefined, &.{.object(try window_bindings.hostObject(vm))});
    if (!is_worker) try tabs.install(vm, page);
    if (parent) |p| try p.children.append(gpa, page);
    return page;
}

fn setDocument(page: *Page, url: []const u8) Allocator.Error!void {
    page.document = try .create(page.arena.allocator());
    page.document.page = page;
    page.document.has_view = true;
    page.document.validity = @import("web/validation.zig").validityOf;
    page.url = try page.keep(url);
    page.base_url = page.url;
    page.images.base_url = page.base_url;
}

pub fn deinit(page: *Page) void {
    const gpa = page.gpa;
    for (page.contexts.items) |c| c.deinit();
    for (page.internals.items) |i| i.destroy(gpa);
    for (page.players.items) |m| m.deinit();
    for (page.listened.items) |l| l.items.deinit(gpa);
    page.listeners.items.deinit(gpa);
    if (page.name) |n| gpa.free(n);
    page.loader.deinit(page);
    page.children.deinit(gpa);
    page.frame_callbacks.deinit(gpa);
    page.entries.deinit(gpa);
    page.layout_arena.deinit();
    page.style_arena.deinit();
    page.rules_arena.deinit();
    page.scratch.deinit();
    page.arena.deinit();
    gpa.destroy(page);
}

pub fn detach(page: *Page) void {
    if (page.detached) return;
    page.detached = true;
    while (page.children.items.len > 0) page.children.items[page.children.items.len - 1].detach();
    if (page.parent) |p| {
        for (p.children.items, 0..) |c, i| if (c == page) {
            _ = p.children.orderedRemove(i);
            break;
        };
        if (page.frame_element) |n| if (n.state) |s| if (s.frame == @as(?*anyopaque, page)) {
            s.frame = null;
        };
    }
    page.frame_callbacks.clearRetainingCapacity();
    for (page.players.items) |m| m.stop();
    workers.left(page) catch {};
    threads.endOf(page.engine, page);
    page.engine.forget(page);
}

pub fn collected(page: *Page) void {
    page.window = null;
    page.detached = true;
    page.engine.dead.append(page.gpa, page) catch {};
}

pub fn trace(page: *Page, h: *Heap) void {
    h.markCell(page.realm);
    page.listeners.trace(h);
    for (page.listened.items) |l| l.trace(h);
    for (page.event_prototypes[0..page.event_count]) |o| h.markCell(o);
    for (page.prototypes[0..page.prototype_count]) |o| h.markCell(o);
    for (page.constructors) |o| h.markOptional(o);
    for (page.wrappers.items) |o| {
        if ((o.class == .platform or o.class == .host) and o.data.host.class == &b.node_class) {
            const node: *Node = @ptrCast(@alignCast(o.data.host.ptr.?));
            if ((node.parent != null or node.data == .document) and node.isConnected()) h.markCell(o);
        } else {
            h.markCell(o);
        }
    }
    for (page.retained.items) |p| h.markOptional(p.window);
    h.markAll(&.{ page.notify_observers, page.prelude, page.geometry_observer });
    var definitions = page.definitions.valueIterator();
    while (definitions.next()) |d| d.*.trace(h);
    var waiters = page.definition_waiters.valueIterator();
    while (waiters.next()) |o| h.markCell(o.*);
    if (page.selection) |r| h.markOptional(r.object);
    h.markOptional(page.selection_object);
    for (page.contexts.items) |c| c.trace(h);
    for (page.internals.items) |i| i.trace(h);
    for (page.players.items) |m| h.markCell(m.object);
    for (page.frame_callbacks.items) |f| h.mark(f.callback);
    for (page.entries.items) |e| h.mark(e.state);
    if (page.parent) |p| h.markOptional(p.window);
    for (page.children.items) |c| h.markOptional(c.window);
    page.loader.trace(h);
}

pub fn prototype(page: *const Page, i: interfaces.Interface) *Object {
    return page.prototypes[@backingInt(i)];
}

pub fn wrapNode(page: *Page, node: *Node) Error!Value {
    const vm = page.engine.vm;
    const o = try vm.newObjectWith(page.prototype(interfaces.forNode(node)), if (node.isTag(.form)) .host else .platform);
    o.data = .{ .host = .{ .class = &b.node_class, .ptr = node } };
    node.wrapper = o;
    try page.wrappers.append(page.arena.allocator(), o);
    return .object(o);
}

pub fn now(page: *const Page) f64 {
    return @floor((page.engine.now() - page.started) * 100) / 100;
}

pub fn keep(page: *Page, text: []const u8) Allocator.Error![]const u8 {
    return page.arena.allocator().dupe(u8, text);
}

pub fn childOf(node: *const Node) ?*Page {
    return @ptrCast(@alignCast((node.state orelse return null).frame orelse return null));
}

pub fn readyState(page: *const Page) []const u8 {
    return switch (page.loader.phase) {
        .waiting, .parsing => "loading",
        .deferred, .loading => "interactive",
        .complete => "complete",
    };
}

pub fn ownUrl(page: *const Page) []const u8 {
    if (page.origin_url) |u| return u;
    var p = page;
    while (std.mem.startsWith(u8, p.url, "about:")) p = p.parent orelse break;
    return p.url;
}

pub fn isThirdParty(page: *const Page) Allocator.Error!bool {
    if (page.context) |x| return x.is_third_party;
    if (page.parent == null) return false;
    const a = page.engine.scratch.allocator();
    const own = try url_parser.parse(a, page.ownUrl(), null) orelse return true;
    var it = page.parent;
    while (it) |p| : (it = p.parent) {
        const other = try url_parser.parse(a, p.ownUrl(), null) orelse return true;
        if (!Cookies.isSameSite(&own, &other)) return true;
    }
    return false;
}

pub fn open(page: *Page, to: Engine.Destination) Error!void {
    const url = to.url;
    const clean, _ = net.splitFragment(url);
    if (std.mem.startsWith(u8, clean, "about:")) {
        const html = if (page.parent == null and !std.mem.eql(u8, clean, "about:blank")) home_page else "";
        return page.show(url, html);
    }
    page.url = try page.keep(url);
    page.bypasses_cache = to.cache == .reload;
    page.prefers_cache = to.cache == .force_cache;
    var headers: [1]std.http.Header = undefined;
    var request = to.request(&headers);
    request.is_navigation = true;
    request.destination = .document;
    request.mode = .navigate;
    _ = try page.engine.fetch(request, .{ .page = page, .context = page, .notify = documentLoaded }, false);
}

pub fn show(page: *Page, url: []const u8, html: []const u8) Error!void {
    page.url = try page.keep(url);
    page.base_url = page.url;
    page.images.base_url = page.base_url;
    page.entries.items[page.entry].url = page.url;
    page.document.* = (try dom.Document.create(page.arena.allocator())).*;
    page.document.root.document = page.document;
    page.document.page = page;
    page.document.has_view = true;
    page.document.validity = @import("web/validation.zig").validityOf;
    try workers.located(page);
    try loading.start(page, html);
}

fn documentLoaded(context: *anyopaque, r: *Engine.Resource) Error!void {
    const page: *Page = @ptrCast(@alignCast(context));
    try page.receive(r, page.url);
}

pub fn receive(page: *Page, r: *Engine.Resource, requested: []const u8) Error!void {
    const a = page.arena.allocator();
    const clean, const fragment = net.splitFragment(requested);
    const response = r.response orelse {
        const err = r.failure orelse error.Unexpected;
        const html = try std.fmt.allocPrint(a,
            \\<!doctype html><title>Cannot load page</title><style>body {{ font-family: sans-serif; margin: 3em }}</style>
            \\<h1>Cannot load page</h1><p>{s}<p>{s}<p><small>{s}</small>
        , .{ try escapeHtml(a, clean), explain(err), @errorName(err) });
        return page.show(requested, html);
    };
    r.refs += 1;
    try page.loader.held.append(page.gpa, r);
    if (page.parent == null) page.opener_policy = try tabs.policyOf(response.headers, response.url, a);
    const text = try net.decodeText(a, response.body, response.content_type);
    const url = if (fragment) |f| try std.fmt.allocPrint(a, "{s}#{s}", .{ response.url, f }) else response.url;
    try page.show(url, try asHtml(a, text, response.content_type));
}

fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.TlsInitializationFailed => "A secure connection could not be set up. The site's certificate may be expired or not trusted.",
        error.UnknownHostName, error.NameServerFailure, error.NoAddressReturned => "The site's address could not be found.",
        error.ConnectionRefused => "The server refused the connection.",
        error.NetworkUnreachable, error.NetworkDown, error.HostUnreachable => "The network is unreachable.",
        error.Timeout, error.ConnectionTimedOut => "The server took too long to respond.",
        error.TooManyHttpRedirects => "The site redirects too many times.",
        error.FileNotFound => "There is no such file.",
        error.IsDir => "This is a folder, not a file.",
        error.RefusedByWorker => "The site's service worker gave no usable answer.",
        error.UnsupportedScheme, error.InvalidUrl => "This kind of address is not supported.",
        else => "Something went wrong while loading.",
    };
}

fn asHtml(arena: Allocator, text: []const u8, content_type: []const u8) Allocator.Error![]const u8 {
    const kind = std.mem.trim(u8, content_type[0 .. std.mem.findScalar(u8, content_type, ';') orelse content_type.len], " ");
    if (kind.len == 0 or std.ascii.findIgnoreCase(kind, "html") != null) return text;
    const readable = std.ascii.startsWithIgnoreCase(kind, "text/") or
        std.ascii.findIgnoreCase(kind, "json") != null or std.ascii.findIgnoreCase(kind, "xml") != null or
        std.ascii.findIgnoreCase(kind, "javascript") != null;
    if (!readable) return std.fmt.allocPrint(arena, "<!doctype html><p>Files of type <code>{s}</code> cannot be displayed yet.", .{try escapeHtml(arena, kind)});
    return std.fmt.allocPrint(arena, "<!doctype html><pre style='white-space:pre-wrap'>\n{s}</pre>", .{try escapeHtml(arena, text)});
}

fn escapeHtml(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        else => try out.append(arena, c),
    };
    return out.items;
}

pub fn styleElementChanged(page: *Page, node: *Node) Allocator.Error!void {
    if (sheetFor(node)) |s| s.setText(try loading.styleText(page, node));
    page.sheetsChangedAt(node);
}

fn sheetFor(node: *Node) ?*@import("web/declarations.zig").Sheet {
    return @ptrCast(@alignCast((node.state orelse return null).sheet orelse return null));
}

pub fn sheetsChanged(page: *Page) void {
    page.needs_rules = true;
    page.needs_style = true;
    page.loader.shadow_sheets.clearRetainingCapacity();
}

pub fn sheetsChangedAt(page: *Page, node: *Node) void {
    const top = node.topmost();
    if (!top.isShadowRoot()) return page.sheetsChanged();
    _ = page.loader.shadow_sheets.remove(top);
    const host = top.host.?;
    host.dirty.style = true;
    host.dirty.subtree = true;
    Cascade.markAncestors(host);
    page.needs_style = true;
}

pub fn stateChanged(page: *Page, node: *Node) Error!void {
    if (!node.isConnected() or !node.document.has_view) return;
    try page.cascade.stateChanged(node, null);
    page.needs_style = true;
    page.needs_paint = true;
    page.frame_only = false;
    page.dirty_frame = null;
    switch (node.tag() orelse return) {
        .input, .textarea, .select, .option => {
            Cascade.markLayout(node);
            page.needs_layout = true;
        },
        else => {},
    }
}

pub fn imageOf(page: *Page, node: *const Node) ?*const Image {
    const source = Image.sourceOf(node, page.viewport) orelse return null;
    return page.images.find(page.engine.scratch.allocator(), source) catch null;
}

pub fn setViewport(page: *Page, viewport: css.Viewport) Error!void {
    if (page.viewport.width == viewport.width and page.viewport.height == viewport.height) return;
    page.viewport = viewport;
    _ = page.rules_arena.reset(.retain_capacity);
    page.cascade.forgetRules(page.rules_arena.allocator());
    page.cascade.viewport = viewport;
    page.loader.user_agent_ready = false;
    page.sheetsChanged();
    page.document.root.dirty.subtree = true;
    page.needs_layout = true;
    page.rebuild = true;
    if (page.loader.phase != .waiting) try page.engine.queue(page, fireResize);
}

fn fireResize(page: *Page) Error!void {
    _ = try events.fire(page, .object(page.window.?), "UIEvent", "resize", .{});
}

pub fn ensureStyle(page: *Page) Allocator.Error!void {
    if (!page.needs_style and !page.needs_rules) return;
    if (page.needs_rules) {
        page.needs_rules = false;
        if (!page.loader.user_agent_ready) {
            page.loader.user_agent_ready = true;
            const e = page.engine;
            try page.cascade.setUserAgent(if (page.document.quirks) &e.quirky_user_agent else &e.user_agent, page.viewport);
        }
        page.cascade.document_rules = try page.cascade.compile(try loading.sheetsIn(page, page.document.root));
        try loading.syncFonts(page);
        page.document.root.dirty.subtree = true;
    }
    page.needs_style = false;
    if (page.cascade.computed_count > 60000) {
        page.cascade.forgetStyles();
        _ = page.style_arena.reset(.retain_capacity);
        page.document.root.dirty.subtree = true;
        page.rebuild = true;
        page.needs_layout = true;
    }
    try page.cascade.restyle(page.document.root);
    if (page.cascade.changed) page.needs_layout = true;
    page.needs_paint = true;
    page.frame_only = false;
    page.dirty_frame = null;
}

pub fn ensureLayout(page: *Page) Allocator.Error!void {
    if (page.parent) |p| if (page.frame_element) |n| if (!page.detached) {
        try p.ensureLayout();
        try p.sizeFrame(n, page);
    };
    try page.ensureStyle();
    if (!page.needs_layout) return;
    try page.layOut();
    if (!page.cascade.has_containers) return;
    for (0..3) |_| {
        const root = page.tree.root orelse return;
        if (!updateContainers(root)) return;
        try page.cascade.restyle(page.document.root);
        if (!page.cascade.changed) return;
        try page.layOut();
    }
}

fn updateContainers(box: *layout.Box) bool {
    var changed = false;
    if (box.style.is_container and !box.is_pseudo) if (box.node) |n| {
        const width = box.width - layout.edgesOf(box).horizontal();
        if (n.container_width != width) {
            n.container_width = width;
            n.dirty.subtree = true;
            Cascade.markAncestors(n);
            changed = true;
        }
    };
    for (box.children) |c| changed = updateContainers(c) or changed;
    for (box.fragments) |f| if (f.content == .box) {
        changed = updateContainers(f.content.box) or changed;
    };
    return changed;
}

fn layOut(page: *Page) Allocator.Error!void {
    page.needs_layout = false;
    if (page.engine.full_layout or page.rebuild or page.layout_arena.queryCapacity() > 3 * page.layout_size + (8 << 20)) {
        page.rebuild = false;
        _ = page.layout_arena.reset(.retain_capacity);
        page.generation += 1;
        page.layout_size = 0;
    }
    _ = page.scratch.reset(.{ .retain_with_limit = 4 << 20 });
    page.tree = try layout.layoutDocument(page.document, .{
        .arena = page.layout_arena.allocator(),
        .scratch = page.scratch.allocator(),
        .lib = page.engine.lib,
        .images = &page.images,
        .viewport = page.viewport,
        .generation = page.generation,
    });
    if (page.layout_size == 0) page.layout_size = page.layout_arena.queryCapacity();
    page.needs_paint = true;
    page.frame_only = false;
    page.dirty_frame = null;
    page.clampScroll();
}

pub fn sizeFrame(page: *Page, node: *Node, child: *Page) Allocator.Error!void {
    const box = Builder.boxOf(node, page.generation) orelse return;
    const e = box.borders();
    const width = @max(0, box.width - e[1] - e[3] - box.style.padding[1].resolve(box.width) - box.style.padding[3].resolve(box.width));
    const height = @max(0, box.height - e[0] - e[2] - box.style.padding[0].resolve(box.width) - box.style.padding[2].resolve(box.width));
    child.setViewport(.{ .width = width, .height = height }) catch return error.OutOfMemory;
}

pub fn runFrameCallbacks(page: *Page) Error!void {
    if (page.frame_callbacks.items.len == 0) return;
    const vm = page.engine.vm;
    const at: Value = .number(page.now());
    const list = page.frame_callbacks;
    page.frame_callbacks = .empty;
    const functions = try page.engine.scratch.allocator().alloc(Value, list.items.len);
    for (functions, list.items) |*f, c| f.* = c.callback;
    var kept = list;
    kept.deinit(page.gpa);
    const holder = try vm.newArray(functions);
    const slot = try vm.root(.object(holder));
    defer vm.unroot(slot);
    for (functions) |f| if (f != .undefined) {
        _ = try page.engine.callback(f, .undefined, &.{at});
        if (page.detached) return;
    };
}

pub fn wantsFrame(page: *const Page) bool {
    if (tabs.isHidden(page)) return page.title_changed and page.loader.canRender();
    if (page.frame_callbacks.items.len > 0) return true;
    if (!page.loader.canRender()) return false;
    return page.needs_style or page.needs_layout or page.needs_rules or (page.has_geometry_observers and page.needs_paint);
}

pub fn updateRendering(page: *Page) Error!void {
    if (!page.loader.canRender()) return;
    try page.ensureLayout();
    if (page.has_geometry_observers and page.geometry_observer.isObject()) {
        _ = try page.engine.callback(page.geometry_observer, .undefined, &.{});
        if (page.detached) return;
        try page.ensureLayout();
    }
    try page.updateTitle();
    try page.revealTarget();
    var top = page;
    while (top.parent) |p| top = p;
    if (top != page and page.needs_paint) {
        if (!top.needs_paint and page.parent == top) {
            top.dirty_frame = page;
            top.frame_only = true;
        } else if (top.frame_only and (page.parent != top or top.dirty_frame != page)) {
            top.frame_only = false;
            top.dirty_frame = null;
        }
        top.needs_paint = true;
    }
    if (page.parent != null) page.needs_paint = false;
}

pub fn updateTitle(page: *Page) Error!void {
    if (!page.title_changed or !page.loader.canRender()) return;
    page.title_changed = false;
    const text = try page.document.title(page.engine.scratch.allocator());
    page.title = try page.keep(text orelse page.url);
}

fn revealTarget(page: *Page) Error!void {
    if (!page.loader.reveal) return;
    page.loader.reveal = false;
    _, const fragment = net.splitFragment(page.url);
    const name = fragment orelse return;
    const node = page.document.findFragment(name) orelse return;
    try page.scrollIntoView(node);
}

pub fn computedStyle(page: *Page, node: *Node) Allocator.Error!?css.Computed {
    if (node.data != .element or !node.isConnected() or !node.document.has_view) return null;
    try page.ensureStyle();
    return (try page.cascade.styleOf(node)).*;
}

pub fn svgBounds(page: *Page, node: *Node) Allocator.Error![4]f32 {
    try page.ensureStyle();
    return (try @import("image/svg.zig").bounds(page.engine.lib, node)) orelse .{ 0, 0, 0, 0 };
}

fn limitOf(page: *const Page) [2]f32 {
    return .{ @max(0, @ceil(page.tree.width) - page.viewport.width), @max(0, @ceil(page.tree.height) - page.viewport.height) };
}

fn clampScroll(page: *Page) void {
    const limit = page.limitOf();
    for (&page.scroll, limit) |*v, max| v.* = std.math.clamp(v.*, 0, max);
}

pub fn scrollTo(page: *Page, x: ?f32, y: ?f32) Error!void {
    try page.ensureLayout();
    const before = page.scroll;
    page.scroll = .{ @round(x orelse before[0]), @round(y orelse before[1]) };
    page.clampScroll();
    if (std.meta.eql(before, page.scroll)) return;
    page.needs_paint = true;
    page.frame_only = false;
    page.dirty_frame = null;
    try page.engine.queue(page, fireScroll);
}

fn fireScroll(page: *Page) Error!void {
    _ = try events.fire(page, try b.wrap(page.document.root), "Event", "scroll", .{ .bubbles = true });
}

pub fn scrollElement(page: *Page, node: *Node, x: ?f32, y: ?f32) Error!void {
    if (node.isTag(.html) or (node.isTag(.body) and page.document.quirks)) return page.scrollTo(x, y);
    const box = (try geometry.boxOf(page, node)) orelse return;
    if (!box.clip) return;
    const state = try node.ensureState();
    const before = state.scroll;
    const extent = layout.scrollExtent(box);
    const e = box.borders();
    const limit: [2]f32 = .{ @max(0, extent[0] - (box.width - e[1] - e[3])), @max(0, extent[1] - (box.height - e[0] - e[2])) };
    const wanted: [2]f32 = .{ @round(x orelse before[0]), @round(y orelse before[1]) };
    for (&state.scroll, wanted, limit) |*v, w, max| v.* = std.math.clamp(w, 0, max);
    if (std.meta.eql(before, state.scroll)) return;
    page.needs_paint = true;
    page.frame_only = false;
    page.dirty_frame = null;
    const vm = page.engine.vm;
    const saved = vm.realm;
    vm.realm = page.realm;
    defer vm.realm = saved;
    try page.engine.queueCallback(page, .object(try vm.newNative(vm.name(.empty), scrollEvent, .{ .captures = .{ try b.wrap(node), .undefined, .undefined } })), .empty);
}

fn scrollEvent(vm: *js.Vm, c: *const js.Vm.Call) Error!Value {
    _ = try events.fire(b.pageOf(vm), c.native().captures[0], "Event", "scroll", .{});
    return .undefined;
}

pub fn scrollIntoView(page: *Page, node: *Node) Error!void {
    const r = (try geometry.rectOf(page, node)) orelse return;
    var it = node.parent;
    while (it) |n| : (it = n.parent) {
        const box = (try geometry.boxOf(page, n)) orelse continue;
        if (!box.clip or n.isTag(.html) or n.isTag(.body)) continue;
        const outer = (try geometry.rectOf(page, n)).?;
        const inner = (try geometry.rectOf(page, node)).?;
        const state = try n.ensureState();
        if (inner.y < outer.y or inner.y + inner.height > outer.y + outer.height) try page.scrollElement(n, null, state.scroll[1] + inner.y - outer.y);
    }
    try page.scrollTo(null, page.scroll[1] + r.y);
}

pub fn isFocusable(node: *const Node) bool {
    const e = node.element() orelse return false;
    if (forms.isDisabled(node)) return false;
    if (node.attr("tabindex") != null) return true;
    if (node.attr("contenteditable")) |v| if (!std.ascii.eqlIgnoreCase(v, "false")) return true;
    return switch (e.tag) {
        .input => forms.inputType(node) != .hidden,
        .select, .textarea, .button, .iframe, .summary => true,
        .a, .area => node.attr("href") != null,
        .video => node.attr("controls") != null,
        else => false,
    };
}

pub fn focusTarget(node: *Node) ?*Node {
    if (isFocusable(node)) return node;
    const root = node.shadow orelse return null;
    if (root.state == null or !root.state.?.delegates_focus) return null;
    var it: ?*Node = root;
    while (it) |n| : (it = n.following(root)) if (focusTarget(n)) |t| return t;
    return null;
}

pub fn editingHost(node: *Node) ?*Node {
    var host: ?*Node = null;
    var it: ?*Node = node;
    while (it) |n| : (it = n.parent) {
        const v = n.attr("contenteditable") orelse continue;
        if (std.ascii.eqlIgnoreCase(v, "false")) break;
        host = n;
    }
    return host;
}

pub fn setFocus(page: *Page, node: ?*Node) Error!void {
    const doc = page.document;
    const old = doc.focused;
    if (old == node) return;
    doc.focused = null;
    if (old) |n| {
        try page.stateChanged(n);
        const target = try b.wrap(n);
        if (forms.isTextField(n)) if (page.focus_value) |before| {
            page.focus_value = null;
            if (!std.mem.eql(u8, before, try forms.valueOf(page.engine.scratch.allocator(), n))) _ = try events.fire(page, target, "Event", "change", .{ .bubbles = true });
        };
        const related: Value = if (node) |x| try b.wrap(x) else .null;
        _ = try events.fire(page, target, "FocusEvent", "blur", .{ .composed = true, .related = related });
        _ = try events.fire(page, target, "FocusEvent", "focusout", .{ .bubbles = true, .composed = true, .related = related });
        if (doc.focused != null) return;
    }
    const n = node orelse return;
    if (!n.isConnected()) return;
    doc.focused = n;
    page.focus_value = if (forms.isTextField(n)) try page.keep(try forms.valueOf(page.engine.scratch.allocator(), n)) else null;
    try page.stateChanged(n);
    if (editingHost(n)) |host| if (host == n) {
        const inside = if (page.selection) |r| n.contains(r.start.node) else false;
        if (!inside) try range.select(page, .{ .node = n, .offset = 0 }, .{ .node = n, .offset = 0 });
    };
    const target = try b.wrap(n);
    const related: Value = if (old) |x| try b.wrap(x) else .null;
    _ = try events.fire(page, target, "FocusEvent", "focus", .{ .composed = true, .related = related });
    _ = try events.fire(page, target, "FocusEvent", "focusin", .{ .bubbles = true, .composed = true, .related = related });
}

pub fn selectionMoved(page: *Page, r: *range.Range) void {
    if (page.selection != r) return;
    page.needs_paint = true;
    page.frame_only = false;
    page.dirty_frame = null;
    if (page.loader.selection_queued) return;
    page.engine.queue(page, fireSelectionChange) catch return;
    page.loader.selection_queued = true;
}

fn fireSelectionChange(page: *Page) Error!void {
    page.loader.selection_queued = false;
    _ = try events.fire(page, try b.wrap(page.document.root), "Event", "selectionchange", .{});
}

pub fn followLink(page: *Page, node: *Node) Error!void {
    const href = node.attr("href") orelse return;
    const url = (try url_parser.parse(page.engine.scratch.allocator(), href, page.base_url)) orelse return;
    try tabs.follow(page, node, node.attr("target"), try url.format(page.engine.scratch.allocator()), null);
}

pub fn navigate(page: *Page, reference: []const u8, replace: bool) Error!void {
    try page.navigateFrom(page, reference, null, replace);
}

pub fn navigateFrom(page: *Page, from: *const Page, reference: []const u8, post: ?net.Post, replace: bool) Error!void {
    if (page.is_worker) return;
    const a = page.engine.scratch.allocator();
    const parsed = (try url_parser.parse(a, reference, page.base_url)) orelse return;
    if (std.mem.eql(u8, parsed.scheme, "javascript:")) {
        const code = parsed.path;
        const vm = page.engine.vm;
        if (!try links.mayTouch(from, page)) return;
        const saved = vm.realm;
        vm.realm = page.realm;
        defer vm.realm = saved;
        _ = vm.evaluate(try unescape(a, code), page.url) catch |err| switch (err) {
            error.JsException => try page.engine.report(vm.exception),
            else => return err,
        };
        return;
    }
    const url = try parsed.format(a);
    const clean, const fragment = net.splitFragment(url);
    const current, _ = net.splitFragment(page.url);
    if (post == null and fragment != null and std.mem.eql(u8, clean, current)) {
        if (!std.mem.eql(u8, url, page.url)) {
            const old = page.url;
            try page.pushEntry(try page.keep(url), .null, replace);
            try page.hashChanged(old);
        }
        page.loader.reveal = true;
        page.needs_style = true;
        return;
    }
    if (!net.mayAccess(from.ownUrl(), url)) return;
    if (page.frame_element) |n| return loading.navigateFrame(page.parent.?, n, .{ .url = url, .post = post, .initiator = from.ownUrl(), .by_user = page.engine.isActivated() });
    const kept = tabs.navigationArena(page);
    const to: Engine.Destination = .{
        .url = try kept.dupe(u8, url),
        .post = if (post) |p| .{ .body = try kept.dupe(u8, p.body), .content_type = try kept.dupe(u8, p.content_type) } else null,
        .initiator = try kept.dupe(u8, from.ownUrl()),
        .by_user = page.engine.isActivated(),
    };
    tabs.request(page, if (replace) .{ .replace = to } else .{ .push = to });
}

fn unescape(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return std.Uri.percentDecodeInPlace(try a.dupe(u8, text));
}

fn hashChanged(page: *Page, old: []const u8) Error!void {
    const vm = page.engine.vm;
    const saved = vm.realm;
    vm.realm = page.realm;
    defer vm.realm = saved;
    page.document.target = if (net.splitFragment(page.url)[1]) |name| page.document.findFragment(name) else null;
    page.document.root.dirty.subtree = true;
    page.needs_style = true;
    const f = try vm.newNative(vm.name(.empty), hashEvent, .{ .captures = .{ try b.text(vm, old), try b.text(vm, page.url), .undefined } });
    try page.engine.queueCallback(page, .object(f), .empty);
}

fn hashEvent(vm: *js.Vm, c: *const js.Vm.Call) Error!Value {
    const page = b.pageOf(vm);
    const w: Value = .object(page.window.?);
    _ = try events.fire(page, w, "PopStateEvent", "popstate", .{ .fields = &.{.{ "state", page.entries.items[page.entry].state }} });
    _ = try events.fire(page, w, "HashChangeEvent", "hashchange", .{ .fields = &.{ .{ "oldURL", c.native().captures[0] }, .{ "newURL", c.native().captures[1] } } });
    return .undefined;
}

pub fn reload(page: *Page) Error!void {
    if (page.is_worker) return;
    if (page.frame_element) |n| return loading.navigateFrame(page.parent.?, n, .{ .url = page.url, .cache = .no_cache });
    tabs.request(page, .reload);
}

pub fn pushEntry(page: *Page, url: []const u8, state: Value, replace: bool) Error!void {
    page.entries.items[page.entry].scroll = page.scroll;
    if (replace) {
        page.entries.items[page.entry] = .{ .url = url, .state = state };
    } else {
        page.entries.shrinkRetainingCapacity(page.entry + 1);
        try page.entries.append(page.gpa, .{ .url = url, .state = state });
        page.entry += 1;
    }
    page.setUrl(url);
}

fn setUrl(page: *Page, url: []const u8) void {
    if (page.base_url.ptr == page.url.ptr) {
        page.base_url = url;
        page.images.base_url = url;
    }
    page.url = url;
    page.engine.address_changed = true;
}

pub fn traverse(page: *Page, delta: i32) Error!void {
    if (delta == 0) return page.reload();
    const target = @as(i64, @intCast(page.entry)) + delta;
    if (target < 0 or target >= page.entries.items.len) {
        return tabs.request(page, .{ .traverse = delta });
    }
    page.entries.items[page.entry].scroll = page.scroll;
    page.entry = @intCast(target);
    const old = page.url;
    const entry = page.entries.items[page.entry];
    page.setUrl(entry.url);
    if (!std.mem.eql(u8, net.splitFragment(old)[1] orelse "", net.splitFragment(page.url)[1] orelse "")) return page.hashChanged(old);
    const vm = page.engine.vm;
    const saved = vm.realm;
    vm.realm = page.realm;
    defer vm.realm = saved;
    try page.engine.queueCallback(page, .object(try vm.newNative(vm.name(.empty), popEvent, .{})), .empty);
}

fn popEvent(vm: *js.Vm, _: *const js.Vm.Call) Error!Value {
    const page = b.pageOf(vm);
    _ = try events.fire(page, .object(page.window.?), "PopStateEvent", "popstate", .{ .fields = &.{.{ "state", page.entries.items[page.entry].state }} });
    return .undefined;
}
