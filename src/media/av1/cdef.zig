//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");
const Frame = @import("Frame.zig");
const Picture = @import("Picture.zig");

pub const missing: u16 = 0x8000;

pub fn isUsed(f: *const Frame) bool {
    const h = f.header;
    if (!f.sequence.has_cdef or h.is_lossless or h.block_copy) return false;
    for (h.cdef_strengths[0 .. @as(usize, 1) << h.cdef_bits]) |pair| for (pair) |s| {
        if (s[0] != 0 or s[1] != 0) return true;
    };
    return false;
}

pub fn surround(f: *const Frame) void {
    const p = &f.picture;
    for (p.planes[0..p.count], 0..) |*plane, i| {
        const half_x: u1 = if (i > 0) p.half_x else 0;
        const half_y: u1 = if (i > 0) p.half_y else 0;
        plane.surround(f.columns * 4 >> half_x, f.rows * 4 >> half_y, missing);
    }
}

pub fn run(f: *const Frame, out: *const Picture, from: usize, to: usize) void {
    const p = &f.picture;
    for (p.planes[0..p.count], out.planes[0..p.count], 0..) |*in, *o, i| {
        const half_x: u1 = if (i > 0) p.half_x else 0;
        const half_y: u1 = if (i > 0) p.half_y else 0;
        const width = f.columns * 4 >> half_x;
        for (from * 4 >> half_y..@min(to, f.rows) * 4 >> half_y) |y| @memcpy(o.at(0, y)[0..width], in.at(0, y)[0..width]);
    }
    var y = from;
    while (y < @min(to, f.rows)) : (y += 2) {
        var x: usize = 0;
        while (x < f.columns) : (x += 2) {
            const strength = f.strengths[(y >> 4) * f.strength_stride + (x >> 4)];
            if (strength == -1 or f.sharp_blocks[(y >> 1) * (f.stride / 2) + (x >> 1)] == 0) continue;
            filterSquare(f, out, x, y, &f.header.cdef_strengths[@intCast(strength)]);
        }
    }
}

fn filterSquare(f: *const Frame, out: *const Picture, x: usize, y: usize, strengths: *const [2][2]u5) void {
    const p = &f.picture;
    const scale: u5 = p.depth - 8;
    const damping: i32 = @as(i32, f.header.cdef_damping) + scale;
    const luma = p.planes[0].at(x * 4, y * 4);
    var direction: u3 = 0;
    var variance: u32 = 0;
    if (strengths[0][0] != 0 or strengths[1][0] != 0) direction = findDirection(luma, p.planes[0].stride, scale, &variance);
    const first = adjusted(@as(i32, strengths[0][0]) << scale, variance);
    filter(8, 8, .{
        .in = luma,
        .out = out.planes[0].at(x * 4, y * 4),
        .stride = p.planes[0].stride,
        .primary = first,
        .tap = 4 - (first >> scale & 1),
        .secondary = @as(i32, strengths[0][1]) << scale,
        .direction = if (strengths[0][0] != 0) direction else 0,
        .damping = damping,
    });
    if (p.count == 1) return;
    const chroma = @as(i32, strengths[1][0]) << scale;
    const turned: u3 = if (chroma == 0) 0 else if (p.half_x == 1 and p.half_y == 0) ([8]u3{ 7, 0, 2, 4, 5, 6, 6, 6 })[direction] else direction;
    for (p.planes[1..3], out.planes[1..3]) |*in, *o| {
        const px = x * 4 >> p.half_x;
        const py = y * 4 >> p.half_y;
        const job: Job = .{
            .in = in.at(px, py),
            .out = o.at(px, py),
            .stride = in.stride,
            .primary = chroma,
            .tap = 4 - (chroma >> scale & 1),
            .secondary = @as(i32, strengths[1][1]) << scale,
            .direction = turned,
            .damping = damping - 1,
        };
        if (p.half_x == 0) filter(8, 8, job) else if (p.half_y == 0) filter(4, 8, job) else filter(4, 4, job);
    }
}

fn adjusted(strength: i32, variance: u32) i32 {
    if (variance == 0) return 0;
    const i: i32 = if (variance >> 6 != 0) @min(std.math.log2_int(u32, variance >> 6), 12) else 0;
    return (strength * (4 + i) + 8) >> 4;
}

const Job = struct {
    in: [*]const u16,
    out: [*]u16,
    stride: usize,
    primary: i32,
    tap: i32,
    secondary: i32,
    direction: u3,
    damping: i32,
};

const directions = [8][2][2]isize{
    .{ .{ -1, 1 }, .{ -2, 2 } },
    .{ .{ 0, 1 }, .{ -1, 2 } },
    .{ .{ 0, 1 }, .{ 0, 2 } },
    .{ .{ 0, 1 }, .{ 1, 2 } },
    .{ .{ 1, 1 }, .{ 2, 2 } },
    .{ .{ 1, 0 }, .{ 2, 1 } },
    .{ .{ 1, 0 }, .{ 2, 0 } },
    .{ .{ 1, 0 }, .{ 2, -1 } },
};

