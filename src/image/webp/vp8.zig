//! Decodes the key frames of VP8 to exactly what libwebp makes of them, whose method this follows.
//! Copyright 2010 Google Inc. All Rights Reserved.
//! Use of this source code is governed by a BSD-style license, https://chromium.googlesource.com/webm/libwebp/+/main/COPYING.

const std = @import("std");
const Allocator = std.mem.Allocator;
const filters = @import("filters.zig");
const predict = @import("predict.zig");
const tables = @import("tables.zig");

pub const Error = error{InvalidWebp} || Allocator.Error;

pub const Planes = struct {
    width: usize,
    height: usize,
    rows: usize,
    stride: usize,
    memory: []u8,
    y: []u8,
    u: []u8,
    v: []u8,

    pub fn deinit(p: Planes, gpa: Allocator) void {
        gpa.free(p.memory);
    }

    fn init(gpa: Allocator, width: usize, height: usize) Allocator.Error!Planes {
        const stride = std.mem.alignForward(usize, width, 16);
        const luma = stride * std.mem.alignForward(usize, height, 16);
        const memory = try gpa.alloc(u8, luma + luma / 2);
        return .{
            .width = width,
            .height = height,
            .rows = 0,
            .stride = stride,
            .memory = memory,
            .y = memory[0..luma],
            .u = memory[luma..][0 .. luma / 4],
            .v = memory[luma + luma / 4 ..],
        };
    }
};

const Bits = struct {
    data: []const u8,
    value: u64 = 0,
    range: u32 = 254,
    left: i32 = -8,
    ended: bool = false,

    fn fill(b: *Bits) void {
        @branchHint(.unlikely);
        if (b.data.len >= 8) {
            b.value = b.value << 56 | std.mem.readInt(u64, b.data[0..8], .big) >> 8;
            b.left += 56;
            b.data = b.data[7..];
        } else if (b.data.len > 0) {
            b.value = b.value << 8 | b.data[0];
            b.left += 8;
            b.data = b.data[1..];
        } else if (!b.ended) {
            b.value <<= 8;
            b.left += 8;
            b.ended = true;
        } else b.left = 0;
    }

    inline fn bit(b: *Bits, probability: u8) u1 {
        var range = b.range;
        if (b.left < 0) b.fill();
        const at: u6 = @intCast(b.left);
        const split = range * probability >> 8;
        const is_one = @as(u32, @truncate(b.value >> at)) > split;
        if (is_one) {
            range -= split;
            b.value -%= @as(u64, split + 1) << at;
        } else range = split + 1;
        const shift: u3 = @truncate(7 ^ (31 - @clz(range)));
        b.left -= shift;
        b.range = (range << shift) - 1;
        return @intFromBool(is_one);
    }

    inline fn signed(b: *Bits, v: i32) i32 {
        if (b.left < 0) b.fill();
        const at: u6 = @intCast(b.left);
        const split = b.range >> 1;
        const is_negative = @as(u32, @truncate(b.value >> at)) > split;
        b.left -= 1;
        if (is_negative) {
            b.range -= 1;
            b.value -%= @as(u64, split + 1) << at;
        }
        b.range |= 1;
        return if (is_negative) -v else v;
    }

    fn number(b: *Bits, count: u4) u8 {
        var v: u8 = 0;
        for (0..count) |_| v = v << 1 | b.bit(128);
        return v;
    }

    fn signedNumber(b: *Bits, count: u4) i32 {
        const v: i32 = b.number(count);
        return if (b.bit(128) == 1) -v else v;
    }

    fn optional(b: *Bits, count: u4) i32 {
        return if (b.bit(128) == 1) b.signedNumber(count) else 0;
    }
};

const Segments = struct {
    used: bool = false,
    mapped: bool = false,
    absolute: bool = true,
    quantizers: [4]i32 = @splat(0),
    strengths: [4]i32 = @splat(0),
    probabilities: [3]u8 = @splat(255),

    fn read(b: *Bits) Segments {
        var s: Segments = .{ .used = b.bit(128) == 1 };
        if (!s.used) return s;
        s.mapped = b.bit(128) == 1;
        if (b.bit(128) == 1) {
            s.absolute = b.bit(128) == 1;
            for (&s.quantizers) |*q| q.* = b.optional(7);
            for (&s.strengths) |*f| f.* = b.optional(6);
        }
        if (s.mapped) for (&s.probabilities) |*p| {
            p.* = if (b.bit(128) == 1) b.number(8) else 255;
        };
        return s;
    }
};

