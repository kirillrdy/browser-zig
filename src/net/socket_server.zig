const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const deflate = @import("deflate.zig");

const Server = @This();

const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

gpa: Allocator,
io: Io,
root: []const u8,
server: Io.net.Server,
clients: Io.Group = .init,
accepting: ?Io.Future(void) = null,
mutex: Io.Mutex = .init,
last_buffer: [400]u8 = undefined,
last_len: usize = 0,
attempts: u32 = 0,

pub fn start(s: *Server, gpa: Allocator, io: Io, root: []const u8, listen_port: u16) !void {
    s.* = .{ .gpa = gpa, .io = io, .root = root, .server = try (try Io.net.IpAddress.parse("127.0.0.1", listen_port)).listen(io, .{ .reuse_address = true }) };
    s.accepting = try io.concurrent(accept, .{s});
}

pub fn stop(s: *Server) void {
    s.accepting.?.cancel(s.io);
    s.clients.cancel(s.io);
    s.server.deinit(s.io);
}

pub fn port(s: *const Server) u16 {
    return s.server.socket.address.getPort();
}

fn accept(s: *Server) void {
    while (true) {
        const stream = s.server.accept(s.io) catch return;
        s.clients.concurrent(s.io, serve, .{ s, stream }) catch stream.close(s.io);
    }
}

const Peer = struct {
    s: *Server,
    a: Allocator,
    in: *Io.Reader,
    out: *Io.Writer,
    path: []const u8,
    query: []const u8,
    lines: []const []const u8,

    fn header(p: *const Peer, name: []const u8) ?[]const u8 {
        for (p.lines) |line| {
            const key, const value = std.mem.cutScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(key, name)) return std.mem.trim(u8, value, " ");
        }
        return null;
    }

    fn is(p: *const Peer, path: []const u8) bool {
        return std.mem.eql(u8, p.path, path);
    }

    fn respond(p: *Peer, status: []const u8, headers: []const u8, body: []const u8) !void {
        try p.out.print("HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n{s}\r\n{s}", .{ status, body.len, headers, body });
        try p.out.flush();
    }
};

fn serve(s: *Server, stream: Io.net.Stream) Io.Cancelable!void {
    defer stream.close(s.io);
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    var in_buffer: [16 << 10]u8 = undefined;
    var out_buffer: [16 << 10]u8 = undefined;
    var in = stream.reader(s.io, &in_buffer);
    var out = stream.writer(s.io, &out_buffer);
    var p: Peer = .{ .s = s, .a = arena.allocator(), .in = &in.interface, .out = &out.interface, .path = "", .query = "", .lines = &.{} };
    handle(&p) catch {};
}

fn handle(p: *Peer) !void {
    const first = try p.a.dupe(u8, std.mem.trim(u8, try p.in.takeDelimiterInclusive('\n'), "\r\n"));
    var words = std.mem.splitScalar(u8, first, ' ');
    _ = words.next();
    const target = words.next() orelse return;
    p.path, p.query = std.mem.cutScalar(u8, target, '?') orelse .{ target, "" };
    var lines: std.ArrayList([]const u8) = .empty;
    while (true) {
        const line = std.mem.trim(u8, try p.in.takeDelimiterInclusive('\n'), "\r\n");
        if (line.len == 0) break;
        try lines.append(p.a, try p.a.dupe(u8, line));
    }
    p.lines = lines.items;
    if (p.header("sec-websocket-key")) |key| return socket(p, key);
    if (std.mem.startsWith(u8, p.path, "/events")) return events(p);
    if (p.is("/last")) {
        try p.s.mutex.lock(p.s.io);
        defer p.s.mutex.unlock(p.s.io);
        return p.respond("200 OK", "Cache-Control: no-store\r\n", p.s.last_buffer[0..p.s.last_len]);
    }
    const name = try std.mem.concat(p.a, u8, &.{ p.s.root, p.path, if (std.mem.endsWith(u8, p.path, "/")) "index.html" else "" });
    const body = Io.Dir.cwd().readFileAlloc(p.s.io, name, p.a, .limited(1 << 20)) catch return p.respond("404 Not Found", "", "");
    const kind = if (std.mem.endsWith(u8, name, ".js")) "text/javascript; charset=utf-8" else "text/html; charset=utf-8";
    const cookies = "Set-Cookie: plain=1\r\nSet-Cookie: hidden=2; HttpOnly\r\nSet-Cookie: strict=3; SameSite=Strict\r\n";
    try p.respond("200 OK", try std.fmt.allocPrint(p.a, "Content-Type: {s}\r\n{s}", .{ kind, if (std.mem.endsWith(u8, name, "/index.html")) cookies else "" }), body);
}

