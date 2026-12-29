const std = @import("std");
const Wake = @import("../platform.zig").Wake;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const Connection = @import("Connection.zig");
const Cookies = @import("../Cookies.zig");
const Pool = @import("Pool.zig");
const Inbox = @import("inbox.zig").Inbox;
const deflate = @import("deflate.zig");
const url_parser = @import("../web/url.zig");
const user_agent = @import("../net.zig").user_agent;

const WebSocket = @This();

pub const max_message = 64 << 20;
const max_queued = 256 << 20;
const max_control = 125;
const max_pongs = 64;
const max_deflated = 1 << 30;
const chunk_size = 16 << 10;
const close_wait_ms = 2000;
const reply_wait_ms = 60_000;
const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const code_leaving = 1001;
pub const code_none = 1005;
pub const code_abnormal = 1006;
const code_protocol = 1002;
const code_not_utf8 = 1007;
const code_too_big = 1009;

pub const Event = union(enum) {
    opened: struct { protocol: []const u8, extensions: []const u8 },
    text: []const u8,
    binary: []const u8,
    closing,
    closed: struct { code: u16, reason: []const u8, is_clean: bool, has_failed: bool },

    pub fn deinit(x: *Event, gpa: Allocator) void {
        switch (x.*) {
            .opened => |o| {
                gpa.free(o.protocol);
                gpa.free(o.extensions);
            },
            .text, .binary => |bytes| gpa.free(bytes),
            .closing => {},
            .closed => |c| gpa.free(c.reason),
        }
    }

    pub fn size(x: *const Event) usize {
        return switch (x.*) {
            .text, .binary => |bytes| bytes.len,
            else => 0,
        };
    }
};

pub const Options = struct {
    url: []const u8,
    origin: []const u8,
    protocols: []const []const u8,
    is_same_site: bool,
};

pub const Close = struct {
    code: u16 = code_none,
    reason_buffer: [max_control - 2]u8 = undefined,
    reason_len: u8 = 0,

    pub fn init(code: u16, reason_text: []const u8) Close {
        var c: Close = .{ .code = code, .reason_len = @intCast(reason_text.len) };
        @memcpy(c.reason_buffer[0..reason_text.len], reason_text);
        return c;
    }

    pub fn reason(c: *const Close) []const u8 {
        return c.reason_buffer[0..c.reason_len];
    }
};

const Outgoing = struct { is_text: bool, bytes: []const u8 };
const Control = struct { bytes: [max_control]u8, len: u8 };

arena: std.heap.ArenaAllocator,
pool: *Pool,
cookies: ?*Cookies,
options: Options,
inbox: Inbox(Event),
running: ?Io.Future(void) = null,

mutex: Io.Mutex = .init,
wanted: Io.Condition = .init,
written: Io.Event = .unset,
connection: ?*Connection = null,
outbox: std.ArrayList(Outgoing) = .empty,
queued: usize = 0,
sent: usize = 0,
is_writing: bool = false,
is_over: bool = false,
is_leaving: bool = false,
pongs: std.ArrayList(Control) = .empty,
close_wanted: ?Close = null,
close_now: bool = false,
close_sent: bool = false,
close_received: ?Close = null,
deadline: ?Io.Timestamp = null,
packing: ?Packing = null,

pub fn create(pool: *Pool, cookies: ?*Cookies, wake: ?Wake, options: Options) Allocator.Error!*WebSocket {
    const s = try pool.gpa.create(WebSocket);
    s.* = .{
        .arena = .init(pool.gpa),
        .pool = pool,
        .cookies = cookies,
        .options = undefined,
        .inbox = .{ .gpa = pool.gpa, .io = pool.io, .wake = wake },
    };
    errdefer s.destroy();
    const a = s.arena.allocator();
    const protocols = try a.alloc([]const u8, options.protocols.len);
    for (protocols, options.protocols) |*to, from| to.* = try a.dupe(u8, from);
    s.options = .{ .url = try a.dupe(u8, options.url), .origin = try a.dupe(u8, options.origin), .protocols = protocols, .is_same_site = options.is_same_site };
    return s;
}

