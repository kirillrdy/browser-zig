const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = std.http.Header;
const Pool = @import("Pool.zig");
const Cookies = @import("../Cookies.zig");

const Cache = @This();

pub const Mode = enum { default, no_store, reload, no_cache, force_cache, only_if_cached };

const magic = "BZHTTP01";
const head_size = 32;
const max_file = 40 << 20;
const private_dir: Io.Dir.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);
const touch_after = 10 * std.time.ms_per_min;
const leftover_after = 10 * std.time.ms_per_min;
const forever = std.math.maxInt(i64);

gpa: Allocator,
io: Io,
dir: Io.Dir,
limit: u64 = 512 << 20,
size: std.atomic.Value(u64) = .init(0),
is_sweeping: std.atomic.Value(bool) = .init(false),
mutex: Io.Mutex = .init,
sweeper: ?Io.Future(void) = null,

pub fn open(gpa: Allocator, io: Io, path: []const u8) !*Cache {
    var parent = try Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = private_dir, .open_options = .{ .iterate = true } });
    defer parent.close(io);
    var dir = try parent.createDirPathOpen(io, "http", .{ .permissions = private_dir, .open_options = .{ .iterate = true } });
    errdefer dir.close(io);
    dir.setPermissions(io, private_dir) catch {};
    const c = try gpa.create(Cache);
    c.* = .{ .gpa = gpa, .io = io, .dir = dir };
    c.startSweep();
    return c;
}

pub fn close(c: *Cache) void {
    if (c.sweeper) |*s| s.await(c.io);
    c.dir.close(c.io);
    c.gpa.destroy(c);
}

fn now(c: *const Cache) i64 {
    return Io.Clock.real.now(c.io).toMilliseconds();
}

const Name = [32]u8;

fn nameOf(key: []const u8) Name {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
    return std.fmt.bytesToHex(digest[0..16].*, .lower);
}

pub const Entry = struct {
    requested: i64,
    received: i64,
    status: u16,
    varies: []const Header,
    headers: []const Header,
    body: []const u8,

    fn freshness(e: *const Entry) i64 {
        return lifetime(e.status, e.headers, e.received);
    }

    fn age(e: *const Entry, at: i64) i64 {
        return ageOf(e.headers, e.requested, e.received) +| @max(0, at -| e.received);
    }

    fn isFresh(e: *const Entry, at: i64) bool {
        return at >= e.received and e.freshness() > e.age(at);
    }

    fn suits(e: *const Entry, request: []const Header) bool {
        for (e.varies) |v| {
            if (std.mem.eql(u8, v.name, "*")) return false;
            if (!std.mem.eql(u8, valueOf(request, v.name) orelse "", v.value)) return false;
        }
        return true;
    }
};

pub fn valueOf(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return std.mem.trim(u8, h.value, " \t");
    return null;
}

const Directive = struct { name: []const u8, value: ?[]const u8 };

const Directives = struct {
    rest: []const u8,

    fn next(d: *Directives) ?Directive {
        while (d.rest.len > 0) {
            var is_quoted = false;
            var i: usize = 0;
            while (i < d.rest.len) : (i += 1) switch (d.rest[i]) {
                '"' => is_quoted = !is_quoted,
                '\\' => if (is_quoted) {
                    i = @min(i + 1, d.rest.len - 1);
                },
                ',' => if (!is_quoted) break,
                else => {},
            };
            const item = std.mem.trim(u8, d.rest[0..i], " \t");
            d.rest = d.rest[@min(i + 1, d.rest.len)..];
            if (item.len == 0) continue;
            const at = std.mem.findScalar(u8, item, '=') orelse return .{ .name = item, .value = null };
            return .{ .name = std.mem.trim(u8, item[0..at], " \t"), .value = std.mem.trim(u8, item[at + 1 ..], " \t") };
        }
        return null;
    }
};

