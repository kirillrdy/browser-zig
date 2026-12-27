//! Follows libwebp. Copyright 2012 Google Inc. All Rights Reserved.
//! Use of this source code is governed by a BSD-style license, https://chromium.googlesource.com/webm/libwebp/+/main/COPYING.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Bits = @import("vp8l.zig").Bits;

const Huffman = @This();

table: [*]const Entry,
mask: u32,
root: u5,

const Entry = packed struct(u32) { value: u16, bits: u8, is_link: bool = false, _: u7 = 0 };

const max_len = 15;
const max_root = 8;
const max_symbols = 256 + 24 + (1 << 11);
const length_order = [19]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

const Room = [4096]Entry;

pub inline fn next(h: *const Huffman, b: *Bits) u16 {
    var entry = h.table[@as(u32, @truncate(b.window)) & h.mask];
    if (entry.is_link) {
        @branchHint(.unlikely);
        b.skip(h.root);
        const rest = @as(u32, @truncate(b.window)) & (@as(u32, 1) << @intCast(entry.bits)) - 1;
        entry = h.table[entry.value + rest];
    }
    b.skip(entry.bits);
    return entry.value;
}

pub fn read(arena: ?Allocator, b: *Bits, count: usize) (error{InvalidWebp} || Allocator.Error)!Huffman {
    var room: Room = undefined;
    var memory: [max_symbols]u8 = undefined;
    const lens = memory[0..count];
    @memset(lens, 0);
    if (b.number(1) == 1) {
        const has_two = b.number(1) == 1;
        memory[b.number(if (b.number(1) == 1) 8 else 1)] = 1;
        if (has_two) memory[b.number(8)] = 1;
    } else try readLengths(b, lens);
    if (b.ended()) return error.InvalidWebp;
    const h, const size = try build(&room, lens);
    const kept = arena orelse return h;
    return .{ .table = (try kept.dupe(Entry, room[0..size])).ptr, .mask = h.mask, .root = h.root };
}

fn readLengths(b: *Bits, lens: []u8) error{InvalidWebp}!void {
    var room: Room = undefined;
    var own: [19]u8 = @splat(0);
    for (length_order[0 .. b.number(4) + 4]) |i| own[i] = @intCast(b.number(3));
    const h, _ = try build(&room, &own);
    var left: usize = lens.len;
    if (b.number(1) == 1) {
        const bits: u5 = @intCast(2 + 2 * b.number(3));
        left = 2 + b.number(bits);
        if (left > lens.len) return error.InvalidWebp;
    }
    var before: u8 = 8;
    var at: usize = 0;
    while (at < lens.len and left > 0) : (left -= 1) {
        b.fill();
        const code = h.next(b);
        if (code < 16) {
            lens[at] = @intCast(code);
            if (code != 0) before = lens[at];
            at += 1;
            continue;
        }
        const repeat = switch (code) {
            16 => 3 + b.number(2),
            17 => 3 + b.number(3),
            else => 11 + b.number(7),
        };
        if (repeat > lens.len - at) return error.InvalidWebp;
        @memset(lens[at..][0..repeat], if (code == 16) before else 0);
        at += repeat;
    }
}

fn build(table: *Room, lens: []const u8) error{InvalidWebp}!struct { Huffman, usize } {
    var counts: [max_len + 1]u32 = @splat(0);
    for (lens) |len| counts[len] += 1;
    counts[0] = 0;
    var starts: [max_len + 2]u32 = undefined;
    starts[0] = 0;
    var longest: u5 = 0;
    for (counts, 0..) |count, len| {
        starts[len + 1] = starts[len] + count;
        if (count > 0) longest = @intCast(len);
    }
    const total = starts[max_len + 1];
    if (total == 0) return error.InvalidWebp;
    var sorted: [max_symbols]u16 = undefined;
    for (lens, 0..) |len, symbol| if (len > 0) {
        sorted[starts[len]] = @intCast(symbol);
        starts[len] += 1;
    };
    if (total == 1) {
        table[0] = .{ .value = sorted[0], .bits = 0 };
        return .{ .{ .table = table, .mask = 0, .root = 0 }, 1 };
    }
    var open: i64 = 1;
    for (counts[1..]) |count| {
        open = open * 2 - count;
        if (open < 0) return error.InvalidWebp;
    }
    if (open != 0) return error.InvalidWebp;

    const root: u5 = @min(longest, max_root);
    const mask = (@as(u32, 1) << root) - 1;
    var size: usize = mask + 1;
    var part = table[0..size];
    var key: u32 = 0;
    var symbol: usize = 0;
    var low: u32 = std.math.maxInt(u32);
    for (1..longest + 1) |length| {
        const len: u5 = @intCast(length);
        while (counts[len] > 0) : (counts[len] -= 1) {
            if (len > root and key & mask != low) {
                low = key & mask;
                const bits = partBits(&counts, len, root);
                const part_len = @as(usize, 1) << bits;
                if (part_len > table.len - size) return error.InvalidWebp;
                part = table[size..][0..part_len];
                table[low] = .{ .value = @intCast(size), .bits = bits, .is_link = true };
                size += part_len;
            }
            const used = if (len > root) len - root else len;
            var at: usize = if (len > root) key >> root else key;
            while (at < part.len) : (at += @as(usize, 1) << used) part[at] = .{ .value = sorted[symbol], .bits = used };
            symbol += 1;
            key = following(key, len);
        }
    }
    return .{ .{ .table = table, .mask = mask, .root = root }, size };
}

fn following(key: u32, len: u5) u32 {
    var step = @as(u32, 1) << (len - 1);
    while (key & step != 0) step >>= 1;
    return if (step == 0) key else (key & (step - 1)) + step;
}

fn partBits(counts: *const [max_len + 1]u32, first: u5, root: u5) u5 {
    var len = first;
    var left = @as(i64, 1) << (len - root);
    while (len < max_len) {
        left -= counts[len];
        if (left <= 0) break;
        len += 1;
        left <<= 1;
    }
    return len - root;
}
