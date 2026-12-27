//! Follows libwebp. Copyright 2010 Google Inc. All Rights Reserved.
//! Use of this source code is governed by a BSD-style license, https://chromium.googlesource.com/webm/libwebp/+/main/COPYING.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Planes = @import("vp8.zig").Planes;

const lanes = 16;
const Wide = @Vector(lanes, u16);
const Bytes = @Vector(lanes, u8);

pub fn convert(gpa: Allocator, p: Planes, out: []u32) Allocator.Error!void {
    const half = (p.width + 1) / 2;
    const room = std.mem.alignForward(usize, p.width, lanes * 2) + lanes * 2;
    const memory = try gpa.alloc(u8, room * 2);
    defer gpa.free(memory);
    const stride = p.stride / 2;
    const last = (p.height + 1) / 2 - 1;
    for (0..p.rows) |y| {
        const near = y / 2;
        const far = if (y % 2 == 1) @min(near + 1, last) else near -| 1;
        const known = @min(far, (p.rows + 1) / 2 - 1);
        inline for (.{ p.u, p.v }, 0..) |plane, i| {
            enlarge(plane[near * stride ..][0..half], plane[known * stride ..][0..half], memory[i * room ..][0..room], p.width);
        }
        toColors(p.y[y * p.stride ..][0..p.stride], memory[0..room], memory[room..], out[y * p.width ..][0..p.width]);
    }
}

fn enlarge(near: []const u8, far: []const u8, out: []u8, width: usize) void {
    out[0] = edge(near[0], far[0]);
    const pairs = near.len - 1;
    var i: usize = 0;
    while (i + lanes <= pairs) : (i += lanes) {
        const left, const right = blend(near[i..][0..lanes].*, near[i + 1 ..][0..lanes].*, far[i..][0..lanes].*, far[i + 1 ..][0..lanes].*);
        out[i * 2 + 1 ..][0 .. lanes * 2].* = std.simd.interlace(.{ left, right });
    }
    while (i < pairs) : (i += 1) {
        const left, const right = blend(@splat(near[i]), @splat(near[i + 1]), @splat(far[i]), @splat(far[i + 1]));
        out[i * 2 + 1] = left[0];
        out[i * 2 + 2] = right[0];
    }
    if (width % 2 == 0) out[width - 1] = edge(near[pairs], far[pairs]);
}

fn edge(near: u8, far: u8) u8 {
    return @intCast((@as(u32, near) * 3 + far + 2) >> 2);
}

inline fn blend(n0: Wide, n1: Wide, f0: Wide, f1: Wide) struct { Bytes, Bytes } {
    const one: @Vector(lanes, u4) = @splat(1);
    const three: @Vector(lanes, u4) = @splat(3);
    const two: Wide = @splat(2);
    const sum = n0 + n1 + f0 + f1 + @as(Wide, @splat(8));
    const falling = (sum + two * (n1 + f0)) >> three;
    const rising = (sum + two * (n0 + f1)) >> three;
    return .{ @intCast((falling + n0) >> one), @intCast((rising + n1) >> one) };
}

fn high(v: Bytes, comptime by: u32) Wide {
    const raised = @as(Wide, v) << @splat(8);
    return @truncate((@as(@Vector(lanes, u32), raised) * @as(@Vector(lanes, u32), @splat(by))) >> @splat(16));
}

fn limited(v: Wide) @Vector(lanes, u32) {
    return @min(v >> @splat(6), @as(Wide, @splat(255)));
}

inline fn colors(y: Bytes, u: Bytes, v: Bytes) @Vector(lanes, u32) {
    const light = high(y, 19077);
    const red = (light + high(v, 26149)) -| @as(Wide, @splat(14234));
    const green = (light + @as(Wide, @splat(8708))) -| (high(u, 6419) + high(v, 13320));
    const blue = (light + high(u, 33050)) -| @as(Wide, @splat(17685));
    const Pixels = @Vector(lanes, u32);
    return @as(Pixels, @splat(0xFF000000)) | limited(red) << @splat(16) | limited(green) << @splat(8) | limited(blue);
}

fn toColors(y: []const u8, u: []const u8, v: []const u8, out: []u32) void {
    var i: usize = 0;
    while (i + lanes <= out.len) : (i += lanes) out[i..][0..lanes].* = colors(y[i..][0..lanes].*, u[i..][0..lanes].*, v[i..][0..lanes].*);
    if (i == out.len) return;
    const rest: [lanes]u32 = colors(y[i..][0..lanes].*, u[i..][0..lanes].*, v[i..][0..lanes].*);
    @memcpy(out[i..], rest[0 .. out.len - i]);
}

pub fn premultiply(pixels: []u32) void {
    var i: usize = 0;
    while (i + lanes <= pixels.len) : (i += lanes) pixels[i..][0..lanes].* = multiplied(pixels[i..][0..lanes].*);
    while (i < pixels.len) : (i += 1) pixels[i] = multiplied(@splat(pixels[i]))[0];
}

inline fn multiplied(p: @Vector(lanes, u32)) @Vector(lanes, u32) {
    const Pixels = @Vector(lanes, u32);
    const low: Pixels = @splat(0xFF);
    const alpha = p >> @splat(24);
    const scale = alpha * @as(Pixels, @splat(32897));
    var out = alpha << @splat(24);
    inline for (.{ 0, 8, 16 }) |shift| out |= ((p >> @splat(shift) & low) * scale) >> @splat(23) << @splat(shift);
    return out;
}