fn directive(headers: []const Header, name: []const u8) ?Directive {
    for (headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "cache-control")) continue;
        var it: Directives = .{ .rest = h.value };
        while (it.next()) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return d;
    }
    return null;
}

fn secondsOf(text: []const u8) ?i64 {
    if (text.len == 0) return null;
    for (text) |x| if (!std.ascii.isDigit(x)) return null;
    return std.fmt.parseInt(i64, text, 10) catch std.math.maxInt(i32);
}

fn lifetime(status: u16, headers: []const Header, received: i64) i64 {
    if (directive(headers, "no-cache") != null or directive(headers, "no-store") != null) return 0;
    if (std.ascii.eqlIgnoreCase(valueOf(headers, "pragma") orelse "", "no-cache")) return 0;
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "vary") and std.mem.eql(u8, std.mem.trim(u8, h.value, " \t"), "*")) return 0;
    if (directive(headers, "max-age")) |d| if (secondsOf(d.value orelse "")) |s| return s *| 1000;
    const date = if (valueOf(headers, "date")) |t| (if (Cookies.parseDate(t)) |s| s * 1000 else received) else received;
    if (valueOf(headers, "expires")) |t| return @max(0, (Cookies.parseDate(t) orelse return 0) * 1000 - date);
    const must_ask = directive(headers, "must-revalidate") != null;
    if ((status == 200 or status == 203) and !must_ask) if (valueOf(headers, "last-modified")) |t| if (Cookies.parseDate(t)) |s| if (s * 1000 <= date) return @divFloor(date - s * 1000, 10);
    return switch (status) {
        300, 301, 308, 410 => forever,
        else => 0,
    };
}

fn ageOf(headers: []const Header, requested: i64, received: i64) i64 {
    const date = if (valueOf(headers, "date")) |t| (if (Cookies.parseDate(t)) |s| s * 1000 else received) else received;
    const given = (secondsOf(valueOf(headers, "age") orelse "") orelse 0) *| 1000;
    return @max(0, received - date, given) +| @max(0, received -| requested);
}

pub fn freshUntil(status: u16, headers: []const Header, requested: i64, received: i64) i64 {
    return received +| @max(0, lifetime(status, headers, received) -| ageOf(headers, requested, received));
}

fn mayStore(request: []const Header, reply: *const Pool.Reply) bool {
    if (!reply.is_complete or reply.status < 200 or reply.status == 206 or reply.status == 304 or reply.status > 599) return false;
    return directive(reply.headers, "no-store") == null and directive(request, "no-store") == null and reply.body.len + (1 << 20) < max_file;
}

const Writer = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn number(w: *Writer, T: type, n: T) Allocator.Error!void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, n, .little);
        try w.out.appendSlice(w.a, &bytes);
    }

    fn text(w: *Writer, t: []const u8) Allocator.Error!void {
        try w.number(u32, @intCast(t.len));
        try w.out.appendSlice(w.a, t);
    }

    fn list(w: *Writer, headers: []const Header) Allocator.Error!void {
        try w.number(u32, @intCast(headers.len));
        for (headers) |h| {
            try w.text(h.name);
            try w.text(h.value);
        }
    }
};

const Reader = struct {
    bytes: []const u8,

    fn take(r: *Reader, n: usize) error{Malformed}![]const u8 {
        if (n > r.bytes.len) return error.Malformed;
        defer r.bytes = r.bytes[n..];
        return r.bytes[0..n];
    }

    fn number(r: *Reader, T: type) error{Malformed}!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn text(r: *Reader) error{Malformed}![]const u8 {
        return r.take(try r.number(u32));
    }

    fn list(r: *Reader, a: Allocator) ![]const Header {
        const n = try r.number(u32);
        if (n > r.bytes.len / 8) return error.Malformed;
        const out = try a.alloc(Header, n);
        for (out) |*h| {
            h.name = try r.text();
            h.value = try r.text();
            if (h.name.len == 0 or std.mem.findAny(u8, h.name, "\r\n:") != null or std.mem.findAny(u8, h.value, "\r\n") != null) return error.Malformed;
        }
        return out;
    }
};

