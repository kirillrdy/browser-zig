const std = @import("std");
const platform = @import("platform.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Url = @import("web/url.zig").Url;
const parseUrl = @import("web/url.zig").parse;

const Cookies = @This();

gpa: Allocator,
io: Io,
mutex: Io.Mutex = .init,
list: std.ArrayList(Cookie) = .empty,
path: ?[]const u8 = null,
changed: bool = false,
touched: std.StringArrayHashMapUnmanaged(void) = .empty,

const max_count = 3000;
const max_size = 4096;

const SameSite = enum { none, lax, strict };

const Cookie = struct {
    bytes: []const u8,
    domain: []const u8,
    path: []const u8,
    name: []const u8,
    value: []const u8,
    expires: ?i64,
    host_only: bool,
    secure: bool,
    http_only: bool,
    same_site: SameSite,

    fn isSameAs(x: *const Cookie, y: *const Cookie) bool {
        return std.mem.eql(u8, x.name, y.name) and std.mem.eql(u8, x.domain, y.domain) and std.mem.eql(u8, x.path, y.path) and x.host_only == y.host_only;
    }

    fn isExpired(x: *const Cookie, now: i64) bool {
        return if (x.expires) |at| at <= now else false;
    }

    fn matches(x: *const Cookie, url: *const Url, access: Access) bool {
        if (!std.mem.eql(u8, x.domain, url.host) and (x.host_only or !isWithin(url.host, x.domain))) return false;
        if (!isBelow(url.path, x.path)) return false;
        if (x.secure and !isSecure(url)) return false;
        if (x.http_only and access.is_script) return false;
        return x.same_site == .none or access.site == .same or (x.same_site == .lax and access.site == .link);
    }
};

pub const Access = struct {
    site: enum { same, link, cross } = .same,
    is_script: bool = false,
};

pub fn deinit(c: *Cookies) void {
    for (c.list.items) |x| c.gpa.free(x.bytes);
    c.list.deinit(c.gpa);
    c.forgetTouched();
    c.touched.deinit(c.gpa);
}

fn forgetTouched(c: *Cookies) void {
    for (c.touched.keys()) |k| c.gpa.free(k);
    c.touched.clearRetainingCapacity();
}

fn identity(a: Allocator, x: *const Cookie) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}\t{s}\t{s}\t{}", .{ x.domain, x.path, x.name, x.host_only });
}

fn touch(c: *Cookies, x: *const Cookie) void {
    const id = identity(c.gpa, x) catch return;
    const slot = c.touched.getOrPut(c.gpa, id) catch return c.gpa.free(id);
    if (slot.found_existing) c.gpa.free(id);
}

fn isTouched(c: *const Cookies, x: *const Cookie) bool {
    const id = identity(c.gpa, x) catch return true;
    defer c.gpa.free(id);
    return c.touched.contains(id);
}

fn find(c: *const Cookies, x: *const Cookie) ?usize {
    for (c.list.items, 0..) |*y, i| if (y.isSameAs(x)) return i;
    return null;
}

fn merge(c: *Cookies, path: []const u8) !void {
    var saved: Cookies = .{ .gpa = c.gpa, .io = c.io, .path = path };
    defer saved.deinit();
    try saved.load();
    var i: usize = 0;
    while (i < c.list.items.len) {
        const x = &c.list.items[i];
        if (x.expires != null and !c.isTouched(x) and saved.find(x) == null) c.drop(i) else i += 1;
    }
    for (saved.list.items) |*x| if (!c.isTouched(x)) try c.add(x.*, c.find(x));
}

