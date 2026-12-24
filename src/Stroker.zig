//! Turns the stroke along a path into an outline that can be filled.
//!
//! A port of `SkStroke.cpp` and `SkStrokerPriv.cpp`, without caps other than
//! butt and joins other than miter. Offset curves are approximated by quadratic
//! ones, split until they are close enough at the scale of the result.
//!
//! Copyright 2008 The Android Open Source Project, used under Skia's BSD-style
//! license, https://skia.org/license.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Path = @import("Path.zig");
const EdgeClipper = @import("EdgeClipper.zig");
const Point = Path.Point;

const Stroker = @This();

/// The finished part of the result, and the side to the left of the current
/// subpath. The other side is added backwards at its end.
outer: *Path,
inner: Path,
radius: f32,
/// How far an approximation may be off.
tolerance: f32,
scale: f32,
first: Point = .{ 0, 0 },
pen: Point = .{ 0, 0 },
/// Unit normals at the start of the subpath and at the pen.
first_normal: Point = .{ 0, 0 },
last_normal: Point = .{ 0, 0 },
segments: usize = 0,
last_is_line: bool = false,

/// The default of SVG.
const miter_limit = 4;

const Side = enum { outer, inner };

/// Adds the outline of the stroke along `source` to `out`, before transforms.
pub fn stroke(out: *Path, source: *const Path, width: f32) Allocator.Error!void {
    const t = source.transform;
    const scale = @max(std.math.hypot(t.a, t.b), std.math.hypot(t.c, t.d));
    var s: Stroker = .{
        .outer = out,
        .inner = .{ .gpa = out.gpa },
        .radius = width / 2,
        .tolerance = 1 / (scale * 4),
        .scale = scale,
    };
    defer s.inner.deinit();
    var at: usize = 0;
    var by_line = false;
    for (source.verbs.items) |verb| {
        const p = source.points.items[at..];
        at += verb.count();
        switch (verb) {
            .move => {
                try s.finish(false, false);
                s.first = p[0];
                s.pen = p[0];
            },
            .line => try s.line(p[0]),
            .quad => try s.curve(&.{ s.pen, p[0], p[1] }),
            .cubic => try s.curve(&.{ s.pen, p[0], p[1], p[2] }),
            .close => {
                const back = !std.meta.eql(s.pen, s.first);
                if (back) try s.line(s.first);
                try s.finish(true, back or by_line);
                s.pen = s.first;
            },
        }
        by_line = verb == .line;
    }
    try s.finish(false, by_line);
}

fn line(s: *Stroker, to: Point) Allocator.Error!void {
    const near = s.tolerance / 4096;
    if (@abs(to[0] - s.pen[0]) <= near and @abs(to[1] - s.pen[1]) <= near) return;
    const unit = s.unitNormal(s.pen, to) orelse return;
    try s.join(unit, true);
    const n = times(unit, s.radius);
    try s.outer.lineTo(add(to, n));
    try s.inner.lineTo(sub(to, n));
    s.advance(to, unit);
}

/// Along a quadratic or cubic curve.
fn curve(s: *Stroker, p: []const Point) Allocator.Error!void {
    const end = p[p.len - 1];
    var distinct: usize = 0;
    for (p[1..], p[0 .. p.len - 1]) |b, a| distinct += @intFromBool(!std.meta.eql(a, b));
    if (distinct < 2) return s.line(end);
    if (straight(p)) {
        // It may still turn back beyond its ends.
        var turns: [3]f32 = undefined;
        for (turnsOf(p, &turns)) |t| try s.line(evaluate(p, t));
        return s.line(end);
    }
    const start = if (std.meta.eql(p[0], p[1])) p[2] else p[1];
    const before = if (std.meta.eql(end, p[p.len - 2])) p[p.len - 3] else p[p.len - 2];
    const unit = s.unitNormal(p[0], start) orelse return s.line(end);
    try s.join(unit, false);

    var splits: [3]f32 = undefined;
    const inflections = if (p.len == 4) inflectionsOf(p, splits[0..2]) else 0;
    splits[inflections] = 1;
    var from: f32 = 0;
    for (splits[0 .. inflections + 1]) |to| {
        for ([_]Side{ .outer, .inner }) |side| {
            var offset: Offset = .{ .s = s, .curve = p, .side = side };
            try offset.cover(.{ .from = from, .to = to });
        }
        from = to;
    }
    s.advance(end, s.unitNormal(before, end) orelse unit);
}

