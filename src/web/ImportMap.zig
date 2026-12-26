const std = @import("std");
const Allocator = std.mem.Allocator;
const net = @import("../net.zig");

const ImportMap = @This();

imports: Table = .empty,
scopes: std.StringArrayHashMapUnmanaged(Table) = .empty,

const Table = std.StringArrayHashMapUnmanaged(?[]const u8);

pub fn add(m: *ImportMap, arena: Allocator, text: []const u8, base: []const u8) Allocator.Error!bool {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return false,
    };
    if (root != .object) return false;
    if (root.object.get("imports")) |imports| {
        if (imports != .object) return false;
        try fill(&m.imports, arena, imports.object, base);
    }
    if (root.object.get("scopes")) |scopes| {
        if (scopes != .object) return false;
        for (scopes.object.keys(), scopes.object.values()) |prefix, table| {
            if (table != .object) return false;
            const url = net.resolve(arena, base, prefix) catch continue;
            const entry = try m.scopes.getOrPut(arena, url);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try fill(entry.value_ptr, arena, table.object, base);
        }
    }
    return true;
}

fn fill(table: *Table, arena: Allocator, from: std.json.ObjectMap, base: []const u8) Allocator.Error!void {
    for (from.keys(), from.values()) |specifier, address| {
        if (specifier.len == 0) continue;
        const key = try asUrl(arena, base, specifier) orelse specifier;
        const entry = try table.getOrPut(arena, key);
        if (entry.found_existing) continue;
        const url = if (address == .string) try asUrl(arena, base, address.string) else null;
        const is_folder = std.mem.endsWith(u8, key, "/");
        entry.value_ptr.* = if (url) |u| (if (is_folder and !std.mem.endsWith(u8, u, "/")) null else u) else null;
    }
}

fn asUrl(arena: Allocator, base: []const u8, specifier: []const u8) Allocator.Error!?[]const u8 {
    const is_relative = std.mem.startsWith(u8, specifier, "/") or std.mem.startsWith(u8, specifier, "./") or std.mem.startsWith(u8, specifier, "../");
    if (!is_relative and std.mem.findScalar(u8, specifier, ':') == null) return null;
    return net.resolve(arena, base, specifier) catch null;
}

pub fn resolve(m: *const ImportMap, arena: Allocator, base: []const u8, specifier: []const u8) Allocator.Error!?[]const u8 {
    const url = try asUrl(arena, base, specifier);
    const key = url orelse specifier;
    var limit: usize = std.math.maxInt(usize);
    while (true) {
        var best: ?usize = null;
        for (m.scopes.keys(), 0..) |prefix, i| {
            if (prefix.len >= limit) continue;
            const applies = std.mem.eql(u8, prefix, base) or (std.mem.endsWith(u8, prefix, "/") and std.mem.startsWith(u8, base, prefix));
            if (applies and (best == null or prefix.len > m.scopes.keys()[best.?].len)) best = i;
        }
        const i = best orelse break;
        if (try find(&m.scopes.values()[i], arena, key)) |target| return target.url;
        limit = m.scopes.keys()[i].len;
    }
    if (try find(&m.imports, arena, key)) |target| return target.url;
    return url;
}

const Target = struct { url: ?[]const u8 };

fn find(table: *const Table, arena: Allocator, key: []const u8) Allocator.Error!?Target {
    if (table.get(key)) |url| return .{ .url = url };
    var longest: usize = 0;
    var folder: ?[]const u8 = null;
    for (table.keys(), table.values()) |prefix, url| {
        if (prefix.len <= longest or !std.mem.endsWith(u8, prefix, "/") or !std.mem.startsWith(u8, key, prefix)) continue;
        longest = prefix.len;
        folder = url;
    }
    if (longest == 0) return null;
    return .{ .url = net.resolve(arena, folder orelse return .{ .url = null }, key[longest..]) catch null };
}

test "bare names, folders, scopes and the first map win" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const base = "https://a.test/dir/page.html";
    var m: ImportMap = .{};
    try std.testing.expect(try m.add(arena,
        \\{"imports":{"react":"/r.js","lib/":"./lib/","none":null},"scopes":{"/old/":{"react":"/r1.js"}}}
    , base));
    try std.testing.expect(try m.add(arena,
        \\{"imports":{"react":"/other.js"}}
    , base));
    try std.testing.expect(!try m.add(arena, "nope", base));
    try std.testing.expectEqualStrings("https://a.test/r.js", (try m.resolve(arena, base, "react")).?);
    try std.testing.expectEqualStrings("https://a.test/r1.js", (try m.resolve(arena, "https://a.test/old/x.js", "react")).?);
    try std.testing.expectEqualStrings("https://a.test/dir/lib/x/y.js", (try m.resolve(arena, base, "lib/x/y.js")).?);
    try std.testing.expectEqualStrings("https://a.test/dir/z.js", (try m.resolve(arena, base, "./z.js")).?);
    try std.testing.expectEqual(null, try m.resolve(arena, base, "none"));
    try std.testing.expectEqual(null, try m.resolve(arena, base, "unknown"));
}
