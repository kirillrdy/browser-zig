const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = @import("Arena.zig");
const Path = @import("Path.zig");

const Rasterizer = @This();

pub const Mask = struct {
    left: i32 = 0,
    top: i32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    coverage: []const u8 = "",
    paired: []const bool = &.{},

    pub fn at(m: Mask, x: i32, y: i32) u8 {
        const column = x - m.left;
        const row = y - m.top;
        if (column < 0 or row < 0 or column >= m.width or row >= m.height) return 0;
        return m.coverage[@as(usize, @intCast(row)) * m.width + @as(usize, @intCast(column))];
    }

    pub fn deinit(m: Mask, gpa: Allocator) void {
        gpa.free(m.coverage);
        gpa.free(m.paired);
    }
};

pub const Bounds = @import("Canvas.zig").Rect;

const limit = 16000;

pub fn render(gpa: Allocator, path: *const Path, rule: Path.FillRule, clip: Bounds, _: ?Bounds) Allocator.Error!Mask {
    if (path.points.items.len < 2) return .{};
    var min: Path.Point = @splat(std.math.inf(f32));
    var max: Path.Point = @splat(-std.math.inf(f32));
    for (path.points.items) |p| {
        if (!(@abs(p[0]) < limit and @abs(p[1]) < limit)) return .{};
        min[0] = @min(min[0], p[0]);
        min[1] = @min(min[1], p[1]);
        max[0] = @max(max[0], p[0]);
        max[1] = @max(max[1], p[1]);
    }
    const left: i32 = @intFromFloat(@floor(min[0]));
    const top: i32 = @intFromFloat(@floor(min[1]));
    const right: i32 = @intFromFloat(@ceil(max[0]));
    const bottom: i32 = @intFromFloat(@ceil(max[1]));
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
    const mask: Mask = .{ .left = out.left, .top = out.top, .width = @intCast(width), .height = @intCast(height), .coverage = coverage };

    if (path.asRect()) |rect| {
        fillRect(coverage, out, rect);
        return mask;
    }

    const stride = width + 1;
    const total_cells = stride * height;
    var stack_deltas: [4096]f32 = undefined;
    var stack_rows: [256][2]u32 = undefined;
    var arena_state: Arena = .init(gpa);
    defer arena_state.deinit();

    const deltas = if (total_cells <= stack_deltas.len)
        stack_deltas[0..total_cells]
    else
        try arena_state.allocator().alloc(f32, total_cells);
    @memset(deltas, 0);

    const row_spans = if (height <= stack_rows.len)
        stack_rows[0..height]
    else
        try arena_state.allocator().alloc([2]u32, height);
    @memset(row_spans, .{ std.math.maxInt(u32), 0 });

    var r: Rasterizer = .{
        .deltas = deltas,
        .row_spans = row_spans,
        .width = width,
        .height = height,
        .stride = stride,
        .ox = @floatFromInt(out.left),
        .oy = @floatFromInt(out.top),
        .wf = @floatFromInt(width),
        .hf = @floatFromInt(height),
    };

    var it = path.iterator();
    while (it.next()) |segment| switch (segment) {
        .line => |pts| r.addLine(pts[0][0], pts[0][1], pts[1][0], pts[1][1]),
        .quad => |pts| r.addQuad(pts),
        .cubic => |pts| r.addCubic(pts),
    };

    r.finish(coverage, rule);
    return mask;
}

deltas: []f32,
row_spans: [][2]u32,
width: usize,
height: usize,
stride: usize,
ox: f32,
oy: f32,
wf: f32,
hf: f32,

inline fn touch(r: *Rasterizer, iy: usize, min_x: usize, max_x: usize) void {
    const span = &r.row_spans[iy];
    const lo: u32 = @intCast(min_x);
    const hi: u32 = @intCast(max_x);
    if (lo < span[0]) span[0] = lo;
    if (hi > span[1]) span[1] = hi;
}

