//! Predicting blocks from their neighbours in the same frame, and from other frames.
const std = @import("std");
const tables = @import("tables.zig");

pub const Mode = enum(u8) {
    dc,
    vertical,
    horizontal,
    d45,
    d135,
    d117,
    d153,
    d207,
    d63,
    true_motion,
    nearest,
    near,
    zero,
    new,

    pub fn isInter(m: Mode) bool {
        return @backingInt(m) >= @backingInt(Mode.nearest);
    }
};

/// What surrounds a block. `above` starts with the pixel to its upper left.
pub const Edges = struct {
    above: [65]u8 = undefined,
    left: [32]u8 = undefined,
    has_above: bool,
    has_left: bool,
};

inline fn avg2(a: u32, b: u32) u8 {
    return @intCast((a + b + 1) >> 1);
}

inline fn avg3(a: u32, b: u32, c: u32) u8 {
    return @intCast((a + 2 * b + c + 2) >> 2);
}

pub fn intra(mode: Mode, size: u2, e: *const Edges, out: [*]u8, stride: usize) void {
    switch (size) {
        inline else => |s| intraSized(@as(usize, 4) << s, mode, e, out, stride),
    }
}

fn intraSized(comptime n: usize, mode: Mode, e: *const Edges, out: [*]u8, stride: usize) void {
    const above = e.above[1..];
    const corner = e.above[0];
    const left = &e.left;
    const Row = [n]u8;
    switch (mode) {
        .dc => {
            var sum: u32 = 0;
            if (e.has_above) for (above[0..n]) |v| {
                sum += v;
            };
            if (e.has_left) for (left[0..n]) |v| {
                sum += v;
            };
            const count = @as(u32, n) * (@as(u32, @intFromBool(e.has_above)) + @intFromBool(e.has_left));
            const value: u8 = if (count == 0) 128 else @intCast((sum + count / 2) / count);
            for (0..n) |r| out[r * stride ..][0..n].* = @splat(value);
        },
        .vertical => for (0..n) |r| {
            out[r * stride ..][0..n].* = above[0..n].*;
        },
        .horizontal => for (0..n) |r| {
            out[r * stride ..][0..n].* = @splat(left[r]);
        },
        .true_motion => {
            const V = @Vector(n, i16);
            const a: V = @as(@Vector(n, u8), above[0..n].*);
            for (0..n) |r| {
                const v = a + @as(V, @splat(@as(i16, left[r]) - corner));
                out[r * stride ..][0..n].* = @as(@Vector(n, u8), @intCast(std.math.clamp(v, @as(V, @splat(0)), @as(V, @splat(255)))));
            }
        },
        .d45 => {
            var line: [2 * n]u8 = @splat(if (n == 4) above[7] else above[n - 1]);
            for (0..if (n == 4) 6 else n - 1) |x| line[x] = avg3(above[x], above[x + 1], above[x + 2]);
            for (0..n) |r| out[r * stride ..][0..n].* = line[r..][0..n].*;
        },
        .d63 => {
            const last = above[n - 1];
            var even: [2 * n]u8 = @splat(last);
            var odd: [2 * n]u8 = @splat(last);
            for (0..if (n == 4) n + 1 else n) |c| {
                even[c] = avg2(above[c], above[c + 1]);
                odd[c] = avg3(above[c], above[c + 1], above[c + 2]);
            }
            for (0..n / 2) |i| {
                for ([_]*[2 * n]u8{ &even, &odd }, 0..) |line, k| {
                    var row: Row = line[i..][0..n].*;
                    if (n > 4 and i > 0) @memset(row[n - 1 - i ..], last);
                    out[(2 * i + k) * stride ..][0..n].* = row;
                }
            }
        },
        .d207 => {
            var line: [3 * n]u8 = @splat(left[n - 1]);
            for (0..n - 1) |r| {
                line[2 * r] = avg2(left[r], left[r + 1]);
                line[2 * r + 1] = avg3(left[r], left[r + 1], left[@min(r + 2, n - 1)]);
            }
            for (0..n) |r| out[r * stride ..][0..n].* = line[2 * r ..][0..n].*;
        },
        .d135, .d117, .d153 => {
            // The edge from the lower left over the corner to the upper right.
            var edge: [2 * n + 1]u8 = undefined;
            for (0..n) |i| edge[n - 1 - i] = left[i];
            edge[n] = corner;
            edge[n + 1 ..].* = above[0..n].*;
            var smooth: [2 * n + 1]u8 = undefined;
            for (1..2 * n) |i| smooth[i] = avg3(edge[i - 1], edge[i], edge[i + 1]);
            if (mode == .d135) {
                for (0..n) |r| out[r * stride ..][0..n].* = smooth[n - r ..][0..n].*;
            } else if (mode == .d117) {
                var rows: [2][n + n / 2]u8 = undefined;
                const start = n / 2;
                for (0..n) |c| {
                    rows[0][start + c] = avg2(edge[n + c], edge[n + 1 + c]);
                    rows[1][start + c] = smooth[n + c];
                }
                for (0..n / 2 - 1) |i| {
                    rows[0][start - 1 - i] = smooth[n - 1 - 2 * i];
                    rows[1][start - 1 - i] = smooth[n - 2 - 2 * i];
                }
                for (0..n) |r| out[r * stride ..][0..n].* = rows[r & 1][start - r / 2 ..][0..n].*;
            } else {
                // The rows are windows of one line, two apart.
                var line: [3 * n]u8 = undefined;
                for (0..n) |i| {
                    line[2 * i] = avg2(edge[i], edge[i + 1]);
                    line[2 * i + 1] = smooth[i + 1];
                }
                for (0..n - 2) |c| line[2 * n + c] = smooth[n + 1 + c];
                for (0..n) |r| out[r * stride ..][0..n].* = line[2 * (n - 1 - r) ..][0..n].*;
            }
        },
        else => unreachable,
    }
}

