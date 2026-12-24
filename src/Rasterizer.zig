//! Converts paths to antialiased coverage masks.
//!
//! A port of the analytic rasterizer of Skia, the graphics library of Chromium
//! (`SkScan_AAAPath.cpp`, `SkAnalyticEdge.cpp`, `SkEdgeBuilder.cpp`). Between
//! two scan lines a shape consists of trapezoids, whose exact area in each pixel
//! is its coverage. Scan lines lie at most a quarter pixel apart, and edges snap
//! to those quarters. Rounding is kept identical to produce identical pixels.
//!
//! Copyright (c) 2011 Google Inc. All rights reserved. Used under Skia's
//! BSD-style license, https://skia.org/license.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Path = @import("Path.zig");
const EdgeClipper = @import("EdgeClipper.zig");

const Rasterizer = @This();

/// 16.16 fixed point.
const Fixed = i64;
const one: Fixed = 1 << 16;
const max_fixed: Fixed = std.math.maxInt(i32);

/// Coverage of a rectangle of pixels.
pub const Mask = struct {
    /// Offset of the top-left pixel from the origin.
    left: i32 = 0,
    top: i32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    coverage: []const u8 = "",
    /// Marks pixels that Skia blends with a differently rounded formula. Empty
    /// if there are none.
    paired: []const bool = &.{},

    pub fn deinit(m: Mask, gpa: Allocator) void {
        gpa.free(m.coverage);
        gpa.free(m.paired);
    }
};

pub const Bounds = @import("Canvas.zig").Rect;

/// Fixed-point coordinates overflow beyond this.
const limit = 16000;

/// The caller owns the result. Pixels outside of `clip` are left out. Shapes with
/// coordinates beyond `limit` are not drawn at all. Edges are cut at the borders
/// of `tile` first, if given, and it must contain `clip`.
pub fn render(gpa: Allocator, path: *const Path, rule: Path.FillRule, clip: Bounds, tile: ?Bounds) Allocator.Error!Mask {
    if (path.points.items.len < 2) return .{};
    var min: Path.Point = @splat(std.math.inf(f32));
    var max: Path.Point = @splat(-std.math.inf(f32));
    for (path.points.items) |p| for (0..2) |i| {
        if (!(@abs(p[i]) < limit)) return .{};
        min[i] = @min(min[i], p[i]);
        max[i] = @max(max[i], p[i]);
    };
    const left: i32 = @floor(min[0]);
    const top: i32 = @floor(min[1]);
    const right: i32 = @ceil(max[0]);
    const bottom: i32 = @ceil(max[1]);
    const out: Bounds = .{
        .left = @max(left, clip.left),
        .top = @max(top, clip.top),
        .right = @min(right, clip.right),
        .bottom = @min(bottom, clip.bottom),
    };
    if (out.left >= out.right or out.top >= out.bottom) return .{};
    const width: usize = @intCast(out.right - out.left);
    const height: usize = @intCast(out.bottom - out.top);
    const coverage = try gpa.alloc(u8, width * height);
    errdefer gpa.free(coverage);
    @memset(coverage, 0);
    var mask: Mask = .{ .left = out.left, .top = out.top, .width = @intCast(width), .height = @intCast(height), .coverage = coverage };

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full_width: usize = @intCast(right - left);
    const full_height: usize = @intCast(bottom - top);
    // Small shapes take a different route, with slightly different rounding.
    const small = full_width <= 32 and std.mem.alignForward(usize, full_width, 4) * full_height <= 1024;
    var r: Rasterizer = .{
        .out = coverage,
        .bounds = out,
        .row = if (small) &.{} else try arena.alloc(u8, width),
        .row_y = null,
        .small = small,
    };
    @memset(r.row, 0);

    if (small and full_width >= 3) if (path.asRect()) |rect| {
        r.fillRect(rect);
        return mask;
    };
    const convex = path.isConvex();
    var builder: Builder = .{ .arena = arena, .can_cull = !convex };
    const cut: ?Bounds = if (tile) |t| if (left < t.left or top < t.top or right > t.right or bottom > t.bottom) t else null else null;
    if (cut) |t| {
        var clipper: EdgeClipper = .init(arena, t, !convex);
        var it = path.iterator();
        while (it.next()) |segment| try clipper.add(segment);
        for (clipper.out.items) |segment| try builder.add(segment, true);
    } else {
        var it = path.iterator();
        while (it.next()) |segment| try builder.add(segment, false);
    }
    const edges = builder.edges.items;
    if (edges.len == 0) return mask;
    std.sort.pdq(*Edge, edges, {}, Edge.lessThan);
    var head: Edge = .{ .upper_y = -max_fixed, .lower_y = -max_fixed, .x = -max_fixed };
    var tail: Edge = .{ .upper_y = max_fixed, .lower_y = max_fixed, .x = max_fixed, .upper_x = max_fixed };
    var previous = &head;
    for (edges) |e| {
        previous.next = e;
        e.prev = previous;
        previous = e;
    }
    previous.next = &tail;
    tail.prev = previous;

    const start_y = if (cut) |t| @max(top, t.top) else top;
    const stop_y = if (cut) |t| @min(bottom, t.bottom) else bottom;
    const left_bound = @as(Fixed, if (cut) |t| @max(left, t.left) else left) * one;
    const right_bound = @as(Fixed, if (cut) |t| @min(right, t.right) else right) * one;
    if (convex and edges.len >= 2) {
        if (!small) {
            r.paired = try gpa.alloc(bool, coverage.len);
            @memset(r.paired, false);
            mask.paired = r.paired;
        }
        r.walkConvex(&head, stop_y, left_bound, right_bound);
    } else {
        const skip_intersect = path.points.items.len > @as(usize, @intCast(stop_y - start_y)) * 2;
        r.walk(&head, &tail, rule, start_y, stop_y, left_bound, right_bound, skip_intersect);
    }
    r.flush();
    return mask;
}

