//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Frame = @import("Frame.zig");
const Header = @import("Header.zig");
const Picture = @import("Picture.zig");
const Probabilities = @import("probabilities.zig").Probabilities;
const SymbolReader = @import("SymbolReader.zig");
const block_copy = @import("block_copy.zig");
const predict = @import("predict.zig");
const residual = @import("residual.zig");
const tables = @import("tables.zig");
const transform = @import("transform.zig");
const Mode = tables.Mode;
const TxType = tables.TxType;

const Tile = @This();

pub const Error = error{InvalidAv1};

frame: *Frame,
r: SymbolReader,
p: Probabilities,
left_column: usize,
top_row: usize,
right_column: usize,
bottom_row: usize,
above: Sides,
left: Sides,
above_colors: [][3][8]u16,
left_colors: [32][3][8]u16,
quantizer: u8,
quantizers: [8][3]residual.Quantizer,
filter_deltas: [4]i32,
levels: [8][4]u8,
references: [3]Frame.Unit,
split: [2]u16,
colors: [3][8]u16,
indices: [2][64 * 64]u8,
tx_types: [32 * 32]TxType,
offsets: [1024]i32,
edge: predict.Edge,
scratch: residual.Scratch,

pub const Bounds = struct { left: u32, top: u32, right: u32, bottom: u32 };

const Sides = struct {
    mode: []u8,
    uv_mode: []u8,
    partition: []u8,
    skip: []u8,
    intra_tx: []u8,
    tx: []u8,
    palette: []u8,
    uv_palette: []u8,
    is_intra: []u8,
    coefficients: [3][]u8,

    const none = 255;

    fn init(a: Allocator, count: usize) Allocator.Error!Sides {
        const memory = try a.alloc(u8, count * 12);
        var s: Sides = undefined;
        var n: usize = 0;
        inline for (@typeInfo(Sides).@"struct".field_names[0..9]) |name| {
            @field(s, name) = memory[n..][0..count];
            n += count;
        }
        for (&s.coefficients) |*c| {
            c.* = memory[n..][0..count];
            n += count;
        }
        s.reset();
        return s;
    }

    fn reset(s: *Sides) void {
        for ([_][]u8{ s.mode, s.uv_mode, s.partition, s.skip, s.palette, s.uv_palette }) |list| @memset(list, 0);
        @memset(s.intra_tx, none);
        @memset(s.tx, 4);
        @memset(s.is_intra, 1);
        for (s.coefficients) |list| @memset(list, 0x40);
    }
};

const Block = struct {
    x: usize,
    y: usize,
    size: u8,
    w: usize,
    h: usize,
    shown_w: usize,
    shown_h: usize,
    above: usize,
    left: usize,
    edges: u8,
    has_chroma: bool,
    has_left: bool,
    has_top: bool,
    segment: u8 = 0,
    skip: bool = false,
    is_intra: bool = true,
    mode: Mode = .dc,
    angle: i32 = 0,
    uv_mode: Mode = .dc,
    uv_angle: i32 = 0,
    alpha: [2]i32 = @splat(0),
    palette: [2]u8 = @splat(0),
    tx: u8 = 0,
    uv_tx: u8 = 0,
};

pub fn init(a: Allocator, f: *Frame, data: []const u8, bounds: Bounds) Allocator.Error!*Tile {
    const t = try a.create(Tile);
    const width = std.mem.alignForward(usize, bounds.right - bounds.left, 32) + 32;
    t.frame = f;
    t.r = .init(data, f.header.adapts);
    t.p = .init(f.header.quantizer);
    t.left_column = bounds.left;
    t.top_row = bounds.top;
    t.right_column = bounds.right;
    t.bottom_row = bounds.bottom;
    t.above = try .init(a, width);
    t.left = try .init(a, 64);
    t.above_colors = try a.alloc([3][8]u16, if (f.header.screen_content) width else 0);
    t.quantizer = f.header.quantizer;
    t.filter_deltas = @splat(0);
    t.references = @splat(.{});
    @memset(&t.scratch.coefficients, 0);
    t.findQuantizers();
    t.findLevels();
    return t;
}

pub fn decode(t: *Tile) Error!void {
    const f = t.frame;
    const step: usize = if (f.sequence.has_wide_blocks) 32 else 16;
    var y = t.top_row;
    while (y < t.bottom_row) : (y += step) {
        t.left.reset();
        var x = t.left_column;
        while (x < t.right_column) : (x += step) {
            t.readRestoration(x, y, step);
            try t.decodeSquare(x, y, if (step == 32) 0 else 1, .{ .top_right = true, .bottom_left = false });
        }
        if (t.r.isPastEnd()) return error.InvalidAv1;
    }
}

fn findQuantizers(t: *Tile) void {
    const f = t.frame;
    const depth = f.sequence.depth;
    const steps = &tables.quantizers[(depth - 8) / 2];
    for (&t.quantizers, 0..) |*planes, segment| {
        const base: i32 = f.header.segmentQuantizer(segment, t.quantizer);
        for (planes, 0..) |*q, plane| {
            const delta = f.header.quantizer_deltas[plane];
            const uses_weights = if (f.header.matrices) |levels| levels[plane] < 15 else false;
            q.* = .{
                .dc = steps[@intCast(std.math.clamp(base + delta[0], 0, 255))][0],
                .ac = steps[@intCast(std.math.clamp(base + delta[1], 0, 255))][1],
                .weights = null,
                .max = (@as(u32, 128) << depth) - 1,
            };
            if (uses_weights) q.weights = &f.weights.?[plane][0];
        }
    }
}

fn findLevels(t: *Tile) void {
    const h = t.frame.header;
    for (&t.levels, h.segments) |*levels, segment| {
        for (levels, h.levels, segment.delta_lf, 0..) |*level, base, delta, i| {
            level.* = 0;
            if (i >= 2 and base == 0) continue;
            const moved = std.math.clamp(@as(i32, base) + t.filter_deltas[if (h.delta_lf_multi) i else 0], 0, 63);
            const own = std.math.clamp(moved + if (h.has_segments) delta else 0, 0, 63);
            level.* = @intCast(std.math.clamp(own + h.reference_delta * @as(i32, if (own >= 32) 2 else 1), 0, 63));
        }
    }
}

fn readRestoration(t: *Tile, x: usize, y: usize, step: usize) void {
    const f = t.frame;
    const h = f.header;
    for (&f.units, h.restoration, 0..) |*units, kind, plane| {
        if (kind == .none) continue;
        const half_x: u1 = if (plane > 0) f.sequence.half_x else 0;
        const half_y: u1 = if (plane > 0) f.sequence.half_y else 0;
        const top = unitRange(y * 4 >> half_y, (y + step) * 4 >> half_y, 1, 1, units.shift, units.rows);
        const scale: usize = if (h.isUpscaled()) h.denominator else 8;
        const across = unitRange(x * 4 >> half_x, (x + step) * 4 >> half_x, scale, 8, units.shift, units.columns);
        for (top[0]..top[1]) |row| for (across[0]..across[1]) |column| {
            t.readUnit(&units.items[row * units.columns + column], kind, plane);
        };
    }
}