fn encode(a: Allocator, key: []const u8, e: *const Entry) Allocator.Error![]const u8 {
    var w: Writer = .{ .a = a };
    try w.out.appendNTimes(a, 0, head_size);
    try w.text(key);
    try w.number(i64, e.requested);
    try w.number(i64, e.received);
    try w.number(u16, e.status);
    try w.list(e.varies);
    try w.list(e.headers);
    const head = w.out.items[0..head_size];
    @memcpy(head[0..8], magic);
    std.mem.writeInt(u32, head[8..12], @intCast(w.out.items.len - head_size), .little);
    std.mem.writeInt(u32, head[12..16], @intCast(e.body.len), .little);
    std.mem.writeInt(u64, head[16..24], std.hash.XxHash3.hash(0, e.body), .little);
    std.mem.writeInt(u64, head[24..32], checksum(w.out.items), .little);
    return w.out.items;
}

fn checksum(bytes: []const u8) u64 {
    return std.hash.XxHash3.hash(std.hash.XxHash3.hash(0, bytes[0..24]), bytes[head_size..]);
}

pub fn decode(a: Allocator, bytes: []const u8, key: ?[]const u8) !struct { []const u8, Entry } {
    if (bytes.len < head_size or !std.mem.eql(u8, bytes[0..8], magic)) return error.Malformed;
    const size: usize = std.mem.readInt(u32, bytes[8..12], .little);
    const body_size: usize = std.mem.readInt(u32, bytes[12..16], .little);
    if (bytes.len != head_size + size + body_size) return error.Malformed;
    const body = bytes[head_size + size ..];
    if (std.mem.readInt(u64, bytes[24..32], .little) != checksum(bytes[0 .. head_size + size])) return error.Malformed;
    if (std.mem.readInt(u64, bytes[16..24], .little) != std.hash.XxHash3.hash(0, body)) return error.Malformed;
    var r: Reader = .{ .bytes = bytes[head_size..][0..size] };
    const own = try r.text();
    if (key) |k| if (!std.mem.eql(u8, own, k)) return error.Malformed;
    const e: Entry = .{ .requested = try r.number(i64), .received = try r.number(i64), .status = try r.number(u16), .varies = try r.list(a), .headers = try r.list(a), .body = body };
    if (r.bytes.len != 0 or e.status < 200 or e.status > 599) return error.Malformed;
    return .{ own, e };
}

fn read(c: *Cache, a: Allocator, key: []const u8) Allocator.Error!?Entry {
    const name = nameOf(key);
    const bytes = c.dir.readFileAlloc(c.io, &name, a, .limited(max_file)) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    _, const e = decode(a, bytes, key) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        c.remove(key);
        return null;
    };
    c.touch(&name);
    return e;
}

fn touch(c: *Cache, name: *const Name) void {
    const file = c.dir.openFile(c.io, name, .{}) catch return;
    defer file.close(c.io);
    const stat = file.stat(c.io) catch return;
    if (c.now() -| stat.mtime.toMilliseconds() > touch_after) file.setTimestampsNow(c.io) catch {};
}

pub fn remove(c: *Cache, key: []const u8) void {
    const name = nameOf(key);
    c.dir.deleteFile(c.io, &name) catch {};
}

fn write(c: *Cache, a: Allocator, key: []const u8, e: *const Entry) Allocator.Error!void {
    const head = try encode(a, key, e);
    c.writeFile(&nameOf(key), head, e.body) catch return;
    const size = head.len + e.body.len;
    if (c.size.fetchAdd(size, .monotonic) + size > c.limit) c.startSweep();
}

fn writeFile(c: *Cache, name: *const Name, head: []const u8, body: []const u8) !void {
    var file = try c.dir.createFileAtomic(c.io, name, .{ .permissions = private_file, .replace = true });
    defer file.deinit(c.io);
    try file.file.writeStreamingAll(c.io, head);
    try file.file.writeStreamingAll(c.io, body);
    try file.replace(c.io);
}

