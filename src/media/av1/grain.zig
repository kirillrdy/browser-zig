//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Header = @import("Header.zig");
const Picture = @import("Picture.zig");
const Grain = Header.Grain;

const gaussian = @embedFile("gaussian.bin");
const Patch = [73][82]i32;
const Table = [257]i32;

const Random = struct {
    state: u16,

    fn next(r: *Random, bits: u4) u32 {
        const s = r.state;
        const bit = (s ^ s >> 1 ^ s >> 3 ^ s >> 12) & 1;
        r.state = s >> 1 | bit << 15;
        return @as(u32, r.state) >> @intCast(@as(u5, 16) - bits);
    }
};

const Maker = struct {
    g: *const Grain,
    depth: u5,
    half_x: u1,
    half_y: u1,
    low: i32,
    high: i32,
    patches: [3]Patch = undefined,
    tables: [3]Table = undefined,

    fn noise(m: *Maker, plane: usize) void {
        const seeds = [3]u16{ 0, 0xB524, 0x49D8 };
        const shift = 12 - m.depth + m.g.scale_shift;
        var random: Random = .{ .state = m.g.seed ^ seeds[plane] };
        const has_any = m.isNoisy(plane);
        for (m.patches[plane][0..m.height(plane)]) |*row| for (row[0..m.width(plane)]) |*v| {
            v.* = if (has_any) round(std.mem.readInt(i16, gaussian[random.next(11) * 2 ..][0..2], .little), shift) else 0;
        };
    }

    fn isNoisy(m: *const Maker, plane: usize) bool {
        return m.g.counts[plane] > 0 or (plane > 0 and m.g.from_luma);
    }

    fn width(m: *const Maker, plane: usize) usize {
        return if (plane > 0 and m.half_x == 1) 44 else 82;
    }

    fn height(m: *const Maker, plane: usize) usize {
        return if (plane > 0 and m.half_y == 1) 38 else 73;
    }

    fn correlate(m: *Maker, plane: usize) void {
        const lag: usize = m.g.lag;
        const patch = &m.patches[plane];
        const coefficients = &m.g.coefficients[plane];
        for (3..m.height(plane)) |y| for (3..m.width(plane) - 3) |x| {
            var sum: i32 = 0;
            var n: usize = 0;
            for (0..lag + 1) |dy| for (0..2 * lag + 1) |dx| {
                if (dy == lag and dx == lag) break;
                sum += patch[y + dy - lag][x + dx - lag] * coefficients[n];
                n += 1;
            };
            if (plane > 0 and m.g.counts[0] > 0) sum += m.lumaAt(x, y) * coefficients[n];
            patch[y][x] = std.math.clamp(patch[y][x] + round(sum, m.g.coefficient_shift), m.low, m.high);
        };
    }

    fn lumaAt(m: *const Maker, x: usize, y: usize) i32 {
        const left = ((x - 3) << m.half_x) + 3;
        const top = ((y - 3) << m.half_y) + 3;
        var sum: i32 = 0;
        for (0..@as(usize, m.half_y) + 1) |i| for (0..@as(usize, m.half_x) + 1) |j| {
            sum += m.patches[0][top + i][left + j];
        };
        return round(sum, @as(u5, m.half_x) + m.half_y);
    }

    fn scale(m: *Maker, plane: usize) void {
        const source = if (m.g.from_luma) 0 else plane;
        const points = m.g.points[source][0..m.g.counts[source]];
        const table = &m.tables[plane];
        table.* = @splat(0);
        if (points.len == 0) return;
        @memset(table[0..points[0].value], points[0].scaling);
        for (points[0 .. points.len - 1], points[1..]) |a, b| {
            const dx = @as(i32, b.value) - a.value;
            const delta = (@as(i32, b.scaling) - a.scaling) * @divTrunc(65536 + (dx >> 1), dx);
            for (0..@intCast(dx)) |x| table[a.value + x] = a.scaling + ((@as(i32, @intCast(x)) * delta + 32768) >> 16);
        }
        const last = points[points.len - 1];
        @memset(table[last.value..], last.scaling);
    }

    fn strengthAt(m: *const Maker, plane: usize, value: i32) i32 {
        const shift = m.depth - 8;
        const table = &m.tables[plane];
        const x: usize = @intCast(value >> shift);
        if (shift == 0) return table[x];
        const rest = value & ((@as(i32, 1) << shift) - 1);
        return table[x] + round((table[x + 1] - table[x]) * rest, shift);
    }

    fn mix(m: *const Maker, old: i32, new: i32, is_half: bool, at: usize) i32 {
        const weights: [2]i32 = if (is_half) .{ 23, 22 } else if (at == 0) .{ 27, 17 } else .{ 17, 27 };
        return std.math.clamp(round(old * weights[0] + new * weights[1], 5), m.low, m.high);
    }

    fn fillStripe(m: *const Maker, out: []i32, stride: usize, w: usize, number: usize, plane: usize) void {
        const half_x: u1 = if (plane > 0) m.half_x else 0;
        const half_y: u1 = if (plane > 0) m.half_y else 0;
        var random: Random = .{ .state = m.g.seed };
        random.state ^= @as(u16, @truncate((number * 37 + 178) & 255)) << 8;
        random.state ^= @truncate((number * 173 + 105) & 255);
        const overlap = @as(usize, 2) >> half_x;
        var x: usize = 0;
        while (x < (w + 1) / 2) : (x += 16) {
            const value = random.next(8);
            const left = if (half_x == 1) 6 + (value >> 4) else 9 + (value >> 4) * 2;
            const top = if (half_y == 1) 6 + (value & 15) else 9 + (value & 15) * 2;
            const start = x * 2 >> half_x;
            for (0..@as(usize, 34) >> half_y) |i| for (0..@as(usize, 34) >> half_x) |j| {
                const o = &out[i * stride + start + j];
                const g = m.patches[plane][top + i][left + j];
                o.* = if (j < overlap and m.g.overlaps and x > 0) m.mix(o.*, g, half_x == 1, j) else g;
            };
        }
    }
};

