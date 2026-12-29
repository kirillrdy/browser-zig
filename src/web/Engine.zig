const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = @import("../Arena.zig");
const Io = std.Io;
const Library = @import("../font/Library.zig");
const css_parser = @import("../css/parser.zig");
const css = @import("../css/style.zig");
const selector = @import("../css/selector.zig");
const Image = @import("../Image.zig");
const Animation = @import("../image/Animation.zig");
const net = @import("../net.zig");
const Cookies = @import("../Cookies.zig");
const Page = @import("../Page.zig");
const loading = @import("loading.zig");
const js = @import("../js/js.zig");
const Heap = js.Heap;
const Object = js.Object;
const Value = js.Value;
const Vm = js.Vm;
const Error = Vm.Error;
const Code = js.bytecode.Code;
const events = @import("events.zig");
const media = @import("media.zig");
const Player = @import("../media/Player.zig");
const tree = @import("tree.zig");
const url_parser = @import("url.zig");
const sockets = @import("sockets.zig");
const workers = @import("workers.zig");
const site_data = @import("site_data.zig");
const contexts = @import("tabs.zig");
const threading = @import("threads/threads.zig");
const Ask = @import("threads/Ask.zig");
const Thread = @import("threads/Thread.zig");

const Engine = @This();

gpa: Allocator,
io: Io,
client: *net.Pool,
lib: *Library,
vm: *Vm,
wake: ?std.posix.fd_t,
scratch: Arena,
permanent: Arena,
selectors: std.StringHashMapUnmanaged([]const selector.Selector) = .empty,
property_names: std.AutoHashMapUnmanaged(Value, ?[]const u8) = .empty,
private: [8]*js.Symbol,
names: struct { click: *js.String },
pages: std.ArrayList(*Page) = .empty,
dead: std.ArrayList(*Page) = .empty,
top: ?*Page = null,
reactions: std.ArrayList(tree.Reaction) = .empty,
tree_depth: u32 = 0,
observers_scheduled: bool = false,
timers: std.ArrayList(Timer) = .empty,
next_timer: i32 = 1,
nesting: u32 = 0,
tasks: std.ArrayList(Task) = .empty,
loads: std.ArrayList(*Resource) = .empty,
resources: std.StringHashMapUnmanaged(*Resource) = .empty,
stage: Animation.Stage,
requests: std.ArrayList(*ScriptRequest) = .empty,
storages: std.StringHashMapUnmanaged(Value) = .empty,
rejections: std.ArrayList(Value) = .empty,
user_agent: css_parser.Stylesheet,
quirky_user_agent: css_parser.Stylesheet,
prelude: ?*Code = null,
pixel_ratio: f32 = 1,
next_frame: f64 = 0,
reporting: bool = false,
notifying: bool = false,
navigation: ?Navigation = null,
address_changed: bool = false,
quiet: bool = false,
graph_mark: u32 = 0,
last_error: f64 = 0,
activated_at: ?f64 = null,
notice: ?Notice = null,
capture: @import("pointer.zig").Capture = .{},
frames: u64 = 0,
quit: bool = false,
full_layout: bool = false,
sound: ?*const Player.Sound = null,
cookies: Cookies,
next_page: u32 = 1,
active: std.ArrayList(workers.Active) = .empty,
ending: std.ArrayList(*Page) = .empty,
intercepted: std.ArrayList(workers.Intercept) = .empty,
next_intercept: u32 = 0,
vault: Value = .undefined,
channels: sockets.List = .{},
data: site_data.State,
tabs: contexts.State = .{},
threads: threading.State = undefined,

pub const Navigation = union(enum) { push: Destination, replace: Destination, reload, traverse: i32 };

pub const Destination = struct {
    url: []const u8,
    post: ?net.Post = null,
    initiator: ?[]const u8 = null,
    by_user: bool = false,
    cache: net.Cache.Mode = .default,

    pub fn request(d: *const Destination, headers: *[1]std.http.Header) net.Request {
        const clean, _ = net.splitFragment(d.url);
        const post = d.post orelse return .{ .url = clean, .initiator = d.initiator, .by_user = d.by_user, .cache = d.cache };
        headers[0] = .{ .name = "content-type", .value = post.content_type };
        return .{ .url = clean, .method = "POST", .body = post.body, .headers = headers, .initiator = d.initiator, .by_user = d.by_user, .cache = d.cache };
    }
};

const Timer = struct {
    id: i32,
    page: *Page,
    callback: Value,
    args: Value,
    at: f64,
    delay: f64,
    repeat: bool,
    nesting: u32,
};

const Task = struct {
    page: ?*Page,
    work: union(enum) {
        callback: struct { function: Value, argument: Value },
        notify: struct { waiter: Waiter, resource: *Resource },
        run: *const fn (*Page) Error!void,
        intercept: u32,
    },
};

pub const Waiter = struct {
    page: *Page,
    context: *anyopaque,
    notify: *const fn (*anyopaque, *Resource) Error!void,
};

