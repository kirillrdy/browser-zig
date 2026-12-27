//! Decodes the lossless format of WebP, following libwebp.
//! Copyright 2012 Google Inc. All Rights Reserved.
//! Use of this source code is governed by a BSD-style license, https://chromium.googlesource.com/webm/libwebp/+/main/COPYING.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Huffman = @import("Huffman.zig");
const transforms = @import("transforms.zig");

pub const Error = error{InvalidWebp} || Allocator.Error;

pub const Bits = struct {
    data: []const u8,
    window: u64 = 0,
    have: u32 = 0,
    invented: u32 = 0,

    pub inline fn fill(b: *Bits) void {
        if (b.data.len < 8) return b.fillSlowly();
        b.window |= std.mem.readInt(u64, b.data[0..8], .little) << @intCast(b.have);
        const taken = (63 - b.have) >> 3;
        b.data = b.data[taken..];
        b.have += taken * 8;
    }

    fn fillSlowly(b: *Bits) void {
        while (b.have <= 56) : (b.have += 8) {
            if (b.data.len > 0) {
                b.window |= @as(u64, b.data[0]) << @intCast(b.have);
                b.data = b.data[1..];
            } else b.invented += 8;
        }
    }

    pub inline fn skip(b: *Bits, count: u32) void {
        b.window >>= @intCast(count);
        b.have -= count;
    }

    pub fn number(b: *Bits, count: u5) u32 {
        if (b.have < count) b.fill();
        const v: u32 = @intCast(b.window & (@as(u64, 1) << count) - 1);
        b.skip(count);
        return v;
    }

    pub fn ended(b: *const Bits) bool {
        return b.invented > b.have;
    }
};

const literals = 256;
const lengths = 24;
const distances = 40;
const max_cache_bits = 11;

const near_places = [120]u8{
    0x18, 0x07, 0x17, 0x19, 0x28, 0x06, 0x27, 0x29, 0x16, 0x1a, 0x26, 0x2a, 0x38, 0x05, 0x37, 0x39, 0x15, 0x1b, 0x36, 0x3a,
    0x25, 0x2b, 0x48, 0x04, 0x47, 0x49, 0x14, 0x1c, 0x35, 0x3b, 0x46, 0x4a, 0x24, 0x2c, 0x58, 0x45, 0x4b, 0x34, 0x3c, 0x03,
    0x57, 0x59, 0x13, 0x1d, 0x56, 0x5a, 0x23, 0x2d, 0x44, 0x4c, 0x55, 0x5b, 0x33, 0x3d, 0x68, 0x02, 0x67, 0x69, 0x12, 0x1e,
    0x66, 0x6a, 0x22, 0x2e, 0x54, 0x5c, 0x43, 0x4d, 0x65, 0x6b, 0x32, 0x3e, 0x78, 0x01, 0x77, 0x79, 0x53, 0x5d, 0x11, 0x1f,
    0x64, 0x6c, 0x42, 0x4e, 0x76, 0x7a, 0x21, 0x2f, 0x75, 0x7b, 0x31, 0x3f, 0x63, 0x6d, 0x52, 0x5e, 0x00, 0x74, 0x7c, 0x41,
    0x4f, 0x10, 0x20, 0x62, 0x6e, 0x30, 0x73, 0x7d, 0x51, 0x5f, 0x40, 0x72, 0x7e, 0x61, 0x6f, 0x50, 0x71, 0x7f, 0x60, 0x70,
};

const Group = struct {
    green: Huffman,
    red: Huffman,
    blue: Huffman,
    alpha: Huffman,
    distance: Huffman,
    fixed: ?u32,

    fn read(arena: ?Allocator, b: *Bits, cache_size: usize) Error!Group {
        var g: Group = undefined;
        g.green = try .read(arena, b, literals + lengths + cache_size);
        g.red = try .read(arena, b, literals);
        g.blue = try .read(arena, b, literals);
        g.alpha = try .read(arena, b, literals);
        g.distance = try .read(arena, b, distances);
        const is_fixed = g.red.mask == 0 and g.blue.mask == 0 and g.alpha.mask == 0;
        g.fixed = if (is_fixed) @as(u32, g.alpha.table[0].value) << 24 | @as(u32, g.red.table[0].value) << 16 | g.blue.table[0].value else null;
        return g;
    }
};

