const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const HostName = Io.net.HostName;
const Connection = @import("Connection.zig");
const Http2 = @import("Http2.zig");
const Tls = @import("Tls.zig");
const Cache = @import("Cache.zig");

const Pool = @This();

pub const Reply = Http2.Reply;

pub const Request = struct {
    method: std.http.Method,
    uri: std.Uri,
    headers: []const Header,
    user_agent: []const u8,
    body: ?[]const u8,
    stream: ?*?*Connection = null,

    fn isSafe(r: *const Request) bool {
        return r.method == .GET or r.method == .HEAD;
    }
};

const accept_encoding = "gzip, deflate";
const max_body = 32 << 20;
const max_head = 64 << 10;
const max_idle_links = 8;
const max_idle: Io.Duration = .fromSeconds(120);
const max_attempts = 3;

gpa: Allocator,
io: Io,
http: std.http.Client,
cache: ?*Cache = null,
mutex: Io.Mutex = .init,
changed: Io.Condition = .init,
hosts: std.StringHashMapUnmanaged(*Host) = .empty,

const Host = struct {
    name: HostName,
    port: u16,
    shared: ?*Shared = null,
    idle: std.ArrayList(*Link) = .empty,
    is_http1: bool = false,
    connecting: bool = false,
    attempts: u32 = 0,
    failure: ?anyerror = null,
};

const Shared = struct {
    link: *Link,
    http2: Http2,
    refs: u32 = 1,
    retired: bool,

    fn destroy(s: *Shared, gpa: Allocator) void {
        s.http2.deinit();
        s.link.close();
        gpa.destroy(s);
    }
};

const Lease = union(enum) {
    shared: *Shared,
    own: struct { link: *Link, reused: bool },
};

pub fn init(gpa: Allocator, io: Io) Pool {
    return .{ .gpa = gpa, .io = io, .http = .{ .allocator = gpa, .io = io, .read_buffer_size = max_head } };
}

pub fn deinit(p: *Pool) void {
    var it = p.hosts.iterator();
    while (it.next()) |entry| {
        const host = entry.value_ptr.*;
        if (host.shared) |s| s.destroy(p.gpa);
        for (host.idle.items) |link| link.close();
        host.idle.deinit(p.gpa);
        p.gpa.destroy(host);
        p.gpa.free(entry.key_ptr.*);
    }
    p.hosts.deinit(p.gpa);
    p.http.deinit();
}

pub fn send(p: *Pool, arena: Allocator, request: Request) !Reply {
    if (request.stream) |out| return Connection.request(p, arena, request, out);
    if (!std.ascii.eqlIgnoreCase(request.uri.scheme, "https") or p.http.https_proxy != null) return p.sendWithStd(arena, request);
    const host = try p.find(request.uri);
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        const may_retry = attempt < max_attempts;
        switch (try p.reuse(host) orelse try p.connect(host)) {
            .shared => |s| {
                defer p.release(s);
                const reply = sendHttp2(&s.http2, arena, request) catch |err| switch (err) {
                    error.Http2Refused => |e| if (may_retry) continue else return e,
                    error.ConnectionLost => |e| if (may_retry and request.isSafe()) continue else return e,
                    else => |e| return e,
                };
                return .{ .status = reply.status, .headers = reply.headers, .body = try decompress(arena, reply), .is_complete = hasWholeBody(reply) };
            },
            .own => |own| {
                var state: Exchange = .unanswered;
                const reply = own.link.exchange(arena, request, &state) catch |err| {
                    defer own.link.close();
                    if (own.link.wasCanceled()) return error.Canceled;
                    if (may_retry and own.reused and state == .unanswered and request.isSafe()) continue;
                    return err;
                };
                if (state == .reusable) p.keep(host, own.link) else own.link.close();
                return reply;
            },
        }
    }
}

fn find(p: *Pool, uri: std.Uri) !*Host {
    var buffer: [HostName.max_len]u8 = undefined;
    const name = try HostName.fromUri(uri, &buffer);
    const port = uri.port orelse 443;
    var key_buffer: [HostName.max_len + 8]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buffer, "{s}:{d}", .{ name.bytes, port }) catch unreachable;
    for (key) |*c| c.* = std.ascii.toLower(c.*);

    try p.mutex.lock(p.io);
    defer p.mutex.unlock(p.io);
    if (p.hosts.get(key)) |host| return host;
    const kept = try p.gpa.dupe(u8, key);
    errdefer p.gpa.free(kept);
    const host = try p.gpa.create(Host);
    errdefer p.gpa.destroy(host);
    host.* = .{ .name = .{ .bytes = kept[0..name.bytes.len] }, .port = port };
    try p.hosts.put(p.gpa, kept, host);
    return host;
}

