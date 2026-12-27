//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");
const tables = @import("tables.zig");
const TxType = tables.TxType;

const cosines = [65]i32{
    4096, 4095, 4091, 4085, 4076, 4065, 4052, 4036, 4017, 3996, 3973, 3948, 3920, 3889, 3857, 3822,
    3784, 3745, 3703, 3659, 3612, 3564, 3513, 3461, 3406, 3349, 3290, 3229, 3166, 3102, 3035, 2967,
    2896, 2824, 2751, 2675, 2598, 2520, 2440, 2359, 2276, 2191, 2106, 2019, 1931, 1842, 1751, 1660,
    1567, 1474, 1380, 1285, 1189, 1092, 995,  897,  799,  700,  601,  501,  401,  301,  201,  101,
    0,
};

fn cosine(angle: i32) i32 {
    const a: usize = @intCast(angle & 255);
    if (a <= 64) return cosines[a];
    if (a <= 128) return -cosines[128 - a];
    if (a <= 192) return -cosines[a - 128];
    return cosines[256 - a];
}

fn reversed(comptime bits: u8, x: usize) i32 {
    var out: i32 = 0;
    for (0..bits) |i| out |= @as(i32, @intCast(x >> i & 1)) << (bits - 1 - i);
    return out;
}

const Range = struct { min: i32, max: i32 };

