const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const net = @import("../net.zig");
const Tokenizer = @import("../html/Tokenizer.zig");
const css_parser = @import("../css/parser.zig");
const Cascade = @import("../css/cascade.zig");
const Image = @import("../Image.zig");
const Animation = @import("../image/Animation.zig");
const TreeBuilder = @import("../html/TreeBuilder.zig");
const Page = @import("../Page.zig");
const js = @import("../js/js.zig");
const Value = js.Value;
const Object = js.Object;
const Vm = js.Vm;
const Error = Vm.Error;
const b = @import("bind.zig");
const canvas = @import("canvas.zig");
const Sheet = @import("declarations.zig").Sheet;
const Engine = @import("Engine.zig");
const Resource = Engine.Resource;
const events = @import("events.zig");
const media = @import("media.zig");

pub const Loader = struct {
    phase: enum { waiting, parsing, deferred, loading, complete } = .waiting,
    builder: ?TreeBuilder = null,
    pumping: bool = false,
    flushing_ordered: bool = false,
    queued: bool = false,
    parser_script: ?*Script = null,
    deferred: std.ArrayList(*Script) = .empty,
    ordered: std.ArrayList(*Script) = .empty,
    scripts: std.ArrayList(*Script) = .empty,
    pending_sheets: u32 = 0,
    blockers: u32 = 0,
    modules: std.StringHashMapUnmanaged(*Entry) = .empty,
    import_map: @import("ImportMap.zig") = .{},
    inline_modules: std.ArrayList(*Entry) = .empty,
    imports: std.ArrayList(*Import) = .empty,
    held: std.ArrayList(*Resource) = .empty,
    images: std.StringHashMapUnmanaged(*Picture) = .empty,
    shadow_sheets: std.AutoHashMapUnmanaged(*Node, []const *const css_parser.Stylesheet) = .empty,
    user_agent_ready: bool = false,
    selection_queued: bool = false,
    reveal: bool = false,
    fonts_checked: bool = false,

    pub fn deinit(l: *Loader, page: *Page) void {
        const gpa = page.gpa;
        for (l.held.items) |r| r.release();
        l.held.deinit(gpa);
    }

    pub fn trace(l: *Loader, h: *js.Heap) void {
        var modules = l.modules.valueIterator();
        while (modules.next()) |m| m.*.trace(h);
        for (l.inline_modules.items) |m| m.trace(h);
        for (l.imports.items) |i| h.markCell(i.promise);
    }

    pub fn canRender(l: *const Loader) bool {
        return switch (l.phase) {
            .waiting => false,
            .parsing => l.pending_sheets == 0,
            else => l.pending_sheets == 0,
        };
    }
};

const Script = struct {
    page: *Page,
    node: *Node,
    is_module: bool,
    is_external: bool,
    is_async: bool = false,
    is_ordered: bool = false,
    text: []const u8 = "",
    url: []const u8,
    state: enum { loading, ready, failed } = .loading,
    resource: ?*Resource = null,
    entry: ?*Entry = null,
    done: bool = false,
    blocks_load: bool = false,
};

const Entry = struct {
    page: *Page,
    url: []const u8,
    state: enum { loading, ready, failed } = .loading,
    module: ?*js.Module = null,
    failure: Value = .undefined,
    dependencies: []*Entry = &.{},
    linked: bool = false,
    seen: u32 = 0,

    fn trace(e: *Entry, h: *js.Heap) void {
        h.markOptional(e.module);
        h.mark(e.failure);
    }
};

const Import = struct { entry: *Entry, promise: *Object };

const Picture = struct { page: *Page, url: []const u8, done: bool = false, ok: bool = false, nodes: std.ArrayList(*Node) = .empty, blocks_load: bool };

const SheetLoad = struct { page: *Page, node: ?*Node, sheet: *Sheet, blocks: bool };

const FrameLoad = struct { page: *Page, node: *Node, url: []const u8, blocks_load: bool };

pub fn hold(page: *Page, r: *Resource) Allocator.Error!void {
    r.refs += 1;
    try page.loader.held.append(page.gpa, r);
}

fn queuePump(page: *Page) Allocator.Error!void {
    if (page.loader.queued) return;
    page.loader.queued = true;
    try page.engine.queue(page, resumeLoading);
}

fn resumeLoading(page: *Page) Error!void {
    page.loader.queued = false;
    try pump(page);
}

pub fn unblock(page: *Page) Error!void {
    page.loader.blockers -= 1;
    try queuePump(page);
}

pub fn start(page: *Page, html: []const u8) Error!void {
    const l = &page.loader;
    l.builder = .init(page.document, html);
    l.builder.?.inserted = .{ .context = page, .call = inserted };
    l.phase = .parsing;
    l.reveal = net.splitFragment(page.url)[1] != null;
    page.needs_rules = true;
    page.needs_style = true;
    page.needs_layout = true;
    page.rebuild = true;
    page.title_changed = true;
    page.document.version +%= 1;
    if (std.ascii.startsWithIgnoreCase(page.url, "http")) try preload(page, html);
    try pump(page);
}