fn seconds(io: Io) i64 {
    return @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

pub fn get(c: *Cookies, a: Allocator, url: *const Url, access: Access) Allocator.Error![]const u8 {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const now = seconds(c.io);
    var found: std.ArrayList(*const Cookie) = .empty;
    for (c.list.items) |*x| if (!x.isExpired(now) and x.matches(url, access)) try found.append(a, x);
    std.mem.sort(*const Cookie, found.items, {}, isMoreSpecific);
    var out: std.ArrayList(u8) = .empty;
    for (found.items, 0..) |x, i| {
        if (i > 0) try out.appendSlice(a, "; ");
        if (x.name.len > 0) try out.print(a, "{s}=", .{x.name});
        try out.appendSlice(a, x.value);
    }
    return out.items;
}

fn isMoreSpecific(_: void, x: *const Cookie, y: *const Cookie) bool {
    return x.path.len > y.path.len;
}

pub fn set(c: *Cookies, url: *const Url, text: []const u8, access: Access) Allocator.Error!void {
    for (text) |x| if (x < 0x20 or x == 0x7F) return;
    const now = seconds(c.io);
    var parts = std.mem.splitScalar(u8, text, ';');
    const pair = trim(parts.first());
    const eq = std.mem.findScalar(u8, pair, '=');
    const name = if (eq) |i| trim(pair[0..i]) else "";
    const value = if (eq) |i| trim(pair[i + 1 ..]) else pair;
    if (name.len + value.len == 0 or name.len + value.len > max_size) return;

    var x: Cookie = .{
        .bytes = undefined,
        .domain = url.host,
        .path = url.path[0..@max(1, std.mem.findScalarLast(u8, url.path, '/') orelse 0)],
        .name = name,
        .value = value,
        .expires = null,
        .host_only = true,
        .secure = false,
        .http_only = false,
        .same_site = .lax,
    };
    var domain_buffer: [255]u8 = undefined;
    var has_age = false;
    var has_path = false;
    while (parts.next()) |part| {
        const at = std.mem.findScalar(u8, part, '=') orelse part.len;
        const key = trim(part[0..at]);
        const v = if (at < part.len) trim(part[at + 1 ..]) else "";
        if (std.ascii.eqlIgnoreCase(key, "domain")) {
            const domain = if (std.mem.startsWith(u8, v, ".")) v[1..] else v;
            if (domain.len == 0) continue;
            if (domain.len > domain_buffer.len) return;
            x.domain = std.ascii.lowerString(&domain_buffer, domain);
            x.host_only = false;
        } else if (std.ascii.eqlIgnoreCase(key, "path")) {
            has_path = std.mem.startsWith(u8, v, "/");
            if (has_path) x.path = v;
        } else if (std.ascii.eqlIgnoreCase(key, "max-age")) {
            const age = std.fmt.parseInt(i64, v, 10) catch |err| switch (err) {
                error.Overflow => if (v[0] == '-') @as(i64, 0) else std.math.maxInt(i64),
                error.InvalidCharacter => continue,
            };
            x.expires = if (age <= 0) std.math.minInt(i64) else now +| age;
            has_age = true;
        } else if (std.ascii.eqlIgnoreCase(key, "expires")) {
            if (!has_age) x.expires = parseDate(v) orelse continue;
        } else if (std.ascii.eqlIgnoreCase(key, "secure")) {
            x.secure = true;
        } else if (std.ascii.eqlIgnoreCase(key, "httponly")) {
            x.http_only = true;
        } else if (std.ascii.eqlIgnoreCase(key, "samesite")) {
            x.same_site = if (std.ascii.eqlIgnoreCase(v, "none")) .none else if (std.ascii.eqlIgnoreCase(v, "strict")) .strict else .lax;
        }
    }
    if (!x.host_only) {
        if (std.mem.eql(u8, x.domain, url.host)) {
            x.host_only = isPublicSuffix(x.domain) or isAddress(x.domain);
        } else if (!isWithin(url.host, x.domain) or isPublicSuffix(x.domain)) return;
    }
    if (x.secure and !isSecure(url)) return;
    if (x.http_only and access.is_script) return;
    if (x.same_site == .none and !x.secure) return;
    if (x.same_site != .none and access.site == .cross) return;
    if (std.ascii.startsWithIgnoreCase(name, "__Secure-") and !x.secure) return;
    if (std.ascii.startsWithIgnoreCase(name, "__Host-") and !(x.secure and x.host_only and has_path and x.path.len == 1)) return;

    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const old = c.find(&x);
    if (old) |i| if (c.list.items[i].http_only and access.is_script) return;
    if (!isSecure(url)) for (c.list.items) |*o| {
        const overlaps = isWithin(o.domain, x.domain) or isWithin(x.domain, o.domain) or std.mem.eql(u8, o.domain, x.domain);
        if (o.secure and overlaps and std.mem.eql(u8, o.name, x.name) and isBelow(x.path, o.path)) return;
    };
    if (x.isExpired(now)) {
        if (old) |i| c.remove(i);
        return;
    }
    try c.add(x, old);
    c.touch(&x);
}

fn add(c: *Cookies, x: Cookie, old: ?usize) Allocator.Error!void {
    const bytes = try std.mem.concat(c.gpa, u8, &.{ x.domain, x.path, x.name, x.value });
    errdefer c.gpa.free(bytes);
    var copy = x;
    copy.bytes = bytes;
    var at: usize = 0;
    for ([_]*[]const u8{ &copy.domain, &copy.path, &copy.name, &copy.value }) |s| {
        s.* = bytes[at..][0..s.len];
        at += s.len;
    }
    if (old) |i| {
        c.gpa.free(c.list.items[i].bytes);
        c.list.items[i] = copy;
    } else {
        if (c.list.items.len >= max_count) c.remove(0);
        try c.list.append(c.gpa, copy);
    }
    c.changed = true;
}

fn remove(c: *Cookies, i: usize) void {
    c.touch(&c.list.items[i]);
    c.drop(i);
    c.changed = true;
}

fn drop(c: *Cookies, i: usize) void {
    c.gpa.free(c.list.orderedRemove(i).bytes);
}

pub fn clearSite(c: *Cookies, url: *const Url) void {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const site = siteOf(url.host);
    var i: usize = 0;
    while (i < c.list.items.len) {
        const x = c.list.items[i].domain;
        if (std.mem.eql(u8, x, site) or isWithin(x, site)) {
            c.remove(i);
        } else i += 1;
    }
}

pub fn load(c: *Cookies) !void {
    const text = Io.Dir.cwd().readFileAlloc(c.io, c.path orelse return, c.gpa, .limited(64 << 20)) catch |err| return if (err == error.FileNotFound) {} else err;
    defer c.gpa.free(text);
    try c.read(text);
    c.changed = false;
    c.forgetTouched();
}

fn read(c: *Cookies, text: []const u8) Allocator.Error!void {
    const now = seconds(c.io);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields: [6][]const u8 = undefined;
        var it = std.mem.splitScalar(u8, line, '\t');
        for (&fields) |*f| f.* = it.next() orelse break else {
            const flags = fields[0];
            if (flags.len != 4) continue;
            const x: Cookie = .{
                .bytes = undefined,
                .domain = fields[2],
                .path = fields[3],
                .name = fields[4],
                .value = fields[5],
                .expires = std.fmt.parseInt(i64, fields[1], 10) catch continue,
                .host_only = flags[0] == 'o',
                .secure = flags[1] == 's',
                .http_only = flags[2] == 'h',
                .same_site = switch (flags[3]) {
                    'n' => .none,
                    's' => .strict,
                    else => .lax,
                },
            };
            if (!x.isExpired(now)) try c.add(x, null);
        }
    }
}