pub const Resource = struct {
    engine: *Engine,
    arena: std.heap.ArenaAllocator,
    request: net.Request,
    refs: u32 = 0,
    cached: bool,
    done: std.atomic.Value(bool) = .init(false),
    finished: bool = false,
    future: ?Io.Future(void) = null,
    response: ?net.Response = null,
    failure: ?anyerror = null,
    waiters: std.ArrayList(Waiter) = .empty,
    sheet: ?*css_parser.Stylesheet = null,
    image: ?*const Image = null,
    image_decoded: bool = false,
    code: ?*Code = null,
    module: ?*js.Module.Compiled = null,
    key: []const u8 = "",
    owner: ?*Page = null,
    seen_by: u32 = 0,
    client: ?u32 = null,
    from_worker: bool = false,
    is_opaque: bool = false,
    ask: ?*Ask = null,

    pub fn ok(r: *const Resource) bool {
        const response = r.response orelse return false;
        return response.status < 400;
    }

    pub fn body(r: *const Resource) []const u8 {
        return if (r.ok()) r.response.?.body else "";
    }

    pub fn url(r: *const Resource) []const u8 {
        return if (r.response) |x| x.url else r.request.url;
    }

    pub fn decodedImage(r: *Resource) Allocator.Error!?*const Image {
        if (r.image_decoded) return r.image;
        r.image_decoded = true;
        const a = r.arena.allocator();
        const image = (try Image.decode(r.engine.gpa, a, r.engine.io, r.body())) orelse return null;
        const kept = try a.create(Image);
        kept.* = image;
        if (image.animation) |x| x.started = r.engine.now();
        r.image = kept;
        return kept;
    }

    fn load(r: *Resource) void {
        r.response = net.send(r.arena.allocator(), r.engine.client, r.engine.jar(), r.request) catch |err| blk: {
            r.failure = err;
            break :blk null;
        };
    }

    fn loadInBackground(r: *Resource) void {
        r.load();
        r.done.store(true, .release);
        if (r.engine.wake) |fd| _ = std.os.linux.write(fd, std.mem.asBytes(&@as(u64, 1)), 8);
    }

    fn dropWaiters(r: *Resource, page: *const Page) void {
        var n: usize = 0;
        while (n < r.waiters.items.len) {
            if (r.waiters.items[n].page != page) {
                n += 1;
                continue;
            }
            _ = r.waiters.orderedRemove(n);
            r.refs -= 1;
        }
    }

    pub fn release(r: *Resource) void {
        r.refs -= 1;
        if (r.refs == 0 and r.future == null) r.destroy();
    }

    fn destroy(r: *Resource) void {
        const gpa = r.engine.gpa;
        if (r.ask) |x| x.decline();
        if (r.image) |i| if (i.animation) |x| r.engine.stage.forget(x);
        r.waiters.deinit(gpa);
        r.arena.deinit();
        gpa.destroy(r);
    }
};

const ScriptRequest = struct {
    engine: *Engine,
    page: *Page,
    callback: Value,
    credentials: net.Credentials,
    mode: net.Mode,
    origin: []const u8,

    fn destroy(s: *ScriptRequest) void {
        const e = s.engine;
        for (e.requests.items, 0..) |x, i| if (x == s) {
            _ = e.requests.swapRemove(i);
            break;
        };
        e.gpa.free(s.origin);
        e.gpa.destroy(s);
    }
};

const ua_css = @embedFile("../css/ua.css");
const quirks_css = "table { text-align: left; font-weight: normal; font-style: normal; white-space: normal; line-height: normal }";

pub fn create(gpa: Allocator, io: Io, client: *net.Pool, lib: *Library, wake: ?std.posix.fd_t) !*Engine {
    const e = try createWith(gpa, io, client, lib, wake, .{});
    const a = e.permanent.allocator();
    e.user_agent = try css_parser.parseStylesheet(a, ua_css);
    e.quirky_user_agent = try css_parser.parseStylesheet(a, ua_css ++ quirks_css);
    e.vm.timezone = localTimezone(e);
    e.vm.timezone_name = localTimezoneName(e);
    try threading.start(e);
    return e;
}

pub fn createForWorker(t: *Thread) !*Engine {
    const root = t.shared.root;
    const e = try createWith(t.budget.allocator(), root.io, root.client, root.lib, t.mailbox.wake, t.options());
    e.user_agent = root.user_agent;
    e.quirky_user_agent = root.quirky_user_agent;
    e.vm.timezone = root.vm.timezone;
    e.vm.timezone_name = root.vm.timezone_name;
    e.quiet = t.context.quiet;
    e.pixel_ratio = root.pixel_ratio;
    root.io.random(std.mem.asBytes(&e.vm.random.s));
    threading.join(e, t);
    return e;
}

fn createWith(gpa: Allocator, io: Io, client: *net.Pool, lib: *Library, wake: ?std.posix.fd_t, options: Vm.Options) !*Engine {
    const e = try gpa.create(Engine);
    errdefer gpa.destroy(e);
    const vm = try Vm.createWith(gpa, options);
    errdefer vm.destroy();
    e.* = .{
        .gpa = gpa,
        .io = io,
        .client = client,
        .lib = lib,
        .vm = vm,
        .wake = wake,
        .scratch = .init(gpa),
        .permanent = .init(gpa),
        .stage = .{ .gpa = gpa },
        .private = undefined,
        .names = undefined,
        .user_agent = undefined,
        .quirky_user_agent = undefined,
        .cookies = .{ .gpa = gpa, .io = io },
        .data = .{ .store = .{ .gpa = gpa, .io = io, .wake = wake } },
    };
    vm.enterNative();
    for (&e.private) |*s| {
        const symbol = try vm.heap.create(js.Symbol);
        symbol.* = .{ .description = null };
        s.* = symbol;
        try vm.persistent.append(gpa, .symbol(symbol));
    }
    e.names.click = try vm.intern("click");
    try vm.persistent.append(gpa, .string(e.names.click));
    vm.host = .{
        .context = e,
        .trace = traceAll,
        .after_mark = forgetDeadWrappers,
        .unhandled_rejection = rejected,
        .import = importModule,
        .import_meta = importMeta,
        .now_ms = wallClock,
    };
    return e;
}

pub fn jar(e: *Engine) *Cookies {
    return &e.threads.shared.root.cookies;
}

