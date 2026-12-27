//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");
const tables = @import("tables.zig");
const SymbolReader = @import("SymbolReader.zig");
const Coefficients = @import("probabilities.zig").Coefficients;
const TxType = tables.TxType;

pub const Quantizer = struct { dc: u32, ac: u32, weights: ?*const [1024]u8, max: u32 };

pub const Residual = struct { end: usize, last_row: usize, context: u8 };

pub const Scratch = struct {
    levels: [32 * 34 + 64]u8,
    coefficients: [1024]i32 align(32),
};

const scans = blk: {
    @setEvalBranchQuota(100000);
    var out: [19][]const u16 = undefined;
    for (&out, tables.tx_sizes) |*scan, tx| scan.* = &Scan(@min(tx.log_w, 3), @min(tx.log_h, 3)).order;
    break :blk out;
};

fn Scan(comptime log_w: u3, comptime log_h: u3) type {
    return struct {
        const width = @as(usize, 4) << log_w;
        const height = @as(usize, 4) << log_h;
        const order = make();

        fn make() [width * height]u16 {
            @setEvalBranchQuota(100000);
            var out: [width * height]u16 = undefined;
            var n: usize = 0;
            for (0..width + height - 1) |diagonal| {
                const first: usize = if (diagonal >= height) diagonal - height + 1 else 0;
                const last: usize = @min(diagonal, width - 1);
                const rises = if (width == height) diagonal % 2 == 0 else width > height;
                for (0..last - first + 1) |i| {
                    const x = if (rises) first + i else last - i;
                    out[n] = @intCast(x * height + diagonal - x);
                    n += 1;
                }
            }
            return out;
        }
    };
}

fn readEnd(r: *SymbolReader, c: *Coefficients, tx: *const tables.Tx, area: u3, plane: u1, is_line: u1) usize {
    var end: usize = switch (area) {
        0 => r.symbol(&c.end_16[plane][is_line], 4),
        1 => r.symbol(&c.end_32[plane][is_line], 5),
        2 => r.symbol(&c.end_64[plane][is_line], 6),
        3 => r.symbol(&c.end_128[plane][is_line], 7),
        4 => r.symbol(&c.end_256[plane][is_line], 8),
        5 => r.symbol(&c.end_512[plane], 9),
        else => r.symbol(&c.end_1024[plane], 10),
    };
    if (end > 1) {
        const bin: u5 = @intCast(end - 2);
        const high = r.flag(&c.end_high_bit[tx.context][plane][bin]);
        end = ((@as(usize, high) | 2) << bin) | r.bits(bin);
    }
    return end;
}

const Levels = struct { at: [*]u8, stride: usize };

inline fn magnitudeOf(l: Levels, comptime class: tables.TxClass) u32 {
    var sum = @as(u32, l.at[1]) + l.at[l.stride];
    sum += if (class == .both) l.at[l.stride + 1] else l.at[2];
    return sum;
}

inline fn lowContext(l: Levels, comptime class: tables.TxClass, near: u32, offsets: *const [5][5]u8, x: usize, y: usize) usize {
    var sum = near;
    const offset: usize = if (class == .both) offsets[@min(y, 4)][@min(x, 4)] else if (y > 1) 36 else 26 + y * 5;
    sum += if (class == .both) @as(u32, l.at[2]) + l.at[2 * l.stride] else @as(u32, l.at[3]) + l.at[4];
    return offset + if (sum > 512) 4 else (sum + 64) >> 7;
}

fn highOffset(near: u32) usize {
    const m = near & 63;
    return if (m > 12) 6 else (m + 1) >> 1;
}

const Tokens = struct { dc: u32, next: usize };

