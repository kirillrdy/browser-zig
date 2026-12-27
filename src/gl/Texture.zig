const std = @import("std");
const lane = @import("lane.zig");
const V = lane.V;
const lanes = lane.count;
const Color = @Vector(4, f32);

const Texture = @This();

pub const max_levels = 14;
pub const Wrap = enum { repeat, clamp, mirror };
pub const Shape = enum { flat, cube, volume, layers };
pub const Format = enum {
    bytes,
    srgb,
    wide,
    whole,
    depth,

    pub fn size(f: Format) usize {
        return switch (f) {
            .bytes, .srgb, .depth => 4,
            .wide, .whole => 16,
        };
    }
};
pub const Method = enum { bias, exact, gradient, fetch };

pub const Lookup = struct {
    shape: Shape,
    method: Method,
    is_whole: bool = false,
    coordinates: [3]u16,
    reference: ?u16 = null,
    level: u16,
    gradients: [2][3]u16 = @splat(@splat(0)),
    offset: [3]i32 = @splat(0),
};

shape: Shape = .flat,
format: Format = .bytes,
width: u32,
height: u32,
depth: u32 = 1,
levels: u32 = 1,
smooth: bool = true,
shrink_smooth: bool = true,
seamless: bool = false,
mipmap: enum { none, nearest, linear } = .none,
wrap: [3]Wrap = @splat(.repeat),
comparison: u32 = 0,
lowest: f32 = -1000,
highest: f32 = 1000,
faces: [6][max_levels][]const u8 = @splat(@splat("")),

const linear: [256]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var out: [256]f32 = undefined;
    for (&out, 0..) |*o, i| o.* = decode(@as(f32, @floatFromInt(i)) / 255);
    break :blk out;
};

pub fn decode(x: f32) f32 {
    return if (x <= 0.04045) x / 12.92 else @floatCast(std.math.pow(f64, (@as(f64, x) + 0.055) / 1.055, 2.4));
}

pub fn encode(x: f32) f32 {
    return if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
}

pub fn load(format: Format, data: []const u8, index: usize) Color {
    const start = index * format.size();
    if (start + format.size() > data.len) return .{ 0, 0, 0, 1 };
    switch (format) {
        .bytes => {
            const raw: @Vector(4, u8) = data[start..][0..4].*;
            return @as(Color, @floatFromInt(raw)) / @as(Color, @splat(255));
        },
        .srgb => {
            const p = data[start..][0..4];
            return .{ linear[p[0]], linear[p[1]], linear[p[2]], @as(f32, @floatFromInt(p[3])) / 255 };
        },
        .wide, .whole => return @bitCast(data[start..][0..16].*),
        .depth => return .{ @bitCast(data[start..][0..4].*), 0, 0, 1 },
    }
}

fn wrapped(mode: Wrap, x: i32, size: i32) i32 {
    return switch (mode) {
        .clamp => std.math.clamp(x, 0, size - 1),
        .repeat => @mod(x, size),
        .mirror => blk: {
            const y = @mod(x, 2 * size);
            break :blk if (y < size) y else 2 * size - 1 - y;
        },
    };
}

pub fn shrunk(size: u32, level: u32) u32 {
    const s = size >> @intCast(level);
    return if (s == 0) 1 else s;
}

pub fn depthAt(t: *const Texture, level: u32) u32 {
    return if (t.shape == .volume) shrunk(t.depth, level) else t.depth;
}

fn holds(func: u32, a: f32, b: f32) bool {
    return switch (func & 7) {
        0 => false,
        1 => a < b,
        2 => a == b,
        3 => a <= b,
        4 => a > b,
        5 => a != b,
        6 => a >= b,
        else => true,
    };
}

const Place = struct { face: usize = 0, u: f32, v: f32, w: f32 = 0, reference: ?f32 = null, offset: [3]i32 = @splat(0) };