pub fn nextPage(e: *Engine) u32 {
    return @atomicRmw(u32, &e.threads.shared.root.next_page, .Add, 1, .monotonic);
}

pub fn hasBusyWorkers(e: *const Engine) bool {
    return threading.hasBusy(e);
}

fn localTimezone(e: *Engine) ?std.tz.Tz {
    const data = Io.Dir.cwd().readFileAlloc(e.io, "/etc/localtime", e.permanent.allocator(), .limited(1 << 20)) catch return null;
    var reader: Io.Reader = .fixed(data);
    return std.tz.Tz.parse(e.permanent.allocator(), &reader) catch null;
}

fn localTimezoneName(e: *Engine) []const u8 {
    var buf: [512]u8 = undefined;
    var path: []const u8 = "/etc/localtime";
    for (0..4) |_| {
        const n = Io.Dir.cwd().readLink(e.io, path, &buf) catch break;
        const target = buf[0..n];
        if (std.mem.indexOf(u8, target, "zoneinfo/")) |i| {
            const name = target[i + "zoneinfo/".len ..];
            if (name.len > 0) return e.permanent.allocator().dupe(u8, name) catch "UTC";
        }
        path = target;
    }
    return "UTC";
}

pub fn destroy(e: *Engine) void {
    const gpa = e.gpa;
    threading.stopAll(e);
    sockets.deinit(e);
    for (e.loads.items) |r| {
        if (r.future) |*f| f.cancel(e.io);
        r.future = null;
        r.refs += 1;
    }
    e.vm.destroy();
    for (e.pages.items) |p| p.deinit();
    for (e.loads.items) |r| {
        r.refs -= @intCast(r.waiters.items.len);
        r.waiters.clearRetainingCapacity();
        r.release();
    }
    e.loads.clearRetainingCapacity();
    for (e.intercepted.items) |x| {
        x.resource.refs -= @intCast(x.resource.waiters.items.len);
        x.resource.waiters.clearRetainingCapacity();
        x.resource.release();
    }
    e.intercepted.deinit(gpa);
    var asked = e.threads.asks.valueIterator();
    while (asked.next()) |x| {
        x.*.refs -= @intCast(x.*.waiters.items.len);
        x.*.waiters.clearRetainingCapacity();
        x.*.release();
    }
    for (e.active.items) |w| gpa.free(w.scope);
    e.active.deinit(gpa);
    e.ending.deinit(gpa);
    for (e.tasks.items) |t| if (t.work == .notify) t.work.notify.resource.release();
    contexts.deinit(e);
    e.clearCache();
    for (e.requests.items) |r| {
        gpa.free(r.origin);
        gpa.destroy(r);
    }
    e.selectors.deinit(e.permanent.allocator());
    e.property_names.deinit(e.gpa);
    e.pages.deinit(gpa);
    e.dead.deinit(gpa);
    e.reactions.deinit(gpa);
    e.timers.deinit(gpa);
    e.tasks.deinit(gpa);
    e.loads.deinit(gpa);
    e.resources.deinit(gpa);
    e.requests.deinit(gpa);
    e.rejections.deinit(gpa);
    e.scratch.deinit();
    e.permanent.deinit();
    e.cookies.deinit();
    e.stage.deinit();
    e.data.deinit(gpa);
    threading.deinit(e);
    gpa.destroy(e);
}

pub fn now(e: *const Engine) f64 {
    return @as(f64, @floatFromInt(Io.Clock.awake.now(e.io).nanoseconds)) / 1e6;
}

pub fn isActivated(e: *const Engine) bool {
    return e.now() - (e.activated_at orelse return false) < 5000;
}

fn wallClock(context: *anyopaque) f64 {
    const e: *Engine = @ptrCast(@alignCast(context));
    return @as(f64, @floatFromInt(Io.Clock.real.now(e.io).nanoseconds)) / 1e6;
}

fn traceAll(context: *anyopaque, h: *Heap) void {
    const e: *Engine = @ptrCast(@alignCast(context));
    for (e.pages.items) |p| if (!p.detached) h.markCell(p.realm);
    for (e.timers.items) |t| h.markAll(&.{ t.callback, t.args });
    for (e.tasks.items) |t| {
        if (t.page) |p| h.markCell(p.realm);
        if (t.work == .callback) h.markAll(&.{ t.work.callback.function, t.work.callback.argument });
    }
    for (e.requests.items) |r| h.mark(r.callback);
    h.markAll(e.rejections.items);
    h.mark(e.vault);
    sockets.trace(e, h);
    contexts.trace(e, h);
    e.data.trace(h);
    var stores = e.storages.valueIterator();
    while (stores.next()) |v| h.mark(v.*);
    var resources = e.resources.valueIterator();
    while (resources.next()) |r| {
        h.markOptional(r.*.code);
        h.markOptional(r.*.module);
    }
    h.markOptional(e.prelude);
}

fn forgetDeadWrappers(context: *anyopaque) void {
    const e: *Engine = @ptrCast(@alignCast(context));
    const bind = @import("bind.zig");
    for (e.pages.items) |page| {
        var i: usize = 0;
        while (i < page.wrappers.items.len) {
            const o = page.wrappers.items[i];
            if (Heap.isMarked(o)) {
                i += 1;
            } else if ((o.class == .platform or o.class == .host) and o.data.host.class == &bind.node_class) {
                const node: *@import("../dom.zig").Node = @ptrCast(@alignCast(o.data.host.ptr.?));
                if (node.wrapper == @as(?*anyopaque, o)) node.wrapper = null;
                _ = page.wrappers.swapRemove(i);
            } else {
                _ = page.wrappers.swapRemove(i);
            }
        }
    }
}

