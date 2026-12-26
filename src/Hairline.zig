//! Copyright 2011 The Android Open Source Project, used under Skia's BSD-style
//! license, https://skia.org/license.

const std = @import("std");
const Canvas = @import("Canvas.zig");
const Path = @import("Path.zig");
const Point = Path.Point;

const Hairline = @This();

canvas: *Canvas,
color: u32,

const half = 1 << 15;
const longest = 511 * 64;
const max_level = 5;

pub fn draw(canvas: *Canvas, path: *const Path, color: u32) void {
    const h: Hairline = .{ .canvas = canvas, .color = color };
    var it = path.iterator();
    while (it.next()) |segment| switch (segment) {
        .line => |p| h.line(p[0], p[1]),
        .quad => |p| h.quad(p),
        .cubic => |p| h.line(p[0], p[3]),
    };
}

fn quad(h: Hairline, p: [3]Point) void {
    const x: u32 = @intFromFloat(@ceil(@min(1e6, @abs((p[0][0] + p[2][0]) / 2 - p[1][0]))));
    const y: u32 = @intFromFloat(@ceil(@min(1e6, @abs((p[0][1] + p[2][1]) / 2 - p[1][1]))));
    const distance = @max(x, y) + @min(x, y) / 2;
    const level = @min(max_level, (33 - @as(u32, @clz(distance))) / 2);
    const lines = @as(u32, 1) << @intCast(level);
    var from = p[0];
    for (1..lines + 1) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(lines));
        var to = p[2];
        if (i < lines) for (&to, 0..) |*v, k| {
            const a = p[2][k] - 2 * p[1][k] + p[0][k];
            const b = 2 * (p[1][k] - p[0][k]);
            v.* = (a * t + b) * t + p[0][k];
        };
        h.line(from, to);
        from = to;
    }
}

fn line(h: Hairline, from: Point, to: Point) void {
    for (from ++ to) |v| if (!(@abs(v) < 32767)) return;
    h.span(@trunc(from[0] * 64), @trunc(from[1] * 64), @trunc(to[0] * 64), @trunc(to[1] * 64));
}

fn span(h: Hairline, x0: i32, y0: i32, x1: i32, y1: i32) void {
    if (@abs(x1 - x0) > longest or @abs(y1 - y0) > longest) {
        const x = (x0 >> 1) + (x1 >> 1);
        const y = (y0 >> 1) + (y1 >> 1);
        h.span(x0, y0, x, y);
        return h.span(x, y, x1, y1);
    }
    const flat = @abs(x1 - x0) > @abs(y1 - y0);
    var a: [2]i32 = if (flat) .{ x0, y0 } else .{ y0, x0 };
    var b: [2]i32 = if (flat) .{ x1, y1 } else .{ y1, x1 };
    if (a[0] > b[0]) std.mem.swap([2]i32, &a, &b);
    const start = a[0] >> 6;
    const stop = (b[0] + 63) >> 6;
    if (start >= stop) return;
    var across = @as(i64, a[1]) << 10;
    var slope: i64 = 0;
    if (a[1] != b[1]) {
        slope = @divTrunc(@as(i64, b[1] - a[1]) << 16, b[0] - a[0]);
        across += (slope * (32 - (a[0] & 63)) + 32) >> 6;
    }
    const single = stop - start == 1;
    const first = if (single) b[0] - a[0] else 64 - (a[0] & 63);
    const last = if (single) 0 else ((b[0] - 1) & 63) + 1;
    var at = start;
    while (at < stop) : (at += 1) {
        const share = if (at == start) first else if (at == stop - 1) last else 64;
        const middle = across + half;
        const lower: i32 = @intCast(middle >> 16);
        const alpha: i32 = @intCast(middle >> 8 & 0xFF);
        h.dot(flat, at, lower - 1, (255 - alpha) * share >> 6);
        h.dot(flat, at, lower, alpha * share >> 6);
        across += slope;
    }
}

fn dot(h: Hairline, flat: bool, along: i32, across: i32, coverage: i32) void {
    const x = if (flat) along else across;
    const y = if (flat) across else along;
    const clip = h.canvas.clip;
    if (coverage <= 0 or x < clip.left or x >= clip.right or y < clip.top or y >= clip.bottom) return;
    h.canvas.put(x, y, h.color, @intCast(coverage));
}

test "a line through pixel centers covers whole pixels" {
    var pixels: [16]u32 = @splat(0xFFFFFFFF);
    var canvas: Canvas = .init(&pixels, 4, 4);
    var path: Path = .{ .gpa = std.testing.allocator };
    defer path.deinit();
    try path.moveTo(.{ 1, 1.5 });
    try path.lineTo(.{ 3, 1.5 });
    draw(&canvas, &path, 0xFF000000);
    try std.testing.expectEqual(0xFFFFFFFF, pixels[4]);
    try std.testing.expectEqual(0xFF000000, pixels[5]);
    try std.testing.expectEqual(0xFF000000, pixels[6]);
    try std.testing.expectEqual(0xFFFFFFFF, pixels[7]);
    try std.testing.expectEqual(0xFFFFFFFF, pixels[9]);
}