fn unitRange(from: usize, to: usize, scale: usize, divisor: usize, shift: u4, count: usize) [2]usize {
    const size = divisor << shift;
    return .{ @min((from * scale + size - 1) / size, count), @min((to * scale + size - 1) / size, count) };
}

fn readUnit(t: *Tile, unit: *Frame.Unit, kind: Header.Restoration, plane: usize) void {
    const r = &t.r;
    const m = &t.p.modes;
    unit.* = t.references[plane];
    unit.kind = switch (kind) {
        .none => .none,
        .wiener => if (r.flag(&m.restore_wiener) == 1) .wiener else .none,
        .self_guided => if (r.flag(&m.restore_self_guided) == 1) .self_guided else .none,
        .switchable => @fromBackingInt(@as(u8, @intCast(r.symbol(&m.restore_switchable, 2)))),
    };
    switch (unit.kind) {
        .none => return,
        .wiener => for ([_]*[3]i8{ &unit.vertical, &unit.horizontal }) |taps| {
            taps[0] = if (plane > 0) 0 else @intCast(r.subexponential(@as(i32, taps[0]) + 5, 16, 1) - 5);
            taps[1] = @intCast(r.subexponential(@as(i32, taps[1]) + 23, 32, 2) - 23);
            taps[2] = @intCast(r.subexponential(@as(i32, taps[2]) + 17, 64, 3) - 17);
        },
        .self_guided => {
            unit.set = @intCast(r.bits(4));
            const set = tables.self_guided[unit.set];
            unit.projection[0] = if (set[0] == 0) 0 else @intCast(r.subexponential(@as(i32, unit.projection[0]) + 96, 128, 4) - 96);
            unit.projection[1] = if (set[1] == 0) 95 else @intCast(r.subexponential(@as(i32, unit.projection[1]) + 32, 128, 4) - 32);
        },
    }
    t.references[plane] = unit.*;
}

const top_right = 0b000111;
const bottom_left = 0b111000;
const top_right_420 = 0b000100;
const bottom_left_422 = 0b010000;
const bottom_left_420 = 0b100000;

const Around = struct {
    top_right: bool,
    bottom_left: bool,

    fn flags(a: Around) u8 {
        return @as(u8, if (a.top_right) top_right else 0) | @as(u8, if (a.bottom_left) bottom_left else 0);
    }

    fn quarter(a: Around, n: u2) Around {
        return .{
            .top_right = !(n == 3 or (n == 1 and !a.top_right)),
            .bottom_left = n == 0 or (n == 2 and a.bottom_left),
        };
    }
};

fn decodeSquare(t: *Tile, x: usize, y: usize, level: u3, around: Around) Error!void {
    const f = t.frame;
    const half = @as(usize, 16) >> level;
    const fits_across = f.columns > x + half;
    const fits_down = f.rows > y + half;
    if (!fits_across and !fits_down) return t.decodeSquare(x, y, level + 1, around.quarter(0));

    const above = (x - t.left_column) >> 1;
    const left = (y & 31) >> 1;
    const bit: u3 = 4 - level;
    const context = (t.above.partition[above] >> bit & 1) | (t.left.partition[left] >> bit & 1) << 1;
    const cdf = &t.p.modes.partition[level][context];
    var kind: tables.Partition = .split;
    if (fits_across and fits_down) {
        kind = @fromBackingInt(t.r.symbol(cdf, tables.partition_counts[level]));
        if (f.sequence.half_x == 1 and f.sequence.half_y == 0) switch (kind) {
            .vertical, .vertical_4, .left_split, .right_split => return error.InvalidAv1,
            else => {},
        };
        try t.decodePartition(x, y, level, kind, around);
    } else if (fits_across) {
        if (t.r.chance(topSplit(cdf, level)) == 1) {
            try t.decodeSquare(x, y, level + 1, around.quarter(0));
            try t.decodeSquare(x + half, y, level + 1, around.quarter(1));
        } else {
            kind = .horizontal;
            try t.decodeBlock(x, y, tables.partition_blocks[level][1][0], around.flags() | bottom_left);
        }
    } else {
        if (t.r.chance(leftSplit(cdf, level)) == 1) {
            try t.decodeSquare(x, y, level + 1, around.quarter(0));
            try t.decodeSquare(x, y + half, level + 1, around.quarter(2));
        } else {
            if (f.sequence.half_x == 1 and f.sequence.half_y == 0) return error.InvalidAv1;
            kind = .vertical;
            try t.decodeBlock(x, y, tables.partition_blocks[level][2][0], around.flags() | top_right);
        }
    }
    if (kind == .split and level != 4) return;
    @memset(t.above.partition[above..][0..half], tables.partition_contexts[0][level][@backingInt(kind)]);
    @memset(t.left.partition[left..][0..half], tables.partition_contexts[1][level][@backingInt(kind)]);
}

fn topSplit(c: *const [16]u16, level: u3) u32 {
    var out = @as(u32, c[1]) -% c[4] +% c[5];
    if (level != 0) out = out +% c[8] -% c[7];
    return out;
}

fn leftSplit(c: *const [16]u16, level: u3) u32 {
    var out = @as(u32, c[0]) -% c[1] +% c[2] -% c[6];
    if (level != 0) out = out +% c[7] -% c[8];
    return out;
}

