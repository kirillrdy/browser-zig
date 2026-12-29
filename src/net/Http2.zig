const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const hpack = @import("hpack.zig");

const Http2 = @This();

pub const Error = error{ Canceled, OutOfMemory, ConnectionLost, Http2Refused, Http2StreamReset, Http2ProtocolError, StreamTooLong };

pub const Reply = struct { status: u16, headers: []const Header, body: []const u8, is_complete: bool = false, is_cached: bool = false, requested: i64 = 0, received: i64 = 0 };

pub const max_frame = 16384;
const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
const default_window = 65535;
const stream_window = 6 << 20;
const connection_window = 15 << 20;
const max_window = std.math.maxInt(u31);
const max_block = 256 << 10;
const max_idle: Io.Duration = .fromSeconds(120);

const Kind = enum(u8) { data, headers, priority, reset, settings, push, ping, leave, window, continuation, _ };
const end_stream = 0x1;
const acknowledged = 0x1;
const end_headers = 0x4;
const padded = 0x8;
const prioritized = 0x20;

const code_refused = 0x7;
const code_cancel = 0x8;

gpa: Allocator,
io: Io,
in: *Io.Reader,
out: *Io.Writer,
under: ?*Io.Writer,
max_body: usize,

writing: Io.Mutex = .init,

mutex: Io.Mutex = .init,
room: Io.Condition = .init,
streams: std.ArrayList(*Stream) = .empty,
active: usize = 0,
next_id: u31 = 1,
send_window: i64 = default_window,
initial_window: i64 = default_window,
max_streams: usize = 100,
leaving: bool = false,
failure: ?Error = null,
used: Io.Timestamp,

reading: ?Io.Future(void) = null,
decoder: hpack.Decoder,
block: std.ArrayList(u8) = .empty,
block_stream: u31 = 0,
block_ends_stream: bool = false,
unacknowledged: usize = 0,

const Stream = struct {
    id: u31 = 0,
    arena: Allocator,
    send_window: i64 = 0,
    unacknowledged: usize = 0,
    status: u16 = 0,
    headers: []const Header = &.{},
    body: std.ArrayList(u8) = .empty,
    sent: bool = false,
    failure: ?Error = null,
    done: Io.Event = .unset,

    fn finish(s: *Stream, io: Io, failure: ?Error) void {
        if (s.done.isSet()) return;
        s.failure = failure;
        s.done.set(io);
    }
};

pub fn init(gpa: Allocator, io: Io, in: *Io.Reader, out: *Io.Writer, under: ?*Io.Writer, max_body: usize) Http2 {
    return .{
        .gpa = gpa,
        .io = io,
        .in = in,
        .out = out,
        .under = under,
        .max_body = max_body,
        .used = Io.Clock.boot.now(io),
        .decoder = .{ .gpa = gpa },
    };
}

pub fn start(h: *Http2) !void {
    try h.out.writeAll(preface);
    var settings: [12]u8 = undefined;
    std.mem.writeInt(u16, settings[0..2], 2, .big);
    std.mem.writeInt(u32, settings[2..6], 0, .big);
    std.mem.writeInt(u16, settings[6..8], 4, .big);
    std.mem.writeInt(u32, settings[8..12], stream_window, .big);
    try h.writeFrame(.settings, 0, 0, &settings);
    try h.writeFrame(.window, 0, 0, &bigEndian(connection_window - default_window));
    try h.flush();
    h.reading = try h.io.concurrent(read, .{h});
}

pub fn deinit(h: *Http2) void {
    if (h.reading) |*r| r.cancel(h.io);
    std.debug.assert(h.streams.items.len == 0);
    h.streams.deinit(h.gpa);
    h.decoder.deinit();
    h.block.deinit(h.gpa);
}

pub fn isUsable(h: *Http2) bool {
    h.mutex.lockUncancelable(h.io);
    defer h.mutex.unlock(h.io);
    if (h.leaving or h.failure != null or h.next_id > 1 << 30) return false;
    return h.active > 0 or h.used.durationTo(Io.Clock.boot.now(h.io)).nanoseconds < max_idle.nanoseconds;
}

