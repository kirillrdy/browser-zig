//! Cuts the segments of a path at the borders of a rectangle.
//!
//! A port of `SkEdgeClipper.cpp` and `SkLineClipper.cpp`. Curves that cross the
//! rectangle come out in more parts than others, which slightly changes how they
//! are approximated later. Chromium draws pages in tiles, so this is visible.
//!
//! Copyright (c) 2009 The Android Open Source Project, used under Skia's
//! BSD-style license, https://skia.org/license.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Path = @import("Path.zig");
const Point = Path.Point;
const Bounds = @import("Rasterizer.zig").Bounds;

const EdgeClipper = @This();

arena: Allocator,
low: Point,
high: Point,
/// Whether edges beyond the right border can be left out.
can_cull: bool,
out: std.ArrayList(Path.Segment) = .empty,

pub fn init(arena: Allocator, bounds: Bounds, can_cull: bool) EdgeClipper {
    return .{
        .arena = arena,
        .low = .{ @floatFromInt(bounds.left), @floatFromInt(bounds.top) },
        .high = .{ @floatFromInt(bounds.right), @floatFromInt(bounds.bottom) },
        .can_cull = can_cull,
    };
}

pub fn add(c: *EdgeClipper, segment: Path.Segment) Allocator.Error!void {
    switch (segment) {
        .line => |p| try c.line(p),
        .quad => |p| if (c.touches(&p)) {
            var by_y: [5]Point = undefined;
            for (0..chopQuad(p, 1, &by_y)) |i| {
                var by_x: [5]Point = undefined;
                for (0..chopQuad(by_y[i * 2 ..][0..3].*, 0, &by_x)) |j| try c.monotone(3, by_x[j * 2 ..][0..3].*);
            }
        },
        .cubic => |p| if (c.touches(&p)) {
            var by_y: [10]Point = undefined;
            for (0..chopCubic(p, 1, &by_y)) |i| {
                var by_x: [10]Point = undefined;
                for (0..chopCubic(by_y[i * 3 ..][0..4].*, 0, &by_x)) |j| try c.monotone(4, by_x[j * 3 ..][0..4].*);
            }
        },
    }
}

fn touches(c: *const EdgeClipper, points: []const Point) bool {
    var top = points[0][1];
    var bottom = top;
    for (points[1..]) |p| {
        top = @min(top, p[1]);
        bottom = @max(bottom, p[1]);
    }
    return top < c.high[1] and bottom > c.low[1];
}

fn line(c: *EdgeClipper, source: [2]Point) Allocator.Error!void {
    const upper: usize = if (source[0][1] < source[1][1]) 0 else 1;
    const lower = 1 - upper;
    if (source[lower][1] <= c.low[1] or source[upper][1] >= c.high[1]) return;
    var p = source;
    if (source[upper][1] < c.low[1]) p[upper] = .{ crossing(source, 1, c.low[1]), c.low[1] };
    if (p[lower][1] > c.high[1]) p[lower] = .{ crossing(source, 1, c.high[1]), c.high[1] };

    const left: usize = if (source[0][0] < source[1][0]) 0 else 1;
    const right = 1 - left;
    if (p[right][0] <= c.low[0]) return c.vertical(c.low[0], p[0][1], p[1][1]);
    if (p[left][0] >= c.high[0]) return if (!c.can_cull) c.vertical(c.high[0], p[0][1], p[1][1]);

    var points: [4]Point = undefined;
    var n: usize = 0;
    if (p[left][0] < c.low[0]) {
        points[0] = .{ c.low[0], p[left][1] };
        points[1] = .{ c.low[0], crossing(p, 0, c.low[0]) };
        n = 2;
    } else {
        points[0] = p[left];
        n = 1;
    }
    if (p[right][0] > c.high[0]) {
        points[n] = .{ c.high[0], crossing(p, 0, c.high[0]) };
        points[n + 1] = .{ c.high[0], p[right][1] };
        n += 2;
    } else {
        points[n] = p[right];
        n += 1;
    }
    if (left == 1) std.mem.reverse(Point, points[0..n]);
    for (points[0 .. n - 1], points[1..n]) |a, b| try c.out.append(c.arena, .{ .line = .{ a, b } });
}

/// Where a line reaches a value on one axis, as a position on the other.
fn crossing(p: [2]Point, axis: usize, value: f32) f32 {
    const from: f64 = p[0][axis];
    const to: f64 = p[1][axis];
    const a: f64 = p[0][1 - axis];
    const b: f64 = p[1][1 - axis];
    if (@abs(to - from) <= 1.0 / 4096.0) return @floatCast((a + b) / 2);
    const v = a + (value - from) * (b - a) / (to - from);
    return @floatCast(std.math.clamp(v, @min(a, b), @max(a, b)));
}