fn preload(page: *Page, html: []const u8) Error!void {
    var arena: std.heap.ArenaAllocator = .init(page.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tokenizer: Tokenizer = .{ .arena = a, .input = html };
    var base = page.base_url;
    while (true) {
        const token = try tokenizer.next();
        if (token == .eof) return;
        if (token != .start_tag) continue;
        const t = token.start_tag;
        const is_script = std.mem.eql(u8, t.name, "script");
        for ([_][]const u8{ "script", "style", "textarea", "title", "template" }) |name| if (std.mem.eql(u8, t.name, name)) {
            if (!std.mem.eql(u8, name, "template")) tokenizer.raw = .{ .end_tag = name, .decode = false };
        };
        const reference = attributeOf(t, if (is_script) "src" else "href") orelse continue;
        if (std.mem.eql(u8, t.name, "base")) {
            base = net.resolve(a, page.url, reference) catch base;
            continue;
        }
        if (is_script) {
            const kind = std.mem.trim(u8, attributeOf(t, "type") orelse "", " ");
            const runs = kind.len == 0 or std.ascii.eqlIgnoreCase(kind, "module") or std.mem.find(u8, kind, "javascript") != null;
            if (!runs or attributeOf(t, "nomodule") != null) continue;
        } else if (std.mem.eql(u8, t.name, "link")) {
            const rel = attributeOf(t, "rel") orelse continue;
            if (!std.ascii.eqlIgnoreCase(rel, "stylesheet") and !std.ascii.eqlIgnoreCase(rel, "modulepreload")) continue;
            if (attributeOf(t, "disabled") != null) continue;
        } else continue;
        const url = net.resolve(a, base, std.mem.trim(u8, reference, " \t\r\n")) catch continue;
        if (!std.ascii.startsWithIgnoreCase(url, "http") or !net.mayAccess(page.ownUrl(), url)) continue;
        const is_module = std.ascii.eqlIgnoreCase(attributeOf(t, if (is_script) "type" else "rel") orelse "", if (is_script) "module" else "modulepreload");
        _ = try page.engine.fetch(.{
            .url = url,
            .destination = if (is_script or is_module) .script else .style,
            .mode = if (is_module or attributeOf(t, "crossorigin") != null) .cors else .no_cors,
        }, .{ .page = page, .context = page, .notify = ignoreLoad }, true);
    }
}

fn attributeOf(t: Tokenizer.Token.StartTag, name: []const u8) ?[]const u8 {
    for (t.attributes.items) |x| if (std.mem.eql(u8, x.name, name)) return x.value;
    return null;
}

fn modeOf(node: *const Node) net.Mode {
    return if (node.attr("crossorigin") != null) .cors else .no_cors;
}

fn ignoreLoad(_: *anyopaque, _: *Resource) Error!void {}

fn inserted(context: *anyopaque, node: *Node) Allocator.Error!void {
    const page: *Page = @ptrCast(@alignCast(context));
    const parent = node.parent orelse return;
    page.needs_style = true;
    page.needs_layout = true;
    page.document.version +%= 1;
    node.dirty.style = true;
    node.dirty.subtree = true;
    try page.cascade.childrenChanged(parent);
    Cascade.markLayout(parent);
    if (node.data != .element) {
        if (parent.isTag(.title)) page.title_changed = true;
        return;
    }
    const e = node.element().?;
    switch (e.tag) {
        .base => if (node.attr("href")) |href| if (page.base_url.ptr == page.url.ptr) {
            page.base_url = net.resolve(page.arena.allocator(), page.url, href) catch page.url;
            page.images.base_url = page.base_url;
        },
        .link, .iframe, .img, .video, .audio, .source => elementConnected(page, node, true) catch return error.OutOfMemory,
        .style => page.sheetsChanged(),
        else => if (std.mem.findScalar(u8, e.name, '-') != null and page.definitions.contains(e.name)) {
            try page.engine.reactions.append(page.engine.gpa, .{ .node = node, .kind = .upgrade });
        },
    }
    for (e.attributes.items) |a| if (a.name.len > 2 and a.name[0] == 'o' and a.name[1] == 'n') {
        events.attributeHandler(page.engine.vm, node, a.name, a.value) catch return error.OutOfMemory;
    };
}

pub fn write(page: *Page, text: []const u8) Error!void {
    const l = &page.loader;
    if (l.builder) |*x| return x.insertAhead(text);
}

fn pump(page: *Page) Error!void {
    const l = &page.loader;
    if (l.pumping or page.detached) return;
    l.pumping = true;
    defer l.pumping = false;
    const started = page.engine.now();
    while (true) switch (l.phase) {
        .waiting, .complete => return,
        .parsing => {
            if (l.parser_script) |s| {
                if (s.state == .loading or l.pending_sheets > 0) return;
                l.parser_script = null;
                try execute(s);
                if (page.detached) return;
                continue;
            }
            page.parsing = true;
            const step = try l.builder.?.step();
            page.parsing = false;
            if (page.engine.reactions.items.len > 0) try @import("tree.zig").flush(page);
            switch (step) {
                .more => if (page.engine.now() - started > 12) return queuePump(page),
                .script => |n| try prepareScript(page, n, true),
                .end => {
                    l.builder = null;
                    l.phase = .deferred;
                    page.document.version +%= 1;
                    _ = try events.fire(page, try b.wrap(page.document.root), "Event", "readystatechange", .{});
                },
            }
        },
        .deferred => {
            if (l.deferred.items.len > 0) {
                const s = l.deferred.items[0];
                if (s.state == .loading or l.pending_sheets > 0) return;
                _ = l.deferred.orderedRemove(0);
                try execute(s);
                if (page.detached) return;
                continue;
            }
            l.phase = .loading;
            _ = try events.fire(page, try b.wrap(page.document.root), "Event", "DOMContentLoaded", .{ .bubbles = true });
            if (page.detached) return;
        },
        .loading => {
            if (l.blockers > 0 or l.pending_sheets > 0) return;
            if (!l.fonts_checked) {
                l.fonts_checked = true;
                try page.ensureStyle();
                if (page.fonts.entries.items.len > 0) {
                    try page.ensureLayout();
                    try @import("fonts.zig").startWanted(page);
                    if (page.detached or l.blockers > 0) return;
                }
            }
            l.phase = .complete;
            _ = try events.fire(page, try b.wrap(page.document.root), "Event", "readystatechange", .{});
            _ = try events.fire(page, .object(page.window.?), "Event", "load", .{});
            _ = try events.fire(page, .object(page.window.?), "PageTransitionEvent", "pageshow", .{});
            if (page.detached) return;
            const parent = page.parent orelse return;
            const node = page.frame_element orelse return;
            if (node.state) |s| if (s.load) |x| {
                const load: *FrameLoad = @ptrCast(@alignCast(x));
                s.load = null;
                if (load.blocks_load) try unblock(parent);
                try fireAt(parent, node, "load");
            };
            return;
        },
    };
}

fn fireAt(page: *Page, node: *Node, name: []const u8) Error!void {
    if (page.detached) return;
    _ = try events.fire(page, try b.wrap(node), "Event", name, .{});
}

const script_types = [_][]const u8{ "", "text/javascript", "application/javascript", "application/x-javascript", "text/ecmascript", "application/ecmascript", "text/jscript" };

fn prepareScript(page: *Page, node: *Node, from_parser: bool) Error!void {
    const state = try node.ensureState();
    if (state.script_done or node.element().?.namespace == .svg) return;
    if (!node.isConnected() or !node.document.has_view) return;
    const kind = std.mem.trim(u8, node.attr("type") orelse "", " \t\r\n");
    const is_module = std.ascii.eqlIgnoreCase(kind, "module");
    if (std.ascii.eqlIgnoreCase(kind, "importmap")) {
        const a = page.arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        try node.appendTextContent(a, &text);
        state.script_done = true;
        if (!try page.loader.import_map.add(a, text.items, page.base_url)) page.engine.print("error", "Failed to parse import map");
        return;
    }
    if (!is_module) for (script_types) |t| {
        if (std.ascii.eqlIgnoreCase(kind, t)) break;
    } else return;
    const source = node.attr("src");
    const a = page.arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    if (source == null) {
        try node.appendTextContent(a, &text);
        if (text.items.len == 0) return;
    }
    state.script_done = true;
    if (!is_module and node.attr("nomodule") != null) return;

    const l = &page.loader;
    const s = try a.create(Script);
    s.* = .{ .page = page, .node = node, .is_module = is_module, .is_external = source != null, .url = page.base_url, .text = text.items };
    try l.scripts.append(a, s);
    s.is_async = node.attr("async") != null or (!from_parser and !state.indeterminate);
    const ordered_dynamic = !from_parser and !s.is_async and source != null and !is_module;
    s.is_ordered = ordered_dynamic;
    if (ordered_dynamic) try l.ordered.append(a, s);
    const defers = from_parser and !s.is_async and (is_module or (source != null and node.attr("defer") != null));
    if (source) |reference| {
        const url = net.resolve(a, page.base_url, std.mem.trim(u8, reference, " \t\r\n")) catch "";
        if (url.len == 0 or !net.mayAccess(page.ownUrl(), url)) {
            s.state = .failed;
            s.url = reference;
        } else {
            s.url = url;
            if (is_module) s.entry = try moduleEntry(page, url) else {
                s.resource = try page.engine.fetch(.{ .url = url, .destination = .script, .mode = modeOf(s.node) }, .{ .page = page, .context = s, .notify = scriptLoaded }, true);
                try hold(page, s.resource.?);
            }
        }
    } else if (is_module) {
        const entry = try a.create(Entry);
        entry.* = .{ .page = page, .url = page.base_url };
        try l.inline_modules.append(a, entry);
        s.entry = entry;
        try parseModule(entry, .{ .text = s.text }, page.base_url);
    } else {
        s.state = .ready;
    }
    if (s.is_module and s.state == .loading) try checkScript(s);
    if (defers) return l.deferred.append(a, s);
    if (from_parser and !s.is_async) {
        l.parser_script = s;
        return;
    }
    if (ordered_dynamic) {
        if (!s.done and l.phase != .complete) {
            s.blocks_load = true;
            l.blockers += 1;
        }
        return flushOrdered(page);
    }
    if (s.state != .loading and !s.is_module) return execute(s);
    if (l.phase != .complete) {
        s.blocks_load = true;
        l.blockers += 1;
    }
    if (s.state != .loading) try executeAsync(s);
}

fn flushOrdered(page: *Page) Error!void {
    const l = &page.loader;
    if (l.flushing_ordered) return;
    l.flushing_ordered = true;
    defer l.flushing_ordered = false;
    while (l.ordered.items.len > 0 and l.ordered.items[0].state != .loading) {
        const s = l.ordered.orderedRemove(0);
        try executeAsync(s);
        if (page.detached) return;
    }
}

fn scriptLoaded(context: *anyopaque, r: *Resource) Error!void {
    const s: *Script = @ptrCast(@alignCast(context));
    s.state = if (r.ok()) .ready else .failed;
    if (s.is_ordered) return flushOrdered(s.page);
    if (s.is_async) return executeAsync(s);
    try pump(s.page);
}

fn executeAsync(s: *Script) Error!void {
    if (s.done) return;
    try execute(s);
    if (s.blocks_load and !s.page.detached) try unblock(s.page);
}

fn execute(s: *Script) Error!void {
    if (s.done) return;
    s.done = true;
    const page = s.page;
    const vm = page.engine.vm;
    const saved = vm.realm;
    vm.realm = page.realm;
    defer vm.realm = saved;
    if (s.state == .failed) {
        if (!s.is_module or s.entry == null or s.entry.?.failure == .undefined) {
            page.engine.print("error", try std.fmt.allocPrint(page.engine.scratch.allocator(), "Cannot load script {s}", .{s.url}));
        } else try page.engine.report(s.entry.?.failure);
        return fireAt(page, s.node, "error");
    }
    const outer = page.current_script;
    page.current_script = if (s.is_module) null else s.node;
    if (s.is_module) try evaluateModule(s.entry.?) else try runClassic(s);
    page.current_script = outer;
    try page.engine.checkpoint();
    if (s.is_external) try fireAt(page, s.node, "load");
}

fn runClassic(s: *Script) Error!void {
    const page = s.page;
    const vm = page.engine.vm;
    const code = blk: {
        if (s.resource) |r| if (r.code) |code| break :blk code;
        const text = if (s.resource) |r| try net.decodeText(page.engine.scratch.allocator(), r.body(), "text/javascript; charset=utf-8") else s.text;
        const code = vm.compileScript(text, .{ .url = s.url }) catch |err| {
            if (err != error.JsException) return err;
            return page.engine.report(vm.exception);
        };
        if (s.resource) |r| r.code = code;
        break :blk code;
    };
    _ = vm.runCode(code, page.realm.this) catch |err| {
        if (err != error.JsException) return err;
        try page.engine.report(vm.exception);
    };
}

fn moduleEntry(page: *Page, url: []const u8) Error!*Entry {
    const l = &page.loader;
    const a = page.arena.allocator();
    if (l.modules.get(url)) |e| return e;
    const e = try a.create(Entry);
    e.* = .{ .page = page, .url = try a.dupe(u8, url) };
    try l.modules.put(a, e.url, e);
    const r = try page.engine.fetch(.{ .url = url, .destination = .script, .mode = .cors }, .{ .page = page, .context = e, .notify = moduleLoaded }, true);
    try hold(page, r);
    return e;
}

fn moduleLoaded(context: *anyopaque, r: *Resource) Error!void {
    const e: *Entry = @ptrCast(@alignCast(context));
    const page = e.page;
    const vm = page.engine.vm;
    if (!r.ok()) {
        e.state = .failed;
        e.failure = .object(try vm.newError(.type_error, try std.fmt.allocPrint(page.engine.scratch.allocator(), "Failed to fetch dynamically imported module: {s}", .{e.url})));
    } else {
        if (r.module) |compiled| {
            try parseModule(e, .{ .compiled = compiled }, r.url());
        } else {
            var text = r.body();
            if (std.mem.endsWith(u8, net.splitFragment(e.url)[0], ".json")) text = try std.fmt.allocPrint(page.engine.scratch.allocator(), "export default {s};", .{text});
            try parseModule(e, .{ .text = text }, r.url());
            if (e.module) |m| r.module = m.compiled;
        }
    }
    try checkGraphs(page);
}

fn parseModule(e: *Entry, from: union(enum) { text: []const u8, compiled: *js.Module.Compiled }, url: []const u8) Error!void {
    const page = e.page;
    const vm = page.engine.vm;
    const a = page.arena.allocator();
    const saved = vm.realm;
    vm.realm = page.realm;
    defer vm.realm = saved;
    const compiled = switch (from) {
        .compiled => |c| c,
        .text => |text| js.Module.compile(vm, text, url) catch |err| {
            if (err != error.JsException) return err;
            e.state = .failed;
            e.failure = vm.exception;
            return;
        },
    };
    const m = try js.Module.create(vm, compiled);
    e.module = m;
    m.host = e;
    e.dependencies = try a.alloc(*Entry, m.requests.len);
    for (m.requests, 0..) |specifier, i| {
        const target = try page.loader.import_map.resolve(a, url, specifier) orelse {
            e.dependencies = &.{};
            e.state = .failed;
            e.failure = .object(try vm.newError(.type_error, try std.fmt.allocPrint(page.engine.scratch.allocator(), "Failed to resolve module specifier \"{s}\"", .{specifier})));
            return;
        };
        e.dependencies[i] = try moduleEntry(page, target);
    }
    e.state = .ready;
}

fn graphState(page: *Page, e: *Entry, mark: u32) union(enum) { loading, ready, failed: *Entry } {
    if (e.seen == mark or e.linked) return .ready;
    e.seen = mark;
    switch (e.state) {
        .loading => return .loading,
        .failed => return .{ .failed = e },
        .ready => {},
    }
    var waiting = false;
    for (e.dependencies) |d| switch (graphState(page, d, mark)) {
        .loading => waiting = true,
        .failed => |f| return .{ .failed = f },
        .ready => {},
    };
    return if (waiting) .loading else .ready;
}

fn checkGraph(page: *Page, e: *Entry) @TypeOf(graphState(page, e, 0)) {
    page.engine.graph_mark += 1;
    return graphState(page, e, page.engine.graph_mark);
}

fn checkScript(s: *Script) Error!void {
    switch (checkGraph(s.page, s.entry.?)) {
        .loading => {},
        .ready => s.state = .ready,
        .failed => |f| {
            s.state = .failed;
            s.entry.?.failure = f.failure;
        },
    }
}

fn checkGraphs(page: *Page) Error!void {
    var i: usize = 0;
    while (i < page.loader.scripts.items.len) : (i += 1) {
        const s = page.loader.scripts.items[i];
        if (!s.is_module or s.done or s.state != .loading) continue;
        try checkScript(s);
        if (s.state != .loading and s.is_async) try executeAsync(s);
        if (page.detached) return;
    }
    i = 0;
    while (i < page.loader.imports.items.len) {
        const x = page.loader.imports.items[i];
        const state = checkGraph(page, x.entry);
        if (state == .loading) {
            i += 1;
            continue;
        }
        _ = page.loader.imports.orderedRemove(i);
        try finishImport(page, x, if (state == .failed) state.failed.failure else null);
        if (page.detached) return;
        i = 0;
    }
    try pump(page);
}

fn connectModules(e: *Entry) void {
    if (e.linked) return;
    e.linked = true;
    const m = e.module.?;
    for (m.dependencies, e.dependencies) |*to, d| {
        connectModules(d);
        to.* = d.module.?;
    }
}

fn evaluateModule(e: *Entry) Error!void {
    const page = e.page;
    const vm = page.engine.vm;
    connectModules(e);
    e.module.?.link(vm) catch |err| {
        if (err != error.JsException) return err;
        return page.engine.report(vm.exception);
    };
    _ = e.module.?.evaluate(vm) catch |err| {
        if (err != error.JsException) return err;
        return page.engine.report(vm.exception);
    };
}

pub fn importModule(page: *Page, base: []const u8, specifier: []const u8) Error!Value {
    const vm = page.engine.vm;
    const a = page.arena.allocator();
    const p = try js.promise.new(vm);
    const url = try page.loader.import_map.resolve(a, base, specifier) orelse {
        try js.promise.reject(vm, p, .object(try vm.newError(.type_error, try std.fmt.allocPrint(page.engine.scratch.allocator(), "Failed to resolve module specifier '{s}'", .{specifier}))));
        return .object(p);
    };
    const x = try a.create(Import);
    x.* = .{ .entry = undefined, .promise = p };
    x.entry = try moduleEntry(page, url);
    try page.loader.imports.append(a, x);
    if (checkGraph(page, x.entry) != .loading) try page.engine.queue(page, checkGraphs);
    return .object(p);
}

fn finishImport(page: *Page, x: *Import, failure: ?Value) Error!void {
    const vm = page.engine.vm;
    const saved = vm.realm;
    vm.realm = page.realm;
    defer vm.realm = saved;
    if (failure) |v| {
        try js.promise.reject(vm, x.promise, v);
        return page.engine.checkpoint();
    }
    runImport(vm, x) catch |err| {
        if (err != error.JsException) return err;
        try js.promise.reject(vm, x.promise, vm.exception);
    };
    try page.engine.checkpoint();
}

fn runImport(vm: *Vm, x: *Import) Error!void {
    connectModules(x.entry);
    const m = x.entry.module.?;
    try m.link(vm);
    const done = try m.evaluate(vm);
    const captures: [3]Value = .{ .object(x.promise), .object(try m.getNamespace(vm)), .undefined };
    const settle = try vm.newNative(vm.name(.empty), settleImport, .{ .length = 1, .captures = captures });
    const fail = try vm.newNative(vm.name(.empty), settleImport, .{ .length = 1, .captures = captures, .magic = 1 });
    _ = try js.promise.then(vm, done, .object(settle), .object(fail), .{ .promise = .undefined });
}

fn settleImport(vm: *Vm, c: *const Vm.Call) Error!Value {
    const n = c.native();
    const p = n.captures[0].asObject();
    if (n.magic == 0) try js.promise.resolve(vm, p, n.captures[1]) else try js.promise.reject(vm, p, c.arg(0));
    return .undefined;
}

pub fn styleText(page: *Page, node: *Node) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try node.appendTextContent(page.arena.allocator(), &text);
    return text.items;
}