pub fn destroy(s: *WebSocket) void {
    const gpa = s.pool.gpa;
    std.debug.assert(s.running == null);
    for (s.outbox.items) |x| gpa.free(x.bytes);
    s.outbox.deinit(gpa);
    s.pongs.deinit(gpa);
    s.inbox.deinit();
    s.arena.deinit();
    gpa.destroy(s);
}

pub fn start(s: *WebSocket) Io.ConcurrentError!void {
    s.running = try s.pool.io.concurrent(run, .{s});
}

pub fn cancel(s: *WebSocket) void {
    if (s.running) |*f| f.cancel(s.pool.io);
    s.running = null;
}

pub fn send(s: *WebSocket, is_text: bool, bytes: []const u8) Allocator.Error!bool {
    const gpa = s.pool.gpa;
    const copy = try gpa.dupe(u8, bytes);
    errdefer gpa.free(copy);
    s.lock();
    defer s.unlock();
    if (s.is_over or s.close_wanted != null or s.queued + bytes.len > max_queued) {
        gpa.free(copy);
        return s.is_over or s.close_wanted != null;
    }
    try s.outbox.append(gpa, .{ .is_text = is_text, .bytes = copy });
    s.queued += bytes.len;
    s.wanted.signal(s.pool.io);
    return true;
}

pub fn close(s: *WebSocket, wanted: Close) void {
    s.lock();
    defer s.unlock();
    if (s.close_wanted != null) return;
    s.close_wanted = wanted;
    s.wanted.signal(s.pool.io);
}

pub fn takeSent(s: *WebSocket) usize {
    s.lock();
    defer s.unlock();
    defer s.sent = 0;
    return s.sent;
}

pub fn leave(s: *WebSocket) void {
    s.inbox.abandon();
    const leaves_politely = blk: {
        s.lock();
        defer s.unlock();
        if (s.is_over) break :blk true;
        if (s.connection == null or s.is_writing or s.outbox.items.len > 0 or (s.close_wanted != null and !s.close_sent)) break :blk false;
        s.is_leaving = true;
        if (s.close_wanted == null) s.close_wanted = .init(code_leaving, "");
        s.deadline = s.inMilliseconds(close_wait_ms);
        if (s.close_sent) s.connection.?.interrupt();
        s.wanted.signal(s.pool.io);
        break :blk true;
    };
    if (!leaves_politely) s.cancel();
}

pub fn enforceDeadline(s: *WebSocket) ?Io.Timestamp {
    s.lock();
    defer s.unlock();
    const at = s.deadline orelse return null;
    if (at.nanoseconds > Io.Clock.awake.now(s.pool.io).nanoseconds) return at;
    s.deadline = null;
    if (s.connection) |c| c.interrupt();
    return null;
}

fn lock(s: *WebSocket) void {
    s.mutex.lockUncancelable(s.pool.io);
}

fn unlock(s: *WebSocket) void {
    s.mutex.unlock(s.pool.io);
}

fn inMilliseconds(s: *WebSocket, ms: i64) Io.Timestamp {
    return Io.Clock.awake.now(s.pool.io).addDuration(.fromMilliseconds(ms));
}

fn run(s: *WebSocket) void {
    defer s.inbox.finish();
    var end: Event = .{ .closed = .{ .code = code_abnormal, .reason = "", .is_clean = false, .has_failed = true } };
    if (s.converse()) |finished| {
        end = finished;
    } else |err| {
        s.lock();
        defer s.unlock();
        s.is_over = true;
        if (err == error.Canceled) return;
    }
    s.inbox.push(end) catch {};
}

