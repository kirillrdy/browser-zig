//! Follows libwebp. Copyright 2010 Google Inc. All Rights Reserved.
//! Use of this source code is governed by a BSD-style license, https://chromium.googlesource.com/webm/libwebp/+/main/COPYING.

const std = @import("std");

pub const Mode = enum(u8) { mean, motion, vertical, horizontal, down_right, vertical_right, down_left, vertical_left, horizontal_down, horizontal_up };

pub const Plane = enum {
    y,
    u,
    v,

    fn size(p: Plane) usize {
        return if (p == .y) 16 else 8;
    }
};

pub const stride = 32;

pub const Work = struct {
    pixels: [stride * 26]u8 align(32),

    pub fn offset(plane: Plane) usize {
        return switch (plane) {
            .y => stride + 8,
            .u => stride * 18 + 8,
            .v => stride * 18 + 24,
        };
    }

    pub fn init(is_first: bool) Work {
        var w: Work = .{ .pixels = @splat(0) };
        inline for (.{ Plane.y, Plane.u, Plane.v }) |plane| {
            const at = offset(plane);
            for (0..plane.size()) |i| w.pixels[at + i * stride - 1] = 129;
            if (is_first) {
                @memset(w.pixels[at - stride - 1 ..][0 .. plane.size() + if (plane == .y) 5 else 1], 127);
            } else w.pixels[at - stride - 1] = 129;
        }
        return w;
    }

    pub fn advance(w: *Work) void {
        inline for (.{ Plane.y, Plane.u, Plane.v }) |plane| {
            const at = offset(plane) - stride - 1;
            for (0..plane.size() + 1) |i| w.pixels[at + i * stride] = w.pixels[at + i * stride + plane.size()];
        }
    }

    pub fn top(w: *Work, comptime plane: Plane) *[plane.size()]u8 {
        return w.pixels[offset(plane) - stride ..][0..comptime plane.size()];
    }

    pub fn row(w: *Work, comptime plane: Plane, y: usize) *[plane.size()]u8 {
        return w.pixels[offset(plane) + y * stride ..][0..comptime plane.size()];
    }

    pub fn corner(w: *Work) *[4]u8 {
        return w.cornerAt(0);
    }

    pub fn cornerAt(w: *Work, y: usize) *[4]u8 {
        return w.pixels[offset(.y) + 16 + y * stride - stride ..][0..4];
    }
};

pub fn whole(w: *Work, comptime plane: Plane, mode: Mode, has_left: bool, has_top: bool) void {
    const size = comptime plane.size();
    const at = comptime Work.offset(plane);
    const px = &w.pixels;
    const above: @Vector(size, u8) = w.top(plane).*;
    switch (mode) {
        .motion => {
            const corner: @Vector(size, i16) = @splat(px[at - stride - 1]);
            const slope = @as(@Vector(size, i16), above) - corner;
            for (0..size) |y| {
                const left: @Vector(size, i16) = @splat(px[at + y * stride - 1]);
                w.row(plane, y).* = clip(size, left + slope);
            }
        },
        .vertical => for (0..size) |y| {
            w.row(plane, y).* = above;
        },
        .horizontal => for (0..size) |y| {
            w.row(plane, y).* = @splat(px[at + y * stride - 1]);
        },
        else => {
            var sum: u32 = 0;
            if (has_top) sum += @reduce(.Add, @as(@Vector(size, u32), above));
            if (has_left) for (0..size) |y| {
                sum += px[at + y * stride - 1];
            };
            const count = @as(u32, size) * (@as(u32, @intFromBool(has_top)) + @intFromBool(has_left));
            const mean: u8 = if (count == 0) 0x80 else @intCast((sum + count / 2) / count);
            for (0..size) |y| w.row(plane, y).* = @splat(mean);
        },
    }
}

fn clip(comptime n: usize, v: @Vector(n, i16)) @Vector(n, u8) {
    return @intCast(@max(@as(@Vector(n, i16), @splat(0)), @min(@as(@Vector(n, i16), @splat(255)), v)));
}

fn mix3(a: u8, b: u8, c: u8) u8 {
    return @intCast((@as(u32, a) + 2 * @as(u32, b) + c + 2) >> 2);
}

fn mix2(a: u8, b: u8) u8 {
    return @intCast((@as(u32, a) + b + 1) >> 1);
}

