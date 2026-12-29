const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Url = struct {
    scheme: []const u8,
    username: []const u8 = "",
    password: []const u8 = "",
    host: []const u8 = "",
    port: []const u8 = "",
    path: []const u8 = "",
    query: []const u8 = "",
    fragment: []const u8 = "",
    has_host: bool = false,

    pub fn hostWithPort(u: *const Url, a: Allocator) Allocator.Error![]const u8 {
        return if (u.port.len == 0) u.host else std.fmt.allocPrint(a, "{s}:{s}", .{ u.host, u.port });
    }

    pub fn origin(u: *const Url, a: Allocator) Allocator.Error![]const u8 {
        if (std.mem.eql(u8, u.scheme, "blob:") and std.mem.startsWith(u8, u.path, "http")) {
            const inner = try parse(a, u.path, null) orelse return "null";
            const is_web = std.mem.eql(u8, inner.scheme, "http:") or std.mem.eql(u8, inner.scheme, "https:");
            return if (is_web) inner.origin(a) else "null";
        }
        if (defaultPort(u.scheme) == null) return "null";
        return std.fmt.allocPrint(a, "{s}//{s}", .{ u.scheme, try u.hostWithPort(a) });
    }

    fn hasOpaquePath(u: *const Url) bool {
        return !u.has_host and !std.mem.startsWith(u8, u.path, "/");
    }

    pub fn format(u: *const Url, a: Allocator) Allocator.Error![]const u8 {
        const before_host = if (u.has_host) "//" else if (std.mem.startsWith(u8, u.path, "//")) "/." else "";
        const at = if (u.username.len + u.password.len > 0) "@" else "";
        const colon = if (u.password.len > 0) ":" else "";
        return std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}", .{ u.scheme, before_host, u.username, colon, u.password, at, try u.hostWithPort(a), u.path, u.query, u.fragment });
    }
};

pub fn defaultPort(scheme: []const u8) ?[]const u8 {
    for ([_][2][]const u8{ .{ "http:", "80" }, .{ "https:", "443" }, .{ "ws:", "80" }, .{ "wss:", "443" }, .{ "ftp:", "21" } }) |p| if (std.mem.eql(u8, p[0], scheme)) return p[1];
    return null;
}

fn isSpecial(scheme: []const u8) bool {
    return defaultPort(scheme) != null or std.mem.eql(u8, scheme, "file:");
}

fn schemeEnd(text: []const u8) ?usize {
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0])) return null;
    for (text, 0..) |c, i| switch (c) {
        ':' => return i,
        'a'...'z', 'A'...'Z', '0'...'9', '+', '-', '.' => {},
        else => return null,
    };
    return null;
}

pub fn parse(a: Allocator, raw: []const u8, base: ?[]const u8) Allocator.Error!?Url {
    var cleaned: std.ArrayList(u8) = .empty;
    for (std.mem.trim(u8, raw, " \t\r\n\x0c\x00")) |c| switch (c) {
        '\t', '\r', '\n' => {},
        else => try cleaned.append(a, c),
    };
    var rest: []const u8 = cleaned.items;
    var u: Url = .{ .scheme = "" };
    if (std.mem.findScalar(u8, rest, '#')) |i| {
        u.fragment = if (i + 1 < rest.len) try encode(a, rest[i..], " \"<>`") else "";
        rest = rest[0..i];
    }
    var parent: ?Url = null;
    if (schemeEnd(rest)) |i| {
        u.scheme = try std.ascii.allocLowerString(a, rest[0 .. i + 1]);
        rest = rest[i + 1 ..];
    } else {
        parent = (try parse(a, base orelse return null, null)) orelse return null;
        if (parent.?.hasOpaquePath() and rest.len > 0) return null;
        u.scheme = parent.?.scheme;
    }
    var query: ?[]const u8 = null;
    if (std.mem.findScalar(u8, rest, '?')) |i| {
        query = if (i + 1 < rest.len) try encode(a, rest[i..], " \"#<>'") else "";
        rest = rest[0..i];
    }
    const special = isSpecial(u.scheme);
    if (special) {
        const copy = try a.dupe(u8, rest);
        std.mem.replaceScalar(u8, copy, '\\', '/');
        rest = copy;
    }
    if (parent) |p| if (!std.mem.startsWith(u8, rest, "//")) {
        const fragment = u.fragment;
        u = p;
        u.fragment = fragment;
        if (rest.len == 0) {
            if (query) |q| u.query = q;
            return u;
        }
        u.query = query orelse "";
        const joined = if (rest[0] == '/') rest else try std.mem.concat(a, u8, &.{ p.path[0 .. (std.mem.findScalarLast(u8, p.path, '/') orelse 0) + @intFromBool(p.path.len > 0)], rest });
        u.path = try normalize(a, joined);
        return u;
    };
    u.query = query orelse "";
    if (!special and !std.mem.startsWith(u8, rest, "//")) {
        u.path = if (std.mem.startsWith(u8, rest, "/")) try normalize(a, rest) else try encode(a, rest, "");
        return u;
    }
    rest = std.mem.trimStart(u8, rest, if (std.mem.eql(u8, u.scheme, "file:")) "" else "/");
    if (std.mem.startsWith(u8, rest, "//")) rest = rest[2..];
    u.has_host = true;
    const end = std.mem.findScalar(u8, rest, '/') orelse rest.len;
    var authority = rest[0..end];
    if (std.mem.findScalarLast(u8, authority, '@')) |i| {
        const user = authority[0..i];
        authority = authority[i + 1 ..];
        const colon = std.mem.findScalar(u8, user, ':') orelse user.len;
        u.username = try encode(a, user[0..colon], " \"#<>?`{}/:;=@[\\]^|");
        if (colon < user.len) u.password = try encode(a, user[colon + 1 ..], " \"#<>?`{}/:;=@[\\]^|");
    }
    const bracket = std.mem.findScalarLast(u8, authority, ']') orelse 0;
    if (std.mem.findScalarPos(u8, authority, bracket, ':')) |i| {
        const port = authority[i + 1 ..];
        authority = authority[0..i];
        for (port) |c| if (!std.ascii.isDigit(c)) return null;
        const number = if (port.len == 0) null else std.fmt.parseInt(u16, port, 10) catch return null;
        if (number) |n| {
            const text = try std.fmt.allocPrint(a, "{d}", .{n});
            if (!std.mem.eql(u8, text, defaultPort(u.scheme) orelse "")) u.port = text;
        }
    }
    if (authority.len == 0 and defaultPort(u.scheme) != null) return null;
    if (std.mem.findAny(u8, authority, " <>^|%#?") != null) return null;
    if (std.mem.findAny(u8, authority, "[]") != null and (authority[0] != '[' or authority.len < 4 or std.mem.findAny(u8, authority[1 .. authority.len - 1], "[]") != null or authority[authority.len - 1] != ']')) return null;
    u.host = try std.ascii.allocLowerString(a, authority);
    u.path = if (special or end < rest.len) try normalize(a, if (end < rest.len) rest[end..] else "/") else "";
    return u;
}