fn decodePartition(t: *Tile, x: usize, y: usize, level: u3, kind: tables.Partition, around: Around) Error!void {
    const half = @as(usize, 16) >> level;
    const own = around.flags();
    const is_tip = level == 4;
    const lower = own & @as(u8, if (is_tip) bottom_left | top_right_420 else bottom_left);
    const right = own & @as(u8, if (is_tip) top_right | bottom_left_420 | bottom_left_422 else top_right);
    const upper = own | bottom_left;
    const first = own | top_right;
    const a, const b = tables.partition_blocks[level][@backingInt(kind)];
    switch (kind) {
        .none => try t.decodeBlock(x, y, a, own),
        .horizontal => {
            try t.decodeBlock(x, y, a, upper);
            try t.decodeBlock(x, y + half, a, lower);
        },
        .vertical => {
            try t.decodeBlock(x, y, a, first);
            try t.decodeBlock(x + half, y, a, right);
        },
        .split => if (is_tip) {
            try t.decodeBlock(x, y, a, top_right | bottom_left);
            try t.decodeBlock(x + 1, y, a, own & top_right | bottom_left_422);
            try t.decodeBlock(x, y + 1, a, own | 1);
            try t.decodeBlock(x + 1, y + 1, a, own & (top_right_420 | bottom_left_420 | bottom_left_422));
        } else for (0..4) |n| {
            try t.decodeSquare(x + (n & 1) * half, y + (n >> 1) * half, level + 1, around.quarter(@intCast(n)));
        },
        .top_split => {
            try t.decodeBlock(x, y, a, top_right | bottom_left);
            try t.decodeBlock(x + half, y, a, right);
            try t.decodeBlock(x, y + half, b, lower);
        },
        .bottom_split => {
            try t.decodeBlock(x, y, a, upper);
            try t.decodeBlock(x, y + half, b, first);
            try t.decodeBlock(x + half, y + half, b, 0);
        },
        .left_split => {
            try t.decodeBlock(x, y, a, top_right | bottom_left);
            try t.decodeBlock(x, y + half, a, lower);
            try t.decodeBlock(x + half, y, b, right);
        },
        .right_split => {
            try t.decodeBlock(x, y, a, first);
            try t.decodeBlock(x + half, y, b, upper);
            try t.decodeBlock(x + half, y + half, b, 0);
        },
        .horizontal_4 => {
            const quarter = half / 2;
            const middle = bottom_left | if (level == 3) own & top_right_420 else 0;
            const flags = [4]u8{ upper, middle, bottom_left, lower };
            for (flags, 0..) |flag, n| if (y + n * quarter < t.frame.rows) try t.decodeBlock(x, y + n * quarter, a, flag);
        },
        .vertical_4 => {
            const quarter = half / 2;
            const middle = top_right | if (level == 3) own & (bottom_left_420 | bottom_left_422) else 0;
            const flags = [4]u8{ first, middle, top_right, right };
            for (flags, 0..) |flag, n| if (x + n * quarter < t.frame.columns) try t.decodeBlock(x + n * quarter, y, a, flag);
        },
    }
}

fn decodeBlock(t: *Tile, x: usize, y: usize, size: u8, edges: u8) Error!void {
    const f = t.frame;
    const s = f.sequence;
    const m = &t.p.modes;
    const dimensions = &tables.block_sizes[size];
    const w: usize = dimensions.w;
    const h: usize = dimensions.h;
    var b: Block = .{
        .x = x,
        .y = y,
        .size = size,
        .w = w,
        .h = h,
        .shown_w = @min(w, f.columns - x),
        .shown_h = @min(h, f.rows - y),
        .above = x - t.left_column,
        .left = y & 31,
        .edges = edges,
        .has_chroma = !s.is_gray and (w > s.half_x or x & 1 == 1) and (h > s.half_y or y & 1 == 1),
        .has_left = x > t.left_column,
        .has_top = y > t.top_row,
    };
    if (f.header.has_segments and f.header.segment_before_skip) t.readSegment(&b);
    b.skip = f.header.segments[b.segment].skip or
        t.r.flag(&m.skip[t.above.skip[b.above] + t.left.skip[b.left]]) == 1;
    if (f.header.has_segments and !f.header.segment_before_skip) t.readSegment(&b);
    if (!b.skip) t.readStrength(&b);
    const wide: usize = if (s.has_wide_blocks) 31 else 15;
    if ((x | y) & wide == 0) t.readDeltas(&b);
    if (f.header.block_copy) b.is_intra = t.r.flag(&m.block_copy) == 0;
    if (b.is_intra) {
        t.readIntra(&b);
        t.reconstructIntra(&b);
        t.noteFilters(&b);
    } else {
        try t.decodeCopy(&b);
    }
    t.noteBlock(&b);
}

fn readSegment(t: *Tile, b: *Block) void {
    const f = t.frame;
    const map = f.segments[b.y * f.stride + b.x ..].ptr;
    var context: usize = 0;
    var guess: u8 = 0;
    if (b.has_left and b.has_top) {
        const left = (map - 1)[0];
        const above = (map - f.stride)[0];
        const corner = (map - f.stride - 1)[0];
        if (left == above and corner == left) context = 2 else if (left == above or corner == left or above == corner) context = 1;
        guess = if (above == corner) above else left;
    } else if (b.has_left) {
        guess = (map - 1)[0];
    } else if (b.has_top) guess = (map - f.stride)[0];
    b.segment = guess;
    if (!b.skip) {
        const last = f.header.last_segment;
        const id = unfold(t.r.symbol(&t.p.modes.segment[context], 7), guess, @as(i32, last) + 1);
        b.segment = if (id < 0 or id > last) 0 else @intCast(id);
    }
    for (0..b.shown_h) |row| @memset(map[row * f.stride ..][0..b.shown_w], b.segment);
}

fn unfold(difference: i32, reference: i32, max: i32) i32 {
    if (reference == 0) return difference;
    if (reference >= max - 1) return max - difference - 1;
    const near = if (2 * reference < max) 2 * reference else 2 * (max - reference - 1);
    if (difference <= near) {
        return if (difference & 1 == 1) reference + ((difference + 1) >> 1) else reference - (difference >> 1);
    }
    return if (2 * reference < max) difference else max - (difference + 1);
}

fn readStrength(t: *Tile, b: *const Block) void {
    const f = t.frame;
    const at = (b.y >> 4) * f.strength_stride + (b.x >> 4);
    if (f.strengths[at] != -1) return;
    const value: i8 = @intCast(t.r.bits(f.header.cdef_bits));
    for (0..(b.h + 15) >> 4) |row| for (0..(b.w + 15) >> 4) |column| {
        f.strengths[at + row * f.strength_stride + column] = value;
    };
}

fn readDelta(t: *Tile, cdf: *[4]u16, shift: u2) i32 {
    var delta: i32 = t.r.symbol(cdf, 3);
    if (delta == 3) {
        const bits: u5 = @intCast(t.r.bits(3) + 1);
        delta = @as(i32, @intCast(t.r.bits(bits))) + 1 + (@as(i32, 1) << bits);
    }
    if (delta == 0) return 0;
    if (t.r.bit() == 1) delta = -delta;
    return delta << shift;
}

fn readDeltas(t: *Tile, b: *const Block) void {
    const h = t.frame.header;
    const shift = h.delta_q_shift orelse return;
    const whole: u8 = if (t.frame.sequence.has_wide_blocks) 0 else 3;
    if (b.size == whole and b.skip) return;
    const delta = t.readDelta(&t.p.modes.delta_q, shift);
    if (delta != 0) {
        t.quantizer = @intCast(std.math.clamp(t.quantizer + delta, 1, 255));
        t.findQuantizers();
    }
    const filter_shift = h.delta_lf_shift orelse return;
    const count: usize = if (!h.delta_lf_multi) 1 else if (t.frame.sequence.is_gray) 2 else 4;
    var changes = false;
    for (t.filter_deltas[0..count], 0..) |*d, i| {
        const change = t.readDelta(&t.p.modes.delta_lf[i + @intFromBool(h.delta_lf_multi)], filter_shift);
        d.* = std.math.clamp(d.* + change, -63, 63);
        if (change != 0) changes = true;
    }
    if (changes) t.findLevels();
}

