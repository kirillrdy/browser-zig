//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");
const tables = @import("tables.zig");
const Mode = tables.Mode;

pub const Area = struct {
    dst: [*]u16,
    stride: usize,
    width: usize,
    height: usize,
    max: u16,

    fn row(a: *const Area, y: usize) []u16 {
        return (a.dst + y * a.stride)[0..a.width];
    }

    fn fill(a: *const Area, value: u16) void {
        for (0..a.height) |y| @memset(a.row(y), value);
    }
};

pub const Edge = struct {
    samples: [512]u16 align(32) = undefined,

    const corner = 192;

    fn middle(e: *Edge) [*]u16 {
        return e.samples[corner..].ptr;
    }
};

pub const Neighbors = struct {
    has_left: bool,
    has_top: bool,
    has_top_right: bool,
    has_bottom_left: bool,
    columns: usize,
    rows: usize,
    frame_columns: usize,
    frame_rows: usize,
};

pub const Style = struct { mode: Mode, delta: i32 = 0, filters_edges: bool = false, is_smooth: bool = false };

const base_angles = [8]i32{ 90, 180, 45, 135, 113, 157, 203, 67 };

const lanes = 8;
const Pixels = @Vector(4, u16);
const Ints = @Vector(4, i32);

fn ints(v: i32) Ints {
    return @splat(v);
}

fn load(p: [*]const u16) Ints {
    return @as(Pixels, p[0..4].*);
}

fn store(p: [*]u16, v: Ints) void {
    p[0..4].* = @as(Pixels, @intCast(v));
}

fn clamped(v: Ints, max: u16) Ints {
    return @min(@max(v, ints(0)), ints(max));
}

pub fn predict(area: *const Area, edge: *Edge, n: Neighbors, style: Style) void {
    const mid = edge.middle();
    gather(area, mid, n);
    switch (style.mode) {
        .dc, .cfl => area.fill(average(area, mid, n)),
        .vertical, .horizontal, .d45, .d135, .d113, .d157, .d203, .d67 => directional(area, mid, n, style),
        .smooth => smooth(area, mid),
        .smooth_v => smoothVertical(area, mid),
        .smooth_h => smoothHorizontal(area, mid),
        .paeth => if (n.has_left and n.has_top) paeth(area, mid) else if (n.has_top) copyAcross(area, mid) else if (n.has_left) copyDown(area, mid) else area.fill((area.max >> 1) + 1),
        .filter => recursive(area, mid, @intCast(style.delta)),
    }
}

fn gather(area: *const Area, mid: [*]u16, n: Neighbors) void {
    const middle = (area.max >> 1) + 1;
    const above = area.dst - area.stride;
    const width = area.width;
    const height = area.height;
    const top = (mid + 1)[0 .. width * 2];
    if (n.has_top) {
        const have = @min(width, n.columns);
        @memcpy(top[0..have], above[0..have]);
        @memset(top[have..width], top[have - 1]);
        const more = if (n.has_top_right and n.columns > width) @min(width, n.columns - width) else 0;
        @memcpy(top[width..][0..more], above[width..][0..more]);
        @memset(top[width + more ..], top[width + more - 1]);
    } else @memset(top, if (n.has_left) (area.dst - 1)[0] else middle - 1);

    const start = mid - height * 2;
    if (n.has_left) {
        const have = @min(height, n.rows);
        copyColumn(area, mid, 0, have);
        @memset(start[height * 2 - height .. height * 2 - have], (mid - have)[0]);
        const more = if (n.has_bottom_left and n.rows > height) @min(height, n.rows - height) else 0;
        copyColumn(area, mid, height, more);
        @memset(start[0 .. height - more], (mid - height - more)[0]);
    } else @memset(start[0 .. height * 2], if (n.has_top) above[0] else middle + 1);

    mid[0] = if (n.has_left) (if (n.has_top) (above - 1)[0] else (area.dst - 1)[0]) else if (n.has_top) above[0] else middle;
}

fn copyColumn(area: *const Area, mid: [*]u16, first: usize, count: usize) void {
    for (first..first + count) |y| (mid - 1 - y)[0] = (area.dst + y * area.stride - 1)[0];
}