const Grouping = struct {
    groups: []const Group,
    map: []const u32 = &.{},
    bits: u5 = 0,
    across: usize = 0,

    const unused = std.math.maxInt(u32);

    inline fn at(g: *const Grouping, x: usize, y: usize) *const Group {
        if (g.map.len == 0) return &g.groups[0];
        return &g.groups[g.map[(y >> g.bits) * g.across + (x >> g.bits)]];
    }

    fn read(arena: Allocator, b: *Bits, width: usize, height: usize, cache_size: usize, is_main: bool) Error!Grouping {
        var g: Grouping = .{ .groups = undefined };
        var count: usize = 1;
        var used: []u32 = &.{};
        if (is_main and b.number(1) == 1) {
            g.bits = @intCast(2 + b.number(3));
            g.across = tiles(width, g.bits);
            const map = try readImage(arena, b, g.across, tiles(height, g.bits));
            var most: u32 = 0;
            for (map) |*m| {
                m.* = m.* >> 8 & 0xFFFF;
                most = @max(most, m.*);
            }
            used = try arena.alloc(u32, most + 1);
            @memset(used, unused);
            count = 0;
            for (map) |*m| {
                if (used[m.*] == unused) {
                    used[m.*] = @intCast(count);
                    count += 1;
                }
                m.* = used[m.*];
            }
            g.map = map;
        }
        if (b.ended()) return error.InvalidWebp;
        const groups = try arena.alloc(Group, count);
        if (used.len == 0) groups[0] = try .read(arena, b, cache_size);
        for (used) |to| {
            if (to == unused) _ = try Group.read(null, b, cache_size) else groups[to] = try .read(arena, b, cache_size);
        }
        g.groups = groups;
        return g;
    }
};

pub fn tiles(size: usize, bits: u5) usize {
    return (size + (@as(usize, 1) << bits) - 1) >> bits;
}

const Cache = struct {
    colors: []u32,
    shift: u5,
    done: usize = 0,

    inline fn update(c: *Cache, out: []const u32) void {
        if (c.colors.len == 0) return;
        for (out[c.done..]) |color| c.colors[color *% 0x1e35a7bd >> c.shift] = color;
        c.done = out.len;
    }
};

fn readImage(arena: Allocator, b: *Bits, width: usize, height: usize) Error![]u32 {
    const out = try arena.alloc(u32, width * height);
    const done = try readPixels(arena, b, width, height, out, false);
    if (done < out.len or b.ended()) return error.InvalidWebp;
    return out;
}

fn readPixels(arena: Allocator, b: *Bits, width: usize, height: usize, out: []u32, is_main: bool) Error!usize {
    var cache: Cache = .{ .colors = &.{}, .shift = 0 };
    if (b.number(1) == 1) {
        const bits = b.number(4);
        if (bits < 1 or bits > max_cache_bits) return error.InvalidWebp;
        cache = .{ .colors = try arena.alloc(u32, @as(usize, 1) << @intCast(bits)), .shift = @intCast(32 - bits) };
        @memset(cache.colors, 0);
    }
    const grouping: Grouping = try .read(arena, b, width, height, cache.colors.len, is_main);
    return fillPixels(b, width, out, &cache, &grouping);
}

fn fillPixels(source: *Bits, width: usize, out: []u32, cache: *Cache, grouping: *const Grouping) error{InvalidWebp}!usize {
    var b = source.*;
    defer source.* = b;
    const mask = (@as(usize, 1) << grouping.bits) - 1;
    var at: usize = 0;
    var x: usize = 0;
    var y: usize = 0;
    var group = grouping.at(0, 0);
    while (at < out.len) {
        if (x & mask == 0) group = grouping.at(x, y);
        b.fill();
        const code = group.green.next(&b);
        if (code >= literals and code < literals + lengths) {
            const len = prefixed(&b, code - literals);
            b.fill();
            const place = prefixed(&b, group.distance.next(&b));
            const back = distanceOf(width, place);
            if (b.ended()) return at;
            if (back > at or len > out.len - at) return error.InvalidWebp;
            copy(out[at - back ..], back, len);
            at += len;
            x += len;
            while (x >= width) {
                x -= width;
                y += 1;
            }
            if (at < out.len) group = grouping.at(x, y);
            cache.update(out[0..at]);
            continue;
        }
        if (code < literals) {
            const green = @as(u32, code) << 8;
            if (group.fixed) |color| out[at] = color | green else {
                const red = group.red.next(&b);
                b.fill();
                const blue = group.blue.next(&b);
                out[at] = @as(u32, group.alpha.next(&b)) << 24 | @as(u32, red) << 16 | green | blue;
            }
        } else {
            cache.update(out[0..at]);
            out[at] = cache.colors[code - literals - lengths];
        }
        if (b.ended()) return at;
        at += 1;
        x += 1;
        if (x == width) {
            x = 0;
            y += 1;
            cache.update(out[0..at]);
        }
    }
    return at;
}