fn variesOf(a: Allocator, request: []const Header, reply: []const Header) Allocator.Error![]const Header {
    var out: std.ArrayList(Header) = .empty;
    for (reply) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "vary")) continue;
        var it = std.mem.tokenizeAny(u8, h.value, ", \t");
        while (it.next()) |name| try out.append(a, .{ .name = name, .value = valueOf(request, name) orelse "" });
    }
    return out.items;
}

fn keptHeaders(a: Allocator, headers: []const Header) Allocator.Error![]const Header {
    var out: std.ArrayList(Header) = .empty;
    for (headers) |h| if (!std.ascii.eqlIgnoreCase(h.name, "set-cookie") and h.name.len > 0) try out.append(a, h);
    return out.items;
}

fn mayUpdate(name: []const u8) bool {
    for ([_][]const u8{
        "connection",       "proxy-connection", "keep-alive", "www-authenticate", "proxy-authenticate", "proxy-authorization", "te",             "trailer",         "transfer-encoding", "upgrade",
        "content-location", "content-md5",      "etag",       "content-encoding", "content-range",      "content-type",        "content-length", "x-frame-options", "x-xss-protection",
    }) |x| if (std.ascii.eqlIgnoreCase(x, name)) return false;
    return !std.ascii.startsWithIgnoreCase(name, "x-content-") and !std.ascii.startsWithIgnoreCase(name, "x-webkit-");
}

fn merged(a: Allocator, old: []const Header, update: []const Header) Allocator.Error![]const Header {
    var out: std.ArrayList(Header) = .empty;
    for (old) |h| if (!mayUpdate(h.name) or valueOf(update, h.name) == null) try out.append(a, h);
    for (update) |h| if (mayUpdate(h.name)) try out.append(a, h);
    return out.items;
}

const conditions = [_][]const u8{ "if-none-match", "if-modified-since", "if-match", "if-unmodified-since", "if-range" };

fn isConditional(headers: []const Header) bool {
    for (conditions) |name| if (valueOf(headers, name) != null) return true;
    return false;
}

fn isPlain(headers: []const Header) bool {
    return !isConditional(headers) and valueOf(headers, "range") == null;
}

fn asksAnew(headers: []const Header) enum { no, validate, bypass } {
    if (directive(headers, "no-cache") != null or std.ascii.eqlIgnoreCase(valueOf(headers, "pragma") orelse "", "no-cache")) return .bypass;
    if (directive(headers, "max-age")) |d| if (std.mem.eql(u8, d.value orelse "", "0")) return .validate;
    return .no;
}

fn ask(client: *Pool, a: Allocator, request: Pool.Request) !Pool.Reply {
    const requested = Io.Clock.real.now(client.io).toMilliseconds();
    var reply = try client.send(a, request);
    reply.requested = requested;
    reply.received = Io.Clock.real.now(client.io).toMilliseconds();
    return reply;
}

