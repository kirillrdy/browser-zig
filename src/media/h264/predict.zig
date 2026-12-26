const std = @import("std");

pub const Edges = struct {
    left: bool,
    above: bool,
    corner: bool,
    right: bool = false,
};

fn fill(dst: [*]u8, stride: usize, comptime n: usize, v: u8) void {
    for (0..n) |y| dst[y * stride ..][0..n].* = @splat(v);
}

fn sum(list: anytype) u32 {
    var s: u32 = 0;
    for (list) |v| s += v;
    return s;
}

fn column(dst: [*]const u8, stride: usize, comptime n: usize) [n]u8 {
    var out: [n]u8 = undefined;
    for (&out, 0..) |*o, y| o.* = (dst + y * stride - 1)[0];
    return out;
}

pub fn directional(comptime n: usize, dst: [*]u8, stride: usize, mode: u8, edges: Edges) bool {
    var line: [n * 3 + 1]u8 = @splat(128);
    const origin = n;
    if (edges.left) for (0..n) |y| {
        line[origin - 1 - y] = (dst + y * stride - 1)[0];
    };
    if (edges.corner) line[origin] = (dst - stride - 1)[0];
    if (edges.above) {
        const above = dst - stride;
        @memcpy(line[origin + 1 ..][0..n], above[0..n]);
        if (edges.right) @memcpy(line[origin + 1 + n ..][0..n], above[n..][0..n]) else @memset(line[origin + 1 + n ..][0..n], above[n - 1]);
    }
    if (n == 8) line = smooth(line, edges);
    const left = edges.left;
    const above = edges.above;
    const p: *const [n * 3 + 1]u8 = &line;
    switch (mode) {
        0 => {
            if (!above) return false;
            for (0..n) |y| dst[y * stride ..][0..n].* = p[origin + 1 ..][0..n].*;
        },
        1 => {
            if (!left) return false;
            for (0..n) |y| dst[y * stride ..][0..n].* = @splat(p[origin - 1 - y]);
        },
        2 => {
            const l = sum(p[0..n]);
            const a = sum(p[origin + 1 ..][0..n]);
            const v = if (left and above) (l + a + n) / (2 * n) else if (left) (l + n / 2) / n else if (above) (a + n / 2) / n else 128;
            fill(dst, stride, n, @intCast(v));
        },
        3 => {
            if (!above) return false;
            const t = p[origin + 1 ..];
            for (0..n) |y| for (0..n) |x| {
                const i = x + y;
                (dst + y * stride + x)[0] = if (i == 2 * n - 2) three(t[i], t[i + 1], t[i + 1]) else three(t[i], t[i + 1], t[i + 2]);
            };
        },
        4 => {
            if (!left or !above or !edges.corner) return false;
            for (0..n) |y| for (0..n) |x| {
                const i = origin + x - y;
                (dst + y * stride + x)[0] = three(p[i - 1], p[i], p[i + 1]);
            };
        },
        5, 6 => {
            if (!left or !above or !edges.corner) return false;
            for (0..n) |y| for (0..n) |x| {
                const main: i32 = @intCast(if (mode == 5) x else y);
                const cross: i32 = @intCast(if (mode == 5) y else x);
                const z = 2 * main - cross;
                const sign: i32 = if (mode == 5) 1 else -1;
                const at = struct {
                    fn at(list: *const [n * 3 + 1]u8, s: i32, i: i32) u8 {
                        return list[@intCast(@as(i32, origin) + s * i)];
                    }
                }.at;
                const i = main - (cross >> 1);
                (dst + y * stride + x)[0] = if (z >= 0 and z & 1 == 0)
                    two(at(p, sign, i), at(p, sign, i + 1))
                else if (z >= 0)
                    three(at(p, sign, i - 1), at(p, sign, i), at(p, sign, i + 1))
                else if (z == -1)
                    three(at(p, sign, -1), at(p, sign, 0), at(p, sign, 1))
                else
                    three(at(p, sign, z), at(p, sign, z + 1), at(p, sign, z + 2));
            };
        },
        7 => {
            if (!above) return false;
            const t = p[origin + 1 ..];
            for (0..n) |y| for (0..n) |x| {
                const i = x + (y >> 1);
                (dst + y * stride + x)[0] = if (y & 1 == 0) two(t[i], t[i + 1]) else three(t[i], t[i + 1], t[i + 2]);
            };
        },
        8 => {
            if (!left) return false;
            var l: [2 * n]u8 = undefined;
            for (&l, 0..) |*o, i| o.* = p[origin - 1 - @min(i, n - 1)];
            for (0..n) |y| for (0..n) |x| {
                const i = y + (x >> 1);
                (dst + y * stride + x)[0] = if (i >= n) l[n - 1] else if (x & 1 == 0) two(l[i], l[i + 1]) else three(l[i], l[i + 1], l[@min(i + 2, n - 1)]);
            };
        },
        else => return false,
    }
    return true;
}

