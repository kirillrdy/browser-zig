const std = @import("std");
const platform = @import("platform.zig");
const base64 = @import("base64.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Cookies = @import("Cookies.zig");
pub const Pool = @import("net/Pool.zig");
const Connection = @import("net/Connection.zig");
pub const Cache = @import("net/Cache.zig");
const url_parser = @import("web/url.zig");
const Url = url_parser.Url;

pub const Response = struct {
    url: []const u8,
    status: u16 = 0,
    content_type: []const u8 = "",
    headers: []const u8 = "",
    body: []const u8,
    fresh_until: i64 = 0,
    cleared: []const Clearing = &.{},
};

pub const Clearing = struct { url: []const u8, storage: bool };

pub const Partition = struct { top: ?[]const u8 = null, frame: ?[]const u8 = null, is_frame: bool = false };

pub const Request = struct {
    url: []const u8,
    method: []const u8 = "GET",
    body: ?[]const u8 = null,
    headers: []const std.http.Header = &.{},
    initiator: ?[]const u8 = null,
    is_third_party: bool = false,
    is_navigation: bool = false,
    destination: Destination = .empty,
    mode: Mode = .no_cors,
    by_user: bool = false,
    credentials: Credentials = .include,
    stream: ?*?*Connection = null,
    cache: Cache.Mode = .default,
    partition: ?Partition = null,
};

pub const Destination = enum { empty, document, iframe, script, style, image, audio, video, worker, font };

pub const Mode = enum { navigate, cors, no_cors, same_origin };

pub const Credentials = enum { include, same_origin, omit };

pub const Post = struct { body: []const u8, content_type: []const u8 };

const max_body = 32 << 20;
pub const user_agent = "Mozilla/5.0 (X11; Linux x86_64) BrowserZig/1.0 Chrome/153.0.0.0 AppleWebKit/537.36 Safari/537.36";
const max_redirects = 20;

const content_types = [_][2][]const u8{
    .{ ".txt", "text/plain; charset=utf-8" }, .{ ".md", "text/plain; charset=utf-8" }, .{ ".js", "text/javascript" },
    .{ ".mjs", "text/javascript" },           .{ ".css", "text/css" },                 .{ ".json", "application/json" },
    .{ ".svg", "image/svg+xml" },             .{ ".png", "image/png" },                .{ ".jpg", "image/jpeg" },
    .{ ".woff2", "font/woff2" },              .{ ".wasm", "application/wasm" },        .{ ".gif", "image/gif" },
    .{ ".webp", "image/webp" },               .{ ".apng", "image/apng" },              .{ ".jpeg", "image/jpeg" },
    .{ ".avif", "image/avif" },
};

fn contentTypeOf(path: []const u8) []const u8 {
    for (content_types) |t| if (std.ascii.endsWithIgnoreCase(path, t[0])) return t[1];
    return "text/html";
}

fn decodeData(arena: Allocator, url: []const u8) !Response {
    const rest = url["data:".len..];
    const comma = std.mem.findScalar(u8, rest, ',') orelse return error.InvalidUrl;
    const kind = rest[0..comma];
    const text = std.Uri.percentDecodeInPlace(try arena.dupe(u8, rest[comma + 1 ..]));
    if (!std.ascii.endsWithIgnoreCase(kind, ";base64")) return .{ .url = url, .body = text, .content_type = if (kind.len == 0) "text/plain" else kind, .fresh_until = std.math.maxInt(i64) };
    const body = base64.decode(arena, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidUrl;
    return .{ .url = url, .body = body, .content_type = kind[0 .. kind.len - ";base64".len], .fresh_until = std.math.maxInt(i64) };
}

/// The path of file:///C:/a.html is /C:/a.html, which Windows does not understand.
fn withoutSlashBeforeDrive(path: []const u8) []const u8 {
    const has_drive = path.len >= 3 and path[0] == '/' and std.ascii.isAlphabetic(path[1]) and path[2] == ':';
    return if (platform.is_windows and has_drive) path[1..] else path;
}

pub fn send(arena: Allocator, client: *Pool, cookies: ?*Cookies, options: Request) !Response {
    if (std.ascii.startsWithIgnoreCase(options.url, "data:")) return decodeData(arena, options.url);
    if (std.ascii.startsWithIgnoreCase(options.url, "file:")) {
        const uri = std.Uri.parse(options.url) catch return error.InvalidUrl;
        const path = withoutSlashBeforeDrive(try uri.path.toRawMaybeAlloc(arena));
        const name = if (std.mem.endsWith(u8, path, "/")) try std.mem.concat(arena, u8, &.{ path, "index.html" }) else path;
        const body = try Io.Dir.cwd().readFileAlloc(client.io, name, arena, .limited(max_body));
        return .{ .url = options.url, .body = body, .content_type = contentTypeOf(name) };
    }
    const own: ?Url = if (options.initiator) |from| try url_parser.parse(arena, from, null) else null;
    var hop = options;
    var fresh_until: i64 = std.math.maxInt(i64);
    var cleared: std.ArrayList(Clearing) = .empty;
    for (0..max_redirects + 1) |_| {
        const url = try url_parser.parse(arena, hop.url, null) orelse return error.InvalidUrl;
        if (!std.mem.eql(u8, url.scheme, "http:") and !std.mem.eql(u8, url.scheme, "https:")) return error.UnsupportedScheme;
        if (hop.mode == .cors and hop.stream == null and !isSimple(hop)) if (own) |*o| if (!std.mem.eql(u8, try o.origin(arena), try url.origin(arena))) try preflight(arena, client, hop, url, o);
        const answer = try exchange(arena, client, cookies, hop, url, if (own) |*o| o else null);
        const location = switch (answer) {
            .response => |response| {
                var last = response;
                last.fresh_until = @min(fresh_until, response.fresh_until);
                last.cleared = try std.mem.concat(arena, Clearing, &.{ cleared.items, response.cleared });
                return last;
            },
            .redirect => |r| r,
        };
        fresh_until = @min(fresh_until, location.fresh_until);
        try cleared.appendSlice(arena, location.cleared);
        const next = try url_parser.parse(arena, location.to, hop.url) orelse return error.InvalidUrl;
        hop.url = try next.format(arena);
        const drops_body = location.status == 303 or (location.status <= 302 and std.mem.eql(u8, hop.method, "POST"));
        const leaves = !std.mem.eql(u8, try url.origin(arena), try next.origin(arena));
        if (drops_body and !std.mem.eql(u8, hop.method, "HEAD")) {
            hop.method = "GET";
            hop.body = null;
        }
        var headers: std.ArrayList(std.http.Header) = .empty;
        for (hop.headers) |h| {
            if (drops_body and std.ascii.eqlIgnoreCase(h.name, "content-type")) continue;
            if (leaves and std.ascii.eqlIgnoreCase(h.name, "authorization")) continue;
            try headers.append(arena, h);
        }
        hop.headers = headers.items;
        if (leaves and (hop.mode == .same_origin or (hop.mode != .cors and !isSimple(hop)))) return error.CorsRefused;
    }
    return error.TooManyHttpRedirects;
}

pub fn isSimple(options: Request) bool {
    if (!isSimpleMethod(options.method)) return false;
    for (options.headers) |h| if (!isSafe(h)) return false;
    return true;
}

fn isSimpleMethod(method: []const u8) bool {
    for ([_][]const u8{ "GET", "HEAD", "POST" }) |m| if (std.mem.eql(u8, m, method)) return true;
    return false;
}

fn isSafe(h: std.http.Header) bool {
    if (h.value.len > 128) return false;
    for ([_][]const u8{ "accept", "accept-language", "content-language" }) |n| if (std.ascii.eqlIgnoreCase(n, h.name)) return true;
    if (!std.ascii.eqlIgnoreCase(h.name, "content-type")) return false;
    const kind = std.mem.trim(u8, h.value[0 .. std.mem.findScalar(u8, h.value, ';') orelse h.value.len], " \t");
    for ([_][]const u8{ "text/plain", "application/x-www-form-urlencoded", "multipart/form-data" }) |t| if (std.ascii.eqlIgnoreCase(kind, t)) return true;
    return false;
}

pub fn acceptOf(destination: Destination) []const u8 {
    return switch (destination) {
        .document, .iframe => "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8",
        .image => "image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8",
        .style => "text/css,*/*;q=0.1",
        else => "*/*",
    };
}

pub fn headerOf(headers: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const key, const value = std.mem.cutScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(key, name)) return std.mem.trim(u8, value, " \t");
    }
    return null;
}