fn converse(s: *WebSocket) !Event {
    var arena: std.heap.ArenaAllocator = .init(s.pool.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try url_parser.parse(a, s.options.url, null) orelse return error.InvalidUrl;
    const c = try Connection.open(s.pool, try std.Uri.parse(try url.format(a)));
    defer c.close();
    const agreed = try s.shakeHands(a, c, &url);
    {
        s.lock();
        defer s.unlock();
        s.connection = c;
        s.packing = agreed.packing;
    }
    defer {
        s.lock();
        defer s.unlock();
        s.connection = null;
        s.is_over = true;
        s.deadline = null;
    }
    try s.inbox.push(try opened(s.inbox.gpa, agreed));

    var writing = try s.pool.io.concurrent(write, .{ s, c });
    defer writing.cancel(s.pool.io);
    const failure = s.receive(c, agreed.packing);
    if (failure == error.Canceled) return error.Canceled;
    {
        s.lock();
        defer s.unlock();
        s.is_over = true;
        s.wanted.signal(s.pool.io);
    }
    s.written.waitTimeout(s.pool.io, .{ .duration = .{ .raw = .fromMilliseconds(close_wait_ms), .clock = .awake } }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Timeout => c.interrupt(),
    };
    writing.await(s.pool.io);
    return s.conclusion(failure);
}

fn opened(gpa: Allocator, agreed: Agreement) Allocator.Error!Event {
    const protocol = try gpa.dupe(u8, agreed.protocol);
    errdefer gpa.free(protocol);
    return .{ .opened = .{ .protocol = protocol, .extensions = try gpa.dupe(u8, agreed.extensions) } };
}

fn conclusion(s: *WebSocket, failure: ReceiveError) Allocator.Error!Event {
    s.lock();
    defer s.unlock();
    const has_failed = failureCode(failure) != null;
    const from = s.close_received;
    if (has_failed or from == null or !s.close_sent) return .{ .closed = .{ .code = code_abnormal, .reason = "", .is_clean = false, .has_failed = has_failed } };
    return .{ .closed = .{ .code = from.?.code, .reason = try s.inbox.gpa.dupe(u8, from.?.reason()), .is_clean = true, .has_failed = false } };
}

fn failureCode(err: ReceiveError) ?u16 {
    return switch (err) {
        error.InvalidFrame, error.InvalidData => code_protocol,
        error.InvalidUtf8 => code_not_utf8,
        error.TooLong, error.OutOfMemory => code_too_big,
        error.Canceled, error.EndOfStream, error.ReadFailed => null,
    };
}

const ReceiveError = FrameError || Io.Cancelable;

fn receive(s: *WebSocket, c: *Connection, packing: ?Packing) ReceiveError {
    const err = s.receiveAll(c, packing);
    if (err == error.ReadFailed) if (c.socket_reader.err) |e| if (e == error.Canceled) return error.Canceled;
    const code = failureCode(err) orelse return err;
    s.lock();
    defer s.unlock();
    s.close_now = true;
    if (s.close_wanted == null) s.close_wanted = .init(code, "");
    return err;
}

fn receiveAll(s: *WebSocket, c: *Connection, packing: ?Packing) ReceiveError {
    var r: Receiver = .{ .gpa = s.inbox.gpa, .in = c.input(), .unpacks = packing != null, .keeps_history = if (packing) |p| p.server_keeps_history else false };
    defer r.deinit();
    while (true) switch (r.next() catch |err| return err) {
        .text => |bytes| s.inbox.push(.{ .text = bytes }) catch |err| return err,
        .binary => |bytes| s.inbox.push(.{ .binary = bytes }) catch |err| return err,
        .ping => |x| s.answer(x) catch |err| return err,
        .pong => {},
        .close => |x| {
            s.closeArrived(x);
            s.inbox.push(.closing) catch |err| return err;
            _ = r.in.peek(1) catch |err| return err;
            return error.InvalidFrame;
        },
    };
}

fn answer(s: *WebSocket, ping: Control) Allocator.Error!void {
    s.lock();
    defer s.unlock();
    if (s.pongs.items.len == max_pongs) _ = s.pongs.orderedRemove(0);
    try s.pongs.append(s.pool.gpa, ping);
    s.wanted.signal(s.pool.io);
}

fn closeArrived(s: *WebSocket, from: Close) void {
    s.lock();
    defer s.unlock();
    s.close_received = from;
    s.close_now = true;
    if (!s.close_sent) s.close_wanted = from;
    s.deadline = s.inMilliseconds(close_wait_ms);
    s.wanted.signal(s.pool.io);
}

const Job = union(enum) { message: Outgoing, pong: Control, close: Close, over };

fn nextJob(s: *WebSocket) Io.Cancelable!Job {
    try s.mutex.lock(s.pool.io);
    defer s.unlock();
    while (true) {
        if (s.pongs.items.len > 0) {
            s.is_writing = true;
            return .{ .pong = s.pongs.orderedRemove(0) };
        }
        if (s.close_wanted) |x| if (s.close_now or s.outbox.items.len == 0) return .{ .close = x };
        if (s.is_over) return .over;
        if (s.outbox.items.len > 0) {
            s.is_writing = true;
            return .{ .message = s.outbox.orderedRemove(0) };
        }
        try s.wanted.wait(s.pool.io, &s.mutex);
    }
}

fn wrote(s: *WebSocket, count: usize) void {
    s.lock();
    defer s.unlock();
    s.is_writing = false;
    s.queued -= count;
    s.sent += count;
}

fn write(s: *WebSocket, c: *Connection) void {
    defer s.written.set(s.pool.io);
    s.writeAll(c) catch c.interrupt();
}

fn writeAll(s: *WebSocket, c: *Connection) !void {
    while (true) switch (try s.nextJob()) {
        .over => return,
        .pong => |x| {
            try s.writeFrame(c, .pong, false, x.bytes[0..x.len]);
            try c.flush();
            s.wrote(0);
        },
        .message => |x| {
            defer s.inbox.gpa.free(x.bytes);
            try s.writeMessage(c, x);
            try c.flush();
            s.wrote(x.bytes.len);
        },
        .close => |x| {
            var payload: [max_control]u8 = undefined;
            std.mem.writeInt(u16, payload[0..2], x.code, .big);
            @memcpy(payload[2..][0..x.reason_len], x.reason());
            try s.writeFrame(c, .close, false, if (x.code == code_none) "" else payload[0 .. 2 + @as(usize, x.reason_len)]);
            try c.flush();
            s.lock();
            defer s.unlock();
            s.close_sent = true;
            if (s.is_leaving) c.interrupt();
            if (s.deadline == null) s.deadline = s.inMilliseconds(reply_wait_ms);
            s.inbox.notify();
            return;
        },
    };
}

fn writeMessage(s: *WebSocket, c: *Connection, x: Outgoing) !void {
    const kind: Opcode = if (x.is_text) .text else .binary;
    if (s.packing) |p| if (x.bytes.len >= 32 and x.bytes.len <= max_deflated) {
        const gpa = s.inbox.gpa;
        var small: std.ArrayList(u8) = .empty;
        defer small.deinit(gpa);
        try deflate.deflate(gpa, &small, x.bytes, p.client_window_bits);
        if (small.items.len < x.bytes.len) return s.writeFrame(c, kind, true, small.items);
    };
    try s.writeFrame(c, kind, false, x.bytes);
}

fn writeFrame(s: *WebSocket, c: *Connection, kind: Opcode, is_packed: bool, payload: []const u8) !void {
    const w = c.output();
    try w.writeByte(0x80 | @as(u8, if (is_packed) 0x40 else 0) | @backingInt(kind));
    if (payload.len < 126) {
        try w.writeByte(0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len < 1 << 16) {
        try w.writeByte(0x80 | 126);
        try w.writeInt(u16, @intCast(payload.len), .big);
    } else {
        try w.writeByte(0x80 | 127);
        try w.writeInt(u64, payload.len, .big);
    }
    var mask: [4]u8 = undefined;
    s.pool.io.random(&mask);
    try w.writeAll(&mask);
    var chunk: [chunk_size]u8 = undefined;
    var at: usize = 0;
    while (at < payload.len) {
        const n = @min(chunk.len, payload.len - at);
        for (chunk[0..n], payload[at..][0..n], 0..) |*to, from, i| to.* = from ^ mask[i & 3];
        try w.writeAll(chunk[0..n]);
        at += n;
    }
}

const Opcode = enum(u4) { more, text, binary, close = 8, ping, pong, _ };

const FrameError = error{ InvalidFrame, InvalidUtf8, InvalidData, TooLong, OutOfMemory, EndOfStream, ReadFailed };

const Receiver = struct {
    gpa: Allocator,
    in: *Io.Reader,
    unpacks: bool = false,
    keeps_history: bool = true,
    max: usize = max_message,
    inflater: deflate.Inflater = .{},
    message: std.ArrayList(u8) = .empty,
    kind: ?Opcode = null,
    is_packed: bool = false,

    const Item = union(enum) { text: []const u8, binary: []const u8, ping: Control, pong, close: Close };

    fn deinit(r: *Receiver) void {
        r.message.deinit(r.gpa);
        r.inflater.deinit(r.gpa);
    }

    fn next(r: *Receiver) FrameError!Item {
        while (true) {
            const head = (try r.in.takeArray(2)).*;
            const is_last = head[0] & 0x80 != 0;
            const is_packed = head[0] & 0x40 != 0;
            const kind: Opcode = @fromBackingInt(@as(u4, @truncate(head[0])));
            if (head[0] & 0x30 != 0 or head[1] & 0x80 != 0) return error.InvalidFrame;
            const len = try r.length(@truncate(head[1]));
            switch (kind) {
                .close, .ping, .pong => {
                    if (!is_last or is_packed or len > max_control) return error.InvalidFrame;
                    return r.control(kind, @intCast(len));
                },
                .text, .binary => {
                    if (r.kind != null or (is_packed and !r.unpacks)) return error.InvalidFrame;
                    r.kind = kind;
                    r.is_packed = is_packed;
                },
                .more => if (r.kind == null or is_packed) return error.InvalidFrame,
                _ => return error.InvalidFrame,
            }
            if (len > r.max - r.message.items.len) return error.TooLong;
            try r.append(@intCast(len));
            if (is_last) return r.finish();
        }
    }

    fn length(r: *Receiver, short: u7) FrameError!u64 {
        switch (short) {
            else => return short,
            126 => {
                const n = try r.in.takeInt(u16, .big);
                return if (n < 126) error.InvalidFrame else n;
            },
            127 => {
                const n = try r.in.takeInt(u64, .big);
                return if (n < 1 << 16 or n >> 63 != 0) error.InvalidFrame else n;
            },
        }
    }

    fn append(r: *Receiver, len: usize) FrameError!void {
        var left = len;
        while (left > 0) {
            const available = try r.in.peekGreedy(1);
            const n = @min(left, available.len);
            try r.message.appendSlice(r.gpa, available[0..n]);
            r.in.toss(n);
            left -= n;
        }
    }

    fn finish(r: *Receiver) FrameError!Item {
        const kind = r.kind.?;
        r.kind = null;
        const bytes = if (r.is_packed) blk: {
            defer r.message.clearAndFree(r.gpa);
            break :blk try r.inflater.inflate(r.gpa, r.message.items, r.max, r.keeps_history);
        } else try r.message.toOwnedSlice(r.gpa);
        errdefer r.gpa.free(bytes);
        if (kind == .binary) return .{ .binary = bytes };
        return if (std.unicode.utf8ValidateSlice(bytes)) .{ .text = bytes } else error.InvalidUtf8;
    }

    fn control(r: *Receiver, kind: Opcode, len: u8) FrameError!Item {
        var x: Control = .{ .bytes = undefined, .len = len };
        try r.in.readSliceAll(x.bytes[0..len]);
        if (kind == .pong) return .pong;
        if (kind == .ping) return .{ .ping = x };
        if (len == 0) return .{ .close = .{} };
        if (len == 1) return error.InvalidFrame;
        const code = std.mem.readInt(u16, x.bytes[0..2], .big);
        if (!isCloseCode(code)) return error.InvalidFrame;
        const reason = x.bytes[2..len];
        if (!std.unicode.utf8ValidateSlice(reason)) return error.InvalidFrame;
        return .{ .close = .init(code, reason) };
    }
};

fn isCloseCode(code: u16) bool {
    return switch (code) {
        1005, 1006, 1015 => false,
        else => true,
    };
}

const Packing = struct { client_window_bits: u4 = 15, server_keeps_history: bool = true };
const Agreement = struct { protocol: []const u8, extensions: []const u8, packing: ?Packing };

const offered_extensions = "permessage-deflate; client_max_window_bits";

fn shakeHands(s: *WebSocket, a: Allocator, c: *Connection, url: *const url_parser.Url) !Agreement {
    var nonce: [16]u8 = undefined;
    s.pool.io.random(&nonce);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &nonce);
    const site: Cookies.Access = .{ .site = if (s.options.is_same_site) .same else .cross };
    const w = c.output();
    try w.print("GET {s}{s} HTTP/1.1\r\nHost: {s}\r\nConnection: Upgrade\r\nPragma: no-cache\r\nCache-Control: no-cache\r\nUser-Agent: {s}\r\nUpgrade: websocket\r\nOrigin: {s}\r\nSec-WebSocket-Version: 13\r\nAccept-Encoding: gzip, deflate\r\nAccept-Language: en-US,en;q=0.9\r\n", .{
        url.path, url.query, try url.hostWithPort(a), user_agent, s.options.origin,
    });
    if (try Pool.authorization(a, try std.Uri.parse(try url.format(a)))) |value| try w.print("Authorization: {s}\r\n", .{value});
    if (s.cookies) |jar| {
        const text = try jar.get(a, url, site);
        if (text.len > 0) try w.print("Cookie: {s}\r\n", .{text});
    }
    try w.print("Sec-WebSocket-Key: {s}\r\nSec-WebSocket-Extensions: " ++ offered_extensions ++ "\r\n", .{&key});
    if (s.options.protocols.len > 0) try w.print("Sec-WebSocket-Protocol: {s}\r\n", .{try std.mem.join(a, ", ", s.options.protocols)});
    try w.writeAll("\r\n");
    try c.flush();
    const head = try c.readHead(a);
    if (head.status != 101) return error.BadHandshake;
    if (s.cookies) |jar| for (head.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "set-cookie")) try jar.set(url, h.value, site);
    return checkHandshake(a, &head, &key, s.options.protocols);
}

