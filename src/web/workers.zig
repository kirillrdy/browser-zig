const std = @import("std");
const Allocator = std.mem.Allocator;
const net = @import("../net.zig");
const Connection = @import("../net/Connection.zig");
const Page = @import("../Page.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const Engine = @import("Engine.zig");
const loading = @import("loading.zig");
const site_data = @import("site_data.zig");
const serialize = @import("serialize.zig");
const url_parser = @import("url.zig");
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;

pub const Active = struct { scope: []const u8, page: *Page };
pub const Intercept = struct { id: u32, resource: *Engine.Resource, worker: *Page };

fn isNavigation(q: net.Request) bool {
    return q.is_navigation or q.mode == .navigate;
}

pub fn isRemote(url: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(url, "http:") or std.ascii.startsWithIgnoreCase(url, "https:");
}

pub fn isTrusted(a: Allocator, url: []const u8) Allocator.Error!bool {
    const u = try url_parser.parse(a, url, null) orelse return false;
    if (std.mem.eql(u8, u.scheme, "https:")) return true;
    if (!std.mem.eql(u8, u.scheme, "http:")) return false;
    return Connection.isLoopback(u.host);
}

pub fn match(e: *const Engine, url: []const u8) ?*Page {
    const clean, _ = net.splitFragment(url);
    var best: ?Active = null;
    for (e.active.items) |w| {
        if (std.mem.startsWith(u8, clean, w.scope) and (best == null or w.scope.len > best.?.scope.len)) best = w;
    }
    return if (best) |w| w.page else null;
}

pub fn handlerFor(e: *Engine, options: net.Request, page: *const Page) Allocator.Error!?*Page {
    if ((page.is_worker and page.owner == null) or !isRemote(options.url)) return null;
    if (page.bypasses_cache and page.loader.phase != .complete) return null;
    if (isNavigation(options)) try restore(e, options.url);
    const worker = (if (isNavigation(options)) match(e, options.url) else page.controller) orelse return null;
    if (worker.is_ending) return null;
    if (worker.is_starting) return worker;
    const kind: Value = .string(try e.vm.intern("fetch"));
    for (worker.listeners.items.items) |l| if (l.type == kind) return worker;
    return null;
}

fn restore(e: *Engine, url: []const u8) Allocator.Error!void {
    const a = e.scratch.allocator();
    if (!try isTrusted(a, url)) return;
    const origin = try site_data.originOf(a, url);
    if (!try e.data.isFirstUse(origin)) return;
    const store = &e.data.store;
    const log = try store.logOf(try store.siteOf(origin, false), "workers");
    for (try store.keys(log, a, site_data.registration_prefix)) |key| {
        const parts = try serialize.plainKeys(a, key) orelse continue;
        if (parts.len != 3 or !std.mem.startsWith(u8, parts[1], origin) or !std.mem.startsWith(u8, parts[2], origin)) continue;
        revive(e, parts[1], parts[2]) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
}

fn revive(e: *Engine, scope: []const u8, url: []const u8) Error!void {
    const page = try Page.createWorker(e, url, null);
    page.is_starting = true;
    const kept = try e.gpa.dupe(u8, scope);
    e.active.append(e.gpa, .{ .scope = kept, .page = page }) catch |err| {
        e.gpa.free(kept);
        return err;
    };
    _ = try e.callback(try e.vm.getNamed(page.prelude, "revive"), .undefined, &.{try b.text(e.vm, scope)});
}

pub fn send(e: *Engine, page: *Page, name: []const u8, argument: Value) Error!void {
    if (page.detached or !page.prelude.isObject()) return;
    try e.queueCallback(page, try e.vm.getNamed(page.prelude, name), argument);
}

pub fn intercept(e: *Engine, worker: *Page, r: *Engine.Resource) Allocator.Error!void {
    r.refs += 1;
    e.next_intercept += 1;
    try e.intercepted.append(e.gpa, .{ .id = e.next_intercept, .resource = r, .worker = worker });
    try e.tasks.append(e.gpa, .{ .page = worker, .work = .{ .intercept = e.next_intercept } });
}

fn take(e: *Engine, id: u32) ?Intercept {
    for (e.intercepted.items, 0..) |x, i| if (x.id == id) return e.intercepted.orderedRemove(i);
    return null;
}

pub fn deliver(e: *Engine, worker: *Page, id: u32) Error!void {
    const r = for (e.intercepted.items) |x| {
        if (x.id == id) break x.resource;
    } else return;
    const vm = e.vm;
    const q = r.request;
    const headers = try vm.newArray(&.{});
    for (q.headers) |h| try headers.push(&vm.heap, .object(try vm.newArray(&.{ try b.text(vm, h.name), try b.text(vm, h.value) })));
    const body: Value = if (q.body) |bytes| blk: {
        const array = try js.typed_array.newArray(vm, .uint8, bytes.len);
        @memcpy(js.typed_array.bytesOf(.object(array)).?[0..bytes.len], bytes);
        break :blk .object(array);
    } else .null;
    const client: Value = if (r.client) |c| .int(@intCast(c)) else .int(0);
    _ = try e.callback(try vm.getNamed(worker.prelude, "handleFetch"), .undefined, &.{.object(try vm.newArray(&.{
        .int(@intCast(id)),
        try b.text(vm, q.url),
        try b.text(vm, q.method),
        .object(headers),
        body,
        try b.text(vm, switch (q.mode) {
            .navigate => "navigate",
            .cors => "cors",
            .no_cors => "no-cors",
            .same_origin => "same-origin",
        }),
        try b.text(vm, if (q.destination == .empty) "" else @tagName(q.destination)),
        try b.text(vm, switch (q.credentials) {
            .include => "include",
            .same_origin => "same-origin",
            .omit => "omit",
        }),
        if (isNavigation(q)) .int(0) else client,
        if (q.is_navigation and q.destination == .document) client else .int(0),
        try b.text(vm, net.acceptOf(q.destination)),
        try b.text(vm, switch (q.cache) {
            .no_store => "no-store",
            .no_cache => "no-cache",
            .force_cache => "force-cache",
            .only_if_cached => "only-if-cached",
            inline else => |t| @tagName(t),
        }),
    }))});
}

pub fn forget(e: *Engine, page: *Page) Allocator.Error!void {
    var i: usize = 0;
    while (i < e.active.items.len) {
        if (e.active.items[i].page == page) e.gpa.free(e.active.orderedRemove(i).scope) else i += 1;
    }
    if (!page.is_worker) return;
    for (e.pages.items) |p| if (p.controller == page) {
        p.controller = null;
    };
    i = 0;
    while (i < e.intercepted.items.len) {
        if (e.intercepted.items[i].worker != page) {
            i += 1;
            continue;
        }
        const r = e.intercepted.orderedRemove(i).resource;
        try e.download(r);
        r.release();
    }
}

fn answer(vm: *Vm, c: *const Call) Error!Value {
    const e = b.engineOf(vm);
    const x = take(e, try vm.toUint32(c.arg(0))) orelse return .undefined;
    const r = x.resource;
    defer r.release();
    const result = c.arg(1);
    if (result == .null) {
        try e.download(r);
        return .undefined;
    }
    if (result.isObject()) try accept(vm, r, result, c.arg(2) == .true) else r.failure = error.RefusedByWorker;
    if (r.response == null and r.failure == null) try e.download(r) else try e.complete(r);
    return .undefined;
}

fn accept(vm: *Vm, r: *Engine.Resource, result: Value, is_hidden: bool) Error!void {
    const a = r.arena.allocator();
    const own = r.request.url;
    const status = try vm.toUint32(try vm.get(result, .int(1)));
    const given = try a.dupe(u8, try b.string(vm, try vm.get(result, .int(2))));
    const headers = try a.dupe(u8, try b.string(vm, try vm.get(result, .int(3))));
    const kind = if (is_hidden) try vm.toUint32(try vm.get(result, .int(6))) else 0;
    const url = if (given.len == 0) own else given;
    const is_redirect = status >= 301 and status <= 308 and status != 304 and status != 305 and status != 306;
    if (is_redirect and kind == 0) if (net.headerOf(headers, "location")) |to| {
        const next = try url_parser.parse(a, to, url) orelse {
            r.failure = error.InvalidUrl;
            return;
        };
        const address = try next.format(a);
        if (!isRemote(address) or (r.request.mode == .same_origin and !try isSameOrigin(a, address, own))) {
            r.failure = error.RefusedByWorker;
            return;
        }
        r.request.url = address;
        r.request.method = "GET";
        r.request.body = null;
        return;
    };
    const refused = switch (kind) {
        0 => false,
        1 => r.request.mode != .no_cors,
        else => !isNavigation(r.request),
    };
    if (refused or status < 200 or status > 599) {
        r.failure = error.RefusedByWorker;
        return;
    }
    r.response = .{
        .url = if (isNavigation(r.request) and kind == 0) own else url,
        .status = @intCast(status),
        .headers = headers,
        .content_type = try a.dupe(u8, try b.string(vm, try vm.get(result, .int(4)))),
        .body = try a.dupe(u8, js.typed_array.bytesOf(try vm.get(result, .int(5))) orelse ""),
    };
    r.from_worker = true;
    r.is_opaque = kind == 1;
}

pub fn isSameOrigin(a: Allocator, one: []const u8, other: []const u8) Allocator.Error!bool {
    const x = try url_parser.parse(a, one, null) orelse return false;
    const y = try url_parser.parse(a, other, null) orelse return false;
    return std.mem.eql(u8, try x.origin(a), try y.origin(a));
}

pub fn located(page: *Page) Error!void {
    const e = page.engine;
    if (std.mem.startsWith(u8, page.url, "about:")) {
        if (page.parent) |p| page.controller = p.controller;
        return;
    }
    const vm = e.vm;
    if (!try isTrusted(e.scratch.allocator(), page.url)) {
        _ = try vm.call(try vm.getNamed(page.prelude, "hideWorkers"), .undefined, &.{});
        return;
    }
    try restore(e, page.url);
    page.controller = if (page.bypasses_cache) null else match(e, page.url);
    if (page.controller) |w| try send(e, w, "visited", .empty);
}

pub fn left(page: *Page) Error!void {
    const w = page.controller orelse return;
    page.controller = null;
    try send(page.engine, w, "released", .empty);
}

pub fn end(owner: *Page) Allocator.Error!void {
    const e = owner.engine;
    for (e.pages.items) |p| if (p.owner == owner) {
        p.owner = null;
        if (p.detached or p.is_ending) continue;
        p.is_ending = true;
        try e.ending.append(e.gpa, p);
    };
}

pub fn failed(page: *Page, message: []const u8) Error!void {
    const owner = page.owner orelse return;
    const vm = page.engine.vm;
    try send(page.engine, owner, "workerFailed", .object(try vm.newArray(&.{ .int(@intCast(page.id)), try b.text(vm, message), try b.text(vm, page.url) })));
}

fn pageAt(vm: *Vm, c: *const Call, i: usize) Error!?*Page {
    const id = try vm.toUint32(c.arg(i));
    for (b.engineOf(vm).pages.items) |p| if (p.id == id and !p.detached) return p;
    return null;
}

fn pageId(vm: *Vm, _: *const Call) Error!Value {
    return .int(@intCast(b.pageOf(vm).id));
}

fn ownerId(vm: *Vm, _: *const Call) Error!Value {
    return .int(if (b.pageOf(vm).owner) |o| @intCast(o.id) else 0);
}

fn controller(vm: *Vm, _: *const Call) Error!Value {
    return .int(if (b.pageOf(vm).controller) |w| @intCast(w.id) else 0);
}

fn setController(vm: *Vm, c: *const Call) Error!Value {
    const page = try pageAt(vm, c, 0) orelse return .undefined;
    const worker = try pageAt(vm, c, 1) orelse return .undefined;
    const old = page.controller;
    if (old == worker) return .undefined;
    page.controller = worker;
    if (old) |w| try send(page.engine, w, "released", .empty);
    try send(page.engine, page, "controllerChanged", .empty);
    return .undefined;
}

fn spawn(vm: *Vm, c: *const Call) Error!Value {
    const e = b.engineOf(vm);
    const url = try b.string(vm, c.arg(0));
    const owner = if (c.arg(2) == .true) b.pageOf(vm) else null;
    if (owner) |o| if (o.detached or !net.mayAccess(o.ownUrl(), url)) return .int(0);
    const page = try Page.createWorker(e, url, owner);
    try send(e, page, "boot", c.arg(1));
    return .int(@intCast(page.id));
}

fn sendTo(vm: *Vm, c: *const Call) Error!Value {
    const page = try pageAt(vm, c, 0) orelse return .false;
    try send(page.engine, page, try b.string(vm, c.arg(1)), c.arg(2));
    return .true;
}

fn terminate(vm: *Vm, c: *const Call) Error!Value {
    const page = try pageAt(vm, c, 0) orelse return .undefined;
    if (!page.is_worker or page.is_ending) return .undefined;
    page.is_ending = true;
    const e = page.engine;
    try e.ending.append(e.gpa, page);
    return .undefined;
}

fn activate(vm: *Vm, c: *const Call) Error!Value {
    const e = b.engineOf(vm);
    const scope = try b.string(vm, c.arg(0));
    for (e.active.items, 0..) |w, i| if (std.mem.eql(u8, w.scope, scope)) {
        e.gpa.free(e.active.orderedRemove(i).scope);
        break;
    };
    if (try pageAt(vm, c, 1)) |page| {
        const kept = try e.gpa.dupe(u8, scope);
        errdefer e.gpa.free(kept);
        try e.active.append(e.gpa, .{ .scope = kept, .page = page });
    }
    return .undefined;
}

fn clients(vm: *Vm, _: *const Call) Error!Value {
    const own = b.pageOf(vm);
    const e = own.engine;
    const a = b.scratch(vm);
    const list = try vm.newArray(&.{});
    for (e.pages.items) |p| {
        if (p.detached or p.is_worker or p.loader.phase == .waiting or !isRemote(p.url) or !try isSameOrigin(a, p.url, own.url)) continue;
        try list.push(&vm.heap, .object(try vm.newArray(&.{
            .int(@intCast(p.id)),
            try b.text(vm, p.url),
            .boolean(p.parent != null),
            .int(if (p.controller) |w| @intCast(w.id) else 0),
        })));
    }
    return .object(list);
}

fn navigateClient(vm: *Vm, c: *const Call) Error!Value {
    const page = try pageAt(vm, c, 0) orelse return .false;
    try page.navigate(try b.string(vm, c.arg(1)), false);
    return .true;
}

fn runScript(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const bytes = js.typed_array.bytesOf(c.arg(0)) orelse "";
    const text = try net.decodeText(b.scratch(vm), bytes, "text/javascript; charset=utf-8");
    const code = try vm.compileScript(text, .{ .url = try page.keep(try b.string(vm, c.arg(1))) });
    return vm.runCode(code, page.realm.this);
}

fn importModule(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const url = try b.string(vm, c.arg(0));
    return loading.importModule(page, page.base_url, url);
}

fn keepSource(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const names = try b.string(vm, c.arg(0));
    const bytes = js.typed_array.bytesOf(c.arg(1)) orelse return .undefined;
    const split = std.mem.findScalar(u8, names, ' ') orelse names.len;
    const url = try page.keep(names[0..split]);
    const landed = if (split < names.len) try page.keep(names[split + 1 ..]) else url;
    try page.sources.put(page.arena.allocator(), url, .{ .url = landed, .body = try page.keep(bytes), .content_type = "text/javascript; charset=utf-8", .status = 200 });
    return .undefined;
}

fn moduleSources(vm: *Vm, _: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const list = try vm.newArray(&.{});
    for (page.loader.held.items) |r| {
        if (r.request.destination != .script or !r.ok()) continue;
        const asked = r.request.url;
        const landed = r.response.?.url;
        const name = if (std.mem.eql(u8, asked, landed)) asked else try std.fmt.allocPrint(b.scratch(vm), "{s} {s}", .{ asked, landed });
        const array = try js.typed_array.newArray(vm, .uint8, r.body().len);
        try list.push(&vm.heap, try b.text(vm, name));
        try list.push(&vm.heap, .object(array));
        @memcpy(js.typed_array.bytesOf(.object(array)).?[0..r.body().len], r.body());
    }
    return .object(list);
}

fn evaluated(vm: *Vm, _: *const Call) Error!Value {
    b.pageOf(vm).is_starting = false;
    return .undefined;
}

fn report(vm: *Vm, c: *const Call) Error!Value {
    try b.engineOf(vm).report(c.arg(0));
    return .undefined;
}

fn vault(vm: *Vm, c: *const Call) Error!Value {
    const e = b.engineOf(vm);
    if (e.vault == .undefined) e.vault = try vm.call(c.arg(0), .undefined, &.{});
    return e.vault;
}

fn sameBytes(_: *Vm, c: *const Call) Error!Value {
    const one = js.typed_array.bytesOf(c.arg(0)) orelse return .false;
    const other = js.typed_array.bytesOf(c.arg(1)) orelse return .false;
    return .boolean(std.mem.eql(u8, one, other));
}

fn fetchNow(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const e = page.engine;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const url = try b.string(vm, c.arg(0));
    if (e.blobs.get(url)) |blob| return bytesAndType(vm, blob.bytes, blob.content_type);
    if (std.ascii.startsWithIgnoreCase(url, "blob:") or !net.mayAccess(page.ownUrl(), url)) return .null;
    var request: net.Request = .{ .url = url, .initiator = page.ownUrl(), .is_third_party = try page.isThirdParty(), .destination = .script };
    request.partition = try Engine.partitionOf(arena.allocator(), page, request);
    if (c.args.len > 1) request.cache = std.meta.stringToEnum(net.Cache.Mode, try underscored(vm, c.arg(1))) orelse .default;
    const response = net.send(arena.allocator(), e.client, &e.cookies, request) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .null,
    };
    if (isRemote(url) and (response.status < 200 or response.status > 299)) return .null;
    return bytesAndType(vm, response.body, response.content_type);
}

pub fn underscored(vm: *Vm, v: Value) Error![]const u8 {
    const text = try b.scratch(vm).dupe(u8, try b.string(vm, v));
    std.mem.replaceScalar(u8, text, '-', '_');
    return text;
}

fn bytesAndType(vm: *Vm, bytes: []const u8, content_type: []const u8) Error!Value {
    const array = try js.typed_array.newArray(vm, .uint8, bytes.len);
    @memcpy(js.typed_array.bytesOf(.object(array)).?[0..bytes.len], bytes);
    return .object(try vm.newArray(&.{ .object(array), try b.text(vm, content_type) }));
}

pub const functions = [_]@import("window.zig").NativeEntry{
    .{ "pageId", .{}, pageId },
    .{ "controller", .{}, controller },
    .{ "ownerId", .{}, ownerId },
    .{ "setController", .{}, setController },
    .{ "spawn", .{}, spawn },
    .{ "send", .{}, sendTo },
    .{ "terminate", .{}, terminate },
    .{ "activate", .{}, activate },
    .{ "clients", .{}, clients },
    .{ "navigateClient", .{}, navigateClient },
    .{ "runScript", .{}, runScript },
    .{ "importModule", .{}, importModule },
    .{ "keepSource", .{}, keepSource },
    .{ "moduleSources", .{}, moduleSources },
    .{ "evaluated", .{}, evaluated },
    .{ "fetchNow", .{}, fetchNow },
    .{ "vault", .{}, vault },
    .{ "report", .{}, report },
    .{ "sameBytes", .{}, sameBytes },
    .{ "answer", .{}, answer },
};