fn isDirectional(mode: Mode) bool {
    return @backingInt(mode) >= @backingInt(Mode.vertical) and @backingInt(mode) <= @backingInt(Mode.d67);
}

fn readAngle(t: *Tile, b: *const Block, mode: Mode) i32 {
    const d = &tables.block_sizes[b.size];
    if (@as(u32, d.log_w) + d.log_h < 2 or !isDirectional(mode)) return 0;
    return @as(i32, t.r.symbol(&t.p.modes.angle_delta[@backingInt(mode) - 1], 6)) - 3;
}

fn readIntra(t: *Tile, b: *Block) void {
    const f = t.frame;
    const h = f.header;
    const m = &t.p.modes;
    const y_cdf = &m.y_mode[tables.mode_contexts[t.above.mode[b.above]]][tables.mode_contexts[t.left.mode[b.left]]];
    b.mode = @fromBackingInt(t.r.symbol(y_cdf, 12));
    b.angle = t.readAngle(b, b.mode);
    if (b.has_chroma) t.readChromaMode(b);
    if (h.screen_content and @max(b.w, b.h) <= 16 and b.w + b.h >= 4) t.readPalettes(b);
    if (b.mode == .dc and b.palette[0] == 0 and @max(b.w, b.h) <= 8 and f.sequence.filters_intra) {
        if (t.r.flag(&m.use_filter[b.size]) == 1) {
            b.mode = .filter;
            b.angle = t.r.symbol(&m.filter_mode, 4);
        }
    }
    if (b.palette[0] > 0) t.readIndices(0, b.palette[0], b.shown_w, b.shown_h, b.w, b.h);
    if (b.palette[1] > 0) {
        const s = f.sequence;
        t.readIndices(1, b.palette[1], (b.shown_w + s.half_x) >> s.half_x, (b.shown_h + s.half_y) >> s.half_y, (b.w + s.half_x) >> s.half_x, (b.h + s.half_y) >> s.half_y);
    }
    if (h.lossless[b.segment]) {
        b.tx = tables.tx_4x4;
        b.uv_tx = tables.tx_4x4;
        return;
    }
    b.tx = tables.largest_tx[b.size][0];
    b.uv_tx = t.chromaTx(b.size);
    const largest = &tables.tx_sizes[b.tx];
    if (!h.selects_tx or largest.max == 0) return;
    const context = @as(usize, @intFromBool(isAtLeast(t.left.intra_tx[b.left], largest.log_h))) +
        @intFromBool(isAtLeast(t.above.intra_tx[b.above], largest.log_w));
    const depth = t.r.symbol(&m.tx_depth[largest.max - 1][context], @min(largest.max, 2));
    for (0..depth) |_| b.tx = tables.tx_sizes[b.tx].half;
}

fn isAtLeast(stored: u8, wanted: u3) bool {
    return stored != Sides.none and stored >= wanted;
}

fn chromaTx(t: *const Tile, size: u8) u8 {
    const s = t.frame.sequence;
    return tables.largest_tx[size][if (s.half_x == 0) 3 else if (s.half_y == 0) 2 else 1];
}

fn readChromaMode(t: *Tile, b: *Block) void {
    const s = t.frame.sequence;
    const m = &t.p.modes;
    const allows_luma = if (t.frame.header.lossless[b.segment])
        (b.w + s.half_x) >> s.half_x == 1 and (b.h + s.half_y) >> s.half_y == 1
    else
        @max(b.w, b.h) <= 8;
    const cdf = &m.uv_mode[@intFromBool(allows_luma)][@backingInt(b.mode)];
    b.uv_mode = @fromBackingInt(t.r.symbol(cdf, if (allows_luma) 13 else 12));
    if (b.uv_mode != .cfl) {
        b.uv_angle = t.readAngle(b, b.uv_mode);
        return;
    }
    const signs = @as(usize, t.r.symbol(&m.cfl_sign, 7)) + 1;
    const pair = [2]usize{ signs / 3, signs % 3 };
    for (&b.alpha, 0..) |*alpha, i| {
        const sign = pair[i];
        if (sign == 0) continue;
        const context = @as(usize, if (sign == 2) 3 else 0) + pair[1 - i];
        const value = @as(i32, t.r.symbol(&m.cfl_alpha[context], 15)) + 1;
        alpha.* = if (sign == 1) -value else value;
    }
}

fn readPalettes(t: *Tile, b: *Block) void {
    const m = &t.p.modes;
    const d = &tables.block_sizes[b.size];
    const size = @as(usize, d.log_w) + d.log_h - 2;
    if (b.mode == .dc) {
        const context = @as(usize, @intFromBool(t.above.palette[b.above] > 0)) + @intFromBool(t.left.palette[b.left] > 0);
        if (t.r.flag(&m.palette_y[size][context]) == 1) b.palette[0] = t.readColors(b, 0, size);
    }
    if (!b.has_chroma or b.uv_mode != .dc) return;
    if (t.r.flag(&m.palette_uv[@intFromBool(b.palette[0] > 0)]) == 0) return;
    b.palette[1] = t.readColors(b, 1, size);
    t.readLastColors(b.palette[1]);
}

fn readColors(t: *Tile, b: *const Block, plane: u1, size: usize) u8 {
    const count = t.r.symbol(&t.p.modes.palette_size[plane][size], 6) + 2;
    var known: [16]u16 = undefined;
    const from_left = if (plane == 0) t.left.palette[b.left] else t.left.uv_palette[b.left];
    const from_above = if (b.left & 15 == 0) 0 else if (plane == 0) t.above.palette[b.above] else t.above.uv_palette[b.above];
    const known_count = merge(&known, t.left_colors[b.left][plane][0..from_left], t.above_colors[b.above][plane][0..from_above]);
    var used: [8]u16 = undefined;
    var used_count: usize = 0;
    for (known[0..known_count]) |color| {
        if (used_count == count) break;
        if (t.r.bit() == 0) continue;
        used[used_count] = color;
        used_count += 1;
    }
    var fresh: [8]u16 = undefined;
    const fresh_count = count - used_count;
    t.readFreshColors(fresh[0..fresh_count], plane);
    const out = &t.colors[plane];
    var i: usize = 0;
    var j: usize = 0;
    for (out[0..count]) |*color| {
        if (i < used_count and (j == fresh_count or used[i] <= fresh[j])) {
            color.* = used[i];
            i += 1;
        } else {
            color.* = fresh[j];
            j += 1;
        }
    }
    return count;
}

