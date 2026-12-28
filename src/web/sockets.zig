const std = @import("std");
const Allocator = std.mem.Allocator;
const net = @import("../net.zig");
const Page = @import("../Page.zig");
const Cookies = @import("../Cookies.zig");
const Connection = @import("../net/Connection.zig");
const EventStream = @import("../net/EventStream.zig");
const WebSocket = @import("../net/WebSocket.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const Engine = @import("Engine.zig");
const events = @import("events.zig");
const url_parser = @import("url.zig");
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;

const max_channels = 255;
const max_everywhere = 1024;
const connect_wait_ms = 240_000;
const default_retry_ms = 3000;
const max_retry_ms = 24 * 60 * 60 * 1000;
const goodbye_ms = 500;

const bad_ports = [_]u16{
    0,    1,     7,   9,   11,  13,  15,  17,  19,  20,  21,   22,   23,   25,   37,   42,   43,   53,   69,   77,   79,   87,   95,   101,  102,  103,  104,
    109,  110,   111, 113, 115, 117, 119, 123, 135, 137, 139,  143,  161,  179,  389,  427,  465,  512,  513,  514,  515,  526,  530,  531,  532,  540,  548,
    554,  556,   563, 587, 601, 636, 989, 990, 993, 995, 1719, 1720, 1723, 2049, 3659, 4045, 4190, 5060, 5061, 6000, 6566, 6665, 6666, 6667, 6668, 6669, 6679,
    6697, 10080,
};

pub const List = struct {
    list: std.ArrayList(*Channel) = .empty,
    next_id: u32 = 1,
};

const Link = union(enum) {
    socket: struct { net: *WebSocket, events: std.ArrayList(WebSocket.Event) = .empty },
    stream: struct { net: *EventStream, events: std.ArrayList(EventStream.Event) = .empty, credentials: net.Credentials, retry_ms: f64 = default_retry_ms, is_accepted: bool = false },
};

const Channel = struct {
    id: u32,
    page: ?*Page,
    target: Value,
    receive: Value,
    arena: std.heap.ArenaAllocator,
    server: []const u8,
    origin: []const u8,
    link: Link,
    next_event: usize = 0,
    state: enum { waiting, connecting, open, over } = .waiting,
    is_aborted: bool = false,
    at: f64,
    buffered: usize = 0,

    fn isDone(c: *const Channel) bool {
        return switch (c.link) {
            inline else => |*l| l.net.running == null or l.net.inbox.done.load(.acquire),
        };
    }

    fn hasEvents(c: *const Channel) bool {
        return switch (c.link) {
            inline else => |*l| l.events.items.len > c.next_event or l.net.inbox.hasEvents(),
        };
    }

    fn cancel(c: *Channel) void {
        switch (c.link) {
            inline else => |*l| l.net.cancel(),
        }
    }

    fn abort(c: *Channel) void {
        c.is_aborted = true;
        c.cancel();
    }

    fn leave(c: *Channel) void {
        c.page = null;
        c.target = .undefined;
        c.receive = .undefined;
        if (c.state == .over) return;
        if (c.link == .socket and c.state != .waiting) c.link.socket.net.leave() else c.cancel();
    }

    fn start(c: *Channel, now: f64) void {
        c.at = now + connect_wait_ms;
        c.state = .connecting;
        switch (c.link) {
            inline else => |*l| l.net.start() catch c.abort(),
        }
    }

    fn destroy(c: *Channel, e: *Engine) void {
        const gpa = e.gpa;
        _ = e.threads.shared.sockets.fetchSub(1, .monotonic);
        c.cancel();
        switch (c.link) {
            inline else => |*l| {
                dropEvents(e.client.gpa, &l.events, c.next_event);
                l.net.destroy();
            },
        }
        c.arena.deinit();
        gpa.destroy(c);
    }

    fn deadline(c: *const Channel) ?f64 {
        if (c.state == .connecting) return c.at;
        if (c.link == .stream) return null;
        const at = c.link.socket.net.enforceDeadline() orelse return null;
        return @as(f64, @floatFromInt(at.nanoseconds)) / 1e6;
    }
};

fn dropEvents(gpa: Allocator, list: anytype, from: usize) void {
    for (list.items[from..]) |*x| x.deinit(gpa);
    list.deinit(gpa);
    list.* = .empty;
}

fn nextEvent(c: *Channel, gpa: Allocator, l: anytype) ?@typeInfo(@TypeOf(l.events.items)).pointer.child {
    if (c.next_event == l.events.items.len) {
        l.events.deinit(gpa);
        l.events = l.net.inbox.take();
        c.next_event = 0;
        if (l.events.items.len == 0) return null;
    }
    c.next_event += 1;
    return l.events.items[c.next_event - 1];
}

pub fn trace(e: *Engine, h: *js.Heap) void {
    for (e.channels.list.items) |c| h.markAll(&.{ c.target, c.receive });
}

pub fn forget(e: *Engine, page: *Page) void {
    for (e.channels.list.items) |c| if (c.page == page) c.leave();
}

pub fn deinit(e: *Engine) void {
    const list = e.channels.list.items;
    for (list) |c| if (c.page != null) c.leave();
    const end = e.now() + goodbye_ms;
    for (list) |c| while (!c.isDone() and e.now() < end) e.io.sleep(.fromMilliseconds(2), .awake) catch break;
    for (list) |c| c.destroy(e);
    e.channels.list.deinit(e.gpa);
}

fn mayStart(e: *const Engine, c: *const Channel) bool {
    if (c.link == .stream) return true;
    for (e.channels.list.items) |x| if (x.link == .socket and x.state == .connecting and std.mem.eql(u8, x.server, c.server)) return false;
    return true;
}

pub fn nextUpdate(e: *const Engine) ?f64 {
    var next: ?f64 = null;
    for (e.channels.list.items) |c| {
        const at = switch (c.state) {
            .waiting => if (c.page == null or c.is_aborted) 0 else if (mayStart(e, c)) c.at else continue,
            else => if (c.isDone() or c.hasEvents()) 0 else c.deadline() orelse continue,
        };
        next = @min(next orelse at, at);
    }
    return next;
}

pub fn update(e: *Engine) Error!void {
    const start = e.now();
    for (e.channels.list.items) |c| {
        if (c.state == .waiting and !c.is_aborted and c.page != null and c.at <= start and mayStart(e, c)) c.start(start);
        if (c.state == .connecting and c.at <= start) c.cancel();
        _ = c.deadline();
    }
    var is_busy = true;
    while (is_busy and e.now() - start < 8) {
        is_busy = false;
        var i: usize = 0;
        while (i < e.channels.list.items.len) : (i += 1) {
            const c = e.channels.list.items[i];
            if (c.link == .socket) c.buffered -= c.link.socket.net.takeSent();
            is_busy = try step(e, c) or is_busy;
        }
    }
    reap(e);
}

fn reap(e: *Engine) void {
    var i: usize = 0;
    while (i < e.channels.list.items.len) {
        const c = e.channels.list.items[i];
        const is_finished = c.state == .over or (c.page == null and c.isDone());
        if (!is_finished) {
            i += 1;
            continue;
        }
        _ = e.channels.list.orderedRemove(i);
        c.destroy(e);
    }
}

fn step(e: *Engine, c: *Channel) Error!bool {
    const page = c.page orelse return false;
    if (c.state == .waiting and !c.is_aborted or c.state == .over or page.is_ending) return false;
    e.enter(page);
    const is_done = c.isDone();
    if (!c.is_aborted) switch (c.link) {
        .socket => |*l| if (nextEvent(c, e.client.gpa, l)) |event| {
            var owned = event;
            defer owned.deinit(e.client.gpa);
            try socketEvent(e, page, c, &owned);
            try e.checkpoint();
            return true;
        },
        .stream => |*l| if (nextEvent(c, e.client.gpa, l)) |event| {
            var owned = event;
            defer owned.deinit(e.client.gpa);
            try streamEvent(e, page, c, &owned);
            try e.checkpoint();
            return true;
        },
    };
    if (!is_done) return false;
    if (c.link == .socket) try closed(e, page, c, WebSocket.code_abnormal, "", false, true) else if (c.is_aborted) try giveUp(e, page, c) else try reconnect(e, page, c);
    try e.checkpoint();
    return true;
}

fn tell(e: *Engine, c: *const Channel, what: []const u8, argument: Value) Error!Value {
    return try e.callback(c.receive, .undefined, &.{ try b.text(e.vm, what), argument }) orelse .undefined;
}

fn socketEvent(e: *Engine, page: *Page, c: *Channel, event: *const WebSocket.Event) Error!void {
    const vm = e.vm;
    switch (event.*) {
        .opened => |o| {
            c.state = .open;
            _ = try tell(e, c, "open", .object(try vm.newArray(&.{ try b.text(vm, o.protocol), try b.text(vm, o.extensions) })));
            _ = try events.fire(page, c.target, "Event", "open", .{});
        },
        .text => |bytes| if (try tell(e, c, "text", .undefined) == .true) try message(page, c, "message", try b.text(vm, bytes), ""),
        .binary => |bytes| {
            const array = try js.typed_array.newArray(vm, .uint8, bytes.len);
            if (bytes.len > 0) @memcpy(js.typed_array.bytesOf(.object(array)).?[0..bytes.len], bytes);
            const data = try tell(e, c, "binary", .object(array));
            if (data.isObject()) try message(page, c, "message", data, "");
        },
        .closing => _ = try tell(e, c, "closing", .undefined),
        .closed => |x| try closed(e, page, c, x.code, x.reason, x.is_clean, x.has_failed),
    }
}

fn message(page: *Page, c: *const Channel, kind: []const u8, data: Value, id: []const u8) Error!void {
    const vm = page.engine.vm;
    _ = try events.fire(page, c.target, "MessageEvent", kind, .{ .fields = &.{
        .{ "data", data },
        .{ "origin", try b.text(vm, c.origin) },
        .{ "lastEventId", try b.text(vm, id) },
        .{ "ports", .object(try vm.newArray(&.{})) },
    } });
}

fn closed(e: *Engine, page: *Page, c: *Channel, code: u16, reason: []const u8, is_clean: bool, has_failed: bool) Error!void {
    c.state = .over;
    c.buffered -= c.link.socket.net.takeSent();
    const target = c.target;
    _ = try tell(e, c, "closed", .double(@floatFromInt(c.buffered)));
    if (has_failed) _ = try events.fire(page, target, "Event", "error", .{});
    if (page.detached) return;
    _ = try events.fire(page, target, "CloseEvent", "close", .{ .fields = &.{
        .{ "wasClean", .boolean(is_clean) },
        .{ "code", .int(code) },
        .{ "reason", try b.text(e.vm, reason) },
    } });
}

fn streamEvent(e: *Engine, page: *Page, c: *Channel, event: *const EventStream.Event) Error!void {
    const l = &c.link.stream;
    switch (event.*) {
        .opened => |o| {
            const response: net.Response = .{ .url = o.url, .status = o.status, .content_type = o.content_type, .headers = o.headers, .body = "" };
            if (!try isEventStream(e, page, l.credentials, &response)) return giveUp(e, page, c);
            c.state = .open;
            l.is_accepted = true;
            c.origin = try originOf(c.arena.allocator(), o.url);
            _ = try tell(e, c, "open", .undefined);
            _ = try events.fire(page, c.target, "Event", "open", .{});
        },
        .message => |m| {
            if (!l.is_accepted) return;
            if (m.has_data) try message(page, c, if (m.kind.len > 0) m.kind else "message", try b.text(e.vm, m.data), m.id);
            if (c.page != null and !std.mem.eql(u8, m.id, l.net.last_id)) l.net.last_id = try c.arena.allocator().dupe(u8, m.id);
        },
        .retry => |ms| l.retry_ms = @min(@as(f64, @floatFromInt(ms)), max_retry_ms),
    }
}

fn isEventStream(e: *Engine, page: *const Page, credentials: net.Credentials, response: *const net.Response) Error!bool {
    if (response.status != 200 and response.status != 0) return false;
    const kind = response.content_type[0 .. std.mem.findScalar(u8, response.content_type, ';') orelse response.content_type.len];
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, kind, " \t"), "text/event-stream")) return false;
    return e.mayRead(try originOf(e.scratch.allocator(), page.ownUrl()), .cors, credentials, null, response.*);
}