const Smoothing = struct {
    simple: bool,
    level: i32,
    sharpness: u8,
    key_change: i32 = 0,
    small_change: i32 = 0,

    fn read(b: *Bits) Smoothing {
        var s: Smoothing = .{ .simple = b.bit(128) == 1, .level = b.number(6), .sharpness = b.number(3) };
        if (b.bit(128) == 0) return s;
        if (b.bit(128) == 0) return s;
        var changes: [8]i32 = undefined;
        for (&changes) |*c| c.* = b.optional(6);
        s.key_change = changes[0];
        s.small_change = changes[4];
        return s;
    }

    fn strength(s: Smoothing, segments: Segments, segment: usize, small: bool) filters.Strength {
        var level = if (!segments.used) s.level else segments.strengths[segment] + if (segments.absolute) 0 else s.level;
        level += s.key_change;
        if (small) level += s.small_change;
        level = std.math.clamp(level, 0, 63);
        if (level == 0) return .{};
        var inner = level;
        if (s.sharpness > 0) inner = @min(if (s.sharpness > 4) inner >> 2 else inner >> 1, 9 - @as(i32, s.sharpness));
        inner = @max(inner, 1);
        return .{ .limit = @intCast(2 * level + inner), .inner = @intCast(inner), .high = if (level >= 40) 2 else if (level >= 15) 1 else 0 };
    }
};

const Steps = struct {
    luma: [2]i32,
    means: [2]i32,
    chroma: [2]i32,

    fn readAll(b: *Bits, segments: Segments) [4]Steps {
        const base: i32 = b.number(7);
        var changes: [5]i32 = undefined;
        for (&changes) |*c| c.* = b.optional(4);
        var out: [4]Steps = undefined;
        for (&out, segments.quantizers) |*s, own| {
            const q = if (!segments.used) base else own + if (segments.absolute) 0 else base;
            s.* = .{
                .luma = .{ dc(q + changes[0], 127), ac(q) },
                .means = .{ dc(q + changes[1], 127) * 2, @max(8, ac(q + changes[2]) * 101581 >> 16) },
                .chroma = .{ dc(q + changes[3], 117), ac(q + changes[4]) },
            };
        }
        return out;
    }

    fn dc(q: i32, max: i32) i32 {
        return tables.dc_steps[@intCast(std.math.clamp(q, 0, max))];
    }

    fn ac(q: i32) i32 {
        return tables.ac_steps[@intCast(std.math.clamp(q, 0, 127))];
    }
};

const Block = struct {
    small: bool,
    modes: [16]predict.Mode,
    chroma: predict.Mode,
    segment: u2,
    skipped: bool,
};

const Neighbour = struct { filled: u8 = 0, has_mean: u1 = 0 };

const Residue = struct {
    coefficients: [384]i16 align(32),
    luma: u32,
    chroma: u32,
};

