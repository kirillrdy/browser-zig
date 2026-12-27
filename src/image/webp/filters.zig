//! Follows libwebp. Copyright 2010 Google Inc. All Rights Reserved.
//! Use of this source code is governed by a BSD-style license, https://chromium.googlesource.com/webm/libwebp/+/main/COPYING.

const std = @import("std");

pub const Strength = struct { limit: u8 = 0, inner: u8 = 0, high: u8 = 0 };

const Kind = enum { simple, inner, edge };
const Bytes = @Vector(16, u8);
const Wide = @Vector(16, i16);
const Lines = [8]Bytes;

pub const Place = struct {
    y: []u8,
    u: []u8,
    v: []u8,
    stride: usize,
    column: usize,
    row: usize,

    pub fn smooth(p: Place, s: Strength, has_inner: bool, simple: bool) void {
        if (s.limit == 0) return;
        const at = p.row * 16 * p.stride + p.column * 16;
        if (simple) {
            if (p.column > 0) p.across(.simple, at, s, 4);
            if (has_inner) for ([_]usize{ 4, 8, 12 }) |x| p.across(.simple, at + x, s, 0);
            if (p.row > 0) p.down(.simple, at, s, 4);
            if (has_inner) for ([_]usize{ 4, 8, 12 }) |y| p.down(.simple, at + y * p.stride, s, 0);
            return;
        }
        const chroma = p.row * 8 * (p.stride / 2) + p.column * 8;
        if (p.column > 0) {
            p.across(.edge, at, s, 4);
            p.acrossChroma(.edge, chroma, s, 4);
        }
        if (has_inner) {
            for ([_]usize{ 4, 8, 12 }) |x| p.across(.inner, at + x, s, 0);
            p.acrossChroma(.inner, chroma + 4, s, 0);
        }
        if (p.row > 0) {
            p.down(.edge, at, s, 4);
            p.downChroma(.edge, chroma, s, 4);
        }
        if (has_inner) {
            for ([_]usize{ 4, 8, 12 }) |y| p.down(.inner, at + y * p.stride, s, 0);
            p.downChroma(.inner, chroma + 4 * (p.stride / 2), s, 0);
        }
    }

    fn down(p: Place, comptime kind: Kind, at: usize, s: Strength, extra: u8) void {
        var lines: Lines = undefined;
        const from: usize, const to: usize = if (kind == .simple) .{ 2, 6 } else .{ 0, 8 };
        for (lines[from..to], from..) |*line, i| line.* = p.y[at + i * p.stride - 4 * p.stride ..][0..16].*;
        if (!filter(kind, &lines, s, extra)) return;
        const first: usize, const last: usize = changed(kind);
        for (lines[first..last], first..) |line, i| p.y[at + i * p.stride - 4 * p.stride ..][0..16].* = line;
    }

    fn downChroma(p: Place, comptime kind: Kind, at: usize, s: Strength, extra: u8) void {
        const stride = p.stride / 2;
        var lines: Lines = undefined;
        for (&lines, 0..) |*line, i| line.* = join(p.u[at + i * stride - 4 * stride ..][0..8].*, p.v[at + i * stride - 4 * stride ..][0..8].*);
        if (!filter(kind, &lines, s, extra)) return;
        const first: usize, const last: usize = changed(kind);
        for (lines[first..last], first..) |line, i| {
            const both: [16]u8 = line;
            p.u[at + i * stride - 4 * stride ..][0..8].* = both[0..8].*;
            p.v[at + i * stride - 4 * stride ..][0..8].* = both[8..16].*;
        }
    }

    fn across(p: Place, comptime kind: Kind, at: usize, s: Strength, extra: u8) void {
        var rows: [16]*[8]u8 = undefined;
        for (&rows, 0..) |*r, i| r.* = p.y[at + i * p.stride - 4 ..][0..8];
        turned(kind, &rows, s, extra);
    }

    fn acrossChroma(p: Place, comptime kind: Kind, at: usize, s: Strength, extra: u8) void {
        var rows: [16]*[8]u8 = undefined;
        for (rows[0..8], rows[8..16], 0..) |*u, *v, i| {
            u.* = p.u[at + i * (p.stride / 2) - 4 ..][0..8];
            v.* = p.v[at + i * (p.stride / 2) - 4 ..][0..8];
        }
        turned(kind, &rows, s, extra);
    }
};

fn changed(kind: Kind) struct { usize, usize } {
    return switch (kind) {
        .simple => .{ 3, 5 },
        .inner => .{ 2, 6 },
        .edge => .{ 1, 7 },
    };
}

fn turned(comptime kind: Kind, rows: *const [16]*[8]u8, s: Strength, extra: u8) void {
    var lines: Lines = undefined;
    for (&lines, 0..) |*line, i| line.* = join(rows[i].*, rows[i + 8].*);
    transpose(&lines);
    if (!filter(kind, &lines, s, extra)) return;
    transpose(&lines);
    for (lines, 0..) |line, i| {
        const both: [16]u8 = line;
        rows[i].* = both[0..8].*;
        rows[i + 8].* = both[8..16].*;
    }
}

fn join(a: @Vector(8, u8), b: @Vector(8, u8)) Bytes {
    return @shuffle(u8, a, b, [16]i32{ 0, 1, 2, 3, 4, 5, 6, 7, ~@as(i32, 0), ~@as(i32, 1), ~@as(i32, 2), ~@as(i32, 3), ~@as(i32, 4), ~@as(i32, 5), ~@as(i32, 6), ~@as(i32, 7) });
}

