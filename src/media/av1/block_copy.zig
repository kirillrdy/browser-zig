//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");
const Frame = @import("Frame.zig");
const Picture = @import("Picture.zig");
const SymbolReader = @import("SymbolReader.zig");
const probabilities = @import("probabilities.zig");
const tables = @import("tables.zig");
const Vector = Frame.Vector;

pub const Place = struct {
    x: usize,
    y: usize,
    size: u8,
    has_top_right: bool,
    has_chroma: bool,
    left_column: usize,
    top_row: usize,
    right_column: usize,
    bottom_row: usize,
};

const Candidate = struct { x: i32 = 0, y: i32 = 0, weight: u32 = 0 };

const Search = struct {
    frame: *const Frame,
    list: [8]Candidate = @splat(.{}),
    count: usize = 0,

    fn at(s: *const Search, x: usize, y: usize) *const Vector {
        return &s.frame.vectors[y * s.frame.stride + x];
    }

    fn add(s: *Search, weight: usize, v: *const Vector) void {
        if (v.x == Vector.absent) return;
        for (s.list[0..s.count]) |*c| if (c.x == v.x and c.y == v.y) {
            c.weight += @intCast(weight);
            return;
        };
        if (s.count == s.list.len) return;
        s.list[s.count] = .{ .x = v.x, .y = v.y, .weight = @intCast(weight) };
        s.count += 1;
    }

    fn scan(s: *Search, comptime is_row: bool, x: usize, y: usize, size: usize, shown: usize, depth: usize, step: usize) usize {
        var i: usize = 0;
        while (true) {
            const v = if (is_row) s.at(x + i, y) else s.at(x, y + i);
            const block = &tables.block_sizes[v.size];
            const along: usize = if (is_row) block.w else block.h;
            const across: usize = if (is_row) block.h else block.w;
            if (i == 0 and size <= along) {
                const weight = if (size == 1) 2 else @max(2, @min(2 * depth, across));
                s.add(@max(step, size) * weight, v);
                return weight >> 1;
            }
            const len = @max(step, @min(size, along));
            s.add(len * 2, v);
            i += len;
            if (i >= shown) return 1;
        }
    }

    fn sort(list: []Candidate) void {
        std.sort.insertion(Candidate, list, {}, struct {
            fn before(_: void, a: Candidate, b: Candidate) bool {
                return a.weight > b.weight;
            }
        }.before);
    }

    fn run(s: *Search, p: Place) void {
        const f = s.frame;
        const w: usize = tables.block_sizes[p.size].w;
        const h: usize = tables.block_sizes[p.size].h;
        const shown_w = @min(@min(w, 16), p.right_column - p.x);
        const shown_h = @min(@min(h, 16), p.bottom_row - p.y);
        const has_top = p.y > p.top_row;
        const has_left = p.x > p.left_column;
        const most_rows = if (has_top) @min((p.y - p.top_row + 1) >> 1, 2 + @as(usize, @intFromBool(h > 1))) else 0;
        const most_columns = if (has_left) @min((p.x - p.left_column + 1) >> 1, 2 + @as(usize, @intFromBool(w > 1))) else 0;
        var rows: usize = std.math.maxInt(usize) / 2;
        var columns = rows;
        if (has_top) rows = s.scan(true, p.x, p.y - 1, w, shown_w, most_rows, if (w >= 16) 4 else 1);
        if (has_left) columns = s.scan(false, p.x - 1, p.y, h, shown_h, most_columns, if (h >= 16) 4 else 1);
        if (has_top and p.has_top_right and @max(w, h) <= 16 and p.x + w < p.right_column) s.add(4, s.at(p.x + w, p.y - 1));
        const nearest = s.count;
        if (has_top and has_left) s.add(4, s.at(p.x - 1, p.y - 1));
        for (2..4) |n| {
            if (n > rows and n <= most_rows) {
                rows += s.scan(true, p.x | 1, (p.y + 1 - 2 * n) | 1, w, shown_w, 1 + most_rows - n, if (w >= 16) 4 else 2);
            }
            if (n > columns and n <= most_columns) {
                columns += s.scan(false, (p.x + 1 - 2 * n) | 1, p.y | 1, h, shown_h, 1 + most_columns - n, if (h >= 16) 4 else 2);
            }
        }
        sort(s.list[0..nearest]);
        sort(s.list[nearest..s.count]);
        for (s.list[0..s.count]) |*c| {
            c.x = limit(c.x, p.x, w, f.columns);
            c.y = limit(c.y, p.y, h, f.rows);
        }
    }

    fn limit(v: i32, start: usize, size: usize, end: usize) i32 {
        const low = -@as(i32, @intCast((start + size + 4) * 32));
        const high = (@as(i32, @intCast(end)) - @as(i32, @intCast(start)) + 4) * 32;
        return std.math.clamp(v, low, high);
    }
};

fn readDifference(r: *SymbolReader, c: *probabilities.Vector) i32 {
    const sign = r.flag(&c.sign);
    const class: u4 = @intCast(r.symbol(&c.classes, 10));
    var up: i32 = 0;
    if (class == 0) {
        up = r.flag(&c.class0);
    } else {
        up = @as(i32, 1) << class;
        for (0..class) |n| up |= @as(i32, r.flag(&c.bits[n])) << @intCast(n);
    }
    const value = (up << 3) + 8;
    return if (sign == 1) -value else value;
}