pub const Notice = struct { page: *Page, node: *@import("../dom.zig").Node, text: []const u8 };

pub fn liveNotice(e: *Engine) ?Notice {
    const x = e.notice orelse return null;
    const is_live = for (e.pages.items) |p| {
        if (p == x.page) break !p.detached;
    } else false;
    if (is_live and x.node.isConnected()) return x;
    e.notice = null;
    return null;
}

pub fn print(e: *Engine, kind: []const u8, text: []const u8) void {
    if (e.quiet) return;
    std.debug.print("[{s}] {s}\n", .{ kind, text });
}

pub fn describe(e: *Engine, v: Value, depth: u32) Error![]const u8 {
    const vm = e.vm;
    const a = e.scratch.allocator();
    if (!v.isObject()) {
        if (v.isSymbol()) return "Symbol()";
        const s = try vm.toString(v);
        const text = try s.toUtf8(&vm.heap, a);
        return if (depth > 0 and v.isString()) std.fmt.allocPrint(a, "\"{s}\"", .{text}) else text;
    }
    const o = v.asObject();
    if (Vm.isCallable(v)) return "function";
    if (@import("bind.zig").nodeFrom(v)) |n| {
        if (n.element()) |element| return std.fmt.allocPrint(a, "<{s} id=\"{s}\" class=\"{s}\">", .{ element.name, n.attr("id") orelse "", n.attr("class") orelse "" });
        return @tagName(n.data);
    }
    const stack = vm.get(v, vm.name(.stack)) catch return "object";
    if (stack.isString()) {
        const text = try (try vm.toString(stack)).toUtf8(&vm.heap, a);
        const message = vm.get(v, vm.name(.message)) catch return text;
        if (!message.isString()) return text;
        const shown = try (try vm.toString(message)).toUtf8(&vm.heap, a);
        return if (std.mem.find(u8, text, shown) != null) text else std.fmt.allocPrint(a, "{s}\n{s}", .{ shown, text });
    }
    if (depth > 2) return "...";
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(vm.gpa);
    vm.ownKeys(o, &list) catch return "object";
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, if (o.class == .array) '[' else '{');
    for (list.items, 0..) |key, i| {
        if (key.isSymbol() or key == vm.name(.length)) continue;
        if (i > 20) {
            try out.appendSlice(a, ", ...");
            break;
        }
        if (i > 0) try out.appendSlice(a, ", ");
        if (o.class != .array) try out.print(a, "{s}: ", .{try e.describe(try vm.keyToValue(key), 0)});
        const item = vm.get(v, key) catch .undefined;
        try out.appendSlice(a, try e.describe(item, depth + 1));
    }
    try out.append(a, if (o.class == .array) ']' else '}');
    return out.items;
}

pub fn callback(e: *Engine, f: Value, this: Value, args: []const Value) Error!?Value {
    const vm = e.vm;
    const result: ?Value = vm.call(f, this, args) catch |err| blk: {
        if (err != error.JsException) return err;
        try e.report(vm.exception);
        break :blk null;
    };
    try e.checkpoint();
    return result;
}

pub fn checkpoint(e: *Engine) Error!void {
    if (e.vm.depth != 0) return;
    try e.vm.runJobs();
    if (e.rejections.items.len == 0 or e.notifying) return;
    e.notifying = true;
    defer e.notifying = false;
    const count = e.rejections.items.len;
    defer e.rejections.replaceRangeAssumeCapacity(0, count, &.{});
    for (0..count) |i| {
        const v = e.rejections.items[i];
        const p = js.promise.of(v.asObject());
        if (p.handled) continue;
        const page = pageOfRealm(e.vm.realm) orelse continue;
        if (page.window) |w| {
            const fine = try events.fire(page, .object(w), "PromiseRejectionEvent", "unhandledrejection", .{ .cancelable = true, .fields = &.{ .{ "promise", v }, .{ "reason", p.result } } });
            if (!fine) continue;
        }
        e.print("error", try std.fmt.allocPrint(e.scratch.allocator(), "Uncaught (in promise) {s}", .{try e.describe(p.result, 0)}));
    }
}

fn pageOfRealm(realm: *js.Realm) ?*Page {
    return @ptrCast(@alignCast(realm.host orelse return null));
}

fn rejected(context: *anyopaque, _: *Vm, promise: *Object) void {
    const e: *Engine = @ptrCast(@alignCast(context));
    e.rejections.append(e.gpa, .object(promise)) catch {};
}

pub fn report(e: *Engine, exception: Value) Error!void {
    const vm = e.vm;
    const text = try e.describe(exception, 0);
    if (!e.reporting) if (pageOfRealm(vm.realm)) |page| if (page.window) |w| {
        e.reporting = true;
        defer e.reporting = false;
        const message = try std.fmt.allocPrint(e.scratch.allocator(), "Uncaught {s}", .{text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len]});
        const fine = try events.fire(page, .object(w), "ErrorEvent", "error", .{ .cancelable = true, .fields = &.{
            .{ "message", try vm.newString(message) },
            .{ "filename", try vm.newString(page.url) },
            .{ "error", exception },
        } });
        if (!fine) return;
        if (page.context != null) try threading.fail(page, message);
    };
    e.print("error", try std.fmt.allocPrint(e.scratch.allocator(), "Uncaught {s}", .{text}));
    e.last_error = e.now();
}

fn importModule(_: *anyopaque, vm: *Vm, closure: *js.bytecode.Closure, specifier: []const u8) Error!Value {
    const page = pageOfRealm(vm.realm) orelse return vm.throwType("Dynamic import is not supported here", .{});
    const base = if (closure.module) |m| m.url else closure.code.source.url;
    return loading.importModule(page, if (std.mem.find(u8, base, ":") != null) base else page.base_url, specifier);
}