pub fn acceptOf(key: []const u8) [28]u8 {
    var hash: std.crypto.hash.Sha1 = .init(.{});
    hash.update(key);
    hash.update(guid);
    var digest: [20]u8 = undefined;
    hash.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

fn single(head: *const Connection.Head, name: []const u8) error{BadHandshake}!?[]const u8 {
    var found: ?[]const u8 = null;
    for (head.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) {
        if (found != null) return error.BadHandshake;
        found = h.value;
    };
    return found;
}

fn checkHandshake(a: Allocator, head: *const Connection.Head, key: []const u8, protocols: []const []const u8) !Agreement {
    if (!std.ascii.eqlIgnoreCase(try single(head, "upgrade") orelse "", "websocket")) return error.BadHandshake;
    if (!std.mem.eql(u8, try single(head, "sec-websocket-accept") orelse "", &acceptOf(key))) return error.BadHandshake;
    if (!hasToken(head, "connection", "upgrade")) return error.BadHandshake;
    const protocol = try single(head, "sec-websocket-protocol");
    if ((protocol == null) != (protocols.len == 0)) return error.BadHandshake;
    if (protocol) |chosen| for (protocols) |p| {
        if (std.mem.eql(u8, p, chosen)) break;
    } else return error.BadHandshake;
    var list: std.ArrayList(u8) = .empty;
    for (head.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-extensions")) {
        if (list.items.len > 0) try list.appendSlice(a, ", ");
        try list.appendSlice(a, h.value);
    };
    return .{ .protocol = protocol orelse "", .extensions = list.items, .packing = if (list.items.len > 0) try parseExtensions(list.items) else null };
}

fn hasToken(head: *const Connection.Head, name: []const u8, token: []const u8) bool {
    for (head.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) {
        var it = std.mem.splitScalar(u8, h.value, ',');
        while (it.next()) |x| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, x, " \t"), token)) return true;
    };
    return false;
}

