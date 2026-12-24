//! The inverse transforms of VP9. They work on several columns at once, in 32 bit integers with
//! 14 fractional bits in the constants.
const std = @import("std");

pub const Kind = enum(u2) { dct_dct, adst_dct, dct_adst, adst_adst };

/// round(16384 * cos(i * pi / 64))
const cos = blk: {
    var c: [33]i32 = undefined;
    for (&c, 0..) |*x, i| x.* = @intFromFloat(@round(16384 * @cos(@as(f64, i) * std.math.pi / 64)));
    break :blk c;
};

inline fn round(v: anytype) @TypeOf(v) {
    return (v +% @as(@TypeOf(v), @splat(1 << 13))) >> @splat(14);
}

inline fn weigh(V: type, a: V, x: i32, b: V, y: i32) V {
    return a *% @as(V, @splat(x)) +% b *% @as(V, @splat(y));
}

inline fn turn(V: type, a: V, x: i32, b: V, y: i32) V {
    return round(weigh(V, a, x, b, y));
}

/// a * c(i) - b * c(32 - i) and a * c(32 - i) + b * c(i)
inline fn rotate(V: type, a: V, b: V, comptime i: usize) [2]V {
    return .{ turn(V, a, cos[i], b, -cos[32 - i]), turn(V, a, cos[32 - i], b, cos[i]) };
}

inline fn half(V: type, a: V, b: V) [2]V {
    return .{ turn(V, b, cos[16], a, -cos[16]), turn(V, a, cos[16], b, cos[16]) };
}

inline fn dct(comptime n: usize, V: type, in: [n]V) [n]V {
    if (n == 2) return .{ turn(V, in[0], cos[16], in[1], cos[16]), turn(V, in[0], cos[16], in[1], -cos[16]) };
    var even_in: [n / 2]V = undefined;
    var odd_in: [n / 2]V = undefined;
    for (0..n / 2) |i| {
        even_in[i] = in[2 * i];
        odd_in[i] = in[2 * i + 1];
    }
    const even = dct(n / 2, V, even_in);
    const odd = oddPart(n, V, odd_in);
    var out: [n]V = undefined;
    for (0..n / 2) |i| {
        out[i] = even[i] +% odd[n / 2 - 1 - i];
        out[n - 1 - i] = even[i] -% odd[n / 2 - 1 - i];
    }
    return out;
}

