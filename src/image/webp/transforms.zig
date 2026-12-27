//! Follows libwebp. Copyright 2012 Google Inc. All Rights Reserved.
//! Use of this source code is governed by a BSD-style license, https://chromium.googlesource.com/webm/libwebp/+/main/COPYING.

const std = @import("std");
const tiles = @import("vp8l.zig").tiles;

pub const Grid = struct { width: usize, bits: u5, map: []const u32 };

pub const Palette = struct { width: usize, narrow: usize, bits: u2, palette: *const [256]u32 };

pub const Transform = union(enum) {
    predict: Grid,
    mix: Grid,
    add_green: usize,
    index: Palette,

    pub fn undo(t: Transform, pixels: []u32, rows: usize) void {
        switch (t) {
            .predict => |g| predict(g, pixels[0 .. g.width * rows]),
            .mix => |g| mix(g, pixels[0 .. g.width * rows]),
            .add_green => |width| addGreen(pixels[0 .. width * rows]),
            .index => |p| expand(p, pixels, rows),
        }
    }
};

pub inline fn sum(a: u32, b: u32) u32 {
    return @bitCast(@as(@Vector(4, u8), @bitCast(a)) +% @as(@Vector(4, u8), @bitCast(b)));
}

inline fn mean(a: u32, b: u32) u32 {
    return ((a ^ b) & 0xfefefefe) / 2 + (a & b);
}

const Channels = @Vector(4, i16);

inline fn channels(pixel: u32) Channels {
    return @as(@Vector(4, u8), @bitCast(pixel));
}

inline fn clip(v: Channels) u32 {
    return @bitCast(@as(@Vector(4, u8), @intCast(@max(@as(Channels, @splat(0)), @min(@as(Channels, @splat(255)), v)))));
}

inline fn select(top: u32, left: u32, corner: u32) u32 {
    const t = channels(top);
    const l = channels(left);
    const c = channels(corner);
    const difference = @reduce(.Add, @as(Channels, @intCast(@abs(l - c))) - @as(Channels, @intCast(@abs(t - c))));
    return if (difference <= 0) top else left;
}

inline fn guess(comptime mode: u4, left: u32, above: [*]const u32) u32 {
    const corner = (above - 1)[0];
    const top = above[0];
    return switch (mode) {
        0, 14, 15 => 0xFF000000,
        1 => left,
        2 => top,
        3 => above[1],
        4 => corner,
        5 => mean(mean(left, above[1]), top),
        6 => mean(left, corner),
        7 => mean(left, top),
        8 => mean(corner, top),
        9 => mean(top, above[1]),
        10 => mean(mean(left, corner), mean(top, above[1])),
        11 => select(top, left, corner),
        12 => clip(channels(left) + channels(top) - channels(corner)),
        13 => blk: {
            const middle = channels(mean(left, top));
            break :blk clip(middle + @divTrunc(middle - channels(corner), @as(Channels, @splat(2))));
        },
    };
}

fn predictRun(comptime mode: u4, out: []u32, above: [*]const u32, before: u32) void {
    var left = before;
    for (out, 0..) |*p, i| {
        left = sum(p.*, guess(mode, left, above + i));
        p.* = left;
    }
}

const lanes = 8;

fn predictRunAbove(comptime mode: u4, out: []u32, above: [*]const u32) void {
    const Pixels = @Vector(lanes, u32);
    const Bytes = @Vector(lanes * 4, u8);
    var i: usize = 0;
    while (i + lanes <= out.len) : (i += lanes) {
        const corner: Pixels = (above + i - 1)[0..lanes].*;
        const top: Pixels = above[i..][0..lanes].*;
        const next: Pixels = above[i + 1 ..][0..lanes].*;
        const other = switch (mode) {
            2 => top,
            3 => next,
            4 => corner,
            8 => ((corner ^ top) & @as(Pixels, @splat(0xfefefefe))) / @as(Pixels, @splat(2)) + (corner & top),
            9 => ((next ^ top) & @as(Pixels, @splat(0xfefefefe))) / @as(Pixels, @splat(2)) + (next & top),
            else => @as(Pixels, @splat(0xFF000000)),
        };
        const all: Pixels = out[i..][0..lanes].*;
        out[i..][0..lanes].* = @as(Pixels, @bitCast(@as(Bytes, @bitCast(all)) +% @as(Bytes, @bitCast(other))));
    }
    predictRun(mode, out[i..], above + i, 0);
}

