//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Frame = @import("Frame.zig");
const Picture = @import("Picture.zig");
const tables = @import("tables.zig");

const chunk = 64;
const reach = 3;
const pad = 16;
const V = @Vector(8, i32);
const U = @Vector(8, u32);

fn all(v: i32) V {
    return @splat(v);
}

pub fn stripeCount(rows: usize) usize {
    return (rows + 8 + 63) / 64;
}

const Lines = struct {
    memory: []u16,
    stride: usize,

    fn at(l: *const Lines, x: usize, y: usize) [*]const u16 {
        return l.memory.ptr + (y + reach) * l.stride + x + pad;
    }
};

pub const Pictures = struct { deblocked: *const Picture, cleaned: *const Picture, out: *const Picture };

pub fn lineCount(p: *const Picture) usize {
    return (std.mem.alignForward(usize, p.width, chunk) + 2 * pad) * (64 + 2 * reach);
}

pub fn run(f: *const Frame, p: Pictures, memory: []u16, stripe: usize) void {
    for (0..p.out.count) |plane| {
        const half_y: u1 = if (plane > 0) f.sequence.half_y else 0;
        const in = &p.cleaned.planes[plane];
        const out = &p.out.planes[plane];
        const start = (stripe * 64 -| 8) >> half_y;
        const bottom = (stripe * 64 + 56) >> half_y;
        const end = @min(bottom, in.height);
        if (start >= end) continue;
        const units = &f.units[plane];
        if (units.items.len == 0) {
            for (start..end) |y| @memcpy(out.row(y), in.row(y));
            continue;
        }
        const lines: Lines = .{ .memory = memory, .stride = std.mem.alignForward(usize, in.width, chunk) + 2 * pad };
        gather(lines, &p.deblocked.planes[plane], in, start, end, bottom);
        const row = @min(units.rows - 1, (start + (@as(usize, 8) >> half_y)) >> units.shift);
        const step = @min(chunk, @as(usize, 1) << units.shift);
        var x: usize = 0;
        while (x < in.width) : (x += step) {
            const unit = &units.items[row * units.columns + @min(units.columns - 1, x >> units.shift)];
            const area: Area = .{ .in = lines, .x = x, .height = end - start, .width = @min(step, in.width - x), .out = out.at(x, start), .stride = out.stride, .depth = f.sequence.depth };
            switch (unit.kind) {
                .none => for (0..area.height) |y| @memcpy(area.row(y), lines.at(x, y)[0..area.width]),
                .wiener => wiener(&area, unit),
                .self_guided => selfGuided(&area, unit),
            }
        }
    }
}

fn gather(l: Lines, outside: *const Picture.Plane, inside: *const Picture.Plane, start: usize, end: usize, bottom: usize) void {
    const height = end - start;
    for (0..height + 2 * reach) |i| {
        const y = @min(inside.height - 1, (start + i) -| reach);
        const row = if (y < start)
            outside.row(@max(y, start - 2))
        else if (y >= bottom)
            outside.row(@min(y, bottom + 1))
        else
            inside.row(y);
        const line = l.memory[i * l.stride ..][0..l.stride];
        @memset(line[0..pad], row[0]);
        @memcpy(line[pad..][0..row.len], row);
        @memset(line[pad + row.len ..], row[row.len - 1]);
    }
}

const Area = struct {
    in: Lines,
    x: usize,
    width: usize,
    height: usize,
    out: [*]u16,
    stride: usize,
    depth: u4,

    fn row(a: *const Area, y: usize) []u16 {
        return (a.out + y * a.stride)[0..a.width];
    }

    fn put(a: *const Area, y: usize, values: *const [chunk]u16) void {
        @memcpy(a.row(y), values[0..a.width]);
    }
};

inline fn load(p: [*]const u16) V {
    return @as(@Vector(8, u16), p[0..8].*);
}

inline fn round(v: V, shift: u5) V {
    return (v +% all((@as(i32, 1) << shift) >> 1)) >> @splat(shift);
}

fn clamped(v: V, max: i32) @Vector(8, u16) {
    return @intCast(@min(@max(v, all(0)), all(max)));
}

fn wiener(a: *const Area, unit: *const Frame.Unit) void {
    const across = [3]i32{ unit.horizontal[0], unit.horizontal[1], unit.horizontal[2] };
    const down = [3]i32{ unit.vertical[0], unit.vertical[1], unit.vertical[2] };
    const first: u5 = if (a.depth == 12) 5 else 3;
    const second: u5 = 14 - first;
    const offset = @as(i32, 1) << (@as(u5, a.depth) + 6 - first);
    const limit = (@as(i32, 1) << (@as(u5, a.depth) + 8 - first)) - 1;
    const max = (@as(i32, 1) << a.depth) - 1;
    var middle: [64 + 2 * reach][chunk]i32 = undefined;
    for (middle[0 .. a.height + 2 * reach], 0..) |*line, i| {
        const in = a.in.memory.ptr + i * a.in.stride + pad + a.x;
        var x: usize = 0;
        while (x < a.width) : (x += 8) {
            const center = load(in + x);
            var sum = center *% all(128);
            for (across, 0..) |tap, k| sum +%= (load(in + x + k - 3) +% load(in + x + 3 - k) -% center -% center) *% all(tap);
            line[x..][0..8].* = @min(@max(round(sum, first), all(-offset)), all(limit - offset));
        }
    }
    for (0..a.height) |y| {
        var out: [chunk]u16 = undefined;
        var x: usize = 0;
        while (x < a.width) : (x += 8) {
            const center: V = middle[y + 3][x..][0..8].*;
            var sum = center *% all(128);
            for (down, 0..) |tap, k| {
                const above: V = middle[y + k][x..][0..8].*;
                const below: V = middle[y + 6 - k][x..][0..8].*;
                sum +%= (above +% below -% center -% center) *% all(tap);
            }
            out[x..][0..8].* = clamped(round(sum, second), max);
        }
        a.put(y, &out);
    }
}