pub fn small(w: *Work, at: usize, mode: Mode) void {
    const px = &w.pixels;
    const t: [8]u8 = px[at - stride ..][0..8].*;
    const x = px[at - stride - 1];
    const l: [4]u8 = .{ px[at - 1], px[at + stride - 1], px[at + 2 * stride - 1], px[at + 3 * stride - 1] };
    switch (mode) {
        .mean => {
            var sum: u32 = 4;
            for (t[0..4], l) |a, b| sum += @as(u32, a) + b;
            fill(w, at, @splat(@splat(@as(u8, @intCast(sum >> 3)))));
        },
        .motion => {
            const slope = @as(@Vector(4, i16), t[0..4].*) - @as(@Vector(4, i16), @splat(x));
            for (l, 0..) |left, y| px[at + y * stride ..][0..4].* = clip(4, slope + @as(@Vector(4, i16), @splat(left)));
        },
        .vertical => fill(w, at, @splat(.{ mix3(x, t[0], t[1]), mix3(t[0], t[1], t[2]), mix3(t[1], t[2], t[3]), mix3(t[2], t[3], t[4]) })),
        .horizontal => fill(w, at, .{ @splat(mix3(x, l[0], l[1])), @splat(mix3(l[0], l[1], l[2])), @splat(mix3(l[1], l[2], l[3])), @splat(mix3(l[2], l[3], l[3])) }),
        .down_right => {
            const d: [7]u8 = .{ mix3(l[1], l[2], l[3]), mix3(l[0], l[1], l[2]), mix3(x, l[0], l[1]), mix3(t[0], x, l[0]), mix3(t[1], t[0], x), mix3(t[2], t[1], t[0]), mix3(t[3], t[2], t[1]) };
            fill(w, at, .{ d[3..7].*, d[2..6].*, d[1..5].*, d[0..4].* });
        },
        .down_left => {
            var d: [7]u8 = undefined;
            for (&d, 0..) |*v, i| v.* = mix3(t[i], t[i + 1], t[@min(7, i + 2)]);
            fill(w, at, .{ d[0..4].*, d[1..5].*, d[2..6].*, d[3..7].* });
        },
        .vertical_right => {
            const a: [4]u8 = .{ mix2(x, t[0]), mix2(t[0], t[1]), mix2(t[1], t[2]), mix2(t[2], t[3]) };
            const b: [4]u8 = .{ mix3(l[0], x, t[0]), mix3(x, t[0], t[1]), mix3(t[0], t[1], t[2]), mix3(t[1], t[2], t[3]) };
            const c = mix3(l[1], l[0], x);
            const d = mix3(l[2], l[1], l[0]);
            fill(w, at, .{ a, b, .{ c, a[0], a[1], a[2] }, .{ d, b[0], b[1], b[2] } });
        },
        .vertical_left => {
            const a: [4]u8 = .{ mix2(t[0], t[1]), mix2(t[1], t[2]), mix2(t[2], t[3]), mix2(t[3], t[4]) };
            const b: [4]u8 = .{ mix3(t[0], t[1], t[2]), mix3(t[1], t[2], t[3]), mix3(t[2], t[3], t[4]), mix3(t[3], t[4], t[5]) };
            fill(w, at, .{ a, b, .{ a[1], a[2], a[3], mix3(t[4], t[5], t[6]) }, .{ b[1], b[2], b[3], mix3(t[5], t[6], t[7]) } });
        },
        .horizontal_up => {
            const a = mix2(l[1], l[2]);
            const b = mix3(l[1], l[2], l[3]);
            const c = mix2(l[2], l[3]);
            const d = mix3(l[2], l[3], l[3]);
            fill(w, at, .{ .{ mix2(l[0], l[1]), mix3(l[0], l[1], l[2]), a, b }, .{ a, b, c, d }, .{ c, d, l[3], l[3] }, @splat(l[3]) });
        },
        .horizontal_down => {
            const a = mix2(l[0], x);
            const b = mix3(l[0], x, t[0]);
            const c = mix2(l[1], l[0]);
            const d = mix3(l[1], l[0], x);
            const e = mix2(l[2], l[1]);
            const f = mix3(l[2], l[1], l[0]);
            fill(w, at, .{ .{ a, b, mix3(x, t[0], t[1]), mix3(t[0], t[1], t[2]) }, .{ c, d, a, b }, .{ e, f, c, d }, .{ mix2(l[3], l[2]), mix3(l[3], l[2], l[1]), e, f } });
        },
    }
}

fn fill(w: *Work, at: usize, rows: [4][4]u8) void {
    for (rows, 0..) |row, y| w.pixels[at + y * stride ..][0..4].* = row;
}

const Row = @Vector(4, i32);

pub fn addMean(w: *Work, at: usize, first: i16) void {
    const mean: Row = @splat((@as(i32, first) + 4) >> 3);
    for (0..4) |y| add(w, at + y * stride, mean);
}

fn add(w: *Work, at: usize, change: Row) void {
    const to = w.pixels[at..][0..4];
    const sum = @as(Row, @as(@Vector(4, u8), to.*)) +% change;
    to.* = @as(@Vector(4, u8), @intCast(@max(@as(Row, @splat(0)), @min(@as(Row, @splat(255)), sum))));
}

fn pass(in: [4]Row, rounding: i32) [4]Row {
    const first = in[0] +% @as(Row, @splat(rounding));
    const a = first +% in[2];
    const b = first -% in[2];
    const c = scale(in[1], 35468) -% scale(in[3], 20091) -% in[3];
    const d = scale(in[1], 20091) +% in[1] +% scale(in[3], 35468);
    return .{ a +% d, b +% c, b -% c, a -% d };
}

fn scale(v: Row, by: i32) Row {
    return (v *% @as(Row, @splat(by))) >> @splat(16);
}

fn transpose(m: [4]Row) [4]Row {
    const a = @shuffle(i32, m[0], m[1], [4]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1) });
    const b = @shuffle(i32, m[0], m[1], [4]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
    const c = @shuffle(i32, m[2], m[3], [4]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1) });
    const d = @shuffle(i32, m[2], m[3], [4]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
    return .{
        @shuffle(i32, a, c, [4]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1) }),
        @shuffle(i32, a, c, [4]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3) }),
        @shuffle(i32, b, d, [4]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1) }),
        @shuffle(i32, b, d, [4]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3) }),
    };
}

pub fn addTransform(w: *Work, at: usize, in: *const [16]i16) void {
    var rows: [4]Row = undefined;
    for (&rows, 0..) |*r, i| r.* = @as(@Vector(4, i16), in[i * 4 ..][0..4].*);
    const out = transpose(pass(transpose(pass(rows, 0)), 4));
    for (out, 0..) |r, y| add(w, at + y * stride, r >> @splat(3));
}