fn write(c: *Cookies, out: *Io.Writer) Io.Writer.Error!void {
    const now = seconds(c.io);
    for (c.list.items) |*x| if (!x.isExpired(now)) try out.print("{c}{c}{c}{c}\t{d}\t{s}\t{s}\t{s}\t{s}\n", .{
        @as(u8, if (x.host_only) 'o' else '-'),
        @as(u8, if (x.secure) 's' else '-'),
        @as(u8, if (x.http_only) 'h' else '-'),
        @tagName(x.same_site)[0],
        x.expires orelse continue,
        x.domain,
        x.path,
        x.name,
        x.value,
    });
}

pub fn save(c: *Cookies) !void {
    const path = c.path orelse return;
    var text: Io.Writer.Allocating = .init(c.gpa);
    defer text.deinit();
    if (!c.hasChanged()) return;
    const lock = try c.lockFile(path);
    defer lock.close(c.io);
    {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        try c.merge(path);
        c.changed = false;
        c.forgetTouched();
        c.write(&text.writer) catch return error.OutOfMemory;
    }
    var file = try Io.Dir.cwd().createFileAtomic(c.io, path, .{ .permissions = platform.private_file, .make_path = true, .replace = true });
    defer file.deinit(c.io);
    try file.file.writeStreamingAll(c.io, text.written());
    try file.replace(c.io);
}