pub fn send(cache: ?*Cache, client: *Pool, a: Allocator, given: Pool.Request, key: ?[]const u8, wanted: Mode) !Pool.Reply {
    var request = given;
    var mode = wanted;
    if (mode == .default) mode = switch (asksAnew(given.headers)) {
        .no => .default,
        .validate => .no_cache,
        .bypass => .reload,
    };
    const is_plain = given.method == .GET and isPlain(given.headers);
    request.headers = try withDirectives(a, given.headers, if (wanted == .default and isConditional(given.headers)) .no_cache else wanted);
    const c = cache orelse return if (mode == .only_if_cached) error.NotCached else ask(client, a, request);
    const k = key orelse return if (mode == .only_if_cached) error.NotCached else ask(client, a, request);
    if (!is_plain or mode == .no_store) {
        if (mode == .only_if_cached) return error.NotCached;
        const reply = try ask(client, a, request);
        if (given.method != .GET and given.method != .HEAD and given.method != .OPTIONS and reply.status < 400) c.remove(k);
        return reply;
    }
    const old = if (mode == .reload) null else try c.read(a, k);
    if (old) |*e| if (mayUse(e, given.headers, mode, c.now())) return .{ .status = e.status, .headers = e.headers, .body = e.body, .is_complete = true, .is_cached = true, .requested = e.requested, .received = e.received };
    if (mode == .only_if_cached) return error.NotCached;
    const is_conditional = if (old) |*e| try addConditions(a, &request, e, given.headers) else false;
    const reply = try ask(client, a, request);
    if (is_conditional and reply.status == 304) return c.confirm(a, k, given.headers, old.?, reply);
    if (mayStore(given.headers, &reply)) {
        try c.write(a, k, &.{
            .requested = reply.requested,
            .received = reply.received,
            .status = reply.status,
            .varies = try variesOf(a, given.headers, reply.headers),
            .headers = try keptHeaders(a, reply.headers),
            .body = reply.body,
        });
    } else if (reply.status < 500) c.remove(k);
    return reply;
}

fn mayUse(e: *const Entry, request: []const Header, mode: Mode, at: i64) bool {
    if (!e.suits(request)) return false;
    return switch (mode) {
        .default => e.isFresh(at),
        .force_cache, .only_if_cached => true,
        .no_cache, .reload, .no_store => false,
    };
}

fn withDirectives(a: Allocator, headers: []const Header, mode: Mode) Allocator.Error![]const Header {
    var out: std.ArrayList(Header) = .empty;
    try out.appendSlice(a, headers);
    const has_control = valueOf(headers, "cache-control") != null;
    switch (mode) {
        .no_store, .reload => {
            if (valueOf(headers, "pragma") == null) try out.append(a, .{ .name = "pragma", .value = "no-cache" });
            if (!has_control) try out.append(a, .{ .name = "cache-control", .value = "no-cache" });
        },
        .no_cache => if (!has_control) try out.append(a, .{ .name = "cache-control", .value = "max-age=0" }),
        else => {},
    }
    return out.items;
}

fn addConditions(a: Allocator, request: *Pool.Request, e: *const Entry, given: []const Header) Allocator.Error!bool {
    if (e.status != 200) return false;
    const tag = valueOf(e.headers, "etag") orelse "";
    const date = if (e.suits(given)) valueOf(e.headers, "last-modified") orelse "" else "";
    if (tag.len == 0 and date.len == 0) return false;
    var out: std.ArrayList(Header) = .empty;
    try out.appendSlice(a, request.headers);
    if (tag.len > 0) try out.append(a, .{ .name = "if-none-match", .value = tag });
    if (date.len > 0) try out.append(a, .{ .name = "if-modified-since", .value = date });
    request.headers = out.items;
    return true;
}

fn confirm(c: *Cache, a: Allocator, key: []const u8, request: []const Header, old: Entry, reply: Pool.Reply) Allocator.Error!Pool.Reply {
    const headers = try merged(a, old.headers, reply.headers);
    const e: Entry = .{
        .requested = reply.requested,
        .received = reply.received,
        .status = old.status,
        .varies = try variesOf(a, request, headers),
        .headers = try keptHeaders(a, headers),
        .body = old.body,
    };
    if (directive(headers, "no-store") == null) try c.write(a, key, &e) else c.remove(key);
    return .{ .status = old.status, .headers = headers, .body = old.body, .is_complete = true, .requested = reply.requested, .received = reply.received };
}

fn startSweep(c: *Cache) void {
    if (c.is_sweeping.swap(true, .acquire)) return;
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    if (c.sweeper) |*s| s.await(c.io);
    c.sweeper = c.io.concurrent(sweep, .{c}) catch {
        c.sweeper = null;
        c.is_sweeping.store(false, .release);
        return;
    };
}