fn unitNormal(s: *const Stroker, from: Point, to: Point) ?Point {
    const v = withLength(times(sub(to, from), s.scale), 1) orelse return null;
    return .{ v[1], -v[0] };
}

fn advance(s: *Stroker, to: Point, unit: Point) void {
    s.pen = to;
    s.last_normal = unit;
    s.segments += 1;
}

fn join(s: *Stroker, unit: Point, is_line: bool) Allocator.Error!void {
    if (s.segments == 0) {
        s.first_normal = unit;
        try s.outer.moveTo(add(s.pen, times(unit, s.radius)));
        try s.inner.moveTo(sub(s.pen, times(unit, s.radius)));
    } else try s.miter(unit, is_line);
    s.last_is_line = is_line;
}

fn miter(s: *Stroker, unit: Point, is_line: bool) Allocator.Error!void {
    const nearly = 1.0 / 4096.0;
    var before = s.last_normal;
    var after = unit;
    const d = dot(before, after);
    if (d >= 0 and 1 - d <= nearly) return;
    var outside = s.outer;
    var inside = &s.inner;
    const reversal = d < 0 and 1 + d <= nearly;
    const counterclockwise = !(cross(before, after) > 0);
    if (counterclockwise) {
        outside = &s.inner;
        inside = s.outer;
        before = times(before, -1);
        after = times(after, -1);
    }
    const half_sine = @sqrt((1 + d) / 2);
    const pointed = !reversal and half_sine >= 1.0 / @as(f32, miter_limit);
    if (pointed) {
        var middle = add(before, after);
        if (d == 0) {
            middle = times(middle, s.radius);
        } else {
            if (d < 0) {
                middle = .{ after[1] - before[1], before[0] - after[0] };
                if (counterclockwise) middle = times(middle, -1);
            }
            middle = withLength(middle, s.radius / half_sine) orelse middle;
        }
        const tip = add(s.pen, middle);
        // The line before can simply go on to the tip.
        if (s.last_is_line) outside.points.items[outside.points.items.len - 1] = tip else try outside.lineTo(tip);
    }
    const n = times(after, s.radius);
    if (!pointed or !is_line) try outside.lineTo(add(s.pen, n));
    try inside.lineTo(s.pen);
    try inside.lineTo(sub(s.pen, n));
}

/// Ends the subpath, by joining its ends if `closed`.
fn finish(s: *Stroker, closed: bool, is_line: bool) Allocator.Error!void {
    defer {
        s.segments = 0;
        s.inner.clear();
    }
    if (s.segments == 0) return;
    if (closed) {
        try s.miter(s.first_normal, is_line);
        try s.outer.close();
    }
    const points = s.inner.points.items;
    var end = points.len - 1;
    if (closed) try s.outer.moveTo(points[end]) else try s.outer.lineTo(points[end]);
    var i = s.inner.verbs.items.len;
    while (i > 1) {
        i -= 1;
        const p = points[0..end];
        switch (s.inner.verbs.items[i]) {
            .line => try s.outer.lineTo(p[end - 1]),
            .quad => try s.outer.quadTo(p[end - 1], p[end - 2]),
            .move, .cubic, .close => unreachable,
        }
        end -= s.inner.verbs.items[i].count();
    }
    try s.outer.close();
}