pub fn originOf(a: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const u = try parse(a, url, null) orelse return "null";
    return u.origin(a);
}

fn normalize(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, if (path.len > 0 and path[0] == '/') path[1..] else path, '/');
    while (it.next()) |part| {
        const last = it.peek() == null;
        if (std.mem.eql(u8, part, "..") or std.ascii.eqlIgnoreCase(part, "%2e%2e")) {
            _ = parts.pop();
            if (last) try parts.append(a, "");
        } else if (std.mem.eql(u8, part, ".") or std.ascii.eqlIgnoreCase(part, "%2e")) {
            if (last) try parts.append(a, "");
        } else try parts.append(a, part);
    }
    var out: std.ArrayList(u8) = .empty;
    for (parts.items) |p| {
        try out.append(a, '/');
        try out.appendSlice(a, p);
    }
    if (out.items.len == 0) try out.append(a, '/');
    return encode(a, out.items, " \"#<>?`{}");
}

pub fn encode(a: Allocator, text: []const u8, set: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, text.len);
    for (text) |c| {
        if (c < 0x20 or c >= 0x7F or std.mem.findScalar(u8, set, c) != null) try out.print(a, "%{X:0>2}", .{c}) else try out.append(a, c);
    }
    return out.items;
}

test parse {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, ?[]const u8, ?[]const u8 };
    for ([_]Case{
        .{ "HTTP://Example.com:80/a/../b?x=1#y", null, "http://example.com/b?x=1#y" },
        .{ "../c d?q", "https://e.com/a/b/x?z#f", "https://e.com/a/c%20d?q" },
        .{ "#top", "https://e.com/a?z#f", "https://e.com/a?z#top" },
        .{ "?n", "https://e.com/a?z#f", "https://e.com/a?n" },
        .{ "//other/p", "https://e.com/a", "https://other/p" },
        .{ "file:///tmp/x", null, "file:///tmp/x" },
        .{ "y.js", "file:///tmp/x/index.html", "file:///tmp/x/y.js" },
        .{ "data:text/plain,hi there", null, "data:text/plain,hi there" },
        .{ "https://u:p@h:8080", null, "https://u:p@h:8080/" },
        .{ "/_next/a.mp3?v#f", "x:/", "x:/_next/a.mp3?v#f" },
        .{ "../c", "x:/a/b/d", "x:/a/c" },
        .{ "//h/p", "x:/a", "x://h/p" },
        .{ "https://e.com/a", "x:/", "https://e.com/a" },
        .{ "x:/a/../b", null, "x:/b" },
        .{ "x:/..//a", null, "x:/.//a" },
        .{ "a", "data:text/plain,x", null },
        .{ "a", "mailto:x@e.com", null },
        .{ "relative", null, null },
        .{ "http://", null, null },
        .{ "http://h:99999/", null, null },
    }) |case| {
        const u = try parse(a, case[0], case[1]);
        if (case[2]) |want| try std.testing.expectEqualStrings(want, try u.?.format(a)) else try std.testing.expect(u == null);
    }
}