fn giveUp(e: *Engine, page: *Page, c: *Channel) Error!void {
    c.state = .over;
    c.cancel();
    const target = c.target;
    _ = try tell(e, c, "closed", .undefined);
    _ = try events.fire(page, target, "Event", "error", .{});
}

fn reconnect(e: *Engine, page: *Page, c: *Channel) Error!void {
    const l = &c.link.stream;
    c.cancel();
    const next = try EventStream.create(e.client, e.jar(), e.wake, l.net.request, l.net.last_id);
    l.net.destroy();
    l.net = next;
    l.is_accepted = false;
    c.is_aborted = false;
    c.state = .waiting;
    c.at = e.now() + l.retry_ms;
    _ = try tell(e, c, "waiting", .undefined);
    _ = try events.fire(page, c.target, "Event", "error", .{});
}

fn originOf(a: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const u = try url_parser.parse(a, url, null) orelse return "null";
    return u.origin(a);
}

pub fn isFromSecurePage(a: Allocator, page: *const Page) Allocator.Error!bool {
    var it: ?*const Page = page;
    while (it) |p| : (it = p.parent) {
        if (p.context) |x| if (x.is_from_secure_page) return true;
        if (std.mem.startsWith(u8, try originOf(a, p.ownUrl()), "https:")) return true;
    }
    return false;
}