pub fn request(h: *Http2, arena: Allocator, headers: []const Header, body: ?[]const u8) Error!Reply {
    var block: std.ArrayList(u8) = .empty;
    try hpack.encodeTableSize(&block, arena, 0);
    const prefix = block.items.len;
    for (headers) |header| try hpack.encode(&block, arena, header);

    try h.reserve();
    var stream: Stream = .{ .arena = arena };
    defer h.forget(&stream);
    try h.open(&stream, block.items, prefix, body == null);
    if (body) |b| try h.sendBody(&stream, b);
    try stream.done.wait(h.io);
    if (stream.failure) |err| return err;
    return .{ .status = stream.status, .headers = stream.headers, .body = try arena.dupe(u8, stream.body.items) };
}

fn reserve(h: *Http2) Error!void {
    try h.mutex.lock(h.io);
    defer h.mutex.unlock(h.io);
    while (true) {
        if (h.leaving or h.failure != null) return error.Http2Refused;
        if (h.active < h.max_streams) break;
        try h.room.wait(h.io, &h.mutex);
    }
    h.active += 1;
}

fn forget(h: *Http2, stream: *Stream) void {
    const abandoned = blk: {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        h.active -= 1;
        h.used = Io.Clock.boot.now(h.io);
        const at = std.mem.findScalar(*Stream, h.streams.items, stream) orelse break :blk false;
        _ = h.streams.swapRemove(at);
        if (h.failure != null) break :blk false;
        if (stream.failure) |err| break :blk err == error.Http2ProtocolError or err == error.StreamTooLong;
        break :blk !stream.done.isSet() or !stream.sent;
    };
    h.room.broadcast(h.io);
    stream.body.deinit(h.gpa);
    if (abandoned) h.control(.reset, 0, stream.id, &bigEndian(code_cancel));
}

fn open(h: *Http2, stream: *Stream, block: []const u8, prefix: usize, is_last: bool) Error!void {
    h.writing.lockUncancelable(h.io);
    defer h.writing.unlock(h.io);
    {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (h.leaving or h.failure != null) return error.Http2Refused;
        try h.streams.append(h.gpa, stream);
        stream.id = h.next_id;
        stream.send_window = h.initial_window;
        h.next_id += 2;
    }
    const old = h.io.swapCancelProtection(.blocked);
    defer _ = h.io.swapCancelProtection(old);
    h.writeBlock(stream.id, if (stream.id == 1) block else block[prefix..], is_last) catch {
        h.fail(error.ConnectionLost);
        return error.ConnectionLost;
    };
    stream.sent = is_last;
}

fn writeBlock(h: *Http2, id: u31, block: []const u8, is_last: bool) Io.Writer.Error!void {
    var rest = block;
    var kind: Kind = .headers;
    while (true) {
        const n = @min(rest.len, max_frame);
        var flags: u8 = if (n == rest.len) end_headers else 0;
        if (kind == .headers and is_last) flags |= end_stream;
        try h.writeFrame(kind, flags, id, rest[0..n]);
        rest = rest[n..];
        kind = .continuation;
        if (rest.len == 0) break;
    }
    try h.flush();
}

fn sendBody(h: *Http2, stream: *Stream, body: []const u8) Error!void {
    var rest = body;
    while (true) {
        const n = blk: {
            try h.mutex.lock(h.io);
            defer h.mutex.unlock(h.io);
            while (true) {
                if (stream.done.isSet()) return;
                if (rest.len == 0) break :blk 0;
                const window = @min(h.send_window, stream.send_window);
                if (window > 0) {
                    const n = @min(rest.len, max_frame, @as(usize, @intCast(window)));
                    h.send_window -= @intCast(n);
                    stream.send_window -= @intCast(n);
                    break :blk n;
                }
                try h.room.wait(h.io, &h.mutex);
            }
        };
        const is_last = n == rest.len;
        h.control(.data, if (is_last) end_stream else 0, stream.id, rest[0..n]);
        rest = rest[n..];
        if (is_last) break;
    }
    stream.sent = true;
}

fn control(h: *Http2, kind: Kind, flags: u8, id: u31, payload: []const u8) void {
    h.writing.lockUncancelable(h.io);
    defer h.writing.unlock(h.io);
    const old = h.io.swapCancelProtection(.blocked);
    defer _ = h.io.swapCancelProtection(old);
    h.writeFrame(kind, flags, id, payload) catch return h.fail(error.ConnectionLost);
    h.flush() catch h.fail(error.ConnectionLost);
}