fn predict(g: Grid, pixels: []u32) void {
    const width = g.width;
    pixels[0] = sum(pixels[0], 0xFF000000);
    for (pixels[1..width], pixels[0 .. width - 1]) |*p, left| p.* = sum(p.*, left);
    const across = tiles(width, g.bits);
    const size = @as(usize, 1) << g.bits;
    var start = width;
    var y: usize = 1;
    while (start < pixels.len) : ({
        start += width;
        y += 1;
    }) {
        pixels[start] = sum(pixels[start], pixels[start - width]);
        const modes = g.map[(y >> g.bits) * across ..][0..across];
        var x: usize = 1;
        for (modes, 0..) |mode, i| {
            const end = @min(width, (i + 1) * size);
            if (x >= end) continue;
            const run = pixels[start + x .. start + end];
            const above = pixels.ptr + start + x - width;
            switch (@as(u4, @truncate(mode >> 8))) {
                inline 0, 2, 3, 4, 8, 9, 14, 15 => |m| predictRunAbove(m, run, above),
                inline else => |m| predictRun(m, run, above, pixels[start + x - 1]),
            }
            x = end;
        }
    }
}

fn addGreen(pixels: []u32) void {
    var i: usize = 0;
    while (i + lanes <= pixels.len) : (i += lanes) pixels[i..][0..lanes].* = greened(lanes, pixels[i..][0..lanes].*);
    for (pixels[i..]) |*p| p.* = greened(1, .{p.*})[0];
}

inline fn greened(comptime n: usize, p: @Vector(n, u32)) @Vector(n, u32) {
    const both: @Vector(n, u32) = @splat(0x00ff00ff);
    const green = p >> @splat(8) & @as(@Vector(n, u32), @splat(0xff));
    return (p & ~both) | ((p & both) + (green | green << @splat(16)) & both);
}

fn mix(g: Grid, pixels: []u32) void {
    const across = tiles(g.width, g.bits);
    const size = @as(usize, 1) << g.bits;
    var y: usize = 0;
    var start: usize = 0;
    while (start < pixels.len) : ({
        start += g.width;
        y += 1;
    }) {
        const row = pixels[start..][0..g.width];
        for (g.map[(y >> g.bits) * across ..][0..across], 0..) |code, i| {
            const run = row[i * size .. @min(g.width, (i + 1) * size)];
            var at: usize = 0;
            while (at + lanes <= run.len) : (at += lanes) run[at..][0..lanes].* = mixed(lanes, code, run[at..][0..lanes].*);
            for (run[at..]) |*p| p.* = mixed(1, code, .{p.*})[0];
        }
    }
}

inline fn mixed(comptime n: usize, code: u32, p: @Vector(n, u32)) @Vector(n, u32) {
    const V = @Vector(n, i32);
    const low: V = @splat(0xff);
    const pixels: V = @bitCast(p);
    const green = signed(n, pixels >> @splat(8));
    const factors: [4]i8 = @bitCast(code);
    const red = ((pixels >> @splat(16)) + (green * @as(V, @splat(factors[0])) >> @splat(5))) & low;
    const blue = (pixels + (green * @as(V, @splat(factors[1])) >> @splat(5)) + (signed(n, red) * @as(V, @splat(factors[2])) >> @splat(5))) & low;
    const kept = p & @as(@Vector(n, u32), @splat(0xff00ff00));
    return kept | @as(@Vector(n, u32), @bitCast(red << @splat(16) | blue));
}

inline fn signed(comptime n: usize, v: @Vector(n, i32)) @Vector(n, i32) {
    return v << @splat(24) >> @splat(24);
}

fn expand(p: Palette, pixels: []u32, rows: usize) void {
    const depth: u5 = @intCast(@as(u32, 8) >> p.bits);
    const mask = (@as(u32, 1) << depth) - 1;
    const inside = (@as(usize, 1) << p.bits) - 1;
    var y = rows;
    while (y > 0) {
        y -= 1;
        var x = p.width;
        while (x > 0) {
            x -= 1;
            const from = pixels[y * p.narrow + (x >> p.bits)] >> 8 & 0xff;
            pixels[y * p.width + x] = p.palette[from >> @intCast((x & inside) * depth) & mask];
        }
    }
}
