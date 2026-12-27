//! The fixed point conversion follows libyuv, so colours match Chromium.
//! Copyright 2011 The LibYuv Project Authors. All rights reserved.
//! Use of this source code is governed by a BSD-style license.
const std = @import("std");
const Io = std.Io;
const Picture = @import("../media/av1/Picture.zig");

pub const Color = struct { primaries: u16 = 2, matrix: u16 = 2, is_full: bool = false };

const lanes = 8;
const V = @Vector(lanes, i32);
const F = @Vector(lanes, f32);

const Fixed = struct { gain: i32, bias: i32, ub: i32, ug: i32, vg: i32, vr: i32 };

const Weights = struct { r: f32, b: f32 };

const Matrix = union(enum) {
    fixed: Fixed,
    weighted: Weights,
    identity,
    green_orange,
    lifted,
};

fn matrixOf(c: Color, is_gray: bool, depth: u8) ?Matrix {
    const matrix = if (c.matrix == 12) switch (c.primaries) {
        1, 2 => 1,
        5, 6 => 6,
        9 => 9,
        else => c.matrix,
    } else if (c.matrix == 0 and is_gray) 6 else c.matrix;
    return switch (matrix) {
        0 => .identity,
        1 => .{ .fixed = if (c.is_full) full(119, 12, 30, 101) else limited(18997, 128, 14, 34, 115) },
        2, 5, 6 => .{ .fixed = if (c.is_full) full(113, 22, 46, 90) else limited(18997, 128, 25, 52, 102) },
        4 => .{ .weighted = .{ .r = 0.30, .b = 0.11 } },
        7 => .{ .weighted = .{ .r = 0.212, .b = 0.087 } },
        8 => if (c.is_full) .green_orange else null,
        9 => .{ .fixed = if (c.is_full) full(120, 11, 37, 94) else limited(19003, 128, 12, 42, 107) },
        12 => .{ .weighted = derivedWeights(c.primaries) orelse return null },
        16 => if (c.is_full and depth == 10) .lifted else null,
        else => null,
    };
}

fn full(ub: i32, ug: i32, vg: i32, vr: i32) Fixed {
    return .{ .gain = 16320, .bias = 32, .ub = ub, .ug = ug, .vg = vg, .vr = vr };
}

fn limited(gain: i32, ub: i32, ug: i32, vg: i32, vr: i32) Fixed {
    return .{ .gain = gain, .bias = -1160, .ub = ub, .ug = ug, .vg = vg, .vr = vr };
}

fn derivedWeights(primaries: u16) ?Weights {
    const points: [8]f32 = switch (primaries) {
        4 => .{ 0.67, 0.33, 0.21, 0.71, 0.14, 0.08, 0.310, 0.316 },
        7 => .{ 0.63, 0.34, 0.31, 0.595, 0.155, 0.07, 0.3127, 0.329 },
        8 => .{ 0.681, 0.319, 0.243, 0.692, 0.145, 0.049, 0.310, 0.316 },
        10 => .{ 1, 0, 0, 1, 0, 0, 0.3333, 0.3333 },
        11 => .{ 0.68, 0.32, 0.265, 0.69, 0.15, 0.06, 0.314, 0.351 },
        12 => .{ 0.68, 0.32, 0.265, 0.69, 0.15, 0.06, 0.3127, 0.329 },
        22 => .{ 0.63, 0.34, 0.295, 0.605, 0.155, 0.077, 0.3127, 0.329 },
        else => return null,
    };
    const rx, const ry, const gx, const gy, const bx, const by, const wx, const wy = points;
    const rz = 1 - rx - ry;
    const gz = 1 - gx - gy;
    const bz = 1 - bx - by;
    const wz = 1 - wx - wy;
    const scale = wy * (rx * (gy * bz - by * gz) + gx * (by * rz - ry * bz) + bx * (ry * gz - gy * rz));
    return .{
        .r = ry * (wx * (gy * bz - by * gz) + wy * (bx * gz - gx * bz) + wz * (gx * by - bx * gy)) / scale,
        .b = by * (wx * (ry * gz - gy * rz) + wy * (gx * rz - rx * gz) + wz * (rx * gy - gx * ry)) / scale,
    };
}

pub const Alpha = struct { picture: *const Picture, is_full: bool, is_premultiplied: bool };