// --- Output ---

out: []u8,
paired: []bool = &.{},
bounds: Bounds,
/// Large shapes add up partial rows here before writing them out.
row: []u8,
row_y: ?i32,
small: bool,

fn index(r: *Rasterizer, x: i64, y: i64) ?usize {
    const b = r.bounds;
    if (x < b.left or x >= b.right or y < b.top or y >= b.bottom) return null;
    return @intCast((y - b.top) * (b.right - b.left) + (x - b.left));
}

/// Adds coverage to a pixel whose row is not finished.
fn add(r: *Rasterizer, x: i64, y: i64, alpha: u8) void {
    const at = r.index(x, y) orelse return;
    if (r.small) {
        r.out[at] +|= alpha;
        return;
    }
    if (r.row_y != @as(i32, @intCast(y))) {
        r.flush();
        r.row_y = @intCast(y);
    }
    r.row[@intCast(x - r.bounds.left)] +|= alpha;
}

/// Draws a pixel whose coverage is final.
fn set(r: *Rasterizer, x: i64, y: i64, alpha: u8) void {
    const at = r.index(x, y) orelse return;
    if (r.small) {
        r.out[at] = alpha;
    } else {
        r.out[at] = over(r.out[at], alpha);
    }
}

fn over(below: u8, alpha: u8) u8 {
    return @intCast(below + (@as(u32, 255 - below) * alpha + 127) / 255);
}

fn flush(r: *Rasterizer) void {
    const y = r.row_y orelse return;
    r.row_y = null;
    const start = r.index(r.bounds.left, y).?;
    for (r.row, r.out[start..][0..r.row.len]) |*cell, *out| {
        const alpha: u8 = if (cell.* > 247) 255 else if (cell.* < 8) 0 else cell.*;
        if (alpha != 0) out.* = over(out.*, alpha);
        cell.* = 0;
    }
}

fn flushIfChanged(r: *Rasterizer, y: Fixed, next: Fixed) void {
    if (y >> 16 != next >> 16) r.flush();
}

fn fillRect(r: *Rasterizer, rect: [4]f32) void {
    const left: i64 = @floor(rect[0]);
    const top: i64 = @floor(rect[1]);
    const right: i64 = @ceil(rect[2]);
    const bottom: i64 = @ceil(rect[3]);
    const l = @as(f32, @floatFromInt(left + 1)) - rect[0];
    const rr = rect[2] - @as(f32, @floatFromInt(right - 1));
    const t = if (bottom - top == 1) rect[3] - rect[1] else @as(f32, @floatFromInt(top + 1)) - rect[1];
    const b = rect[3] - @as(f32, @floatFromInt(bottom - 1));
    var y = top;
    while (y < bottom) : (y += 1) {
        const v = if (y == top) t else if (y == bottom - 1) b else 1;
        var x = left;
        while (x < right) : (x += 1) {
            const h = if (x == left) l else if (x == right - 1) rr else 1;
            const alpha: u8 = @intFromFloat(h * v * 255);
            r.set(x, y, if (alpha > 247) 255 else if (alpha < 8) 0 else alpha);
        }
    }
}

// --- Fixed-point helpers ---

fn mul(a: Fixed, b: Fixed) Fixed {
    return a * b >> 16;
}

fn saturate(v: i64) Fixed {
    return std.math.clamp(v, -max_fixed - 1, max_fixed);
}

fn snapY(y: Fixed) Fixed {
    return (y + (one >> 3)) >> 14 << 14;
}

fn ceilFixed(v: Fixed) Fixed {
    return (v + 0xFFFF) & ~@as(Fixed, 0xFFFF);
}

fn floorFixed(v: Fixed) Fixed {
    return v & ~@as(Fixed, 0xFFFF);
}

fn ceilInt(v: Fixed) i64 {
    return (v + 0xFFFF) >> 16;
}

fn abs(v: i64) i64 {
    return @intCast(@abs(v));
}

/// a / b for 26.6 numbers.
fn divide(a: i64, b: i64) Fixed {
    return saturate(@divTrunc(a << 16, b));
}

/// Like `divide`, but by way of a rounded inverse where Skia uses one.
fn quickDivide(a: i64, b: i64) Fixed {
    if (abs(b) >= 8 and abs(b) < 1024 and abs(a) < 1 << 12) return a * inverse(b) >> 6;
    return divide(a, b);
}

fn inverse(v: i64) i64 {
    return if (v == 0) 0 else @divTrunc(1 << 22, v);
}

fn toFixed(v: f32) Fixed {
    // By way of 1/256 pixels.
    return @as(Fixed, @floor(v * 256)) << 8;
}

// --- Edges ---