fn importMeta(_: *anyopaque, vm: *Vm, module: *js.Module) Error!Value {
    const o = try vm.newObjectWith(null, .object);
    try vm.putNamed(o, "url", try vm.newString(module.url));
    return .object(o);
}

pub fn addTimer(e: *Engine, page: *Page, f: Value, args: Value, delay: f64, repeat: bool) Allocator.Error!i32 {
    const id = e.next_timer;
    e.next_timer += 1;
    if (page.detached) return id;
    const wait = if (e.nesting >= 5) @max(4, delay) else delay;
    try e.timers.append(e.gpa, .{ .id = id, .page = page, .callback = f, .args = args, .at = e.now() + wait, .delay = delay, .repeat = repeat, .nesting = e.nesting + 1 });
    return id;
}

pub fn removeTimer(e: *Engine, id: i32) void {
    for (e.timers.items, 0..) |t, i| if (t.id == id) {
        _ = e.timers.orderedRemove(i);
        return;
    };
}

pub fn queueCallback(e: *Engine, page: *Page, f: Value, argument: Value) Allocator.Error!void {
    try e.tasks.append(e.gpa, .{ .page = page, .work = .{ .callback = .{ .function = f, .argument = argument } } });
}

pub fn queue(e: *Engine, page: *Page, run: *const fn (*Page) Error!void) Allocator.Error!void {
    try e.tasks.append(e.gpa, .{ .page = page, .work = .{ .run = run } });
}

fn topOf(page: *const Page) *const Page {
    var p = page;
    while (p.parent) |x| p = x;
    return p;
}

pub fn topSiteOf(a: Allocator, page: *const Page) Allocator.Error!?[]const u8 {
    const top = topOf(page);
    return if (top.context) |x| x.top_site else siteOf(a, top);
}

pub fn cacheModeFor(page: *const Page) net.Cache.Mode {
    const top = topOf(page);
    if (top.context) |x| return if (top.is_starting) x.cache else .default;
    if (top.loader.phase == .complete) return .default;
    return if (top.bypasses_cache) .reload else if (top.prefers_cache) .force_cache else .default;
}

fn siteOf(a: Allocator, page: *const Page) Allocator.Error!?[]const u8 {
    const url = try url_parser.parse(a, page.ownUrl(), null) orelse return null;
    return if (workers.isRemote(url.scheme)) try net.siteOf(a, &url) else null;
}

pub fn partitionOf(a: Allocator, page: *const Page, options: net.Request) Allocator.Error!?net.Partition {
    if (options.is_navigation and options.destination == .document) return .{};
    const top = try topSiteOf(a, page) orelse return null;
    if (options.mode == .navigate) return .{ .top = top, .is_frame = true };
    return .{ .top = top, .frame = try siteOf(a, page) orelse return null };
}

fn isUsable(e: *const Engine, r: *Resource, top: *const Page) bool {
    if (r.seen_by == top.id) return true;
    if (!r.finished or top.bypasses_cache) return false;
    const response = r.response orelse return false;
    const takes_stale = top.prefers_cache and top.loader.phase != .complete;
    if (!takes_stale and response.fresh_until <= std.Io.Clock.real.now(e.io).toMilliseconds()) return false;
    r.seen_by = top.id;
    return true;
}

fn keyFor(e: *Engine, page: *const Page, url: []const u8, is_own: bool) Allocator.Error![]const u8 {
    const a = e.scratch.allocator();
    if (is_own) return std.fmt.allocPrint(a, "{d} {s}", .{ page.id, url });
    const top = topOf(page);
    if (try topSiteOf(a, page)) |site| return std.fmt.allocPrint(a, "{s} {s} {s}", .{ site, try siteOf(a, page) orelse "-", url });
    return std.fmt.allocPrint(a, "#{d} {s}", .{ top.id, url });
}

pub fn fetch(e: *Engine, options: net.Request, waiter: Waiter, use_cache: bool) Allocator.Error!*Resource {
    const top = topOf(waiter.page);
    const worker = try workers.handlerFor(e, options, waiter.page);
    const controller = if (waiter.page.context) |x| x.controller else 0;
    const is_asked = controller != 0 and workers.isRemote(options.url);
    const stored = waiter.page.sources.get(options.url);
    const is_own = worker != null or is_asked or (waiter.page.is_worker and waiter.page.context == null);
    const key = if (use_cache) try e.keyFor(waiter.page, options.url, is_own) else "";
    if (use_cache) if (e.resources.get(key)) |r| {
        if (is_own or e.isUsable(r, top)) {
            try e.attach(r, waiter);
            return r;
        }
        _ = e.resources.remove(key);
        r.cached = false;
        r.release();
    };
    const r = try e.gpa.create(Resource);
    r.* = .{ .engine = e, .arena = .init(e.gpa), .request = undefined, .cached = use_cache, .seen_by = top.id };
    const a = r.arena.allocator();
    r.request = options;
    r.request.url = try a.dupe(u8, options.url);
    r.key = try a.dupe(u8, key);
    r.request.partition = try partitionOf(a, waiter.page, options);
    if (options.cache == .default) r.request.cache = cacheModeFor(waiter.page);
    r.owner = if (is_own) waiter.page else null;
    r.client = waiter.page.id;
    r.request.method = try a.dupe(u8, options.method);
    if (options.body) |b| r.request.body = try a.dupe(u8, b);
    if (options.initiator) |i| r.request.initiator = try a.dupe(u8, i);
    if (!options.is_navigation) {
        r.request.initiator = try a.dupe(u8, options.initiator orelse waiter.page.ownUrl());
        r.request.is_third_party = try waiter.page.isThirdParty();
    }
    const headers = try a.alloc(std.http.Header, options.headers.len);
    for (headers, options.headers) |*to, from| to.* = .{ .name = try a.dupe(u8, from.name), .value = try a.dupe(u8, from.value) };
    r.request.headers = headers;
    if (use_cache) {
        r.refs += 1;
        try e.resources.put(e.gpa, r.key, r);
    }
    const url = r.request.url;
    if (std.mem.startsWith(u8, url, "blob:")) {
        r.response = try e.threads.shared.readBlob(a, url);
        if (r.response == null) r.failure = error.FileNotFound;
        r.finished = true;
    } else if (stored) |response| {
        r.response = response;
        r.finished = true;
    } else if (worker) |w| {
        try workers.intercept(e, w, r);
    } else if (is_asked) {
        try Ask.send(e, r, controller);
    } else if (workers.isRemote(url)) {
        try e.download(r);
    } else {
        r.load();
        r.finished = true;
    }
    try e.attach(r, waiter);
    return r;
}