fn readFreshColors(t: *Tile, out: []u16, plane: u1) void {
    if (out.len == 0) return;
    const depth: u5 = t.frame.sequence.depth;
    const max = (@as(u32, 1) << depth) - 1;
    const gap: u32 = 1 - @as(u32, plane);
    var last = t.r.bits(depth);
    out[0] = @intCast(last);
    if (out.len == 1) return;
    var bits: u5 = depth - 3 + @as(u5, @intCast(t.r.bits(2)));
    for (out[1..], 1..) |*color, i| {
        last = @min(last + t.r.bits(bits) + gap, max);
        color.* = @intCast(last);
        if (last + gap >= max) {
            @memset(out[i + 1 ..], @intCast(max));
            return;
        }
        bits = @min(bits, 1 + std.math.log2_int(u32, max - last - gap));
    }
}

fn readLastColors(t: *Tile, count: u8) void {
    const depth: u5 = t.frame.sequence.depth;
    const out = t.colors[2][0..count];
    if (t.r.bit() == 0) {
        for (out) |*color| color.* = @intCast(t.r.bits(depth));
        return;
    }
    const bits: u5 = depth - 4 + @as(u5, @intCast(t.r.bits(2)));
    const mask = (@as(u32, 1) << depth) - 1;
    var last = t.r.bits(depth);
    out[0] = @intCast(last);
    for (out[1..]) |*color| {
        const delta = t.r.bits(bits);
        last = if (delta != 0 and t.r.bit() == 1) (last -% delta) & mask else (last + delta) & mask;
        color.* = @intCast(last);
    }
}

fn merge(out: *[16]u16, a: []const u16, b: []const u16) usize {
    var n: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        const takes_first = j == b.len or (i < a.len and a[i] <= b[j]);
        const color = if (takes_first) a[i] else b[j];
        if (takes_first) i += 1 else j += 1;
        if (n > 0 and out[n - 1] == color) continue;
        out[n] = color;
        n += 1;
    }
    return n;
}

fn readIndices(t: *Tile, plane: u1, count: u8, shown_w: usize, shown_h: usize, w: usize, h: usize) void {
    const map = &t.indices[plane];
    const stride = w * 4;
    const width = shown_w * 4;
    const height = shown_h * 4;
    const cdfs = &t.p.modes.color[plane][count - 2];
    map[0] = @intCast(t.r.uniform(count));
    for (1..width + height - 1) |diagonal| {
        const first = @min(diagonal, width - 1);
        const last = if (diagonal >= height) diagonal - height + 1 else 0;
        var x = first + 1;
        while (x > last) {
            x -= 1;
            const at = (diagonal - x) * stride + x;
            const order, const context = colorOrder(map, at, stride, x > 0, diagonal > x);
            map[at] = order[t.r.symbol(&cdfs[context], count - 1)];
        }
    }
    for (0..height) |y| @memset(map[y * stride + width .. (y + 1) * stride], map[y * stride + width - 1]);
    for (height..h * 4) |y| @memcpy(map[y * stride ..][0..stride], map[(height - 1) * stride ..][0..stride]);
}

fn colorOrder(map: []const u8, at: usize, stride: usize, has_left: bool, has_top: bool) struct { [8]u8, usize } {
    var first: [3]u8 = undefined;
    var n: usize = 1;
    var context: usize = 0;
    if (!has_left) {
        first[0] = map[at - stride];
    } else if (!has_top) {
        first[0] = map[at - 1];
    } else {
        const left = map[at - 1];
        const top = map[at - stride];
        const corner = map[at - stride - 1];
        if (left == top and top == corner) {
            context = 4;
            first[0] = top;
        } else if (left == top) {
            context = 3;
            n = 2;
            first[0..2].* = .{ top, corner };
        } else if (top == corner or left == corner) {
            context = 2;
            n = 2;
            first[0..2].* = .{ corner, if (top == corner) left else top };
        } else {
            context = 1;
            n = 3;
            first = .{ @min(top, left), @max(top, left), corner };
        }
    }
    var order: [8]u8 = undefined;
    const known = first[0..n];
    @memcpy(order[0..n], known);
    for (0..8) |color| {
        if (std.mem.findScalar(u8, known, @intCast(color)) != null) continue;
        order[n] = @intCast(color);
        n += 1;
        if (n == 8) break;
    }
    return .{ order, context };
}

fn isSmooth(mode: u8) bool {
    return mode >= @backingInt(Mode.smooth) and mode <= @backingInt(Mode.smooth_h);
}

const PlaneBlock = struct {
    plane: u2,
    tx: u8,
    x: usize,
    y: usize,
    shown_w: usize,
    shown_h: usize,
    above: usize,
    left: usize,
    style: predict.Style,
    alpha: i32 = 0,
    palette: u8,
    has_top_right: bool,
    has_bottom_left: bool,
};

fn planeBlock(t: *const Tile, b: *const Block, plane: u2) PlaneBlock {
    const s = t.frame.sequence;
    if (plane == 0) return .{
        .plane = 0,
        .tx = b.tx,
        .x = b.x,
        .y = b.y,
        .shown_w = b.shown_w,
        .shown_h = b.shown_h,
        .above = b.above,
        .left = b.left,
        .style = .{
            .mode = b.mode,
            .delta = b.angle,
            .filters_edges = s.filters_edges,
            .is_smooth = (t.above.is_intra[b.above] == 1 and isSmooth(t.above.mode[b.above])) or
                (t.left.is_intra[b.left] == 1 and isSmooth(t.left.mode[b.left])),
        },
        .palette = b.palette[0],
        .has_top_right = b.edges & 1 != 0,
        .has_bottom_left = b.edges & 8 != 0,
    };
    const layout: u2 = if (s.half_x == 0) 0 else if (s.half_y == 0) 1 else 2;
    const above = b.above >> s.half_x;
    const left = b.left >> s.half_y;
    return .{
        .plane = plane,
        .tx = b.uv_tx,
        .x = b.x >> s.half_x,
        .y = b.y >> s.half_y,
        .shown_w = (b.shown_w + s.half_x) >> s.half_x,
        .shown_h = (b.shown_h + s.half_y) >> s.half_y,
        .above = above,
        .left = left,
        .style = .{
            .mode = b.uv_mode,
            .delta = b.uv_angle,
            .filters_edges = s.filters_edges,
            .is_smooth = isSmooth(t.above.uv_mode[above]) or isSmooth(t.left.uv_mode[left]),
        },
        .alpha = b.alpha[plane - 1],
        .palette = b.palette[1],
        .has_top_right = b.edges & @as(u8, 1) << layout != 0,
        .has_bottom_left = b.edges & @as(u8, 8) << layout != 0,
    };
}