const Edge = struct {
    next: ?*Edge = null,
    prev: ?*Edge = null,
    x: Fixed = 0,
    dx: Fixed = 0,
    upper_x: Fixed = 0,
    y: Fixed = 0,
    upper_y: Fixed = 0,
    lower_y: Fixed = 0,
    /// Absolute value of 1 / dx.
    dy: Fixed = max_fixed,
    winding: i32 = 1,
    curve: union(enum) { line, quad: Quad, cubic: Cubic } = .line,

    /// State for forward differencing along a curve.
    const Quad = struct {
        count: i32,
        shift: u6,
        q: [2]Fixed,
        d: [2]Fixed,
        dd: [2]Fixed,
        last: [2]Fixed,
        snapped: [2]Fixed,
    };
    const Cubic = struct {
        count: i32,
        shift: u6,
        down_shift: u6,
        c: [2]Fixed,
        d: [2]Fixed,
        dd: [2]Fixed,
        ddd: [2]Fixed,
        last: [2]Fixed,
        snapped_y: Fixed,
    };

    fn lessThan(_: void, a: *Edge, b: *Edge) bool {
        if (a.upper_y != b.upper_y) return a.upper_y < b.upper_y;
        if (a.x != b.x) return a.x < b.x;
        return a.dx < b.dx;
    }

    fn goY(e: *Edge, y: Fixed) void {
        if (y == e.y + one) {
            e.x = saturate(e.x + e.dx);
        } else if (y != e.y) {
            e.x = saturate(e.upper_x + mul(e.dx, y - e.upper_y));
        }
        e.y = y;
    }

    fn step(e: *Edge, y: Fixed, shift: u6) void {
        e.y = y;
        e.x = saturate(e.x + (e.dx >> shift));
    }

    fn setLine(e: *Edge, a: Path.Point, b: Path.Point) bool {
        var x0 = toFixed(a[0]);
        var y0 = snapY(toFixed(a[1]));
        var x1 = toFixed(b[0]);
        var y1 = snapY(toFixed(b[1]));
        e.* = .{};
        if (y0 > y1) {
            std.mem.swap(Fixed, &x0, &x1);
            std.mem.swap(Fixed, &y0, &y1);
            e.winding = -1;
        }
        const dy = (y1 - y0) >> 10;
        if (dy == 0) return false;
        const dx = (x1 - x0) >> 10;
        const slope = quickDivide(dx, dy);
        e.place(x0, y0, y1, slope);
        e.dy = if (dx == 0 or slope == 0) max_fixed else if (abs(slope) < 1024) inverse(abs(slope)) else abs(quickDivide(dy, dx));
        return true;
    }

    fn place(e: *Edge, x: Fixed, top: Fixed, bottom: Fixed, slope: Fixed) void {
        e.x = x;
        e.upper_x = x;
        e.dx = slope;
        e.y = top;
        e.upper_y = top;
        e.lower_y = bottom;
    }

    fn updateLine(e: *Edge, ax: Fixed, ay: Fixed, bx: Fixed, by: Fixed, slope: Fixed) bool {
        var x0, var y0, var x1, var y1 = .{ ax, ay, bx, by };
        if (y0 > y1) {
            std.mem.swap(Fixed, &x0, &x1);
            std.mem.swap(Fixed, &y0, &y1);
            e.winding = -e.winding;
        }
        const dx = (x1 - x0) >> 10;
        const dy = (y1 - y0) >> 10;
        if (dy == 0) return false;
        const steepness = abs(slope >> 10);
        e.place(x0, y0, y1, slope);
        e.dy = if (dx == 0 or slope == 0) max_fixed else if (steepness < 1024) inverse(steepness) else abs(quickDivide(dy, dx));
        return true;
    }

    /// Moves on to the next piece of a curve; false at its end.
    fn update(e: *Edge) bool {
        return switch (e.curve) {
            .line => false,
            .quad => |*q| q.count > 0 and e.updateQuad(q),
            .cubic => |*c| c.count < 0 and e.updateCubic(c),
        };
    }

    /// `p` must be monotonic in y.
    fn setQuad(e: *Edge, points: [3]Path.Point) bool {
        e.* = .{};
        var p: [3][2]i64 = undefined;
        for (&p, points) |*to, from| for (0..2) |i| {
            to[i] = @floor(from[i] * 256);
        };
        if (p[0][1] > p[2][1]) {
            std.mem.swap([2]i64, &p[0], &p[2]);
            e.winding = -1;
        }
        if ((p[0][1] + 32) >> 6 == (p[2][1] + 32) >> 6) return false;
        const shift: u6 = std.math.clamp(curveShift(
            (2 * p[1][0] - p[0][0] - p[2][0]) >> 2,
            (2 * p[1][1] - p[0][1] - p[2][1]) >> 2,
        ), 1, 6);
        var q: Quad = .{
            .count = @as(i32, 1) << @intCast(shift),
            .shift = shift - 1,
            .q = undefined,
            .d = undefined,
            .dd = undefined,
            .last = undefined,
            .snapped = undefined,
        };
        for (0..2) |i| {
            // Half the coefficients of the polynomial.
            const a = (p[0][i] - 2 * p[1][i] + p[2][i]) << 9;
            const b = (p[1][i] - p[0][i]) << 10;
            q.q[i] = p[0][i] << 10 >> 2;
            q.d[i] = (b + (a >> shift)) >> 2;
            q.dd[i] = a >> (shift - 1) >> 2;
            q.last[i] = p[2][i] << 10 >> 2;
        }
        q.q[1] = snapY(q.q[1]);
        q.last[1] = snapY(q.last[1]);
        q.snapped = q.q;
        e.curve = .{ .quad = q };
        return e.updateQuad(&e.curve.quad);
    }

    fn updateQuad(e: *Edge, q: *Quad) bool {
        var end = q.snapped;
        while (q.count > 0) {
            q.count -= 1;
            var new: [2]Fixed = q.last;
            var snapped = new;
            var slope: Fixed = max_fixed;
            if (q.count > 0) {
                const dx = q.d[0] >> q.shift;
                const dy = q.d[1] >> q.shift;
                new = .{ q.q[0] + dx, q.q[1] + dy };
                if (abs(dy) >= one * 2 and abs(q.d[1]) << 6 > abs(q.d[0])) {
                    const height = (new[1] - q.snapped[1]) >> 10;
                    if (height != 0) slope = quickDivide((new[0] - q.snapped[0]) >> 10, height);
                    snapped[1] = @min(q.last[1], floorFixed(new[1] + 0x8000));
                    snapped[0] = new[0] - mul(slope, new[1] - snapped[1]);
                } else {
                    snapped = .{ new[0], @min(q.last[1], snapY(new[1])) };
                    const height = (snapped[1] - q.snapped[1]) >> 10;
                    if (height != 0) slope = quickDivide((new[0] - q.snapped[0]) >> 10, height);
                }
                q.d[0] += q.dd[0];
                q.d[1] += q.dd[1];
            } else {
                const height = (new[1] - q.snapped[1]) >> 10;
                if (height != 0) slope = quickDivide((new[0] - q.snapped[0]) >> 10, height);
            }
            q.q = new;
            end = snapped;
            // When a piece is too flat to matter, the next one starts where it did.
            if (slope < max_fixed and e.updateLine(q.snapped[0], q.snapped[1], snapped[0], snapped[1], slope)) {
                q.snapped = snapped;
                return true;
            }
        }
        q.snapped = end;
        return false;
    }

    fn setCubic(e: *Edge, points: [4]Path.Point) bool {
        e.* = .{};
        var p: [4][2]i64 = undefined;
        for (&p, points) |*to, from| for (0..2) |i| {
            to[i] = @floor(from[i] * 256);
        };
        if (p[0][1] > p[3][1]) {
            std.mem.swap([2]i64, &p[0], &p[3]);
            std.mem.swap([2]i64, &p[1], &p[2]);
            e.winding = -1;
        }
        if ((p[0][1] + 32) >> 6 == (p[3][1] + 32) >> 6) return false;
        var deviation: [2]i64 = undefined;
        for (&deviation, 0..) |*v, i| {
            const third = (p[0][i] * 8 - p[1][i] * 15 + 6 * p[2][i] + p[3][i]) * 19 >> 9;
            const two_thirds = (p[0][i] + 6 * p[1][i] - p[2][i] * 15 + p[3][i] * 8) * 19 >> 9;
            v.* = @max(abs(third), abs(two_thirds));
        }
        const shift: u6 = @min(curveShift(deviation[0], deviation[1]) + 1, 6);
        const up: u6 = if (shift < 4) 10 - @as(u6, shift) else 6;
        var c: Cubic = .{
            .count = -(@as(i32, 1) << @intCast(shift)),
            .shift = shift,
            .down_shift = if (shift < 4) 0 else shift - 4,
            .c = undefined,
            .d = undefined,
            .dd = undefined,
            .ddd = undefined,
            .last = undefined,
            .snapped_y = undefined,
        };
        for (0..2) |i| {
            const b = 3 * (p[1][i] - p[0][i]) << up;
            const q = 3 * (p[0][i] - 2 * p[1][i] + p[2][i]) << up;
            const d = (p[3][i] + 3 * (p[1][i] - p[2][i]) - p[0][i]) << up;
            c.c[i] = p[0][i] << 10 >> 2;
            c.d[i] = (b + (q >> shift) + (d >> (2 * shift))) >> 2;
            c.dd[i] = (2 * q + (3 * d >> (shift - 1))) >> 2;
            c.ddd[i] = (3 * d >> (shift - 1)) >> 2;
            c.last[i] = p[3][i] << 10 >> 2;
        }
        c.c[1] = snapY(c.c[1]);
        c.last[1] = snapY(c.last[1]);
        c.snapped_y = c.c[1];
        e.curve = .{ .cubic = c };
        return e.updateCubic(&e.curve.cubic);
    }

    fn updateCubic(e: *Edge, c: *Cubic) bool {
        while (c.count < 0) {
            c.count += 1;
            var new = c.last;
            if (c.count < 0) for (0..2) |i| {
                new[i] = c.c[i] + (c.d[i] >> c.down_shift);
                c.d[i] += c.dd[i] >> c.shift;
                c.dd[i] += c.ddd[i];
            };
            new[1] = @max(new[1], c.c[1]);
            var snapped = snapY(new[1]);
            if (c.last[1] < snapped) {
                snapped = c.last[1];
                c.count = 0;
            }
            const height = (snapped - c.snapped_y) >> 10;
            const slope = if (height == 0) max_fixed else divide((new[0] - c.c[0]) >> 10, height);
            const ok = e.updateLine(c.c[0], c.snapped_y, new[0], snapped, slope);
            c.c = new;
            c.snapped_y = snapped;
            if (ok) return true;
        }
        return false;
    }

    /// Whether the edge changes direction slowly, so that a scan line at the
    /// change is unnecessary.
    fn isSmooth(e: *const Edge, next: *const Edge) bool {
        switch (e.curve) {
            .cubic => |c| if (c.count < 0) {
                return abs(c.d[0]) >> 1 >= abs(c.dd[0]) >> c.shift and
                    abs(c.d[1]) >> 1 >= abs(c.dd[1]) >> c.shift and
                    (c.d[1] - (c.dd[1] >> c.shift)) >> c.down_shift >= one;
            },
            .quad => |q| if (q.count > 0) {
                return abs(q.d[0]) >> 1 >= abs(q.dd[0]) and
                    abs(q.d[1]) >> 1 >= abs(q.dd[1]) and
                    (q.d[1] - q.dd[1]) >> q.shift >= one;
            },
            .line => {},
        }
        return abs(next.dx - e.dx) <= one and next.lower_y - next.upper_y >= one;
    }

    fn unlink(e: *Edge) void {
        e.prev.?.next = e.next;
        e.next.?.prev = e.prev;
    }

    fn insertAfter(e: *Edge, after: *Edge) void {
        e.prev = after;
        e.next = after.next;
        after.next.?.prev = e;
        after.next = e;
    }
};