fn average(area: *const Area, mid: [*]const u16, n: Neighbors) u16 {
    if (!n.has_left and !n.has_top) return (area.max >> 1) + 1;
    var sum: u32 = 0;
    var count: u32 = 0;
    if (n.has_top) {
        for (mid[1 .. area.width + 1]) |v| sum += v;
        count += @intCast(area.width);
    }
    if (n.has_left) {
        for ((mid - area.height)[0..area.height]) |v| sum += v;
        count += @intCast(area.height);
    }
    return @intCast((sum + (count >> 1)) / count);
}

fn smooth(area: *const Area, mid: [*]const u16) void {
    const across = tables.smooth_weights[area.width..].ptr;
    const down = tables.smooth_weights[area.height..].ptr;
    const right: i32 = mid[area.width];
    const bottom: i32 = (mid - area.height)[0];
    for (0..area.height) |y| {
        const w: i32 = down[y];
        const left: i32 = (mid - 1 - y)[0];
        const base = ints((256 - w) * bottom + 256 * right + 256);
        const row = area.row(y);
        var x: usize = 0;
        while (x < area.width) : (x += 4) {
            const h: Ints = @as(@Vector(4, u8), across[x..][0..4].*);
            store(row[x..].ptr, (load(mid + 1 + x) *% ints(w) +% h *% ints(left - right) +% base) >> @splat(9));
        }
    }
}

fn smoothVertical(area: *const Area, mid: [*]const u16) void {
    const down = tables.smooth_weights[area.height..].ptr;
    const bottom: i32 = (mid - area.height)[0];
    for (0..area.height) |y| {
        const w: i32 = down[y];
        const row = area.row(y);
        var x: usize = 0;
        while (x < area.width) : (x += 4) store(row[x..].ptr, (load(mid + 1 + x) *% ints(w) +% ints((256 - w) * bottom + 128)) >> @splat(8));
    }
}

fn smoothHorizontal(area: *const Area, mid: [*]const u16) void {
    const across = tables.smooth_weights[area.width..].ptr;
    const right: i32 = mid[area.width];
    for (0..area.height) |y| {
        const left: i32 = (mid - 1 - y)[0];
        const row = area.row(y);
        var x: usize = 0;
        while (x < area.width) : (x += 4) {
            const h: Ints = @as(@Vector(4, u8), across[x..][0..4].*);
            store(row[x..].ptr, (h *% ints(left - right) +% ints(256 * right + 128)) >> @splat(8));
        }
    }
}

fn paeth(area: *const Area, mid: [*]const u16) void {
    const corner = ints(mid[0]);
    for (0..area.height) |y| {
        const left = ints((mid - 1 - y)[0]);
        const row = area.row(y);
        var x: usize = 0;
        while (x < area.width) : (x += 4) {
            const top = load(mid + 1 + x);
            const by_left: Ints = @intCast(@abs(top -% corner));
            const by_top: Ints = @intCast(@abs(left -% corner));
            const by_corner: Ints = @intCast(@abs(left +% top -% corner -% corner));
            const rest = @select(i32, by_top <= by_corner, top, corner);
            store(row[x..].ptr, @select(i32, by_left <= @min(by_top, by_corner), left, rest));
        }
    }
}

fn recursive(area: *const Area, mid: [*]const u16, mode: usize) void {
    const taps = &tables.filter_taps[mode];
    const V = @Vector(8, i32);
    var y: usize = 0;
    while (y < area.height) : (y += 2) {
        const first = area.dst + y * area.stride;
        const second = first + area.stride;
        const top: [*]const u16 = if (y == 0) mid + 1 else first - area.stride;
        var corner = (mid - y)[0];
        var left: [2]u16 = .{ (mid - 1 - y)[0], (mid - 2 - y)[0] };
        var x: usize = 0;
        while (x < area.width) : (x += 4) {
            const input = [7]u16{ corner, top[x], top[x + 1], top[x + 2], top[x + 3], left[0], left[1] };
            var sum: V = @splat(8);
            for (taps, input) |line, p| sum +%= @as(V, @as(@Vector(8, i8), line)) *% @as(V, @splat(p));
            const out: [8]u16 = @as(@Vector(8, u16), @intCast(@min(@max(sum >> @splat(4), @as(V, @splat(0))), @as(V, @splat(area.max)))));
            first[x..][0..4].* = out[0..4].*;
            second[x..][0..4].* = out[4..8].*;
            corner = top[x + 3];
            left = .{ out[3], out[7] };
        }
    }
}