/// `in` are the odd inputs in order.
inline fn oddPart(comptime n: usize, V: type, in: [n / 2]V) [n / 2]V {
    switch (n) {
        4 => return rotate(V, in[0], in[1], 24),
        8 => {
            const a = rotate(V, in[0], in[3], 28);
            const b = rotate(V, in[2], in[1], 12);
            const middle = half(V, a[0] -% b[0], a[1] -% b[1]);
            return .{ a[0] +% b[0], middle[0], middle[1], b[1] +% a[1] };
        },
        16 => {
            const p = rotate(V, in[0], in[7], 30);
            const q = rotate(V, in[4], in[3], 14);
            const r = rotate(V, in[2], in[5], 22);
            const s = rotate(V, in[6], in[1], 6);
            const x9 = p[0] -% q[0];
            const x10 = s[0] -% r[0];
            const x13 = s[1] -% r[1];
            const x14 = p[1] -% q[1];
            const y9 = turn(V, x9, -cos[8], x14, cos[24]);
            const y14 = turn(V, x9, cos[24], x14, cos[8]);
            const y10 = turn(V, x10, -cos[24], x13, -cos[8]);
            const y13 = turn(V, x10, -cos[8], x13, cos[24]);
            const x8 = p[0] +% q[0];
            const x11 = r[0] +% s[0];
            const x12 = s[1] +% r[1];
            const x15 = q[1] +% p[1];
            const outer = half(V, x8 -% x11, x15 -% x12);
            const inner = half(V, y9 -% y10, y14 -% y13);
            return .{ x8 +% x11, y9 +% y10, inner[0], outer[0], outer[1], inner[1], y13 +% y14, x12 +% x15 };
        },
        32 => {
            var a: [16]V = undefined;
            const angles = [8]usize{ 31, 15, 23, 7, 27, 11, 19, 3 };
            const first = [8]usize{ 1, 17, 9, 25, 5, 21, 13, 29 };
            inline for (angles, first, 0..) |angle, f, i| {
                const x = rotate(V, in[f / 2], in[(32 - f) / 2], angle);
                a[i] = x[0];
                a[15 - i] = x[1];
            }
            var b: [16]V = undefined;
            inline for (.{ 0, 4, 8, 12 }) |i| {
                b[i] = a[i] +% a[i + 1];
                b[i + 1] = a[i] -% a[i + 1];
                b[i + 2] = a[i + 3] -% a[i + 2];
                b[i + 3] = a[i + 2] +% a[i + 3];
            }
            a = b;
            inline for (.{ .{ 1, 4 }, .{ 5, 20 } }) |k| {
                const i, const c = k;
                a[i] = turn(V, b[i], -cos[c], b[15 - i], cos[32 - c]);
                a[15 - i] = turn(V, b[i], cos[32 - c], b[15 - i], cos[c]);
                a[i + 1] = turn(V, b[i + 1], -cos[32 - c], b[14 - i], -cos[c]);
                a[14 - i] = turn(V, b[i + 1], -cos[c], b[14 - i], cos[32 - c]);
            }
            inline for (.{ 0, 8 }) |i| {
                b[i] = a[i] +% a[i + 3];
                b[i + 1] = a[i + 1] +% a[i + 2];
                b[i + 2] = a[i + 1] -% a[i + 2];
                b[i + 3] = a[i] -% a[i + 3];
                b[i + 4] = a[i + 7] -% a[i + 4];
                b[i + 5] = a[i + 6] -% a[i + 5];
                b[i + 6] = a[i + 5] +% a[i + 6];
                b[i + 7] = a[i + 4] +% a[i + 7];
            }
            a = b;
            inline for (.{ 2, 3 }) |i| {
                a[i] = turn(V, b[i], -cos[8], b[15 - i], cos[24]);
                a[15 - i] = turn(V, b[i], cos[24], b[15 - i], cos[8]);
            }
            inline for (.{ 4, 5 }) |i| {
                a[i] = turn(V, b[i], -cos[24], b[15 - i], -cos[8]);
                a[15 - i] = turn(V, b[i], -cos[8], b[15 - i], cos[24]);
            }
            for (0..4) |i| {
                b[i] = a[i] +% a[7 - i];
                b[7 - i] = a[i] -% a[7 - i];
                b[8 + i] = a[15 - i] -% a[8 + i];
                b[15 - i] = a[8 + i] +% a[15 - i];
            }
            a = b;
            inline for (4..8) |i| {
                const x = half(V, b[i], b[15 - i]);
                a[i] = x[0];
                a[15 - i] = x[1];
            }
            return a;
        },
        else => comptime unreachable,
    }
}