fn Kernel(comptime lanes: comptime_int) type {
    return struct {
        const V = @Vector(lanes, i32);

        inline fn all(v: i32) V {
            return @splat(v);
        }

        inline fn round(v: V, comptime shift: u5) V {
            return (v +% all(1 << (shift - 1))) >> @splat(shift);
        }

        inline fn scaled(x: V, comptime factor: i32, y: V, comptime other: i32) V {
            const p = if (factor > 2048) factor - 4096 else if (factor < -2048) factor + 4096 else factor;
            const q = if (other > 2048) other - 4096 else if (other < -2048) other + 4096 else other;
            var sum = round(x *% all(p) +% y *% all(q), 12);
            if (factor > 2048) sum +%= x;
            if (factor < -2048) sum -%= x;
            if (other > 2048) sum +%= y;
            if (other < -2048) sum -%= y;
            return sum;
        }

        inline fn turn(t: []V, a: usize, b: usize, comptime angle: i32, comptime flips: bool) void {
            const c = comptime cosine(angle);
            const s = comptime cosine(angle - 64);
            const x = scaled(t[a], c, t[b], -s);
            const y = scaled(t[a], s, t[b], c);
            t[a] = if (flips) y else x;
            t[b] = if (flips) x else y;
        }

        inline fn clamp(v: V, r: Range) V {
            return @min(@max(v, all(r.min)), all(r.max));
        }

        inline fn cross(t: []V, first: usize, second: usize, comptime flips: bool, r: Range) void {
            const a = if (flips) second else first;
            const b = if (flips) first else second;
            const x = t[a];
            const y = t[b];
            t[a] = clamp(x +% y, r);
            t[b] = clamp(x -% y, r);
        }

        fn dct(comptime n: u8, t: *[1 << n]V, r: Range) void {
            @setEvalBranchQuota(20000);
            const input = t.*;
            inline for (0..1 << n) |i| t[i] = input[comptime @intCast(reversed(n, i))];
            if (n == 6) inline for (0..16) |i| turn(t, 32 + i, 63 - i, 63 - 4 * reversed(4, i), false);
            if (n >= 5) inline for (0..8) |i| turn(t, 16 + i, 31 - i, 6 + (reversed(3, 7 - i) << 3), false);
            if (n == 6) inline for (0..16) |i| cross(t, 32 + i * 2, 33 + i * 2, i & 1 == 1, r);
            if (n >= 4) inline for (0..4) |i| turn(t, 8 + i, 15 - i, 12 + (reversed(2, 3 - i) << 4), false);
            if (n >= 5) inline for (0..8) |i| cross(t, 16 + 2 * i, 17 + 2 * i, i & 1 == 1, r);
            if (n == 6) inline for (0..4) |i| inline for (0..2) |j| turn(t, 62 - i * 4 - j, 33 + i * 4 + j, 60 - 16 * reversed(2, i) + 64 * j, true);
            if (n >= 3) inline for (0..2) |i| turn(t, 4 + i, 7 - i, 56 - 32 * i, false);
            if (n >= 4) inline for (0..4) |i| cross(t, 8 + 2 * i, 9 + 2 * i, i & 1 == 1, r);
            if (n >= 5) inline for (0..2) |i| inline for (0..2) |j| turn(t, 30 - 4 * i - j, 17 + 4 * i + j, 24 + (j << 6) + ((1 - i) << 5), true);
            if (n == 6) inline for (0..8) |i| inline for (0..2) |j| cross(t, 32 + i * 4 + j, 35 + i * 4 - j, i & 1 == 1, r);
            inline for (0..2) |i| turn(t, 2 * i, 2 * i + 1, 32 + 16 * i, i == 0);
            if (n >= 3) inline for (0..2) |i| cross(t, 4 + 2 * i, 5 + 2 * i, i == 1, r);
            if (n >= 4) inline for (0..2) |i| turn(t, 14 - i, 9 + i, 48 + 64 * i, true);
            if (n >= 5) inline for (0..4) |i| inline for (0..2) |j| cross(t, 16 + 4 * i + j, 19 + 4 * i - j, i & 1 == 1, r);
            if (n == 6) inline for (0..2) |i| inline for (0..4) |j| turn(t, 61 - i * 8 - j, 34 + i * 8 + j, 56 - @as(i32, i) * 32 + (j >> 1) * 64, true);
            inline for (0..2) |i| cross(t, i, 3 - i, false, r);
            if (n >= 3) turn(t, 6, 5, 32, true);
            if (n >= 4) inline for (0..2) |i| inline for (0..2) |j| cross(t, 8 + 4 * i + j, 11 + 4 * i - j, i == 1, r);
            if (n >= 5) inline for (0..4) |i| turn(t, 29 - i, 18 + i, 48 + (i >> 1) * 64, true);
            if (n == 6) inline for (0..4) |i| inline for (0..4) |j| cross(t, 32 + 8 * i + j, 39 + 8 * i - j, i & 1 == 1, r);
            if (n >= 3) inline for (0..4) |i| cross(t, i, 7 - i, false, r);
            if (n >= 4) inline for (0..2) |i| turn(t, 13 - i, 10 + i, 32, true);
            if (n >= 5) inline for (0..2) |i| inline for (0..4) |j| cross(t, 16 + i * 8 + j, 23 + i * 8 - j, i == 1, r);
            if (n == 6) inline for (0..8) |i| turn(t, 59 - i, 36 + i, if (i < 4) 48 else 112, true);
            if (n >= 4) inline for (0..8) |i| cross(t, i, 15 - i, false, r);
            if (n >= 5) inline for (0..4) |i| turn(t, 27 - i, 20 + i, 32, true);
            if (n == 6) inline for (0..8) |i| {
                cross(t, 32 + i, 47 - i, false, r);
                cross(t, 48 + i, 63 - i, true, r);
            };
            if (n >= 5) inline for (0..16) |i| cross(t, i, 31 - i, false, r);
            if (n == 6) inline for (0..8) |i| turn(t, 55 - i, 40 + i, 32, true);
            if (n == 6) inline for (0..32) |i| cross(t, i, 63 - i, false, r);
        }

        fn adst4(t: *[4]V) void {
            const a, const b, const c, const d = t.*;
            t[0] = round(a *% all(1321) +% c *% all(3803 - 4096) +% d *% all(2482 - 4096) +% b *% all(3344 - 4096), 12) +% c +% d +% b;
            t[1] = round(a *% all(2482 - 4096) -% c *% all(1321) -% d *% all(3803 - 4096) +% b *% all(3344 - 4096), 12) +% a -% d +% b;
            t[2] = round((a -% c +% d) *% all(209), 8);
            t[3] = round(a *% all(3803 - 4096) +% c *% all(2482 - 4096) -% d *% all(1321) -% b *% all(3344 - 4096), 12) +% a +% c -% b;
        }

        fn adst(comptime n: u8, t: *[1 << n]V, r: Range) void {
            @setEvalBranchQuota(20000);
            const size = 1 << n;
            const input = t.*;
            inline for (0..size) |i| t[i] = input[if (i & 1 == 1) i - 1 else size - i - 1];
            if (n == 3) {
                inline for (0..4) |i| turn(t, 2 * i, 2 * i + 1, 60 - 16 * i, true);
            } else {
                inline for (0..8) |i| turn(t, 2 * i, 2 * i + 1, 62 - 8 * i, true);
                inline for (0..8) |i| cross(t, i, 8 + i, false, r);
                inline for (0..2) |i| {
                    turn(t, 8 + 2 * i, 9 + 2 * i, 56 - 32 * i, true);
                    turn(t, 13 + 2 * i, 12 + 2 * i, 8 + 32 * i, true);
                }
            }
            inline for (0..size / 8) |j| {
                inline for (0..4) |i| cross(t, 8 * j + i, 4 + 8 * j + i, false, r);
                inline for (0..2) |i| turn(t, 4 + 8 * j + 3 * i, 5 + 8 * j + i, 48 - 32 * i, true);
            }
            inline for (0..size / 4) |j| inline for (0..2) |i| cross(t, 4 * j + i, 2 + 4 * j + i, false, r);
            inline for (0..size / 4) |i| turn(t, 2 + 4 * i, 3 + 4 * i, 32, true);
            const last = t.*;
            inline for (0..size) |i| {
                const gray = i ^ i >> 1;
                const from = comptime @as(usize, @intCast(reversed(4, gray))) >> (4 - n);
                t[i] = if (i & 1 == 1) -%last[from] else last[from];
            }
        }

        fn identity(comptime n: u8, t: *[1 << n]V) void {
            for (t) |*v| v.* = switch (n) {
                2 => v.* +% round(v.* *% all(1697), 12),
                3 => v.* *% all(2),
                4 => v.* *% all(2) +% round(v.* *% all(1697), 11),
                else => v.* *% all(4),
            };
        }

        fn run(kind: Kind, comptime n: u8, t: *[1 << n]V, r: Range) void {
            if (n <= 5 and kind == .identity) return identity(n, t);
            if (n <= 4 and kind != .dct) {
                if (n == 2) adst4(t) else adst(n, t, r);
                if (kind == .flipped) std.mem.reverse(V, t);
                return;
            }
            dct(n, t, r);
        }

        fn rows(kind: Kind, comptime n: u8, input: []const i32, height: usize, coded: usize, is_oblong: bool, out: []i32, r: Range, shift: u5) void {
            var t: [1 << n]V = @splat(all(0));
            for (t[0..@min(coded, 32)], 0..) |*v, x| {
                v.* = input[x * height ..][0..lanes].*;
                if (is_oblong) v.* = round(v.* *% all(181), 8);
            }
            run(kind, n, &t, .{ .min = r.min, .max = r.max });
            const wide = @as(@Vector(lanes, u5), @splat(shift));
            const half = all((@as(i32, 1) << shift) >> 1);
            for (&t, 0..) |v, x| out[x * height ..][0..lanes].* = (v +% half) >> wide;
        }

        fn columns(kind: Kind, comptime n: u8, input: []const i32, pitch: usize, dst: [*]u16, stride: usize, r: Range, max: u16) void {
            const height = 1 << n;
            const coded = @min(height, 32);
            var t: [height]V = @splat(all(0));
            var y: usize = 0;
            while (y < coded) : (y += lanes) {
                var block: [lanes][lanes]i32 = undefined;
                for (&block, 0..) |*line, x| line.* = input[x * pitch + y ..][0..lanes].*;
                transpose(&block, t[y..][0..lanes]);
            }
            for (t[0..coded]) |*v| v.* = clamp(v.*, r);
            run(kind, n, &t, r);
            const Pixels = @Vector(lanes, u16);
            for (&t, 0..) |v, row| {
                const line = (dst + row * stride)[0..lanes];
                const old: V = @as(Pixels, line.*);
                line.* = @as(Pixels, @intCast(clamp(old +% round(v, 4), .{ .min = 0, .max = max })));
            }
        }

        inline fn transpose(in: *const [lanes][lanes]i32, out: *[lanes]V) void {
            var v: [lanes]V = undefined;
            for (&v, in) |*a, line| a.* = line;
            comptime var span = lanes / 2;
            inline while (span > 0) : (span /= 2) {
                var next: [lanes]V = undefined;
                inline for (0..lanes / 2) |i| {
                    next[2 * i] = @shuffle(i32, v[i], v[i + lanes / 2], low());
                    next[2 * i + 1] = @shuffle(i32, v[i], v[i + lanes / 2], high());
                }
                v = next;
            }
            out.* = v;
        }

        fn low() @Vector(lanes, i32) {
            var mask: [lanes]i32 = undefined;
            for (&mask, 0..) |*m, i| m.* = if (i & 1 == 0) i / 2 else ~@as(i32, i / 2);
            return mask;
        }

        fn high() @Vector(lanes, i32) {
            var mask: [lanes]i32 = undefined;
            for (&mask, 0..) |*m, i| m.* = if (i & 1 == 0) lanes / 2 + i / 2 else ~@as(i32, lanes / 2 + i / 2);
            return mask;
        }
    };
}

