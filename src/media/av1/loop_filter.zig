//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");
const Frame = @import("Frame.zig");
const Picture = @import("Picture.zig");
const tables = @import("tables.zig");

const V = @Vector(4, i32);
const B = @Vector(4, bool);

fn all(v: i32) V {
    return @splat(v);
}

const Limits = struct { edge: i32, inside: i32, high: i32, flat: i32, max: i32 };

fn limitsOf(level: u8, sharpness: u3, depth: u4) Limits {
    var inside: i32 = level;
    if (sharpness > 0) {
        inside >>= @intCast((@as(u4, sharpness) + 3) >> 2);
        inside = @min(inside, 9 - @as(i32, sharpness));
    }
    inside = @max(inside, 1);
    const scale: u5 = depth - 8;
    return .{
        .edge = (2 * (@as(i32, level) + 2) + inside) << scale,
        .inside = inside << scale,
        .high = @as(i32, level >> 4) << scale,
        .flat = @as(i32, 1) << scale,
        .max = (@as(i32, 1) << depth) - 1,
    };
}

pub const Direction = enum { across, down };

pub fn run(f: *const Frame, comptime direction: Direction, plane: u2, from: usize, to: usize) void {
    const half_x: u1 = if (plane > 0) f.sequence.half_x else 0;
    const half_y: u1 = if (plane > 0) f.sequence.half_y else 0;
    const columns = (f.picture.width + 3) / 4 + half_x >> half_x;
    const rows = @min((f.picture.height + 3) / 4, to) + half_y >> half_y;
    const sizes = if (plane == 0) f.luma_sizes else f.chroma_sizes;
    const levels = if (plane == 0) f.luma_levels else f.chroma_levels;
    const which: usize = if (plane == 0) @backingInt(direction) else plane - 1;
    if (plane > 0 and f.header.levels[@as(usize, plane) + 1] == 0) return;
    const p = &f.picture.planes[plane];
    const back = if (direction == .across) 1 else f.stride;
    for (from >> half_y..rows) |y| {
        if (direction == .down and y == 0) continue;
        for (0..columns) |x| {
            if (direction == .across and x == 0) continue;
            const at = y * f.stride + x;
            const own = &tables.tx_sizes[sizes[at]];
            const other = &tables.tx_sizes[sizes[at - back]];
            const span = if (direction == .across) own.w else own.h;
            if ((if (direction == .across) x else y) & (span - 1) != 0) continue;
            const level = if (levels[at][which] != 0) levels[at][which] else levels[at - back][which];
            if (level == 0) continue;
            const size = if (direction == .across) @min(own.log_w, other.log_w) else @min(own.log_h, other.log_h);
            const limits = limitsOf(level, f.header.sharpness, f.sequence.depth);
            const pixels = p.at(x * 4, y * 4);
            if (plane == 0) switch (size) {
                0 => filter(2, 4, direction, pixels, p.stride, limits),
                1 => filter(4, 8, direction, pixels, p.stride, limits),
                else => filter(7, 16, direction, pixels, p.stride, limits),
            } else if (size == 0) filter(2, 4, direction, pixels, p.stride, limits) else filter(3, 6, direction, pixels, p.stride, limits);
        }
    }
}

inline fn load(comptime reach: usize, comptime direction: Direction, pixels: [*]u16, stride: usize) [2 * reach]V {
    var t: [2 * reach]V = undefined;
    if (direction == .down) {
        const top = pixels - reach * stride;
        inline for (0..2 * reach) |i| t[i] = @as(@Vector(4, u16), (top + i * stride)[0..4].*);
    } else {
        const lanes = 2 * reach;
        var rows: [4]@Vector(lanes, u16) = undefined;
        inline for (0..4) |y| rows[y] = (pixels + y * stride - reach)[0..lanes].*;
        inline for (0..lanes) |i| t[i] = .{ rows[0][i], rows[1][i], rows[2][i], rows[3][i] };
    }
    return t;
}

inline fn store(comptime reach: usize, comptime changed: usize, comptime direction: Direction, pixels: [*]u16, stride: usize, t: *const [2 * reach]V) void {
    if (direction == .down) {
        inline for (reach - changed..reach + changed) |i| {
            (pixels + i * stride - reach * stride)[0..4].* = @as(@Vector(4, u16), @intCast(t[i]));
        }
        return;
    }
    var rows: [4][2 * changed]u16 = undefined;
    inline for (0..2 * changed) |i| {
        const column: [4]u16 = @as(@Vector(4, u16), @intCast(t[reach - changed + i]));
        inline for (0..4) |y| rows[y][i] = column[y];
    }
    inline for (0..4) |y| (pixels + y * stride - changed)[0 .. 2 * changed].* = rows[y];
}

inline fn near(a: V, b: V, limit: i32) B {
    return @abs(a -% b) <= @as(@Vector(4, u32), @splat(@intCast(limit)));
}

inline fn both(a: B, b: B) B {
    return @select(bool, a, b, @as(B, @splat(false)));
}