pub fn download(e: *Engine, r: *Resource) Allocator.Error!void {
    if (r.ask) |ask| {
        r.ask = null;
        return ask.declineWith(r);
    }
    r.future = e.io.concurrent(Resource.loadInBackground, .{r}) catch null;
    if (r.future != null) return e.loads.append(e.gpa, r);
    r.load();
    try e.complete(r);
}

pub fn complete(e: *Engine, r: *Resource) Allocator.Error!void {
    r.finished = true;
    if (r.ask) |ask| {
        r.ask = null;
        return ask.answer(r);
    }
    if (r.response) |response| for (response.cleared) |c| {
        const origin = try site_data.originOf(e.scratch.allocator(), c.url);
        if (e.threads.own == null) site_data.clearFor(e, origin, c.storage) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
        } else {
            const kept = try e.threads.shared.gpa.dupe(u8, origin);
            e.threads.shared.root.threads.mailbox.post(.{ .cleared = .{ .origin = kept, .storage = c.storage } });
        }
        e.expireResources(origin);
    };
    for (r.waiters.items) |w| try e.tasks.append(e.gpa, .{ .page = w.page, .work = .{ .notify = .{ .waiter = w, .resource = r } } });
    r.waiters.clearRetainingCapacity();
}

fn attach(e: *Engine, r: *Resource, waiter: Waiter) Allocator.Error!void {
    r.refs += 1;
    if (r.finished) {
        try e.tasks.append(e.gpa, .{ .page = waiter.page, .work = .{ .notify = .{ .waiter = waiter, .resource = r } } });
    } else try r.waiters.append(e.gpa, waiter);
}

fn finishLoads(e: *Engine) Allocator.Error!void {
    var i: usize = 0;
    while (i < e.loads.items.len) {
        const r = e.loads.items[i];
        if (!r.done.load(.acquire)) {
            i += 1;
            continue;
        }
        _ = e.loads.orderedRemove(i);
        r.future.?.await(e.io);
        r.future = null;
        try e.complete(r);
        if (r.refs == 0) r.destroy();
    }
}

pub fn expireResources(e: *Engine, origin: []const u8) void {
    var it = e.resources.valueIterator();
    while (it.next()) |x| if (x.*.response) |*response| {
        if (std.mem.startsWith(u8, response.url, origin)) response.fresh_until = 0;
    };
}

pub fn clearCache(e: *Engine) void {
    var it = e.resources.valueIterator();
    while (it.next()) |r| {
        r.*.cached = false;
        r.*.release();
    }
    e.resources.clearRetainingCapacity();
}

pub fn trimCache(e: *Engine) void {
    var it = e.resources.iterator();
    while (it.next()) |entry| {
        const r = entry.value_ptr.*;
        if (r.refs != 1 or !r.finished) continue;
        e.resources.removeByPtr(entry.key_ptr);
        r.cached = false;
        r.release();
    }
}

fn dropResources(e: *Engine, page: *Page) void {
    var again = true;
    while (again) {
        again = false;
        var it = e.resources.iterator();
        while (it.next()) |entry| if (entry.value_ptr.*.owner == page) {
            const r = entry.value_ptr.*;
            e.resources.removeByPtr(entry.key_ptr);
            r.cached = false;
            r.release();
            again = true;
            break;
        };
    }
}

pub fn forget(e: *Engine, page: *Page) void {
    var i: usize = 0;
    while (i < e.timers.items.len) {
        if (e.timers.items[i].page == page) _ = e.timers.orderedRemove(i) else i += 1;
    }
    i = 0;
    while (i < e.tasks.items.len) {
        const t = e.tasks.items[i];
        if (t.page != page) {
            i += 1;
            continue;
        }
        _ = e.tasks.orderedRemove(i);
        if (t.work == .notify) t.work.notify.resource.release();
    }
    for (e.loads.items) |r| r.dropWaiters(page);
    for (e.intercepted.items) |x| x.resource.dropWaiters(page);
    var asked = e.threads.asks.valueIterator();
    while (asked.next()) |x| x.*.dropWaiters(page);
    threading.forget(e, page);
    workers.forget(e, page) catch {};
    sockets.forget(e, page);
    e.data.forget(page);
    e.dropResources(page);
    i = 0;
    while (i < e.requests.items.len) {
        if (e.requests.items[i].page == page) e.requests.items[i].destroy() else i += 1;
    }
}

