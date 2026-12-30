const std = @import("std");
const platform = @import("../platform.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const HostName = Io.net.HostName;
const IpAddress = Io.net.IpAddress;
const Pool = @import("Pool.zig");
const Tls = @import("Tls.zig");

const Connection = @This();

pub const Head = struct { status: u16, headers: []const Header };

const max_head = 64 << 10;
const max_headers = 1000;
const max_interim = 10;
const socket_read_size = 64 << 10;
const tls_read_size = Tls.min_buffer_len + max_head;
const write_size = 4096;
const socket_write_size = 2 * Tls.min_buffer_len;

gpa: Allocator,
io: Io,
stream: Io.net.Stream,
socket_reader: Io.net.Stream.Reader,
socket_writer: Io.net.Stream.Writer,
tls: ?Tls = null,
buffer: []u8,
http: std.http.Reader = undefined,
body_buffer: [4096]u8 = undefined,
body: *Io.Reader = undefined,

pub fn isLoopback(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.ascii.endsWithIgnoreCase(host, ".localhost")) return true;
    const address = IpAddress.parse(withoutBrackets(host), 0) catch return false;
    return switch (address) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.eql(u8, &a.bytes, &(@as([15]u8, @splat(0)) ++ [1]u8{1})),
    };
}

fn withoutBrackets(host: []const u8) []const u8 {
    return if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
}

pub fn open(p: *Pool, uri: std.Uri) !*Connection {
    const is_secure = std.mem.eql(u8, uri.scheme, "https");
    var name_buffer: [HostName.max_len]u8 = undefined;
    const host = withoutBrackets(try (uri.host orelse return error.UriMissingHost).toRaw(&name_buffer));
    const port = uri.port orelse @as(u16, if (is_secure) 443 else 80);
    if (is_secure) try p.loadCertificates();
    const proxy = if (isLoopback(host)) null else if (is_secure) p.http.https_proxy else p.http.http_proxy;

    const c = try over(p, if (proxy) |x| try x.host.connect(p.io, x.port, .{ .mode = .stream }) else try connect(p.io, host, port));
    errdefer c.close();
    if (proxy) |x| try c.tunnel(x, host, port);
    if (is_secure) {
        try c.secure(p, host, false);
        if (c.tls.?.is_http2) return error.UnexpectedProtocol;
    }
    return c;
}

/// Closes the stream if it fails.
pub fn over(p: *Pool, stream: Io.net.Stream) Allocator.Error!*Connection {
    errdefer stream.close(p.io);
    const c = try p.gpa.create(Connection);
    errdefer p.gpa.destroy(c);
    const buffer = try p.gpa.alloc(u8, socket_read_size + tls_read_size + write_size + socket_write_size);
    // On Windows, sockets of the standard library are not ones of Winsock, which has this option.
    if (!platform.is_windows) std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1))) catch {};
    c.* = .{
        .gpa = p.gpa,
        .io = p.io,
        .stream = stream,
        .socket_reader = stream.reader(p.io, buffer[0..socket_read_size]),
        .socket_writer = stream.writer(p.io, buffer[socket_read_size + tls_read_size + write_size ..]),
        .buffer = buffer,
    };
    return c;
}

fn connect(io: Io, host: []const u8, port: u16) !Io.net.Stream {
    if (IpAddress.parse(host, port)) |address| return address.connect(io, .{ .mode = .stream }) else |_| {}
    return (try HostName.init(host)).connect(io, port, .{ .mode = .stream });
}

fn tunnel(c: *Connection, proxy: *const std.http.Client.Proxy, host: []const u8, port: u16) !void {
    if (proxy.protocol != .plain or !proxy.supports_connect) return error.UnsupportedProxy;
    const w = &c.socket_writer.interface;
    const name = if (std.mem.findScalar(u8, host, ':') == null) [2][]const u8{ "", "" } else [2][]const u8{ "[", "]" };
    try w.print("CONNECT {s}{s}{s}:{d} HTTP/1.1\r\nHost: {s}{s}{s}:{d}\r\n", .{ name[0], host, name[1], port, name[0], host, name[1], port });
    if (proxy.authorization) |a| try w.print("Proxy-Authorization: {s}\r\n", .{a});
    try w.writeAll("\r\n");
    try w.flush();
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const head = try c.readHead(arena.allocator());
    if (head.status / 100 != 2) return error.ProxyRefused;
}