fn events(p: *Peer) !void {
    if (p.is("/events/status")) return p.respond("500 Broken", "Content-Type: text/event-stream\r\n", "data: x\n\n");
    if (p.is("/events/type")) return p.respond("200 OK", "Content-Type: text/plain\r\n", "data: x\n\n");
    if (p.is("/events/none")) return p.respond("204 No Content", "", "");
    if (p.is("/events/moved")) return p.respond("302 Found", "Location: /events/headers\r\n", "");
    if (p.is("/events/foreign")) return p.respond("200 OK", "Content-Type: text/event-stream\r\n", "data: private\n\n");
    if (p.is("/events/shared")) return p.respond("200 OK", "Content-Type: text/event-stream\r\nAccess-Control-Allow-Origin: *\r\n", "retry: 20\ndata: shared\n\n");
    const open_body = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n";
    if (p.is("/events/headers")) {
        try p.out.print(open_body ++ "Connection: close\r\n\r\nretry: 30\nid: last é\ndata: {s} {s} {s}\ndata: {s}\n\n", .{
            p.header("accept") orelse "", p.header("cache-control") orelse "", p.header("last-event-id") orelse "none", p.header("cookie") orelse "no cookies",
        });
        return p.out.flush();
    }
    if (p.is("/events/endless")) {
        try p.out.writeAll(open_body ++ "\r\n");
        while (true) {
            try p.out.writeAll("data: more\n\n");
            try p.out.flush();
            try p.s.io.sleep(.fromMilliseconds(1), .awake);
        }
    }
    try p.out.writeAll(open_body ++ "Transfer-Encoding: chunked\r\n\r\n");
    const parts = [_][]const u8{
        "\xEF\xBB\xBFdata: one\n\n", "data:two\r", "\ndata:  three\r\n\r\n", ": comment\n\nevent: named\ndata\n\n", "event: lost\nid: 7\n\n",
        "data: caf\xC3",             "\xA9\n\n",   "id\ndata: x\r\r",        "id: a\x00b\nfoo: bar\ndata: y\n",     "\nid: end\ndata: z\n\ndata: never",
    };
    for (parts) |x| {
        try p.out.print("{x}\r\n{s}\r\n", .{ x.len, x });
        try p.out.flush();
        try p.s.io.sleep(.fromMilliseconds(5), .awake);
    }
    try p.out.writeAll("0\r\n\r\n");
    try p.out.flush();
}

fn acceptOf(key: []const u8) [28]u8 {
    var hash: std.crypto.hash.Sha1 = .init(.{});
    hash.update(key);
    hash.update(guid);
    var digest: [20]u8 = undefined;
    hash.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

const Frame = struct { head: u8, payload: []u8 };

fn socket(p: *Peer, key: []const u8) !void {
    if (p.is("/redirect")) return p.respond("302 Found", "Location: /echo\r\n", "");
    if (p.is("/refuse")) return p.respond("403 Forbidden", "Set-Cookie: refused=1\r\n", "no");
    if (p.is("/hangup")) return;
    if (p.is("/silent")) {
        while (true) _ = try p.in.takeByte();
    }
    const accept_value = acceptOf(key);
    const status = if (p.is("/bad/status")) "200 OK" else "101 Switching Protocols";
    const version = if (p.is("/bad/version")) "HTTP/1.0" else "HTTP/1.1";
    try p.out.print("{s} {s}\r\n", .{ version, status });
    if (!p.is("/bad/upgrade")) try p.out.writeAll("Upgrade: WebSocket\r\n");
    if (!p.is("/bad/connection")) try p.out.writeAll("Connection: keep-alive, upgrade\r\n");
    try p.out.print("Sec-WebSocket-Accept: {s}\r\n", .{if (p.is("/bad/accept")) "AAAAAAAAAAAAAAAAAAAAAAAAAAA=" else &accept_value});
    if (p.is("/bad/twice")) try p.out.print("Sec-WebSocket-Accept: {s}\r\n", .{&accept_value});
    if (p.is("/bad/extension")) try p.out.writeAll("Sec-WebSocket-Extensions: x-unknown\r\n");
    if (p.is("/bad/parameter")) try p.out.writeAll("Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits=99\r\n");
    if (p.is("/bad/protocol")) try p.out.writeAll("Sec-WebSocket-Protocol: other\r\n") else if (p.header("sec-websocket-protocol")) |list| {
        if (!p.is("/bad/ignored")) try p.out.print("Sec-WebSocket-Protocol: {s}\r\n", .{std.mem.trim(u8, list[(std.mem.findScalarLast(u8, list, ',') orelse 0)..], ", ")});
    }
    const packs = p.is("/packed") and p.header("sec-websocket-extensions") != null;
    if (packs) try p.out.print("Sec-WebSocket-Extensions: permessage-deflate{s}\r\n", .{try unescape(p.a, p.query)});
    try p.out.writeAll("Set-Cookie: shaken=4; HttpOnly\r\n\r\n");
    try p.out.flush();
    if (p.is("/headers")) try sendFrame(p, 0x81, try describe(p));
    if (p.is("/raw")) {
        const bytes = try p.a.alloc(u8, p.query.len / 2);
        try p.out.writeAll(try std.fmt.hexToBytes(bytes, p.query));
        try p.out.flush();
        return record(p, p.query.len == 0);
    }
    if (p.is("/drop")) return sendFrame(p, 0x81, "last words");
    if (p.is("/stuck")) {
        while (true) _ = try p.in.takeByte();
    }
    if (p.is("/many")) for (0..std.fmt.parseInt(usize, p.query, 10) catch 3000) |i| try sendFrame(p, 0x81, try std.fmt.allocPrint(p.a, "{d}", .{i}));
    if (p.is("/big")) {
        const bytes = try p.a.alloc(u8, 5 << 20);
        @memset(bytes, 'x');
        try sendFrame(p, 0x81, bytes);
    }
    if (p.is("/huge")) {
        try p.out.writeAll("\x82\x7f\x00\x00\x00\x01\x00\x00\x00\x00");
        try p.out.flush();
        return record(p, p.query.len == 0);
    }
    try echo(p, packs);
}

fn unescape(a: Allocator, text: []const u8) ![]const u8 {
    return std.Uri.percentDecodeInPlace(try a.dupe(u8, text));
}

fn describe(p: *Peer) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (p.lines) |line| {
        const name, _ = std.mem.cutScalar(u8, line, ':') orelse continue;
        const varies = for ([_][]const u8{ "host", "user-agent", "sec-websocket-key", "accept-encoding", "accept-language", "origin" }) |x| {
            if (std.ascii.eqlIgnoreCase(x, name)) break true;
        } else false;
        try out.print(p.a, "{s}\n", .{if (varies) name else line});
    }
    return out.items;
}