/// Log2 of the number of lines needed to approximate a curve.
fn curveShift(dx: i64, dy: i64) u6 {
    const x = abs(dx);
    const y = abs(dy);
    const distance = if (x > y) x + (y >> 1) else y + (x >> 1);
    const v: u32 = @intCast(@min((distance + 16) >> 5, std.math.maxInt(u32)));
    return @intCast((32 - @clz(v)) >> 1);
}

const Builder = struct {
    arena: Allocator,
    edges: std.ArrayList(*Edge) = .empty,
    can_cull: bool,

    /// `monotone` tells that curves have been split where they turn.
    fn add(b: *Builder, segment: Path.Segment, monotone: bool) Allocator.Error!void {
        switch (segment) {
            .line => |p| try b.line(p),
            .quad => |p| {
                var out: [5]Path.Point = undefined;
                out[0..3].* = p;
                for (0..if (monotone) 1 else EdgeClipper.chopQuad(p, 1, &out)) |i| {
                    const e = try b.arena.create(Edge);
                    if (e.setQuad(out[i * 2 ..][0..3].*)) try b.edges.append(b.arena, e);
                }
            },
            .cubic => |p| {
                var out: [10]Path.Point = undefined;
                out[0..4].* = p;
                for (0..if (monotone) 1 else EdgeClipper.chopCubic(p, 1, &out)) |i| {
                    const e = try b.arena.create(Edge);
                    if (e.setCubic(out[i * 3 ..][0..4].*)) try b.edges.append(b.arena, e);
                }
            },
        }
    }

    fn line(b: *Builder, p: [2]Path.Point) Allocator.Error!void {
        const e = try b.arena.create(Edge);
        if (!e.setLine(p[0], p[1])) return;
        if (e.dx == 0) if (b.edges.getLastOrNull()) |last| switch (b.combine(e, last)) {
            .none => {},
            .partial => return,
            .total => {
                _ = b.edges.pop();
                return;
            },
        };
        try b.edges.append(b.arena, e);
    }

    /// Merges a vertical edge into the previous one where they touch or cancel.
    fn combine(b: *Builder, e: *const Edge, last: *Edge) enum { none, partial, total } {
        if (last.curve != .line or last.dx != 0 or e.x != last.x) return .none;
        if (e.winding == last.winding) {
            if (e.lower_y == last.upper_y) {
                last.upper_y = e.upper_y;
                last.y = last.upper_y;
                return .partial;
            }
            if (e.upper_y == last.lower_y) {
                last.lower_y = e.lower_y;
                return .partial;
            }
            return .none;
        }
        if (!b.can_cull) return .none;
        if (e.upper_y == last.upper_y) {
            if (e.lower_y == last.lower_y) return .total;
            if (e.lower_y < last.lower_y) {
                last.upper_y = e.lower_y;
            } else {
                last.upper_y = last.lower_y;
                last.lower_y = e.lower_y;
                last.winding = e.winding;
            }
            last.y = last.upper_y;
            return .partial;
        }
        if (e.lower_y == last.lower_y) {
            if (e.upper_y > last.upper_y) {
                last.lower_y = e.upper_y;
            } else {
                last.lower_y = last.upper_y;
                last.upper_y = e.upper_y;
                last.y = last.upper_y;
                last.winding = e.winding;
            }
            return .partial;
        }
        return .none;
    }
};