const Kind = enum { dct, adst, flipped, identity };

fn kinds(kind: TxType) [2]Kind {
    return switch (kind) {
        .dct_dct, .wht_wht => .{ .dct, .dct },
        .adst_dct => .{ .dct, .adst },
        .dct_adst => .{ .adst, .dct },
        .adst_adst => .{ .adst, .adst },
        .flipadst_dct => .{ .dct, .flipped },
        .dct_flipadst => .{ .flipped, .dct },
        .flipadst_flipadst => .{ .flipped, .flipped },
        .adst_flipadst => .{ .flipped, .adst },
        .flipadst_adst => .{ .adst, .flipped },
        .identity => .{ .identity, .identity },
        .v_dct => .{ .identity, .dct },
        .h_dct => .{ .dct, .identity },
        .v_adst => .{ .identity, .adst },
        .h_adst => .{ .adst, .identity },
        .v_flipadst => .{ .identity, .flipped },
        .h_flipadst => .{ .flipped, .identity },
    };
}

const shifts = [19]u5{ 0, 1, 2, 2, 2, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2 };

pub fn add(dst: [*]u16, stride: usize, coefficients: *[1024]i32, end: usize, last_row: usize, size: u8, kind: TxType, depth: u4) void {
    if (kind == .wht_wht) return addLossless(dst, stride, coefficients, depth);
    const tx = &tables.tx_sizes[size];
    const width = @as(usize, tx.w) * 4;
    const height = @as(usize, tx.h) * 4;
    const max = (@as(u16, 1) << depth) - 1;
    const is_oblong = @max(tx.log_w, tx.log_h) - @min(tx.log_w, tx.log_h) == 1;
    if (end == 0 and kind == .dct_dct) {
        const dc = coefficients[0];
        coefficients[0] = 0;
        return addFlat(dst, stride, width, height, flatValue(dc, is_oblong, shifts[size]), max);
    }
    const coded_height: usize = @min(height, 32);
    const coded_width: usize = @min(width, 32);
    const rows: usize = @min(coded_height, last_row + 1);
    const across, const down = kinds(kind);
    const row_range: Range = .{ .min = -(@as(i32, 1) << (@as(u5, depth) + 7)), .max = (@as(i32, 1) << (@as(u5, depth) + 7)) - 1 };
    const column_bits: u5 = @max(@as(u5, depth) + 5, 15);
    const column_range: Range = .{ .min = -(@as(i32, 1) << column_bits), .max = (@as(i32, 1) << column_bits) - 1 };

    var middle: [64 * 32]i32 align(32) = undefined;
    const lanes_down: usize = if (coded_height == 4) 4 else 8;
    var y: usize = 0;
    while (y < coded_height) : (y += lanes_down) {
        if (y >= rows) {
            for (0..width) |x| @memset(middle[x * coded_height + y ..][0..lanes_down], 0);
            continue;
        }
        switch (coded_height) {
            4 => rowsOf(4, across, tx.log_w, coefficients[y..], coded_height, coded_width, is_oblong, middle[y..], row_range, shifts[size]),
            else => rowsOf(8, across, tx.log_w, coefficients[y..], coded_height, coded_width, is_oblong, middle[y..], row_range, shifts[size]),
        }
    }
    @memset(coefficients[0 .. coded_width * coded_height], 0);
    const lanes_across: usize = if (width == 4 or height == 4) 4 else 8;
    var x: usize = 0;
    while (x < width) : (x += lanes_across) {
        const input = middle[x * coded_height ..];
        if (lanes_across == 4) {
            columnsOf(4, down, tx.log_h, input, coded_height, dst + x, stride, column_range, max);
        } else columnsOf(8, down, tx.log_h, input, coded_height, dst + x, stride, column_range, max);
    }
}