pub fn listAllows(list: ?[]const u8, name: []const u8, wildcard: bool) bool {
    var it = std.mem.splitScalar(u8, list orelse return false, ',');
    while (it.next()) |x| {
        const item = std.mem.trim(u8, x, " \t");
        if (std.ascii.eqlIgnoreCase(item, name) or (wildcard and std.mem.eql(u8, item, "*"))) return true;
    }
    return false;
}

fn preflight(arena: Allocator, client: *Pool, hop: Request, url: Url, own: *const Url) !void {
    var names: std.ArrayList([]const u8) = .empty;
    for (hop.headers) |h| if (!isSafe(h)) try names.append(arena, try std.ascii.allocLowerString(arena, h.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.before);
    var headers: std.ArrayList(std.http.Header) = .empty;
    try headers.append(arena, .{ .name = "access-control-request-method", .value = hop.method });
    if (names.items.len > 0) try headers.append(arena, .{ .name = "access-control-request-headers", .value = try std.mem.join(arena, ",", names.items) });
    const answer = try exchange(arena, client, null, .{ .url = hop.url, .method = "OPTIONS", .headers = headers.items, .is_third_party = hop.is_third_party, .mode = .cors, .credentials = .omit }, url, own);
    if (answer != .response or answer.response.status < 200 or answer.response.status > 299) return error.CorsRefused;
    const response = answer.response;
    const everyone = hop.credentials != .include;
    const origin = headerOf(response.headers, "access-control-allow-origin") orelse return error.CorsRefused;
    if (!std.mem.eql(u8, origin, try own.origin(arena)) and !(everyone and std.mem.eql(u8, origin, "*"))) return error.CorsRefused;
    if (!everyone and !std.mem.eql(u8, headerOf(response.headers, "access-control-allow-credentials") orelse "", "true")) return error.CorsRefused;
    if (!isSimpleMethod(hop.method) and !listAllows(headerOf(response.headers, "access-control-allow-methods"), hop.method, everyone)) return error.CorsRefused;
    const allowed = headerOf(response.headers, "access-control-allow-headers");
    for (names.items) |name| if (!listAllows(allowed, name, everyone and !std.mem.eql(u8, name, "authorization"))) return error.CorsRefused;
}

const Answer = union(enum) { response: Response, redirect: struct { status: u16, to: []const u8, fresh_until: i64, cleared: []const Clearing } };

pub fn siteOf(arena: Allocator, url: *const Url) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}//{s}", .{ url.scheme, Cookies.siteOf(url.host) });
}