fn addLine(r: *Rasterizer, ax: f32, ay: f32, bx: f32, by: f32) void {
    var x0 = ax - r.ox;
    var y0 = ay - r.oy;
    var x1 = bx - r.ox;
    var y1 = by - r.oy;
    if (y0 == y1) return;

    var dir: f32 = 1.0;
    if (y0 > y1) {
        dir = -1.0;
        std.mem.swap(f32, &x0, &x1);
        std.mem.swap(f32, &y0, &y1);
    }
    if (y1 <= 0.0 or y0 >= r.hf) return;

    const dxdy = (x1 - x0) / (y1 - y0);
    if (y0 < 0.0) {
        x0 += -y0 * dxdy;
        y0 = 0.0;
    }
    if (y1 > r.hf) {
        x1 += (r.hf - y1) * dxdy;
        y1 = r.hf;
    }
    if (y0 >= y1) return;

    const wf = r.wf;
    const width = r.width;
    const stride = r.stride;
    const deltas = r.deltas;

    var iy: usize = @intFromFloat(@floor(y0));
    if (iy >= r.height) return;
    var cur_y = y0;
    var cur_x = x0;

    while (cur_y < y1 and iy < r.height) {
        const next_y = @min(y1, @as(f32, @floatFromInt(iy + 1)));
        const dy = next_y - cur_y;
        const next_x = if (next_y == y1) x1 else cur_x + dy * dxdy;
        const sdy = dy * dir;
        const row = iy * stride;

        var xa = @min(cur_x, next_x);
        var xb = @max(cur_x, next_x);
        if (xb <= 0.0) {
            deltas[row] += sdy;
            r.touch(iy, 0, 1);
        } else if (xa < wf) {
            var sdy_rem = sdy;
            if (xa < 0.0) {
                const left_sdy = sdy * (-xa / (xb - xa));
                deltas[row] += left_sdy;
                r.touch(iy, 0, 1);
                sdy_rem -= left_sdy;
                xa = 0.0;
            }
            if (xb > wf) {
                sdy_rem *= (wf - xa) / (xb - xa);
                xb = wf;
            }
            const ix0 = @min(width - 1, @as(usize, @intFromFloat(@floor(xa))));
            const xb_adj = @max(xa, xb - 1e-6);
            const ix1 = @min(width - 1, @as(usize, @intFromFloat(@floor(xb_adj))));
            if (ix0 == ix1) {
                const fx_mid = (xa + xb) * 0.5 - @as(f32, @floatFromInt(ix0));
                deltas[row + ix0] += sdy_rem * (1.0 - fx_mid);
                deltas[row + ix0 + 1] += sdy_rem * fx_mid;
                r.touch(iy, ix0, ix0 + 2);
            } else {
                const inv_span = sdy_rem / (xb - xa);
                var ix = ix0;
                while (ix <= ix1) : (ix += 1) {
                    const fx: f32 = @floatFromInt(ix);
                    const xl = @max(xa, fx);
                    const xr = @min(xb, fx + 1.0);
                    const sub_sdy = (xr - xl) * inv_span;
                    const fx_mid = (xl + xr) * 0.5 - fx;
                    deltas[row + ix] += sub_sdy * (1.0 - fx_mid);
                    deltas[row + ix + 1] += sub_sdy * fx_mid;
                }
                r.touch(iy, ix0, ix1 + 2);
            }
        }
        cur_y = next_y;
        cur_x = next_x;
        iy += 1;
    }
}

fn addQuad(r: *Rasterizer, pts: [3]Path.Point) void {
    const p0, const p1, const p2 = pts;
    const min_y = @min(p0[1], @min(p1[1], p2[1]));
    const max_y = @max(p0[1], @max(p1[1], p2[1]));
    if (max_y <= r.oy or min_y >= r.oy + r.hf) return;

    const ex = p0[0] - 2.0 * p1[0] + p2[0];
    const ey = p0[1] - 2.0 * p1[1] + p2[1];
    const d2 = ex * ex + ey * ey;
    if (d2 <= 1.0) {
        r.addLine(p0[0], p0[1], p2[0], p2[1]);
        return;
    }
    const n_f = @ceil(@sqrt(@sqrt(d2) * 0.5));
    const n: u32 = @intFromFloat(std.math.clamp(n_f, 2.0, 64.0));
    const dt = 1.0 / @as(f32, @floatFromInt(n));
    const dt2 = dt * dt;
    const ax = ex;
    const ay = ey;
    const bx = 2.0 * (p1[0] - p0[0]);
    const by = 2.0 * (p1[1] - p0[1]);
    var px = p0[0];
    var py = p0[1];
    var dx = bx * dt + ax * dt2;
    var dy = by * dt + ay * dt2;
    const ddx = 2.0 * ax * dt2;
    const ddy = 2.0 * ay * dt2;
    for (0..n - 1) |_| {
        const nx = px + dx;
        const ny = py + dy;
        r.addLine(px, py, nx, ny);
        px = nx;
        py = ny;
        dx += ddx;
        dy += ddy;
    }
    r.addLine(px, py, p2[0], p2[1]);
}