fn isMixed(a: Allocator, page: *const Page, url: *const url_parser.Url) Allocator.Error!bool {
    return std.mem.eql(u8, url.scheme, "http:") and !Connection.isLoopback(url.host) and try isFromSecurePage(a, page);
}

fn isBadPort(url: *const url_parser.Url) bool {
    const port = std.fmt.parseInt(u16, url.port, 10) catch return false;
    return std.mem.findScalar(u16, &bad_ports, port) != null;
}

fn isToken(text: []const u8) bool {
    for (text) |x| switch (x) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
        else => return false,
    };
    return text.len > 0;
}

fn add(e: *Engine, page: *Page, target: Value, receive: Value, url: *const url_parser.Url, origin: []const u8, link: Link) Allocator.Error!*Channel {
    const c = try e.gpa.create(Channel);
    errdefer e.gpa.destroy(c);
    c.* = .{ .id = e.channels.next_id, .page = page, .target = target, .receive = receive, .arena = .init(e.gpa), .server = undefined, .origin = undefined, .link = link, .at = e.now() };
    errdefer c.arena.deinit();
    const a = c.arena.allocator();
    c.server = try url.origin(a);
    c.origin = try a.dupe(u8, origin);
    if (e.channels.list.items.len >= max_channels or e.threads.shared.sockets.load(.monotonic) >= max_everywhere) c.is_aborted = true;
    try e.channels.list.append(e.gpa, c);
    _ = e.threads.shared.sockets.fetchAdd(1, .monotonic);
    e.channels.next_id += 1;
    return c;
}