const Old = struct { name: Name, size: u64, used: i64 };

fn sweep(c: *Cache) void {
    defer c.is_sweeping.store(false, .release);
    var list: std.ArrayList(Old) = .empty;
    defer list.deinit(c.gpa);
    const total = c.survey(&list) catch return;
    c.size.store(total, .monotonic);
    if (total <= c.limit) return;
    std.mem.sort(Old, list.items, {}, struct {
        fn before(_: void, x: Old, y: Old) bool {
            return x.used < y.used;
        }
    }.before);
    var left = total;
    for (list.items) |x| {
        if (left <= c.limit / 10 * 9) break;
        c.dir.deleteFile(c.io, &x.name) catch continue;
        left -= x.size;
    }
    c.size.store(left, .monotonic);
}

fn survey(c: *Cache, list: *std.ArrayList(Old)) !u64 {
    var total: u64 = 0;
    var dir = try c.dir.openDir(c.io, ".", .{ .iterate = true });
    defer dir.close(c.io);
    var it = dir.iterate();
    while (try it.next(c.io)) |x| {
        if (x.kind != .file) continue;
        const stat = c.dir.statFile(c.io, x.name, .{}) catch continue;
        const used = stat.mtime.toMilliseconds();
        if (x.name.len != 32) {
            if (c.now() -| used > leftover_after) c.dir.deleteFile(c.io, x.name) catch {};
            continue;
        }
        total += stat.size;
        try list.append(c.gpa, .{ .name = x.name[0..32].*, .size = stat.size, .used = used });
    }
    return total;
}

pub fn clearOrigin(c: *Cache, origin: []const u8) void {
    var dir = c.dir.openDir(c.io, ".", .{ .iterate = true }) catch return;
    defer dir.close(c.io);
    var it = dir.iterate();
    while (it.next(c.io) catch return) |x| {
        if (x.kind != .file or x.name.len != 32) continue;
        if (c.isFrom(x.name, origin)) c.dir.deleteFile(c.io, x.name) catch {};
    }
}

fn isFrom(c: *Cache, name: []const u8, origin: []const u8) bool {
    var buffer: [head_size + 4 + 4096]u8 = undefined;
    const file = c.dir.openFile(c.io, name, .{}) catch return false;
    defer file.close(c.io);
    const n = file.readPositionalAll(c.io, &buffer, 0) catch return false;
    if (n < head_size + 4) return false;
    const size = std.mem.readInt(u32, buffer[head_size..][0..4], .little);
    const key = buffer[head_size + 4 .. @min(n, head_size + 4 + @as(usize, size))];
    const url = key[(std.mem.findScalarLast(u8, key, ' ') orelse return false) + 1 ..];
    return std.mem.startsWith(u8, url, origin) and (url.len == origin.len or url[origin.len] == '/');
}

const hour = std.time.ms_per_hour;

test lifetime {
    const at = 1_700_000_000_000;
    const date: Header = .{ .name = "Date", .value = "Tue, 14 Nov 2023 22:13:20 GMT" };
    const Case = struct { u16, []const Header, i64 };
    for ([_]Case{
        .{ 200, &.{.{ .name = "cache-control", .value = "public, max-age=3600" }}, hour },
        .{ 200, &.{.{ .name = "cache-control", .value = "ext=\"a, no-cache\", max-age=3600" }}, hour },
        .{ 200, &.{.{ .name = "cache-control", .value = "max-age=99999999999999999999" }}, @as(i64, std.math.maxInt(i32)) * 1000 },
        .{ 200, &.{.{ .name = "cache-control", .value = "max-age=3600, no-cache" }}, 0 },
        .{ 200, &.{ .{ .name = "cache-control", .value = "max-age=3600" }, .{ .name = "vary", .value = "*" } }, 0 },
        .{ 200, &.{ date, .{ .name = "expires", .value = "Tue, 14 Nov 2023 23:13:20 GMT" } }, hour },
        .{ 200, &.{ date, .{ .name = "expires", .value = "0" }, .{ .name = "last-modified", .value = "Tue, 14 Nov 2022 22:13:20 GMT" } }, 0 },
        .{ 200, &.{ date, .{ .name = "last-modified", .value = "Tue, 14 Nov 2023 12:13:20 GMT" } }, hour },
        .{ 200, &.{ date, .{ .name = "last-modified", .value = "Tue, 14 Nov 2023 12:13:20 GMT" }, .{ .name = "cache-control", .value = "must-revalidate" } }, 0 },
        .{ 404, &.{ date, .{ .name = "last-modified", .value = "Tue, 14 Nov 2023 12:13:20 GMT" } }, 0 },
        .{ 301, &.{}, forever },
        .{ 302, &.{}, 0 },
    }) |c| try std.testing.expectEqual(c[2], lifetime(c[0], c[1], at));
}

