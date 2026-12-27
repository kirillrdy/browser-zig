//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const tagOf = @import("unicode.zig").tagOf;

const data = @embedFile("languages.bin");

pub const Tags = struct {
    items: [3]u32 = @splat(0),
    count: usize = 0,

    fn add(t: *Tags, tag: u32) void {
        if (t.count == 3 or tag == 0) return;
        t.items[t.count] = tag;
        t.count += 1;
    }

    pub fn slice(t: *const Tags) []const u32 {
        return t.items[0..t.count];
    }
};

fn keyAt(i: usize) u32 {
    return std.mem.readInt(u32, data[i * 8 ..][0..4], .big);
}

pub fn tagsOf(language: []const u8) Tags {
    var tags: Tags = .{};
    var parts = std.mem.tokenizeAny(u8, language, "-_");
    const first = parts.next() orelse return tags;
    if (first.len != 2 and first.len != 3) return tags;
    if (std.ascii.eqlIgnoreCase(first, "zh")) if (chinese(&parts)) |found| return found;
    var key: [4]u8 = "    ".*;
    for (first, key[0..first.len]) |c, *k| k.* = std.ascii.toLower(c);
    const wanted = std.mem.readInt(u32, &key, .big);
    var i: usize = 0;
    var high: usize = data.len / 8;
    while (i < high) {
        const middle = (i + high) / 2;
        if (keyAt(middle) < wanted) i = middle + 1 else high = middle;
    }
    if (i < data.len / 8 and keyAt(i) == wanted) {
        while (i < data.len / 8 and keyAt(i) == wanted) : (i += 1) tags.add(std.mem.readInt(u32, data[i * 8 + 4 ..][0..4], .big));
    } else if (first.len == 3) {
        for (key[0..3]) |*k| k.* = std.ascii.toUpper(k.*);
        tags.add(std.mem.readInt(u32, &key, .big));
    }
    return tags;
}

fn chinese(parts: *std.mem.TokenIterator(u8, .any)) ?Tags {
    var tags: Tags = .{};
    var is_traditional = false;
    while (parts.next()) |p| {
        if (std.ascii.eqlIgnoreCase(p, "hant")) is_traditional = true;
        if (std.ascii.eqlIgnoreCase(p, "hans")) {
            tags.add(comptime tagOf("ZHS "));
            return tags;
        }
        if (std.ascii.eqlIgnoreCase(p, "mo")) tags.add(comptime tagOf("ZHTM"));
        if (std.ascii.eqlIgnoreCase(p, "hk") or std.ascii.eqlIgnoreCase(p, "mo")) {
            tags.add(comptime tagOf("ZHH "));
            return tags;
        }
        if (std.ascii.eqlIgnoreCase(p, "tw")) is_traditional = true;
    }
    if (!is_traditional) return null;
    tags.add(comptime tagOf("ZHT "));
    return tags;
}

test tagsOf {
    try std.testing.expectEqualSlices(u32, &.{tagOf("TRK ")}, tagsOf("tr").slice());
    try std.testing.expectEqualSlices(u32, &.{tagOf("SRB ")}, tagsOf("sr-Latn-RS").slice());
    try std.testing.expectEqualSlices(u32, &.{tagOf("ZHT ")}, tagsOf("zh-Hant").slice());
    try std.testing.expectEqualSlices(u32, &.{tagOf("ZHS ")}, tagsOf("zh-CN").slice());
    try std.testing.expectEqualSlices(u32, &.{tagOf("QQZ ")}, tagsOf("qqz").slice());
    try std.testing.expectEqual(0, tagsOf("").count);
}
