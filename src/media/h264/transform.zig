const std = @import("std");

const Four = @Vector(4, i32);
const Eight = @Vector(8, i32);

fn transpose4(m: [4]Four) [4]Four {
    const a = @shuffle(i32, m[0], m[1], [4]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1) });
    const b = @shuffle(i32, m[0], m[1], [4]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
    const c = @shuffle(i32, m[2], m[3], [4]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1) });
    const d = @shuffle(i32, m[2], m[3], [4]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
    const low = [4]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1) };
    const high = [4]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3) };
    return .{ @shuffle(i32, a, c, low), @shuffle(i32, a, c, high), @shuffle(i32, b, d, low), @shuffle(i32, b, d, high) };
}

fn pass4(m: [4]Four) [4]Four {
    const one: @Vector(4, u5) = @splat(1);
    const e = m[0] +% m[2];
    const f = m[0] -% m[2];
    const g = (m[1] >> one) -% m[3];
    const h = m[1] +% (m[3] >> one);
    return .{ e +% h, f +% g, f -% g, e -% h };
}

pub fn add4x4(dst: [*]u8, stride: usize, c: *[16]i32) void {
    var m: [4]Four = undefined;
    for (&m, 0..) |*row, i| row.* = c[i * 4 ..][0..4].*;
    c.* = @splat(0);
    m = pass4(transpose4(pass4(transpose4(m))));
    for (m, 0..) |row, y| store(4, dst + y * stride, (row +% @as(Four, @splat(32))) >> @splat(6));
}

fn store(comptime n: usize, dst: [*]u8, change: @Vector(n, i32)) void {
    const old: @Vector(n, u8) = dst[0..n].*;
    const limit: @Vector(n, i32) = @splat(1 << 20);
    const sum = @as(@Vector(n, i32), old) + @min(@max(change, -limit), limit);
    dst[0..n].* = @as(@Vector(n, u8), @intCast(@min(@max(sum, @as(@Vector(n, i32), @splat(0))), @as(@Vector(n, i32), @splat(255)))));
}

pub fn addDc(comptime n: usize, dst: [*]u8, stride: usize, dc: i32) void {
    const change: @Vector(n, i32) = @splat((dc +% 32) >> 6);
    for (0..n) |y| store(n, dst + y * stride, change);
}

fn transpose8(m: [8]Eight) [8]Eight {
    var out = m;
    inline for (0..3) |_| {
        var next: [8]Eight = undefined;
        inline for (0..4) |i| {
            next[2 * i] = @shuffle(i32, out[i], out[i + 4], [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
            next[2 * i + 1] = @shuffle(i32, out[i], out[i + 4], [8]i32{ 4, ~@as(i32, 4), 5, ~@as(i32, 5), 6, ~@as(i32, 6), 7, ~@as(i32, 7) });
        }
        out = next;
    }
    return out;
}

fn pass8(m: [8]Eight) [8]Eight {
    const one: @Vector(8, u5) = @splat(1);
    const two: @Vector(8, u5) = @splat(2);
    const a0 = m[0] +% m[4];
    const a2 = m[0] -% m[4];
    const a4 = (m[2] >> one) -% m[6];
    const a6 = (m[6] >> one) +% m[2];
    const b0 = a0 +% a6;
    const b2 = a2 +% a4;
    const b4 = a2 -% a4;
    const b6 = a0 -% a6;
    const a1 = m[5] -% m[3] -% m[7] -% (m[7] >> one);
    const a3 = m[1] +% m[7] -% m[3] -% (m[3] >> one);
    const a5 = m[7] -% m[1] +% m[5] +% (m[5] >> one);
    const a7 = m[3] +% m[5] +% m[1] +% (m[1] >> one);
    const b1 = (a7 >> two) +% a1;
    const b7 = a7 -% (a1 >> two);
    const b3 = a3 +% (a5 >> two);
    const b5 = (a3 >> two) -% a5;
    return .{ b0 +% b7, b2 +% b5, b4 +% b3, b6 +% b1, b6 -% b1, b4 -% b3, b2 -% b5, b0 -% b7 };
}

pub fn add8x8(dst: [*]u8, stride: usize, c: *[64]i32) void {
    var m: [8]Eight = undefined;
    for (&m, 0..) |*row, i| row.* = c[i * 8 ..][0..8].*;
    c.* = @splat(0);
    m = pass8(transpose8(pass8(transpose8(m))));
    for (m, 0..) |row, y| store(8, dst + y * stride, (row +% @as(Eight, @splat(32))) >> @splat(6));
}

pub fn hadamard4x4(c: *[16]i32) void {
    var m: [4]Four = undefined;
    for (&m, 0..) |*row, i| row.* = c[i * 4 ..][0..4].*;
    for (0..2) |_| {
        const e = m[0] +% m[1];
        const f = m[0] -% m[1];
        const g = m[2] +% m[3];
        const h = m[2] -% m[3];
        m = transpose4(.{ e +% g, e -% g, f -% h, f +% h });
    }
    for (m, 0..) |row, i| c[i * 4 ..][0..4].* = row;
}

test "transforms of a lone average are flat" {
    var small: [16]i32 = @splat(0);
    small[0] = 640;
    var large: [64]i32 = @splat(0);
    large[0] = 640;
    var pixels: [64]u8 = @splat(100);
    add4x4(&pixels, 8, &small);
    try std.testing.expectEqual(110, pixels[27]);
    try std.testing.expectEqual(100, pixels[28]);
    add8x8(&pixels, 8, &large);
    try std.testing.expectEqual(120, pixels[27]);
    try std.testing.expectEqual(110, pixels[63]);
    addDc(8, &pixels, 8, -64000);
    try std.testing.expectEqual(0, pixels[0]);
}