fn sendFrame(p: *Peer, head: u8, payload: []const u8) !void {
    try p.out.writeByte(head);
    if (payload.len < 126) {
        try p.out.writeByte(@intCast(payload.len));
    } else if (payload.len < 1 << 16) {
        try p.out.writeByte(126);
        try p.out.writeInt(u16, @intCast(payload.len), .big);
    } else {
        try p.out.writeByte(127);
        try p.out.writeInt(u64, payload.len, .big);
    }
    try p.out.writeAll(payload);
    try p.out.flush();
}

fn readFrame(p: *Peer) !Frame {
    const head = (try p.in.takeArray(2)).*;
    if (head[1] & 0x80 == 0) return error.NotMasked;
    const len: u64 = switch (head[1] & 0x7F) {
        126 => try p.in.takeInt(u16, .big),
        127 => try p.in.takeInt(u64, .big),
        else => |n| n,
    };
    const mask = (try p.in.takeArray(4)).*;
    const payload = try p.s.gpa.alloc(u8, @intCast(len));
    errdefer p.s.gpa.free(payload);
    try p.in.readSliceAll(payload);
    for (payload, 0..) |*x, i| x.* ^= mask[i & 3];
    return .{ .head = head[0], .payload = payload };
}

fn record(p: *Peer, answers: bool) !void {
    var text: std.ArrayList(u8) = .empty;
    while (readFrame(p)) |frame| {
        defer p.s.gpa.free(frame.payload);
        try text.print(p.a, "{x}:{x} ", .{ frame.head, frame.payload });
        if (frame.head & 0xF == 8) {
            if (answers) sendFrame(p, 0x88, frame.payload) catch {};
            break;
        }
    } else |_| {}
    try text.appendSlice(p.a, "end");
    try p.s.mutex.lock(p.s.io);
    defer p.s.mutex.unlock(p.s.io);
    p.s.last_len = @min(text.items.len, p.s.last_buffer.len);
    @memcpy(p.s.last_buffer[0..p.s.last_len], text.items[0..p.s.last_len]);
}

fn echo(p: *Peer, packs: bool) !void {
    const gpa = p.s.gpa;
    var inflater: deflate.Inflater = .{};
    defer inflater.deinit(gpa);
    while (true) {
        const frame = try readFrame(p);
        defer gpa.free(frame.payload);
        switch (frame.head & 0xF) {
            8 => return sendFrame(p, 0x88, frame.payload),
            1, 2 => {},
            else => continue,
        }
        if (std.mem.startsWith(u8, frame.payload, "close ")) {
            const text = frame.payload["close ".len..];
            const bytes = try p.a.alloc(u8, text.len / 2);
            try sendFrame(p, 0x88, try std.fmt.hexToBytes(bytes, text));
            return record(p, false);
        }
        if (frame.head & 0x40 == 0) {
            try sendFrame(p, frame.head, frame.payload);
            continue;
        }
        if (!packs) return error.NotAgreed;
        const plain = try inflater.inflate(gpa, frame.payload, 1 << 30, true);
        defer gpa.free(plain);
        var small: std.ArrayList(u8) = .empty;
        defer small.deinit(gpa);
        try deflate.deflate(gpa, &small, plain, 15);
        const text = try std.fmt.allocPrint(gpa, "{d}", .{plain.len});
        defer gpa.free(text);
        if (plain.len > 30) try sendFrame(p, 0x81, text);
        try sendFrame(p, frame.head, small.items);
    }
}