fn writeFrame(h: *Http2, kind: Kind, flags: u8, id: u31, payload: []const u8) Io.Writer.Error!void {
    var head: [9]u8 = undefined;
    std.mem.writeInt(u24, head[0..3], @intCast(payload.len), .big);
    head[3] = @backingInt(kind);
    head[4] = flags;
    std.mem.writeInt(u32, head[5..9], id, .big);
    try h.out.writeAll(&head);
    try h.out.writeAll(payload);
}

fn flush(h: *Http2) Io.Writer.Error!void {
    try h.out.flush();
    if (h.under) |under| try under.flush();
}

fn bigEndian(value: u32) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .big);
    return bytes;
}

fn fail(h: *Http2, err: Error) void {
    {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (h.failure == null) h.failure = err;
        for (h.streams.items) |s| s.finish(h.io, err);
    }
    h.room.broadcast(h.io);
}

fn read(h: *Http2) void {
    while (true) h.readFrame() catch |err| return h.fail(switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Http2ProtocolError, error.InvalidHeaderBlock => error.Http2ProtocolError,
        error.ReadFailed, error.EndOfStream => error.ConnectionLost,
    });
}

const ReadError = error{Http2ProtocolError} || hpack.Error || Io.Reader.Error;

fn readFrame(h: *Http2) ReadError!void {
    const head = (try h.in.takeArray(9)).*;
    const len = std.mem.readInt(u24, head[0..3], .big);
    const kind: Kind = @fromBackingInt(head[3]);
    const flags = head[4];
    const id: u31 = @truncate(std.mem.readInt(u32, head[5..9], .big));
    if (len > max_frame) return error.Http2ProtocolError;
    const payload = try h.in.take(len);
    if (h.block_stream != 0 and (kind != .continuation or id != h.block_stream)) return error.Http2ProtocolError;
    const wants_stream = switch (kind) {
        .data, .headers, .priority, .reset, .continuation => true,
        .settings, .ping, .leave => false,
        else => id != 0,
    };
    if (wants_stream != (id != 0)) return error.Http2ProtocolError;
    switch (kind) {
        .data => try h.dataArrived(id, try unpad(payload, flags), len, flags & end_stream != 0),
        .headers => {
            var fragment = try unpad(payload, flags);
            if (flags & prioritized != 0) {
                if (fragment.len < 5) return error.Http2ProtocolError;
                fragment = fragment[5..];
            }
            h.block.clearRetainingCapacity();
            h.block_stream = id;
            h.block_ends_stream = flags & end_stream != 0;
            try h.blockArrived(fragment, flags & end_headers != 0);
        },
        .continuation => {
            if (h.block_stream == 0) return error.Http2ProtocolError;
            try h.blockArrived(payload, flags & end_headers != 0);
        },
        .reset => {
            if (len != 4) return error.Http2ProtocolError;
            const code = std.mem.readInt(u32, payload[0..4], .big);
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            if (h.find(id)) |s| s.finish(h.io, if (code == code_refused) error.Http2Refused else error.Http2StreamReset);
            h.room.broadcast(h.io);
        },
        .settings => if (flags & acknowledged == 0) {
            try h.settingsArrived(payload);
            h.control(.settings, acknowledged, 0, "");
        },
        .ping => {
            if (len != 8) return error.Http2ProtocolError;
            if (flags & acknowledged == 0) h.control(.ping, acknowledged, 0, payload);
        },
        .leave => {
            if (len < 8) return error.Http2ProtocolError;
            const last: u31 = @truncate(std.mem.readInt(u32, payload[0..4], .big));
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            h.leaving = true;
            for (h.streams.items) |s| if (s.id > last) s.finish(h.io, error.Http2Refused);
            h.room.broadcast(h.io);
        },
        .window => {
            if (len != 4) return error.Http2ProtocolError;
            const more: u31 = @truncate(std.mem.readInt(u32, payload[0..4], .big));
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            const window = if (id == 0) &h.send_window else if (h.find(id)) |s| &s.send_window else return;
            window.* += more;
            if (more == 0 or window.* > max_window) return error.Http2ProtocolError;
            h.room.broadcast(h.io);
        },
        .push => return error.Http2ProtocolError,
        .priority, _ => {},
    }
}