fn isStylesheetLink(node: *const Node) bool {
    var is_sheet = false;
    var words = std.mem.tokenizeAny(u8, node.attr("rel") orelse return false, " \t\r\n");
    while (words.next()) |w| {
        if (std.ascii.eqlIgnoreCase(w, "stylesheet")) is_sheet = true;
        if (std.ascii.eqlIgnoreCase(w, "alternate")) return false;
    }
    return is_sheet;
}

fn newSheet(page: *Page, owner: ?*Node) Allocator.Error!*Sheet {
    const s = try page.arena.allocator().create(Sheet);
    s.* = .{ .page = page, .owner = owner };
    return s;
}

pub fn sheetOf(page: *Page, node: *Node) Allocator.Error!?*Sheet {
    if (node.state) |s| if (s.sheet) |x| return @ptrCast(@alignCast(x));
    if (!node.isTag(.style)) return null;
    const s = try newSheet(page, node);
    s.media = node.attr("media") orelse "";
    s.setText(try styleText(page, node));
    (try node.ensureState()).sheet = s;
    return s;
}

fn startSheet(page: *Page, node: *Node, from_parser: bool) Error!void {
    if (!isStylesheetLink(node)) return;
    const a = page.arena.allocator();
    const state = try node.ensureState();
    state.sheet = null;
    const url = net.resolve(a, page.base_url, node.attr("href") orelse return) catch return;
    if (!net.mayAccess(page.ownUrl(), url)) return;
    const sheet = try newSheet(page, node);
    sheet.media = try page.keep(node.attr("media") orelse "");
    const load = try a.create(SheetLoad);
    load.* = .{ .page = page, .node = node, .sheet = sheet, .blocks = from_parser };
    state.load = load;
    if (load.blocks) page.loader.pending_sheets += 1 else page.loader.blockers += 1;
    try hold(page, try page.engine.fetch(.{ .url = url, .destination = .style }, .{ .page = page, .context = load, .notify = sheetLoaded }, true));
}

