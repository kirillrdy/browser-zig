const std = @import("std");
const Wake = @import("../platform.zig").Wake;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Connection = @import("Connection.zig");
const Cookies = @import("../Cookies.zig");
const Pool = @import("Pool.zig");
const Inbox = @import("inbox.zig").Inbox;
const net = @import("../net.zig");

const EventStream = @This();

const max_size = 32 << 20;

pub const Event = union(enum) {
    opened: struct { url: []const u8, status: u16, content_type: []const u8, headers: []const u8 },
    message: struct { kind: []const u8, data: []const u8, id: []const u8, has_data: bool },
    retry: u32,

    pub fn deinit(x: *Event, gpa: Allocator) void {
        switch (x.*) {
            .opened => |o| for ([_][]const u8{ o.url, o.content_type, o.headers }) |s| gpa.free(s),
            .message => |m| for ([_][]const u8{ m.kind, m.data, m.id }) |s| gpa.free(s),
            .retry => {},
        }
    }

    pub fn size(x: *const Event) usize {
        return switch (x.*) {
            .message => |m| m.kind.len + m.data.len + m.id.len,
            else => 0,
        };
    }
};

arena: std.heap.ArenaAllocator,
pool: *Pool,
cookies: ?*Cookies,
request: net.Request,
last_id: []const u8,
inbox: Inbox(Event),
running: ?Io.Future(void) = null,

pub fn create(pool: *Pool, cookies: ?*Cookies, wake: ?Wake, request: net.Request, last_id: []const u8) Allocator.Error!*EventStream {
    const s = try pool.gpa.create(EventStream);
    s.* = .{
        .arena = .init(pool.gpa),
        .pool = pool,
        .cookies = cookies,
        .request = request,
        .last_id = undefined,
        .inbox = .{ .gpa = pool.gpa, .io = pool.io, .wake = wake },
    };
    errdefer s.destroy();
    const a = s.arena.allocator();
    s.last_id = try a.dupe(u8, last_id);
    s.request.url = try a.dupe(u8, request.url);
    if (request.initiator) |i| s.request.initiator = try a.dupe(u8, i);
    const headers = try a.alloc(std.http.Header, if (last_id.len > 0) 3 else 2);
    headers[0] = .{ .name = "accept", .value = "text/event-stream" };
    headers[1] = .{ .name = "cache-control", .value = "no-cache" };
    if (last_id.len > 0) headers[2] = .{ .name = "last-event-id", .value = s.last_id };
    s.request.headers = headers;
    return s;
}

pub fn destroy(s: *EventStream) void {
    const gpa = s.pool.gpa;
    std.debug.assert(s.running == null);
    s.inbox.deinit();
    s.arena.deinit();
    gpa.destroy(s);
}

pub fn start(s: *EventStream) Io.ConcurrentError!void {
    s.running = try s.pool.io.concurrent(run, .{s});
}

pub fn cancel(s: *EventStream) void {
    s.inbox.abandon();
    if (s.running) |*f| f.cancel(s.pool.io);
    s.running = null;
}

fn run(s: *EventStream) void {
    defer s.inbox.finish();
    s.follow() catch {};
}

fn follow(s: *EventStream) !void {
    var connection: ?*Connection = null;
    defer if (connection) |c| c.close();
    s.request.stream = &connection;
    const response = try net.send(s.arena.allocator(), s.pool, s.cookies, s.request);
    try s.inbox.push(try opened(s.inbox.gpa, &response));
    if (response.status != 200 and response.status != 0) return;
    var parser: Parser = .{ .gpa = s.inbox.gpa, .inbox = &s.inbox };
    defer parser.deinit();
    try parser.last_id.appendSlice(parser.gpa, s.last_id);
    const c = connection orelse return parser.feed(response.body);
    var buffer: [16 << 10]u8 = undefined;
    while (true) {
        var into: [1][]u8 = .{&buffer};
        const n = try c.body.readVec(&into);
        try parser.feed(buffer[0..n]);
    }
}

fn opened(gpa: Allocator, response: *const net.Response) Allocator.Error!Event {
    const url = try gpa.dupe(u8, response.url);
    errdefer gpa.free(url);
    const content_type = try gpa.dupe(u8, response.content_type);
    errdefer gpa.free(content_type);
    return .{ .opened = .{ .url = url, .status = response.status, .content_type = content_type, .headers = try gpa.dupe(u8, response.headers) } };
}

