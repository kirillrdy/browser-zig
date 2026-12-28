const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = @import("Arena.zig");
const Canvas = @import("Canvas.zig");
const Color = @import("css/color.zig").Color;
const Rasterizer = @import("Rasterizer.zig");

const Path = @This();

gpa: Allocator,
verbs: std.ArrayList(Verb) = .empty,
points: std.ArrayList(Point) = .empty,
transform: Transform = .{},
start: Point = .{ 0, 0 },
pen: Point = .{ 0, 0 },
known_convex: bool = false,

pub const Point = [2]f32;

const Verb = enum {
    move,
    line,
    quad,
    cubic,
    close,

    pub fn count(v: Verb) usize {
        return switch (v) {
            .move, .line => 1,
            .quad => 2,
            .cubic => 3,
            .close => 0,
        };
    }
};

pub const Segment = union(enum) { line: [2]Point, quad: [3]Point, cubic: [4]Point };

pub const Iterator = struct {
    path: *const Path,
    verb: usize = 0,
    point: usize = 0,
    start: Point = .{ 0, 0 },
    pen: Point = .{ 0, 0 },

    pub fn next(it: *Iterator) ?Segment {
        while (true) {
            const ended = it.verb >= it.path.verbs.items.len;
            const verb: Verb = if (ended) .close else it.path.verbs.items[it.verb];
            const points = it.path.points.items[it.point..];
            const from = it.pen;
            switch (verb) {
                .move, .close => {
                    if (from[0] != it.start[0] or from[1] != it.start[1]) {
                        it.pen = it.start;
                        return .{ .line = .{ from, it.start } };
                    }
                    if (ended) return null;
                    it.verb += 1;
                    if (verb == .move) {
                        it.start = points[0];
                        it.pen = points[0];
                        it.point += 1;
                    }
                },
                .line => {
                    it.advance(1);
                    return .{ .line = .{ from, points[0] } };
                },
                .quad => {
                    it.advance(2);
                    return .{ .quad = .{ from, points[0], points[1] } };
                },
                .cubic => {
                    it.advance(3);
                    return .{ .cubic = .{ from, points[0], points[1], points[2] } };
                },
            }
        }
    }

    fn advance(it: *Iterator, n: usize) void {
        it.verb += 1;
        it.point += n;
        it.pen = it.path.points.items[it.point - 1];
    }
};
pub const FillRule = enum { nonzero, evenodd };

pub const Transform = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f64 = 0,
    f: f64 = 0,

    pub fn apply(t: Transform, p: Point) Point {
        return .{ t.a * p[0] + t.c * p[1] + @as(f32, @floatCast(t.e)), t.b * p[0] + t.d * p[1] + @as(f32, @floatCast(t.f)) };
    }

    pub fn compose(t: Transform, inner: Transform) Transform {
        return .{
            .a = t.a * inner.a + t.c * inner.b,
            .b = t.b * inner.a + t.d * inner.b,
            .c = t.a * inner.c + t.c * inner.d,
            .d = t.b * inner.c + t.d * inner.d,
            .e = t.a * inner.e + t.c * inner.f + t.e,
            .f = t.b * inner.e + t.d * inner.f + t.f,
        };
    }

    pub fn scale(t: Transform) f32 {
        return @sqrt(@abs(t.a * t.d - t.b * t.c));
    }
};

pub fn deinit(p: *Path) void {
    p.verbs.deinit(p.gpa);
    p.points.deinit(p.gpa);
}

pub fn clear(p: *Path) void {
    p.verbs.clearRetainingCapacity();
    p.points.clearRetainingCapacity();
    p.known_convex = false;
}

pub fn iterator(p: *const Path) Iterator {
    return .{ .path = p };
}

fn emit(p: *Path, verb: Verb, points: []const Point) Allocator.Error!void {
    if (p.verbs.items.len == 0 and verb != .move) try p.moveTo(p.pen);
    try p.verbs.append(p.gpa, verb);
    try p.points.appendSlice(p.gpa, points);
    if (points.len > 0) p.pen = points[points.len - 1];
}