fn unpad(payload: []const u8, flags: u8) error{Http2ProtocolError}![]const u8 {
    if (flags & padded == 0) return payload;
    if (payload.len == 0 or payload[0] >= payload.len) return error.Http2ProtocolError;
    return payload[1 .. payload.len - payload[0]];
}

fn find(h: *Http2, id: u31) ?*Stream {
    for (h.streams.items) |s| if (s.id == id) return s;
    return null;
}

fn dataArrived(h: *Http2, id: u31, data: []const u8, size: usize, is_last: bool) ReadError!void {
    h.unacknowledged += size;
    var grant: usize = 0;
    {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (h.find(id)) |s| if (!s.done.isSet()) {
            if (s.status == 0) return error.Http2ProtocolError;
            if (s.body.items.len + data.len > h.max_body) {
                s.finish(h.io, error.StreamTooLong);
            } else {
                try s.body.appendSlice(h.gpa, data);
                s.unacknowledged += size;
                if (is_last) {
                    s.finish(h.io, null);
                    h.room.broadcast(h.io);
                } else if (s.unacknowledged >= stream_window / 2) {
                    grant = s.unacknowledged;
                    s.unacknowledged = 0;
                }
            }
        };
    }
    if (grant > 0) h.control(.window, 0, id, &bigEndian(@intCast(grant)));
    if (h.unacknowledged >= connection_window / 2) {
        h.control(.window, 0, 0, &bigEndian(@intCast(h.unacknowledged)));
        h.unacknowledged = 0;
    }
}

fn blockArrived(h: *Http2, fragment: []const u8, is_complete: bool) ReadError!void {
    if (h.block.items.len + fragment.len > max_block) return error.Http2ProtocolError;
    try h.block.appendSlice(h.gpa, fragment);
    if (!is_complete) return;
    const id = h.block_stream;
    h.block_stream = 0;

    var scratch: std.heap.ArenaAllocator = .init(h.gpa);
    defer scratch.deinit();
    h.mutex.lockUncancelable(h.io);
    defer h.mutex.unlock(h.io);
    const stream = h.find(id);
    const headers = try h.decoder.decode(if (stream) |s| s.arena else scratch.allocator(), h.block.items);
    const s = stream orelse return;
    if (s.done.isSet()) return;
    if (s.status == 0) {
        const status = parseHead(headers) orelse return s.finish(h.io, error.Http2ProtocolError);
        if (status < 200) return;
        s.status = status;
        s.headers = headers[1..];
    }
    if (h.block_ends_stream) {
        s.finish(h.io, null);
        h.room.broadcast(h.io);
    }
}

fn parseHead(headers: []const Header) ?u16 {
    if (headers.len == 0 or !std.mem.eql(u8, headers[0].name, ":status") or headers[0].value.len != 3) return null;
    for (headers[1..]) |header| {
        if (header.name.len == 0 or std.mem.findAny(u8, header.name, ":\r\n\x00") != null) return null;
        if (std.mem.findAny(u8, header.value, "\r\n\x00") != null) return null;
    }
    const status = std.fmt.parseInt(u16, headers[0].value, 10) catch return null;
    return if (status >= 100) status else null;
}

fn settingsArrived(h: *Http2, payload: []const u8) ReadError!void {
    if (payload.len % 6 != 0) return error.Http2ProtocolError;
    h.mutex.lockUncancelable(h.io);
    defer h.mutex.unlock(h.io);
    var at: usize = 0;
    while (at < payload.len) : (at += 6) {
        const value = std.mem.readInt(u32, payload[at + 2 ..][0..4], .big);
        switch (std.mem.readInt(u16, payload[at..][0..2], .big)) {
            3 => h.max_streams = value,
            4 => {
                if (value > max_window) return error.Http2ProtocolError;
                for (h.streams.items) |s| s.send_window += value - h.initial_window;
                h.initial_window = value;
            },
            else => {},
        }
    }
    h.room.broadcast(h.io);
}