const Parameter = enum { server_no_context_takeover, client_no_context_takeover, server_max_window_bits, client_max_window_bits };

fn parseExtensions(text: []const u8) error{BadHandshake}!Packing {
    var parts = std.mem.splitScalar(u8, text, ';');
    if (!std.mem.eql(u8, std.mem.trim(u8, parts.first(), " \t"), "permessage-deflate")) return error.BadHandshake;
    var p: Packing = .{};
    var seen: std.enums.EnumSet(Parameter) = .empty;
    while (parts.next()) |part| {
        const at = std.mem.findScalar(u8, part, '=');
        const parameter = std.meta.stringToEnum(Parameter, std.mem.trim(u8, part[0 .. at orelse part.len], " \t")) orelse return error.BadHandshake;
        if (seen.contains(parameter)) return error.BadHandshake;
        seen.insert(parameter);
        const value = if (at) |i| std.mem.trim(u8, part[i + 1 ..], " \t") else null;
        switch (parameter) {
            .server_no_context_takeover, .client_no_context_takeover => if (value != null) return error.BadHandshake,
            .server_max_window_bits => _ = try windowBits(value),
            .client_max_window_bits => p.client_window_bits = try windowBits(value),
        }
        if (parameter == .server_no_context_takeover) p.server_keeps_history = false;
    }
    return p;
}