fn sheetLoaded(context: *anyopaque, r: *Resource) Error!void {
    const load: *SheetLoad = @ptrCast(@alignCast(context));
    const page = load.page;
    const l = &page.loader;
    if (load.blocks) l.pending_sheets -= 1 else l.blockers -= 1;
    const s = load.sheet;
    if (r.ok()) {
        s.setText(try net.decodeText(r.arena.allocator(), r.body(), r.response.?.content_type));
        s.base_url = r.url();
        s.resource = r;
    }
    if (load.node) |n| {
        const state = try n.ensureState();
        if (state.load == @as(?*anyopaque, load)) {
            state.load = null;
            if (r.ok() and n.isConnected()) state.sheet = s;
            page.sheetsChanged();
            try fireAt(page, n, if (r.ok()) "load" else "error");
        }
    } else page.sheetsChanged();
    try queuePump(page);
}

pub fn loadImports(sheet: *Sheet, parsed: *const css_parser.Stylesheet) Allocator.Error!void {
    if (parsed.imports.len == 0 or sheet.imported.items.len > 0) return;
    const page = sheet.page;
    const a = page.arena.allocator();
    const base = sheet.base_url orelse page.base_url;
    for (parsed.imports) |i| {
        const url = net.resolve(a, base, i.url) catch continue;
        if (!net.mayAccess(page.ownUrl(), url)) continue;
        const s = try newSheet(page, null);
        s.media = i.media;
        try sheet.imported.append(a, s);
        const load = try a.create(SheetLoad);
        load.* = .{ .page = page, .node = null, .sheet = s, .blocks = true };
        page.loader.pending_sheets += 1;
        try hold(page, try page.engine.fetch(.{ .url = url, .destination = .style }, .{ .page = page, .context = load, .notify = sheetLoaded }, true));
    }
}