pub const Plane = struct {
    data: [*]u8,
    stride: usize,
    width: u32,
    height: u32,
};

pub const Source = struct {
    pixels: [*]const u8,
    stride: usize,
};

/// Position and step in sixteenths of a pixel.
pub const Motion = struct { x: i32, y: i32, step_x: i32 = 16, step_y: i32 = 16 };

const max_reach = 64 * 2 + 16;
pub const Scratch = [max_reach * max_reach]u8;

/// Predicts a block from another frame, whose edge pixels continue forever.
pub fn inter(from: Plane, m: Motion, w: usize, h: usize, filter: u8, average: bool, out: [*]u8, stride: usize, scratch: *Scratch) void {
    const scaled = m.step_x != 16 or m.step_y != 16;
    const fx: usize = @intCast(m.x & 15);
    const fy: usize = @intCast(m.y & 15);
    const x = (m.x >> 4) - 3;
    const y = (m.y >> 4) - 3;
    const need_w: i32 = ((@as(i32, @intCast(w)) - 1) * m.step_x + @as(i32, @intCast(fx)) >> 4) + 8;
    const need_h: i32 = ((@as(i32, @intCast(h)) - 1) * m.step_y + @as(i32, @intCast(fy)) >> 4) + 8;
    var src: Source = undefined;
    if (x >= 0 and y >= 0 and x + need_w <= from.width and y + need_h <= from.height) {
        src = .{ .pixels = from.data + @as(usize, @intCast(y)) * from.stride + @as(usize, @intCast(x)), .stride = from.stride };
    } else {
        const right: i32 = @intCast(from.width - 1);
        const bottom: i32 = @intCast(from.height - 1);
        const before: usize = @intCast(std.math.clamp(-x, 0, need_w));
        const inside: usize = @intCast(std.math.clamp(right + 1 - @max(x, 0), 0, need_w - @as(i32, @intCast(before))));
        const start: usize = @intCast(std.math.clamp(x, 0, right));
        for (0..@intCast(need_h)) |r| {
            const row = from.data + @as(usize, @intCast(std.math.clamp(y + @as(i32, @intCast(r)), 0, bottom))) * from.stride;
            const to = scratch[r * max_reach ..][0..@intCast(need_w)];
            @memset(to[0..before], row[0]);
            @memcpy(to[before..][0..inside], row[start..][0..inside]);
            @memset(to[before + inside ..], row[@intCast(right)]);
        }
        src = .{ .pixels = scratch, .stride = max_reach };
    }
    const kernels = &tables.kernels[filter];
    if (scaled) {
        if (average) scaledBlock(true, src, m, fx, fy, w, h, kernels, out, stride) else scaledBlock(false, src, m, fx, fy, w, h, kernels, out, stride);
        return;
    }
    switch (w) {
        inline 4, 8, 16, 32, 64 => |width| {
            if (average) block(width, true, src, fx, fy, h, kernels, out, stride) else block(width, false, src, fx, fy, h, kernels, out, stride);
        },
        else => unreachable,
    }
}