fn reuse(p: *Pool, host: *Host) !?Lease {
    try p.mutex.lock(p.io);
    defer p.mutex.unlock(p.io);
    while (true) {
        if (host.shared) |s| {
            if (s.http2.isUsable()) {
                s.refs += 1;
                return .{ .shared = s };
            }
            host.shared = null;
            s.retired = true;
            if (s.refs == 0) s.destroy(p.gpa);
        }
        while (host.idle.pop()) |link| {
            if (link.used.durationTo(Io.Clock.boot.now(p.io)).nanoseconds < max_idle.nanoseconds) return .{ .own = .{ .link = link, .reused = true } };
            link.close();
        }
        if (host.is_http1) return null;
        if (!host.connecting) {
            host.connecting = true;
            return null;
        }
        const attempt = host.attempts;
        while (host.attempts == attempt) try p.changed.wait(p.io, &p.mutex);
        if (host.failure) |err| return err;
    }
}

fn connect(p: *Pool, host: *Host) !Lease {
    const result = p.open(host);
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    if (host.connecting) {
        host.connecting = false;
        host.attempts +%= 1;
        host.failure = if (result) |_| null else |err| if (err == error.Canceled) null else err;
        p.changed.broadcast(p.io);
    }
    const lease = try result;
    switch (lease) {
        .shared => |s| {
            s.retired = host.shared != null;
            if (!s.retired) host.shared = s;
        },
        .own => host.is_http1 = true,
    }
    return lease;
}

fn open(p: *Pool, host: *Host) anyerror!Lease {
    try p.loadCertificates();
    const link = try Link.open(p, host.name, host.port);
    errdefer link.close();
    if (!link.tls.is_http2) return .{ .own = .{ .link = link, .reused = false } };
    const s = try p.gpa.create(Shared);
    errdefer p.gpa.destroy(s);
    s.* = .{
        .link = link,
        .http2 = .init(p.gpa, p.io, &link.tls.reader, &link.tls.writer, &link.writer.interface, max_body),
        .retired = false,
    };
    errdefer s.http2.deinit();
    s.http2.start() catch |err| return if (link.wasCanceled()) error.Canceled else err;
    return .{ .shared = s };
}

fn release(p: *Pool, s: *Shared) void {
    p.mutex.lockUncancelable(p.io);
    s.refs -= 1;
    const is_last = s.retired and s.refs == 0;
    p.mutex.unlock(p.io);
    if (is_last) s.destroy(p.gpa);
}

fn keep(p: *Pool, host: *Host, link: *Link) void {
    link.used = Io.Clock.boot.now(p.io);
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    if (host.idle.items.len < max_idle_links) if (host.idle.append(p.gpa, link)) return else |_| {};
    link.close();
}