fn transpose(lines: *Lines) void {
    inline for (.{ .{ 4, u8 }, .{ 2, u16 }, .{ 1, u32 } }) |step| {
        const T = step[1];
        const count = 16 / @sizeOf(T);
        var out: Lines = undefined;
        const from: *const [8]@Vector(count, T) = @ptrCast(lines);
        const to: *[8]@Vector(count, T) = @ptrCast(&out);
        const half = count / 4;
        comptime var low: [count]i32 = undefined;
        comptime var high: [count]i32 = undefined;
        comptime for (0..count) |i| {
            const lane = i / (count / 2) * (count / 2);
            const at: i32 = @intCast(lane + i % (count / 2) / 2);
            low[i] = if (i % 2 == 0) at else ~at;
            high[i] = if (i % 2 == 0) at + half else ~(at + half);
        };
        const pairs = switch (step[0]) {
            4 => [4][2]usize{ .{ 0, 1 }, .{ 2, 3 }, .{ 4, 5 }, .{ 6, 7 } },
            2 => [4][2]usize{ .{ 0, 2 }, .{ 1, 3 }, .{ 4, 6 }, .{ 5, 7 } },
            else => [4][2]usize{ .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 } },
        };
        inline for (pairs, 0..) |pair, i| {
            const spot = switch (step[0]) {
                4 => i * 2,
                2 => i / 2 * 4 + i % 2 * 2,
                else => i * 2,
            };
            to[spot] = @shuffle(T, from[pair[0]], from[pair[1]], low);
            to[spot + 1] = @shuffle(T, from[pair[0]], from[pair[1]], high);
        }
        lines.* = out;
    }
}

fn apart(a: Bytes, b: Bytes) Bytes {
    return @max(a, b) - @min(a, b);
}

fn limited(v: Wide, low: i16, high: i16) Wide {
    return @max(@as(Wide, @splat(low)), @min(@as(Wide, @splat(high)), v));
}

fn clip(v: Wide) Bytes {
    return @intCast(limited(v, 0, 255));
}

fn times(v: Wide, by: i16) Wide {
    return v * @as(Wide, @splat(by));
}

fn plus(v: Wide, n: i16) Wide {
    return v + @as(Wide, @splat(n));
}

fn filter(comptime kind: Kind, lines: *Lines, s: Strength, extra: u8) bool {
    const p1 = lines[2];
    const p0 = lines[3];
    const q0 = lines[4];
    const q1 = lines[5];
    const all: @Vector(16, bool) = @splat(true);
    const distance = @as(@Vector(16, u16), apart(p0, q0)) * @as(@Vector(16, u16), @splat(4)) + apart(p1, q1);
    var active = distance <= @as(@Vector(16, u16), @splat(2 * (@as(u16, s.limit) + extra) + 1));
    if (kind != .simple) {
        const limit: Bytes = @splat(s.inner);
        const outer = @max(@max(apart(lines[0], lines[1]), apart(lines[1], p1)), @max(apart(lines[7], lines[6]), apart(lines[6], q1)));
        active = active & (@max(outer, @max(apart(p1, p0), apart(q1, q0))) <= limit);
    }
    if (!@reduce(.Or, active)) return false;
    const steep = if (kind == .simple) all else @max(apart(p1, p0), apart(q1, q0)) > @as(Bytes, @splat(s.high));
    const step = times(@as(Wide, q0) - @as(Wide, p0), 3);
    const tilted = step + limited(@as(Wide, p1) - @as(Wide, q1), -128, 127);

    const sharp = active & steep;
    const from = if (kind == .inner) @select(i16, steep, tilted, step) else tilted;
    const a1 = limited(plus(from, 4) >> @splat(3), -16, 15);
    const a2 = limited(plus(from, 3) >> @splat(3), -16, 15);
    const near = if (kind == .inner) active else sharp;
    lines[3] = @select(u8, near, clip(@as(Wide, p0) + a2), p0);
    lines[4] = @select(u8, near, clip(@as(Wide, q0) - a1), q0);
    if (kind == .simple) return true;
    const gentle = active & !steep;
    if (kind == .inner) {
        const a3 = plus(a1, 1) >> @splat(1);
        lines[2] = @select(u8, gentle, clip(@as(Wide, p1) + a3), p1);
        lines[5] = @select(u8, gentle, clip(@as(Wide, q1) - a3), q1);
        return true;
    }
    const a = limited(tilted, -128, 127);
    inline for (.{ 27, 18, 9 }, .{ 3, 2, 1 }, .{ 4, 5, 6 }, .{ p0, p1, lines[1] }, .{ q0, q1, lines[6] }) |weight, p, q, before, after| {
        const change = plus(times(a, weight), 63) >> @splat(7);
        lines[p] = @select(u8, gentle, clip(@as(Wide, before) + change), lines[p]);
        lines[q] = @select(u8, gentle, clip(@as(Wide, after) - change), lines[q]);
    }
    return true;
}

test transpose {
    var lines: Lines = undefined;
    const flat: *[128]u8 = @ptrCast(&lines);
    for (flat, 0..) |*b, i| b.* = @intCast(i);
    transpose(&lines);
    for (0..8) |y| for (0..8) |x| {
        try std.testing.expectEqual(x * 16 + y, flat[y * 16 + x]);
        try std.testing.expectEqual(x * 16 + y + 8, flat[y * 16 + x + 8]);
    };
}