fn cacheKey(arena: Allocator, options: Request, url: *const Url, address: []const u8, has_credentials: bool) Allocator.Error!?[]const u8 {
    const p = options.partition orelse return null;
    const own = try siteOf(arena, url);
    return try std.fmt.allocPrint(arena, "{c}{c} {s} {s} {s}", .{ @as(u8, if (p.is_frame) 'f' else '-'), @as(u8, if (has_credentials) 'c' else '-'), p.top orelse own, p.frame orelse own, address });
}

fn clear(arena: Allocator, client: *Pool, jar: *Cookies, url: *const Url, address: []const u8, headers: []const std.http.Header) Allocator.Error![]const Clearing {
    if (!Cookies.isSecure(url)) return &.{};
    var cookies = false;
    var cache = false;
    var storage = false;
    for (headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "clear-site-data")) continue;
        var it = std.mem.splitScalar(u8, h.value, ',');
        while (it.next()) |x| {
            const kind = std.mem.trim(u8, x, " \t");
            const everything = std.mem.eql(u8, kind, "\"*\"");
            cookies = cookies or everything or std.mem.eql(u8, kind, "\"cookies\"");
            cache = cache or everything or std.mem.eql(u8, kind, "\"cache\"");
            storage = storage or everything or std.mem.eql(u8, kind, "\"storage\"");
        }
    }
    if (cookies) jar.clearSite(url);
    if (cache) if (client.cache) |c| c.clearOrigin(try url.origin(arena));
    return if (cache or storage) try arena.dupe(Clearing, &.{.{ .url = address, .storage = storage }}) else &.{};
}