fn hasChanged(c: *Cookies) bool {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    return c.changed;
}

fn lockFile(c: *Cookies, path: []const u8) !Io.File {
    if (std.fs.path.dirname(path)) |folder| try Io.Dir.cwd().createDirPath(c.io, folder);
    const name = try std.mem.concat(c.gpa, u8, &.{ path, ".lock" });
    defer c.gpa.free(name);
    return Io.Dir.cwd().createFile(c.io, name, .{ .truncate = false, .lock = .exclusive, .permissions = platform.private_file });
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t");
}

pub fn isSecure(url: *const Url) bool {
    return std.mem.eql(u8, url.scheme, "https:") or std.mem.eql(u8, url.host, "localhost") or std.mem.eql(u8, url.host, "127.0.0.1");
}

fn isAddress(host: []const u8) bool {
    if (host.len == 0 or host[0] == '[') return true;
    const last = host[if (std.mem.findScalarLast(u8, host, '.')) |i| i + 1 else 0..];
    for (last) |x| if (!std.ascii.isDigit(x)) return false;
    return true;
}

fn isWithin(host: []const u8, domain: []const u8) bool {
    return host.len > domain.len and std.mem.endsWith(u8, host, domain) and host[host.len - domain.len - 1] == '.' and !isAddress(host);
}

fn isBelow(path: []const u8, parent: []const u8) bool {
    if (!std.mem.startsWith(u8, path, parent)) return false;
    return path.len == parent.len or parent[parent.len - 1] == '/' or path[parent.len] == '/';
}

const shared_domains = [_][]const u8{
    "appspot.com", "azurewebsites.net", "blogspot.com",          "cloudfront.net", "firebaseapp.com", "fly.dev",
    "github.io",   "gitlab.io",         "googleusercontent.com", "herokuapp.com",  "netlify.app",     "onrender.com",
    "pages.dev",   "vercel.app",        "web.app",               "workers.dev",
};

fn isPublicSuffix(domain: []const u8) bool {
    const dot = std.mem.findScalar(u8, domain, '.') orelse return true;
    for (shared_domains) |s| if (std.mem.eql(u8, domain, s)) return true;
    if (domain.len - dot != 3) return false;
    for ([_][]const u8{ "ac", "asn", "co", "com", "edu", "go", "gob", "gov", "gv", "id", "ltd", "me", "mil", "ne", "net", "nhs", "nom", "or", "org", "plc", "sch" }) |s| {
        if (std.mem.eql(u8, domain[0..dot], s)) return true;
    }
    return false;
}

pub fn siteOf(host: []const u8) []const u8 {
    if (isAddress(host)) return host;
    var site = host;
    while (std.mem.findScalar(u8, site, '.')) |i| : (site = site[i + 1 ..]) if (isPublicSuffix(site[i + 1 ..])) return site;
    return site;
}

pub fn isSameSite(x: *const Url, y: *const Url) bool {
    return x.host.len > 0 and std.mem.eql(u8, x.scheme, y.scheme) and std.mem.eql(u8, siteOf(x.host), siteOf(y.host));
}

pub fn parseDate(text: []const u8) ?i64 {
    var time: ?i64 = null;
    var day: ?u32 = null;
    var month: ?u32 = null;
    var year: ?u32 = null;
    var it = std.mem.tokenizeAny(u8, text, " \t,-/;()");
    while (it.next()) |t| {
        if (time == null and std.mem.findScalar(u8, t, ':') != null) {
            var units = std.mem.splitScalar(u8, t, ':');
            var total: i64 = 0;
            for ([_]u32{ 24, 60, 60 }) |limit| {
                const n = std.fmt.parseInt(u32, units.next() orelse return null, 10) catch return null;
                if (n >= limit) return null;
                total = total * 60 + n;
            }
            time = total;
        } else if (std.fmt.parseInt(u32, t, 10)) |n| {
            if (day == null and t.len <= 2) day = n else if (year == null) year = if (n < 70) n + 2000 else if (n < 100) n + 1900 else n;
        } else |_| if (month == null and t.len >= 3) {
            const names = "janfebmaraprmayjunjulaugsepoctnovdec";
            const i = std.ascii.findIgnoreCase(names, t[0..3]) orelse continue;
            if (i % 3 == 0) month = @intCast(i / 3 + 1);
        }
    }
    const y: i64 = year orelse return null;
    const m: i64 = month orelse return null;
    const d: i64 = day orelse return null;
    if (y < 1601 or y > 9999 or d < 1 or d > 31) return null;
    const from = if (m > 2) y else y - 1;
    const days = 365 * from + @divFloor(from, 4) - @divFloor(from, 100) + @divFloor(from, 400) + @divFloor(153 * @mod(m + 9, 12) + 2, 5) + d - 719469;
    return days * std.time.s_per_day + (time orelse return null);
}