inline fn put(comptime w: usize, comptime average: bool, to: *[w]u8, v: @Vector(w, u8)) void {
    const Wide = @Vector(w, u16);
    to.* = if (average) @as(@Vector(w, u8), @intCast((@as(Wide, v) + @as(Wide, @as(@Vector(w, u8), to.*)) + @as(Wide, @splat(1))) >> @splat(1))) else v;
}

/// Applies a filter to eight neighbours `step` apart.
inline fn convolve(comptime w: usize, src: [*]const u8, step: usize, kernel: *const [8]i16) @Vector(w, u8) {
    const V = @Vector(w, i32);
    var sum: V = @splat(64);
    inline for (0..8) |k| {
        const v: @Vector(w, u8) = src[k * step ..][0..w].*;
        sum += @as(V, v) * @as(V, @splat(@as(i32, kernel[k])));
    }
    return @intCast(std.math.clamp(sum >> @splat(7), @as(V, @splat(0)), @as(V, @splat(255))));
}

fn block(comptime w: usize, comptime average: bool, src: Source, fx: usize, fy: usize, h: usize, kernels: *const [16][8]i16, out: [*]u8, stride: usize) void {
    const lanes = @min(w, 16);
    const s = src.stride;
    if (fx == 0 and fy == 0) {
        for (0..h) |r| put(w, average, out[r * stride ..][0..w], src.pixels[(r + 3) * s + 3 ..][0..w].*);
    } else if (fy == 0) {
        for (0..h) |r| {
            comptime var x = 0;
            inline while (x < w) : (x += lanes) put(lanes, average, out[r * stride + x ..][0..lanes], convolve(lanes, src.pixels + (r + 3) * s + x, 1, &kernels[fx]));
        }
    } else if (fx == 0) {
        for (0..h) |r| {
            comptime var x = 0;
            inline while (x < w) : (x += lanes) put(lanes, average, out[r * stride + x ..][0..lanes], convolve(lanes, src.pixels + r * s + 3 + x, s, &kernels[fy]));
        }
    } else {
        var middle: [(64 + 7) * w]u8 = undefined;
        for (0..h + 7) |r| {
            comptime var x = 0;
            inline while (x < w) : (x += lanes) middle[r * w + x ..][0..lanes].* = convolve(lanes, src.pixels + r * s + x, 1, &kernels[fx]);
        }
        for (0..h) |r| {
            comptime var x = 0;
            inline while (x < w) : (x += lanes) put(lanes, average, out[r * stride + x ..][0..lanes], convolve(lanes, @as([*]const u8, &middle) + r * w + x, w, &kernels[fy]));
        }
    }
}

fn scaledBlock(comptime average: bool, src: Source, m: Motion, fx: usize, fy: usize, w: usize, h: usize, kernels: *const [16][8]i16, out: [*]u8, stride: usize) void {
    var middle: [max_reach * 64]u8 = undefined;
    const step_x: usize = @intCast(m.step_x);
    const step_y: usize = @intCast(m.step_y);
    const rows = ((h - 1) * step_y + fy >> 4) + 8;
    for (0..rows) |r| for (0..w) |c| {
        const at = fx + c * step_x;
        middle[r * 64 + c] = convolve(1, src.pixels + r * src.stride + (at >> 4), 1, &kernels[at & 15])[0];
    };
    for (0..h) |r| for (0..w) |c| {
        const at = fy + r * step_y;
        put(1, average, out[r * stride + c ..][0..1], convolve(1, @as([*]const u8, &middle) + (at >> 4) * 64 + c, 64, &kernels[at & 15]));
    };
}