/// One side of the stroke along a curve.
const Offset = struct {
    s: *Stroker,
    curve: []const Point,
    side: Side,
    depth: u8 = 0,
    /// Whether the end tangents of the current part met before. Until then, less
    /// work is done.
    met: bool = false,

    const Part = struct {
        from: f32,
        to: f32,
        start: ?Ray = null,
        end: ?Ray = null,
    };

    /// A point beside the curve with the direction there.
    const Ray = struct { at: Point, direction: Point };

    const Verdict = union(enum) { split, line, quad: Point };

    fn cover(o: *Offset, given: Part) Allocator.Error!void {
        var part = given;
        const start = part.start orelse o.ray(part.from);
        const end = part.end orelse o.ray(part.to);
        part.start = start;
        part.end = end;
        const s = o.s;
        const middle = (part.from + part.to) / 2;
        const sink = if (o.side == .outer) s.outer else &s.inner;
        const cubic = o.curve.len == 4;

        const meeting = o.meet(start, end);
        if (cubic and !o.met) {
            if (meeting == .quad) {
                o.met = true;
            } else if (meeting == .line or distance2(start.at, end.at) <= s.tolerance * s.tolerance) {
                if (toSegment(o.ray(middle).at, start.at, end.at) < s.tolerance * s.tolerance) return sink.lineTo(end.at);
            }
        }
        if (!cubic or o.met) switch (meeting) {
            .quad => |corner| if (o.closeEnough(.{ start.at, corner, end.at }, middle)) return sink.quadTo(corner, end.at),
            .line => if (!cubic or dot(start.direction, end.direction) >= 0) return sink.lineTo(end.at),
            .split => {},
        };
        const limit: u8 = if (!cubic) 16 else if (o.met) 24 else 15;
        if (o.depth >= limit or !(part.from < middle and middle < part.to)) return sink.lineTo(end.at);
        o.depth += 1;
        defer o.depth -= 1;
        try o.cover(.{ .from = part.from, .to = middle, .start = start });
        try o.cover(.{ .from = middle, .to = part.to, .end = end });
    }

    fn ray(o: *const Offset, t: f32) Ray {
        const p = o.curve;
        var v = tangent(p, t);
        if (v[0] == 0 and v[1] == 0) v = sub(p[p.len - 1], p[0]);
        v = withLength(v, o.s.radius) orelse .{ o.s.radius, 0 };
        const at = evaluate(p, t);
        const flip: f32 = if (o.side == .outer) 1 else -1;
        return .{ .at = .{ at[0] + flip * v[1], at[1] - flip * v[0] }, .direction = v };
    }

    /// Finds the control point where the tangents at both ends cross.
    fn meet(o: *const Offset, start: Ray, end: Ray) Verdict {
        const denominator = cross(start.direction, end.direction);
        if (denominator == 0 or !std.math.isFinite(denominator)) return .line;
        const between = sub(start.at, end.at);
        const a = cross(end.direction, between);
        const b = cross(start.direction, between);
        if ((a >= 0) == (b >= 0)) {
            const off = @max(toTangent(start.at, end), toTangent(end.at, start));
            return if (off <= o.s.tolerance * o.s.tolerance) .line else .split;
        }
        const t = a / denominator;
        if (!(t > t - 1)) return .line;
        return .{ .quad = add(start.at, times(start.direction, t)) };
    }

    fn closeEnough(o: *const Offset, quad: [3]Point, middle: f32) bool {
        const tolerance = o.s.tolerance;
        const exact = o.ray(middle).at;
        if (distance2(exact, evaluate(&quad, 0.5)) <= tolerance * tolerance) return !sharp(quad);
        for (0..2) |i| {
            if (exact[i] + tolerance < @min(quad[0][i], quad[1][i], quad[2][i])) return false;
            if (exact[i] - tolerance > @max(quad[0][i], quad[1][i], quad[2][i])) return false;
        }
        // Compare along the line from the curve through the exact point.
        const across = sub(evaluate(o.curve, middle), exact);
        var r: [3]f32 = undefined;
        for (&r, quad) |*v, q| v.* = cross(across, sub(q, exact));
        var roots: [2]f32 = undefined;
        if (EdgeClipper.unitRoots(r[2] + (r[0] - 2 * r[1]), 2 * (r[1] - r[0]), r[0], &roots) != 1) return false;
        const allowed = tolerance * (1 - @abs(roots[0] - 0.5) * 2);
        return distance2(exact, evaluate(&quad, roots[0])) <= allowed * allowed and !sharp(quad);
    }

    fn sharp(quad: [3]Point) bool {
        return dot(sub(quad[1], quad[0]), sub(quad[1], quad[2])) > 0;
    }
};

fn add(a: Point, b: Point) Point {
    return .{ a[0] + b[0], a[1] + b[1] };
}