fn addSheet(a: Allocator, out: *std.ArrayList(*const css_parser.Stylesheet), s: *Sheet, depth: u32) Allocator.Error!void {
    if (s.disabled or depth > 8) return;
    const parsed = try s.ensure();
    for (s.imported.items) |i| try addSheet(a, out, i, depth + 1);
    try out.append(a, parsed);
}

pub fn syncFonts(page: *Page) Allocator.Error!void {
    const a = page.rules_arena.allocator();
    var rules: std.ArrayList(@import("../font/WebFonts.zig").Rule) = .empty;
    var it: ?*Node = page.document.root;
    while (it) |n| : (it = n.following(page.document.root)) {
        if (!n.isTag(.style) and !n.isTag(.link)) continue;
        if (n.isTag(.link) and n.attr("disabled") != null) continue;
        if (try sheetOf(page, n)) |s| try addFonts(page, a, &rules, s, 0);
    }
    if (page.document.root.state) |s| if (s.adopted) |x| {
        const list: *std.ArrayList(*Sheet) = @ptrCast(@alignCast(x));
        for (list.items) |sheet| try addFonts(page, a, &rules, sheet, 0);
    };
    if (rules.items.len > 0 or page.fonts.entries.items.len > 0) try page.fonts.sync(rules.items);
}