const Decoder = struct {
    modes: Bits,
    parts: [8]Bits,
    last_part: usize,
    segments: Segments,
    smoothing: Smoothing,
    steps: [4]Steps,
    probabilities: tables.Coefficients,
    skip_probability: ?u8,
    strengths: [4][2]filters.Strength,

    fn init(data: []const u8) error{InvalidWebp}!Decoder {
        const first_len = std.mem.readInt(u24, data[0..3], .little) >> 5;
        const body = data[header_len..];
        if (first_len > body.len) return error.InvalidWebp;
        var d: Decoder = undefined;
        d.modes = .{ .data = body[0..first_len] };
        const b = &d.modes;
        _ = b.number(2);
        d.segments = .read(b);
        d.smoothing = .read(b);
        d.last_part = (@as(usize, 1) << @intCast(b.number(2))) - 1;
        if (b.ended) return error.InvalidWebp;
        try d.split(body[first_len..]);
        d.steps = Steps.readAll(b, d.segments);
        _ = b.bit(128);
        const defaults: *const [1056]u8 = @ptrCast(&tables.default_coefficients);
        const updates: *const [1056]u8 = @ptrCast(&tables.coefficient_updates);
        const own: *[1056]u8 = @ptrCast(&d.probabilities);
        for (own, defaults, updates) |*p, default, update| p.* = if (b.bit(update) == 1) b.number(8) else default;
        d.skip_probability = if (b.bit(128) == 1) b.number(8) else null;
        for (&d.strengths, 0..) |*s, i| s.* = .{ d.smoothing.strength(d.segments, i, false), d.smoothing.strength(d.segments, i, true) };
        return d;
    }

    fn split(d: *Decoder, data: []const u8) error{InvalidWebp}!void {
        if (data.len <= 3 * d.last_part) return error.InvalidWebp;
        var rest = data[3 * d.last_part ..];
        for (0..d.last_part) |i| {
            const len = @min(rest.len, std.mem.readInt(u24, data[3 * i ..][0..3], .little));
            d.parts[i] = .{ .data = rest[0..len] };
            rest = rest[len..];
        }
        d.parts[d.last_part] = .{ .data = rest };
    }

    fn block(d: *Decoder, above: *[4]predict.Mode, before: *[4]predict.Mode) Block {
        const b = &d.modes;
        var out: Block = undefined;
        out.segment = 0;
        if (d.segments.mapped) {
            const p = d.segments.probabilities;
            out.segment = if (b.bit(p[0]) == 0) b.bit(p[1]) else 2 + @as(u2, b.bit(p[2]));
        }
        out.skipped = if (d.skip_probability) |p| b.bit(p) == 1 else false;
        out.small = b.bit(145) == 0;
        if (out.small) {
            for (before, 0..) |*left, y| {
                var mode = left.*;
                for (above, 0..) |*top, x| {
                    mode = smallMode(b, &tables.modes[@backingInt(top.*)][@backingInt(mode)]);
                    top.* = mode;
                    out.modes[y * 4 + x] = mode;
                }
                left.* = mode;
            }
        } else {
            const mode: predict.Mode = if (b.bit(156) == 1) (if (b.bit(128) == 1) .motion else .horizontal) else if (b.bit(163) == 1) .vertical else .mean;
            out.modes[0] = mode;
            above.* = @splat(mode);
            before.* = @splat(mode);
        }
        out.chroma = if (b.bit(142) == 0) .mean else if (b.bit(114) == 0) .vertical else if (b.bit(183) == 1) .motion else .horizontal;
        return out;
    }

    fn residue(d: *Decoder, b: *Bits, of: Block, above: *Neighbour, before: *Neighbour, out: *Residue) void {
        const steps = &d.steps[of.segment];
        @memset(&out.coefficients, 0);
        out.luma = 0;
        out.chroma = 0;
        var first: usize = 0;
        if (!of.small) {
            var means: [16]i16 = @splat(0);
            const len = coefficients(b, &d.probabilities[1], @as(usize, above.has_mean) + before.has_mean, steps.means, 0, &means);
            above.has_mean = @intFromBool(len > 0);
            before.has_mean = above.has_mean;
            spreadMeans(&means, len, &out.coefficients);
            first = 1;
        }
        const luma = &d.probabilities[if (of.small) 3 else 0];
        for (0..4) |y| for (0..4) |x| {
            const values = out.coefficients[(y * 4 + x) * 16 ..][0..16];
            const top = @as(u8, 1) << @intCast(x);
            const left = @as(u8, 1) << @intCast(y);
            const context = @intFromBool(above.filled & top != 0) + @as(usize, @intFromBool(before.filled & left != 0));
            const len = coefficients(b, luma, context, steps.luma, first, values);
            mark(&above.filled, top, len > first);
            mark(&before.filled, left, len > first);
            out.luma = out.luma << 2 | kindOf(len, values[0]);
        };
        for (0..2) |plane| for (0..2) |y| for (0..2) |x| {
            const values = out.coefficients[(16 + plane * 4 + y * 2 + x) * 16 ..][0..16];
            const top = @as(u8, 16) << @intCast(plane * 2 + x);
            const left = @as(u8, 16) << @intCast(plane * 2 + y);
            const context = @intFromBool(above.filled & top != 0) + @as(usize, @intFromBool(before.filled & left != 0));
            const len = coefficients(b, &d.probabilities[2], context, steps.chroma, 0, values);
            mark(&above.filled, top, len > 0);
            mark(&before.filled, left, len > 0);
            out.chroma = out.chroma << 2 | kindOf(len, values[0]);
        };
    }
};

fn mark(filled: *u8, place: u8, on: bool) void {
    if (on) filled.* |= place else filled.* &= ~place;
}

fn kindOf(len: usize, first: i16) u32 {
    return if (len > 3) 3 else if (len > 1) 2 else @intFromBool(first != 0);
}

fn smallMode(b: *Bits, p: *const [9]u8) predict.Mode {
    if (b.bit(p[0]) == 0) return .mean;
    if (b.bit(p[1]) == 0) return .motion;
    if (b.bit(p[2]) == 0) return .vertical;
    if (b.bit(p[3]) == 0) {
        if (b.bit(p[4]) == 0) return .horizontal;
        return if (b.bit(p[5]) == 0) .down_right else .vertical_right;
    }
    if (b.bit(p[6]) == 0) return .down_left;
    if (b.bit(p[7]) == 0) return .vertical_left;
    return if (b.bit(p[8]) == 0) .horizontal_down else .horizontal_up;
}

