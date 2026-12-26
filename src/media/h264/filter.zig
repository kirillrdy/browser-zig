const std = @import("std");

const alphas = [52]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 4, 5, 6, 7, 8, 9, 10, 12, 13, 15, 17, 20, 22, 25, 28, 32, 36, 40, 45, 50, 56, 63, 71, 80, 90, 101, 113, 127, 144, 162, 182, 203, 226, 255, 255 };
const betas = [52]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16, 17, 17, 18, 18 };
const clips = [3][52]u8{
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 6, 6, 7, 8, 9, 10, 11, 13 },
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 5, 5, 6, 7, 8, 8, 10, 11, 12, 13, 15, 17 },
    .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 6, 6, 7, 8, 9, 10, 11, 13, 14, 16, 18, 20, 23, 25 },
};

pub const Strengths = [4]u8;

const Limits = struct { alpha: u8, beta: u8, index: u8 };

fn limits(qp: u32, offsets: [2]i8) Limits {
    const a: u8 = @intCast(std.math.clamp(@as(i32, @intCast(qp)) + offsets[0], 0, 51));
    const b: u8 = @intCast(std.math.clamp(@as(i32, @intCast(qp)) + offsets[1], 0, 51));
    return .{ .alpha = alphas[a], .beta = betas[b], .index = a };
}

fn V(comptime n: usize) type {
    return @Vector(n, i16);
}

fn s(comptime n: usize, v: i16) V(n) {
    return @splat(v);
}

fn abs(v: anytype) @TypeOf(v) {
    return @intCast(@abs(v));
}

fn clamp(v: anytype, low: @TypeOf(v), high: @TypeOf(v)) @TypeOf(v) {
    return @min(@max(v, low), high);
}

fn caps(comptime n: usize, strengths: Strengths, index: u8) V(n) {
    var out: [n]i16 = undefined;
    for (&out, 0..) |*o, i| {
        const b = strengths[i * 4 / n];
        o.* = if (b == 0 or b > 3) -1 else clips[b - 1][index];
    }
    return out;
}

fn smoothLuma(rows: *[8]V(16), l: Limits, strengths: Strengths) bool {
    const n = 16;
    const p2, const p1, const p0, const q0, const q1, const q2 = rows[1..7].*;
    const beta = s(n, l.beta);
    const near = (abs(p0 - q0) < s(n, l.alpha)) & (abs(p1 - p0) < beta) & (abs(q1 - q0) < beta);
    const ap = abs(p2 - p0) < beta;
    const aq = abs(q2 - q0) < beta;
    if (strengths[0] == 4) {
        if (!@reduce(.Or, near)) return false;
        const p3 = rows[0];
        const q3 = rows[7];
        const flat = abs(p0 - q0) < s(n, (l.alpha >> 2) + 2);
        const two = s(n, 2);
        const four = s(n, 4);
        const sum = p0 + q0;
        const deep_p = near & flat & ap;
        const deep_q = near & flat & aq;
        const weak_p = (p1 + p1 + p0 + q1 + two) >> @splat(2);
        const weak_q = (q1 + q1 + q0 + p1 + two) >> @splat(2);
        rows[3] = @select(i16, near, @select(i16, deep_p, (p2 + p1 + p1 + sum + sum + q1 + four) >> @splat(3), weak_p), p0);
        rows[2] = @select(i16, deep_p, (p2 + p1 + sum + two) >> @splat(2), p1);
        rows[1] = @select(i16, deep_p, (p3 + p3 + p2 + p2 + p2 + p1 + sum + four) >> @splat(3), p2);
        rows[4] = @select(i16, near, @select(i16, deep_q, (q2 + q1 + q1 + sum + sum + p1 + four) >> @splat(3), weak_q), q0);
        rows[5] = @select(i16, deep_q, (q2 + q1 + sum + two) >> @splat(2), q1);
        rows[6] = @select(i16, deep_q, (q3 + q3 + q2 + q2 + q2 + q1 + sum + four) >> @splat(3), q2);
        return true;
    }
    const tc0 = caps(n, strengths, l.index);
    const on = near & (tc0 >= s(n, 0));
    if (!@reduce(.Or, on)) return false;
    const zero = s(n, 0);
    const one = s(n, 1);
    const tc = tc0 + @select(i16, ap, one, zero) + @select(i16, aq, one, zero);
    const delta = clamp((((q0 - p0) << @splat(2)) + (p1 - q1) + s(n, 4)) >> @splat(3), -tc, tc);
    const middle = (p0 + q0 + one) >> @splat(1);
    rows[3] = @select(i16, on, clamp(p0 + delta, zero, s(n, 255)), p0);
    rows[4] = @select(i16, on, clamp(q0 - delta, zero, s(n, 255)), q0);
    rows[2] = @select(i16, on & ap, p1 + clamp((p2 + middle - p1 - p1) >> @splat(1), -tc0, tc0), p1);
    rows[5] = @select(i16, on & aq, q1 + clamp((q2 + middle - q1 - q1) >> @splat(1), -tc0, tc0), q1);
    return true;
}