pub fn moveTo(p: *Path, to: Point) Allocator.Error!void {
    try p.emit(.move, &.{to});
    p.start = to;
}

pub fn lineTo(p: *Path, to: Point) Allocator.Error!void {
    try p.emit(.line, &.{to});
}

pub fn quadTo(p: *Path, c: Point, to: Point) Allocator.Error!void {
    try p.emit(.quad, &.{ c, to });
}

pub fn cubicTo(p: *Path, c1: Point, c2: Point, to: Point) Allocator.Error!void {
    try p.emit(.cubic, &.{ c1, c2, to });
}

pub fn signedArea(p: *const Path) f32 {
    var total: f32 = 0;
    var it = p.iterator();
    while (it.next()) |segment| switch (segment) {
        inline else => |points| for (points[0 .. points.len - 1], points[1..]) |a, b| {
            total += a[0] * b[1] - a[1] * b[0];
        },
    };
    return total;
}

pub fn reverse(p: *Path) Allocator.Error!void {
    var out: Path = .{ .gpa = p.gpa, .transform = p.transform, .known_convex = p.known_convex };
    errdefer out.deinit();
    var verb: usize = 0;
    var point: usize = 0;
    while (verb < p.verbs.items.len) {
        const first = verb;
        const start = point;
        verb += 1;
        while (verb < p.verbs.items.len and p.verbs.items[verb] != .move) verb += 1;
        for (p.verbs.items[first..verb]) |v| point += v.count();
        const points = p.points.items[start..point];
        if (points.len == 0) continue;
        try out.moveTo(points[points.len - 1]);
        var at = points.len - 1;
        var i = verb;
        while (i > first + 1) {
            i -= 1;
            const v = p.verbs.items[i];
            const n = v.count();
            if (v == .close or n > at) continue;
            const from = points[at - n .. at];
            switch (v) {
                .line => try out.lineTo(from[0]),
                .quad => try out.quadTo(from[1], from[0]),
                .cubic => try out.cubicTo(from[2], from[1], from[0]),
                .move, .close => {},
            }
            at -= n;
        }
        if (p.verbs.items[verb - 1] == .close) try out.close();
    }
    p.deinit();
    p.* = out;
}

pub fn addPath(p: *Path, other: *const Path) Allocator.Error!void {
    try p.verbs.appendSlice(p.gpa, other.verbs.items);
    try p.points.appendSlice(p.gpa, other.points.items);
    p.start = other.start;
    p.pen = other.pen;
}

pub fn close(p: *Path) Allocator.Error!void {
    if (p.verbs.items.len == 0) return;
    try p.emit(.close, &.{});
    p.pen = p.start;
}

fn quarter(p: *Path, corner: Point, to: Point) Allocator.Error!void {
    try p.conicTo(corner, to, @sqrt(0.5));
}

fn conicTo(p: *Path, corner: Point, to: Point, w: f32) Allocator.Error!void {
    const a = p.transform.apply(p.pen);
    const b = p.transform.apply(corner);
    const c = p.transform.apply(to);
    const k = (w - 1) / (4 * (1 + w));
    const x = k * (a[0] - 2 * b[0] + c[0]);
    const y = k * (a[1] - 2 * b[1] + c[1]);
    var deviation = @sqrt(x * x + y * y);
    var depth: u3 = 0;
    while (depth < 5 and deviation > 0.25) : (depth += 1) deviation /= 4;
    try p.conic(p.pen, corner, to, w, depth);
}

fn conic(p: *Path, a: Point, b: Point, c: Point, w: f32, depth: u3) Allocator.Error!void {
    if (depth == 0) return p.quadTo(b, c);
    const s = 1 / (1 + w);
    const m: Point = .{ (a[0] + 2 * w * b[0] + c[0]) * s / 2, (a[1] + 2 * w * b[1] + c[1]) * s / 2 };
    const half = @sqrt(0.5 + w * 0.5);
    try p.conic(a, .{ (a[0] + w * b[0]) * s, (a[1] + w * b[1]) * s }, m, half, depth - 1);
    try p.conic(m, .{ (w * b[0] + c[0]) * s, (w * b[1] + c[1]) * s }, c, half, depth - 1);
}