inline fn adst(comptime n: usize, V: type, in: [n]V) [n]V {
    switch (n) {
        4 => {
            const s = [4]i32{ 5283, 9929, 13377, 15212 };
            const a = weigh(V, in[0], s[0], in[2], s[3]) +% in[3] *% @as(V, @splat(s[1]));
            const b = weigh(V, in[0], s[1], in[2], -s[0]) -% in[3] *% @as(V, @splat(s[3]));
            const c = in[1] *% @as(V, @splat(s[2]));
            const d = (in[0] -% in[2] +% in[3]) *% @as(V, @splat(s[2]));
            return .{ round(a +% c), round(b +% c), round(d), round(a +% b -% c) };
        },
        8 => {
            var s: [8]V = undefined;
            inline for (0..4) |i| {
                const c = 2 + 8 * i;
                s[2 * i] = weigh(V, in[7 - 2 * i], cos[c], in[2 * i], cos[32 - c]);
                s[2 * i + 1] = weigh(V, in[7 - 2 * i], cos[32 - c], in[2 * i], -cos[c]);
            }
            var x: [8]V = undefined;
            for (0..4) |i| {
                x[i] = round(s[i] +% s[i + 4]);
                x[i + 4] = round(s[i] -% s[i + 4]);
            }
            const t = quarter(V, x[4..8].*);
            const p = half(V, x[1] -% x[3], x[0] -% x[2]);
            const q = half(V, t[3], t[2]);
            return .{ x[0] +% x[2], -%t[0], q[1], -%p[1], p[0], -%q[0], t[1], -%(x[1] +% x[3]) };
        },
        16 => {
            var s: [16]V = undefined;
            inline for (0..8) |i| {
                const c = 1 + 4 * i;
                s[2 * i] = weigh(V, in[15 - 2 * i], cos[c], in[2 * i], cos[32 - c]);
                s[2 * i + 1] = weigh(V, in[15 - 2 * i], cos[32 - c], in[2 * i], -cos[c]);
            }
            var x: [16]V = undefined;
            for (0..8) |i| {
                x[i] = round(s[i] +% s[i + 8]);
                x[i + 8] = round(s[i] -% s[i + 8]);
            }
            s[8] = weigh(V, x[8], cos[4], x[9], cos[28]);
            s[9] = weigh(V, x[8], cos[28], x[9], -cos[4]);
            s[10] = weigh(V, x[10], cos[20], x[11], cos[12]);
            s[11] = weigh(V, x[10], cos[12], x[11], -cos[20]);
            s[12] = weigh(V, x[12], -cos[28], x[13], cos[4]);
            s[13] = weigh(V, x[12], cos[4], x[13], cos[28]);
            s[14] = weigh(V, x[14], -cos[12], x[15], cos[20]);
            s[15] = weigh(V, x[14], cos[20], x[15], cos[12]);
            var y: [16]V = undefined;
            for (0..4) |i| {
                y[i] = x[i] +% x[i + 4];
                y[i + 4] = x[i] -% x[i + 4];
                y[i + 8] = round(s[i + 8] +% s[i + 12]);
                y[i + 12] = round(s[i + 8] -% s[i + 12]);
            }
            const a = quarter(V, y[4..8].*);
            const b = quarter(V, y[12..16].*);
            const c = [4]V{ y[0] +% y[2], y[1] +% y[3], y[0] -% y[2], y[1] -% y[3] };
            const d = [4]V{ y[8] +% y[10], y[9] +% y[11], y[8] -% y[10], y[9] -% y[11] };
            return .{
                c[0],                   -%d[0],                                  b[0],                   -%a[0],
                half(V, a[2], a[3])[1], turn(V, b[2], -cos[16], b[3], -cos[16]), half(V, d[2], d[3])[1], turn(V, c[2], -cos[16], c[3], -cos[16]),
                half(V, c[3], c[2])[0], half(V, d[2], d[3])[0],                  half(V, b[3], b[2])[0], half(V, a[2], a[3])[0],
                a[1],                   -%b[1],                                  d[1],                   -%c[1],
            };
        },
        else => comptime unreachable,
    }
}

inline fn quarter(V: type, x: [4]V) [4]V {
    const a = weigh(V, x[0], cos[8], x[1], cos[24]);
    const b = weigh(V, x[0], cos[24], x[1], -cos[8]);
    const c = weigh(V, x[2], -cos[24], x[3], cos[8]);
    const d = weigh(V, x[2], cos[8], x[3], cos[24]);
    return .{ round(a +% c), round(b +% d), round(a -% c), round(b -% d) };
}

inline fn transpose(comptime n: usize, in: [n]@Vector(n, i32)) [n]@Vector(n, i32) {
    var a = in;
    comptime var step = n / 2;
    inline while (step > 0) : (step /= 2) {
        var b: [n]@Vector(n, i32) = undefined;
        for (0..n / 2) |i| {
            b[2 * i] = @shuffle(i32, a[i], a[i + n / 2], interleave(n, 0));
            b[2 * i + 1] = @shuffle(i32, a[i], a[i + n / 2], interleave(n, n / 2));
        }
        a = b;
    }
    return a;
}

fn interleave(comptime n: usize, from: i32) @Vector(n, i32) {
    var m: [n]i32 = undefined;
    for (0..n / 2) |i| {
        m[2 * i] = from + @as(i32, i);
        m[2 * i + 1] = ~(from + @as(i32, i));
    }
    return m;
}

inline fn line(comptime n: usize, V: type, comptime is_adst: bool, in: [n]V) [n]V {
    return if (is_adst) adst(n, V, in) else dct(n, V, in);
}