fn exchange(arena: Allocator, client: *Pool, cookies: ?*Cookies, options: Request, url: Url, own: ?*const Url) !Answer {
    var plain = url;
    plain.fragment = "";
    const address = try plain.format(arena);
    const uri = std.Uri.parse(address) catch return error.InvalidUrl;
    const method = std.meta.stringToEnum(std.http.Method, options.method) orelse return error.UnsupportedMethod;
    const is_safe = method == .GET or method == .HEAD;

    var headers: std.ArrayList(std.http.Header) = .empty;
    if (Cache.valueOf(options.headers, "accept") == null) try headers.append(arena, .{ .name = "accept", .value = acceptOf(options.destination) });
    try headers.append(arena, .{ .name = "accept-language", .value = "en-US,en;q=0.9" });
    try headers.appendSlice(arena, options.headers);
    const own_origin = if (own) |o| try o.origin(arena) else null;
    const is_foreign = if (own_origin) |o| !std.mem.eql(u8, o, try url.origin(arena)) else false;
    if (own_origin) |o| if (!is_safe or (options.mode == .cors and is_foreign)) try headers.append(arena, .{ .name = "origin", .value = o });
    if (own) |o| {
        if (std.mem.eql(u8, o.scheme, "http:") or std.mem.eql(u8, o.scheme, "https:")) {
            var ref_url = o.*;
            ref_url.fragment = "";
            if (!is_foreign) {
                try headers.append(arena, .{ .name = "referer", .value = try ref_url.format(arena) });
            } else if (!std.mem.eql(u8, o.scheme, "https:") or std.mem.eql(u8, url.scheme, "https:")) {
                try headers.append(arena, .{ .name = "referer", .value = try std.mem.concat(arena, u8, &.{ own_origin.?, "/" }) });
            }
        }
    }
    const is_same_site = !options.is_third_party and (if (own) |o| Cookies.isSameSite(o, &url) else true);
    const fetch_site: []const u8 = if (own == null) "none" else if (!is_foreign) "same-origin" else if (is_same_site) "same-site" else "cross-site";
    const fetch_mode: []const u8 = switch (options.mode) {
        .navigate => "navigate",
        .cors => "cors",
        .no_cors => "no-cors",
        .same_origin => "same-origin",
    };
    try headers.append(arena, .{ .name = "sec-fetch-site", .value = fetch_site });
    try headers.append(arena, .{ .name = "sec-fetch-mode", .value = fetch_mode });
    try headers.append(arena, .{ .name = "sec-fetch-dest", .value = @tagName(options.destination) });
    if (options.mode == .navigate and (options.by_user or own == null)) try headers.append(arena, .{ .name = "sec-fetch-user", .value = "?1" });
    if (options.mode == .navigate) try headers.append(arena, .{ .name = "upgrade-insecure-requests", .value = "1" });

    const jar = switch (options.credentials) {
        .include => cookies,
        .same_origin => if (is_foreign) null else cookies,
        .omit => null,
    };
    if (jar) |c| {
        const text = try c.get(arena, &url, .{ .site = if (is_same_site) .same else if (options.is_navigation and is_safe) .link else .cross });
        if (text.len > 0) try headers.append(arena, .{ .name = "cookie", .value = text });
    }

    const none: ?[]const u8 = if (method.requestHasBody()) "" else null;
    const request: Pool.Request = .{ .method = method, .uri = uri, .headers = headers.items, .user_agent = user_agent, .body = options.body orelse none, .stream = options.stream };
    const reply = try Cache.send(client.cache, client, arena, request, try cacheKey(arena, options, &url, address, jar != null), options.cache);
    const fresh_until = Cache.freshUntil(reply.status, reply.headers, reply.requested, reply.received);
    const cleared = if (reply.is_cached) &.{} else if (jar) |c| try clear(arena, client, c, &url, address, reply.headers) else &.{};

    var content_type: []const u8 = "";
    var location: ?[]const u8 = null;
    var lines: std.ArrayList(u8) = .empty;
    for (reply.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "set-cookie")) {
            if (jar) |c| try c.set(&url, h.value, .{ .site = if (is_same_site) .same else if (options.is_navigation) .link else .cross });
            continue;
        }
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) content_type = h.value;
        if (std.ascii.eqlIgnoreCase(h.name, "location")) location = h.value;
        try lines.print(arena, "{s}: {s}\r\n", .{ h.name, h.value });
    }
    if (location) |to| switch (reply.status) {
        301, 302, 303, 307, 308 => return .{ .redirect = .{ .status = reply.status, .to = to, .fresh_until = fresh_until, .cleared = cleared } },
        else => {},
    };
    return .{ .response = .{ .url = address, .status = reply.status, .content_type = content_type, .headers = lines.items, .body = reply.body, .fresh_until = fresh_until, .cleared = cleared } };
}