test "damaged cache files are never believed" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const e: Entry = .{ .requested = 1, .received = 2, .status = 200, .varies = &.{.{ .name = "x-a", .value = "1" }}, .headers = &.{ .{ .name = "etag", .value = "\"a\"" }, .{ .name = "content-type", .value = "text/plain" } }, .body = "the body" };
    const good = try std.mem.concat(a, u8, &.{ try encode(a, "key", &e), e.body });
    _, const back = try decode(a, good, "key");
    try std.testing.expectEqualStrings("the body", back.body);
    try std.testing.expectEqualStrings("\"a\"", back.headers[0].value);
    try std.testing.expectError(error.Malformed, decode(a, good, "other"));
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for (0..20000) |_| {
        const bad = try gpa.dupe(u8, good);
        defer gpa.free(bad);
        for (0..r.intRangeAtMost(usize, 1, 4)) |_| bad[r.uintLessThan(usize, bad.len)] ^= r.intRangeAtMost(u8, 1, 255);
        const cut = bad[0..if (r.boolean()) bad.len else r.uintLessThan(usize, bad.len)];
        if (std.mem.eql(u8, cut, good)) continue;
        try std.testing.expectError(error.Malformed, decode(a, cut, "key"));
        if (cut.len < head_size) continue;
        std.mem.writeInt(u32, bad[8..12], @intCast(cut.len - head_size), .little);
        std.mem.writeInt(u32, bad[12..16], 0, .little);
        std.mem.writeInt(u64, bad[16..24], std.hash.XxHash3.hash(0, ""), .little);
        std.mem.writeInt(u64, bad[24..32], checksum(cut), .little);
        _ = decode(a, cut, null) catch |err| if (err != error.Malformed) return err;
    }
}

test "the least recently used files go first" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const c = try Cache.open(gpa, io, buffer[0..try tmp.dir.realPath(io, &buffer)]);
    defer c.close();
    c.sweeper.?.await(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const body: [1000]u8 = @splat('x');
    const e: Entry = .{ .requested = 0, .received = c.now(), .status = 200, .varies = &.{}, .headers = &.{}, .body = &body };
    for (0..20) |i| {
        const key = try std.fmt.allocPrint(a, "{d}", .{i});
        try c.write(a, key, &e);
        const file = try c.dir.openFile(io, &nameOf(key), .{});
        defer file.close(io);
        const at: Io.Timestamp = .fromNanoseconds((@as(i96, @intCast(i)) + 1_600_000_000) * std.time.ns_per_s);
        try file.setTimestamps(io, .{ .access_timestamp = .{ .new = at }, .modify_timestamp = .{ .new = at } });
    }
    try std.testing.expect(try c.read(a, "0") != null);
    c.limit = 10_000;
    c.sweep();
    try std.testing.expect(c.size.load(.monotonic) <= 9000);
    try std.testing.expect(try c.read(a, "0") != null);
    try std.testing.expect(try c.read(a, "1") == null);
    try std.testing.expect(try c.read(a, "19") != null);
}