fn rowsOf(comptime lanes: comptime_int, kind: Kind, log: u3, input: []const i32, height: usize, coded: usize, is_oblong: bool, out: []i32, r: Range, shift: u5) void {
    switch (log) {
        inline 0...4 => |n| if (lanes == 4 and n > 2) unreachable else Kernel(lanes).rows(kind, @as(u8, n) + 2, input, height, coded, is_oblong, out, r, shift),
        else => unreachable,
    }
}

fn columnsOf(comptime lanes: comptime_int, kind: Kind, log: u3, input: []const i32, pitch: usize, dst: [*]u16, stride: usize, r: Range, max: u16) void {
    switch (log) {
        inline 0...4 => |n| if ((n == 0 and lanes == 8) or (n > 2 and lanes == 4)) unreachable else Kernel(lanes).columns(kind, @as(u8, n) + 2, input, pitch, dst, stride, r, max),
        else => unreachable,
    }
}

fn flatValue(coefficient: i32, is_oblong: bool, shift: u5) i32 {
    var dc = coefficient;
    if (is_oblong) dc = (dc * 181 + 128) >> 8;
    dc = (dc * 181 + 128) >> 8;
    dc = (dc + ((@as(i32, 1) << shift) >> 1)) >> shift;
    return (dc * 181 + 128 + 2048) >> 12;
}