/// Needs `Pool.loadCertificates` first.
pub fn secure(c: *Connection, p: *Pool, host: []const u8, offers_http2: bool) error{ Canceled, TlsInitializationFailed }!void {
    const tls_read = c.buffer[socket_read_size..][0..tls_read_size];
    const tls_write = c.buffer[socket_read_size + tls_read_size ..][0..write_size];
    var entropy: [Tls.Options.entropy_len]u8 = undefined;
    p.io.random(&entropy);
    c.tls = Tls.init(&c.socket_reader.interface, &c.socket_writer.interface, .{
        .host = host,
        .ca = .{ .gpa = p.gpa, .io = p.io, .lock = &p.http.ca_bundle_lock, .bundle = &p.http.ca_bundle },
        .read_buffer = tls_read,
        .write_buffer = tls_write,
        .entropy = &entropy,
        .realtime_now = p.http.now.?,
        .offers_http2 = offers_http2,
        .allow_truncation_attacks = true,
    }) catch |err| return if (err == error.Canceled) error.Canceled else error.TlsInitializationFailed;
}

pub fn close(c: *Connection) void {
    c.stream.close(c.io);
    c.gpa.free(c.buffer);
    c.gpa.destroy(c);
}

pub fn wasCanceled(c: *const Connection) bool {
    if (c.socket_reader.err) |err| if (err == error.Canceled) return true;
    if (c.socket_writer.err) |err| if (err == error.Canceled) return true;
    return false;
}

pub fn interrupt(c: *Connection) void {
    c.stream.shutdown(c.io, .both) catch {};
}

pub fn input(c: *Connection) *Io.Reader {
    return if (c.tls) |*t| &t.reader else &c.socket_reader.interface;
}

pub fn output(c: *Connection) *Io.Writer {
    return if (c.tls) |*t| &t.writer else &c.socket_writer.interface;
}

pub fn flush(c: *Connection) Io.Writer.Error!void {
    if (c.tls) |*t| try t.writer.flush();
    try c.socket_writer.interface.flush();
}

pub fn readHead(c: *Connection, arena: Allocator) !Head {
    return parseHead(arena, c.input());
}

fn parseHead(arena: Allocator, in: *Io.Reader) !Head {
    var left: usize = max_head;
    const first = try takeLine(in, &left);
    _, const rest = std.mem.cutScalar(u8, first, ' ') orelse return error.InvalidHead;
    if (rest.len < 3 or (rest.len > 3 and rest[3] != ' ')) return error.InvalidHead;
    for (rest[0..3]) |x| if (!std.ascii.isDigit(x)) return error.InvalidHead;
    const status = std.fmt.parseInt(u16, rest[0..3], 10) catch return error.InvalidHead;
    var headers: std.ArrayList(Header) = .empty;
    while (true) {
        const line = try takeLine(in, &left);
        if (line.len == 0) return .{ .status = status, .headers = headers.items };
        if (headers.items.len == max_headers) return error.InvalidHead;
        const name, const value = std.mem.cutScalar(u8, line, ':') orelse return error.InvalidHead;
        if (name.len == 0 or std.mem.findAny(u8, name, " \t") != null) return error.InvalidHead;
        try headers.append(arena, .{ .name = try arena.dupe(u8, name), .value = try arena.dupe(u8, std.mem.trim(u8, value, " \t")) });
    }
}

fn takeLine(in: *Io.Reader, left: *usize) ![]const u8 {
    const line = in.takeDelimiterInclusive('\n') catch |err| return if (err == error.StreamTooLong) error.InvalidHead else err;
    if (line.len > left.*) return error.InvalidHead;
    left.* -= line.len;
    const text = std.mem.cutSuffix(u8, line[0 .. line.len - 1], "\r") orelse line[0 .. line.len - 1];
    return if (std.mem.findAny(u8, text, "\r\x00") == null) text else error.InvalidHead;
}