// --- Coverage of trapezoids ---

fn trapezoidAlpha(a: Fixed, b: Fixed) u8 {
    return @truncate(@as(u64, @bitCast(@divTrunc(a + b, 2) >> 8)));
}

/// Coverage of a right triangle with legs a and a * b.
fn triangleAlpha(a: Fixed, b: Fixed) u8 {
    const area = (a >> 11) * (a >> 11) * (b >> 11);
    return @truncate(@as(u64, @bitCast(area >> 8)));
}

fn partial(alpha: u8, full: u8) u8 {
    return @intCast(@as(u16, alpha) * full >> 8);
}

fn fixedAlpha(v: Fixed) u8 {
    return @truncate(@as(u64, @bitCast((255 * v + 0x8000) >> 16)));
}

fn low8(v: i64) u8 {
    return @truncate(@as(u64, @bitCast(v)));
}

/// Coverage values for one trapezoid in one row of pixels.
const Row = struct {
    y: i64,
    /// Coverage of the row's full height.
    full: u8,
    /// Whether other shapes may touch the same pixels.
    shared: bool,

    fn single(w: Row, r: *Rasterizer, x: i64, alpha: u8) void {
        if (w.full == 0xFF and !w.shared) r.set(x, w.y, alpha) else r.add(x, w.y, partial(alpha, w.full));
    }

    /// Two pixels side by side, both crossed by the same edge.
    fn pair(w: Row, r: *Rasterizer, x: i64, first: u8, second: u8) void {
        w.final(r, x, first);
        w.final(r, x + 1, second);
        if (r.paired.len == 0 or w.full != 0xFF or w.shared) return;
        for ([_]i64{ x, x + 1 }) |at| if (r.index(at, w.y)) |i| {
            r.paired[i] = true;
        };
    }

    fn final(w: Row, r: *Rasterizer, x: i64, alpha: u8) void {
        if (!r.small and w.full == 0xFF and !w.shared) r.set(x, w.y, alpha) else r.add(x, w.y, alpha);
    }
};

/// Fills between a left edge from `ul` to `ll` and a right one from `ur` to `lr`.
fn trapezoid(r: *Rasterizer, w: Row, upper_left: Fixed, upper_right: Fixed, lower_left: Fixed, lower_right: Fixed, left_dy: Fixed, right_dy: Fixed) void {
    var ul, var ur, var ll, var lr = .{ upper_left, upper_right, lower_left, lower_right };
    if (ul > ur) return;
    if (ll > lr) {
        ll = @divTrunc(@max(@min(ul, ll), @min(ur, lr)) + @min(@max(ul, ll), @max(ur, lr)), 2);
        lr = ll;
    }
    if (ul == ur and ll == lr) return;
    if (ul > ll) std.mem.swap(Fixed, &ul, &ll);
    if (ur > lr) std.mem.swap(Fixed, &ur, &lr);

    const join_left = ceilFixed(ll);
    const join_right = floorFixed(ur);
    if (join_left > join_right) return r.trapezoidRow(w, ul, ur, ll, lr, left_dy, right_dy);
    if (ul < join_left) {
        const x = ul >> 16;
        switch (ceilInt(join_left - ul)) {
            1 => w.single(r, x, trapezoidAlpha(join_left - ul, join_left - ll)),
            2 => {
                const first = join_left - one - ul;
                const second = ll - ul - first;
                w.pair(r, x, triangleAlpha(first, left_dy), w.full -% triangleAlpha(second, left_dy));
            },
            else => r.trapezoidRow(w, ul, join_left, ll, join_left, left_dy, max_fixed),
        }
    }
    var x = @max(join_left >> 16, r.bounds.left);
    const end = @min(join_right >> 16, r.bounds.right);
    while (x < end) : (x += 1) w.final(r, x, w.full);
    if (lr > join_right) {
        const at = join_right >> 16;
        switch (ceilInt(lr - join_right)) {
            1 => w.single(r, at, trapezoidAlpha(ur - join_right, lr - join_right)),
            2 => {
                const first = join_right + one - ur;
                const second = lr - ur - first;
                w.pair(r, at, w.full -% triangleAlpha(first, right_dy), triangleAlpha(second, right_dy));
            },
            else => r.trapezoidRow(w, join_right, ur, join_right, lr, max_fixed, right_dy),
        }
    }
}