const Peer = struct {
    out: *Io.Writer,
    canceled: *std.atomic.Value(u32),

    fn frame(p: Peer, kind: Kind, flags: u8, id: u31, payload: []const u8) !void {
        var head: [9]u8 = undefined;
        std.mem.writeInt(u24, head[0..3], @intCast(payload.len), .big);
        head[3] = @backingInt(kind);
        head[4] = flags;
        std.mem.writeInt(u32, head[5..9], id, .big);
        try p.out.writeAll(&head);
        try p.out.writeAll(payload);
        try p.out.flush();
    }

    fn serve(p: Peer, in: *Io.Reader) !void {
        const gpa = std.testing.allocator;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var decoder: hpack.Decoder = .{ .gpa = gpa };
        defer decoder.deinit();
        try std.testing.expectEqualStrings(preface, try in.take(preface.len));
        try p.frame(.settings, 0, 0, "\x00\x04\x00\x00\x00\x0a");
        try p.frame(.ping, 0, 0, "12345678");
        var posted: std.ArrayList(u8) = .empty;
        var first: u31 = 0;
        var pinged = false;
        while (true) {
            const head = (try in.takeArray(9)).*;
            const payload = try in.take(std.mem.readInt(u24, head[0..3], .big));
            const id: u31 = @intCast(std.mem.readInt(u32, head[5..9], .big));
            switch (@as(Kind, @fromBackingInt(head[3]))) {
                .ping => pinged = std.mem.eql(u8, payload, "12345678") and head[4] == acknowledged,
                .reset => if (std.mem.readInt(u32, payload[0..4], .big) == code_cancel) {
                    _ = p.canceled.fetchAdd(1, .monotonic);
                },
                .data => {
                    if (payload.len > 10) return error.WindowExceeded;
                    try posted.appendSlice(arena.allocator(), payload);
                    if (head[4] & end_stream != 0) {
                        try p.frame(.headers, end_headers, id, "\x88");
                        try p.frame(.data, end_stream, id, posted.items);
                    } else {
                        try p.frame(.window, 0, 0, &bigEndian(@intCast(payload.len)));
                        try p.frame(.window, 0, id, &bigEndian(@intCast(payload.len)));
                    }
                },
                .headers => {
                    const headers = try decoder.decode(arena.allocator(), payload);
                    const path = headers[0].value;
                    if (std.mem.eql(u8, path, "/pair")) {
                        if (first == 0) {
                            first = id;
                            continue;
                        }
                        try p.frame(.headers, end_headers, id, "\x08\x03103");
                        try p.frame(.headers, 0, id, "\x88\x40\x01");
                        try p.frame(.continuation, 0, id, "x");
                        try p.frame(.continuation, end_headers, id, "\x01y");
                        try p.frame(.data, 0, id, "sec");
                        try p.frame(.headers, end_headers | padded | prioritized, first, "\x02\x00\x00\x00\x00\x00\x88\xbe\x00\x00");
                        try p.frame(.data, padded, first, "\x03fir\x00\x00\x00");
                        try p.frame(@fromBackingInt(0xEE), 0xFF, 0, "unknown");
                        try p.frame(.data, end_stream, id, "ond");
                        try p.frame(.data, 0, first, "st");
                        try p.frame(.headers, end_headers | end_stream, first, "\x00\x01t\x01v");
                    } else if (std.mem.eql(u8, path, "/pinged")) {
                        try p.frame(.headers, end_headers | end_stream, id, if (pinged) "\x89" else "\x8d");
                    } else if (std.mem.eql(u8, path, "/refuse")) {
                        try p.frame(.reset, 0, id, &bigEndian(code_refused));
                    } else if (std.mem.eql(u8, path, "/reset")) {
                        try p.frame(.reset, 0, id, &bigEndian(2));
                    } else if (std.mem.eql(u8, path, "/split")) {
                        try p.frame(.headers, end_headers | end_stream, id, "\x88\x00\x01x\x04a\r\nb");
                    } else if (std.mem.eql(u8, path, "/leave")) {
                        try p.frame(.leave, 0, 0, &(bigEndian(id - 2) ++ bigEndian(0)));
                    } else if (std.mem.eql(u8, path, "/close")) return;
                },
                else => {},
            }
        }
    }

    fn accept(server: *Io.net.Server, canceled: *std.atomic.Value(u32)) void {
        const io = std.testing.io;
        while (true) {
            var stream = server.accept(io) catch return;
            defer stream.close(io);
            var in_buffer: [max_frame + 9]u8 = undefined;
            var out_buffer: [256]u8 = undefined;
            var in = stream.reader(io, &in_buffer);
            var out = stream.writer(io, &out_buffer);
            const p: Peer = .{ .out = &out.interface, .canceled = canceled };
            p.serve(&in.interface) catch {};
            // Being canceled is only reported once, so that another `accept` would wait forever.
            if (in.err) |err| if (err == error.Canceled) return;
            if (out.err) |err| if (err == error.Canceled) return;
        }
    }
};