fn windowBits(value: ?[]const u8) error{BadHandshake}!u4 {
    const given = value orelse return error.BadHandshake;
    const text = if (given.len > 2 and given[0] == '"' and given[given.len - 1] == '"') given[1 .. given.len - 1] else given;
    for ([_][]const u8{ "8", "9", "10", "11", "12", "13", "14", "15" }, 8..) |x, n| if (std.mem.eql(u8, x, text)) return @intCast(n);
    return error.BadHandshake;
}

const testing = std.testing;

fn receiveFrom(bytes: []const u8, max: usize, count: *usize) FrameError {
    var in: Io.Reader = .fixed(bytes);
    var r: Receiver = .{ .gpa = testing.allocator, .in = &in, .unpacks = true, .max = max };
    defer r.deinit();
    while (true) switch (r.next() catch |err| return err) {
        .text, .binary => |message| {
            defer testing.allocator.free(message);
            count.* += 1;
            if (message.len > max) @panic("a message is longer than allowed");
        },
        else => count.* += 1,
    };
}

test "messages longer than allowed are refused before they arrive" {
    var count: usize = 0;
    try testing.expectEqual(error.TooLong, receiveFrom("\x82\x7f\x7f\xff\xff\xff\xff\xff\xff\xff", max_message, &count));
    try testing.expectEqual(error.TooLong, receiveFrom("\x02\x02ab\x80\x02cd", 3, &count));
    try testing.expectEqual(error.EndOfStream, receiveFrom("\x02\x02ab\x80\x01c", 3, &count));
    try testing.expectEqual(1, count);
}