fn vertical(c: *EdgeClipper, x: f32, from: f32, to: f32) Allocator.Error!void {
    try c.out.append(c.arena, .{ .line = .{ .{ x, from }, .{ x, to } } });
}

/// Clips a curve that is monotone in both directions.
fn monotone(c: *EdgeClipper, comptime n: usize, source: [n]Point) Allocator.Error!void {
    const last = n - 1;
    var p = source;
    var reversed = false;
    if (p[0][1] > p[last][1]) {
        std.mem.reverse(Point, &p);
        reversed = true;
    }
    if (p[last][1] <= c.low[1] or p[0][1] >= c.high[1]) return;
    if (p[0][1] < c.low[1]) p = cut(n, p, 1, c.low[1])[1];
    if (p[last][1] > c.high[1]) p = cut(n, p, 1, c.high[1])[0];

    if (p[0][0] > p[last][0]) {
        std.mem.reverse(Point, &p);
        reversed = !reversed;
    }
    if (p[last][0] <= c.low[0]) return c.directed(c.low[0], p[0][1], p[last][1], reversed);
    if (p[0][0] >= c.high[0]) return if (!c.can_cull) c.directed(c.high[0], p[0][1], p[last][1], reversed);
    if (p[0][0] < c.low[0]) {
        const parts = cut(n, p, 0, c.low[0]);
        try c.directed(c.low[0], parts[0][0][1], parts[0][last][1], reversed);
        p = parts[1];
    }
    if (p[last][0] > c.high[0]) {
        const parts = cut(n, p, 0, c.high[0]);
        try c.curve(n, parts[0], reversed);
        try c.directed(c.high[0], parts[1][0][1], parts[1][last][1], reversed);
    } else {
        try c.curve(n, p, reversed);
    }
}

fn directed(c: *EdgeClipper, x: f32, from: f32, to: f32, reversed: bool) Allocator.Error!void {
    if (reversed) try c.vertical(x, to, from) else try c.vertical(x, from, to);
}

fn curve(c: *EdgeClipper, comptime n: usize, source: [n]Point, reversed: bool) Allocator.Error!void {
    var p = source;
    if (reversed) std.mem.reverse(Point, &p);
    try c.out.append(c.arena, if (n == 3) .{ .quad = p } else .{ .cubic = p });
}

/// Splits a curve that increases along `axis` where it reaches `value`.
fn cut(comptime n: usize, p: [n]Point, axis: usize, value: f32) [2][n]Point {
    var low: f64 = 0;
    var high: f64 = 1;
    for (0..60) |_| {
        const t = (low + high) / 2;
        var v: [n]f64 = undefined;
        for (&v, p) |*out, q| out.* = q[axis];
        for (1..n) |level| for (0..n - level) |i| {
            v[i] += (v[i + 1] - v[i]) * t;
        };
        if (v[0] < value) low = t else high = t;
    }
    const t = (low + high) / 2;
    var first: [n]Point = undefined;
    var second: [n]Point = undefined;
    for (0..2) |k| {
        var v: [n]f64 = undefined;
        for (&v, p) |*out, q| out.* = q[k];
        first[0][k] = @floatCast(v[0]);
        second[n - 1][k] = @floatCast(v[n - 1]);
        for (1..n) |level| {
            for (0..n - level) |i| v[i] += (v[i + 1] - v[i]) * t;
            first[level][k] = @floatCast(v[0]);
            second[n - 1 - level][k] = @floatCast(v[n - 1 - level]);
        }
    }
    // Clean up what rounding left on the wrong side.
    first[n - 1][axis] = value;
    first[n - 2][axis] = @min(first[n - 2][axis], value);
    second[0][axis] = value;
    second[1][axis] = @max(second[1][axis], value);
    return .{ first, second };
}

fn mix(a: Point, b: Point, t: f32) Point {
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
}

/// n / d if that lies strictly between 0 and 1.
fn unitDivide(n: f64, d: f64) ?f32 {
    const num, const den = if (n < 0) .{ -n, -d } else .{ n, d };
    if (den == 0 or num == 0 or num >= den) return null;
    const v: f32 = @floatCast(num / den);
    return if (v > 0 and v < 1) v else null;
}