/// The general case: starts with full coverage, and subtracts what lies outside
/// of the two edges.
fn trapezoidRow(r: *Rasterizer, w: Row, ul: Fixed, ur: Fixed, ll: Fixed, lr: Fixed, left_dy: Fixed, right_dy: Fixed) void {
    const left = ul >> 16;
    const len: usize = @intCast(ceilInt(lr) - left);
    if (len == 0) return;
    if (len == 1) return w.single(r, left, trapezoidAlpha(ur - ul, lr - ll));

    var buffer: [512]u8 = undefined;
    if (len > buffer.len) {
        // Extremely flat edges. Halving the width loses a little precision.
        const middle = (left + @as(i64, @intCast(len / 2))) << 16;
        const a = std.math.clamp(ur, ul, middle);
        const b = std.math.clamp(ll, ul, middle);
        r.trapezoidRow(w, ul, a, b, middle, left_dy, right_dy);
        r.trapezoidRow(w, @max(ul, middle), @max(ur, middle), @max(ll, middle), lr, left_dy, right_dy);
        return;
    }
    const alphas = buffer[0..len];
    @memset(alphas, w.full);

    const upper_l = ul >> 16;
    const lower_l = ceilInt(ll);
    if (upper_l + 2 == lower_l) {
        const first = ((upper_l + 1) << 16) - ul;
        const second = ll - ul - first;
        alphas[0] -|= w.full -% triangleAlpha(first, left_dy);
        alphas[1] -|= triangleAlpha(second, left_dy);
    } else if (upper_l < lower_l) {
        subtractBelow(alphas, ul - (upper_l << 16), ll - (upper_l << 16), left_dy, w.full);
    }
    const upper_r = ur >> 16;
    const lower_r = ceilInt(lr);
    if (upper_r + 2 == lower_r) {
        const first = ((upper_r + 1) << 16) - ur;
        const second = lr - ur - first;
        alphas[len - 2] -|= triangleAlpha(first, right_dy);
        alphas[len - 1] -|= w.full -% triangleAlpha(second, right_dy);
    } else if (upper_r < lower_r) {
        subtractAbove(alphas[@intCast(upper_r - left)..], ur - (upper_r << 16), lr - (upper_r << 16), right_dy, w.full);
    }
    for (alphas, 0..) |alpha, i| w.final(r, left + @as(i64, @intCast(i)), alpha);
}

fn subtractAbove(alphas: []u8, l: Fixed, right: Fixed, dy: Fixed, full: u8) void {
    const n: usize = @intCast(ceilInt(right));
    if (n == 0) return;
    if (n == 1) {
        alphas[0] -|= partial(low8(((1 << 17) - l - right) >> 9), full);
        return;
    }
    const first = one - l;
    const last = right - (@as(Fixed, @intCast(n - 1)) << 16);
    const first_height = mul(first, dy);
    alphas[0] -|= low8(mul(first, first_height) >> 9);
    var alpha = saturate(first_height + (dy >> 1));
    for (alphas[1 .. n - 1]) |*a| {
        a.* -|= low8(alpha >> 8);
        alpha = saturate(alpha + dy);
    }
    alphas[n - 1] -|= full -% triangleAlpha(last, dy);
}

fn subtractBelow(alphas: []u8, l: Fixed, right: Fixed, dy: Fixed, full: u8) void {
    const n: usize = @intCast(ceilInt(right));
    if (n == 0) return;
    if (n == 1) {
        alphas[0] -|= partial(trapezoidAlpha(l, right), full);
        return;
    }
    const first = one - l;
    const last = right - (@as(Fixed, @intCast(n - 1)) << 16);
    const last_height = mul(last, dy);
    alphas[n - 1] -|= low8(mul(last, last_height) >> 9);
    var alpha = saturate(last_height + (dy >> 1));
    var i = n - 2;
    while (i > 0) : (i -= 1) {
        alphas[i] -|= low8(alpha >> 8);
        alpha = saturate(alpha + dy);
    }
    alphas[0] -|= full -% triangleAlpha(first, dy);
}

// --- Walking the edges ---