fn strengthOf(size: usize, angle: i32, is_smooth: bool) u2 {
    if (is_smooth) return switch (size) {
        0...8 => if (angle >= 64) 2 else @intFromBool(angle >= 40),
        9...16 => if (angle >= 48) 2 else @intFromBool(angle >= 20),
        17...24 => if (angle >= 4) 3 else 0,
        else => 3,
    };
    return switch (size) {
        0...8 => @intFromBool(angle >= 56),
        9...16 => @intFromBool(angle >= 40),
        17...24 => if (angle >= 32) 3 else if (angle >= 16) 2 else @intFromBool(angle >= 8),
        25...32 => if (angle >= 32) 3 else if (angle >= 4) 2 else 1,
        else => 3,
    };
}

fn upsamples(size: usize, angle: i32, is_smooth: bool) bool {
    return angle < 40 and size <= @as(usize, if (is_smooth) 8 else 16);
}

const Line = struct {
    samples: [*]const u16,
    first: i32,
    last: i32,

    fn at(l: Line, i: i32) i32 {
        const index = std.math.clamp(i, l.first, l.last);
        return if (index < 0) (l.samples - @as(usize, @intCast(-index)))[0] else l.samples[@intCast(index)];
    }
};

fn soften(out: [*]u16, from: usize, to: usize, size: usize, in: Line, strength: u2) void {
    const kernel = ([3][5]i32{ .{ 0, 4, 8, 4, 0 }, .{ 0, 5, 6, 5, 0 }, .{ 2, 4, 4, 4, 2 } })[strength - 1];
    for (0..size) |i| {
        const at: i32 = @intCast(i);
        if (i < from or i >= to) {
            out[i] = @intCast(in.at(at));
            continue;
        }
        var sum: i32 = 8;
        for (kernel, 0..) |k, j| sum += k * in.at(at - 2 + @as(i32, @intCast(j)));
        out[i] = @intCast(sum >> 4);
    }
}

fn double(out: [*]u16, half: usize, in: Line, max: u16) void {
    for (0..half) |i| {
        const at: i32 = @intCast(i);
        out[i * 2] = @intCast(in.at(at));
        if (i + 1 == half) break;
        const sum = 9 * (in.at(at) + in.at(at + 1)) - in.at(at - 1) - in.at(at + 2);
        out[i * 2 + 1] = @intCast(std.math.clamp((sum + 8) >> 4, 0, max));
    }
}

fn directional(area: *const Area, mid: [*]u16, n: Neighbors, style: Style) void {
    const angle = base_angles[@backingInt(style.mode) - 1] + 3 * style.delta;
    if (angle == 90 or (angle < 90 and !n.has_top)) {
        copyAcross(area, mid);
    } else if (angle == 180 or (angle > 180 and !n.has_left)) {
        copyDown(area, mid);
    } else if (angle < 90) {
        fromAbove(area, mid, angle, style);
    } else if (angle < 180) {
        fromCorner(area, mid, angle, n, style);
    } else fromLeft(area, mid, angle, style);
}

fn copyAcross(area: *const Area, mid: [*]const u16) void {
    for (0..area.height) |y| @memcpy(area.row(y), mid[1 .. area.width + 1]);
}

fn copyDown(area: *const Area, mid: [*]const u16) void {
    for (0..area.height) |y| @memset(area.row(y), (mid - 1 - y)[0]);
}

fn stepOf(angle: i32) i32 {
    return tables.angle_steps[@intCast(angle >> 1)];
}