pub fn request(p: *Pool, arena: Allocator, r: Pool.Request, out: *?*Connection) !Pool.Reply {
    const c = try open(p, r.uri);
    errdefer c.close();
    const w = c.output();
    try w.print("{t} {f} HTTP/1.1\r\nHost: {f}\r\nUser-Agent: {s}\r\nAccept-Encoding: identity\r\n", .{
        r.method, r.uri.fmt(.{ .path = true, .query = true }), r.uri.fmt(.{ .authority = true }), r.user_agent,
    });
    if (try Pool.authorization(arena, r.uri)) |value| try w.print("Authorization: {s}\r\n", .{value});
    for (r.headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    try w.writeAll("\r\n");
    try c.flush();

    const head = for (0..max_interim) |_| {
        const head = try c.readHead(arena);
        if (head.status >= 200) break head;
    } else return error.InvalidHead;
    const reply: Pool.Reply = .{ .status = head.status, .headers = head.headers, .body = "" };
    if (head.status == 200) {
        try c.startBody(head.headers);
        out.* = c;
    } else c.close();
    return reply;
}

fn startBody(c: *Connection, headers: []const Header) !void {
    var transfer: std.http.TransferEncoding = .none;
    var length: ?u64 = null;
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) {
            if (!std.ascii.eqlIgnoreCase(h.value, "chunked")) return error.UnsupportedTransferEncoding;
            transfer = .chunked;
        } else if (std.ascii.eqlIgnoreCase(h.name, "content-length")) {
            length = std.fmt.parseInt(u64, h.value, 10) catch return error.InvalidHead;
        } else if (std.ascii.eqlIgnoreCase(h.name, "content-encoding")) {
            if (!std.ascii.eqlIgnoreCase(h.value, "identity")) return error.UnsupportedCompression;
        }
    }
    c.http = .{ .in = c.input(), .interface = undefined, .state = .received_head, .max_head_len = max_head, .side = .response };
    c.body = c.http.bodyReader(&c.body_buffer, transfer, length);
}

test isLoopback {
    for ([_][]const u8{ "localhost", "a.LOCALHOST", "127.0.0.1", "127.9.9.9", "[::1]" }) |h| try std.testing.expect(isLoopback(h));
    for ([_][]const u8{ "127.example.com", "128.0.0.1", "[::2]", "localhost.com", "" }) |h| try std.testing.expect(!isLoopback(h));
}

test "damaged heads are refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const good = "HTTP/1.1 101 Switching\r\nUpgrade: websocket\r\nA:  b \r\n\r\nrest";
    var in: Io.Reader = .fixed(good);
    const head = try parseHead(arena.allocator(), &in);
    try std.testing.expectEqual(101, head.status);
    try std.testing.expectEqualStrings("b", head.headers[1].value);
    try std.testing.expectEqualStrings("rest", in.buffered());
    for ([_][]const u8{ "", "\r\n\r\n", "HTTP/1.1\r\n\r\n", "HTTP/1.1 1x1 \r\n\r\n", "HTTP/1.1 +12 \r\n\r\n", "HTTP/1.1 200 OK\r\nno colon\r\n\r\n", "HTTP/1.1 200 OK\r\nA : b\r\n\r\n", "HTTP/1.1 200 OK\r\nA: b\r\n" }) |bad| {
        in = .fixed(bad);
        if (parseHead(arena.allocator(), &in)) |_| return error.Accepted else |_| {}
    }
    var prng: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const random = prng.random();
    for (0..20_000) |_| {
        var bytes = good.*;
        for (0..random.uintLessThan(usize, 5)) |_| bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8);
        in = .fixed(bytes[0..random.intRangeAtMost(usize, 0, bytes.len)]);
        _ = parseHead(arena.allocator(), &in) catch {};
        _ = arena.reset(.retain_capacity);
    }
}