inline fn copy(from: []u32, back: usize, len: usize) void {
    if (back >= len) return @memcpy(from[back..][0..len], from[0..len]);
    if (back == 1) return @memset(from[1..][0..len], from[0]);
    for (from[back..][0..len], from[0..len]) |*to, color| to.* = color;
}

inline fn prefixed(b: *Bits, symbol: u32) usize {
    if (symbol < 4) return symbol + 1;
    const extra: u5 = @intCast((symbol - 2) >> 1);
    return (@as(usize, 2 + (symbol & 1)) << extra) + b.number(extra) + 1;
}

fn distanceOf(width: usize, code: usize) usize {
    if (code > near_places.len) return code - near_places.len;
    const place = near_places[code - 1];
    return @max(1, (place >> 4) * width + 8 -| (place & 0xf));
}

pub const Info = struct { width: u32, height: u32, has_alpha: bool };

pub const header_len = 5;

pub fn infoOf(data: []const u8) ?Info {
    if (data.len < header_len or data[0] != 0x2f or data[4] >> 5 != 0) return null;
    const bits = std.mem.readInt(u32, data[1..5], .little);
    return .{ .width = (bits & 0x3fff) + 1, .height = (bits >> 14 & 0x3fff) + 1, .has_alpha = bits >> 28 & 1 == 1 };
}

pub fn decode(gpa: Allocator, data: []const u8, width: usize, height: usize) Error![]u32 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var b: Bits = .{ .data = data };
    var list: [4]transforms.Transform = undefined;
    var count: usize = 0;
    var seen: u4 = 0;
    var packed_width = width;
    while (b.number(1) == 1) {
        const kind = b.number(2);
        const place = @as(u4, 1) << @intCast(kind);
        if (seen & place != 0) return error.InvalidWebp;
        seen |= place;
        list[count] = switch (kind) {
            0, 1 => blk: {
                const bits: u5 = @intCast(2 + b.number(3));
                const map = try readImage(arena, &b, tiles(packed_width, bits), tiles(height, bits));
                const grid: transforms.Grid = .{ .width = packed_width, .bits = bits, .map = map };
                break :blk if (kind == 0) .{ .predict = grid } else .{ .mix = grid };
            },
            2 => .{ .add_green = packed_width },
            else => blk: {
                const colors = b.number(8) + 1;
                const bits: u2 = if (colors > 16) 0 else if (colors > 4) 1 else if (colors > 2) 2 else 3;
                const palette = try arena.create([256]u32);
                @memset(palette, 0);
                @memcpy(palette[0..colors], try readImage(arena, &b, colors, 1));
                for (palette[1..colors], palette[0 .. colors - 1]) |*color, before| color.* = transforms.sum(color.*, before);
                const full = packed_width;
                packed_width = tiles(packed_width, bits);
                break :blk .{ .index = .{ .width = full, .narrow = packed_width, .bits = bits, .palette = palette } };
            },
        };
        count += 1;
    }
    const pixels = try gpa.alloc(u32, width * height);
    errdefer gpa.free(pixels);
    const done = try readPixels(arena, &b, packed_width, height, pixels[0 .. packed_width * height], true);
    const rows = done / packed_width;
    if (rows == 0) return error.InvalidWebp;
    var i = count;
    while (i > 0) {
        i -= 1;
        list[i].undo(pixels, rows);
    }
    @memset(pixels[rows * width ..], 0);
    return pixels;
}

test distanceOf {
    try std.testing.expectEqual(100, distanceOf(100, 1));
    try std.testing.expectEqual(1, distanceOf(100, 2));
    try std.testing.expectEqual(101, distanceOf(100, 3));
    try std.testing.expectEqual(99, distanceOf(100, 4));
    try std.testing.expectEqual(1, distanceOf(1, 4));
    try std.testing.expectEqual(1, distanceOf(100, 121));
}