fn texel(t: *const Texture, p: Place, level: u32, x: i32, y: i32, z: i32) Color {
    const w: i32 = @intCast(shrunk(t.width, level));
    const h: i32 = @intCast(shrunk(t.height, level));
    var face = p.face;
    var px = x;
    var py = y;
    if (t.shape == .cube) {
        if (t.seamless and (x < 0 or y < 0 or x >= w or y >= h)) {
            const s = 2 * (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(w)) - 1;
            const r = 2 * (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(h)) - 1;
            const d: [3]f32 = switch (face) {
                0 => .{ 1, -r, -s },
                1 => .{ -1, -r, s },
                2 => .{ s, 1, r },
                3 => .{ s, -1, -r },
                4 => .{ s, -r, 1 },
                else => .{ -s, -r, -1 },
            };
            face = majorFace(d);
            const u, const v = onFace(face, d);
            px = lane.toInt(@floor(u * @as(f32, @floatFromInt(w))));
            py = lane.toInt(@floor(v * @as(f32, @floatFromInt(h))));
        }
        px = wrapped(.clamp, px, w);
        py = wrapped(.clamp, py, h);
    } else {
        px = wrapped(t.wrap[0], px, w);
        py = wrapped(t.wrap[1], py, h);
    }
    const index = (@as(usize, @intCast(z)) * @as(usize, @intCast(h)) + @as(usize, @intCast(py))) * @as(usize, @intCast(w)) + @as(usize, @intCast(px));
    const color = load(t.format, t.faces[face][level], index);
    if (t.comparison != 0) if (p.reference) |r| return .{ if (holds(t.comparison, r, color[0])) 1 else 0, 0, 0, 1 };
    return color;
}

fn plane(t: *const Texture, p: Place, level: u32, z: i32, smooth: bool) Color {
    const w: f32 = @floatFromInt(shrunk(t.width, level));
    const h: f32 = @floatFromInt(shrunk(t.height, level));
    if (!smooth) return t.texel(p, level, lane.toInt(@floor(p.u * w)) +| p.offset[0], lane.toInt(@floor(p.v * h)) +| p.offset[1], z);
    const x = p.u * w - 0.5;
    const y = p.v * h - 0.5;
    const ix = lane.toInt(@floor(x)) +| p.offset[0];
    const iy = lane.toInt(@floor(y)) +| p.offset[1];
    const fx: Color = @splat(x - @floor(x));
    const fy: Color = @splat(y - @floor(y));
    const top = t.texel(p, level, ix, iy, z);
    const bottom = t.texel(p, level, ix, iy +| 1, z);
    const above = top + (t.texel(p, level, ix +| 1, iy, z) - top) * fx;
    const below = bottom + (t.texel(p, level, ix +| 1, iy +| 1, z) - bottom) * fx;
    return above + (below - above) * fy;
}

fn at(t: *const Texture, p: Place, level: u32, smooth: bool) Color {
    switch (t.shape) {
        .flat, .cube => return t.plane(p, level, 0, smooth),
        .layers => return t.plane(p, level, std.math.clamp(lane.toInt(@floor(p.w + 0.5)), 0, @as(i32, @intCast(t.depth)) - 1), smooth),
        .volume => {
            const n: i32 = @intCast(shrunk(t.depth, level));
            const d: f32 = @floatFromInt(n);
            if (!smooth) return t.plane(p, level, wrapped(t.wrap[2], lane.toInt(@floor(p.w * d)) +| p.offset[2], n), false);
            const z = p.w * d - 0.5;
            const iz = lane.toInt(@floor(z)) +| p.offset[2];
            const near = t.plane(p, level, wrapped(t.wrap[2], iz, n), true);
            const far = t.plane(p, level, wrapped(t.wrap[2], iz +| 1, n), true);
            return near + (far - near) * @as(Color, @splat(z - @floor(z)));
        },
    }
}

fn majorFace(d: [3]f32) usize {
    const x = @abs(d[0]);
    const y = @abs(d[1]);
    const z = @abs(d[2]);
    if (x >= y and x >= z) return if (d[0] >= 0) 0 else 1;
    if (y >= z) return if (d[1] >= 0) 2 else 3;
    return if (d[2] >= 0) 4 else 5;
}

fn onFace(face: usize, d: [3]f32) [2]f32 {
    const x, const y, const z = d;
    const s: f32, const t: f32, const m: f32 = switch (face) {
        0 => .{ -z, -y, x },
        1 => .{ z, -y, -x },
        2 => .{ x, z, y },
        3 => .{ x, -z, -y },
        4 => .{ x, -y, z },
        else => .{ -x, -y, -z },
    };
    if (!(m > 0)) return .{ 0.5, 0.5 };
    return .{ (s / m + 1) / 2, (t / m + 1) / 2 };
}

fn level_of(t: *const Texture, p: Place, near: [3]f32, along: [2][3]f32) f32 {
    const w: f32 = @floatFromInt(t.width);
    const h: f32 = @floatFromInt(t.height);
    const d: f32 = @floatFromInt(t.depth);
    var reach: f32 = 0;
    for (along) |a| {
        const next: [3]f32 = .{ near[0] + a[0], near[1] + a[1], near[2] + a[2] };
        var x: f32 = undefined;
        var y: f32 = undefined;
        var z: f32 = 0;
        if (t.shape == .cube) {
            const from = onFace(p.face, near);
            const to = onFace(p.face, next);
            x = (to[0] - from[0]) * w;
            y = (to[1] - from[1]) * h;
        } else {
            x = a[0] * w;
            y = a[1] * h;
            if (t.shape == .volume) z = a[2] * d;
        }
        reach = @max(reach, x * x + y * y + z * z);
    }
    return if (reach > 0) 0.5 * @log2(reach) else -100;
}