fn fromAbove(area: *const Area, mid: [*]const u16, angle: i32, style: Style) void {
    const size = area.width + area.height;
    const known = area.width + @min(area.width, area.height);
    var buffer: [128 + 16]u16 = undefined;
    const in: Line = .{ .samples = mid + 1, .first = -1, .last = @intCast(known - 1) };
    var step: usize = @intCast(stepOf(angle));
    var top = mid + 1;
    var last = known - 1;
    var spacing: usize = 1;
    if (style.filters_edges) {
        if (upsamples(size, 90 - angle, style.is_smooth)) {
            double(&buffer, size, in, area.max);
            top = &buffer;
            last = 2 * size - 2;
            step *= 2;
            spacing = 2;
        } else {
            const strength = strengthOf(size, 90 - angle, style.is_smooth);
            if (strength > 0) {
                soften(&buffer, 0, size, size, in, strength);
                top = &buffer;
                last = size - 1;
            }
        }
    }
    for (0..area.height) |y| {
        const position = (y + 1) * step;
        const share: i32 = @intCast(position & 0x3E);
        const row = area.row(y);
        const base = position >> 6;
        const inside = if (base >= last) 0 else @min(area.width, (last - base + spacing - 1) / spacing);
        if (spacing == 1) blend(row[0..inside], top + base, share) else for (row[0..inside], 0..) |*p, x| {
            p.* = mix(top[base + x * 2], top[base + x * 2 + 1], share);
        }
        @memset(row[inside..], top[last]);
    }
}

fn mix(a: u16, b: u16, share: i32) u16 {
    return @intCast((@as(i32, a) * (64 - share) + @as(i32, b) * share + 32) >> 6);
}

fn blend(out: []u16, in: [*]const u16, share: i32) void {
    var x: usize = 0;
    while (x + 4 <= out.len) : (x += 4) {
        store(out[x..].ptr, (load(in + x) *% ints(64 - share) +% load(in + x + 1) *% ints(share) +% ints(32)) >> @splat(6));
    }
    while (x < out.len) : (x += 1) out[x] = mix(in[x], in[x + 1], share);
}

fn fromLeft(area: *const Area, mid: [*]const u16, angle: i32, style: Style) void {
    var reversed: [130]u16 = undefined;
    for (reversed[0 .. area.height * 2 + 1], 0..) |*r, i| r.* = (mid - i)[0];
    var turned: [64 * 64]u16 = undefined;
    const side: Area = .{ .dst = &turned, .stride = area.height, .width = area.height, .height = area.width, .max = area.max };
    fromAbove(&side, &reversed, 270 - angle, style);
    for (0..area.height) |y| for (area.row(y), 0..) |*p, x| {
        p.* = turned[x * area.height + y];
    };
}