fn sub(a: Point, b: Point) Point {
    return .{ a[0] - b[0], a[1] - b[1] };
}

fn times(a: Point, k: f32) Point {
    return .{ a[0] * k, a[1] * k };
}

fn dot(a: Point, b: Point) f32 {
    return a[0] * b[0] + a[1] * b[1];
}

fn cross(a: Point, b: Point) f32 {
    return a[0] * b[1] - a[1] * b[0];
}

fn distance2(a: Point, b: Point) f32 {
    const v = sub(a, b);
    return dot(v, v);
}

fn withLength(v: Point, length: f32) ?Point {
    const x: f64 = v[0];
    const y: f64 = v[1];
    const k = length / @sqrt(x * x + y * y);
    const result: Point = .{ @floatCast(x * k), @floatCast(y * k) };
    if (!std.math.isFinite(result[0]) or !std.math.isFinite(result[1])) return null;
    return if (result[0] == 0 and result[1] == 0) null else result;
}

/// Squared distance to the line between two points, or to `a` when beside it.
fn toSegment(p: Point, a: Point, b: Point) f32 {
    const v = sub(b, a);
    const t = dot(v, sub(p, a)) / dot(v, v);
    if (!(t >= 0 and t <= 1)) return distance2(p, a);
    return distance2(p, add(times(a, 1 - t), times(b, t)));
}

fn toTangent(p: Point, ray: Offset.Ray) f32 {
    const t = dot(ray.direction, sub(p, ray.at)) / dot(ray.direction, ray.direction);
    if (!(t >= 0 and t <= 1)) return distance2(p, ray.at);
    return distance2(p, add(ray.at, times(ray.direction, t)));
}

/// Whether all points lie nearly on a line.
fn straight(p: []const Point) bool {
    var ends: [2]usize = .{ 0, 1 };
    var size: f32 = -1;
    for (p, 0..) |a, i| for (p[i + 1 ..], i + 1..) |b, j| {
        const v = sub(b, a);
        const extent = @max(@abs(v[0]), @abs(v[1]));
        if (extent > size) {
            size = extent;
            ends = .{ i, j };
        }
    };
    const slop = size * size * @as(f32, if (p.len == 3) 0.000005 else 0.00001);
    for (p, 0..) |q, i| {
        if (i == ends[0] or i == ends[1]) continue;
        if (!(toSegment(q, p[ends[0]], p[ends[1]]) <= slop)) return false;
    }
    return true;
}

/// Where a straight curve reverses, in order.
fn turnsOf(p: []const Point, out: *[3]f32) []const f32 {
    const v = sub(p[p.len - 1], p[0]);
    const axis: usize = if (@abs(v[0]) > @abs(v[1])) 0 else 1;
    var roots: [2]f32 = undefined;
    const n = if (p.len == 3)
        EdgeClipper.unitRoots(0, p[2][axis] - 2 * p[1][axis] + p[0][axis], p[1][axis] - p[0][axis], &roots)
    else
        EdgeClipper.unitRoots(
            p[3][axis] - p[0][axis] + 3 * (p[1][axis] - p[2][axis]),
            2 * (p[0][axis] - 2 * p[1][axis] + p[2][axis]),
            p[1][axis] - p[0][axis],
            &roots,
        );
    @memcpy(out[0..n], roots[0..n]);
    return out[0..n];
}

fn inflectionsOf(p: []const Point, out: *[2]f32) usize {
    const a = sub(p[1], p[0]);
    var b: Point = undefined;
    var c: Point = undefined;
    for (0..2) |i| {
        b[i] = p[2][i] - 2 * p[1][i] + p[0][i];
        c[i] = p[3][i] + 3 * (p[1][i] - p[2][i]) - p[0][i];
    }
    return EdgeClipper.unitRoots(cross(b, c), cross(a, c), cross(a, b), out);
}