/// Convex shapes have exactly two edges in every row.
fn walkConvex(r: *Rasterizer, head: *Edge, stop_y: i32, left_bound: Fixed, right_bound: Fixed) void {
    var left_edge = head.next.?;
    var right_edge = left_edge.next.?;
    var current = right_edge.next.?;
    const stop = @as(Fixed, stop_y) * one;
    var y = @max(left_edge.upper_y, right_edge.upper_y);
    while (true) {
        while (left_edge.lower_y <= y or right_edge.lower_y <= y) {
            for ([_]**Edge{ &left_edge, &right_edge }) |side| while (side.*.lower_y <= y) {
                if (side.*.update()) continue;
                if (floorFixed(current.upper_y) >= stop) return;
                side.* = current;
                current = current.next.?;
            };
            const before = y;
            y = @max(y, left_edge.upper_y, right_edge.upper_y);
            r.flushIfChanged(before, y);
        }
        if (floorFixed(y) >= stop) return;
        left_edge.goY(y);
        right_edge.goY(y);
        if (left_edge.x > right_edge.x or (left_edge.x == right_edge.x and left_edge.dx > right_edge.dx)) {
            std.mem.swap(*Edge, &left_edge, &right_edge);
        }
        var bottom = @min(left_edge.lower_y, right_edge.lower_y);
        if (bothSmooth(left_edge, right_edge, current, stop)) bottom = ceilFixed(bottom);
        bottom = @min(bottom, stop);

        var left = std.math.clamp(left_edge.x, left_bound, right_bound);
        var right = std.math.clamp(right_edge.x, left_bound, right_bound);
        const d_left = left_edge.dx;
        const d_right = right_edge.dx;
        if (d_left == 0 and d_right == 0) {
            r.verticalStrip(left, right, y, bottom);
        } else {
            // Snap to 1/16 pixel.
            const half = one >> 5;
            const mask = ~@as(Fixed, (one >> 4) - 1);
            left += half;
            right += half;
            const min = left_bound + half;
            const max = right_bound + half;
            while (y < bottom) {
                const next = @min(bottom, floorFixed(y) + one);
                const height = next - y;
                const next_left = std.math.clamp(saturate(left + mul(d_left, height)), min, max);
                const next_right = std.math.clamp(saturate(right + mul(d_right, height)), min, max);
                r.trapezoid(
                    .{ .y = y >> 16, .full = fixedAlpha(height), .shared = false },
                    left & mask,
                    right & mask,
                    next_left & mask,
                    next_right & mask,
                    left_edge.dy,
                    right_edge.dy,
                );
                r.flushIfChanged(y, next);
                left = next_left;
                right = next_right;
                y = next;
            }
            left -= half;
            right -= half;
        }
        y = bottom;
        left_edge.x = left;
        right_edge.x = right;
        left_edge.y = y;
        right_edge.y = y;
    }
}

fn bothSmooth(left: *const Edge, right: *const Edge, next: *const Edge, stop: Fixed) bool {
    if (next.upper_y >= stop) return false;
    if (left.lower_y + one < right.lower_y) return left.isSmooth(next);
    if (left.lower_y > right.lower_y + one) return right.isSmooth(next);
    const second = next.next.?;
    if (second.upper_y >= stop) return false;
    return if (second.upper_x < next.upper_x)
        left.isSmooth(second) and right.isSmooth(next)
    else
        left.isSmooth(next) and right.isSmooth(second);
}

/// A rectangle with fractional sides.
fn verticalStrip(r: *Rasterizer, left: Fixed, right: Fixed, top: Fixed, bottom: Fixed) void {
    const full_left = ceilInt(left);
    const full_right = right >> 16;
    const full_top = ceilInt(top);
    const full_bottom = bottom >> 16;
    var above = (full_top << 16) - top;
    var below = bottom - (full_bottom << 16);
    if (full_top > full_bottom) {
        above -= one - below;
        below = 0;
    }
    const narrow = full_right < full_left;
    if (narrow and right <= left) return;
    // Widths of the partial columns; `narrow` means there is only one.
    const first = if (narrow) right - left else (full_left << 16) - left;
    const last = if (narrow) 0 else right - (full_right << 16);
    for ([_]struct { Fixed, i64 }{ .{ above, full_top - 1 }, .{ below, full_bottom } }, 0..) |part, i| {
        if (i == 1) {
            var y = full_top;
            while (y < full_bottom) : (y += 1) {
                r.set(full_left - 1, y, fixedAlpha(first));
                var x = @max(full_left, r.bounds.left);
                while (x < @min(full_right, r.bounds.right)) : (x += 1) r.set(x, y, 255);
                if (!narrow) r.set(full_right, y, fixedAlpha(last));
            }
        }
        const height, const y = part;
        if (height <= 0) continue;
        if (first > 0) r.add(full_left - 1, y, fixedAlpha(mul(height, first)));
        var x = @max(full_left, r.bounds.left);
        while (x < @min(full_right, r.bounds.right)) : (x += 1) r.add(x, y, fixedAlpha(height));
        if (last > 0) r.add(full_right, y, fixedAlpha(mul(height, last)));
        if (i == 0) r.flushIfChanged(top, top + height);
    }
}

/// Tracks the next scan line after the current step.
const NextLine = struct {
    y: Fixed = max_fixed,

    fn consider(n: *NextLine, y: Fixed, after: Fixed) void {
        if (y > after and y < n.y) n.y = y;
    }

    fn checkBefore(n: *NextLine, e: *const Edge, after: Fixed) void {
        const p = e.prev.?;
        if (p.prev != null and p.x + p.dx > e.x + e.dx) n.y = after + (one >> 2);
    }

    fn checkAfter(n: *NextLine, e: *const Edge, after: Fixed) void {
        const p = e.next.?;
        if (p.next != null and e.x + e.dx > p.x + p.dx) n.y = after + (one >> 2);
    }
};

fn backwardStart(from: *Edge, x: Fixed) *Edge {
    var e = from;
    while (e.prev != null and e.x > x) e = e.prev.?;
    return e;
}

/// Links edges starting at `y` into the part of the list sorted by x.
fn insertNew(first: *Edge, y: Fixed, line: *NextLine) void {
    var new = first;
    if (new.upper_y > y) return line.consider(new.upper_y, y);
    const prev = new.prev.?;
    if (prev.x <= new.x) {
        while (new.upper_y <= y) : (new = new.next.?) {
            line.checkBefore(new, y);
            line.consider(new.lower_y, y);
        }
        return line.consider(new.upper_y, y);
    }
    var start = backwardStart(prev, new.x);
    while (true) {
        const next = new.next.?;
        while (start.next != new) {
            const after = start.next.?;
            if (after.x >= new.x) {
                new.unlink();
                new.insertAfter(start);
                break;
            }
            start = after;
        }
        line.checkBefore(new, y);
        line.checkAfter(new, y);
        line.consider(new.lower_y, y);
        start = new;
        new = next;
        if (new.upper_y > y) break;
    }
    line.consider(new.upper_y, y);
}