fn addFlat(dst: [*]u16, stride: usize, width: usize, height: usize, value: i32, max: u16) void {
    const V = @Vector(4, i32);
    for (0..height) |y| {
        var x: usize = 0;
        while (x < width) : (x += 4) {
            const p = (dst + y * stride + x)[0..4];
            const sum = @as(V, @as(@Vector(4, u16), p.*)) +% @as(V, @splat(value));
            p.* = @as(@Vector(4, u16), @intCast(@min(@max(sum, @as(V, @splat(0))), @as(V, @splat(max)))));
        }
    }
}

fn hadamard(t: *[4]i32) void {
    const a = t[0] +% t[1];
    const d = t[2] -% t[3];
    const e = (a -% d) >> 1;
    const b = e -% t[3];
    const c = e -% t[1];
    t.* = .{ a -% b, b, c, d +% c };
}

fn addLossless(dst: [*]u16, stride: usize, coefficients: *[1024]i32, depth: u4) void {
    var rows: [4][4]i32 = undefined;
    for (&rows, 0..) |*row, y| {
        for (row, 0..) |*v, x| v.* = coefficients[y + x * 4] >> 2;
        hadamard(row);
    }
    @memset(coefficients[0..16], 0);
    const max = (@as(i32, 1) << depth) - 1;
    for (0..4) |x| {
        var column: [4]i32 = .{ rows[0][x], rows[1][x], rows[2][x], rows[3][x] };
        hadamard(&column);
        for (column, 0..) |v, y| {
            const p = &dst[y * stride + x];
            p.* = @intCast(std.math.clamp(p.* +% v, 0, max));
        }
    }
}