fn round(v: i32, shift: u5) i32 {
    return if (shift == 0) v else (v + (@as(i32, 1) << (shift - 1))) >> shift;
}

pub fn apply(gpa: Allocator, p: *const Picture, g: *const Grain, is_identity: bool) Allocator.Error!void {
    const m = try gpa.create(Maker);
    defer gpa.destroy(m);
    const middle = @as(i32, 128) << (p.depth - 8);
    m.* = .{ .g = g, .depth = p.depth, .half_x = p.half_x, .half_y = p.half_y, .low = -middle, .high = middle - 1 };
    for (0..p.count) |plane| {
        m.noise(plane);
        m.correlate(plane);
        m.scale(plane);
    }
    const stride = p.width + 64;
    const memory = try gpa.alloc(i32, stride * 34 * 2);
    defer gpa.free(memory);
    const order = [3]usize{ 1, 2, 0 };
    for (order) |plane| {
        if (plane >= p.count or !m.isNoisy(plane)) continue;
        addPlane(m, p, memory, stride, plane, is_identity);
    }
}

fn addPlane(m: *const Maker, p: *const Picture, memory: []i32, stride: usize, plane: usize, is_identity: bool) void {
    const half_y: u1 = if (plane > 0) p.half_y else 0;
    const out = &p.planes[plane];
    const height = @as(usize, 32) >> half_y;
    const overlap = @as(usize, 2) >> half_y;
    var number: usize = 0;
    while (number * height < out.height) : (number += 1) {
        const now = memory[(number & 1) * stride * 34 ..][0 .. stride * 34];
        const before = memory[(~number & 1) * stride * 34 ..][0 .. stride * 34];
        m.fillStripe(now, stride, p.width, number, plane);
        for (0..@min(height, out.height - number * height)) |i| {
            const line = now[i * stride ..][0..out.width];
            if (i < overlap and number > 0 and m.g.overlaps) {
                for (line, before[(i + height) * stride ..][0..out.width]) |*v, old| v.* = m.mix(old, v.*, half_y == 1, i);
            }
            addRow(m, p, line, plane, number * height + i, is_identity);
        }
    }
}

fn addRow(m: *const Maker, p: *const Picture, noise: []const i32, plane: usize, y: usize, is_identity: bool) void {
    const scale = m.depth - 8;
    const low = if (m.g.clips) @as(i32, 16) << scale else 0;
    const top: i32 = if (!m.g.clips) 256 else if (plane == 0 or is_identity) 235 else 240;
    const high = if (m.g.clips) top << scale else (top << scale) - 1;
    const row = p.planes[plane].row(y);
    const luma = p.planes[0].row(@min(y << if (plane > 0) p.half_y else 0, p.height - 1));
    for (row, noise, 0..) |*o, n, x| {
        const value: i32 = o.*;
        const guide = if (plane == 0) value else guideAt(m, p, luma, value, plane, x);
        o.* = @intCast(std.math.clamp(value + round(m.strengthAt(plane, guide) * n, m.g.scaling_shift), low, high));
    }
}

fn guideAt(m: *const Maker, p: *const Picture, luma: []const u16, value: i32, plane: usize, x: usize) i32 {
    const at = x << p.half_x;
    var average: i32 = luma[at];
    if (p.half_x == 1) average = (average + luma[@min(at + 1, luma.len - 1)] + 1) >> 1;
    if (m.g.from_luma) return average;
    const i = plane - 1;
    const combined = average * m.g.luma_mult[i] + value * m.g.mult[i];
    return std.math.clamp((combined >> 6) + (m.g.offset[i] << (m.depth - 8)), 0, (@as(i32, 256) << (m.depth - 8)) - 1);
}