fn fetch(t: *const Texture, l: Lookup, regs: [*]const V, i: usize) Color {
    var at_: [3]i32 = undefined;
    for (&at_, l.coordinates, l.offset) |*o, r, by| o.* = @as(i32, @bitCast(@as([lanes]f32, regs[r])[i])) +| by;
    const level: i32 = @bitCast(@as([lanes]f32, regs[l.level])[i]);
    if (t.shape == .flat) at_[2] = 0;
    if (level < 0 or level >= t.levels) return @splat(0);
    const n: u32 = @intCast(level);
    const w = shrunk(t.width, n);
    const h = shrunk(t.height, n);
    if (at_[0] < 0 or at_[1] < 0 or at_[2] < 0 or at_[0] >= w or at_[1] >= h or at_[2] >= t.depthAt(n)) return @splat(0);
    return load(t.format, t.faces[0][n], (@as(usize, @intCast(at_[2])) * h + @as(usize, @intCast(at_[1]))) * w + @as(usize, @intCast(at_[0])));
}

pub fn sample(t: *const Texture, l: Lookup, regs: [*]const V) [4]V {
    var out: [4][lanes]f32 = undefined;
    if (l.method == .fetch) {
        for (0..lanes) |i| {
            const color: [4]f32 = t.fetch(l, regs, i);
            for (&out, color) |*o, c| o[i] = c;
        }
        return .{ out[0], out[1], out[2], out[3] };
    }
    var where: [3][lanes]f32 = undefined;
    for (&where, l.coordinates) |*w, r| w.* = regs[r];
    if (t.shape == .flat) where[2] = @splat(0);
    const offsets: [lanes]f32 = regs[l.level];
    const references: ?[lanes]f32 = if (l.reference) |r| regs[r] else null;
    const last: f32 = @floatFromInt(t.levels - 1);
    const measures = t.mipmap != .none or t.smooth != t.shrink_smooth;
    var given: [2][3][lanes]f32 = undefined;
    if (l.method == .gradient) for (&given, l.gradients) |*g, from| for (g, from) |*x, r| {
        x.* = regs[r];
    };
    for (0..lanes) |i| {
        const near: [3]f32 = .{ where[0][i], where[1][i], where[2][i] };
        var p: Place = .{ .u = near[0], .v = near[1], .w = near[2], .offset = l.offset };
        if (references) |r| p.reference = std.math.clamp(r[i], 0, 1);
        if (t.shape == .cube) {
            p.face = majorFace(near);
            p.u, p.v = onFace(p.face, near);
        }
        var level: f32 = 0;
        if (measures) {
            level = switch (l.method) {
                .exact => offsets[i],
                .gradient => t.level_of(p, near, .{ .{ given[0][0][i], given[0][1][i], given[0][2][i] }, .{ given[1][0][i], given[1][1][i], given[1][2][i] } }),
                else => blk: {
                    const base = i & ~@as(usize, 5);
                    var along: [2][3]f32 = undefined;
                    for (0..3) |k| {
                        along[0][k] = where[k][base + 1] - where[k][base];
                        along[1][k] = where[k][base + 4] - where[k][base];
                    }
                    var origin = p;
                    const first: [3]f32 = .{ where[0][base], where[1][base], where[2][base] };
                    if (t.shape == .cube) origin.face = majorFace(first);
                    break :blk t.level_of(origin, first, along) + offsets[i];
                },
            };
            level = @min(@max(level, t.lowest), t.highest);
        }
        const color: [4]f32 = if (!(level > 0)) t.at(p, 0, t.smooth) else switch (t.mipmap) {
            .none => t.at(p, 0, t.shrink_smooth),
            .nearest => t.at(p, @intFromFloat(@min(@round(level), last)), t.shrink_smooth),
            .linear => blk: {
                const n = @min(level, last);
                const low: u32 = @intFromFloat(@floor(n));
                const fine = t.at(p, low, t.shrink_smooth);
                if (n == @floor(n)) break :blk fine;
                const coarse = t.at(p, @min(low + 1, t.levels - 1), t.shrink_smooth);
                break :blk fine + (coarse - fine) * @as(Color, @splat(n - @floor(n)));
            },
        };
        for (&out, color) |*o, c| o[i] = c;
    }
    return .{ out[0], out[1], out[2], out[3] };
}
