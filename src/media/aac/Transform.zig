const std = @import("std");

const Transform = @This();

const size = 1024;
const part = size / 8;

long: Kernel(size),
short: Kernel(part),
windows: [2][size]f32,
small_windows: [2][part]f32,

pub fn init(t: *Transform) void {
    t.long.init();
    t.short.init();
    fillWindows(size, &t.windows, 4);
    fillWindows(part, &t.small_windows, 6);
}

fn fillWindows(comptime n: usize, out: *[2][n]f32, alpha: f64) void {
    for (&out[0], 0..) |*w, i| w.* = @floatCast(@sin((@as(f64, @floatFromInt(i)) + 0.5) * std.math.pi / (2 * n)));
    var sum: f64 = 0;
    var sums: [n]f64 = undefined;
    for (0..n + 1) |i| {
        const x = 2 * @as(f64, @floatFromInt(i)) / n - 1;
        sum += bessel(std.math.pi * alpha * @sqrt(@max(0, 1 - x * x)));
        if (i < n) sums[i] = sum;
    }
    for (&out[1], sums) |*w, s| w.* = @floatCast(@sqrt(s / sum));
}

fn bessel(x: f64) f64 {
    var sum: f64 = 1;
    var term: f64 = 1;
    for (1..50) |k| {
        const f = x / 2 / @as(f64, @floatFromInt(k));
        term *= f * f;
        sum += term;
    }
    return sum;
}

fn Kernel(comptime n: usize) type {
    const half = n / 2;
    return struct {
        twiddles: [half][2]f32,
        roots: [half / 2][2]f32,

        fn init(k: *@This()) void {
            for (&k.twiddles, 0..) |*t, i| {
                const a = std.math.pi * (@as(f64, @floatFromInt(i)) + 0.125) / n;
                t.* = .{ @floatCast(@cos(a)), @floatCast(-@sin(a)) };
            }
            for (&k.roots, 0..) |*r, i| {
                const a = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / half;
                r.* = .{ @floatCast(@cos(a)), @floatCast(-@sin(a)) };
            }
        }

        fn run(k: *const @This(), in: *const [n]f32, out: *[2 * n]f32) void {
            var z: [half][2]f32 = undefined;
            const bits = comptime std.math.log2_int(usize, half);
            for (k.twiddles, 0..) |t, i| {
                const a = in[2 * i];
                const b = in[n - 1 - 2 * i];
                const at = @bitReverse(@as(@Int(.unsigned, bits), @intCast(i)));
                z[at] = .{ a * t[0] - b * t[1], b * t[0] + a * t[1] };
            }
            var width: usize = 1;
            while (width < half) : (width *= 2) {
                const stride = half / 2 / width;
                var start: usize = 0;
                while (start < half) : (start += 2 * width) for (0..width) |j| {
                    const r = k.roots[j * stride];
                    const a = z[start + j];
                    const b = z[start + j + width];
                    const c = [2]f32{ b[0] * r[0] - b[1] * r[1], b[0] * r[1] + b[1] * r[0] };
                    z[start + j] = .{ a[0] + c[0], a[1] + c[1] };
                    z[start + j + width] = .{ a[0] - c[0], a[1] - c[1] };
                };
            }
            const by = 1.0 / @as(f32, n) / 32768;
            var u: [n]f32 = undefined;
            for (z, k.twiddles, 0..) |v, t, i| {
                u[2 * i] = (v[0] * t[0] - v[1] * t[1]) * by;
                u[n - 1 - 2 * i] = -(v[1] * t[0] + v[0] * t[1]) * by;
            }
            out[0..half].* = u[half..].*;
            for (0..n) |i| out[half + i] = -u[n - 1 - i];
            for (0..half) |i| out[n + half + i] = -u[i];
        }
    };
}

pub fn run(t: *const Transform, in: *const [size]f32, overlap: *[size]f32, out: *[size]f32, sequence: anytype, shapes: [2]u1) void {
    var all: [2 * size]f32 = @splat(0);
    const flat = (size - part) / 2;
    const before = &t.windows[shapes[0]];
    const after = &t.windows[shapes[1]];
    const small_before = &t.small_windows[shapes[0]];
    const small_after = &t.small_windows[shapes[1]];
    if (sequence == .short) {
        for (0..8) |w| {
            var piece: [2 * part]f32 = undefined;
            t.short.run(in[w * part ..][0..part], &piece);
            const rising = if (w == 0) small_before else small_after;
            const to = all[flat + w * part ..][0 .. 2 * part];
            for (0..part) |i| {
                to[i] += piece[i] * rising[i];
                to[part + i] += piece[part + i] * small_after[part - 1 - i];
            }
        }
    } else {
        t.long.run(in, &all);
        if (sequence == .stop) {
            @memset(all[0..flat], 0);
            for (all[flat..][0..part], small_before) |*x, w| x.* *= w;
        } else for (all[0..size], before) |*x, w| {
            x.* *= w;
        }
        const tail = all[size..];
        if (sequence == .start) {
            for (tail[flat..][0..part], 0..) |*x, i| x.* *= small_after[part - 1 - i];
            @memset(tail[flat + part ..], 0);
        } else for (tail, 0..) |*x, i| {
            x.* *= after[size - 1 - i];
        }
    }
    for (out, all[0..size], overlap) |*o, a, b| o.* = a + b;
    overlap.* = all[size..].*;
}

test "matches the definition" {
    const n = 128;
    var k: Kernel(n) = undefined;
    k.init();
    var random: std.Random.DefaultPrng = .init(1);
    var in: [n]f32 = undefined;
    for (&in) |*x| x.* = random.random().float(f32) * 65536 - 32768;
    var out: [2 * n]f32 = undefined;
    k.run(&in, &out);
    for (out, 0..) |got, i| {
        var sum: f64 = 0;
        for (in, 0..) |x, j| sum += x * @cos(2 * std.math.pi / (2.0 * n) * (@as(f64, @floatFromInt(i)) + n / 2 + 0.5) * (@as(f64, @floatFromInt(j)) + 0.5));
        try std.testing.expectApproxEqAbs(sum / n / 32768, got, 1e-5);
    }
}