pub fn ellipse(p: *Path, center: Point, rx: f32, ry: f32) Allocator.Error!void {
    const x, const y = center;
    p.known_convex = p.verbs.items.len == 0;
    try p.moveTo(.{ x + rx, y });
    try p.quarter(.{ x + rx, y + ry }, .{ x, y + ry });
    try p.quarter(.{ x - rx, y + ry }, .{ x - rx, y });
    try p.quarter(.{ x - rx, y - ry }, .{ x, y - ry });
    try p.quarter(.{ x + rx, y - ry }, .{ x + rx, y });
    try p.close();
}

pub fn asRect(p: *const Path) ?[4]f32 {
    var corners: [5]Point = undefined;
    var n: usize = 0;
    for (p.verbs.items, 0..) |verb, i| switch (verb) {
        .move => if (i != 0) return null,
        .line, .close => {},
        else => return null,
    };
    for (p.points.items) |q| {
        if (n > 0 and std.meta.eql(corners[n - 1], q)) continue;
        if (n == 5) return null;
        corners[n] = q;
        n += 1;
    }
    if (n == 5 and !std.meta.eql(corners[0], corners[4])) return null;
    if (n < 4) return null;
    const a, const b, const c, const d = corners[0..4].*;
    const across = a[1] == b[1] and b[0] == c[0] and c[1] == d[1] and d[0] == a[0];
    const down = a[0] == b[0] and b[1] == c[1] and c[0] == d[0] and d[1] == a[1];
    if (!across and !down) return null;
    return .{ @min(a[0], c[0]), @min(a[1], c[1]), @max(a[0], c[0]), @max(a[1], c[1]) };
}

pub fn isConvex(p: *const Path) bool {
    for (p.verbs.items, 0..) |verb, i| if (verb == .move and i != 0) return false;
    if (p.known_convex) return true;
    const points = p.points.items;
    var first: ?Point = null;
    var last: Point = undefined;
    var turn: f32 = 0;
    var flips: [2]u32 = @splat(0);
    var signs: [2]f32 = @splat(0);
    const n = points.len;
    var from = points[0];
    for (1..n + 2) |i| {
        const to = if (i < n) points[i] else if (i == n) points[0] else blk: {
            const v = first orelse return false;
            break :blk Point{ from[0] + v[0], from[1] + v[1] };
        };
        const v: Point = .{ to[0] - from[0], to[1] - from[1] };
        from = to;
        if (v[0] == 0 and v[1] == 0) continue;
        for (0..2) |k| if (v[k] != 0) {
            if (signs[k] != 0 and (signs[k] < 0) != (v[k] < 0)) flips[k] += 1;
            signs[k] = v[k];
        };
        if (first == null) {
            first = v;
        } else {
            const cross = last[0] * v[1] - last[1] * v[0];
            if (cross == 0) {
                if (last[0] * v[0] + last[1] * v[1] < 0) return false;
            } else {
                if (turn != 0 and (turn < 0) != (cross < 0)) return false;
                turn = cross;
            }
        }
        last = v;
    }
    return turn != 0 and flips[0] <= 3 and flips[1] <= 3;
}