/// Solves a t² + b t + c = 0 for t strictly between 0 and 1. Returns the number of
/// solutions, which are in order.
pub fn unitRoots(a: f32, b: f32, c: f32, roots: *[2]f32) usize {
    if (a == 0) {
        roots[0] = unitDivide(-c, b) orelse return 0;
        return 1;
    }
    const discriminant = @as(f64, b) * b - 4 * @as(f64, a) * c;
    if (!(discriminant >= 0)) return 0;
    const root = @sqrt(discriminant);
    const q = if (b < 0) -(b - root) / 2 else -(b + root) / 2;
    var count: usize = 0;
    for ([_]?f32{ unitDivide(q, a), unitDivide(c, q) }) |maybe| if (maybe) |t| {
        roots[count] = t;
        count += 1;
    };
    if (count == 2) {
        if (roots[0] > roots[1]) std.mem.swap(f32, &roots[0], &roots[1]);
        if (roots[0] == roots[1]) count = 1;
    }
    return count;
}

/// Splits a curve where it turns around along an axis. Returns the number of
/// parts.
pub fn chopQuad(p: [3]Point, axis: usize, out: *[5]Point) usize {
    const a = p[0][axis];
    var b = p[1][axis];
    const c = p[2][axis];
    const ab = a - b;
    const bc = if (ab < 0) c - b else b - c;
    if (ab == 0 or bc < 0) {
        if (unitDivide(a - b, a - b - b + c)) |t| {
            const p01 = mix(p[0], p[1], t);
            const p12 = mix(p[1], p[2], t);
            out.* = .{ p[0], p01, mix(p01, p12, t), p12, p[2] };
            out[1][axis] = out[2][axis];
            out[3][axis] = out[2][axis];
            return 2;
        }
        b = if (@abs(a - b) < @abs(b - c)) a else c;
    }
    out[0..3].* = p;
    out[1][axis] = b;
    return 1;
}

pub fn chopCubic(p: [4]Point, axis: usize, out: *[10]Point) usize {
    // Roots of the derivative.
    const a = p[3][axis] - p[0][axis] + 3 * (p[1][axis] - p[2][axis]);
    const b = 2 * (p[0][axis] - p[1][axis] - p[1][axis] + p[2][axis]);
    const c = p[1][axis] - p[0][axis];
    var roots: [2]f32 = undefined;
    const count = unitRoots(a, b, c, &roots);
    out[0..4].* = p;
    var done: f32 = 0;
    for (roots[0..count], 0..) |t, i| {
        const rest = out[i * 3 ..][0..4].*;
        const s = std.math.clamp((t - done) / (1 - done), 0, 1);
        done = t;
        const ab = mix(rest[0], rest[1], s);
        const bc = mix(rest[1], rest[2], s);
        const cd = mix(rest[2], rest[3], s);
        const abc = mix(ab, bc, s);
        const bcd = mix(bc, cd, s);
        out[i * 3 ..][0..7].* = .{ rest[0], ab, abc, mix(abc, bcd, s), bcd, cd, rest[3] };
    }
    for (0..count) |i| {
        out[i * 3 + 2][axis] = out[i * 3 + 3][axis];
        out[i * 3 + 4][axis] = out[i * 3 + 3][axis];
    }
    return count + 1;
}

test "clipped curves stay inside and keep their direction" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(9);
    const r = prng.random();
    for (0..2000) |_| {
        var clipper: EdgeClipper = .init(arena_state.allocator(), .{ .left = 10, .top = 10, .right = 40, .bottom = 30 }, false);
        var p: [4]Point = undefined;
        for (&p) |*q| q.* = .{ r.float(f32) * 50, r.float(f32) * 40 };
        try clipper.add(switch (r.uintLessThan(u8, 3)) {
            0 => .{ .line = p[0..2].* },
            1 => .{ .quad = p[0..3].* },
            else => .{ .cubic = p },
        });
        var height: f32 = 0;
        for (clipper.out.items) |segment| switch (segment) {
            inline else => |points| {
                // Control points may lie outside, but not the curve.
                for (0..9) |step| {
                    const t = @as(f32, @floatFromInt(step)) / 8;
                    var v = points;
                    for (1..v.len) |level| for (0..v.len - level) |i| {
                        v[i] = mix(v[i], v[i + 1], t);
                    };
                    const q = v[0];
                    try std.testing.expect(q[0] >= 9.99 and q[0] <= 40.01 and q[1] >= 9.99 and q[1] <= 30.01);
                }
                height += points[points.len - 1][1] - points[0][1];
            },
        };
        try std.testing.expect(@abs(height) <= 20.1);
    }
}