fn smoothChroma(rows: *[4]V(8), l: Limits, strengths: Strengths) bool {
    const n = 8;
    const p1, const p0, const q0, const q1 = rows.*;
    const beta = s(n, l.beta);
    const near = (abs(p0 - q0) < s(n, l.alpha)) & (abs(p1 - p0) < beta) & (abs(q1 - q0) < beta);
    if (strengths[0] == 4) {
        if (!@reduce(.Or, near)) return false;
        rows[1] = @select(i16, near, (p1 + p1 + p0 + q1 + s(n, 2)) >> @splat(2), p0);
        rows[2] = @select(i16, near, (q1 + q1 + q0 + p1 + s(n, 2)) >> @splat(2), q0);
        return true;
    }
    const tc0 = caps(n, strengths, l.index);
    const on = near & (tc0 >= s(n, 0));
    if (!@reduce(.Or, on)) return false;
    const tc = tc0 + s(n, 1);
    const delta = clamp((((q0 - p0) << @splat(2)) + (p1 - q1) + s(n, 4)) >> @splat(3), -tc, tc);
    rows[1] = @select(i16, on, clamp(p0 + delta, s(n, 0), s(n, 255)), p0);
    rows[2] = @select(i16, on, clamp(q0 - delta, s(n, 0), s(n, 255)), q0);
    return true;
}

fn bytes(comptime n: usize, v: V(n)) [n]u8 {
    return @as(@Vector(n, u8), @intCast(v));
}

fn widen(comptime n: usize, b: [n]u8) V(n) {
    return @as(@Vector(n, u8), b);
}

pub fn luma(at: [*]u8, stride: usize, vertical: bool, strengths: Strengths, qp: u32, offsets: [2]i8) void {
    const l = limits(qp, offsets);
    if (l.alpha == 0 or l.beta == 0) return;
    var rows: [8]V(16) = undefined;
    if (!vertical) {
        const top = at - 4 * stride;
        for (&rows, 0..) |*r, i| r.* = widen(16, top[i * stride ..][0..16].*);
        if (!smoothLuma(&rows, l, strengths)) return;
        for (rows[1..7], 1..) |r, i| top[i * stride ..][0..16].* = bytes(16, r);
        return;
    }
    var m: [8]@Vector(16, u8) = undefined;
    for (&m, 0..) |*r, i| r.* = join(8, (at + i * stride - 4)[0..8].*, (at + (i + 8) * stride - 4)[0..8].*);
    m = turn(m);
    for (&rows, m) |*r, x| r.* = x;
    if (!smoothLuma(&rows, l, strengths)) return;
    for (&m, rows) |*x, r| x.* = @intCast(r);
    m = turn(m);
    for (m, 0..) |r, i| {
        const both: [16]u8 = r;
        (at + i * stride - 4)[0..8].* = both[0..8].*;
        (at + (i + 8) * stride - 4)[0..8].* = both[8..16].*;
    }
}

fn join(comptime n: usize, a: @Vector(n, u8), b: @Vector(n, u8)) @Vector(2 * n, u8) {
    const mask = comptime blk: {
        var out: [2 * n]i32 = undefined;
        for (0..n) |i| {
            out[i] = @intCast(i);
            out[n + i] = ~@as(i32, @intCast(i));
        }
        break :blk out;
    };
    return @shuffle(u8, a, b, mask);
}

fn turn(m: [8]@Vector(16, u8)) [8]@Vector(16, u8) {
    const masks = comptime blk: {
        var out: [2][16]i32 = undefined;
        for (0..2) |high| for (0..2) |half| for (0..4) |i| {
            const from: i32 = @intCast(half * 8 + high * 4 + i);
            out[high][half * 8 + 2 * i] = from;
            out[high][half * 8 + 2 * i + 1] = ~from;
        };
        break :blk out;
    };
    var out = m;
    inline for (0..3) |_| {
        var next: [8]@Vector(16, u8) = undefined;
        inline for (0..4) |i| {
            next[2 * i] = @shuffle(u8, out[i], out[i + 4], masks[0]);
            next[2 * i + 1] = @shuffle(u8, out[i], out[i + 4], masks[1]);
        }
        out = next;
    }
    return out;
}

pub fn chroma(at: [*]u8, stride: usize, vertical: bool, strengths: Strengths, qp: u32, offsets: [2]i8) void {
    const l = limits(qp, offsets);
    if (l.alpha == 0 or l.beta == 0) return;
    var rows: [4]V(8) = undefined;
    if (!vertical) {
        const top = at - 2 * stride;
        for (&rows, 0..) |*r, i| r.* = widen(8, top[i * stride ..][0..8].*);
        if (!smoothChroma(&rows, l, strengths)) return;
        for (rows[1..3], 1..) |r, i| top[i * stride ..][0..8].* = bytes(8, r);
        return;
    }
    var columns: [4][8]i16 = undefined;
    for (0..8) |y| for (&columns, 0..) |*c, x| {
        c[y] = (at + y * stride + x - 2)[0];
    };
    for (&rows, columns) |*r, c| r.* = c;
    if (!smoothChroma(&rows, l, strengths)) return;
    const p: [8]u8 = bytes(8, rows[1]);
    const q: [8]u8 = bytes(8, rows[2]);
    for (0..8) |y| (at + y * stride - 1)[0..2].* = .{ p[y], q[y] };
}

test "turning twice gives the same" {
    var m: [8]@Vector(16, u8) = undefined;
    for (&m, 0..) |*r, y| r.* = std.simd.iota(u8, 16) + @as(@Vector(16, u8), @splat(@intCast(y * 16)));
    const t = turn(m);
    try std.testing.expectEqual(16 * 3 + 2, t[2][3]);
    try std.testing.expectEqual(16 * 3 + 10, t[2][11]);
    try std.testing.expectEqualDeep(m, turn(t));
}