test parseDate {
    try std.testing.expectEqual(0, parseDate("Thu, 01 Jan 1970 00:00:00 GMT"));
    try std.testing.expectEqual(1813722089, parseDate("Wed, 23-Jun-2027 03:41:29 GMT"));
    try std.testing.expectEqual(784111777, parseDate("Sunday, 06-Nov-94 08:49:37 GMT"));
    try std.testing.expectEqual(784111777, parseDate("Sun Nov  6 08:49:37 1994"));
    try std.testing.expectEqual(951782400, parseDate("29 Feb 2000 00:00:00"));
    try std.testing.expectEqual(null, parseDate("soon"));
}

const Test = struct {
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    cookies: Cookies = .{ .gpa = std.testing.allocator, .io = platform.testing_io },

    fn deinit(t: *Test) void {
        t.arena.deinit();
        t.cookies.deinit();
    }

    fn set(t: *Test, url: []const u8, text: []const u8, access: Access) !void {
        try t.cookies.set(&(try parseUrl(t.arena.allocator(), url, null)).?, text, access);
    }

    fn expect(t: *Test, url: []const u8, access: Access, wanted: []const u8) !void {
        const a = t.arena.allocator();
        try std.testing.expectEqualStrings(wanted, try t.cookies.get(a, &(try parseUrl(a, url, null)).?, access));
    }
};

test "two browsers keep each other's cookies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(platform.testing_io, &buffer);
    const path = try std.fmt.bufPrint(buffer[n..], "{s}/cookies", .{buffer[0..n]});
    var one: Test = .{};
    defer one.deinit();
    var two: Test = .{};
    defer two.deinit();
    one.cookies.path = path;
    two.cookies.path = path;
    try one.set("https://e.com/", "old=1; Max-Age=1000", .{});
    try one.set("https://e.com/", "gone=1; Max-Age=1000", .{});
    try one.cookies.save();
    try two.cookies.load();
    try one.set("https://e.com/", "gone=; Max-Age=0", .{});
    try one.set("https://e.com/", "a=1; Max-Age=1000", .{});
    try one.set("https://e.com/", "session=1", .{});
    try one.cookies.save();
    try two.set("https://e.com/", "old=2; Max-Age=1000", .{});
    try two.set("https://e.com/", "b=1; Max-Age=1000", .{});
    try two.cookies.save();
    try two.expect("https://e.com/", .{}, "old=2; b=1; a=1");
    try one.set("https://e.com/", "c=1; Max-Age=1000", .{});
    try one.cookies.save();
    try one.expect("https://e.com/", .{}, "old=2; a=1; session=1; c=1; b=1");
}