fn evaluate(p: []const Point, t: f32) Point {
    var out: Point = undefined;
    for (&out, 0..) |*v, i| {
        if (p.len == 3) {
            const a = p[2][i] - 2 * p[1][i] + p[0][i];
            const b = 2 * (p[1][i] - p[0][i]);
            v.* = (a * t + b) * t + p[0][i];
        } else {
            const a = p[3][i] + 3 * (p[1][i] - p[2][i]) - p[0][i];
            const b = 3 * (p[2][i] - 2 * p[1][i] + p[0][i]);
            const c = 3 * (p[1][i] - p[0][i]);
            v.* = ((a * t + b) * t + c) * t + p[0][i];
        }
    }
    return out;
}

/// Its length has no meaning.
fn tangent(p: []const Point, t: f32) Point {
    const n = p.len;
    if (t == 0 and std.meta.eql(p[0], p[1])) return sub(p[2], p[0]);
    if (t == 1 and std.meta.eql(p[n - 2], p[n - 1])) return sub(p[n - 1], p[n - 3]);
    var out: Point = undefined;
    for (&out, 0..) |*v, i| {
        const c = p[1][i] - p[0][i];
        if (n == 3) {
            v.* = (p[2][i] - p[1][i] - c) * t + c;
        } else {
            const a = p[3][i] + 3 * (p[1][i] - p[2][i]) - p[0][i];
            const b = 2 * (p[2][i] - 2 * p[1][i] + p[0][i]);
            v.* = (a * t + b) * t + c;
        }
    }
    return out;
}

test "strokes" {
    const gpa = std.testing.allocator;
    var square: Path = .{ .gpa = gpa };
    defer square.deinit();
    try square.roundedRect(10, 10, 20, 20, @splat(0));
    var p: Path = .{ .gpa = gpa };
    defer p.deinit();
    try stroke(&p, &square, 4);
    try expectExtent(&p, 8, 22);

    // Curves stay at an even distance.
    var circle: Path = .{ .gpa = gpa };
    defer circle.deinit();
    try circle.moveTo(.{ 30, 20 });
    const k = 5.5228475;
    try circle.cubicTo(.{ 30, 20 + k }, .{ 20 + k, 30 }, .{ 20, 30 });
    try circle.cubicTo(.{ 20 - k, 30 }, .{ 10, 20 + k }, .{ 10, 20 });
    try circle.cubicTo(.{ 10, 20 - k }, .{ 20 - k, 10 }, .{ 20, 10 });
    try circle.cubicTo(.{ 20 + k, 10 }, .{ 30, 20 - k }, .{ 30, 20 });
    try circle.close();
    p.clear();
    try stroke(&p, &circle, 4);
    try expectExtent(&p, 8, 32);
    var it = p.iterator();
    while (it.next()) |segment| if (segment == .quad) {
        const at = evaluate(&segment.quad, 0.5);
        const r = std.math.hypot(at[0] - 20, at[1] - 20);
        try std.testing.expect(@min(@abs(r - 8), @abs(r - 12)) < 0.26);
    };
}

test "strokes of random paths" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    for (0..500) |_| {
        var source: Path = .{ .gpa = gpa };
        defer source.deinit();
        for (0..random.uintLessThan(usize, 12)) |_| {
            var p: [3]Point = undefined;
            // Few different values, to get degenerate cases.
            for (&p) |*q| q.* = .{ @floatFromInt(random.uintLessThan(u8, 4)), @floatFromInt(random.uintLessThan(u8, 4)) };
            switch (random.uintLessThan(u8, 5)) {
                0 => try source.moveTo(p[0]),
                1 => try source.lineTo(p[0]),
                2 => try source.quadTo(p[0], p[1]),
                3 => try source.cubicTo(p[0], p[1], p[2]),
                else => try source.close(),
            }
        }
        var out: Path = .{ .gpa = gpa };
        defer out.deinit();
        try stroke(&out, &source, 2);
        for (out.points.items) |q| for (q) |v| try std.testing.expect(std.math.isFinite(v));
    }
}

fn expectExtent(p: *const Path, low: f32, high: f32) !void {
    var min: f32 = 100;
    var max: f32 = 0;
    for (p.points.items) |q| {
        min = @min(min, q[0], q[1]);
        max = @max(max, q[0], q[1]);
    }
    try std.testing.expectApproxEqAbs(low, min, 0.01);
    try std.testing.expectApproxEqAbs(high, max, 0.01);
}