pub fn arcTo(p: *Path, radii: Point, rotation: f32, large: bool, sweep: bool, to: Point) Allocator.Error!void {
    var rx = @abs(radii[0]);
    var ry = @abs(radii[1]);
    const from = p.pen;
    if (rx == 0 or ry == 0) return p.lineTo(to);
    if (from[0] == to[0] and from[1] == to[1]) return;
    const cos = @cos(rotation);
    const sin = @sin(rotation);
    const dx = (from[0] - to[0]) / 2;
    const dy = (from[1] - to[1]) / 2;
    const x1 = cos * dx + sin * dy;
    const y1 = -sin * dx + cos * dy;
    const size = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry);
    if (size > 1) {
        rx *= @sqrt(size);
        ry *= @sqrt(size);
    }
    const denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1;
    var k = @sqrt(@max(0, (rx * rx * ry * ry - denominator) / denominator));
    if (large == sweep) k = -k;
    const cx1 = k * rx * y1 / ry;
    const cy1 = -k * ry * x1 / rx;
    const center: Point = .{ cos * cx1 - sin * cy1 + (from[0] + to[0]) / 2, sin * cx1 + cos * cy1 + (from[1] + to[1]) / 2 };
    const tau = 2 * std.math.pi;
    const first = std.math.atan2((y1 - cy1) / ry, (x1 - cx1) / rx);
    var delta = std.math.atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx) - first;
    if (sweep and delta < 0) delta += tau;
    if (!sweep and delta > 0) delta -= tau;

    const pieces: usize = @intFromFloat(std.math.clamp(@ceil(@abs(delta / (tau / 3.0))), 1, 3));
    const step = delta / @as(f32, @floatFromInt(pieces));
    const handle = @tan(step / 2);
    const weight = @sqrt(0.5 + @cos(step) * 0.5);
    const Ellipse = struct {
        center: Point,
        rx: f32,
        ry: f32,
        cos: f32,
        sin: f32,
        fn at(e: @This(), x: f32, y: f32) Point {
            return .{ e.center[0] + e.cos * e.rx * x - e.sin * e.ry * y, e.center[1] + e.sin * e.rx * x + e.cos * e.ry * y };
        }
    };
    const e: Ellipse = .{ .center = center, .rx = rx, .ry = ry, .cos = cos, .sin = sin };
    for (0..pieces) |i| {
        const angle = first + step * @as(f32, @floatFromInt(i + 1));
        const end = if (i + 1 == pieces) to else e.at(@cos(angle), @sin(angle));
        const corner = e.at(@cos(angle) + handle * @sin(angle), @sin(angle) - handle * @cos(angle));
        try p.conicTo(corner, end, weight);
    }
}

pub fn roundedRect(p: *Path, left: f32, top: f32, right: f32, bottom: f32, radii: [4]f32) Allocator.Error!void {
    var both: [4]Point = undefined;
    for (&both, radii) |*to, r| to.* = .{ r, r };
    return p.ellipticRect(left, top, right, bottom, both);
}

pub fn ellipticRect(p: *Path, left: f32, top: f32, right: f32, bottom: f32, radii: [4]Point) Allocator.Error!void {
    p.known_convex = p.verbs.items.len == 0;
    var shrink: f32 = 1;
    for ([_]struct { f32, f32 }{
        .{ radii[0][0] + radii[1][0], right - left }, .{ radii[2][0] + radii[3][0], right - left },
        .{ radii[0][1] + radii[3][1], bottom - top }, .{ radii[1][1] + radii[2][1], bottom - top },
    }) |side| if (side[0] > side[1]) {
        shrink = @min(shrink, @max(0, side[1]) / side[0]);
    };
    const corners: [4]Point = .{ .{ left, top }, .{ right, top }, .{ right, bottom }, .{ left, bottom } };
    const directions: [4]Point = .{ .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 }, .{ 0, -1 } };
    for (corners, directions, 0..) |corner, after, i| {
        const x = radii[i][0] * shrink;
        const y = radii[i][1] * shrink;
        const round = x > 0 and y > 0;
        const before = directions[(i + 3) % 4];
        const from: Point = if (round) .{ corner[0] - before[0] * x, corner[1] - before[1] * y } else corner;
        if (i == 0) try p.moveTo(from) else try p.lineTo(from);
        if (round) try p.quarter(corner, .{ corner[0] + after[0] * x, corner[1] + after[1] * y });
    }
    try p.close();
}