fn starting(p: Place, s: *const Search, wide: u1) [2]i32 {
    for (s.list[0..2]) |c| if (c.x != 0 or c.y != 0) return .{ c.x, c.y };
    const back = @as(i32, 512) << wide;
    if (p.y < p.top_row + (@as(usize, 16) << wide)) return .{ -back - 2048, 0 };
    return .{ 0, -back };
}

pub fn readVector(r: *SymbolReader, m: *probabilities.Modes, f: *const Frame, p: Place) error{InvalidAv1}!Vector {
    var s: Search = .{ .frame = f };
    s.run(p);
    const wide = @intFromBool(f.sequence.has_wide_blocks);
    var x, var y = starting(p, &s, wide);
    const joint = r.symbol(&m.vector_joint, 3);
    if (joint & 2 != 0) y += readDifference(r, &m.vector[0]);
    if (joint & 1 != 0) x += readDifference(r, &m.vector[1]);
    const left, const top = try fit(f, p, @as(i32, @intCast(p.x * 4)) + (x >> 3), @as(i32, @intCast(p.y * 4)) + (y >> 3), wide);
    return .{
        .x = (left - @as(i32, @intCast(p.x * 4))) * 8,
        .y = (top - @as(i32, @intCast(p.y * 4))) * 8,
        .size = p.size,
    };
}

fn fit(f: *const Frame, p: Place, from_left: i32, from_top: i32, wide: u1) error{InvalidAv1}!struct { i32, i32 } {
    const w: usize = tables.block_sizes[p.size].w;
    const h: usize = tables.block_sizes[p.size].h;
    const width: i32 = @intCast(w * 4);
    const height: i32 = @intCast(h * 4);
    var first_x: i32 = @intCast(p.left_column * 4);
    var first_y: i32 = @intCast(p.top_row * 4);
    if (p.has_chroma and w < 2 and f.sequence.half_x == 1) first_x += 4;
    if (p.has_chroma and h < 2 and f.sequence.half_y == 1) first_y += 4;
    const last_x: i32 = @intCast(std.mem.alignForward(usize, p.right_column, w) * 4);
    var left = from_left;
    var top = @max(from_top, first_y);
    if (left < first_x) left = first_x else if (left + width > last_x) left = last_x - width;

    const shift: u5 = @as(u5, 4) + wide;
    const square = @as(i32, 64) << wide;
    const square_x: i32 = @intCast((p.x >> shift) * @as(usize, @intCast(square)));
    const square_y: i32 = @intCast((p.y >> shift) * @as(usize, @intCast(square)));
    if (top + height > square_y and left + width > square_x) {
        const over_y = top + height - square_y;
        const over_x = left + width - square_x;
        if (top - first_y >= over_y) top -= over_y else if (left - first_x >= over_x) left -= over_x;
    }
    if (top + height > square_y + square) top = square_y + square - height;
    if (top + height > square_y and left + width > square_x) return error.InvalidAv1;
    if (left < 0 or top < 0) return error.InvalidAv1;
    return .{ left, top };
}

pub fn copy(picture: *const Picture, plane: u2, x: usize, y: usize, width: usize, height: usize, v: Vector, columns: usize, rows: usize) void {
    const half_x: u1 = if (plane > 0) picture.half_x else 0;
    const half_y: u1 = if (plane > 0) picture.half_y else 0;
    const p = &picture.planes[plane];
    const from_x = @as(i64, @intCast(x)) + (v.x >> (@as(u5, 3) + half_x));
    const from_y = @as(i64, @intCast(y)) + (v.y >> (@as(u5, 3) + half_y));
    const blends_x: u1 = @intFromBool(half_x == 1 and v.x & 8 != 0);
    const blends_y: u1 = @intFromBool(half_y == 1 and v.y & 8 != 0);
    const last_x: i64 = @intCast((columns >> half_x) - 1);
    const last_y: i64 = @intCast((rows >> half_y) - 1);
    var block: [129][129]u16 = undefined;
    for (block[0 .. height + blends_y], 0..) |*line, j| {
        const row = p.at(0, @intCast(std.math.clamp(from_y + @as(i64, @intCast(j)), 0, last_y)));
        for (line[0 .. width + blends_x], 0..) |*o, i| o.* = row[@intCast(std.math.clamp(from_x + @as(i64, @intCast(i)), 0, last_x))];
    }
    const shift: u5 = @as(u5, blends_x) + blends_y;
    const half = (@as(u32, 1) << shift) >> 1;
    for (0..height) |j| for (p.at(x, y + j)[0..width], 0..) |*o, i| {
        var sum: u32 = block[j][i];
        if (blends_x == 1) sum += block[j][i + 1];
        if (blends_y == 1) sum += block[j + 1][i];
        if (blends_x & blends_y == 1) sum += block[j + 1][i + 1];
        o.* = @intCast((sum + half) >> shift);
    };
}