/// Adds the inverse transform of `coefficients`, stored column by column, to the picture. Only the
/// first `used` rows and columns hold coefficients other than zero.
fn add(comptime n: usize, comptime kind: Kind, coefficients: []const i32, used: usize, out: [*]u8, stride: usize) void {
    const lanes = @min(n, 8);
    const V = @Vector(lanes, i32);
    var middle: [n * n]i32 align(32) = undefined;
    @memset(&middle, 0);
    var row: usize = 0;
    while (row < used) : (row += lanes) {
        var in: [n]V = undefined;
        for (&in, 0..) |*x, c| x.* = coefficients[c * n + row ..][0..lanes].*;
        const o = line(n, V, kind == .dct_adst or kind == .adst_adst, in);
        var c: usize = 0;
        while (c < n) : (c += lanes) {
            const block = transpose(lanes, o[c..][0..lanes].*);
            for (block, 0..) |x, i| middle[(row + i) * n + c ..][0..lanes].* = x;
        }
    }
    const shift = switch (n) {
        4 => 4,
        8 => 5,
        else => 6,
    };
    var column: usize = 0;
    while (column < n) : (column += lanes) {
        var in: [n]V = undefined;
        for (&in, 0..) |*x, r| x.* = middle[r * n + column ..][0..lanes].*;
        const o = line(n, V, kind == .adst_dct or kind == .adst_adst, in);
        for (o, 0..) |x, r| {
            const to = out[r * stride + column ..][0..lanes];
            const old: @Vector(lanes, i32) = @as(@Vector(lanes, u8), to.*);
            const sum = old +% ((x +% @as(V, @splat(1 << (shift - 1)))) >> @splat(shift));
            to.* = @as(@Vector(lanes, u8), @intCast(std.math.clamp(sum, @as(V, @splat(0)), @as(V, @splat(255)))));
        }
    }
}

fn addConstant(comptime n: usize, coefficient: i32, out: [*]u8, stride: usize) void {
    const one = (coefficient *% cos[16] +% (1 << 13)) >> 14;
    const two = (one *% cos[16] +% (1 << 13)) >> 14;
    const shift = switch (n) {
        4 => 4,
        8 => 5,
        else => 6,
    };
    const value: i16 = @truncate((two +% (1 << (shift - 1))) >> shift);
    const V = @Vector(n, i16);
    for (0..n) |r| {
        const to = out[r * stride ..][0..n];
        const old: V = @as(@Vector(n, u8), to.*);
        const sum = old +| @as(V, @splat(value));
        to.* = @as(@Vector(n, u8), @intCast(std.math.clamp(sum, @as(V, @splat(0)), @as(V, @splat(255)))));
    }
}

/// `end` is the number of coefficients coded, in the order of the scan that belongs to `kind`.
/// Clears the coefficients.
pub fn inverse(size: u2, kind: Kind, coefficients: *[1024]i32, end: usize, out: [*]u8, stride: usize) void {
    switch (size) {
        inline else => |s| {
            const n = @as(usize, 4) << s;
            if (end == 1 and kind == .dct_dct) {
                addConstant(n, coefficients[0], out, stride);
                coefficients[0] = 0;
                return;
            }
            const used: usize = if (kind != .dct_dct) n else switch (n) {
                16 => if (end <= 38) 8 else 16,
                32 => if (end <= 34) 8 else if (end <= 135) 16 else 32,
                else => n,
            };
            const all = coefficients[0 .. n * n];
            switch (kind) {
                inline else => |k| if (n == 32) add(n, .dct_dct, all, used, out, stride) else add(n, k, all, used, out, stride),
            }
            @memset(all[0 .. used * n], 0);
        },
    }
}

/// The transform of lossless frames.
pub fn walsh(coefficients: *[1024]i32, out: [*]u8, stride: usize) void {
    var m: [16]i32 = undefined;
    for (0..4) |i| {
        const c = coefficients;
        const o = walshLine(.{ c[i] >> 2, c[4 + i] >> 2, c[8 + i] >> 2, c[12 + i] >> 2 });
        m[4 * i ..][0..4].* = o;
    }
    for (0..4) |i| {
        const o = walshLine(.{ m[i], m[4 + i], m[8 + i], m[12 + i] });
        for (o, 0..) |x, r| {
            const to = &out[r * stride + i];
            to.* = @intCast(std.math.clamp(to.* +% x, 0, 255));
        }
    }
    @memset(coefficients[0..16], 0);
}

fn walshLine(in: [4]i32) [4]i32 {
    var a = in[0] +% in[1];
    var d = in[2] -% in[3];
    const e = (a -% d) >> 1;
    const b = e -% in[3];
    const c = e -% in[1];
    a -%= b;
    d +%= c;
    return .{ a, b, c, d };
}