pub fn resolve(arena: Allocator, base: []const u8, reference: []const u8) ![]const u8 {
    const cleaned = try escapeUnsafe(arena, reference);
    const buffer = try arena.alloc(u8, 2 * cleaned.len + base.len + 16);
    @memcpy(buffer[0..cleaned.len], cleaned);
    var aux: []u8 = buffer;
    const base_uri = std.Uri.parse(base) catch return error.InvalidUrl;
    const uri = std.Uri.resolveInPlace(base_uri, cleaned.len, &aux) catch return error.InvalidUrl;
    const is_file = std.ascii.eqlIgnoreCase(uri.scheme, "file");
    if (uri.host == null and !is_file) return cleaned;
    const prefix = if (is_file and uri.host == null) "file://" else "";
    return std.fmt.allocPrint(arena, "{s}{f}", .{ prefix, uri.fmt(.{
        .scheme = prefix.len == 0,
        .authentication = true,
        .authority = true,
        .path = true,
        .query = true,
        .fragment = true,
    }) });
}

fn escapeUnsafe(gpa: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (std.mem.trim(u8, text, " \t\r\n\x0c")) |c| switch (c) {
        '\t', '\n', '\r' => {},
        0...8, 0x0B, 0x0C, 0x0E...0x20, '"', '<', '>', '`', '{', '}', '|', '\\', '^', 0x7F...0xFF => try out.print(gpa, "%{X:0>2}", .{c}),
        else => try out.append(gpa, c),
    };
    return out.toOwnedSlice(gpa);
}

pub fn splitFragment(url: []const u8) struct { []const u8, ?[]const u8 } {
    const i = std.mem.findScalar(u8, url, '#') orelse return .{ url, null };
    return .{ url[0..i], url[i + 1 ..] };
}

pub fn fromUserInput(gpa: Allocator, io: Io, text: []const u8) ![]const u8 {
    const input = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.find(u8, input, "://") != null or std.mem.startsWith(u8, input, "about:")) return escapeUnsafe(gpa, input);
    if (Io.Dir.cwd().realPathFileAlloc(io, input, gpa)) |path| {
        defer gpa.free(path);
        if (platform.is_windows) std.mem.replaceScalar(u8, path, '\\', '/');
        const escaped = try escapeUnsafe(gpa, path);
        defer gpa.free(escaped);
        return std.fmt.allocPrint(gpa, "file://{s}{s}", .{ if (platform.is_windows) "/" else "", escaped });
    } else |_| {}
    const local = std.mem.startsWith(u8, input, "localhost") or std.mem.startsWith(u8, input, "127.0.0.1");
    const escaped = try escapeUnsafe(gpa, input);
    defer gpa.free(escaped);
    return std.fmt.allocPrint(gpa, "{s}://{s}", .{ if (local) "http" else "https", escaped });
}

pub fn decodeText(arena: Allocator, body: []const u8, content_type: []const u8) Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, body, "\xFF\xFE")) return decodeUtf16(arena, body[2..], .little);
    if (std.mem.startsWith(u8, body, "\xFE\xFF")) return decodeUtf16(arena, body[2..], .big);
    const charset = findCharset(content_type) orelse findCharset(body[0..@min(body.len, 2048)]) orelse
        (if (std.unicode.utf8ValidateSlice(body)) "utf-8" else "windows-1252");
    for ([_][]const u8{ "windows-1252", "iso-8859-1", "latin1", "us-ascii", "iso-8859-15" }) |name| {
        if (std.ascii.eqlIgnoreCase(charset, name)) return decodeWindows1252(arena, body);
    }
    return body;
}