fn filter(comptime reach: usize, comptime width: usize, comptime direction: Direction, pixels: [*]u16, stride: usize, l: Limits) void {
    const t = load(reach, direction, pixels, stride);
    const p1 = t[reach - 2];
    const p0 = t[reach - 1];
    const q0 = t[reach];
    const q1 = t[reach + 1];
    const across: V = @intCast(@abs(p0 -% q0) *% @as(@Vector(4, u32), @splat(2)) +% (@abs(p1 -% q1) >> @splat(1)));
    const checked = @min(reach, 4);
    var active: B = across <= all(l.edge);
    inline for (0..checked - 1) |i| {
        active = both(active, both(near(t[reach - 2 - i], t[reach - 1 - i], l.inside), near(t[reach + 1 + i], t[reach + i], l.inside)));
    }
    if (!@reduce(.Or, active)) return;

    var out = t;
    const narrow = narrowed(p1, p0, q0, q1, l);
    out[reach - 2 ..][0..4].* = narrow;
    const changed = if (width >= 8) 3 else 2;
    if (width >= 6) {
        var flat: B = @splat(true);
        inline for (1..checked) |i| {
            flat = both(flat, both(near(t[reach - 1 - i], p0, l.flat), near(t[reach + i], q0, l.flat)));
        }
        if (@reduce(.Or, both(active, flat))) {
            var wider = out;
            if (width == 6) smoothChroma(&wider, &t) else smooth(4, 3, reach, &wider, &t);
            inline for (&out, wider) |*o, w| o.* = @select(i32, flat, w, o.*);
        }
        if (width == 16) {
            var far = flat;
            inline for (4..7) |i| far = both(far, both(near(t[reach - 1 - i], p0, l.flat), near(t[reach + i], q0, l.flat)));
            if (@reduce(.Or, both(active, far))) {
                var widest = out;
                smooth(7, 6, reach, &widest, &t);
                inline for (&out, widest) |*o, w| o.* = @select(i32, far, w, o.*);
                inline for (&out, t) |*o, old| o.* = @select(i32, active, o.*, old);
                return store(reach, 6, direction, pixels, stride, &out);
            }
        }
    }
    inline for (&out, t) |*o, old| o.* = @select(i32, active, o.*, old);
    store(reach, changed, direction, pixels, stride, &out);
}

inline fn clamp(v: V, low: i32, high: i32) V {
    return @min(@max(v, all(low)), all(high));
}

inline fn narrowed(p1: V, p0: V, q0: V, q1: V, l: Limits) [4]V {
    const top = 128 * l.flat - 1;
    const low = -128 * l.flat;
    const is_high = @select(bool, near(p1, p0, l.high), near(q1, q0, l.high), @as(B, @splat(false))) == @as(B, @splat(false));
    const outer = @select(i32, is_high, clamp(p1 -% q1, low, top), all(0));
    const f = clamp((q0 -% p0) *% all(3) +% outer, low, top);
    const f1 = @min(f +% all(4), all(top)) >> @splat(3);
    const f2 = @min(f +% all(3), all(top)) >> @splat(3);
    const side = @select(i32, is_high, all(0), (f1 +% all(1)) >> @splat(1));
    return .{
        clamp(p1 +% side, 0, l.max),
        clamp(p0 +% f2, 0, l.max),
        clamp(q0 -% f1, 0, l.max),
        clamp(q1 -% side, 0, l.max),
    };
}

inline fn smooth(comptime radius: usize, comptime changed: usize, comptime reach: usize, out: *[2 * reach]V, t: *const [2 * reach]V) void {
    const window: usize = if (radius == 4) 3 else 6;
    const shift = if (radius == 4) 3 else 4;
    const first = reach - radius;
    const last = reach + radius - 1;
    inline for (0..2 * changed) |k| {
        const i = reach - changed + k;
        var sum = all(1 << (shift - 1)) +% t[i];
        if (radius == 7) {
            sum +%= t[i - 1] +% t[i + 1];
        }
        inline for (0..2 * window + 1) |j| {
            const at = @min(@max(i + j, window + first) - window, last);
            sum +%= t[at];
        }
        out[i] = sum >> @splat(shift);
    }
}

inline fn smoothChroma(out: *[6]V, t: *const [6]V) void {
    const p2, const p1, const p0, const q0, const q1, const q2 = t.*;
    const two = all(2);
    const four = all(4);
    out[1] = (p2 *% all(3) +% p1 *% two +% p0 *% two +% q0 +% four) >> @splat(3);
    out[2] = (p2 +% p1 *% two +% p0 *% two +% q0 *% two +% q1 +% four) >> @splat(3);
    out[3] = (p1 +% p0 *% two +% q0 *% two +% q1 *% two +% q2 +% four) >> @splat(3);
    out[4] = (p0 +% q0 *% two +% q1 *% two +% q2 *% all(3) +% four) >> @splat(3);
}