pub fn request(e: *Engine, page: *Page, options: net.Request, f: Value) Error!void {
    const a = e.scratch.allocator();
    const own = (try url_parser.parse(a, page.ownUrl(), null)) orelse return;
    const target = (try url_parser.parse(a, options.url, null)) orelse return;
    const own_origin = try own.origin(a);
    const is_local = std.mem.eql(u8, target.scheme, "data:") or std.mem.eql(u8, target.scheme, "blob:");
    const cross = !is_local and !(std.mem.eql(u8, own.scheme, "file:") and std.mem.eql(u8, target.scheme, "file:")) and !std.mem.eql(u8, own_origin, try target.origin(a));
    const s = try e.gpa.create(ScriptRequest);
    s.* = .{ .engine = e, .page = page, .callback = f, .credentials = options.credentials, .mode = options.mode, .origin = try e.gpa.dupe(u8, own_origin) };
    try e.requests.append(e.gpa, s);
    var actual = options;
    if (!net.mayAccess(page.ownUrl(), options.url) or (cross and (options.mode == .same_origin or (options.mode == .no_cors and !net.isSimple(options)) or options.mode == .navigate)) or (options.mode == .navigate and !net.isSimple(options))) actual.url = "blob:refused";
    _ = try e.fetch(actual, .{ .page = page, .context = s, .notify = answerRequest }, false);
}

pub fn mayReadAs(e: *Engine, page: *const Page, r: *const Resource) Allocator.Error!bool {
    const a = e.scratch.allocator();
    const own = try url_parser.parse(a, page.ownUrl(), null) orelse return false;
    return e.mayRead(try own.origin(a), .cors, .same_origin, r, r.response orelse return false);
}

pub fn mayRead(e: *Engine, origin: []const u8, mode: net.Mode, credentials: net.Credentials, r: ?*const Resource, response: net.Response) Allocator.Error!bool {
    if (r) |x| if (x.from_worker) return !x.is_opaque;
    if (!std.ascii.startsWithIgnoreCase(response.url, "http")) return true;
    const a = e.scratch.allocator();
    if (try url_parser.parse(a, response.url, null)) |from| if (std.mem.eql(u8, try from.origin(a), origin)) return true;
    if (mode == .navigate) return false;
    var allows_origin = false;
    var allows_everyone = false;
    var allows_credentials = false;
    var lines = std.mem.splitSequence(u8, response.headers, "\r\n");
    while (lines.next()) |line| {
        const name, const text = std.mem.cutScalar(u8, line, ':') orelse continue;
        const value = std.mem.trim(u8, text, " ");
        if (std.ascii.eqlIgnoreCase(name, "access-control-allow-origin")) {
            allows_origin = std.mem.eql(u8, value, origin);
            allows_everyone = std.mem.eql(u8, value, "*");
        } else if (std.ascii.eqlIgnoreCase(name, "access-control-allow-credentials")) {
            allows_credentials = std.mem.eql(u8, value, "true");
        }
    }
    return if (credentials == .include) allows_origin and allows_credentials else allows_origin or allows_everyone;
}

fn answerRequest(context: *anyopaque, r: *Resource) Error!void {
    const s: *ScriptRequest = @ptrCast(@alignCast(context));
    const e = s.engine;
    const vm = e.vm;
    const f = s.callback;
    const readable = if (r.response) |response| try e.mayRead(s.origin, s.mode, s.credentials, r, response) else false;
    const hidden: i32 = if (readable) 0 else switch (s.mode) {
        .no_cors => 1,
        .navigate => 2,
        else => 0,
    };
    s.destroy();
    if (r.response == null or (!readable and hidden == 0)) {
        _ = try e.callback(f, .undefined, &.{.object(try vm.newArray(&.{.false}))});
        return;
    }
    const response = r.response.?;
    const array = try js.typed_array.newArray(vm, .uint8, response.body.len);
    @memcpy(js.typed_array.bytesOf(.object(array)).?[0..response.body.len], response.body);
    const result = try vm.newArray(&.{ .true, .int(response.status), try vm.newString(response.url), try vm.newString(response.headers), try vm.newString(response.content_type), .object(array), .int(hidden) });
    _ = try e.callback(f, .undefined, &.{.object(result)});
}

pub fn registerBlob(e: *Engine, bytes: []const u8, content_type: []const u8, page_url: []const u8) Error![]const u8 {
    const a = e.scratch.allocator();
    const origin = if (try url_parser.parse(a, page_url, null)) |u| try u.origin(a) else "null";
    return e.threads.shared.addBlob(a, e, origin, bytes, content_type);
}

pub fn storage(e: *Engine, vm: *Vm, key: []const u8) Error!Value {
    if (e.storages.get(key)) |v| return v;
    const v: Value = .object(try @import("../js/collections.zig").newMapObject(vm, .map, vm.realm.get(.map_prototype)));
    const a = e.permanent.allocator();
    try e.storages.put(a, try a.dupe(u8, key), v);
    return v;
}

pub fn reap(e: *Engine) void {
    while (e.ending.pop()) |page| page.detach();
    for (e.dead.items) |page| {
        e.forget(page);
        for (e.pages.items, 0..) |p, i| if (p == page) {
            _ = e.pages.swapRemove(i);
            break;
        };
        page.deinit();
    }
    e.dead.clearRetainingCapacity();
}

pub fn turn(e: *Engine) Error!void {
    e.vm.enterNative();
    e.reap();
    try e.finishLoads();
    try sockets.update(e);
    contexts.update(e);
    try threading.update(e);
    const start = e.now();
    var budget = e.tasks.items.len;
    while (budget > 0 and e.tasks.items.len > 0 and e.now() - start < 8) : (budget -= 1) {
        const t = e.tasks.orderedRemove(0);
        try e.runTask(t);
    }
    try e.runTimers();
    try media.update(e);
    if (e.top) |page| if (e.stage.hasNews(e.now())) {
        page.has_new_frame = true;
    };
    try e.data.turn(e);
    if (e.rejections.items.len > 0) if (e.top orelse if (e.pages.items.len > 0) e.pages.items[0] else null) |page| {
        e.enter(page);
        try e.checkpoint();
    };
    if (e.wantsFrame() and e.now() >= e.next_frame) try e.frame();
}