fn addFonts(page: *Page, a: Allocator, out: *std.ArrayList(@import("../font/WebFonts.zig").Rule), s: *Sheet, depth: u32) Allocator.Error!void {
    if (s.disabled or depth > 8) return;
    const parsed = try s.ensure();
    for (s.imported.items) |i| try addFonts(page, a, out, i, depth + 1);
    for (parsed.fonts) |f| {
        var query = f.media;
        const is_active = while (query) |m| {
            if (!@import("../css/media.zig").matches(parsed.media[m].query, page.viewport)) break false;
            query = parsed.media[m].parent;
        } else true;
        if (is_active) try out.append(a, .{ .body = f.body, .base = s.base_url orelse page.base_url });
    }
}

pub fn sheetsIn(page: *Page, root: *Node) Allocator.Error![]const *const css_parser.Stylesheet {
    const a = page.rules_arena.allocator();
    var out: std.ArrayList(*const css_parser.Stylesheet) = .empty;
    var it: ?*Node = root;
    while (it) |n| : (it = n.following(root)) {
        if (!n.isTag(.style) and !n.isTag(.link)) continue;
        if (n.isTag(.link) and n.attr("disabled") != null) continue;
        if (try sheetOf(page, n)) |s| try addSheet(a, &out, s, 0);
    }
    if (root.state) |s| if (s.adopted) |x| {
        const list: *std.ArrayList(*Sheet) = @ptrCast(@alignCast(x));
        for (list.items) |sheet| try addSheet(a, &out, sheet, 0);
    };
    return out.items;
}

pub fn shadowSheets(context: *anyopaque, root: *Node) Allocator.Error![]const *const css_parser.Stylesheet {
    const page: *Page = @ptrCast(@alignCast(context));
    const entry = try page.loader.shadow_sheets.getOrPut(page.arena.allocator(), root);
    if (!entry.found_existing) {
        entry.value_ptr.* = &.{};
        const list = try sheetsIn(page, root);
        try page.loader.shadow_sheets.put(page.arena.allocator(), root, list);
        return list;
    }
    return entry.value_ptr.*;
}