fn openSocket(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const e = page.engine;
    const a = b.scratch(vm);
    const text = try b.wellFormed(vm, c.arg(1));
    const prefix = "Failed to construct 'WebSocket': ";
    var url = try url_parser.parse(a, text, page.base_url) orelse return b.throwDom(vm, "SyntaxError", prefix ++ "The URL '{s}' is invalid.", .{text});
    const is_secure = std.mem.eql(u8, url.scheme, "wss:") or std.mem.eql(u8, url.scheme, "https:");
    if (!is_secure and !std.mem.eql(u8, url.scheme, "ws:") and !std.mem.eql(u8, url.scheme, "http:")) {
        return b.throwDom(vm, "SyntaxError", prefix ++ "The URL's scheme must be either 'http', 'https', 'ws', or 'wss'. '{s}' is not allowed.", .{url.scheme[0 .. url.scheme.len - 1]});
    }
    if (std.mem.findScalar(u8, text, '#')) |_| {
        return b.throwDom(vm, "SyntaxError", prefix ++ "The URL contains a fragment identifier ('{s}'). Fragment identifiers are not allowed in WebSocket URLs.", .{std.mem.cutPrefix(u8, url.fragment, "#") orelse ""});
    }
    url.scheme = if (is_secure) "wss:" else "ws:";
    const href = try url.format(a);
    const origin = try url.origin(a);
    url.scheme = if (is_secure) "https:" else "http:";
    const protocols = try protocolsFrom(vm, a, c.arg(2));
    if (try isMixed(a, page, &url)) return b.throwDom(vm, "SecurityError", prefix ++ "An insecure WebSocket connection may not be initiated from a page loaded over HTTPS.", .{});

    const own = try url_parser.parse(a, page.ownUrl(), null);
    const is_same_site = if (own) |*o| Cookies.isSameSite(o, &url) and !try page.isThirdParty() else false;
    if (page.detached) return .object(try vm.newArray(&.{ .int(0), try b.text(vm, href) }));
    const socket = try WebSocket.create(e.client, e.jar(), e.wake, .{ .url = try url.format(a), .origin = try originOf(a, page.ownUrl()), .protocols = protocols, .is_same_site = is_same_site });
    errdefer socket.destroy();
    const channel = try add(e, page, c.arg(0), c.arg(3), &url, origin, .{ .socket = .{ .net = socket } });
    if (isBadPort(&url)) channel.is_aborted = true;
    return .object(try vm.newArray(&.{ .int(@intCast(channel.id)), try b.text(vm, href) }));
}

