const std = @import("std");
const tables = @import("tables.zig");
const Bits = @import("Bits.zig");

const Cabac = @This();

states: [460]u8,
value: u64 = 0,
range: u32 = 510,
spare: i32 = 0,
data: []const u8,
at: usize = 0,

const significant = [5]u16{ 105, 120, 134, 149, 152 };
const last = [5]u16{ 166, 181, 195, 210, 213 };
const magnitude = [5]u16{ 227, 237, 247, 257, 266 };
const significant_8x8 = [63]u8{
    0,  1,  2,  3,  4,  5,  5,  4, 4,  3,  3,  4,  4,  4,  5,  5,
    4,  4,  4,  4,  3,  3,  6,  7, 7,  7,  8,  9,  10, 9,  8,  7,
    7,  6,  11, 12, 13, 11, 6,  7, 8,  9,  14, 10, 9,  8,  6,  11,
    12, 13, 11, 6,  9,  14, 10, 9, 11, 12, 13, 11, 14, 10, 12,
};
const last_8x8 = [63]u8{
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
    3, 3, 3, 3, 3, 3, 3, 3, 4, 4, 4, 4, 4, 4, 4, 4,
    5, 5, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7, 8, 8, 8,
};

pub fn init(padded: []const u8, at: usize, table: u2, qp: u8) Cabac {
    var c: Cabac = .{ .states = undefined, .data = padded };
    for (&c.states, &tables.contexts[table]) |*s, mn| {
        const v: u8 = @intCast(std.math.clamp((@as(i32, mn[0]) * qp >> 4) + mn[1], 1, 126));
        s.* = if (v <= 63) (63 - v) << 1 else (v - 64) << 1 | 1;
    }
    c.start(at);
    return c;
}

fn start(c: *Cabac, at: usize) void {
    c.at = at;
    c.range = 510;
    c.value = 0;
    c.spare = -9;
    c.fill();
}

fn fill(c: *Cabac) void {
    var next: u32 = 0;
    if (c.at + 4 <= c.data.len) next = std.mem.readInt(u32, c.data[c.at..][0..4], .big);
    c.at += 4;
    c.value = c.value << 32 | next;
    c.spare += 32;
}

pub fn isOverrun(c: *const Cabac) bool {
    return c.at > c.data.len;
}

pub fn bin(c: *Cabac, context: usize) bool {
    const s = &c.states[context];
    const state = s.*;
    if (c.spare < 8) c.fill();
    const lps: u32 = tables.range_lps[state >> 1][c.range >> 6 & 3];
    const range = c.range - lps;
    const scaled = @as(u64, range) << @intCast(c.spare);
    if (c.value < scaled) {
        const shift: u5 = @intCast((range >> 8) ^ 1);
        c.range = range << shift;
        c.spare -= shift;
        if (state < 124) s.* = state + 2;
        return state & 1 != 0;
    }
    c.value -= scaled;
    const shift: u5 = @intCast(@clz(lps) - 23);
    c.range = lps << shift;
    c.spare -= shift;
    s.* = if (state < 2) state ^ 1 else tables.next_lps[state >> 1] << 1 | (state & 1);
    return state & 1 == 0;
}

pub fn bypass(c: *Cabac) bool {
    if (c.spare < 8) c.fill();
    c.spare -= 1;
    const scaled = @as(u64, c.range) << @intCast(c.spare);
    if (c.value < scaled) return false;
    c.value -= scaled;
    return true;
}

pub fn terminate(c: *Cabac) bool {
    if (c.spare < 8) c.fill();
    c.range -= 2;
    if (c.value >= @as(u64, c.range) << @intCast(c.spare)) return true;
    if (c.range < 256) {
        c.range <<= 1;
        c.spare -= 1;
    }
    return false;
}

pub fn raw(c: *Cabac, count: usize) ?[]const u8 {
    const at = (c.at * 8 - @as(usize, @intCast(c.spare)) + 7 + 7) / 8;
    if (at + count > c.data.len - Bits.padding) return null;
    c.start(at + count);
    return c.data[at..][0..count];
}

pub fn coefficients(c: *Cabac, category: u3, limit: u8, out: *[64]i32) u8 {
    var positions: [64]u8 = undefined;
    var count: u8 = 0;
    var i: u8 = 0;
    if (category == 5) {
        while (i < 63) : (i += 1) {
            if (!c.bin(402 + @as(usize, significant_8x8[i]))) continue;
            positions[count] = i;
            count += 1;
            if (c.bin(417 + @as(usize, last_8x8[i]))) break;
        }
    } else {
        const s = significant[category];
        const l = last[category];
        while (i < limit - 1) : (i += 1) {
            if (!c.bin(s + i)) continue;
            positions[count] = i;
            count += 1;
            if (c.bin(l + i)) break;
        }
    }
    if (i == limit - 1) {
        positions[count] = i;
        count += 1;
    }
    const base: usize = if (category == 5) 426 else magnitude[category];
    const most: u8 = if (category == 3) 3 else 4;
    var ones: u8 = 0;
    var bigger: u8 = 0;
    var k = count;
    while (k > 0) {
        k -= 1;
        var level: i32 = 1;
        if (c.bin(base + if (bigger != 0) 0 else @min(4, 1 + ones))) {
            const context = base + 5 + @min(most, bigger);
            level = 2;
            while (level < 15 and c.bin(context)) level += 1;
            if (level == 15) level += c.golomb(0);
            bigger += 1;
        } else {
            ones += 1;
        }
        out[positions[k]] = if (c.bypass()) -level else level;
    }
    return count;
}

pub fn golomb(c: *Cabac, first: u5) i32 {
    var k = first;
    var v: i32 = 0;
    while (c.bypass()) {
        v += @as(i32, 1) << k;
        k += 1;
        if (k > 24) return 0;
    }
    while (k > 0) {
        k -= 1;
        v += @as(i32, @intFromBool(c.bypass())) << k;
    }
    return v;
}