const Job = struct {
    picture: *const Picture,
    matrix: Matrix,
    is_full: bool,
    alpha: ?Alpha,
    pixels: []u32,
    excess: u5,
    is_nearest: bool,

    fn run(j: *const Job, from: usize, to: usize) void {
        for (from..to) |y| {
            const out = j.pixels[y * j.picture.width ..][0..j.picture.width];
            switch (j.matrix) {
                .fixed => |f| j.convertFixed(f, out, y),
                else => j.convertExact(out, y),
            }
            if (j.alpha) |a| addAlpha(out, a, y);
        }
    }

    fn sample(j: *const Job, plane: usize, x: usize, y: usize) V {
        return load(j.picture.planes[plane].at(x, y)) >> @splat(j.excess);
    }

    fn chroma(j: *const Job, plane: usize, x: usize, y: usize) V {
        const p = j.picture;
        const c = &p.planes[plane];
        if (p.half_x == 0) return j.sample(plane, x, y);
        if (j.is_nearest) return repeat(c.at(x / 2, y / 2));
        const far_y = if (p.half_y == 0) y else if (y & 1 == 0) (y / 2) -| 1 else @min(y / 2 + 1, c.height - 1);
        const near = blended(c.at(0, y >> p.half_y), x, p.width, j.excess, false);
        const far = blended(c.at(0, far_y), x, p.width, j.excess, false);
        if (p.half_y == 0) return (near +% splat(2)) >> @splat(2);
        return (near *% splat(3) +% far +% splat(8)) >> @splat(4);
    }

    fn exactChroma(j: *const Job, plane: usize, x: usize, y: usize) F {
        const p = j.picture;
        const c = &p.planes[plane];
        if (p.half_x == 0) return @floatFromInt(j.sample(plane, x, y));
        const far_y = if (p.half_y == 0) y else if (y & 1 == 0) (y / 2) -| 1 else @min(y / 2 + 1, c.height - 1);
        const near = blended(c.at(0, y >> p.half_y), x, p.width, 0, true);
        const far = blended(c.at(0, far_y), x, p.width, 0, true);
        return @as(F, @floatFromInt(near *% splat(3) +% far)) / @as(F, @splat(16));
    }

    fn convertFixed(j: *const Job, f: Fixed, out: []u32, y: usize) void {
        const p = j.picture;
        const depth = @as(u5, p.depth) - j.excess;
        var x: usize = 0;
        while (x < p.width) : (x += lanes) {
            const l = j.sample(0, x, y);
            const wide = l << @splat(16 - depth) | l >> @splat(2 * depth - 16);
            const lit = @as(V, @bitCast(@as(@Vector(lanes, u32), @bitCast(wide *% splat(f.gain))) >> @splat(16))) +% splat(f.bias);
            var r = lit;
            var g = lit;
            var b = lit;
            if (p.count == 3) {
                const u = (j.chroma(1, x, y) >> @splat(depth - 8)) -% splat(128);
                const v = (j.chroma(2, x, y) >> @splat(depth - 8)) -% splat(128);
                b +%= u *% splat(f.ub);
                g -%= u *% splat(f.ug) +% v *% splat(f.vg);
                r +%= v *% splat(f.vr);
            }
            put(out, x, clamped(r), clamped(g), clamped(b));
        }
    }

    fn convertExact(j: *const Job, out: []u32, y: usize) void {
        const p = j.picture;
        const scale: f32 = @floatFromInt(@as(u32, 1) << (p.depth - 8));
        const max: f32 = @floatFromInt((@as(u32, 1) << p.depth) - 1);
        const low: f32 = if (j.is_full) 0 else 16 * scale;
        const span = if (j.is_full) max else 219 * scale;
        const chroma_span = if (j.is_full) max else 224 * scale;
        var x: usize = 0;
        while (x < p.width) : (x += lanes) {
            const luma = load(p.planes[0].at(x, y));
            const l = (@as(F, @floatFromInt(luma)) - @as(F, @splat(low))) / @as(F, @splat(span));
            var rgb: [3]F = .{ l, l, l };
            if (p.count == 3) {
                const u = j.exactChroma(1, x, y);
                const v = j.exactChroma(2, x, y);
                const middle: F = @splat(128 * scale);
                const cb = (u - middle) / @as(F, @splat(chroma_span));
                const cr = (v - middle) / @as(F, @splat(chroma_span));
                switch (j.matrix) {
                    .identity => {
                        rgb[2] = (u - @as(F, @splat(low))) / @as(F, @splat(span));
                        rgb[0] = (v - @as(F, @splat(low))) / @as(F, @splat(span));
                    },
                    .green_orange => rgb = .{ l - cb + cr, l + cb, l - cb - cr },
                    .lifted => return j.convertLifted(out, y),
                    .weighted => |w| {
                        const kg = 1 - w.r - w.b;
                        rgb[0] = l + cr * @as(F, @splat(2 * (1 - w.r)));
                        rgb[1] = l - (cr * @as(F, @splat(2 * w.r * (1 - w.r) / kg)) + cb * @as(F, @splat(2 * w.b * (1 - w.b) / kg)));
                        rgb[2] = l + cb * @as(F, @splat(2 * (1 - w.b)));
                    },
                    .fixed => unreachable,
                }
            }
            var bytes: [3]V = undefined;
            for (&bytes, rgb) |*b, c| b.* = @intFromFloat(@min(@max(c, @as(F, @splat(0))), @as(F, @splat(1))) * @as(F, @splat(255)) + @as(F, @splat(0.5)));
            put(out, x, bytes[0], bytes[1], bytes[2]);
        }
    }

    fn convertLifted(j: *const Job, out: []u32, y: usize) void {
        const p = j.picture;
        const middle = splat(@as(i32, 128) << (p.depth - 8));
        var x: usize = 0;
        while (x < p.width) : (x += lanes) {
            const green = j.chroma(1, x, y) -% middle;
            const orange = j.chroma(2, x, y) -% middle;
            const t = load(p.planes[0].at(x, y)) -% (green >> @splat(1));
            const g = limit(t +% green);
            const b = limit(t -% (orange >> @splat(1)));
            put(out, x, limit(b +% orange), g, b);
        }
    }
};