pub fn spanBetween(p: *const Path, top: f32, bottom: f32) Allocator.Error!?[2]f32 {
    var arena_state: Arena = .init(p.gpa);
    defer arena_state.deinit();
    var span: [2]f32 = .{ std.math.inf(f32), -std.math.inf(f32) };
    for (try p.flatten(arena_state.allocator())) |loop| for (loop.points, 0..) |a, i| {
        const b = loop.points[(i + 1) % loop.points.len];
        const low = @max(top, @min(a[1], b[1]));
        const high = @min(bottom, @max(a[1], b[1]));
        if (low > high or @max(a[1], b[1]) <= top or @min(a[1], b[1]) >= bottom) continue;
        for ([_]f32{ low, high }) |y| {
            const x = if (a[1] == b[1]) a[0] else a[0] + (y - a[1]) * (b[0] - a[0]) / (b[1] - a[1]);
            span = .{ @min(span[0], x), @max(span[1], x) };
        }
        if (a[1] == b[1]) span = .{ @min(span[0], b[0]), @max(span[1], b[0]) };
    };
    return if (span[0] <= span[1]) span else null;
}

const Loop = struct { points: []const Point };

fn flatten(p: *const Path, arena: Allocator) Allocator.Error![]const Loop {
    var loops: std.ArrayList(Loop) = .empty;
    var points: std.ArrayList(Point) = .empty;
    var at: usize = 0;
    for (p.verbs.items) |verb| {
        const from = if (points.items.len > 0) points.items[points.items.len - 1] else Point{ 0, 0 };
        const args = p.points.items[at..];
        switch (verb) {
            .move, .close => {
                const start = if (points.items.len > 0) points.items[0] else from;
                if (points.items.len > 1) {
                    if (verb == .close and std.meta.eql(start, from)) _ = points.pop();
                    try loops.append(arena, .{ .points = try points.toOwnedSlice(arena) });
                } else points.clearRetainingCapacity();
                try points.append(arena, if (verb == .move) args[0] else start);
                if (verb == .move) at += 1;
            },
            .line => {
                if (!std.meta.eql(from, args[0])) try points.append(arena, args[0]);
                at += 1;
            },
            .quad, .cubic => {
                const n: usize = if (verb == .quad) 2 else 3;
                var deviation: f32 = 0;
                for (0..2) |k| for (0..n - 1) |i| {
                    const a = if (i == 0) from[k] else args[i - 1][k];
                    deviation = @max(deviation, @abs(a - 2 * args[i][k] + args[i + 1][k]));
                };
                const steps: usize = @intFromFloat(std.math.clamp(@ceil(@sqrt(deviation * 16)), 1, 256));
                for (1..steps + 1) |s| {
                    const t = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps));
                    const u = 1 - t;
                    var q = args[n - 1];
                    if (s < steps) for (&q, 0..) |*v, k| {
                        v.* = if (n == 2)
                            u * u * from[k] + 2 * u * t * args[0][k] + t * t * args[1][k]
                        else
                            u * u * u * from[k] + 3 * u * u * t * args[0][k] + 3 * u * t * t * args[1][k] + t * t * t * args[2][k];
                    };
                    if (!std.meta.eql(points.items[points.items.len - 1], q)) try points.append(arena, q);
                }
                at += n;
            },
        }
    }
    if (points.items.len > 1) try loops.append(arena, .{ .points = points.items });
    return loops.items;
}

pub fn fill(p: *const Path, canvas: *Canvas, rule: FillRule, color: Color, antialias: bool) Allocator.Error!void {
    if (color.a == 0 or canvas.clip.isEmpty()) return;
    if (!antialias) return p.fillAliased(canvas, rule, color);
    const tiles = canvas.tiles orelse return p.fillTile(canvas, rule, color, .{ 0, 0 }, null);
    const box = p.bounds();
    const saved = canvas.clip;
    const far = 1 << 28;
    const limits: Canvas.Rect = .{
        .left = if (saved.left <= 0) -far else saved.left,
        .top = if (saved.top <= 0) -far else saved.top,
        .right = if (saved.right >= canvas.width) far else saved.right,
        .bottom = if (saved.bottom >= canvas.height) far else saved.bottom,
    };
    if (tiles.around(box)) |tile| if (std.meta.eql(box, box.intersect(limits))) {
        return p.fillTile(canvas, rule, color, .{ tile.drawn.left, tile.drawn.top }, null);
    };
    defer canvas.clip = saved;
    var it = tiles.iterate(box.intersect(saved));
    while (it.next()) |tile| {
        canvas.clip = saved.intersect(tile.shown);
        if (!canvas.clip.isEmpty()) try p.fillTile(canvas, rule, color, .{ tile.drawn.left, tile.drawn.top }, tile.drawn.intersect(limits));
    }
}