fn two(a: u32, b: u32) u8 {
    return @intCast((a + b + 1) >> 1);
}

fn three(a: u32, b: u32, c: u32) u8 {
    return @intCast((a + 2 * b + c + 2) >> 2);
}

fn smooth(line: anytype, edges: Edges) @TypeOf(line) {
    const n = 8;
    var out = line;
    if (edges.above) {
        for (n + 2..3 * n) |i| out[i] = three(line[i - 1], line[i], line[i + 1]);
        out[n + 1] = three(if (edges.corner) line[n] else line[n + 1], line[n + 1], line[n + 2]);
        out[3 * n] = three(line[3 * n - 1], line[3 * n], line[3 * n]);
    }
    if (edges.left) {
        for (1..n - 1) |i| out[i] = three(line[i - 1], line[i], line[i + 1]);
        out[n - 1] = three(if (edges.corner) line[n] else line[n - 1], line[n - 1], line[n - 2]);
        out[0] = three(line[0], line[0], line[1]);
    }
    if (edges.corner) out[n] = if (edges.left and edges.above) three(line[n - 1], line[n], line[n + 1]) else if (edges.above) three(line[n], line[n], line[n + 1]) else if (edges.left) three(line[n - 1], line[n], line[n]) else line[n];
    return out;
}

pub fn wide(comptime n: usize, dst: [*]u8, stride: usize, mode: enum { vertical, horizontal, dc, plane }, edges: Edges) bool {
    switch (mode) {
        .vertical => {
            if (!edges.above) return false;
            const above = (dst - stride)[0..n].*;
            for (0..n) |y| dst[y * stride ..][0..n].* = above;
        },
        .horizontal => {
            if (!edges.left) return false;
            for (0..n) |y| dst[y * stride ..][0..n].* = @splat((dst + y * stride - 1)[0]);
        },
        .dc => if (n == 16) {
            const l: u32 = if (edges.left) sum(column(dst, stride, n)) else 0;
            const a: u32 = if (edges.above) sum((dst - stride)[0..n]) else 0;
            const v = if (edges.left and edges.above) (l + a + n) / (2 * n) else if (edges.left or edges.above) (l + a + n / 2) / n else 128;
            fill(dst, stride, n, @intCast(v));
        } else for (0..2) |by| for (0..2) |bx| {
            const at = dst + by * 4 * stride + bx * 4;
            const l: ?u32 = if (edges.left) sum(column(dst + by * 4 * stride, stride, 4)) else null;
            const a: ?u32 = if (edges.above) sum((dst - stride + bx * 4)[0..4]) else null;
            const both = bx == by;
            const v = if (both and l != null and a != null) (l.? + a.? + 4) / 8 else if (bx == 1 and by == 0) ((a orelse l orelse 512) + 2) / 4 else ((l orelse a orelse 512) + 2) / 4;
            fill(at, stride, 4, @intCast(v));
        },
        .plane => {
            if (!edges.left or !edges.above or !edges.corner) return false;
            const half = n / 2;
            const above = dst - stride;
            var h: i32 = 0;
            var v: i32 = 0;
            for (1..half + 1) |i| {
                const k: i32 = @intCast(i);
                h += k * (@as(i32, above[half - 1 + i]) - (above + half - 1 - i)[0]);
                v += k * (@as(i32, (dst + (half - 1 + i) * stride - 1)[0]) - (dst + half * stride - (i + 1) * stride - 1)[0]);
            }
            const b = if (n == 16) (5 * h + 32) >> 6 else (34 * h + 32) >> 6;
            const c = if (n == 16) (5 * v + 32) >> 6 else (34 * v + 32) >> 6;
            const a = 16 * (@as(i32, (dst + (n - 1) * stride - 1)[0]) + above[n - 1]);
            for (0..n) |y| for (0..n) |x| {
                const value = (a + b * (@as(i32, @intCast(x + 1)) - @as(i32, half)) + c * (@as(i32, @intCast(y + 1)) - @as(i32, half)) + 16) >> 5;
                (dst + y * stride + x)[0] = @intCast(std.math.clamp(value, 0, 255));
            };
        },
    }
    return true;
}