const zigzag = [16]u8{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };
const bands = [17]u8{ 0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0 };
const long_tails = [4][]const u8{
    &.{ 173, 148, 140 },
    &.{ 176, 155, 140, 135 },
    &.{ 180, 157, 141, 134, 130 },
    &.{ 254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129 },
};

fn coefficients(source: *Bits, probabilities: *const [8][3][11]u8, context: usize, steps: [2]i32, first: usize, out: *[16]i16) usize {
    var b = source.*;
    defer source.* = b;
    var n = first;
    var p = &probabilities[bands[n]][context];
    while (n < 16) {
        if (b.bit(p[0]) == 0) return n;
        while (b.bit(p[1]) == 0) {
            n += 1;
            if (n == 16) return 16;
            p = &probabilities[bands[n]][0];
        }
        const next = &probabilities[bands[n + 1]];
        var v: i32 = 1;
        if (b.bit(p[2]) == 0) {
            p = &next[1];
        } else {
            v = large(&b, p);
            p = &next[2];
        }
        out[zigzag[n]] = @truncate(b.signed(v) * steps[@intFromBool(n > 0)]);
        n += 1;
    }
    return 16;
}

fn large(b: *Bits, p: *const [11]u8) i32 {
    if (b.bit(p[3]) == 0) {
        if (b.bit(p[4]) == 0) return 2;
        return 3 + @as(i32, b.bit(p[5]));
    }
    if (b.bit(p[6]) == 0) {
        if (b.bit(p[7]) == 0) return 5 + @as(i32, b.bit(159));
        const high: i32 = b.bit(165);
        return 7 + 2 * high + b.bit(145);
    }
    const high = b.bit(p[8]);
    const kind = @as(u2, high) * 2 + b.bit(p[9 + @as(usize, high)]);
    var v: i32 = 0;
    for (long_tails[kind]) |tail| v = v * 2 + b.bit(tail);
    return v + 3 + (@as(i32, 8) << kind);
}

fn spreadMeans(in: *const [16]i16, len: usize, out: *[384]i16) void {
    if (len <= 1) {
        const mean: i16 = @intCast((@as(i32, in[0]) + 3) >> 3);
        for (0..16) |i| out[i * 16] = mean;
        return;
    }
    var t: [16]i32 = undefined;
    for (0..4) |i| {
        const a0 = @as(i32, in[i]) + in[12 + i];
        const a1 = @as(i32, in[4 + i]) + in[8 + i];
        const a2 = @as(i32, in[4 + i]) - in[8 + i];
        const a3 = @as(i32, in[i]) - in[12 + i];
        t[i] = a0 + a1;
        t[8 + i] = a0 - a1;
        t[4 + i] = a3 + a2;
        t[12 + i] = a3 - a2;
    }
    for (0..4) |i| {
        const row = t[i * 4 ..][0..4];
        const a0 = row[0] + 3 + row[3];
        const a1 = row[1] + row[2];
        const a2 = row[1] - row[2];
        const a3 = row[0] + 3 - row[3];
        for ([4]i32{ a0 + a1, a3 + a2, a0 - a1, a3 - a2 }, 0..) |v, x| out[(i * 4 + x) * 16] = @truncate(v >> 3);
    }
}

pub const header_len = 10;

pub fn sizeOf(data: []const u8) ?[2]u32 {
    if (data.len < header_len) return null;
    const flags = data[0];
    if (flags & 1 != 0 or flags >> 1 & 7 > 3 or flags >> 4 & 1 == 0) return null;
    if (!std.mem.eql(u8, data[3..6], "\x9d\x01\x2a")) return null;
    const width = std.mem.readInt(u16, data[6..8], .little) & 0x3fff;
    const height = std.mem.readInt(u16, data[8..10], .little) & 0x3fff;
    return if (width == 0 or height == 0) null else .{ width, height };
}

const Edge = struct { y: [16]u8, u: [8]u8, v: [8]u8 };

const Column = struct {
    modes: [4]predict.Mode = @splat(.mean),
    neighbour: Neighbour = .{},
    edge: Edge = undefined,
    strength: filters.Strength = .{},
    has_inner: bool = false,
};