fn reconstructIntra(t: *Tile, b: *const Block) void {
    const luma = t.planeBlock(b, 0);
    if (b.palette[0] > 0) t.paint(luma, b.w * 4, b.h * 4);
    const s = t.frame.sequence;
    const chroma = [2]PlaneBlock{ if (b.has_chroma) t.planeBlock(b, 1) else undefined, if (b.has_chroma) t.planeBlock(b, 2) else undefined };
    if (b.has_chroma and b.palette[1] > 0) {
        for (chroma) |c| t.paint(c, ((b.w + s.half_x) >> s.half_x) * 4, ((b.h + s.half_y) >> s.half_y) * 4);
    }
    var y: usize = 0;
    while (y < b.shown_h) : (y += 16) {
        var x: usize = 0;
        while (x < b.shown_w) : (x += 16) {
            t.reconstructPart(b, &luma, x, y, 16, 16);
            if (!b.has_chroma) continue;
            if (b.uv_mode == .cfl) t.findOffsets(b);
            for (&chroma) |*c| t.reconstructPart(b, c, x >> s.half_x, y >> s.half_y, @as(usize, 16) >> s.half_x, @as(usize, 16) >> s.half_y);
        }
    }
}

fn areaAt(t: *const Tile, plane: u2, x: usize, y: usize, width: usize, height: usize) predict.Area {
    const p = &t.frame.picture.planes[plane];
    return .{
        .dst = p.at(x * 4, y * 4),
        .stride = p.stride,
        .width = width,
        .height = height,
        .max = (@as(u16, 1) << t.frame.sequence.depth) - 1,
    };
}

fn paint(t: *Tile, c: PlaneBlock, width: usize, height: usize) void {
    const area = t.areaAt(c.plane, c.x, c.y, width, height);
    predict.palette(&area, &t.colors[c.plane], &t.indices[@min(c.plane, 1)]);
}

fn findOffsets(t: *Tile, b: *const Block) void {
    const s = t.frame.sequence;
    const p = &t.frame.picture.planes[0];
    const tx = &tables.tx_sizes[b.tx];
    const right = std.mem.alignForward(usize, (b.shown_w + s.half_x) >> s.half_x << s.half_x, tx.w);
    const bottom = std.mem.alignForward(usize, (b.shown_h + s.half_y) >> s.half_y << s.half_y, tx.h);
    predict.lumaOffsets(&t.offsets, .{
        .samples = p.at((b.x & ~@as(usize, s.half_x)) * 4, (b.y & ~@as(usize, s.half_y)) * 4),
        .stride = p.stride,
        .width = (right >> s.half_x) * 4,
        .height = (bottom >> s.half_y) * 4,
        .half_x = s.half_x,
        .half_y = s.half_y,
    }, ((b.w + s.half_x) >> s.half_x) * 4, ((b.h + s.half_y) >> s.half_y) * 4);
}

fn reconstructPart(t: *Tile, b: *const Block, c: *const PlaneBlock, from_x: usize, from_y: usize, step_x: usize, step_y: usize) void {
    const tx = &tables.tx_sizes[c.tx];
    const end_x = @min(c.shown_w, from_x + step_x);
    const end_y = @min(c.shown_h, from_y + step_y);
    const has_top_right = from_x + step_x < c.shown_w or (from_y == 0 and c.has_top_right);
    const has_bottom_left = from_x == 0 and (from_y + step_y < c.shown_h or c.has_bottom_left);
    var y = from_y;
    while (y < end_y) : (y += tx.h) {
        var x = from_x;
        while (x < end_x) : (x += tx.w) {
            if (c.palette == 0) t.predictPart(c, x, y, .{
                .top_right = !((y > from_y or !has_top_right) and x + tx.w >= end_x),
                .bottom_left = !(x > from_x or (!has_bottom_left and y + tx.h >= end_y)),
            });
            t.addResidual(b, c.plane, c.tx, c.x + x, c.y + y, c.above + x, c.left + y);
        }
    }
}

fn predictPart(t: *Tile, c: *const PlaneBlock, x: usize, y: usize, around: Around) void {
    const f = t.frame;
    const half_x: u1 = if (c.plane > 0) f.sequence.half_x else 0;
    const half_y: u1 = if (c.plane > 0) f.sequence.half_y else 0;
    const tx = &tables.tx_sizes[c.tx];
    const column = c.x + x;
    const row = c.y + y;
    const area = t.areaAt(c.plane, column, row, @as(usize, tx.w) * 4, @as(usize, tx.h) * 4);
    const neighbors: predict.Neighbors = .{
        .has_left = column > t.left_column >> half_x,
        .has_top = row > t.top_row >> half_y,
        .has_top_right = around.top_right,
        .has_bottom_left = around.bottom_left,
        .columns = ((t.right_column >> half_x) - column) * 4,
        .rows = ((t.bottom_row >> half_y) - row) * 4,
        .frame_columns = ((f.columns >> half_x) - column) * 4,
        .frame_rows = ((f.rows >> half_y) - row) * 4,
    };
    predict.predict(&area, &t.edge, neighbors, c.style);
    if (c.style.mode == .cfl and c.alpha != 0) predict.addLuma(&area, &t.offsets, c.alpha);
}

fn addResidual(t: *Tile, b: *const Block, plane: u2, size: u8, x: usize, y: usize, above: usize, left: usize) void {
    const f = t.frame;
    const tx = &tables.tx_sizes[size];
    const a = t.above.coefficients[plane][above..];
    const l = t.left.coefficients[plane][left..];
    if (b.skip) {
        @memset(a[0..tx.w], 0x40);
        @memset(l[0..tx.h], 0x40);
        return;
    }
    const half_x: u1 = if (plane > 0) f.sequence.half_x else 0;
    const half_y: u1 = if (plane > 0) f.sequence.half_y else 0;
    const width = @min(tx.w, (f.columns >> half_x) - x);
    const height = @min(tx.h, (f.rows >> half_y) - y);
    const is_lossless = f.header.lossless[b.segment];
    const c = &t.p.coefficients;
    const context = t.skipContext(b, tx, plane, a, l);
    if (t.r.flag(&c.skip[tx.context][context]) == 1) {
        @memset(a[0..width], 0x40);
        @memset(l[0..height], 0x40);
        if (plane == 0) t.noteTxType(x, y, tx, if (is_lossless) .wht_wht else .dct_dct);
        return;
    }
    const kind = t.readTxType(b, tx, plane, x, y);
    if (plane == 0) t.noteTxType(x, y, tx, kind);
    var quantizer = t.quantizers[b.segment][plane];
    if (quantizer.weights != null) quantizer.weights = &f.weights.?[plane][size];
    const found = residual.read(&t.r, c, .{
        .size = size,
        .kind = kind,
        .plane = @intFromBool(plane > 0),
        .sign_context = signContext(a[0..tx.w], l[0..tx.h]),
        .quantizer = &quantizer,
    }, &t.scratch);
    @memset(a[0..width], found.context);
    @memset(l[0..height], found.context);
    const p = &f.picture.planes[plane];
    transform.add(p.at(x * 4, y * 4), p.stride, &t.scratch.coefficients, found.end, found.last_row, size, kind, f.sequence.depth);
}

