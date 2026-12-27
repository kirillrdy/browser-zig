const std = @import("std");
const lane = @import("lane.zig");
const V = lane.V;
const lanes = lane.count;

const Texture = @This();

pub const max_levels = 14;
pub const Wrap = enum { repeat, clamp, mirror };
pub const Level = union(enum) { bias: V, exact: V };

is_cube: bool = false,
width: u32,
height: u32,
levels: u32 = 1,
smooth: bool = true,
shrink_smooth: bool = true,
mipmap: enum { none, nearest, linear } = .none,
wrap: [2]Wrap = .{ .repeat, .repeat },
faces: [6][max_levels][]const u8 = @splat(@splat("")),

fn wrapped(mode: Wrap, x: i32, size: i32) usize {
    return @intCast(switch (mode) {
        .clamp => std.math.clamp(x, 0, size - 1),
        .repeat => @mod(x, size),
        .mirror => blk: {
            const y = @mod(x, 2 * size);
            break :blk if (y < size) y else 2 * size - 1 - y;
        },
    });
}

pub fn shrunk(size: u32, level: u32) u32 {
    const s = size >> @intCast(level);
    return if (s == 0) 1 else s;
}

fn texel(t: *const Texture, face: usize, level: u32, x: i32, y: i32) @Vector(4, f32) {
    const w: i32 = @intCast(shrunk(t.width, level));
    const h: i32 = @intCast(shrunk(t.height, level));
    const px = wrapped(if (t.is_cube) .clamp else t.wrap[0], x, w);
    const py = wrapped(if (t.is_cube) .clamp else t.wrap[1], y, h);
    const start = (py * @as(usize, @intCast(w)) + px) * 4;
    const data = t.faces[face][level];
    if (start + 4 > data.len) return .{ 0, 0, 0, 1 };
    const raw: @Vector(4, u8) = data[start..][0..4].*;
    return @as(@Vector(4, f32), @floatFromInt(raw)) / @as(@Vector(4, f32), @splat(255));
}

fn at(t: *const Texture, face: usize, level: u32, u: f32, v: f32, smooth: bool) @Vector(4, f32) {
    const w: f32 = @floatFromInt(shrunk(t.width, level));
    const h: f32 = @floatFromInt(shrunk(t.height, level));
    if (!smooth) return t.texel(face, level, lane.toInt(@floor(u * w)), lane.toInt(@floor(v * h)));
    const x = u * w - 0.5;
    const y = v * h - 0.5;
    const ix = lane.toInt(@floor(x));
    const iy = lane.toInt(@floor(y));
    const fx: @Vector(4, f32) = @splat(x - @floor(x));
    const fy: @Vector(4, f32) = @splat(y - @floor(y));
    const top = t.texel(face, level, ix, iy);
    const bottom = t.texel(face, level, ix, iy +| 1);
    const above = top + (t.texel(face, level, ix +| 1, iy) - top) * fx;
    const below = bottom + (t.texel(face, level, ix +| 1, iy +| 1) - bottom) * fx;
    return above + (below - above) * fy;
}

fn cubeFace(x: f32, y: f32, z: f32) struct { usize, f32, f32 } {
    const ax = @abs(x);
    const ay = @abs(y);
    const az = @abs(z);
    const face: usize, const s, const t, const m = if (ax >= ay and ax >= az)
        (if (x >= 0) .{ @as(usize, 0), -z, -y, ax } else .{ @as(usize, 1), z, -y, ax })
    else if (ay >= az)
        (if (y >= 0) .{ @as(usize, 2), x, z, ay } else .{ @as(usize, 3), x, -z, ay })
    else
        (if (z >= 0) .{ @as(usize, 4), x, -y, az } else .{ @as(usize, 5), -x, -y, az });
    if (m == 0) return .{ 0, 0.5, 0.5 };
    return .{ face, (s / m + 1) / 2, (t / m + 1) / 2 };
}

pub fn sample(t: *const Texture, s: V, r: V, q: V, how: Level) [4]V {
    const x: [lanes]f32 = s;
    const y: [lanes]f32 = r;
    const z: [lanes]f32 = q;
    var u: [lanes]f32 = x;
    var v: [lanes]f32 = y;
    var face: [lanes]usize = @splat(0);
    if (t.is_cube) for (0..lanes) |i| {
        face[i], u[i], v[i] = cubeFace(x[i], y[i], z[i]);
    };
    const offsets: [lanes]f32 = switch (how) {
        .bias => |o| o,
        .exact => |o| o,
    };
    const w: f32 = @floatFromInt(t.width);
    const h: f32 = @floatFromInt(t.height);
    var out: [4][lanes]f32 = undefined;
    for (0..lanes) |i| {
        const level = switch (how) {
            .exact => offsets[i],
            .bias => blk: {
                const base = i & ~@as(usize, 5);
                if (face[base] != face[base + 1] or face[base] != face[base + 4]) break :blk offsets[i];
                const ux = (u[base + 1] - u[base]) * w;
                const vx = (v[base + 1] - v[base]) * h;
                const uy = (u[base + 4] - u[base]) * w;
                const vy = (v[base + 4] - v[base]) * h;
                const reach = @max(ux * ux + vx * vx, uy * uy + vy * vy);
                break :blk (if (reach > 0) 0.5 * @log2(reach) else -100) + offsets[i];
            },
        };
        const color: [4]f32 = if (!(level > 0)) t.at(face[i], 0, u[i], v[i], t.smooth) else switch (t.mipmap) {
            .none => t.at(face[i], 0, u[i], v[i], t.shrink_smooth),
            .nearest => t.at(face[i], @intFromFloat(@min(@round(level), @as(f32, @floatFromInt(t.levels - 1)))), u[i], v[i], t.shrink_smooth),
            .linear => blk: {
                const l = @min(level, @as(f32, @floatFromInt(t.levels - 1)));
                const low: u32 = @intFromFloat(@floor(l));
                const near = t.at(face[i], low, u[i], v[i], t.shrink_smooth);
                const far = t.at(face[i], @min(low + 1, t.levels - 1), u[i], v[i], t.shrink_smooth);
                break :blk near + (far - near) * @as(@Vector(4, f32), @splat(l - @floor(l)));
            },
        };
        for (&out, 0..) |*o, k| o[i] = color[k];
    }
    return .{ out[0], out[1], out[2], out[3] };
}