pub fn loadCertificates(p: *Pool) !void {
    const http = &p.http;
    {
        try http.ca_bundle_lock.lockShared(p.io);
        defer http.ca_bundle_lock.unlockShared(p.io);
        if (http.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(p.gpa);
    const now = Io.Clock.real.now(p.io);
    bundle.rescan(p.gpa, p.io, now) catch |err| return if (err == error.Canceled) error.Canceled else error.CertificateBundleLoadFailure;
    try http.ca_bundle_lock.lock(p.io);
    defer http.ca_bundle_lock.unlock(p.io);
    if (http.now != null) return;
    http.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &http.ca_bundle, &bundle);
}

const Exchange = enum { unanswered, answered, reusable };

const Link = struct {
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    tls: Tls,
    buffer: []u8,
    used: Io.Timestamp,

    const socket_read_size = 64 << 10;
    const tls_read_size = Tls.min_buffer_len + max_head;
    const tls_write_size = 4096;
    const socket_write_size = 2 * Tls.min_buffer_len;

    fn open(p: *Pool, name: HostName, port: u16) !*Link {
        const link = try p.gpa.create(Link);
        errdefer p.gpa.destroy(link);
        const buffer = try p.gpa.alloc(u8, socket_read_size + tls_read_size + tls_write_size + socket_write_size);
        errdefer p.gpa.free(buffer);
        const stream = try name.connect(p.io, port, .{ .mode = .stream });
        errdefer stream.close(p.io);
        std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1))) catch {};
        const tls_read = buffer[socket_read_size..][0..tls_read_size];
        const tls_write = buffer[socket_read_size + tls_read_size ..][0..tls_write_size];
        const socket_write = buffer[socket_read_size + tls_read_size + tls_write_size ..];
        link.* = .{
            .gpa = p.gpa,
            .io = p.io,
            .stream = stream,
            .reader = stream.reader(p.io, buffer[0..socket_read_size]),
            .writer = stream.writer(p.io, socket_write),
            .tls = undefined,
            .buffer = buffer,
            .used = Io.Clock.boot.now(p.io),
        };
        var entropy: [Tls.Options.entropy_len]u8 = undefined;
        p.io.random(&entropy);
        link.tls = Tls.init(&link.reader.interface, &link.writer.interface, .{
            .host = .{ .explicit = name.bytes },
            .ca = .{ .bundle = .{ .gpa = p.gpa, .io = p.io, .lock = &p.http.ca_bundle_lock, .bundle = &p.http.ca_bundle } },
            .read_buffer = tls_read,
            .write_buffer = tls_write,
            .entropy = &entropy,
            .realtime_now = p.http.now.?,
            .allow_truncation_attacks = true,
        }) catch |err| return if (err == error.Canceled or link.wasCanceled()) error.Canceled else error.TlsInitializationFailed;
        return link;
    }

    fn close(link: *Link) void {
        link.stream.close(link.io);
        link.gpa.free(link.buffer);
        link.gpa.destroy(link);
    }

    fn wasCanceled(link: *const Link) bool {
        if (link.reader.err) |err| if (err == error.Canceled) return true;
        if (link.writer.err) |err| if (err == error.Canceled) return true;
        return false;
    }

    fn exchange(link: *Link, arena: Allocator, request: Request, state: *Exchange) !Reply {
        const w = &link.tls.writer;
        try w.print("{t} {f} HTTP/1.1\r\nhost: {f}\r\nuser-agent: {s}\r\naccept-encoding: " ++ accept_encoding ++ "\r\n", .{
            request.method, request.uri.fmt(.{ .path = true, .query = true }), request.uri.fmt(.{ .authority = true }), request.user_agent,
        });
        if (try authorization(arena, request.uri)) |value| try w.print("authorization: {s}\r\n", .{value});
        for (request.headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
        if (request.body) |body| try w.print("content-length: {d}\r\n", .{body.len});
        try w.writeAll("\r\n");
        if (request.body) |body| try w.writeAll(body);
        try w.flush();
        try link.writer.interface.flush();

        var reader: std.http.Reader = .{ .in = &link.tls.reader, .interface = undefined, .state = .ready, .max_head_len = max_head, .side = .response };
        const head = while (true) {
            const head: std.http.Client.Response.Head = try .parse(try reader.receiveHead());
            state.* = .answered;
            if (@backingInt(head.status) >= 200) break head;
        };
        const status: u16 = @backingInt(head.status);
        const headers = try copyHeaders(arena, head);
        const is_empty = request.method == .HEAD or status == 204 or status == 304;
        const is_framed = is_empty or head.content_length != null or head.transfer_encoding == .chunked;
        var body: []const u8 = "";
        if (!is_empty) {
            try checkEncoding(head.content_encoding);
            const window = try arena.alloc(u8, std.compress.flate.max_window_len);
            var transfer: [4096]u8 = undefined;
            var inflate: std.http.Decompress = undefined;
            const from = reader.bodyReaderDecompressing(&transfer, head.transfer_encoding, head.content_length, head.content_encoding, &inflate, window);
            body = from.allocRemaining(arena, .limited(max_body)) catch |err| return if (err == error.ReadFailed) reader.body_err orelse err else err;
            if (is_framed and reader.state != .ready) _ = reader.interface.discardRemaining() catch {};
        }
        const has_stray_body = status == 204 and (head.content_length orelse 0) > 0;
        if (is_framed and head.keep_alive and !has_stray_body and (is_empty or reader.state == .ready)) state.* = .reusable;
        return .{ .status = status, .headers = headers, .body = body, .is_complete = is_empty or (is_framed and reader.state == .ready) };
    }
};

fn hasWholeBody(reply: Reply) bool {
    const text = Cache.valueOf(reply.headers, "content-length") orelse return true;
    return reply.body.len == std.fmt.parseInt(usize, text, 10) catch return false;
}