const shares = blk: {
    var out: [256]u32 = undefined;
    for (&out, 0..) |*v, z| v.* = if (z == 255) 256 else if (z == 0) 1 else ((z << 8) + z / 2) / (z + 1);
    break :blk out;
};

const width_out = chunk + 8;
const Boxes = struct {
    a: [66][width_out + 8]i32,
    b: [66][width_out + 8]i32,

    fn fill(o: *Boxes, area: *const Area, comptime r: usize, strength: u32, comptime every: usize) void {
        const n = (2 * r + 1) * (2 * r + 1);
        const shift: u5 = area.depth - 8;
        const half: U = @splat((@as(u32, 1) << shift) >> 1);
        const square_half: U = @splat((@as(u32, 1) << (2 * shift)) >> 1);
        var i: usize = 0;
        while (i < area.height + 2) : (i += every) {
            var x: usize = 0;
            while (x < area.width + 2) : (x += 8) {
                var sum: U = @splat(0);
                var squares: U = @splat(0);
                for (0..2 * r + 1) |dy| {
                    const line = area.in.memory.ptr + (i + reach - 1 - r + dy) * area.in.stride + pad + area.x + x - 1 - r;
                    for (0..2 * r + 1) |dx| {
                        const v: U = @as(@Vector(8, u16), (line + dx)[0..8].*);
                        sum +%= v;
                        squares +%= v *% v;
                    }
                }
                const a = (squares +% square_half) >> @splat(2 * shift);
                const d = (sum +% half) >> @splat(shift);
                const p = (a *% @as(U, @splat(n))) -| (d *% d);
                const z: [8]u32 = @min((p *% @as(U, @splat(strength)) +% @as(U, @splat(1 << 19))) >> @splat(20), @as(U, @splat(255)));
                var share: [8]u32 = undefined;
                for (&share, z) |*s, index| s.* = shares[index];
                const part: U = @splat((4096 + n / 2) / n);
                const b = ((@as(U, @splat(256)) -% @as(U, share)) *% sum *% part +% @as(U, @splat(2048))) >> @splat(12);
                o.a[i][x..][0..8].* = @as(V, @bitCast(@as(U, share)));
                o.b[i][x..][0..8].* = @as(V, @bitCast(b));
            }
        }
    }
};

inline fn cross(line: *const [width_out + 8]i32, x: usize, comptime middle: i32, comptime side: i32) V {
    const left: V = line[x..][0..8].*;
    const center: V = line[x + 1 ..][0..8].*;
    const right: V = line[x + 2 ..][0..8].*;
    return center *% all(middle) +% (left +% right) *% all(side);
}

fn wideRow(boxes: *const Boxes, y: usize, x: usize, pixels: V) V {
    if (y & 1 == 1) {
        const a = cross(&boxes.a[y + 1], x, 6, 5);
        const b = cross(&boxes.b[y + 1], x, 6, 5);
        return round(a *% pixels +% b, 8);
    }
    const a = cross(&boxes.a[y], x, 6, 5) +% cross(&boxes.a[y + 2], x, 6, 5);
    const b = cross(&boxes.b[y], x, 6, 5) +% cross(&boxes.b[y + 2], x, 6, 5);
    return round(a *% pixels +% b, 9);
}

fn narrowRow(boxes: *const Boxes, y: usize, x: usize, pixels: V) V {
    const a = cross(&boxes.a[y], x, 4, 3) +% cross(&boxes.a[y + 1], x, 4, 4) +% cross(&boxes.a[y + 2], x, 4, 3);
    const b = cross(&boxes.b[y], x, 4, 3) +% cross(&boxes.b[y + 1], x, 4, 4) +% cross(&boxes.b[y + 2], x, 4, 3);
    return round(a *% pixels +% b, 9);
}

fn selfGuided(area: *const Area, unit: *const Frame.Unit) void {
    const set = tables.self_guided[unit.set];
    const w0: i32 = unit.projection[0];
    const w2: i32 = 128 - w0 - unit.projection[1];
    const max = (@as(i32, 1) << area.depth) - 1;
    var wide: Boxes = undefined;
    var narrow: Boxes = undefined;
    if (set[0] != 0) wide.fill(area, 2, set[0], 2);
    if (set[1] != 0) narrow.fill(area, 1, set[1], 1);
    for (0..area.height) |y| {
        const line = area.in.at(area.x, y);
        var out: [chunk]u16 = undefined;
        var x: usize = 0;
        while (x < area.width) : (x += 8) {
            const pixels = load(line + x);
            const u = pixels << @splat(4);
            var v = u << @splat(7);
            if (set[0] != 0) v +%= (wideRow(&wide, y, x, pixels) -% u) *% all(w0);
            if (set[1] != 0) v +%= (narrowRow(&narrow, y, x, pixels) -% u) *% all(w2);
            out[x..][0..8].* = clamped(round(v, 11), max);
        }
        area.put(y, &out);
    }
}