test "damaged frames are refused" {
    const samples = [_][]const u8{
        "\x81\x02hi\x89\x00\x01\x01a\x89\x01p\x00\x00\x80\x01b\x88\x03\x03\xe8x",
        "\x82\x7e\x00\x80" ++ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ++ "\x8a\x00",
        "\xc1\x07\xf2\x48\xcd\xc9\xc9\x07\x00\xc1\x05\xf2\x00\x11\x00\x00\x41\x03\xf2\x48\xcd\x80\x04\xc9\xc9\x07\x00",
    };
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    for (samples) |sample| {
        var count: usize = 0;
        try testing.expectEqual(error.EndOfStream, receiveFrom(sample, 1000, &count));
        try testing.expect(count >= 2);
        for (0..20_000) |_| {
            const bytes = try testing.allocator.dupe(u8, sample[0..random.intRangeAtMost(usize, 0, sample.len)]);
            defer testing.allocator.free(bytes);
            for (0..random.uintLessThan(usize, 4)) |_| if (bytes.len > 0) {
                bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8);
            };
            receiveFrom(bytes, 1000, &count) catch {};
        }
    }
}

test "extension answers are checked" {
    const p = try parseExtensions("permessage-deflate; server_no_context_takeover; client_max_window_bits=\"10\"");
    try testing.expectEqual(10, p.client_window_bits);
    try testing.expect(!p.server_keeps_history);
    for ([_][]const u8{
        "x",                                                "permessage-deflate, permessage-deflate",     "permessage-deflate; client_max_window_bits",    "permessage-deflate; client_max_window_bits=7",
        "permessage-deflate; server_max_window_bits=16",    "permessage-deflate; server_max_window_bits", "permessage-deflate; client_max_window_bits=+9", "permessage-deflate; client_max_window_bits=09",
        "permessage-deflate; server_no_context_takeover=1", "permessage-deflate; ",                       "permessage-deflate; unknown",                   "permessage-deflate; client_no_context_takeover; client_no_context_takeover",
    }) |text| try testing.expectError(error.BadHandshake, parseExtensions(text));
}