fn fillTile(p: *const Path, canvas: *Canvas, rule: FillRule, color: Color, origin: [2]i32, limits: ?Canvas.Rect) Allocator.Error!void {
    const placed = try p.place(origin);
    defer p.gpa.free(placed.points.allocatedSlice());
    const x, const y = origin;
    const mask = try Rasterizer.render(p.gpa, &placed, rule, canvas.clip.moved(-x, -y), if (limits) |l| l.moved(-x, -y) else null);
    defer mask.deinit(p.gpa);
    canvas.drawMask(mask, x, y, color, null);
}

pub fn maskIn(p: *const Path, rule: FillRule, area: Canvas.Rect) Allocator.Error!Rasterizer.Mask {
    const placed = try p.place(.{ area.left, area.top });
    defer p.gpa.free(placed.points.allocatedSlice());
    var mask = try Rasterizer.render(p.gpa, &placed, rule, area.moved(-area.left, -area.top), null);
    mask.left += area.left;
    mask.top += area.top;
    return mask;
}

fn place(p: *const Path, origin: [2]i32) Allocator.Error!Path {
    var t = p.transform;
    t.e -= @floatFromInt(origin[0]);
    t.f -= @floatFromInt(origin[1]);
    const points = try p.gpa.alloc(Point, p.points.items.len);
    for (points, p.points.items) |*to, from| to.* = t.apply(from);
    return .{ .gpa = p.gpa, .verbs = p.verbs, .points = .fromOwnedSlice(points), .known_convex = p.known_convex };
}

pub fn bounds(p: *const Path) Canvas.Rect {
    var min: Point = @splat(1e9);
    var max: Point = @splat(-1e9);
    for (p.points.items) |from| {
        const q = p.transform.apply(from);
        for (0..2) |i| {
            min[i] = @min(min[i], q[i]);
            max[i] = @max(max[i], q[i]);
        }
    }
    return .{
        .left = @intFromFloat(@max(-1e9, @floor(min[0]))),
        .top = @intFromFloat(@max(-1e9, @floor(min[1]))),
        .right = @intFromFloat(@min(1e9, @ceil(max[0]))),
        .bottom = @intFromFloat(@min(1e9, @ceil(max[1]))),
    };
}

fn fillAliased(p: *const Path, canvas: *Canvas, rule: FillRule, color: Color) Allocator.Error!void {
    var arena_state: Arena = .init(p.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const placed = try p.place(.{ 0, 0 });
    defer p.gpa.free(placed.points.allocatedSlice());
    const loops = try placed.flatten(arena);
    const Crossing = struct {
        x: f32,
        winding: i32,
        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.x < b.x;
        }
    };
    var crossings: std.ArrayList(Crossing) = .empty;
    var y = canvas.clip.top;
    while (y < canvas.clip.bottom) : (y += 1) {
        const at = @as(f32, @floatFromInt(y)) + 0.5;
        crossings.clearRetainingCapacity();
        for (loops) |loop| for (loop.points, 0..) |a, i| {
            const b = loop.points[(i + 1) % loop.points.len];
            if ((a[1] <= at) == (b[1] <= at)) continue;
            const x = a[0] + (at - a[1]) * (b[0] - a[0]) / (b[1] - a[1]);
            try crossings.append(arena, .{ .x = x, .winding = if (b[1] > a[1]) 1 else -1 });
        };
        std.sort.pdq(Crossing, crossings.items, {}, Crossing.lessThan);
        var winding: i32 = 0;
        for (crossings.items, 0..) |c, i| {
            winding += c.winding;
            if (if (rule == .evenodd) winding & 1 == 0 else winding == 0) continue;
            canvas.fill(.{
                .left = Canvas.snap(@ceil(c.x - 0.5)),
                .top = y,
                .right = Canvas.snap(@ceil(crossings.items[i + 1].x - 0.5)),
                .bottom = y + 1,
            }, color);
        }
    }
}