fn shiftOf(damping: i32, strength: i32) u4 {
    if (strength == 0) return 0;
    return @intCast(@max(0, damping - std.math.log2_int(u32, @intCast(strength))));
}

fn filter(comptime width: usize, comptime height: usize, j: Job) void {
    if (j.primary == 0 and j.secondary == 0) return;
    const V = @Vector(width, i16);
    const U = @Vector(width, u16);
    const primary_shift = shiftOf(j.damping, j.primary);
    const secondary_shift = shiftOf(j.damping, j.secondary);
    for (0..height) |y| {
        const line = j.in + y * j.stride;
        const px: U = line[0..width].*;
        var sum: V = @splat(0);
        var low = px;
        var high = px;
        for (0..2) |k| {
            if (j.primary != 0) {
                const tap: V = @splat(@intCast(if (k == 0) j.tap else (j.tap & 3) | 2));
                const pair = sample(width, line, j.stride, directions[j.direction][k]);
                for (pair) |v| {
                    sum +%= tap *% constrain(width, v, px, j.primary, primary_shift);
                    low = @min(low, v);
                    high = @select(u16, v == @as(U, @splat(missing)), high, @max(high, v));
                }
            }
            if (j.secondary != 0) for ([2]u3{ j.direction +% 2, j.direction -% 2 }) |direction| {
                const tap: V = @splat(@intCast(2 - k));
                const pair = sample(width, line, j.stride, directions[direction][k]);
                for (pair) |v| {
                    sum +%= tap *% constrain(width, v, px, j.secondary, secondary_shift);
                    low = @min(low, v);
                    high = @select(u16, v == @as(U, @splat(missing)), high, @max(high, v));
                }
            };
        }
        const negative = sum >> @splat(15);
        const moved = @as(V, @bitCast(px)) +% ((sum +% negative +% @as(V, @splat(8))) >> @splat(4));
        const result = @min(@max(moved, @as(V, @bitCast(low))), @as(V, @bitCast(high)));
        (j.out + y * j.stride)[0..width].* = @as(U, @bitCast(result));
    }
}

inline fn sample(comptime width: usize, line: [*]const u16, stride: usize, step: [2]isize) [2]@Vector(width, u16) {
    const offset = step[0] * @as(isize, @intCast(stride)) + step[1];
    const near: usize = @abs(offset);
    const ahead = (line + near)[0..width].*;
    const behind = (line - near)[0..width].*;
    return .{ ahead, behind };
}

inline fn constrain(comptime width: usize, v: @Vector(width, u16), px: @Vector(width, u16), strength: i32, shift: u4) @Vector(width, i16) {
    const V = @Vector(width, i16);
    const U = @Vector(width, u16);
    const difference: V = @bitCast(v -% px);
    const size: U = @abs(difference);
    const allowed = @as(U, @splat(@intCast(strength))) -| (size >> @splat(shift));
    const amount: V = @bitCast(@min(size, allowed));
    const signed = @select(i16, difference < @as(V, @splat(0)), -%amount, amount);
    return @select(i16, v == @as(U, @splat(missing)), @as(V, @splat(0)), signed);
}

fn findDirection(pixels: [*]const u16, stride: usize, scale: u5, variance: *u32) u3 {
    var lines: [2][8]i32 = @splat(@splat(0));
    var diagonals: [2][15]i32 = @splat(@splat(0));
    var steep: [4][11]i32 = @splat(@splat(0));
    for (0..8) |y| for (0..8) |x| {
        const v = @as(i32, pixels[y * stride + x] >> @as(u4, @intCast(scale))) - 128;
        diagonals[0][y + x] += v;
        steep[0][y + (x >> 1)] += v;
        lines[0][y] += v;
        steep[1][3 + y - (x >> 1)] += v;
        diagonals[1][7 + y - x] += v;
        steep[2][3 - (y >> 1) + x] += v;
        lines[1][x] += v;
        steep[3][(y >> 1) + x] += v;
    };
    var costs: [8]u32 = @splat(0);
    for (0..8) |n| {
        costs[2] += square(lines[0][n]);
        costs[6] += square(lines[1][n]);
    }
    costs[2] *= 105;
    costs[6] *= 105;
    const shares = [7]u32{ 840, 420, 280, 210, 168, 140, 120 };
    for (shares, 0..) |share, n| {
        costs[0] += (square(diagonals[0][n]) + square(diagonals[0][14 - n])) * share;
        costs[4] += (square(diagonals[1][n]) + square(diagonals[1][14 - n])) * share;
    }
    costs[0] += square(diagonals[0][7]) * 105;
    costs[4] += square(diagonals[1][7]) * 105;
    for (steep, 0..) |sums, n| {
        const cost = &costs[n * 2 + 1];
        for (sums[3..8]) |v| cost.* += square(v);
        cost.* *= 105;
        for (0..3) |m| cost.* += (square(sums[m]) + square(sums[10 - m])) * shares[2 * m + 1];
    }
    var best: u3 = 0;
    for (costs, 0..) |cost, n| if (cost > costs[best]) {
        best = @intCast(n);
    };
    variance.* = (costs[best] - costs[best ^ 4]) >> 10;
    return best;
}

fn square(v: i32) u32 {
    return @intCast(v * v);
}