pub fn absoluteUrls(arena: Allocator, text: []const u8, base: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, pos, "url(")) |at| {
        const first = at + "url(".len;
        const end = css_parser.scanTo(text, first, ")");
        const reference = std.mem.trim(u8, text[first..end], " \t\r\n\"'");
        try out.appendSlice(arena, text[pos..first]);
        pos = end;
        if (std.mem.startsWith(u8, reference, "data:") or reference.len == 0 or reference[0] == '#') {
            try out.appendSlice(arena, text[first..end]);
            continue;
        }
        const url = net.resolve(arena, base, reference) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => reference,
        };
        try out.print(arena, "\"{s}\"", .{url});
    }
    try out.appendSlice(arena, text[pos..]);
    return out.items;
}

pub fn requestImage(context: *anyopaque, url: []const u8) Allocator.Error!void {
    const page: *Page = @ptrCast(@alignCast(context));
    _ = try pictureFor(page, url);
}

fn pictureFor(page: *Page, url: []const u8) Allocator.Error!*Picture {
    const l = &page.loader;
    const a = page.arena.allocator();
    if (l.images.get(url)) |p| return p;
    const p = try a.create(Picture);
    p.* = .{ .page = page, .url = try a.dupe(u8, url), .blocks_load = false };
    try l.images.put(a, p.url, p);
    try page.images.map.put(a, p.url, null);
    if (!net.mayAccess(page.ownUrl(), url)) {
        p.done = true;
        return p;
    }
    if (l.phase != .complete) {
        p.blocks_load = true;
        l.blockers += 1;
    }
    const r = try page.engine.fetch(.{ .url = p.url, .destination = .image }, .{ .page = page, .context = p, .notify = pictureLoaded }, true);
    try hold(page, r);
    if (r.finished) {
        const image = try r.decodedImage();
        try page.images.map.put(a, p.url, image);
        if (image) |i| if (i.animation) |x| restart(page, x);
    }
    return p;
}

fn restart(page: *Page, animation: *Animation) void {
    var top = page;
    while (top.parent) |parent| top = parent;
    if (!animation.is_shown or top != page.engine.top) animation.started = page.engine.now();
}

fn pictureLoaded(context: *anyopaque, r: *Resource) Error!void {
    const p: *Picture = @ptrCast(@alignCast(context));
    const page = p.page;
    const image = try r.decodedImage();
    p.done = true;
    p.ok = image != null;
    const before = page.images.map.get(p.url) orelse null;
    if (before == null and image != null) {
        try page.images.map.put(page.arena.allocator(), p.url, image);
        page.needs_layout = true;
        page.rebuild = true;
    }
    page.needs_paint = true;
    for (p.nodes.items) |n| try fireAt(page, n, if (p.ok) "load" else "error");
    p.nodes.clearRetainingCapacity();
    if (p.blocks_load) try unblock(page);
}

fn updateImage(page: *Page, node: *Node) Error!void {
    const reference = Image.sourceOf(node, page.viewport) orelse return;
    const a = page.arena.allocator();
    const url = net.resolve(a, page.base_url, reference) catch return;
    const p = try pictureFor(page, url);
    Cascade.markLayout(node);
    page.needs_layout = true;
    if (!p.done) return p.nodes.append(a, node);
    const vm = page.engine.vm;
    const f = try vm.newNative(vm.name(.empty), imageEvent, .{ .magic = @intFromBool(p.ok), .captures = .{ try b.wrap(node), .undefined, .undefined } });
    try page.engine.queueCallback(page, .object(f), .empty);
}

fn imageEvent(vm: *Vm, c: *const Vm.Call) Error!Value {
    _ = try events.fire(b.pageOf(vm), c.native().captures[0], "Event", if (c.native().magic == 1) "load" else "error", .{});
    return .undefined;
}

pub fn isImageLoading(page: *Page, node: *const Node) bool {
    const reference = Image.sourceOf(node, page.viewport) orelse return false;
    const url = net.resolve(page.engine.scratch.allocator(), page.base_url, reference) catch return false;
    return if (page.loader.images.get(url)) |p| !p.done else false;
}

pub fn navigateFrame(page: *Page, node: *Node, to: Engine.Destination) Error!void {
    const a = page.arena.allocator();
    const state = try node.ensureState();
    var blocks = page.loader.phase != .complete;
    if (state.load) |x| {
        const old: *FrameLoad = @ptrCast(@alignCast(x));
        if (old.blocks_load) page.loader.blockers -= 1;
        blocks = blocks or old.blocks_load;
    }
    const load = try a.create(FrameLoad);
    load.* = .{ .page = page, .node = node, .url = try a.dupe(u8, to.url), .blocks_load = blocks };
    if (blocks) page.loader.blockers += 1;
    state.load = load;
    const clean, _ = net.splitFragment(load.url);
    if (std.mem.startsWith(u8, clean, "about:")) return page.engine.queue(page, openBlankFrames);
    var headers: [1]std.http.Header = undefined;
    var request = to.request(&headers);
    request.destination = .iframe;
    request.mode = .navigate;
    try hold(page, try page.engine.fetch(request, .{ .page = page, .context = load, .notify = frameLoaded }, false));
}