test "shape queries" {
    var p: Path = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    try p.roundedRect(1, 2, 5, 9, @splat(0));
    try std.testing.expectEqual([4]f32{ 1, 2, 5, 9 }, p.asRect().?);
    try std.testing.expect(p.isConvex());
    p.clear();
    try p.ellipse(.{ 10, 10 }, 8, 5);
    try std.testing.expect(p.isConvex());
    try std.testing.expectEqual(null, p.asRect());
    try p.ellipse(.{ 10, 10 }, 2, 2);
    try std.testing.expect(!p.isConvex());
}

pub fn contains(p: *const Path, at: Point) Allocator.Error!bool {
    const x: i32 = @intFromFloat(@floor(std.math.clamp(at[0], -15000, 15000)));
    const y: i32 = @intFromFloat(@floor(std.math.clamp(at[1], -15000, 15000)));
    const placed = try p.place(.{ 0, 0 });
    defer p.gpa.free(placed.points.allocatedSlice());
    const mask = try Rasterizer.render(p.gpa, &placed, .nonzero, .{ .left = x, .top = y, .right = x + 1, .bottom = y + 1 }, null);
    defer mask.deinit(p.gpa);
    return mask.width > 0 and mask.coverage[0] >= 128;
}

pub fn shade(p: *const Path, canvas: *Canvas, rule: FillRule, gradient: anytype, alpha: f32) Allocator.Error!void {
    if (canvas.clip.isEmpty()) return;
    const mask = try p.maskWithin(rule, canvas.clip);
    defer mask.deinit(p.gpa);
    shadeMask(canvas, mask, gradient, alpha);
}

pub fn maskWithin(p: *const Path, rule: FillRule, clip: Canvas.Rect) Allocator.Error!Rasterizer.Mask {
    const placed = try p.place(.{ 0, 0 });
    defer p.gpa.free(placed.points.allocatedSlice());
    return Rasterizer.render(p.gpa, &placed, rule, clip, null);
}

pub fn shadeMask(canvas: *Canvas, mask: Rasterizer.Mask, gradient: anytype, alpha: f32) void {
    for (0..mask.height) |row| for (0..mask.width) |column| {
        const coverage = mask.coverage[row * mask.width + column];
        if (coverage == 0) continue;
        const x = mask.left + @as(i32, @intCast(column));
        const y = mask.top + @as(i32, @intCast(row));
        const pixel = gradient.at(@floatFromInt(x), @floatFromInt(y));
        canvas.put(x, y, pixel, @intFromFloat(@round(@as(f32, @floatFromInt(coverage)) * alpha)));
    };
}

test "reversing keeps the shape" {
    const gpa = std.testing.allocator;
    var p: Path = .{ .gpa = gpa };
    defer p.deinit();
    try p.moveTo(.{ 0, 0 });
    try p.lineTo(.{ 10, 0 });
    try p.quadTo(.{ 12, 5 }, .{ 10, 10 });
    try p.cubicTo(.{ 8, 12 }, .{ 2, 12 }, .{ 0, 10 });
    try p.close();
    const area = p.signedArea();
    try std.testing.expect(area > 0);
    try p.reverse();
    try std.testing.expectEqual(-area, p.signedArea());
    try std.testing.expectEqualSlices(Point, &.{ .{ 0, 10 }, .{ 2, 12 }, .{ 8, 12 }, .{ 10, 10 }, .{ 12, 5 }, .{ 10, 0 }, .{ 0, 0 } }, p.points.items);
}