fn addCubic(r: *Rasterizer, pts: [4]Path.Point) void {
    const p0, const p1, const p2, const p3 = pts;
    const min_y = @min(@min(p0[1], p1[1]), @min(p2[1], p3[1]));
    const max_y = @max(@max(p0[1], p1[1]), @max(p2[1], p3[1]));
    if (max_y <= r.oy or min_y >= r.oy + r.hf) return;

    const ax = p0[0] - 2.0 * p1[0] + p2[0];
    const ay = p0[1] - 2.0 * p1[1] + p2[1];
    const bx = p1[0] - 2.0 * p2[0] + p3[0];
    const by = p1[1] - 2.0 * p2[1] + p3[1];
    const m = @max(ax * ax + ay * ay, bx * bx + by * by);
    if (m <= 0.44) {
        r.addLine(p0[0], p0[1], p3[0], p3[1]);
        return;
    }
    const n_f = @ceil(@sqrt(@sqrt(m) * 1.5));
    const n: u32 = @intFromFloat(std.math.clamp(n_f, 2.0, 64.0));
    const dt = 1.0 / @as(f32, @floatFromInt(n));
    const dt2 = dt * dt;
    const dt3 = dt2 * dt;

    const c3x = -p0[0] + 3.0 * (p1[0] - p2[0]) + p3[0];
    const c3y = -p0[1] + 3.0 * (p1[1] - p2[1]) + p3[1];
    const c2x = 3.0 * (p0[0] - 2.0 * p1[0] + p2[0]);
    const c2y = 3.0 * (p0[1] - 2.0 * p1[1] + p2[1]);
    const c1x = 3.0 * (p1[0] - p0[0]);
    const c1y = 3.0 * (p1[1] - p0[1]);

    var px = p0[0];
    var py = p0[1];
    var dx = c1x * dt + c2x * dt2 + c3x * dt3;
    var dy = c1y * dt + c2y * dt2 + c3y * dt3;
    var ddx = 2.0 * c2x * dt2 + 6.0 * c3x * dt3;
    var ddy = 2.0 * c2y * dt2 + 6.0 * c3y * dt3;
    const dddx = 6.0 * c3x * dt3;
    const dddy = 6.0 * c3y * dt3;

    for (0..n - 1) |_| {
        const nx = px + dx;
        const ny = py + dy;
        r.addLine(px, py, nx, ny);
        px = nx;
        py = ny;
        dx += ddx;
        dy += ddy;
        ddx += dddx;
        ddy += dddy;
    }
    r.addLine(px, py, p3[0], p3[1]);
}

inline fn covNonZero(w: f32) u8 {
    const a = @min(@abs(w), 1.0);
    return @intFromFloat(a * 255.0 + 0.5);
}

inline fn covEvenOdd(w: f32) u8 {
    const a = @abs(w);
    const m = a - 2.0 * @floor(a * 0.5);
    const c = @min(if (m > 1.0) 2.0 - m else m, 1.0);
    return @intFromFloat(c * 255.0 + 0.5);
}