fn noteTxType(t: *Tile, x: usize, y: usize, tx: *const tables.Tx, kind: TxType) void {
    if (!t.frame.header.block_copy) return;
    for (0..tx.h) |row| @memset(t.tx_types[((y & 31) + row) * 32 + (x & 31) ..][0..tx.w], kind);
}

fn skipContext(t: *const Tile, b: *const Block, tx: *const tables.Tx, plane: u2, above: []const u8, left: []const u8) usize {
    const d = &tables.block_sizes[b.size];
    if (plane > 0) {
        const s = t.frame.sequence;
        const is_split = d.log_w -| s.half_x > tx.log_w or d.log_h -| s.half_y > tx.log_h;
        return 7 + @as(usize, if (is_split) 3 else 0) +
            @intFromBool(!std.mem.allEqual(u8, above[0..tx.w], 0x40)) + @intFromBool(!std.mem.allEqual(u8, left[0..tx.h], 0x40));
    }
    if (d.log_w == tx.log_w and d.log_h == tx.log_h) return 0;
    return tables.skip_contexts[levelOf(above[0..tx.w])][levelOf(left[0..tx.h])];
}

fn levelOf(contexts: []const u8) usize {
    var all: u8 = 0;
    for (contexts) |v| all |= v;
    return @min(all & 0x3F, 4);
}

fn signContext(above: []const u8, left: []const u8) usize {
    var sum: i32 = 0;
    for (above) |v| sum += @as(i32, v >> 6) - 1;
    for (left) |v| sum += @as(i32, v >> 6) - 1;
    return if (sum == 0) 0 else if (sum < 0) 1 else 2;
}

fn readTxType(t: *Tile, b: *const Block, tx: *const tables.Tx, plane: u2, x: usize, y: usize) TxType {
    const h = t.frame.header;
    const m = &t.p.modes;
    if (h.lossless[b.segment]) return .wht_wht;
    if (@as(u32, tx.max) + @intFromBool(b.is_intra) >= 4) return .dct_dct;
    if (plane > 0) return if (b.is_intra) @fromBackingInt(tables.uv_tx_types[@backingInt(b.uv_mode)]) else t.copiedTxType(b, tx, x, y);
    if (h.segmentQuantizer(b.segment, h.quantizer) == 0) return .dct_dct;
    const sets = &tables.tx_type_sets;
    if (b.is_intra) {
        const mode = @backingInt(if (b.mode == .filter) tables.filter_mode_modes[@intCast(b.angle)] else b.mode);
        return @fromBackingInt(if (h.reduced_tx or tx.min == 2)
            sets[t.r.symbol(&m.tx_type_intra_2[tx.min][mode], 4)]
        else
            sets[t.r.symbol(&m.tx_type_intra_1[tx.min][mode], 6) + 5]);
    }
    if (h.reduced_tx or tx.max == 3) return if (t.r.flag(&m.tx_type_inter_3[tx.min]) == 1) .dct_dct else .identity;
    return @fromBackingInt(if (tx.min == 2)
        sets[t.r.symbol(&m.tx_type_inter_2, 11) + 12]
    else
        sets[t.r.symbol(&m.tx_type_inter_1[tx.min], 15) + 24]);
}

fn copiedTxType(t: *const Tile, b: *const Block, tx: *const tables.Tx, x: usize, y: usize) TxType {
    const s = t.frame.sequence;
    const kind = t.tx_types[(@max(b.y, y << s.half_y) & 31) * 32 + (@max(b.x, x << s.half_x) & 31)];
    if (tx.max == 3) return if (kind == .identity) .identity else .dct_dct;
    if (tx.min == 2) switch (kind) {
        .h_flipadst, .v_flipadst, .h_adst, .v_adst => return .dct_dct,
        else => {},
    };
    return kind;
}

fn noteFilters(t: *Tile, b: *const Block) void {
    const f = t.frame;
    if (f.luma_sizes.len == 0) return;
    const levels = t.levels[b.segment];
    fillGrid(u8, f.luma_sizes, f.stride, b.x, b.y, b.shown_w, b.shown_h, b.tx);
    fillGrid([2]u8, f.luma_levels, f.stride, b.x, b.y, b.shown_w, b.shown_h, levels[0..2].*);
    if (!b.has_chroma) return;
    const s = f.sequence;
    const w = (b.shown_w + s.half_x) >> s.half_x;
    const h = (b.shown_h + s.half_y) >> s.half_y;
    fillGrid(u8, f.chroma_sizes, f.stride, b.x >> s.half_x, b.y >> s.half_y, w, h, b.uv_tx);
    fillGrid([2]u8, f.chroma_levels, f.stride, b.x >> s.half_x, b.y >> s.half_y, w, h, levels[2..4].*);
}

fn fillGrid(comptime T: type, grid: []T, stride: usize, x: usize, y: usize, w: usize, h: usize, value: T) void {
    for (y..y + h) |row| @memset(grid[row * stride + x ..][0..w], value);
}

fn noteBlock(t: *Tile, b: *const Block) void {
    const f = t.frame;
    const d = &tables.block_sizes[b.size];
    const tx = &tables.tx_sizes[b.tx];
    const mode: u8 = if (b.mode == .filter) 0 else @backingInt(b.mode);
    for ([_]*Sides{ &t.above, &t.left }, [_]usize{ b.above, b.left }, [_]usize{ b.w, b.h }, [_]u8{ d.log_w, d.log_h }, [_]u8{ tx.log_w, tx.log_h }) |s, at, len, log_block, log_tx| {
        @memset(s.mode[at..][0..len], mode);
        @memset(s.skip[at..][0..len], @intFromBool(b.skip));
        @memset(s.intra_tx[at..][0..len], if (b.is_intra) log_tx else log_block);
        if (b.is_intra) @memset(s.tx[at..][0..len], log_tx);
        @memset(s.palette[at..][0..len], b.palette[0]);
        @memset(s.uv_palette[at..][0..len], b.palette[1]);
        @memset(s.is_intra[at..][0..len], @intFromBool(b.is_intra));
    }
    if (b.has_chroma) {
        const s = f.sequence;
        @memset(t.above.uv_mode[b.above >> s.half_x ..][0 .. (b.w + s.half_x) >> s.half_x], @backingInt(b.uv_mode));
        @memset(t.left.uv_mode[b.left >> s.half_y ..][0 .. (b.h + s.half_y) >> s.half_y], @backingInt(b.uv_mode));
    }
    if (b.palette[0] > 0) t.noteColors(b, 0, 1);
    if (b.palette[1] > 0) t.noteColors(b, 1, 3);
    if (!b.skip) {
        for (b.y >> 1..(b.y + b.shown_h + 1) >> 1) |row| {
            @memset(f.sharp_blocks[row * (f.stride / 2) + (b.x >> 1) ..][0 .. (b.shown_w + 1) >> 1], 1);
        }
    }
    if (f.header.block_copy and b.is_intra) fillGrid(Frame.Vector, f.vectors, f.stride, b.x, b.y, b.w, b.h, .{ .size = b.size });
}