pub fn enter(e: *Engine, page: *Page) void {
    if (e.vm.depth == 0) _ = e.scratch.reset(.{ .retain_with_limit = 1 << 20 });
    e.vm.realm = page.realm;
}

fn runTask(e: *Engine, t: Task) Error!void {
    e.nesting = 0;
    if (t.page) |p| {
        if (p.is_ending) {
            if (t.work == .notify) t.work.notify.resource.release();
            return;
        }
        e.enter(p);
    }
    switch (t.work) {
        .callback => |c| _ = try e.callback(c.function, .undefined, if (c.argument == .empty) &.{} else &.{c.argument}),
        .notify => |n| {
            defer n.resource.release();
            try n.waiter.notify(n.waiter.context, n.resource);
        },
        .run => |f| try f(t.page.?),
        .intercept => |id| try workers.deliver(e, t.page.?, id),
    }
    try e.checkpoint();
}

fn dueAt(t: *const Timer) f64 {
    return if (contexts.isThrottled(t.page)) @ceil(t.at / 1000) * 1000 else t.at;
}

fn earliest(e: *const Engine) ?struct { usize, f64 } {
    var best: ?struct { usize, f64 } = null;
    for (e.timers.items, 0..) |*t, i| {
        const at = dueAt(t);
        if (best) |x| if (at > x[1] or (at == x[1] and t.at >= e.timers.items[x[0]].at)) continue;
        best = .{ i, at };
    }
    return best;
}

fn runTimers(e: *Engine) Error!void {
    const limit = e.now();
    const last = e.next_timer;
    var count: usize = 0;
    while (count < 200) : (count += 1) {
        const i, const due = e.earliest() orelse return;
        const t = e.timers.items[i];
        if (due > limit or t.id >= last) return;
        e.enter(t.page);
        e.nesting = t.nesting;
        defer e.nesting = 0;
        if (t.repeat) {
            const wait = if (t.nesting >= 5) @max(4, t.delay) else @max(1, t.delay);
            const slot = &e.timers.items[i];
            slot.at = (if (due > t.at and limit - due < 500) due else @max(limit, t.at)) + wait;
            slot.nesting += 1;
        } else _ = e.timers.orderedRemove(i);
        if (t.page.is_ending) continue;
        const args: []const Value = if (t.args.isObject()) blk: {
            const o = t.args.asObject();
            const n: usize = @intCast(try e.vm.lengthOf(o));
            const list = try e.scratch.allocator().alloc(Value, n);
            for (list, 0..) |*v, at| v.* = try e.vm.get(t.args, .int(@intCast(at)));
            break :blk list;
        } else &.{};
        _ = try e.callback(t.callback, .object(t.page.window.?), args);
        if (e.tasks.items.len > 0 and e.now() - limit > 8) return;
    }
}

pub fn wantsFrame(e: *const Engine) bool {
    for (e.pages.items) |p| if (!p.detached and p.wantsFrame()) return true;
    return false;
}

fn frame(e: *Engine) Error!void {
    const at = e.now();
    e.frames += 1;
    e.next_frame = @max(e.next_frame + 1000.0 / 60.0, at + 2);
    const list = try e.gpa.dupe(*Page, e.pages.items);
    defer e.gpa.free(list);
    for (list) |p| {
        if (p.detached or contexts.isHidden(p)) continue;
        e.enter(p);
        try p.runFrameCallbacks();
    }
    for (list) |p| {
        if (p.detached) continue;
        e.enter(p);
        if (contexts.isHidden(p)) try p.updateTitle() else try p.updateRendering();
    }
}

/// Collects garbage while nothing else is due, so that it seldom has to happen in the middle of a script.
pub fn tidy(e: *Engine) void {
    const vm = e.vm;
    if (!vm.heap.wantsCollection() or vm.depth != 0) return;
    if (e.timeout()) |t| if (t < 1) return;
    vm.enterNative();
    vm.collect();
}

pub fn timeout(e: *const Engine) ?f64 {
    if (e.tasks.items.len > 0 or e.dead.items.len > 0 or e.ending.items.len > 0 or e.rejections.items.len > 0 or e.data.hasChanges() or !e.threads.mailbox.isEmpty()) return 0;
    var at: ?f64 = null;
    if (e.earliest()) |x| at = x[1];
    if (e.wantsFrame()) at = @min(at orelse e.next_frame, e.next_frame);
    if (media.nextUpdate(e)) |t| at = @min(at orelse t, t);
    if (e.stage.next()) |t| at = @min(at orelse t, t);
    if (sockets.nextUpdate(e)) |t| at = @min(at orelse t, t);
    return @max(0, (at orelse return null) - e.now());
}

pub fn open(e: *Engine, url: []const u8, viewport: css.Viewport) Error!*Page {
    const page = try e.prepare(.{ .url = url }, viewport);
    e.show(page);
    return page;
}

pub fn prepare(e: *Engine, to: Destination, viewport: css.Viewport) Error!*Page {
    e.vm.enterNative();
    const page = try Page.create(e, null, null, viewport);
    try page.open(to);
    return page;
}

pub fn show(e: *Engine, page: *Page) void {
    if (e.top) |old| old.detach();
    e.top = page;
}