fn finish(r: *const Rasterizer, coverage: []u8, rule: Path.FillRule) void {
    const width = r.width;
    const stride = r.stride;
    const deltas = r.deltas;
    const zero8: @Vector(8, f32) = @splat(0.0);
    if (rule == .nonzero) {
        for (0..r.height) |iy| {
            const out_row = coverage[iy * width ..][0..width];
            const span = r.row_spans[iy];
            if (span[0] >= span[1]) {
                @memset(out_row, 0);
                continue;
            }
            const start: usize = span[0];
            const end: usize = @min(width, span[1]);
            if (start > 0) @memset(out_row[0..start], 0);
            const drow = deltas[iy * stride ..];
            var w: f32 = 0.0;
            var x = start;
            while (x < end) {
                if (x + 8 <= end) {
                    const d8: @Vector(8, f32) = drow[x..][0..8].*;
                    if (!@reduce(.Or, d8 != zero8)) {
                        out_row[x..][0..8].* = @splat(covNonZero(w));
                        x += 8;
                        continue;
                    }
                }
                w += drow[x];
                out_row[x] = covNonZero(w);
                x += 1;
            }
            if (end < width) @memset(out_row[end..width], covNonZero(w));
        }
    } else {
        for (0..r.height) |iy| {
            const out_row = coverage[iy * width ..][0..width];
            const span = r.row_spans[iy];
            if (span[0] >= span[1]) {
                @memset(out_row, 0);
                continue;
            }
            const start: usize = span[0];
            const end: usize = @min(width, span[1]);
            if (start > 0) @memset(out_row[0..start], 0);
            const drow = deltas[iy * stride ..];
            var w: f32 = 0.0;
            var x = start;
            while (x < end) {
                if (x + 8 <= end) {
                    const d8: @Vector(8, f32) = drow[x..][0..8].*;
                    if (!@reduce(.Or, d8 != zero8)) {
                        out_row[x..][0..8].* = @splat(covEvenOdd(w));
                        x += 8;
                        continue;
                    }
                }
                w += drow[x];
                out_row[x] = covEvenOdd(w);
                x += 1;
            }
            if (end < width) @memset(out_row[end..width], covEvenOdd(w));
        }
    }
}

fn fillRect(coverage: []u8, out: Bounds, rect: [4]f32) void {
    const width: usize = @intCast(out.right - out.left);
    const height: usize = @intCast(out.bottom - out.top);
    const r0 = rect[0] - @as(f32, @floatFromInt(out.left));
    const r1 = rect[1] - @as(f32, @floatFromInt(out.top));
    const r2 = rect[2] - @as(f32, @floatFromInt(out.left));
    const r3 = rect[3] - @as(f32, @floatFromInt(out.top));
    const wf: f32 = @floatFromInt(width);
    const x0 = std.math.clamp(r0, 0.0, wf);
    const x1 = std.math.clamp(r2, 0.0, wf);
    if (x0 >= x1 or r1 >= r3) {
        @memset(coverage, 0);
        return;
    }

    const full_l: usize = @min(width, @as(usize, @intFromFloat(@ceil(x0))));
    const full_r: usize = @min(width, @as(usize, @intFromFloat(@floor(x1))));
    const first_col: usize = @min(width - 1, @as(usize, @intFromFloat(@floor(x0))));
    const last_col: usize = @min(width - 1, @as(usize, @intFromFloat(@floor(@max(x0, x1 - 1e-6)))));

    for (0..height) |iy| {
        const row = coverage[iy * width ..][0..width];
        const fy: f32 = @floatFromInt(iy);
        const vy = @max(0.0, @min(r3, fy + 1.0) - @max(r1, fy));
        if (vy <= 0.0) {
            @memset(row, 0);
            continue;
        }
        if (first_col > 0) @memset(row[0..first_col], 0);
        if (first_col == last_col) {
            const hx = x1 - x0;
            row[first_col] = @intFromFloat(hx * vy * 255.0 + 0.5);
            if (first_col + 1 < width) @memset(row[first_col + 1 .. width], 0);
        } else {
            if (first_col < full_l) {
                const hx = @as(f32, @floatFromInt(full_l)) - x0;
                row[first_col] = @intFromFloat(hx * vy * 255.0 + 0.5);
            }
            if (full_l < full_r) {
                const solid: u8 = @intFromFloat(vy * 255.0 + 0.5);
                @memset(row[full_l..full_r], solid);
            }
            if (full_r <= last_col and full_r < width) {
                const hx = x1 - @as(f32, @floatFromInt(full_r));
                row[last_col] = @intFromFloat(hx * vy * 255.0 + 0.5);
            }
            if (last_col + 1 < width) @memset(row[last_col + 1 .. width], 0);
        }
    }
}

const everything: Bounds = .{ .left = -limit, .top = -limit, .right = limit, .bottom = limit };

test "coverage equals area" {
    const gpa = std.testing.allocator;
    var p: Path = .{ .gpa = gpa };
    defer p.deinit();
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