fn splat(v: i32) V {
    return @splat(v);
}

fn load(p: [*]const u16) V {
    return @as(@Vector(lanes, u16), p[0..lanes].*);
}

fn limit(v: V) V {
    return @min(@max(v, splat(0)), splat(255));
}

fn clamped(v: V) V {
    return limit(v >> @splat(6));
}

fn blended(row: [*]const u16, x: usize, width: usize, excess: u5, mixes_last: bool) V {
    var near: [lanes]i32 = undefined;
    var far: [lanes]i32 = undefined;
    if (x > 0 and x + lanes < width) {
        const some: @Vector(lanes / 2 + 2, u16) = (row + x / 2 - 1)[0 .. lanes / 2 + 2].*;
        near = @as(V, @shuffle(u16, some, undefined, [lanes]i32{ 1, 1, 2, 2, 3, 3, 4, 4 }));
        far = @as(V, @shuffle(u16, some, undefined, [lanes]i32{ 0, 2, 1, 3, 2, 4, 3, 5 }));
    } else for (0..lanes) |i| {
        const place = @min(x + i, width - 1);
        const at = place / 2;
        near[i] = row[at];
        far[i] = row[if (place == 0 or (place == width - 1 and !(mixes_last and place & 1 == 0))) at else if (place & 1 == 0) at - 1 else at + 1];
    }
    const shift: @Vector(lanes, u5) = @splat(excess);
    return (@as(V, near) >> shift) *% splat(3) +% (@as(V, far) >> shift);
}

fn put(out: []u32, x: usize, r: V, g: V, b: V) void {
    const pixels: [lanes]u32 = @as(@Vector(lanes, u32), @bitCast(r << @splat(16) | g << @splat(8) | b)) | @as(@Vector(lanes, u32), @splat(0xFF000000));
    const count = @min(lanes, out.len - x);
    @memcpy(out[x..][0..count], pixels[0..count]);
}

fn addAlpha(out: []u32, a: Alpha, y: usize) void {
    const depth: u5 = a.picture.depth;
    const max = (@as(u32, 1) << depth) - 1;
    for (out, a.picture.planes[0].row(y)) |*pixel, sample| {
        var value: u32 = sample;
        if (!a.is_full) {
            const low = @as(u32, 16) << (depth - 8);
            const span = @as(u32, 219) << (depth - 8);
            value = @min(((value -| low) * max + span / 2) / span, max);
        }
        const alpha = (value * 255 + max / 2) / max;
        pixel.* = if (a.is_premultiplied) capped(pixel.*, alpha) else scaled(pixel.*, alpha);
    }
}

fn scaled(pixel: u32, alpha: u32) u32 {
    if (alpha == 255) return pixel;
    var out = alpha << 24;
    inline for (.{ 0, 8, 16 }) |shift| out |= (((pixel >> shift & 255) * alpha + 127) / 255) << shift;
    return out;
}

fn capped(pixel: u32, alpha: u32) u32 {
    var out = alpha << 24;
    inline for (.{ 0, 8, 16 }) |shift| out |= @min(pixel >> shift & 255, alpha) << shift;
    return out;
}

pub fn convert(io: Io, p: *const Picture, color: Color, alpha: ?Alpha, pixels: []u32) error{UnsupportedColor}!void {
    const matrix = matrixOf(color, p.count == 1, p.depth) orelse return error.UnsupportedColor;
    if (matrix == .identity and p.half_x == 1 and p.count == 3) return error.UnsupportedColor;
    const is_nearest = matrix == .fixed and p.depth == 12 and p.half_y == 1 and p.count == 3;
    const is_narrowed = matrix == .fixed and !is_nearest and (p.depth == 12 or p.count == 1);
    const job: Job = .{ .picture = p, .matrix = matrix, .is_full = color.is_full, .alpha = alpha, .pixels = pixels, .excess = if (is_narrowed) p.depth - 8 else 0, .is_nearest = is_nearest };
    var group: Io.Group = .init;
    const step = 64;
    var y: usize = 0;
    while (y < p.height) : (y += step) group.async(io, Job.run, .{ &job, y, @min(y + step, p.height) });
    group.await(io) catch {};
}

fn repeat(row: [*]const u16) V {
    const some: @Vector(lanes / 2, u16) = row[0 .. lanes / 2].*;
    return @as(@Vector(lanes, u16), @shuffle(u16, some, undefined, [lanes]i32{ 0, 0, 1, 1, 2, 2, 3, 3 }));
}