fn copyHeaders(arena: Allocator, head: std.http.Client.Response.Head) Allocator.Error![]const Header {
    var out: std.ArrayList(Header) = .empty;
    var it = head.iterateHeaders();
    while (it.next()) |h| try out.append(arena, .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) });
    return out.items;
}

pub fn authorization(arena: Allocator, uri: std.Uri) Allocator.Error!?[]const u8 {
    if (uri.user == null and uri.password == null) return null;
    const basic = std.http.Client.basic_authorization;
    return basic.value(uri, try arena.alloc(u8, basic.valueLengthFromUri(uri)));
}

fn checkEncoding(encoding: std.http.ContentEncoding) error{UnsupportedCompression}!void {
    switch (encoding) {
        .identity, .gzip, .deflate => {},
        else => return error.UnsupportedCompression,
    }
}

fn decompress(arena: Allocator, reply: Reply) ![]const u8 {
    if (reply.body.len == 0) return "";
    const encoding = for (reply.headers) |h| {
        if (std.mem.eql(u8, h.name, "content-encoding")) break std.http.ContentEncoding.fromString(h.value) orelse return error.UnsupportedCompression;
    } else return reply.body;
    try checkEncoding(encoding);
    var in: Io.Reader = .fixed(reply.body);
    var inflate: std.http.Decompress = undefined;
    return inflate.init(&in, try arena.alloc(u8, std.compress.flate.max_window_len), encoding).allocRemaining(arena, .limited(max_body));
}

fn sendHttp2(http2: *Http2, arena: Allocator, request: Request) !Reply {
    var headers: std.ArrayList(Header) = .empty;
    try headers.appendSlice(arena, &.{
        .{ .name = ":method", .value = @tagName(request.method) },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":authority", .value = try std.fmt.allocPrint(arena, "{f}", .{request.uri.fmt(.{ .authority = true })}) },
        .{ .name = ":path", .value = try std.fmt.allocPrint(arena, "{f}", .{request.uri.fmt(.{ .path = true, .query = true })}) },
        .{ .name = "user-agent", .value = request.user_agent },
        .{ .name = "accept-encoding", .value = accept_encoding },
    });
    if (try authorization(arena, request.uri)) |value| try headers.append(arena, .{ .name = "authorization", .value = value });
    for (request.headers) |h| {
        const name = try std.ascii.allocLowerString(arena, h.name);
        const forbidden = for ([_][]const u8{ "connection", "host", "keep-alive", "proxy-connection", "te", "transfer-encoding", "upgrade" }) |f| {
            if (std.mem.eql(u8, name, f)) break true;
        } else false;
        if (!forbidden) try headers.append(arena, .{ .name = name, .value = h.value });
    }
    if (request.body) |body| try headers.append(arena, .{ .name = "content-length", .value = try std.fmt.allocPrint(arena, "{d}", .{body.len}) });
    return http2.request(arena, headers.items, request.body);
}

fn sendWithStd(p: *Pool, arena: Allocator, options: Request) !Reply {
    var request = try p.http.request(options.method, options.uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{
            .user_agent = .{ .override = options.user_agent },
            .accept_encoding = .{ .override = accept_encoding },
        },
        .extra_headers = options.headers,
    });
    defer request.deinit();
    if (options.body) |body| try request.sendBodyComplete(try arena.dupe(u8, body)) else try request.sendBodiless();
    var response = try request.receiveHead(&.{});
    const status: u16 = @backingInt(response.head.status);
    const headers = try copyHeaders(arena, response.head);
    const framed = response.head.content_length != null or response.head.transfer_encoding == .chunked;
    if (options.method == .HEAD or status == 204 or status == 304) {
        request.reader.state = .ready;
        if (status == 204 and (response.head.content_length orelse 0) > 0) request.connection.?.closing = true;
        return .{ .status = status, .headers = headers, .body = "", .is_complete = true };
    }
    if (status / 100 == 3 and response.head.location != null) {
        if (framed) _ = response.reader(&.{}).discardRemaining() catch {};
        return .{ .status = status, .headers = headers, .body = "", .is_complete = framed };
    }
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var transfer_buffer: [4096]u8 = undefined;
    var inflate: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &inflate, window);
    const body = reader.allocRemaining(arena, .limited(max_body)) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => |e| return e,
    };
    if (framed and request.reader.state != .ready) _ = request.reader.interface.discardRemaining() catch {};
    return .{ .status = status, .headers = headers, .body = body, .is_complete = framed and request.reader.state == .ready };
}
