//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");
const Picture = @import("Picture.zig");
const tables = @import("tables.zig");

pub fn run(in: *const Picture, out: *const Picture, columns: usize, from: usize, to: usize) void {
    for (in.planes[0..in.count], out.planes[0..in.count], 0..) |*source, *target, i| {
        const half_x: u1 = if (i > 0) in.half_x else 0;
        const half_y: u1 = if (i > 0) in.half_y else 0;
        const limit = (columns * 4 >> half_x) - 1;
        const end = @min(target.height, to >> half_y);
        for (from >> half_y..@max(end, from >> half_y)) |y| scaleRow(source.at(0, y), source.width, target.row(y), limit, (@as(i32, 1) << in.depth) - 1);
    }
}

fn scaleRow(in: [*]const u16, in_width: u32, out: []u16, limit: usize, max: i32) void {
    const wide: i32 = @intCast(out.len);
    const narrow: i32 = @intCast(in_width);
    const step = @divTrunc((narrow << 14) + @divTrunc(wide, 2), wide);
    const drift = wide * step - (narrow << 14);
    const start = @divTrunc(-((wide - narrow) << 13) + @divTrunc(wide, 2), wide) + 128 - @divTrunc(drift, 2);
    var at: i64 = (start & 0x3FFF) - (1 << 14);
    for (out) |*o| {
        const taps = &tables.resize_filters[@intCast((at & 0x3FFF) >> 8)];
        const first = (at >> 14) - 3;
        var sum: i32 = 0;
        for (taps, 0..) |tap, k| sum -= @as(i32, tap) * in[@intCast(std.math.clamp(first + @as(i64, @intCast(k)), 0, @as(i64, @intCast(limit))))];
        o.* = @intCast(std.math.clamp((sum + 64) >> 7, 0, max));
        at += step;
    }
}