fn findCharset(text: []const u8) ?[]const u8 {
    const at = std.ascii.findIgnoreCase(text, "charset") orelse return null;
    const rest = std.mem.trimStart(u8, text[at + "charset".len ..], " \t");
    if (rest.len == 0 or rest[0] != '=') return null;
    const value = std.mem.trimStart(u8, rest[1..], " \t\"'");
    const end = std.mem.findAny(u8, value, " \t\r\n\"';>/") orelse value.len;
    return if (end == 0) null else value[0..end];
}

pub const windows_1252 = [32]u16{
    0x20AC, 0x81,   0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160,
    0x2039, 0x0152, 0x8D,   0x017D, 0x8F,   0x90,   0x2018, 0x2019, 0x201C, 0x201D, 0x2022,
    0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x9D,   0x017E, 0x0178,
};

fn decodeWindows1252(arena: Allocator, body: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, body.len + body.len / 8);
    for (body) |c| {
        if (c < 0x80) {
            try out.append(arena, c);
            continue;
        }
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(if (c < 0xA0) windows_1252[c - 0x80] else c, &buf) catch unreachable;
        try out.appendSlice(arena, buf[0..len]);
    }
    return out.items;
}

fn decodeUtf16(arena: Allocator, body: []const u8, endian: std.lang.Endian) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i + 2 <= body.len) : (i += 2) {
        var cp: u21 = std.mem.readInt(u16, body[i..][0..2], endian);
        if (cp & 0xFC00 == 0xD800 and i + 4 <= body.len) {
            const low = std.mem.readInt(u16, body[i + 2 ..][0..2], endian);
            if (low & 0xFC00 == 0xDC00) {
                cp = 0x10000 + ((cp & 0x3FF) << 10 | (low & 0x3FF));
                i += 2;
            }
        }
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch std.unicode.utf8Encode(0xFFFD, &buf) catch unreachable;
        try out.appendSlice(arena, buf[0..len]);
    }
    return out.items;
}

test resolve {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "b.html", "https://e.com/x/b.html" }, .{ "../up?q=1#f", "https://e.com/up?q=1#f" },
        .{ "/r", "https://e.com/r" },            .{ "//o.org/z", "https://o.org/z" },
        .{ "?n", "https://e.com/x/y.html?n" },   .{ "http://a.b/", "http://a.b/" },
        .{ " a b\n", "https://e.com/x/a%20b" },  .{ "#top", "https://e.com/x/y.html?k#top" },
        .{ "mailto:a@b.c", "mailto:a@b.c" },     .{ "caf\u{e9}", "https://e.com/x/caf%C3%A9" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], try resolve(arena.allocator(), "https://e.com/x/y.html?k", case[0]));
    }
}

test "file URLs keep their empty host" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const base = "file:///a/b.html";
    try std.testing.expectEqualStrings("file:///a/b.html#x", try resolve(arena.allocator(), base, "#x"));
    try std.testing.expectEqualStrings("file:///a/c.css", try resolve(arena.allocator(), base, "c.css"));
}

test decodeText {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\u{e9}\u{2019}", try decodeText(a, "\xe9\x92", "text/html; charset=ISO-8859-1"));
    try std.testing.expectEqualStrings("\u{e9}", try decodeText(a, "\xe9", ""));
    try std.testing.expectEqualStrings("\u{e9}", try decodeText(a, "\u{e9}", "text/html"));
    try std.testing.expectEqualStrings("a\u{1f600}", try decodeText(a, "\xff\xfea\x00\x3d\xd8\x00\xde", ""));
    try std.testing.expectEqualStrings("<meta charset='latin1'>\u{ff}", try decodeText(a, "<meta charset='latin1'>\xff", ""));
}

pub fn mayAccess(page_url: []const u8, target: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(target, "file:")) return true;
    return std.ascii.startsWithIgnoreCase(page_url, "file:") or std.mem.startsWith(u8, page_url, "about:");
}

test mayAccess {
    try std.testing.expect(!mayAccess("https://e.com/", "FILE:///etc/passwd"));
    try std.testing.expect(mayAccess("file:///a.html", "file:///b.html"));
    try std.testing.expect(mayAccess("https://e.com/", "http://e.com/"));
}