const Parser = struct {
    gpa: Allocator,
    inbox: *Inbox(Event),
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    kind: std.ArrayList(u8) = .empty,
    last_id: std.ArrayList(u8) = .empty,
    is_first: bool = true,
    has_new_id: bool = false,
    skips_newline: bool = false,

    fn deinit(p: *Parser) void {
        for ([_]*std.ArrayList(u8){ &p.line, &p.data, &p.kind, &p.last_id }) |l| l.deinit(p.gpa);
    }

    fn feed(p: *Parser, bytes: []const u8) !void {
        var rest = bytes;
        if (p.skips_newline and rest.len > 0) {
            p.skips_newline = false;
            if (rest[0] == '\n') rest = rest[1..];
        }
        while (std.mem.findAny(u8, rest, "\r\n")) |end| {
            try p.extend(rest[0..end]);
            try p.endLine();
            const is_pair = rest[end] == '\r' and end + 1 < rest.len and rest[end + 1] == '\n';
            p.skips_newline = rest[end] == '\r' and end + 1 == rest.len;
            rest = rest[end + 1 + @as(usize, @intFromBool(is_pair)) ..];
        }
        try p.extend(rest);
    }

    fn extend(p: *Parser, bytes: []const u8) !void {
        if (p.line.items.len + p.data.items.len + bytes.len > max_size) return error.TooLong;
        try p.line.appendSlice(p.gpa, bytes);
    }

    fn endLine(p: *Parser) !void {
        defer p.line.clearRetainingCapacity();
        const line = if (p.is_first) std.mem.cutPrefix(u8, p.line.items, "\xEF\xBB\xBF") orelse p.line.items else p.line.items;
        p.is_first = false;
        if (line.len == 0) return p.dispatch();
        const name, const text = std.mem.cutScalar(u8, line, ':') orelse .{ line, "" };
        const value = std.mem.cutPrefix(u8, text, " ") orelse text;
        if (std.mem.eql(u8, name, "data")) {
            try p.data.appendSlice(p.gpa, value);
            try p.data.append(p.gpa, '\n');
        } else if (std.mem.eql(u8, name, "event")) {
            try replace(p.gpa, &p.kind, value);
        } else if (std.mem.eql(u8, name, "id")) {
            if (std.mem.findScalar(u8, value, 0) != null) return;
            try replace(p.gpa, &p.last_id, value);
            p.has_new_id = true;
        } else if (std.mem.eql(u8, name, "retry")) {
            for (value) |x| if (!std.ascii.isDigit(x)) return;
            if (value.len > 0) try p.inbox.push(.{ .retry = std.fmt.parseInt(u32, value, 10) catch std.math.maxInt(u32) });
        }
    }

    fn dispatch(p: *Parser) !void {
        defer p.kind.clearRetainingCapacity();
        const has_data = p.data.items.len > 0;
        if (!has_data and !p.has_new_id) return;
        p.has_new_id = false;
        const event = try message(p.gpa, p.kind.items, p.data.items[0..p.data.items.len -| 1], p.last_id.items, has_data);
        p.data.clearRetainingCapacity();
        try p.inbox.push(event);
    }
};

fn message(gpa: Allocator, kind: []const u8, data: []const u8, id: []const u8, has_data: bool) Allocator.Error!Event {
    const own_kind = try gpa.dupe(u8, kind);
    errdefer gpa.free(own_kind);
    const own_data = try gpa.dupe(u8, data);
    errdefer gpa.free(own_data);
    return .{ .message = .{ .kind = own_kind, .data = own_data, .id = try gpa.dupe(u8, id), .has_data = has_data } };
}

fn replace(gpa: Allocator, list: *std.ArrayList(u8), value: []const u8) Allocator.Error!void {
    list.clearRetainingCapacity();
    try list.appendSlice(gpa, value);
}

test "damaged event streams do no harm" {
    const gpa = std.testing.allocator;
    const sample = "\xEF\xBB\xBFdata: one\r\nid: 5\r\n\r\nevent: x\ndata\ndata:  y\r\rretry: 99999999999\nretry: 1x\n: note\n\nid\n\n";
    var prng: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const random = prng.random();
    for (0..5000) |round| {
        var inbox: Inbox(Event) = .{ .gpa = gpa, .io = std.testing.io, .wake = null };
        defer inbox.deinit();
        var p: Parser = .{ .gpa = gpa, .inbox = &inbox };
        defer p.deinit();
        var bytes = sample.*;
        if (round > 100) for (0..random.uintLessThan(usize, 5)) |_| {
            bytes[random.uintLessThan(usize, bytes.len)] = if (random.boolean()) "\r\n: \x00"[random.uintLessThan(usize, 5)] else random.int(u8);
        };
        var at: usize = 0;
        while (at < bytes.len) {
            const n = random.intRangeAtMost(usize, 1, bytes.len - at);
            try p.feed(bytes[at..][0..n]);
            at += n;
        }
        if (round > 100) continue;
        const events = inbox.events.items;
        try std.testing.expectEqual(4, events.len);
        try std.testing.expectEqualStrings("one", events[0].message.data);
        try std.testing.expectEqualStrings("5", events[1].message.id);
        try std.testing.expectEqualStrings("x", events[1].message.kind);
        try std.testing.expectEqualStrings("\n y", events[1].message.data);
        try std.testing.expectEqual(std.math.maxInt(u32), events[2].retry);
        try std.testing.expect(!events[3].message.has_data);
    }
}