fn openBlankFrames(page: *Page) Error!void {
    var it: ?*Node = page.document.root;
    while (it) |n| : (it = n.following(page.document.root)) {
        if (!n.isTag(.iframe)) continue;
        const load: *FrameLoad = @ptrCast(@alignCast((n.state orelse continue).load orelse continue));
        if (!std.mem.startsWith(u8, load.url, "about:")) continue;
        const child = try replaceFrame(page, n);
        try child.open(.{ .url = load.url });
        if (page.detached) return;
    }
}

fn frameLoaded(context: *anyopaque, r: *Resource) Error!void {
    const load: *FrameLoad = @ptrCast(@alignCast(context));
    const page = load.page;
    const node = load.node;
    const state = node.state.?;
    if (state.load != @as(?*anyopaque, load) or !node.isConnected()) return;
    const child = try replaceFrame(page, node);
    try page.ensureLayout();
    try page.sizeFrame(node, child);
    const vm = page.engine.vm;
    const saved = vm.realm;
    vm.realm = child.realm;
    defer vm.realm = saved;
    try child.receive(r, load.url);
}

fn replaceFrame(page: *Page, node: *Node) Error!*Page {
    const state = try node.ensureState();
    const viewport = if (Page.childOf(node)) |old| blk: {
        old.detach();
        break :blk old.viewport;
    } else @import("../css/style.zig").Viewport{ .width = 300, .height = 150 };
    const child = try Page.create(page.engine, page, node, viewport);
    state.frame = child;
    return child;
}

pub fn elementConnected(page: *Page, node: *Node, from_parser: bool) Error!void {
    switch (node.tag().?) {
        .script => if (!page.parsing) try prepareScript(page, node, false),
        .style => {
            if (node.state) |s| s.sheet = null;
            page.sheetsChangedAt(node);
        },
        .link => try startSheet(page, node, from_parser),
        .img => try updateImage(page, node),
        .video, .audio => if (node.attr("src") != null) try media.startLoading(page, node, false),
        .source => if (node.parent) |parent| if (parent.isTag(.video) or parent.isTag(.audio)) try media.startLoading(page, parent, false),
        .iframe => {
            const child = try replaceFrame(page, node);
            child.loader.builder = .init(child.document, "");
            while (try child.loader.builder.?.step() != .end) {}
            child.loader.builder = null;
            child.loader.phase = .complete;
            const reference = node.attr("src") orelse "";
            if (reference.len > 0) {
                const url = net.resolve(page.arena.allocator(), page.base_url, reference) catch return;
                if (!net.mayAccess(page.ownUrl(), url)) return;
                return navigateFrame(page, node, .{ .url = url });
            }
            if (node.attr("srcdoc")) |html| {
                const fresh = try replaceFrame(page, node);
                return fresh.show("about:srcdoc", html);
            }
            if (!from_parser) try fireAt(page, node, "load") else try page.engine.queueCallback(page, .object(try page.engine.vm.newNative(page.engine.vm.name(.empty), imageEvent, .{ .magic = 1, .captures = .{ try b.wrap(node), .undefined, .undefined } })), .empty);
        },
        else => {},
    }
}

pub fn elementDisconnected(page: *Page, node: *Node, root: *Node) Error!void {
    _ = root;
    switch (node.tag().?) {
        .style, .link => {
            if (node.state) |s| s.sheet = null;
            page.sheetsChanged();
        },
        .iframe => {
            const state = node.state orelse return;
            if (state.load) |x| {
                const load: *FrameLoad = @ptrCast(@alignCast(x));
                state.load = null;
                if (load.blocks_load) try unblock(page);
            }
            if (Page.childOf(node)) |child| child.detach();
            state.frame = null;
        },
        else => {},
    }
}

pub fn attributeChanged(page: *Page, node: *Node, name: []const u8, value: ?[]const u8) Error!void {
    const eql = std.mem.eql;
    page.needs_paint = true;
    const e = node.element().?;
    if (e.namespace == .svg) return;
    switch (e.tag) {
        .script => if (eql(u8, name, "src") and value != null and !page.parsing) try prepareScript(page, node, false),
        .link => if (node.isConnected()) {
            if (eql(u8, name, "href") or eql(u8, name, "rel")) try startSheet(page, node, false);
            if (eql(u8, name, "disabled") or eql(u8, name, "media")) {
                if (node.state) |s| if (s.sheet) |x| {
                    const sheet: *Sheet = @ptrCast(@alignCast(x));
                    sheet.media = try page.keep(node.attr("media") orelse "");
                    sheet.parsed = null;
                };
                page.sheetsChanged();
            }
        },
        .style => if (eql(u8, name, "media") and node.isConnected()) {
            if (node.state) |s| s.sheet = null;
            page.sheetsChanged();
        },
        .img => if (eql(u8, name, "src") or eql(u8, name, "srcset")) try updateImage(page, node),
        .iframe => if (node.isConnected() and value != null) {
            if (eql(u8, name, "src")) {
                const url = net.resolve(page.arena.allocator(), page.base_url, if (value.?.len == 0) "about:blank" else value.?) catch return;
                if (!net.mayAccess(page.ownUrl(), url)) return;
                try navigateFrame(page, node, .{ .url = url });
            } else if (eql(u8, name, "srcdoc")) {
                const child = try replaceFrame(page, node);
                try child.show("about:srcdoc", value.?);
            }
        },
        .video, .audio => if (eql(u8, name, "src") and value != null) try media.startLoading(page, node, true),
        .canvas => if (eql(u8, name, "width") or eql(u8, name, "height")) if (canvas.contextOf(node)) |c| try c.resize(),
        else => {},
    }
}