fn tooClose(prev: *const Edge, next: *const Edge, lower_y: Fixed) bool {
    return next.upper_y < lower_y and prev.x + one >= next.x - abs(next.dx);
}

fn walk(
    r: *Rasterizer,
    head: *Edge,
    tail: *Edge,
    rule: Path.FillRule,
    start_y: i32,
    stop_y: i32,
    left_clip: Fixed,
    right_clip: Fixed,
    skip_intersect: bool,
) void {
    head.x = left_clip;
    head.upper_x = left_clip;
    tail.x = right_clip;
    tail.upper_x = right_clip;
    var y = @max(head.next.?.upper_y, @as(Fixed, start_y) * one);
    var line: NextLine = .{};
    {
        var e = head.next.?;
        while (e.upper_y <= y) : (e = e.next.?) {
            e.goY(y);
            line.consider(e.lower_y, y);
        }
        line.consider(e.upper_y, y);
    }
    const winding_mask: i32 = if (rule == .evenodd) 1 else -1;
    while (true) {
        var winding: i32 = 0;
        var inside = false;
        var prev_x = head.x;
        var next_y = @min(line.y, ceilFixed(y + 1));
        var current = head.next.?;
        var left_edge = head;
        var left = left_clip;
        var left_dy: Fixed = 0;
        var prev_right = left_clip >> 16;
        line = .{};
        var shift: u6 = 0;
        if ((next_y - y) & (one >> 2) != 0) {
            shift = 2;
            next_y = y + (one >> 2);
        } else if ((next_y - y) & (one >> 1) != 0) {
            shift = 1;
        }
        const full = fixedAlpha(next_y - y);

        while (current.upper_y <= y) {
            winding += current.winding;
            const was_inside = inside;
            inside = winding & winding_mask != 0;
            if (!inside and was_inside) {
                const right = @min(right_clip, current.x);
                current.step(next_y, shift);
                const shared = full == 0xFF and (prev_right > left >> 16 or prev_right > left_edge.x >> 16 or
                    tooClose(current, current.next.?, next_y));
                r.trapezoid(
                    .{ .y = y >> 16, .full = full, .shared = shared },
                    left,
                    right,
                    @max(left_clip, left_edge.x),
                    @min(right_clip, current.x),
                    left_dy,
                    current.dy,
                );
                prev_right = ceilInt(@max(right, current.x));
            } else {
                if (inside and !was_inside) {
                    left = @max(current.x, left_clip);
                    left_dy = current.dy;
                    left_edge = current;
                }
                current.step(next_y, shift);
            }

            const next = current.next.?;
            while (current.lower_y <= next_y) {
                switch (current.curve) {
                    .line => {},
                    .quad => |*q| q.snapped = .{ current.x, current.y },
                    .cubic => |*c| {
                        c.c[0] = current.x;
                        c.snapped_y = current.y;
                    },
                }
                if (!current.update()) break;
            }
            if (current.lower_y <= next_y) {
                current.unlink();
            } else {
                line.consider(current.lower_y, next_y);
                if (current.x < prev_x) {
                    const after = backwardStart(current.prev.?, current.x);
                    if (after.next != current) {
                        current.unlink();
                        current.insertAfter(after);
                    }
                } else prev_x = current.x;
                if (!skip_intersect) line.checkBefore(current, next_y);
            }
            current = next;
        }
        if (inside) {
            const shared = full == 0xFF and tooClose(left_edge.prev orelse head, left_edge, next_y);
            r.trapezoid(.{ .y = y >> 16, .full = full, .shared = shared }, left, right_clip, @max(left_clip, left_edge.x), right_clip, left_dy, 0);
        }
        y = next_y;
        if (y >= @as(Fixed, stop_y) * one) return;
        insertNew(current, y, &line);
    }
}

const everything: Bounds = .{ .left = -limit, .top = -limit, .right = limit, .bottom = limit };

test "coverage equals area" {
    const gpa = std.testing.allocator;
    var p: Path = .{ .gpa = gpa };
    defer p.deinit();
    // A right triangle, not closed explicitly.
    try p.moveTo(.{ 0, 0 });
    try p.lineTo(.{ 4, 0 });
    try p.lineTo(.{ 0, 4 });
    const m = try render(gpa, &p, .nonzero, everything, null);
    defer m.deinit(gpa);
    try std.testing.expectEqual([2]u32{ 4, 4 }, .{ m.width, m.height });
    for (0..4) |y| for (0..4) |x| {
        const expected: f32 = if (x + y < 3) 255 else if (x + y == 3) 127 else 0;
        try std.testing.expectApproxEqAbs(expected, @as(f32, @floatFromInt(m.coverage[y * 4 + x])), 3);
    };
}

test "random shapes stay within bounds" {
    const gpa = std.testing.allocator;
    var random_state: std.Random.DefaultPrng = .init(1);
    const random = random_state.random();
    for (0..400) |round| {
        var p: Path = .{ .gpa = gpa };
        defer p.deinit();
        const size: f32 = if (round % 2 == 0) 20 else 700;
        const point = struct {
            fn f(rnd: std.Random, s: f32) Path.Point {
                return .{ (rnd.float(f32) - 0.3) * s, (rnd.float(f32) - 0.3) * s };
            }
        }.f;
        for (0..1 + random.uintLessThan(usize, 3)) |_| {
            try p.moveTo(point(random, size));
            for (0..1 + random.uintLessThan(usize, 6)) |_| switch (random.uintLessThan(u8, 3)) {
                0 => try p.lineTo(point(random, size)),
                1 => try p.quadTo(point(random, size), point(random, size)),
                else => try p.cubicTo(point(random, size), point(random, size), point(random, size)),
            };
        }
        const m = try render(gpa, &p, if (round % 3 == 0) .evenodd else .nonzero, .{ .left = 0, .top = 0, .right = 300, .bottom = 300 }, null);
        m.deinit(gpa);
    }
}
