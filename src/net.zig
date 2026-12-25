const std = @import("std");
const base64 = @import("base64.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Cookies = @import("Cookies.zig");
const url_parser = @import("web/url.zig");
const Url = url_parser.Url;

pub const Response = struct {
    url: []const u8,
    status: u16 = 0,
    content_type: []const u8 = "",
    headers: []const u8 = "",
    body: []const u8,
};

pub const Request = struct {
    url: []const u8,
    method: []const u8 = "GET",
    body: ?[]const u8 = null,
    headers: []const std.http.Header = &.{},
    /// The address of the page that asks, or null if the user does.
    initiator: ?[]const u8 = null,
    /// Whether the page that asks is inside one of another site.
    is_third_party: bool = false,
    /// Whether the response replaces the whole page.
    is_navigation: bool = false,
    is_script: bool = false,
    credentials: Credentials = .include,
};

/// Which requests carry cookies.
pub const Credentials = enum { include, same_origin, omit };

pub const Post = struct { body: []const u8, content_type: []const u8 };

const max_body = 32 << 20;
const max_redirects = 20;

const content_types = [_][2][]const u8{
    .{ ".txt", "text/plain; charset=utf-8" }, .{ ".md", "text/plain; charset=utf-8" }, .{ ".js", "text/javascript" },
    .{ ".mjs", "text/javascript" },           .{ ".css", "text/css" },                 .{ ".json", "application/json" },
    .{ ".svg", "image/svg+xml" },             .{ ".png", "image/png" },                .{ ".jpg", "image/jpeg" },
    .{ ".woff2", "font/woff2" },              .{ ".wasm", "application/wasm" },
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
    if (!std.ascii.endsWithIgnoreCase(kind, ";base64")) return .{ .url = url, .body = text, .content_type = if (kind.len == 0) "text/plain" else kind };
    const body = base64.decode(arena, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidUrl;
    return .{ .url = url, .body = body, .content_type = kind[0 .. kind.len - ";base64".len] };
}

pub fn send(arena: Allocator, client: *std.http.Client, cookies: ?*Cookies, options: Request) !Response {
    if (std.ascii.startsWithIgnoreCase(options.url, "data:")) return decodeData(arena, options.url);
    if (std.ascii.startsWithIgnoreCase(options.url, "file:")) {
        const uri = std.Uri.parse(options.url) catch return error.InvalidUrl;
        const path = try uri.path.toRawMaybeAlloc(arena);
        const name = if (std.mem.endsWith(u8, path, "/")) try std.mem.concat(arena, u8, &.{ path, "index.html" }) else path;
        const body = try Io.Dir.cwd().readFileAlloc(client.io, name, arena, .limited(max_body));
        return .{ .url = options.url, .body = body, .content_type = contentTypeOf(name) };
    }
    const own: ?Url = if (options.initiator) |from| try url_parser.parse(arena, from, null) else null;
    var hop = options;
    for (0..max_redirects + 1) |_| {
        const url = try url_parser.parse(arena, hop.url, null) orelse return error.InvalidUrl;
        if (!std.mem.eql(u8, url.scheme, "http:") and !std.mem.eql(u8, url.scheme, "https:")) return error.UnsupportedScheme;
        const answer = try exchange(arena, client, cookies, hop, url, if (own) |*o| o else null);
        const location = switch (answer) {
            .response => |response| return response,
            .redirect => |r| r,
        };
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
    }
    return error.TooManyHttpRedirects;
}

const Answer = union(enum) { response: Response, redirect: struct { status: u16, to: []const u8 } };

/// Sends one request, without following redirects.
fn exchange(arena: Allocator, client: *std.http.Client, cookies: ?*Cookies, options: Request, url: Url, own: ?*const Url) !Answer {
    var plain = url;
    plain.fragment = "";
    const address = try plain.format(arena);
    const uri = std.Uri.parse(address) catch return error.InvalidUrl;
    const method = std.meta.stringToEnum(std.http.Method, options.method) orelse return error.UnsupportedMethod;
    const is_safe = method == .GET or method == .HEAD;

    var headers: std.ArrayList(std.http.Header) = .empty;
    var has_accept = false;
    for (options.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "accept")) {
        has_accept = true;
        break;
    };
    if (!has_accept) try headers.append(arena, .{ .name = "accept", .value = if (options.is_navigation) "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" else "*/*" });
    try headers.append(arena, .{ .name = "accept-language", .value = "en-US,en;q=0.9" });
    try headers.appendSlice(arena, options.headers);
    const own_origin = if (own) |o| try o.origin(arena) else null;
    const is_foreign = if (own_origin) |o| !std.mem.eql(u8, o, try url.origin(arena)) else false;
    if (own_origin) |o| if (!is_safe or (options.is_script and is_foreign)) try headers.append(arena, .{ .name = "origin", .value = o });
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
    const fetch_mode: []const u8 = if (options.is_navigation) "navigate" else if (options.is_script) "no-cors" else if (is_foreign) "cors" else "same-origin";
    const fetch_dest: []const u8 = if (options.is_navigation) "document" else if (options.is_script) "script" else "empty";
    try headers.append(arena, .{ .name = "sec-fetch-site", .value = fetch_site });
    try headers.append(arena, .{ .name = "sec-fetch-mode", .value = fetch_mode });
    try headers.append(arena, .{ .name = "sec-fetch-dest", .value = fetch_dest });
    if (options.is_navigation) try headers.append(arena, .{ .name = "upgrade-insecure-requests", .value = "1" });

    const jar = switch (options.credentials) {
        .include => cookies,
        .same_origin => if (is_foreign) null else cookies,
        .omit => null,
    };
    if (jar) |c| {
        const text = try c.get(arena, &url, .{ .site = if (is_same_site) .same else if (options.is_navigation and is_safe) .link else .cross });
        if (text.len > 0) try headers.append(arena, .{ .name = "cookie", .value = text });
    }

    var request = try client.request(method, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{
            .user_agent = .{ .override = "Mozilla/5.0 (X11; Linux x86_64) BrowserZig/1.0 Chrome/153.0.0.0 AppleWebKit/537.36 Safari/537.36" },
            .accept_encoding = .{ .override = "gzip, deflate" },
        },
        .extra_headers = headers.items,
    });
    defer request.deinit();
    const none: ?[]const u8 = if (method.requestHasBody()) "" else null;
    if (options.body orelse none) |body| try request.sendBodyComplete(try arena.dupe(u8, body)) else try request.sendBodiless();
    var response = try request.receiveHead(&.{});

    const status: u16 = @backingInt(response.head.status);
    const content_type = try arena.dupe(u8, response.head.content_type orelse "");
    var lines: std.ArrayList(u8) = .empty;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| {
        // Scripts must not see these.
        if (std.ascii.eqlIgnoreCase(h.name, "set-cookie")) {
            if (jar) |c| try c.set(&url, h.value, .{ .site = if (is_same_site) .same else if (options.is_navigation) .link else .cross });
        } else try lines.print(arena, "{s}: {s}\r\n", .{ h.name, h.value });
    }
    const location: ?[]const u8 = switch (status) {
        301, 302, 303, 307, 308 => if (response.head.location) |to| try arena.dupe(u8, to) else null,
        else => null,
    };
    const framed = response.head.content_length != null or response.head.transfer_encoding == .chunked;
    if (location) |to| {
        // A connection whose response has been read can be used again.
        if (framed) _ = response.reader(&.{}).discardRemaining() catch {};
        return .{ .redirect = .{ .status = status, .to = to } };
    }
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var transfer_buffer: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, window);
    const body = reader.allocRemaining(arena, .limited(max_body)) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => |e| return e,
    };
    if (framed and request.reader.state != .ready) _ = request.reader.interface.discardRemaining() catch {};
    return .{ .response = .{ .url = address, .status = status, .content_type = content_type, .headers = lines.items, .body = body } };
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
        const escaped = try escapeUnsafe(gpa, path);
        defer gpa.free(escaped);
        return std.fmt.allocPrint(gpa, "file://{s}", .{escaped});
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