fn fromCorner(area: *const Area, mid: [*]u16, angle: i32, n: Neighbors, style: Style) void {
    const width = area.width;
    const height = area.height;
    const size = width + height;
    if (style.filters_edges and size >= 24) {
        const sum = (@as(u32, (mid - 1)[0]) + mid[1]) * 5 + @as(u32, mid[0]) * 6 + 8;
        mid[0] = @intCast(sum >> 4);
    }
    var step_y = stepOf(angle - 90);
    var step_x = stepOf(180 - angle);
    const doubles_left = style.filters_edges and upsamples(size, 180 - angle, style.is_smooth);
    const doubles_top = style.filters_edges and upsamples(size, angle - 90, style.is_smooth);
    var buffer: [64 + 64 + 1 + 16]u16 = undefined;
    const center = buffer[64..].ptr;
    if (doubles_top) {
        double(center, width + 1, .{ .samples = mid, .first = 0, .last = @intCast(width) }, area.max);
        step_x *= 2;
    } else {
        const strength = if (style.filters_edges) strengthOf(size, angle - 90, style.is_smooth) else 0;
        if (strength > 0) {
            soften(center + 1, 0, n.frame_columns, width, .{ .samples = mid + 1, .first = -1, .last = @intCast(width - 1) }, strength);
        } else @memcpy(center[1 .. width + 1], mid[1 .. width + 1]);
    }
    const lowest = mid - height;
    if (doubles_left) {
        double(center - height * 2, height + 1, .{ .samples = lowest, .first = 0, .last = @intCast(height) }, area.max);
        step_y *= 2;
    } else {
        const strength = if (style.filters_edges) strengthOf(size, 180 - angle, style.is_smooth) else 0;
        const out = center - height;
        if (strength > 0) {
            soften(out, height -| n.frame_rows, height, height, .{ .samples = lowest, .first = 0, .last = @intCast(height) }, strength);
        } else @memcpy(out[0..height], lowest[0..height]);
    }
    center[0] = mid[0];

    const spacing: i32 = if (doubles_top) 2 else 1;
    const left = center - @as(usize, if (doubles_left) 2 else 1);
    for (0..height) |row_index| {
        const y: i32 = @intCast(row_index);
        const position = spacing * 64 - step_x * (y + 1);
        const share = position & 0x3E;
        const row = area.row(row_index);
        const base = position >> 6;
        const crossing: usize = if (base >= 0) 0 else @min(width, @as(usize, @intCast(@divTrunc(-base + spacing - 1, spacing))));
        for (row[0..crossing], 0..) |*p, x| {
            const down = (y << @as(u5, if (doubles_left) 7 else 6)) - step_y * @as(i32, @intCast(x + 1));
            const at = down >> 6;
            const a = if (at >= 0) left - @as(usize, @intCast(at)) else left + @as(usize, @intCast(-at));
            p.* = mix(a[0], (a - 1)[0], down & 0x3E);
        }
        if (crossing == width) continue;
        const from: usize = @intCast(base + @as(i32, @intCast(crossing)) * spacing);
        if (!doubles_top) blend(row[crossing..], center + from, share) else for (row[crossing..], 0..) |*p, i| {
            p.* = mix(center[from + i * 2], center[from + i * 2 + 1], share);
        }
    }
}

pub fn palette(area: *const Area, colors: *const [8]u16, indices: []const u8) void {
    for (0..area.height) |y| for (area.row(y), indices[y * area.width ..][0..area.width]) |*p, i| {
        p.* = colors[i & 7];
    };
}

pub const Luma = struct { samples: [*]const u16, stride: usize, width: usize, height: usize, half_x: u1, half_y: u1 };

pub fn lumaOffsets(out: *[1024]i32, luma: Luma, width: usize, height: usize) void {
    const shift: u3 = @as(u3, 3) - luma.half_x - luma.half_y;
    const known_width = @min(width, luma.width);
    const known_height = @min(height, luma.height);
    var total: i32 = 0;
    for (0..height) |y| {
        const row = out[y * width ..][0..width];
        if (y >= known_height) {
            @memcpy(row, out[(y - 1) * width ..][0..width]);
        } else {
            const line = luma.samples + (y << luma.half_y) * luma.stride;
            const other = if (luma.half_y == 1) line + luma.stride else line;
            for (row[0..known_width], 0..) |*o, x| {
                const at = x << luma.half_x;
                var sum: i32 = line[at];
                if (luma.half_x == 1) sum += line[at + 1];
                if (luma.half_y == 1) sum += other[at];
                if (luma.half_x & luma.half_y == 1) sum += other[at + 1];
                o.* = sum << shift;
            }
            @memset(row[known_width..], row[known_width - 1]);
        }
        for (row) |v| total += v;
    }
    const count: i32 = @intCast(width * height);
    const mean = @divTrunc(total + (count >> 1), count);
    for (out[0 .. width * height]) |*o| o.* -= mean;
}

pub fn addLuma(area: *const Area, offsets: *const [1024]i32, alpha: i32) void {
    const dc = ints(area.dst[0]);
    for (0..area.height) |y| {
        const row = area.row(y);
        var x: usize = 0;
        while (x < area.width) : (x += 4) {
            const v = @as(Ints, offsets[y * area.width + x ..][0..4].*) *% ints(alpha);
            const magnitude = @as(Ints, @intCast(@abs(v))) +% ints(32) >> @splat(6);
            const signed = @select(i32, v < ints(0), -%magnitude, magnitude);
            store(row[x..].ptr, clamped(dc +% signed, area.max));
        }
    }
}
