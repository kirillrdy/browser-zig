const std = @import("std");
const base64 = @import("base64.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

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
};

const max_body = 32 << 20;

pub fn load(arena: Allocator, client: *std.http.Client, url: []const u8) ![]const u8 {
    return (try fetch(arena, client, url)).body;
}

pub fn fetch(arena: Allocator, client: *std.http.Client, url: []const u8) !Response {
    return send(arena, client, .{ .url = url });
}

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

pub fn send(arena: Allocator, client: *std.http.Client, options: Request) !Response {
    const url = options.url;
    if (std.ascii.startsWithIgnoreCase(url, "data:")) return decodeData(arena, url);
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "file")) {
        const path = try uri.path.toRawMaybeAlloc(arena);
        const name = if (std.mem.endsWith(u8, path, "/")) try std.mem.concat(arena, u8, &.{ path, "index.html" }) else path;
        const body = try Io.Dir.cwd().readFileAlloc(client.io, name, arena, .limited(max_body));
        return .{ .url = url, .body = body, .content_type = contentTypeOf(name) };
    }
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.UnsupportedScheme;
    if (uri.host == null) return error.InvalidUrl;

    const method = std.meta.stringToEnum(std.http.Method, options.method) orelse return error.UnsupportedMethod;
    const accept = [_]std.http.Header{.{ .name = "accept", .value = "text/html,text/css,text/plain;q=0.9,*/*;q=0.5" }};
    var request = try client.request(method, uri, .{
        .redirect_behavior = .init(10),
        .headers = .{
            .user_agent = .{ .override = "Mozilla/5.0 (X11; Linux x86_64)" },
            .accept_encoding = .{ .override = "gzip, deflate" },
        },
        .extra_headers = try std.mem.concat(arena, std.http.Header, &.{ &accept, options.headers }),
    });
    defer request.deinit();
    const none: ?[]const u8 = if (method.requestHasBody()) "" else null;
    if (options.body orelse none) |body| try request.sendBodyComplete(try arena.dupe(u8, body)) else try request.sendBodiless();
    var response = try request.receiveHead(try arena.alloc(u8, 16 * 1024));

    const status: u16 = @backingInt(response.head.status);
    const content_type = try arena.dupe(u8, response.head.content_type orelse "");
    var headers: std.ArrayList(u8) = .empty;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| try headers.print(arena, "{s}: {s}\r\n", .{ h.name, h.value });
    const final_url = try std.fmt.allocPrint(arena, "{f}", .{request.uri.fmt(.{
        .scheme = true,
        .authority = true,
        .path = true,
        .query = true,
    })});
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var transfer_buffer: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, window);
    const body = reader.allocRemaining(arena, .limited(max_body)) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => |e| return e,
    };
    const framed = response.head.content_length != null or response.head.transfer_encoding == .chunked;
    if (framed and request.reader.state != .ready) _ = request.reader.interface.discardRemaining() catch {};
    return .{ .url = final_url, .status = status, .content_type = content_type, .headers = headers.items, .body = body };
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