const TestLink = struct {
    server: Io.net.Server,
    accepting: Io.Future(void),
    canceled: std.atomic.Value(u32) = .init(0),
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    buffers: [2][32 << 10]u8,
    http2: Http2,

    fn open() !*TestLink {
        const io = std.testing.io;
        const l = try std.testing.allocator.create(TestLink);
        l.canceled = .init(0);
        l.server = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        l.accepting = try io.concurrent(Peer.accept, .{ &l.server, &l.canceled });
        l.stream = try l.server.socket.address.connect(io, .{ .mode = .stream });
        l.reader = l.stream.reader(io, &l.buffers[0]);
        l.writer = l.stream.writer(io, &l.buffers[1]);
        l.http2 = .init(std.testing.allocator, io, &l.reader.interface, &l.writer.interface, null, 1000);
        try l.http2.start();
        return l;
    }

    fn close(l: *TestLink) void {
        const io = std.testing.io;
        l.http2.deinit();
        l.stream.close(io);
        l.accepting.cancel(io);
        l.server.deinit(io);
        std.testing.allocator.destroy(l);
    }

    fn get(l: *TestLink, arena: Allocator, path: []const u8, body: ?[]const u8) Error!Reply {
        return l.http2.request(arena, &.{.{ .name = ":path", .value = path }}, body);
    }
};

test "requests share a connection, whatever order their answers arrive in" {
    const io = std.testing.io;
    const l = try TestLink.open();
    defer l.close();
    var arenas: [2]std.heap.ArenaAllocator = @splat(.init(std.testing.allocator));
    defer for (&arenas) |*a| a.deinit();
    var one = try io.concurrent(TestLink.get, .{ l, arenas[0].allocator(), "/pair", null });
    const b = l.get(arenas[1].allocator(), "/pair", null);
    const a = try one.await(io);
    const replies = [_]Reply{ a, try b };
    const at = @intFromBool(std.mem.eql(u8, a.body, "second"));
    try std.testing.expectEqualStrings("first", replies[at].body);
    try std.testing.expectEqualStrings("second", replies[1 - at].body);
    for (replies) |r| {
        try std.testing.expectEqual(200, r.status);
        try std.testing.expectEqual(1, r.headers.len);
        try std.testing.expectEqualStrings("y", r.headers[0].value);
    }
    try std.testing.expectEqual(204, (try l.get(arenas[0].allocator(), "/pinged", null)).status);
}

test "a body waits for the peer to make room" {
    const l = try TestLink.open();
    defer l.close();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try l.get(arena.allocator(), "/pinged", null);
    const text = "a body that is longer than the window of ten bytes";
    try std.testing.expectEqualStrings(text, (try l.get(arena.allocator(), "/post", text)).body);
}

test "refused, reset, malformed and abandoned requests leave the connection working" {
    const io = std.testing.io;
    const l = try TestLink.open();
    defer l.close();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.Http2Refused, l.get(a, "/refuse", null));
    try std.testing.expectError(error.Http2StreamReset, l.get(a, "/reset", null));
    try std.testing.expectError(error.Http2ProtocolError, l.get(a, "/split", null));
    var hanging = try io.concurrent(TestLink.get, .{ l, a, "/hang", null });
    while (true) {
        l.http2.mutex.lockUncancelable(io);
        const is_open = l.http2.streams.items.len == 1;
        l.http2.mutex.unlock(io);
        if (is_open) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expectError(error.Canceled, hanging.cancel(io));
    try std.testing.expectEqual(204, (try l.get(a, "/pinged", null)).status);
    try std.testing.expectEqual(2, l.canceled.load(.monotonic));
    try std.testing.expect(l.http2.isUsable());
    try std.testing.expectError(error.Http2Refused, l.get(a, "/leave", null));
    try std.testing.expect(!l.http2.isUsable());
    try std.testing.expectError(error.Http2Refused, l.get(a, "/pinged", null));
}

test "a connection that closes fails its requests" {
    const l = try TestLink.open();
    defer l.close();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.ConnectionLost, l.get(arena.allocator(), "/close", null));
    try std.testing.expect(!l.http2.isUsable());
}