fn noteColors(t: *Tile, b: *const Block, from: usize, to: usize) void {
    for (from..to) |plane| {
        for (t.above_colors[b.above..][0..b.w]) |*c| c[plane] = t.colors[plane];
        for (t.left_colors[b.left..][0..b.h]) |*c| c[plane] = t.colors[plane];
    }
}

fn decodeCopy(t: *Tile, b: *Block) Error!void {
    const f = t.frame;
    const s = f.sequence;
    const vector = try block_copy.readVector(&t.r, &t.p.modes, f, .{
        .x = b.x,
        .y = b.y,
        .size = b.size,
        .has_top_right = b.edges & 1 != 0,
        .has_chroma = b.has_chroma,
        .left_column = t.left_column,
        .top_row = t.top_row,
        .right_column = t.right_column,
        .bottom_row = t.bottom_row,
    });
    t.readSplits(b);
    b.uv_tx = if (!b.skip and f.header.lossless[b.segment]) tables.tx_4x4 else t.chromaTx(b.size);
    block_copy.copy(&f.picture, 0, b.x * 4, b.y * 4, b.w * 4, b.h * 4, vector, f.columns * 4, f.rows * 4);
    if (b.has_chroma) for (1..3) |plane| {
        const w = ((b.w + s.half_x) >> s.half_x) * 4;
        const h = ((b.h + s.half_y) >> s.half_y) * 4;
        block_copy.copy(&f.picture, @intCast(plane), (b.x >> s.half_x) * 4, (b.y >> s.half_y) * 4, w, h, vector, f.columns * 4, f.rows * 4);
    };
    fillGrid(Frame.Vector, f.vectors, f.stride, b.x, b.y, b.w, b.h, vector);
    t.addCopyResidual(b);
}

fn readSplits(t: *Tile, b: *Block) void {
    const h = t.frame.header;
    const d = &tables.block_sizes[b.size];
    t.split = @splat(0);
    b.tx = tables.largest_tx[b.size][0];
    if (!b.skip and h.lossless[b.segment]) b.tx = tables.tx_4x4;
    if (!h.selects_tx) return;
    if (b.skip or b.tx == tables.tx_4x4) {
        @memset(t.above.tx[b.above..][0..b.w], if (b.skip) d.log_w else 0);
        @memset(t.left.tx[b.left..][0..b.h], if (b.skip) d.log_h else 0);
        return;
    }
    const tx = &tables.tx_sizes[b.tx];
    var y: usize = 0;
    while (y < b.h) : (y += tx.h) {
        var x: usize = 0;
        while (x < b.w) : (x += tx.w) t.readSplit(b.tx, 0, b.x + x, b.y + y, x / tx.w, y / tx.h);
    }
}

fn readSplit(t: *Tile, size: u8, depth: u2, x: usize, y: usize, column: usize, row: usize) void {
    const f = t.frame;
    const tx = &tables.tx_sizes[size];
    const above = t.above.tx[x - t.left_column ..];
    const left = t.left.tx[y & 31 ..];
    var splits = false;
    if (depth < 2 and size != tables.tx_4x4) {
        const class = 2 * (4 - @as(usize, tx.max)) - depth;
        const context = @as(usize, @intFromBool(above[0] < tx.log_w)) + @intFromBool(left[0] < tx.log_h);
        splits = t.r.flag(&t.p.modes.tx_split[class][context]) == 1;
        if (splits) t.split[depth] |= @as(u16, 1) << @intCast(row * 4 + column);
    }
    if (!splits or tx.max <= 1) {
        @memset(above[0..tx.w], if (splits) 0 else tx.log_w);
        @memset(left[0..tx.h], if (splits) 0 else tx.log_h);
        return;
    }
    const half = &tables.tx_sizes[tx.half];
    for (0..if (tx.h >= tx.w) 2 else 1) |j| for (0..if (tx.w >= tx.h) 2 else 1) |i| {
        const next_x = x + i * half.w;
        const next_y = y + j * half.h;
        if (next_x < f.columns and next_y < f.rows) t.readSplit(tx.half, depth + 1, next_x, next_y, column * 2 + i, row * 2 + j);
    };
}

fn addCopyResidual(t: *Tile, b: *const Block) void {
    const s = t.frame.sequence;
    const tx = &tables.tx_sizes[b.tx];
    var from_y: usize = 0;
    while (from_y < b.h) : (from_y += 16) {
        var from_x: usize = 0;
        while (from_x < b.w) : (from_x += 16) {
            var y = from_y;
            while (y < @min(b.shown_h, from_y + 16)) : (y += tx.h) {
                var x = from_x;
                while (x < @min(b.shown_w, from_x + 16)) : (x += tx.w) t.addSplit(b, b.tx, 0, b.x + x, b.y + y, x / tx.w, y / tx.h);
            }
            if (b.has_chroma) for (1..3) |plane| t.addCopyChroma(b, @intCast(plane), from_x >> s.half_x, from_y >> s.half_y);
        }
    }
}

fn addCopyChroma(t: *Tile, b: *const Block, plane: u2, from_x: usize, from_y: usize) void {
    const s = t.frame.sequence;
    const tx = &tables.tx_sizes[b.uv_tx];
    const end_x = @min((b.shown_w + s.half_x) >> s.half_x, from_x + (@as(usize, 16) >> s.half_x));
    const end_y = @min((b.shown_h + s.half_y) >> s.half_y, from_y + (@as(usize, 16) >> s.half_y));
    var y = from_y;
    while (y < end_y) : (y += tx.h) {
        var x = from_x;
        while (x < end_x) : (x += tx.w) {
            t.addResidual(b, plane, b.uv_tx, (b.x >> s.half_x) + x, (b.y >> s.half_y) + y, (b.above >> s.half_x) + x, (b.left >> s.half_y) + y);
        }
    }
}

fn addSplit(t: *Tile, b: *const Block, size: u8, depth: u2, x: usize, y: usize, column: usize, row: usize) void {
    const f = t.frame;
    const tx = &tables.tx_sizes[size];
    const splits = depth < 2 and t.split[depth] != 0 and t.split[depth] >> @intCast(row * 4 + column) & 1 == 1;
    if (!splits) return t.addResidual(b, 0, size, x, y, x - t.left_column, y & 31);
    const half = &tables.tx_sizes[tx.half];
    for (0..if (tx.h >= tx.w) 2 else 1) |j| for (0..if (tx.w >= tx.h) 2 else 1) |i| {
        const next_x = x + i * half.w;
        const next_y = y + j * half.h;
        if (next_x < f.columns and next_y < f.rows) t.addSplit(b, tx.half, depth + 1, next_x, next_y, column * 2 + i, row * 2 + j);
    };
}