test "cookies go to the hosts and paths they are for" {
    var t: Test = .{};
    defer t.deinit();
    try t.set("https://a.e.com/x/y", "host=1", .{});
    try t.set("https://a.e.com/x/y", "wide=2; Domain=.E.com; Path=/", .{});
    try t.expect("https://a.e.com/x/z", .{}, "host=1; wide=2");
    try t.expect("https://a.e.com/xy", .{}, "wide=2");
    try t.expect("https://b.e.com/x/", .{}, "wide=2");
    try t.expect("https://note.com/", .{}, "");
    try t.expect("https://fake-e.com/", .{}, "");
    try t.set("https://a.e.com/x/y", "wide=3; Domain=e.com; Path=/", .{});
    try t.expect("https://e.com/", .{}, "wide=3");
    try t.set("https://a.e.com/", "wide=; Domain=e.com; Path=/; Max-Age=0", .{});
    try t.expect("https://e.com/", .{}, "");
    for ([_][]const u8{ "x=1; Domain=com", "x=1; Domain=other.com", "x=1; Domain=b.a.e.com" }) |text| try t.set("https://a.e.com/", text, .{});
    try t.set("https://shop.co.uk/", "x=1; Domain=co.uk", .{});
    try t.expect("https://a.e.com/", .{}, "");
    try t.expect("https://shop.co.uk/", .{}, "");
}

test "cookies are kept from scripts, other sites and plain connections" {
    var t: Test = .{};
    defer t.deinit();
    try t.set("https://e.com/", "id=1; HttpOnly; Secure; SameSite=None", .{});
    try t.set("https://e.com/", "lax=2", .{});
    try t.set("https://e.com/", "strict=3; SameSite=Strict", .{});
    try t.expect("https://e.com/", .{}, "id=1; lax=2; strict=3");
    try t.expect("https://e.com/", .{ .site = .link }, "id=1; lax=2");
    try t.expect("https://e.com/", .{ .site = .cross }, "id=1");
    try t.expect("https://e.com/", .{ .is_script = true }, "lax=2; strict=3");
    try t.expect("http://e.com/", .{}, "lax=2; strict=3");
    try t.set("https://e.com/", "id=stolen", .{ .is_script = true });
    try t.set("https://e.com/", "new=1; HttpOnly", .{ .is_script = true });
    try t.set("http://e.com/", "id=stolen", .{});
    try t.set("https://e.com/", "cross=1", .{ .site = .cross });
    try t.set("https://e.com/", "open=1; SameSite=None", .{});
    try t.set("https://e.com/", "__Host-a=1; Secure; Domain=e.com; Path=/", .{});
    try t.set("https://e.com/", "__Secure-a=1", .{});
    try t.expect("https://e.com/", .{}, "id=1; lax=2; strict=3");
}

test isSameSite {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "https://accounts.google.com/", "https://google.com/", true },
        .{ "https://a.co.uk/", "https://b.co.uk/", false },
        .{ "https://x.a.co.uk/", "https://a.co.uk/", true },
        .{ "https://a.github.io/", "https://b.github.io/", false },
        .{ "http://e.com/", "https://e.com/", false },
        .{ "http://10.0.0.1/", "http://11.0.0.1/", false },
        .{ "http://localhost:1/", "http://localhost:2/", true },
        .{ "about:blank", "about:blank", false },
    }) |case| try std.testing.expectEqual(case[2], isSameSite(&(try parseUrl(a, case[0], null)).?, &(try parseUrl(a, case[1], null)).?));
}

test "only cookies that outlive the browser are written" {
    var t: Test = .{};
    defer t.deinit();
    try t.set("https://e.com/", "session=1", .{});
    try t.set("https://e.com/", "kept=a=b; Max-Age=1000; Secure; HttpOnly; SameSite=None", .{});
    var text: Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try t.cookies.write(&text.writer);
    var other: Test = .{};
    defer other.deinit();
    try other.cookies.read(text.written());
    try other.expect("https://e.com/", .{ .site = .cross }, "kept=a=b");
    try other.expect("https://e.com/", .{ .is_script = true }, "");
    try other.expect("https://a.e.com/", .{}, "");
}

test "cookies are saved to a file that only the user may read" {
    const io = platform.testing_io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/new/cookies", .{&dir.sub_path});
    defer std.testing.allocator.free(path);
    var t: Test = .{};
    defer t.deinit();
    t.cookies.path = path;
    try t.cookies.load();
    try t.set("https://e.com/", "kept=1; Max-Age=1000", .{});
    try t.cookies.save();
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    if (!platform.is_windows) try std.testing.expectEqual(0o600, @backingInt(stat.permissions) & 0o777);
    var other: Test = .{};
    defer other.deinit();
    other.cookies.path = path;
    try other.cookies.load();
    try other.expect("https://e.com/", .{}, "kept=1");
}