fn readTokens(
    r: *SymbolReader,
    c: *Coefficients,
    size: u8,
    plane: u1,
    comptime class: tables.TxClass,
    end: usize,
    s: *Scratch,
) Tokens {
    const tx = &tables.tx_sizes[size];
    const log_w: u3 = @min(tx.log_w, 3);
    const log_h: u3 = @min(tx.log_h, 3);
    const last_cdf = &c.last_token[tx.context][plane];
    const low_cdf = &c.token[tx.context][plane];
    const high_cdf = &c.high_token[@min(tx.context, 3)][plane];
    const scan = scans[size];
    const offsets = &tables.low_contexts[if (size < 5) 0 else if (size & 1 == 0) 1 else 2];
    const stride: usize = if (class == .both) @as(usize, 4) << log_h else 16;
    const shift: u4 = @as(u4, 2) + if (class == .vertical) log_w else log_h;
    const mask = (@as(usize, 1) << shift) - 1;
    const columns = if (class == .horizontal) @as(usize, 4) << log_h else @as(usize, 4) << log_w;
    @memset(s.levels[0 .. stride * (columns + 2)], 0);

    const area = @as(u5, log_w) + log_h;
    var next: usize = 0;
    var i = end;
    while (i > 0) : (i -= 1) {
        const at = if (class == .both) scan[i] else i;
        const x = if (class == .both) at >> shift else at & mask;
        const y = if (class == .both) at & mask else at >> shift;
        const place = if (class == .vertical) x << (@as(u4, log_h) + 2) | y else at;
        const l: Levels = .{ .at = s.levels[(if (class == .both) at else x * stride + y)..].ptr, .stride = stride };
        const is_far = if (class == .both) (x | y) > 1 else y != 0;
        var token: u32 = undefined;
        var near: u32 = 0;
        if (i == end) {
            const context = 1 + @as(usize, @intFromBool(end > @as(usize, 2) << area)) + @intFromBool(end > @as(usize, 4) << area);
            token = @as(u32, r.symbol(&last_cdf[context], 2)) + 1;
        } else {
            near = magnitudeOf(l, class);
            token = r.symbol(&low_cdf[lowContext(l, class, near, offsets, x, y)], 3);
        }
        if (token == 3) {
            token = r.highToken(&high_cdf[@as(usize, if (is_far) 14 else 7) + highOffset(near)]);
            l.at[0] = @intCast(token + (3 << 6));
        } else l.at[0] = @intCast(token * 0x41);
        if (token != 0) {
            s.coefficients[place] = @intCast(token << 11 | next);
            next = place;
        }
    }
    const l: Levels = .{ .at = &s.levels, .stride = stride };
    const near = magnitudeOf(l, class);
    const context = if (class == .both) 0 else lowContext(l, class, near, offsets, 0, 0);
    var dc: u32 = r.symbol(&low_cdf[context], 3);
    if (dc == 3) dc = r.highToken(&high_cdf[highOffset(near)]);
    return .{ .dc = dc, .next = next };
}

fn scaled(r: *SymbolReader, token: u32, quantizer: u32, weight: ?u8, shift: u2, max: u32, total: *u32) i32 {
    const sign: u1 = @intCast(total.* >> 31);
    var level = token;
    if (level == 15) level = (r.golomb() + 15) & 0xFFFFF;
    total.* = (total.* & 0x7FFFFFFF) + level;
    const step = if (weight) |w| (quantizer * w + 16) >> 5 else quantizer;
    const value: i32 = @intCast(@min(((step *% level) & 0xFFFFFF) >> shift, max + sign));
    return if (sign == 1) -value else value;
}

pub const Input = struct {
    size: u8,
    kind: TxType,
    plane: u1,
    sign_context: usize,
    quantizer: *const Quantizer,
};

pub fn read(r: *SymbolReader, c: *Coefficients, in: Input, s: *Scratch) Residual {
    const tx = &tables.tx_sizes[in.size];
    const log_w: u3 = @min(tx.log_w, 3);
    const log_h: u3 = @min(tx.log_h, 3);
    const class = in.kind.class();
    const end = readEnd(r, c, tx, log_w + log_h, in.plane, @intFromBool(class != .both));
    const tokens: Tokens = if (end == 0) .{ .dc = readOnlyToken(r, c, tx, in.plane), .next = 0 } else switch (class) {
        inline else => |k| readTokens(r, c, in.size, in.plane, k, end, s),
    };
    const q = in.quantizer;
    const weights = if (@backingInt(in.kind) < @backingInt(TxType.identity)) q.weights else null;
    const shift: u2 = @intCast(tx.context -| 2);
    var total: u32 = 0;
    var context: u8 = 0x40;
    if (tokens.dc != 0) {
        const sign = r.flag(&c.dc_sign[in.plane][in.sign_context]);
        context = if (sign == 1) 0 else 0x80;
        total = @as(u32, sign) << 31;
        s.coefficients[0] = scaled(r, tokens.dc, q.dc, if (weights) |w| w[0] else null, shift, q.max, &total);
    }
    const mask = (@as(usize, 4) << log_h) - 1;
    var last_row: usize = 0;
    var at = tokens.next;
    while (at != 0) {
        const packed_token: u32 = @intCast(s.coefficients[at]);
        total |= @as(u32, r.bit()) << 31;
        s.coefficients[at] = scaled(r, packed_token >> 11, q.ac, if (weights) |w| w[at] else null, shift, q.max, &total);
        last_row = @max(last_row, at & mask);
        at = packed_token & 0x3FF;
    }
    return .{ .end = end, .last_row = last_row, .context = context | @as(u8, @intCast(@min(total, 63))) };
}

fn readOnlyToken(r: *SymbolReader, c: *Coefficients, tx: *const tables.Tx, plane: u1) u32 {
    const token = @as(u32, r.symbol(&c.last_token[tx.context][plane][0], 2)) + 1;
    return if (token == 3) r.highToken(&c.high_token[@min(tx.context, 3)][plane][0]) else token;
}