fn protocolsFrom(vm: *Vm, a: Allocator, list: Value) Error![]const []const u8 {
    if (!list.isObject()) return &.{};
    const n: usize = @intCast(try vm.lengthOf(list.asObject()));
    var out: std.ArrayList([]const u8) = .empty;
    for (0..n) |i| try out.append(a, try b.string(vm, try vm.get(list, .int(@intCast(i)))));
    for (out.items) |p| if (!isToken(p)) return b.throwDom(vm, "SyntaxError", "Failed to construct 'WebSocket': The subprotocol '{s}' is invalid.", .{p});
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (out.items) |p| if ((try seen.getOrPut(a, p)).found_existing) return b.throwDom(vm, "SyntaxError", "Failed to construct 'WebSocket': The subprotocol '{s}' is duplicated.", .{p});
    return out.items;
}

fn openStream(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const e = page.engine;
    const a = b.scratch(vm);
    const text = try b.wellFormed(vm, c.arg(1));
    const url = try url_parser.parse(a, text, page.base_url) orelse return b.throwDom(vm, "SyntaxError", "Failed to construct 'EventSource': Cannot open an EventSource to '{s}'. The URL is invalid.", .{text});
    const href = try url.format(a);
    if (page.detached) return .object(try vm.newArray(&.{ .int(0), try b.text(vm, href) }));
    const credentials: net.Credentials = if (c.arg(2) == .true) .include else .same_origin;
    const clean, _ = net.splitFragment(href);
    const stream = try EventStream.create(e.client, e.jar(), e.wake, .{
        .url = clean,
        .initiator = page.ownUrl(),
        .is_third_party = try page.isThirdParty(),
        .mode = .cors,
        .credentials = credentials,
    }, "");
    errdefer stream.destroy();
    const channel = try add(e, page, c.arg(0), c.arg(3), &url, "", .{ .stream = .{ .net = stream, .credentials = credentials } });
    const is_known = for ([_][]const u8{ "http:", "https:", "data:", "file:" }) |x| {
        if (std.mem.eql(u8, x, url.scheme)) break true;
    } else false;
    if (!is_known or !net.mayAccess(page.ownUrl(), href) or isBadPort(&url) or try isMixed(a, page, &url)) channel.is_aborted = true;
    return .object(try vm.newArray(&.{ .int(@intCast(channel.id)), try b.text(vm, href) }));
}

fn channelAt(vm: *Vm, c: *const Call) Error!?*Channel {
    const id = try vm.toUint32(c.arg(0));
    for (b.engineOf(vm).channels.list.items) |x| if (x.id == id and x.page != null and x.state != .over) return x;
    return null;
}

fn send(vm: *Vm, c: *const Call) Error!Value {
    const channel = try channelAt(vm, c) orelse return .undefined;
    if (channel.link != .socket) return .undefined;
    const is_text = c.arg(1).isString();
    const bytes = if (is_text) try b.wellFormed(vm, c.arg(1)) else js.typed_array.bytesOf(c.arg(1)) orelse "";
    channel.buffered += bytes.len;
    if (!try channel.link.socket.net.send(is_text, bytes)) channel.abort();
    return .undefined;
}

fn close(vm: *Vm, c: *const Call) Error!Value {
    const channel = try channelAt(vm, c) orelse return .undefined;
    if (channel.link == .stream) {
        channel.leave();
        channel.state = .over;
        return .undefined;
    }
    if (channel.state != .open) {
        channel.abort();
        return .undefined;
    }
    const code: u16 = if (c.arg(1) == .undefined) WebSocket.code_none else @truncate(try vm.toUint32(c.arg(1)));
    const reason = js.typed_array.bytesOf(c.arg(2)) orelse "";
    channel.link.socket.net.close(.init(code, reason[0..@min(reason.len, 123)]));
    return .undefined;
}

fn buffered(vm: *Vm, c: *const Call) Error!Value {
    const channel = try channelAt(vm, c) orelse return .int(0);
    return .double(@floatFromInt(channel.buffered));
}

pub const functions = [_]@import("window.zig").NativeEntry{
    .{ "socketOpen", .{}, openSocket },
    .{ "socketSend", .{}, send },
    .{ "socketClose", .{}, close },
    .{ "socketBuffered", .{}, buffered },
    .{ "streamOpen", .{}, openStream },
};