fn Shorts(comptime w: usize) type {
    return @Vector(w, i16);
}

inline fn load(comptime w: usize, src: [*]const u8) Shorts(w) {
    return @as(@Vector(w, u8), src[0..w].*);
}

inline fn six(a: anytype, b: @TypeOf(a), c: @TypeOf(a), d: @TypeOf(a), e: @TypeOf(a), f: @TypeOf(a)) @TypeOf(a) {
    const T = @TypeOf(a);
    return a + f - (b + e) * @as(T, @splat(5)) + (c + d) * @as(T, @splat(20));
}

inline fn narrow(comptime w: usize, v: anytype) [w]u8 {
    const T = @TypeOf(v);
    return @as(@Vector(w, u8), @intCast(@min(@max(v, @as(T, @splat(0))), @as(T, @splat(255)))));
}

const Buffer = [16 * 16]u8;

fn across(comptime w: usize, h: usize, out: *Buffer, src: [*]const u8, stride: usize) void {
    for (0..h) |y| {
        const s = src + y * stride - 2;
        const v = six(load(w, s), load(w, s + 1), load(w, s + 2), load(w, s + 3), load(w, s + 4), load(w, s + 5));
        out[y * 16 ..][0..w].* = narrow(w, (v + @as(Shorts(w), @splat(16))) >> @splat(5));
    }
}

fn down(comptime w: usize, h: usize, out: *Buffer, src: [*]const u8, stride: usize) void {
    var r: [6]Shorts(w) = undefined;
    for (r[0..5], 0..) |*row, i| row.* = load(w, src + i * stride - 2 * stride);
    for (0..h) |y| {
        r[5] = load(w, src + (y + 3) * stride);
        out[y * 16 ..][0..w].* = narrow(w, (six(r[0], r[1], r[2], r[3], r[4], r[5]) + @as(Shorts(w), @splat(16))) >> @splat(5));
        for (0..5) |i| r[i] = r[i + 1];
    }
}

fn middle(comptime w: usize, h: usize, out: *Buffer, src: [*]const u8, stride: usize) void {
    const Ints = @Vector(w, i32);
    var r: [6]Ints = undefined;
    for (0..h + 5) |i| {
        const s = src + i * stride - 2 * stride - 2;
        r[5] = @as(Ints, six(load(w, s), load(w, s + 1), load(w, s + 2), load(w, s + 3), load(w, s + 4), load(w, s + 5)));
        if (i >= 5) out[(i - 5) * 16 ..][0..w].* = narrow(w, (six(r[0], r[1], r[2], r[3], r[4], r[5]) + @as(Ints, @splat(512))) >> @splat(10));
        for (0..5) |k| r[k] = r[k + 1];
    }
}

fn mix(comptime w: usize, h: usize, dst: [*]u8, dst_stride: usize, a: [*]const u8, a_stride: usize, b: [*]const u8, b_stride: usize) void {
    for (0..h) |y| dst[y * dst_stride ..][0..w].* = @as([w]u8, @as(@Vector(w, u8), @intCast((load(w, a + y * a_stride) + load(w, b + y * b_stride) + @as(Shorts(w), @splat(1))) >> @splat(1))));
}

pub fn average(w: usize, h: usize, dst: [*]u8, stride: usize, a: *const Buffer, b: *const Buffer) void {
    switch (w) {
        inline 2, 4, 8, 16 => |n| mix(n, h, dst, stride, a, 16, b, 16),
        else => unreachable,
    }
}