pub fn decode(gpa: Allocator, data: []const u8) Error!Planes {
    const size = sizeOf(data) orelse return error.InvalidWebp;
    var d: Decoder = try .init(data);
    var planes: Planes = try .init(gpa, size[0], size[1]);
    errdefer planes.deinit(gpa);
    const columns = try gpa.alloc(Column, planes.stride / 16);
    defer gpa.free(columns);
    @memset(columns, .{});
    const rows = planes.y.len / planes.stride / 16;
    const smooths = d.smoothing.level != 0;
    for (0..rows) |y| {
        const part = &d.parts[y & d.last_part];
        if (!decodeRow(&d, part, columns, &planes, y)) break;
        if (smooths) for (columns, 0..) |c, x| {
            const at: filters.Place = .{ .y = planes.y, .u = planes.u, .v = planes.v, .stride = planes.stride, .column = x, .row = y };
            at.smooth(c.strength, c.has_inner, d.smoothing.simple);
        };
        planes.rows = @min(planes.height, (y + 1) * 16);
    }
    if (planes.rows == 0) return error.InvalidWebp;
    return planes;
}

fn decodeRow(d: *Decoder, part: *Bits, columns: []Column, planes: *Planes, y: usize) bool {
    var modes: [4]predict.Mode = @splat(.mean);
    var neighbour: Neighbour = .{};
    var residue: Residue = undefined;
    var work: predict.Work = .init(y == 0);
    for (columns, 0..) |*c, x| {
        const block = d.block(&c.modes, &modes);
        if (d.modes.ended) return false;
        if (!block.skipped) {
            d.residue(part, block, &c.neighbour, &neighbour, &residue);
            if (part.ended) return false;
        } else {
            residue.luma = 0;
            residue.chroma = 0;
            c.neighbour.filled = 0;
            neighbour.filled = 0;
            if (!block.small) {
                c.neighbour.has_mean = 0;
                neighbour.has_mean = 0;
            }
        }
        c.strength = d.strengths[block.segment][@intFromBool(block.small)];
        c.has_inner = block.small or residue.luma != 0 or residue.chroma != 0;
        if (x > 0) work.advance();
        if (y > 0) {
            work.top(.y).* = c.edge.y;
            work.top(.u).* = c.edge.u;
            work.top(.v).* = c.edge.v;
        }
        reconstruct(&work, block, &residue, columns, x, y);
        c.edge = .{ .y = work.row(.y, 15).*, .u = work.row(.u, 7).*, .v = work.row(.v, 7).* };
        for (0..16) |i| planes.y[(y * 16 + i) * planes.stride + x * 16 ..][0..16].* = work.row(.y, i).*;
        const stride = planes.stride / 2;
        for (0..8) |i| {
            planes.u[(y * 8 + i) * stride + x * 8 ..][0..8].* = work.row(.u, i).*;
            planes.v[(y * 8 + i) * stride + x * 8 ..][0..8].* = work.row(.v, i).*;
        }
    }
    return true;
}

fn reconstruct(work: *predict.Work, block: Block, residue: *const Residue, columns: []const Column, x: usize, y: usize) void {
    var kinds = residue.luma;
    if (block.small) {
        if (y > 0) work.corner().* = if (x + 1 < columns.len) columns[x + 1].edge.y[0..4].* else @splat(columns[x].edge.y[15]);
        for ([_]usize{ 4, 8, 12 }) |row| work.cornerAt(row).* = work.corner().*;
        for (block.modes, 0..) |mode, i| {
            const at = predict.Work.offset(.y) + (i / 4) * 4 * predict.stride + (i % 4) * 4;
            predict.small(work, at, mode);
            transform(work, at, kinds, residue.coefficients[i * 16 ..][0..16]);
            kinds <<= 2;
        }
    } else {
        predict.whole(work, .y, block.modes[0], x > 0, y > 0);
        if (kinds != 0) for (0..16) |i| {
            transform(work, predict.Work.offset(.y) + (i / 4) * 4 * predict.stride + (i % 4) * 4, kinds, residue.coefficients[i * 16 ..][0..16]);
            kinds <<= 2;
        };
    }
    predict.whole(work, .u, block.chroma, x > 0, y > 0);
    predict.whole(work, .v, block.chroma, x > 0, y > 0);
    kinds = residue.chroma << 16;
    if (kinds != 0) for (0..8) |i| {
        const at = predict.Work.offset(if (i < 4) .u else .v) + (i % 4 / 2) * 4 * predict.stride + (i % 2) * 4;
        transform(work, at, kinds, residue.coefficients[(16 + i) * 16 ..][0..16]);
        kinds <<= 2;
    };
}

inline fn transform(work: *predict.Work, at: usize, kinds: u32, in: *const [16]i16) void {
    switch (kinds >> 30) {
        0 => {},
        1 => predict.addMean(work, at, in[0]),
        else => predict.addTransform(work, at, in),
    }
}