pub fn luma(w: usize, h: usize, dst: [*]u8, dst_stride: usize, src: [*]const u8, stride: usize, fx: u2, fy: u2) void {
    switch (w) {
        inline 4, 8, 16 => |n| lumaOf(n, h, dst, dst_stride, src, stride, fx, fy),
        else => unreachable,
    }
}

fn lumaOf(comptime w: usize, h: usize, dst: [*]u8, dst_stride: usize, src: [*]const u8, stride: usize, fx: u2, fy: u2) void {
    var a: Buffer = undefined;
    var b: Buffer = undefined;
    const right = src + @as(usize, fx >> 1);
    const below = src + @as(usize, fy >> 1) * stride;
    if (fx == 0 and fy == 0) {
        for (0..h) |y| dst[y * dst_stride ..][0..w].* = src[y * stride ..][0..w].*;
        return;
    }
    if (fy == 0) {
        across(w, h, &a, src, stride);
        if (fx != 2) return mix(w, h, dst, dst_stride, &a, 16, right, stride);
    } else if (fx == 0) {
        down(w, h, &a, src, stride);
        if (fy != 2) return mix(w, h, dst, dst_stride, &a, 16, below, stride);
    } else if (fx == 2 or fy == 2) {
        middle(w, h, &a, src, stride);
        if (fx != 2) {
            down(w, h, &b, right, stride);
            return mix(w, h, dst, dst_stride, &a, 16, &b, 16);
        }
        if (fy != 2) {
            across(w, h, &b, below, stride);
            return mix(w, h, dst, dst_stride, &a, 16, &b, 16);
        }
    } else {
        across(w, h, &a, below, stride);
        down(w, h, &b, right, stride);
        return mix(w, h, dst, dst_stride, &a, 16, &b, 16);
    }
    for (0..h) |y| dst[y * dst_stride ..][0..w].* = a[y * 16 ..][0..w].*;
}

pub fn chroma(w: usize, h: usize, dst: [*]u8, dst_stride: usize, src: [*]const u8, stride: usize, fx: u3, fy: u3) void {
    switch (w) {
        inline 2, 4, 8 => |n| {
            const x: i16 = fx;
            const y: i16 = fy;
            const T = Shorts(n);
            const weights = [4]T{ @splat((8 - x) * (8 - y)), @splat(x * (8 - y)), @splat((8 - x) * y), @splat(x * y) };
            for (0..h) |row| {
                const s = src + row * stride;
                const v = load(n, s) * weights[0] + load(n, s + 1) * weights[1] + load(n, s + stride) * weights[2] + load(n, s + stride + 1) * weights[3];
                dst[row * dst_stride ..][0..n].* = narrow(n, (v + @as(T, @splat(32))) >> @splat(6));
            }
        },
        else => unreachable,
    }
}

pub const Weight = struct { scale: i32 = 1, offset: i32 = 0 };

pub fn weigh(w: usize, h: usize, dst: [*]u8, stride: usize, shift: u5, weight: Weight) void {
    const round: i32 = if (shift > 0) @as(i32, 1) << (shift - 1) else 0;
    switch (w) {
        inline 2, 4, 8, 16 => |n| for (0..h) |y| {
            const T = @Vector(n, i32);
            const at = dst + y * stride;
            const v = ((@as(T, load(n, at)) * @as(T, @splat(weight.scale)) + @as(T, @splat(round))) >> @splat(shift)) + @as(T, @splat(weight.offset));
            at[0..n].* = narrow(n, v);
        },
        else => unreachable,
    }
}

pub fn weighBoth(w: usize, h: usize, dst: [*]u8, stride: usize, a: *const Buffer, b: *const Buffer, shift: u5, weights: [2]Weight) void {
    const offset = (weights[0].offset + weights[1].offset + 1) >> 1;
    switch (w) {
        inline 2, 4, 8, 16 => |n| for (0..h) |y| {
            const T = @Vector(n, i32);
            const v = @as(T, load(n, a[y * 16 ..].ptr)) * @as(T, @splat(weights[0].scale)) + @as(T, load(n, b[y * 16 ..].ptr)) * @as(T, @splat(weights[1].scale));
            dst[y * stride ..][0..n].* = narrow(n, ((v + @as(T, @splat(@as(i32, 1) << shift))) >> @splat(shift + 1)) + @as(T, @splat(offset)));
        },
        else => unreachable,
    }
}
