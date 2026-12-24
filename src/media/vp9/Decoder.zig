//! Decodes VP9 video of profile 0: 8 bits per sample, with chroma at half the resolution.
//!
//! The parts whose results are fixed by the format follow libvpx.
//! Copyright (c) 2010 The WebM project authors. All Rights Reserved.
//! Use of this source code is governed by a BSD-style license.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const BoolReader = @import("BoolReader.zig");
const entropy = @import("entropy.zig");
const filter = @import("filter.zig");
const predict = @import("predict.zig");
const tables = @import("tables.zig");
const transform = @import("transform.zig");
const Mode = predict.Mode;

const Decoder = @This();

pub const Error = error{ InvalidVp9, UnsupportedVp9, OutOfMemory };

const max_size = 8192;

pub const Frame = struct {
    refs: std.atomic.Value(u32) = .init(1),
    gpa: Allocator,
    width: u32,
    height: u32,
    data: []align(64) u8,
    planes: [3]predict.Plane,
    /// The motion of every 8x8 block, which predicts that of the next frame.
    motion: []Motion,
    colors: Colors = .{},

    pub const Colors = struct {
        matrix: enum { unknown, bt601, bt709, bt2020 } = .unknown,
        full_range: bool = false,
    };

    const Motion = struct { refs: [2]i8 = .{ 0, -1 }, mv: [2]Mv = @splat(.{}) };

    fn create(gpa: Allocator, width: u32, height: u32) Allocator.Error!*Frame {
        const f = try gpa.create(Frame);
        errdefer gpa.destroy(f);
        const w = std.mem.alignForward(usize, width, 64);
        const h = std.mem.alignForward(usize, height, 64);
        const data = try gpa.alignedAlloc(u8, .@"64", w * h * 3 / 2);
        errdefer gpa.free(data);
        const motion = try gpa.alloc(Motion, @as(usize, (width + 7) / 8) * ((height + 7) / 8));
        @memset(motion, .{});
        const chroma = data[w * h ..];
        const half_width = (width + 1) / 2;
        const half_height = (height + 1) / 2;
        f.* = .{
            .gpa = gpa,
            .width = width,
            .height = height,
            .data = data,
            .motion = motion,
            .planes = .{
                .{ .data = data.ptr, .stride = w, .width = width, .height = height },
                .{ .data = chroma.ptr, .stride = w / 2, .width = half_width, .height = half_height },
                .{ .data = chroma.ptr + w * h / 4, .stride = w / 2, .width = half_width, .height = half_height },
            },
        };
        return f;
    }

    pub fn retain(f: *Frame) *Frame {
        _ = f.refs.fetchAdd(1, .monotonic);
        return f;
    }

    pub fn release(f: *Frame) void {
        if (f.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = f.gpa;
        gpa.free(f.data);
        gpa.free(f.motion);
        gpa.destroy(f);
    }
};

const Mv = struct {
    row: i16 = 0,
    col: i16 = 0,

    fn eql(a: Mv, b: Mv) bool {
        return a.row == b.row and a.col == b.col;
    }

    fn isSmall(m: Mv) bool {
        return @abs(m.row) < 64 and @abs(m.col) < 64;
    }

    /// Drops eighths of a pixel if they may not be used.
    fn lower(m: Mv, high_precision: bool) Mv {
        if (high_precision and m.isSmall()) return m;
        return .{ .row = m.row - @rem(m.row, 2), .col = m.col - @rem(m.col, 2) };
    }
};

/// Sizes of blocks: 4x4, 4x8, 8x4, 8x8, 8x16 and so on up to 64x64.
const Size = u4;
const size_8x8 = 3;
/// Binary logarithms of the size in units of 4 pixels.
const wide_log = [13]u3{ 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4 };
const high_log = [13]u3{ 0, 1, 0, 1, 2, 1, 2, 3, 2, 3, 4, 3, 4 };

const Block = struct {
    size: Size,
    mode: Mode = .dc,
    uv_mode: Mode = .dc,
    segment: u3 = 0,
    segment_predicted: bool = false,
    skip: bool = false,
    tx: u2 = 0,
    interp: u8 = 3,
    /// 0 is this frame, 1 to 3 are the last, golden and alternate frames, -1 is none.
    refs: [2]i8 = .{ 0, -1 },
    mv: [2]Mv = @splat(.{}),
    /// The quarters of an 8x8 block.
    modes: [4]Mode = @splat(.dc),
    mvs: [4][2]Mv = @splat(@splat(.{})),

    fn isInter(b: *const Block) bool {
        return b.refs[0] > 0;
    }

    fn isCompound(b: *const Block) bool {
        return b.refs[1] > 0;
    }

    fn uvTx(b: *const Block) u2 {
        if (b.size < size_8x8) return 0;
        return @min(b.tx, @min(3, @min(wide_log[b.size], high_log[b.size]) - 1));
    }
};

const Feature = enum(u2) { quantizer, filter_level, reference, skip };

const Segmentation = struct {
    enabled: bool = false,
    update_map: bool = false,
    temporal: bool = false,
    absolute: bool = false,
    tree: [7]u8 = @splat(255),
    predicted: [3]u8 = @splat(255),
    features: [8][4]?i16 = @splat(@splat(null)),

    fn get(s: *const Segmentation, segment: u3, feature: Feature) ?i16 {
        return if (s.enabled) s.features[segment][@backingInt(feature)] else null;
    }
};

const Header = struct {
    is_key: bool = false,
    intra_only: bool = false,
    show: bool = false,
    resilient: bool = false,
    refresh: u8 = 0,
    refs: [3]u3 = @splat(0),
    sign_bias: [4]bool = @splat(false),
    high_precision: bool = false,
    /// 4 leaves the choice to each block.
    interp: u8 = 0,
    refresh_context: bool = false,
    parallel: bool = false,
    context: u2 = 0,
    filter_level: u6 = 0,
    sharpness: u3 = 0,
    lossless: bool = false,
    tile_columns: u3 = 0,
    tile_rows: u2 = 0,
    /// 4 leaves the choice to each block.
    tx_mode: u3 = 0,
    /// 0 for one reference, 1 for two, 2 leaves the choice to each block.
    compound: u8 = 0,
    fixed_ref: i8 = 0,
    var_refs: [2]i8 = @splat(0),

    fn isIntra(h: *const Header) bool {
        return h.is_key or h.intra_only;
    }
};

gpa: Allocator,
io: Io,
width: u32 = 0,
height: u32 = 0,
columns: u32 = 0,
rows: u32 = 0,
slots: [8]?*Frame = @splat(null),
frame: ?*Frame = null,
/// The frame decoded before, whose motion predicts this one.
previous: ?*Frame = null,
previous_header: Header = .{},
h: Header = .{},
segmentation: Segmentation = .{},
ref_deltas: [4]i8 = .{ 1, 0, -1, -1 },
mode_deltas: [2]i8 = .{ 0, 0 },
use_deltas: bool = false,
colors: Frame.Colors = .{},
contexts: [4]entropy.Probabilities = @splat(.{}),
p: entropy.Probabilities = .{},
/// Factors of the constant and the other coefficients, by segment, for luma and chroma.
quantizers: [8][2][2]i32 = undefined,
levels: [8][4][2]u6 = undefined,
use_previous_motion: bool = false,
blocks: []Block = &.{},
grid: []*Block = &.{},
segments: [2][]u8 = .{ &.{}, &.{} },
above: [3][]u8 = .{ &.{}, &.{}, &.{} },
above_partition: []u8 = &.{},

pub fn init(gpa: Allocator, io: Io) Decoder {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(d: *Decoder) void {
    d.reset();
    d.freeBuffers();
}

/// Forgets all frames, so that decoding can continue at another key frame.
pub fn reset(d: *Decoder) void {
    for (&d.slots) |*s| {
        if (s.*) |f| f.release();
        s.* = null;
    }
    if (d.previous) |f| f.release();
    d.previous = null;
}

fn freeBuffers(d: *Decoder) void {
    d.gpa.free(d.blocks);
    d.gpa.free(d.grid);
    for (d.segments) |s| d.gpa.free(s);
    for (d.above) |a| d.gpa.free(a);
    d.gpa.free(d.above_partition);
    d.blocks = &.{};
    d.grid = &.{};
    d.segments = @splat(&.{});
    d.above = @splat(&.{});
    d.above_partition = &.{};
    d.width = 0;
    d.height = 0;
}

fn resize(d: *Decoder, width: u32, height: u32) Error!void {
    if (width > max_size or height > max_size) return error.UnsupportedVp9;
    if (width == d.width and height == d.height) return;
    d.freeBuffers();
    d.columns = (width + 7) / 8;
    d.rows = (height + 7) / 8;
    const count = @as(usize, d.columns) * d.rows;
    d.blocks = try d.gpa.alloc(Block, count);
    d.grid = try d.gpa.alloc(*Block, count);
    for (&d.segments) |*s| {
        s.* = try d.gpa.alloc(u8, count);
        @memset(s.*, 0);
    }
    const aligned = std.mem.alignForward(usize, d.columns, 8);
    for (&d.above) |*a| a.* = try d.gpa.alloc(u8, aligned * 2);
    d.above_partition = try d.gpa.alloc(u8, aligned);
    d.width = width;
    d.height = height;
}

/// Decodes a packet, and returns the picture to show, if there is one. The caller releases it.
pub fn decode(d: *Decoder, packet: []const u8) Error!?*Frame {
    if (packet.len == 0) return error.InvalidVp9;
    var shown: ?*Frame = null;
    errdefer if (shown) |f| f.release();
    var rest = packet;
    const marker = packet[packet.len - 1];
    if (marker & 0xE0 == 0xC0) {
        const count: usize = (marker & 7) + 1;
        const bytes: usize = (marker >> 3 & 3) + 1;
        const index_len = 2 + bytes * count;
        if (packet.len >= index_len and packet[packet.len - index_len] == marker) {
            const sizes = packet[packet.len - index_len + 1 ..];
            rest = packet[0 .. packet.len - index_len];
            for (0..count) |i| {
                var size: usize = 0;
                for (0..bytes) |b| size |= @as(usize, sizes[i * bytes + b]) << @intCast(8 * b);
                if (size > rest.len) return error.InvalidVp9;
                if (size > 0) try d.decodeInto(rest[0..size], &shown);
                rest = rest[size..];
            }
            return shown;
        }
    }
    try d.decodeInto(rest, &shown);
    return shown;
}

fn decodeInto(d: *Decoder, data: []const u8, shown: *?*Frame) Error!void {
    const frame = try d.decodeFrame(data) orelse return;
    if (shown.*) |old| old.release();
    shown.* = frame;
}

const Bits = struct {
    data: []const u8,
    at: usize = 0,

    fn bit(b: *Bits) Error!bool {
        return try b.take(1) != 0;
    }

    fn take(b: *Bits, n: u5) Error!u32 {
        var v: u32 = 0;
        for (0..n) |_| {
            if (b.at / 8 >= b.data.len) return error.InvalidVp9;
            v = v << 1 | (b.data[b.at / 8] >> @intCast(7 - b.at % 8) & 1);
            b.at += 1;
        }
        return v;
    }

    fn signed(b: *Bits, n: u5) Error!i16 {
        const v: i16 = @intCast(try b.take(n));
        return if (try b.bit()) -v else v;
    }

    fn sync(b: *Bits) Error!void {
        if (try b.take(24) != 0x498342) return error.InvalidVp9;
    }
};

fn decodeFrame(d: *Decoder, data: []const u8) Error!?*Frame {
    var bits: Bits = .{ .data = data };
    if (try bits.take(2) != 2) return error.InvalidVp9;
    if (try bits.take(2) != 0) return error.UnsupportedVp9;
    if (try bits.bit()) {
        const f = d.slots[try bits.take(3)] orelse return error.InvalidVp9;
        return f.retain();
    }
    var h: Header = .{};
    h.is_key = !try bits.bit();
    h.show = try bits.bit();
    h.resilient = try bits.bit();
    var reset_contexts: u32 = 0;
    var width: u32 = 0;
    var height: u32 = 0;
    if (h.is_key) {
        try bits.sync();
        const color_space = try bits.take(3);
        if (color_space == 7) return error.UnsupportedVp9;
        d.colors = .{
            .matrix = switch (color_space) {
                0, 6 => .unknown,
                2 => .bt709,
                5 => .bt2020,
                else => .bt601,
            },
            .full_range = try bits.bit(),
        };
        h.refresh = 0xFF;
        width = try bits.take(16) + 1;
        height = try bits.take(16) + 1;
    } else {
        h.intra_only = if (h.show) false else try bits.bit();
        reset_contexts = if (h.resilient) 0 else try bits.take(2);
        if (h.intra_only) {
            try bits.sync();
            h.refresh = @intCast(try bits.take(8));
            width = try bits.take(16) + 1;
            height = try bits.take(16) + 1;
        } else {
            h.refresh = @intCast(try bits.take(8));
            for (&h.refs, h.sign_bias[1..]) |*r, *bias| {
                r.* = @intCast(try bits.take(3));
                bias.* = try bits.bit();
            }
            for (h.refs) |r| if (try bits.bit()) {
                const f = d.slots[r] orelse return error.InvalidVp9;
                width = f.width;
                height = f.height;
                break;
            };
            if (width == 0) {
                width = try bits.take(16) + 1;
                height = try bits.take(16) + 1;
            }
        }
    }
    if (try bits.bit()) _ = try bits.take(16) + try bits.take(16);
    const same_size = width == d.width and height == d.height;
    try d.resize(width, height);
    if (!h.isIntra()) {
        var any_fits = false;
        for (h.refs) |r| any_fits = fits(d.slots[r] orelse return error.InvalidVp9, width, height) or any_fits;
        if (!any_fits) return error.InvalidVp9;
        h.high_precision = try bits.bit();
        h.interp = if (try bits.bit()) 4 else ([4]u8{ 1, 0, 2, 3 })[try bits.take(2)];
    }
    if (h.resilient) h.parallel = true else {
        h.refresh_context = try bits.bit();
        h.parallel = try bits.bit();
    }
    h.context = @intCast(try bits.take(2));
    if (h.isIntra() or h.resilient) {
        d.segmentation = .{};
        for (d.segments) |s| @memset(s, 0);
        d.ref_deltas = .{ 1, 0, -1, -1 };
        d.mode_deltas = .{ 0, 0 };
        if (h.is_key or h.resilient or reset_contexts == 3) {
            d.contexts = @splat(.{});
        } else if (reset_contexts == 2) d.contexts[h.context] = .{};
        h.context = 0;
    }
    try d.readFilter(&h, &bits);
    try d.readQuantizers(&h, &bits);

    const sb_columns = (d.columns + 7) / 8;
    while (@as(u32, 64) << h.tile_columns < sb_columns) h.tile_columns += 1;
    while (sb_columns >> (h.tile_columns + 1) >= 4 and try bits.bit()) h.tile_columns += 1;
    if (try bits.bit()) h.tile_rows = 1 + @as(u2, @intFromBool(try bits.bit()));
    const header_len = try bits.take(16);
    const start = (bits.at + 7) / 8;
    if (header_len == 0 or start + header_len > data.len) return error.InvalidVp9;

    const last = &d.previous_header;
    d.use_previous_motion = !h.resilient and same_size and d.previous != null and !last.intra_only and last.show and !last.is_key;
    d.h = h;
    d.p = d.contexts[h.context];
    try d.readProbabilities(data[start..][0..header_len]);

    const frame = try Frame.create(d.gpa, width, height);
    defer frame.release();
    d.frame = frame;
    defer d.frame = null;
    try d.decodeTiles(data[start + header_len ..]);
    if (h.filter_level > 0) d.filterFrame();

    if (h.refresh_context) d.contexts[h.context] = d.p;
    for (&d.slots, 0..) |*s, i| if (h.refresh >> @intCast(i) & 1 != 0) {
        if (s.*) |old| old.release();
        s.* = frame.retain();
    };
    if (d.previous) |old| old.release();
    d.previous = frame.retain();
    d.previous_header = d.h;
    if (d.segmentation.enabled) std.mem.swap([]u8, &d.segments[0], &d.segments[1]);
    return if (h.show) frame.retain() else null;
}

/// Whether a frame can be scaled to predict one of another size.
fn fits(f: *const Frame, width: u32, height: u32) bool {
    return 2 * width >= f.width and 2 * height >= f.height and width <= 16 * f.width and height <= 16 * f.height;
}

fn readFilter(d: *Decoder, h: *Header, bits: *Bits) Error!void {
    h.filter_level = @intCast(try bits.take(6));
    h.sharpness = @intCast(try bits.take(3));
    d.use_deltas = try bits.bit();
    if (!d.use_deltas or !try bits.bit()) return;
    for (&d.ref_deltas) |*x| if (try bits.bit()) {
        x.* = @intCast(try bits.signed(6));
    };
    for (&d.mode_deltas) |*x| if (try bits.bit()) {
        x.* = @intCast(try bits.signed(6));
    };
}

fn readQuantizers(d: *Decoder, h: *Header, bits: *Bits) Error!void {
    const base: i16 = @intCast(try bits.take(8));
    var deltas: [3]i16 = @splat(0);
    for (&deltas) |*x| if (try bits.bit()) {
        x.* = try bits.signed(4);
    };
    h.lossless = base == 0 and std.mem.allEqual(i16, &deltas, 0);

    const s = &d.segmentation;
    s.update_map = false;
    s.temporal = false;
    s.enabled = try bits.bit();
    if (s.enabled) {
        s.update_map = try bits.bit();
        if (s.update_map) {
            for (&s.tree) |*x| x.* = if (try bits.bit()) @intCast(try bits.take(8)) else 255;
            s.temporal = try bits.bit();
            for (&s.predicted) |*x| x.* = if (s.temporal and try bits.bit()) @intCast(try bits.take(8)) else 255;
        }
        if (try bits.bit()) {
            s.absolute = try bits.bit();
            for (&s.features) |*segment| for (segment, [4]u5{ 8, 6, 2, 0 }, [4]i16{ 255, 63, 3, 0 }, 0..) |*x, size, max, i| {
                x.* = null;
                if (!try bits.bit()) continue;
                const v = @min(max, @as(i16, @intCast(try bits.take(size))));
                x.* = if (i < 2 and try bits.bit()) -v else v;
            };
        }
    }
    for (&d.quantizers, &d.levels, 0..) |*q, *levels, i| {
        var index = base;
        if (s.get(@intCast(i), .quantizer)) |v| index = std.math.clamp(if (s.absolute) v else base + v, 0, 255);
        const at = struct {
            fn at(x: i16) usize {
                return @intCast(std.math.clamp(x, 0, 255));
            }
        }.at;
        q.* = .{
            .{ tables.dc_quant[at(index + deltas[0])], tables.ac_quant[at(index)] },
            .{ tables.dc_quant[at(index + deltas[1])], tables.ac_quant[at(index + deltas[2])] },
        };
        var level: i16 = h.filter_level;
        if (s.get(@intCast(i), .filter_level)) |v| level = std.math.clamp(if (s.absolute) v else level + v, 0, 63);
        const scale: i16 = if (h.filter_level >= 32) 2 else 1;
        for (levels, 0..) |*by_mode, ref| for (by_mode, 0..) |*x, mode| {
            var v = level;
            if (d.use_deltas) {
                v += d.ref_deltas[ref] * scale;
                if (ref > 0) v += d.mode_deltas[mode] * scale;
            }
            x.* = @intCast(std.math.clamp(v, 0, 63));
        };
    }
}

fn readProbabilities(d: *Decoder, data: []const u8) Error!void {
    var reader = try BoolReader.init(data);
    const r = &reader;
    const h = &d.h;
    const p = &d.p;
    const update = entropy.update;
    if (!h.lossless) {
        h.tx_mode = @intCast(r.literal(2));
        if (h.tx_mode == 3) h.tx_mode += r.bit();
    }
    if (h.tx_mode == 4) for (&p.tx, 1..) |*contexts, n| for (contexts) |*x| for (x[0..n]) |*y| update(r, y);
    for (p.coefficients[0..@min(4, @as(usize, h.tx_mode) + 1)]) |*size| if (r.bit() != 0) {
        for (size) |*plane| for (plane) |*ref| for (ref, 0..) |*band, i| {
            for (band[0..if (i == 0) 3 else 6]) |*nodes| for (nodes) |*x| update(r, x);
        };
    };
    for (&p.skip) |*x| update(r, x);
    if (h.isIntra()) return;
    for (&p.inter_mode) |*nodes| for (nodes) |*x| update(r, x);
    if (h.interp == 4) for (&p.interp) |*nodes| for (nodes) |*x| update(r, x);
    for (&p.intra_inter) |*x| update(r, x);
    const bias = h.sign_bias;
    if (bias[2] != bias[1] or bias[3] != bias[1]) {
        if (r.bit() != 0) h.compound = 1 + @as(u8, r.bit());
        if (bias[1] == bias[2]) {
            h.fixed_ref = 3;
            h.var_refs = .{ 1, 2 };
        } else if (bias[1] == bias[3]) {
            h.fixed_ref = 2;
            h.var_refs = .{ 1, 3 };
        } else {
            h.fixed_ref = 1;
            h.var_refs = .{ 2, 3 };
        }
    }
    if (h.compound == 2) for (&p.comp_inter) |*x| update(r, x);
    if (h.compound != 1) for (&p.single_ref) |*nodes| for (nodes) |*x| update(r, x);
    if (h.compound != 0) for (&p.comp_ref) |*x| update(r, x);
    for (&p.y_mode) |*nodes| for (nodes) |*x| update(r, x);
    for (&p.partition) |*nodes| for (nodes) |*x| update(r, x);
    entropy.updateMotion(r, &p.joints);
    for (&p.components) |*c| {
        entropy.updateMotion(r, (&c.sign)[0..1]);
        entropy.updateMotion(r, &c.classes);
        entropy.updateMotion(r, (&c.class0)[0..1]);
        entropy.updateMotion(r, &c.bits);
    }
    for (&p.components) |*c| {
        for (&c.class0_fraction) |*x| entropy.updateMotion(r, x);
        entropy.updateMotion(r, &c.fraction);
    }
    if (h.high_precision) for (&p.components) |*c| {
        entropy.updateMotion(r, (&c.class0_high)[0..1]);
        entropy.updateMotion(r, (&c.high)[0..1]);
    };
}

fn tileStart(index: usize, blocks: u32, log: u3) u32 {
    const units: usize = (blocks + 7) / 8;
    return @min(blocks, @as(u32, @intCast((index * units >> log) * 8)));
}

fn decodeTiles(d: *Decoder, data: []const u8) Error!void {
    for (d.above) |a| @memset(a, 0);
    @memset(d.above_partition, 0);
    const columns = @as(usize, 1) << d.h.tile_columns;
    const rows = @as(usize, 1) << d.h.tile_rows;
    var parts: [4][64][]const u8 = undefined;
    var rest = data;
    for (0..rows) |r| for (0..columns) |c| {
        var size = rest.len;
        if (r + 1 < rows or c + 1 < columns) {
            if (rest.len < 4) return error.InvalidVp9;
            size = std.mem.readInt(u32, rest[0..4], .big);
            rest = rest[4..];
            if (size > rest.len) return error.InvalidVp9;
        }
        parts[r][c] = rest[0..size];
        rest = rest[size..];
    };
    const tiles = try d.gpa.alloc(Tile, columns);
    defer d.gpa.free(tiles);
    var group: Io.Group = .init;
    for (tiles, 0..) |*t, c| {
        t.d = d;
        t.result = {};
        t.first = tileStart(c, d.columns, d.h.tile_columns);
        t.end = tileStart(c + 1, d.columns, d.h.tile_columns);
        for (0..rows) |r| t.parts[r] = parts[r][c];
        @memset(&t.coefficients, 0);
        t.counts = std.mem.zeroes(entropy.Counts);
        if (c + 1 < columns) group.async(d.io, Tile.run, .{t}) else t.run();
    }
    group.await(d.io) catch |err| switch (err) {
        error.Canceled => d.io.recancel(),
    };
    for (tiles) |*t| try t.result;
    if (d.h.parallel) return;
    for (tiles[1..]) |*t| tiles[0].counts.merge(&t.counts);
    const counts = &tiles[0].counts;
    const old = &d.contexts[d.h.context];
    entropy.adaptCoefficients(&d.p, old, counts, if (!d.h.isIntra() and d.previous_header.is_key) 128 else 112);
    if (!d.h.isIntra()) entropy.adaptModes(&d.p, old, counts, d.h.interp == 4, d.h.tx_mode == 4, d.h.high_precision);
}

const Scan = struct { order: []const u16, neighbors: []const [2]u16 };

/// Coefficients are stored column by column, so the tables, which count along rows, are turned.
fn makeScan(comptime n: usize, comptime table: [n * n]u16, comptime kind: enum { default, column, row }) Scan {
    const S = struct {
        const order = blk: {
            @setEvalBranchQuota(10000);
            var out: [n * n]u16 = undefined;
            for (&out, table) |*o, at| o.* = at % n * n + at / n;
            break :blk out;
        };
        /// The coefficients read before, whose sizes predict that of the next one.
        const neighbors = blk: {
            @setEvalBranchQuota(20000);
            var out: [n * n + 1][2]u16 = @splat(.{ 0, 0 });
            for (out[1 .. n * n], order[1..]) |*o, at| {
                const c = at / n;
                const r = at % n;
                const up = if (r > 0) at - 1 else at - n;
                const left = if (c > 0) at - n else at - 1;
                o.* = if (r == 0 or c == 0) .{ up, left } else switch (kind) {
                    .default => .{ up, left },
                    .column => .{ up, up },
                    .row => .{ left, left },
                };
            }
            break :blk out;
        };
    };
    return .{ .order = &S.order, .neighbors = &S.neighbors };
}

/// By size and kind of the transform.
const scans = blk: {
    const small = [3]Scan{ makeScan(4, tables.default_scan_4x4, .default), makeScan(4, tables.row_scan_4x4, .row), makeScan(4, tables.col_scan_4x4, .column) };
    const middle = [3]Scan{ makeScan(8, tables.default_scan_8x8, .default), makeScan(8, tables.row_scan_8x8, .row), makeScan(8, tables.col_scan_8x8, .column) };
    const large = [3]Scan{ makeScan(16, tables.default_scan_16x16, .default), makeScan(16, tables.row_scan_16x16, .row), makeScan(16, tables.col_scan_16x16, .column) };
    const huge = makeScan(32, tables.default_scan_32x32, .default);
    break :blk [4][4]Scan{
        .{ small[0], small[1], small[2], small[0] },
        .{ middle[0], middle[1], middle[2], middle[0] },
        .{ large[0], large[1], large[2], large[0] },
        @splat(huge),
    };
};

const bands_small = [16]u8{ 0, 1, 1, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 5, 5, 5 };
const bands_large = [21]u8{ 0, 1, 1, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4 };

const kinds = [10]transform.Kind{ .dct_dct, .adst_dct, .dct_adst, .dct_dct, .adst_adst, .adst_dct, .dct_adst, .dct_adst, .adst_dct, .adst_adst };

/// Where to look for motion to predict that of a block, as rows and columns relative to it.
const candidates = [13][8][2]i8{
    small_candidates,                                                                                       small_candidates,                                                                                       small_candidates,                                                                                      small_candidates,
    .{ .{ 0, -1 }, .{ -1, 0 }, .{ 1, -1 }, .{ -1, -1 }, .{ 0, -2 }, .{ -2, 0 }, .{ -2, -1 }, .{ -1, -2 } }, .{ .{ -1, 0 }, .{ 0, -1 }, .{ -1, 1 }, .{ -1, -1 }, .{ -2, 0 }, .{ 0, -2 }, .{ -1, -2 }, .{ -2, -1 } }, .{ .{ -1, 0 }, .{ 0, -1 }, .{ -1, 1 }, .{ 1, -1 }, .{ -1, -1 }, .{ -3, 0 }, .{ 0, -3 }, .{ -3, -3 } }, .{ .{ 0, -1 }, .{ -1, 0 }, .{ 2, -1 }, .{ -1, -1 }, .{ -1, 1 }, .{ 0, -3 }, .{ -3, 0 }, .{ -3, -3 } },
    .{ .{ -1, 0 }, .{ 0, -1 }, .{ -1, 2 }, .{ -1, -1 }, .{ 1, -1 }, .{ -3, 0 }, .{ 0, -3 }, .{ -3, -3 } },  .{ .{ -1, 1 }, .{ 1, -1 }, .{ -1, 2 }, .{ 2, -1 }, .{ -1, -1 }, .{ -3, 0 }, .{ 0, -3 }, .{ -3, -3 } },  .{ .{ 0, -1 }, .{ -1, 0 }, .{ 4, -1 }, .{ -1, 2 }, .{ -1, -1 }, .{ 0, -3 }, .{ -3, 0 }, .{ 2, -1 } },  .{ .{ -1, 0 }, .{ 0, -1 }, .{ -1, 4 }, .{ 2, -1 }, .{ -1, -1 }, .{ -3, 0 }, .{ 0, -3 }, .{ -1, 2 } },
    .{ .{ -1, 3 }, .{ 3, -1 }, .{ -1, 4 }, .{ 4, -1 }, .{ -1, -1 }, .{ -1, 0 }, .{ 0, -1 }, .{ -1, 6 } },
};
const small_candidates = [8][2]i8{ .{ -1, 0 }, .{ 0, -1 }, .{ -1, -1 }, .{ -2, 0 }, .{ 0, -2 }, .{ -2, -1 }, .{ -1, -2 }, .{ -2, -2 } };

/// Decodes one column of tiles.
const Tile = struct {
    d: *Decoder,
    r: BoolReader,
    parts: [4][]const u8,
    result: Error!void,
    /// The columns this tile covers, in units of 8 pixels like all positions below.
    first: u32,
    end: u32,
    row: u32,
    col: u32,
    b: *Block,
    above: ?*const Block,
    left: ?*const Block,
    left_nonzero: [3][16]u8,
    left_partition: [8]u8,
    coefficients: [1024]i32 align(64),
    counts: entropy.Counts,
    scratch: predict.Scratch,

    fn run(t: *Tile) void {
        t.result = t.decode();
    }

    fn decode(t: *Tile) Error!void {
        const d = t.d;
        for (0..@as(usize, 1) << d.h.tile_rows) |i| {
            t.r = try .init(t.parts[i]);
            var row = tileStart(i, d.rows, d.h.tile_rows);
            const end = tileStart(i + 1, d.rows, d.h.tile_rows);
            while (row < end) : (row += 8) {
                t.left_nonzero = @splat(@splat(0));
                t.left_partition = @splat(0);
                var col = t.first;
                while (col < t.end) : (col += 8) try t.partition(row, col, 3);
            }
        }
    }

    /// Splits the square of `8 << log` pixels at a position into blocks.
    fn partition(t: *Tile, row: u32, col: u32, log: u2) Error!void {
        const d = t.d;
        if (row >= d.rows or col >= d.columns) return;
        const wide = @as(u32, 1) << log;
        const half = wide >> 1;
        const has_rows = row + half < d.rows;
        const has_cols = col + half < d.columns;
        const above = d.above_partition[col..][0..wide];
        const left = t.left_partition[row & 7 ..][0..wide];
        const ctx = @as(usize, log) * 4 + (left[0] >> log & 1) * 2 + (above[0] >> log & 1);
        const p: *const [3]u8 = if (d.h.isIntra()) &tables.key_partition[ctx] else &d.p.partition[ctx];
        const none = 0;
        const across = 1;
        const down = 2;
        const split = 3;
        const how: u8 = if (has_rows and has_cols)
            t.r.tree(&entropy.partition_tree, p)
        else if (has_cols)
            (if (t.r.read(p[1]) != 0) split else across)
        else if (has_rows)
            (if (t.r.read(p[2]) != 0) split else down)
        else
            split;
        t.counts.partition[ctx][how] += 1;
        const size: Size = @intCast(3 + 3 * @as(u8, log) - how);
        if (log == 0 or how == none) {
            try t.block(row, col, size);
        } else switch (how) {
            across => {
                try t.block(row, col, size);
                if (has_rows) try t.block(row + half, col, size);
            },
            down => {
                try t.block(row, col, size);
                if (has_cols) try t.block(row, col + half, size);
            },
            else => {
                try t.partition(row, col, log - 1);
                try t.partition(row, col + half, log - 1);
                try t.partition(row + half, col, log - 1);
                try t.partition(row + half, col + half, log - 1);
                return;
            },
        }
        @memset(above, @truncate(@as(u32, 15) << wide_log[size] & 15));
        @memset(left, @truncate(@as(u32, 15) << high_log[size] & 15));
    }

    fn block(t: *Tile, row: u32, col: u32, size: Size) Error!void {
        const d = t.d;
        const at = @as(usize, row) * d.columns + col;
        const b = &d.blocks[at];
        b.* = .{ .size = size };
        const wide = @min(@as(u32, 1) << (wide_log[size] -| 1), d.columns - col);
        const high = @min(@as(u32, 1) << (high_log[size] -| 1), d.rows - row);
        t.b = b;
        t.row = row;
        t.col = col;
        t.above = if (row > 0) d.grid[at - d.columns] else null;
        t.left = if (col > t.first) d.grid[at - 1] else null;
        for (0..high) |y| @memset(d.grid[at + y * d.columns ..][0..wide], b);

        try t.readModes(at, wide, high);
        if (b.skip) for (0..3) |plane| {
            const shift: u1 = @intFromBool(plane > 0);
            const w = @max(2, @as(usize, 1) << wide_log[size]) >> shift;
            const h = @max(2, @as(usize, 1) << high_log[size]) >> shift;
            @memset(d.above[plane][col * 2 >> shift ..][0..w], 0);
            @memset(t.left_nonzero[plane][(row & 7) * 2 >> shift ..][0..h], 0);
        };
        if (!b.isInter()) {
            for (0..3) |plane| _ = try t.residual(plane, false);
            return;
        }
        t.predictInter();
        if (b.skip) return;
        var any = false;
        for (0..3) |plane| any = try t.residual(plane, true) or any;
        if (!any and size >= size_8x8) b.skip = true;
    }

    fn readSegment(t: *Tile, at: usize, wide: u32, high: u32) u3 {
        const d = t.d;
        const s = &d.segmentation;
        if (!s.enabled) return 0;
        const old = d.segments[0];
        const new = d.segments[1];
        const intra = d.h.isIntra();
        var predicted: u8 = 7;
        for (0..high) |y| for (old[at + y * d.columns ..][0..wide]) |v| {
            predicted = @min(predicted, v);
        };
        if (!s.update_map) {
            for (0..high) |y| @memcpy(new[at + y * d.columns ..][0..wide], old[at + y * d.columns ..][0..wide]);
            return if (intra) 0 else @intCast(predicted);
        }
        var segment = predicted;
        if (!intra and s.temporal) {
            var ctx: usize = 0;
            for ([_]?*const Block{ t.above, t.left }) |n| if (n) |x| {
                ctx += @intFromBool(x.segment_predicted);
            };
            t.b.segment_predicted = t.r.read(s.predicted[ctx]) != 0;
        }
        if (!t.b.segment_predicted) segment = t.r.tree(&entropy.segment_tree, &s.tree);
        for (0..high) |y| @memset(new[at + y * d.columns ..][0..wide], segment);
        return @intCast(segment);
    }

    fn readModes(t: *Tile, at: usize, wide: u32, high: u32) Error!void {
        const d = t.d;
        const b = t.b;
        const r = &t.r;
        const s = &d.segmentation;
        b.segment = t.readSegment(at, wide, high);
        if (s.get(b.segment, .skip) != null) b.skip = true else {
            var ctx: usize = 0;
            for ([_]?*const Block{ t.above, t.left }) |n| if (n) |x| {
                ctx += @intFromBool(x.skip);
            };
            const bit = r.read(d.p.skip[ctx]);
            t.counts.skip[ctx][bit] += 1;
            b.skip = bit != 0;
        }
        var is_inter = false;
        if (!d.h.isIntra()) {
            if (s.get(b.segment, .reference)) |ref| is_inter = ref != 0 else {
                const intra_above = if (t.above) |x| !x.isInter() else false;
                const intra_left = if (t.left) |x| !x.isInter() else false;
                const ctx: usize = if (t.above != null and t.left != null)
                    (if (intra_above and intra_left) 3 else @intFromBool(intra_above or intra_left))
                else
                    2 * @as(usize, @intFromBool(intra_above or intra_left));
                const bit = r.read(d.p.intra_inter[ctx]);
                t.counts.intra_inter[ctx][bit] += 1;
                is_inter = bit != 0;
            }
        }
        const largest: u2 = @intCast(@min(3, b.size / 3));
        if (d.h.tx_mode == 4 and b.size >= size_8x8 and !(b.skip and is_inter)) {
            b.tx = t.readTx(largest);
        } else b.tx = @min(largest, @as(u2, @intCast(@min(3, d.h.tx_mode))));

        if (is_inter) {
            try t.readInter();
        } else t.readIntra();
        if (d.h.isIntra()) return;
        const motion = d.frame.?.motion;
        for (0..high) |y| @memset(motion[at + y * d.columns ..][0..wide], .{ .refs = b.refs, .mv = b.mv });
    }

    fn readTx(t: *Tile, largest: u2) u2 {
        var above: u8 = largest;
        var left: u8 = largest;
        if (t.above) |x| if (!x.skip) {
            above = x.tx;
        };
        if (t.left) |x| if (!x.skip) {
            left = x.tx;
        };
        if (t.left == null) left = above;
        if (t.above == null) above = left;
        const ctx = @intFromBool(above + left > largest);
        const p = &t.d.p.tx[largest - 1][ctx];
        var tx: u2 = 0;
        while (tx < largest and t.r.read(p[tx]) != 0) tx += 1;
        t.counts.tx[largest - 1][ctx][tx] += 1;
        return tx;
    }

    fn readIntra(t: *Tile) void {
        const b = t.b;
        const r = &t.r;
        const tree = &entropy.intra_mode_tree;
        const is_key = t.d.h.isIntra();
        const wide: usize = if (b.size >= size_8x8) 2 else @as(usize, 1) << wide_log[b.size];
        const high: usize = if (b.size >= size_8x8) 2 else @as(usize, 1) << high_log[b.size];
        const group = [13]u8{ 0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3 };
        var y: usize = 0;
        while (y < 2) : (y += high) {
            var x: usize = 0;
            while (x < 2) : (x += wide) {
                const i = 2 * y + x;
                const mode = if (is_key) blk: {
                    const above: Mode = if (y > 0) b.modes[x] else if (t.above) |n| n.modes[2 + x] else .dc;
                    const left: Mode = if (x > 0) b.modes[2 * y] else if (t.left) |n| n.modes[2 * y + 1] else .dc;
                    break :blk r.tree(tree, &tables.key_y_mode[@backingInt(above)][@backingInt(left)]);
                } else blk: {
                    const m = r.tree(tree, &t.d.p.y_mode[group[b.size]]);
                    t.counts.y_mode[group[b.size]][m] += 1;
                    break :blk m;
                };
                for (0..high) |dy| for (0..wide) |dx| {
                    b.modes[i + 2 * dy + dx] = @fromBackingInt(mode);
                };
            }
        }
        b.mode = b.modes[3];
        const y_mode = @backingInt(b.mode);
        const uv = r.tree(tree, if (is_key) &tables.key_uv_mode[y_mode] else &t.d.p.uv_mode[y_mode]);
        if (!is_key) t.counts.uv_mode[y_mode][uv] += 1;
        b.uv_mode = @fromBackingInt(uv);
    }

    fn readRefs(t: *Tile) void {
        const d = t.d;
        const b = t.b;
        const r = &t.r;
        if (d.segmentation.get(b.segment, .reference)) |ref| {
            b.refs = .{ @intCast(ref), -1 };
            return;
        }
        var compound = d.h.compound == 1;
        if (d.h.compound == 2) {
            const ctx = t.compoundContext();
            const bit = r.read(d.p.comp_inter[ctx]);
            t.counts.comp_inter[ctx][bit] += 1;
            compound = bit != 0;
        }
        if (compound) {
            const fixed: usize = @intFromBool(d.h.sign_bias[@intCast(d.h.fixed_ref)]);
            const ctx = t.compoundRefContext();
            const bit = r.read(d.p.comp_ref[ctx]);
            t.counts.comp_ref[ctx][bit] += 1;
            b.refs[fixed] = d.h.fixed_ref;
            b.refs[1 - fixed] = d.h.var_refs[bit];
            return;
        }
        const ctx = t.firstRefContext();
        const bit = r.read(d.p.single_ref[ctx][0]);
        t.counts.single_ref[ctx][0][bit] += 1;
        b.refs = .{ 1, -1 };
        if (bit == 0) return;
        const ctx2 = t.secondRefContext();
        const bit2 = r.read(d.p.single_ref[ctx2][1]);
        t.counts.single_ref[ctx2][1][bit2] += 1;
        b.refs[0] = 2 + @as(i8, bit2);
    }

    fn compoundContext(t: *const Tile) usize {
        const fixed = t.d.h.fixed_ref;
        if (t.above) |a| if (t.left) |l| {
            if (!a.isCompound() and !l.isCompound()) return @intFromBool((a.refs[0] == fixed) != (l.refs[0] == fixed));
            if (!a.isCompound()) return 2 + @as(usize, @intFromBool(a.refs[0] == fixed or !a.isInter()));
            if (!l.isCompound()) return 2 + @as(usize, @intFromBool(l.refs[0] == fixed or !l.isInter()));
            return 4;
        };
        const edge = t.above orelse t.left orelse return 1;
        return if (edge.isCompound()) 3 else @intFromBool(edge.refs[0] == fixed);
    }

    fn compoundRefContext(t: *const Tile) usize {
        const h = &t.d.h;
        const variable: usize = @intFromBool(!h.sign_bias[@intCast(h.fixed_ref)]);
        const other = h.var_refs[1];
        if (t.above) |a| if (t.left) |l| {
            if (!a.isInter() and !l.isInter()) return 2;
            if (!a.isInter() or !l.isInter()) {
                const edge = if (a.isInter()) a else l;
                const ref = edge.refs[if (edge.isCompound()) variable else 0];
                return 1 + 2 * @as(usize, @intFromBool(ref != other));
            }
            const single_a = !a.isCompound();
            const single_l = !l.isCompound();
            const ref_a = a.refs[if (single_a) 0 else variable];
            const ref_l = l.refs[if (single_l) 0 else variable];
            if (ref_a == ref_l and other == ref_a) return 0;
            if (single_a and single_l) {
                if ((ref_a == h.fixed_ref and ref_l == h.var_refs[0]) or (ref_l == h.fixed_ref and ref_a == h.var_refs[0])) return 4;
                return if (ref_a == ref_l) 3 else 1;
            }
            if (single_a or single_l) {
                const pair = if (single_l) ref_a else ref_l;
                const single = if (single_a) ref_a else ref_l;
                if (pair == other and single != other) return 1;
                return if (single == other and pair != other) 2 else 4;
            }
            return if (ref_a == ref_l) 4 else 2;
        };
        const edge = t.above orelse t.left orelse return 2;
        if (!edge.isInter()) return 2;
        if (edge.isCompound()) return 4 * @as(usize, @intFromBool(edge.refs[variable] != other));
        return 3 * @as(usize, @intFromBool(edge.refs[0] != other));
    }

    fn uses(b: *const Block, ref: i8) usize {
        return @intFromBool(b.refs[0] == ref or b.refs[1] == ref);
    }

    fn firstRefContext(t: *const Tile) usize {
        const a = t.above orelse t.left orelse return 2;
        const l = t.left orelse a;
        if (!a.isInter() and !l.isInter()) return 2;
        if (!a.isInter() or !l.isInter() or a == l or t.above == null or t.left == null) {
            const edge = if (a.isInter()) a else l;
            return if (edge.isCompound()) 1 + uses(edge, 1) else 4 * uses(edge, 1);
        }
        if (a.isCompound() and l.isCompound()) return 1 + (uses(a, 1) | uses(l, 1));
        if (a.isCompound() or l.isCompound()) {
            const pair = if (a.isCompound()) a else l;
            const single = if (a.isCompound()) l else a;
            return 3 * uses(single, 1) + uses(pair, 1);
        }
        return 2 * uses(a, 1) + 2 * uses(l, 1);
    }

    fn secondRefContext(t: *const Tile) usize {
        const a = t.above orelse t.left orelse return 2;
        if (t.above == null or t.left == null) {
            if (!a.isInter() or (a.refs[0] == 1 and !a.isCompound())) return 2;
            return if (a.isCompound()) 3 * uses(a, 2) else 4 * uses(a, 2);
        }
        const l = t.left.?;
        if (!a.isInter() and !l.isInter()) return 2;
        if (!a.isInter() or !l.isInter()) {
            const edge = if (a.isInter()) a else l;
            if (edge.isCompound()) return 1 + 2 * uses(edge, 2);
            return if (edge.refs[0] == 1) 3 else 4 * uses(edge, 2);
        }
        if (a.isCompound() and l.isCompound()) {
            if (a.refs[0] == l.refs[0] and a.refs[1] == l.refs[1]) return 3 * uses(a, 2);
            return 2;
        }
        if (a.isCompound() or l.isCompound()) {
            const pair = uses(if (a.isCompound()) a else l, 2);
            const single = if (a.isCompound()) l.refs[0] else a.refs[0];
            return switch (single) {
                2 => 3 + pair,
                3 => pair,
                else => 1 + 2 * pair,
            };
        }
        if (a.refs[0] == 1 and l.refs[0] == 1) return 3;
        if (a.refs[0] == 1) return 4 * uses(l, 2);
        if (l.refs[0] == 1) return 4 * uses(a, 2);
        return 2 * uses(a, 2) + 2 * uses(l, 2);
    }

    /// The block at an offset, if it has been decoded as part of this tile.
    fn neighbor(t: *const Tile, offset: [2]i8) ?*const Block {
        const row = @as(i32, @intCast(t.row)) + offset[0];
        const col = @as(i32, @intCast(t.col)) + offset[1];
        if (row < 0 or row >= t.d.rows or col < t.first or col >= t.end) return null;
        return t.d.grid[@as(usize, @intCast(row)) * t.d.columns + @as(usize, @intCast(col))];
    }

    const mode_contexts = [19]u8{ 2, 3, 4, 1, 3, 0, 0, 0, 0, 5, 5, 0, 5, 0, 0, 0, 0, 0, 6 };

    fn readInter(t: *Tile) Error!void {
        const d = t.d;
        const b = t.b;
        const r = &t.r;
        b.mode = .zero;
        t.readRefs();
        const count: usize = if (b.isCompound()) 2 else 1;
        for (b.refs[0..count]) |ref| {
            if (!fits(d.slots[d.h.refs[@intCast(ref - 1)]].?, d.width, d.height)) return error.InvalidVp9;
        }
        var weight: usize = 0;
        for (candidates[b.size][0..2]) |offset| if (t.neighbor(offset)) |n| {
            weight += switch (n.mode) {
                .nearest, .near => 0,
                .zero => 3,
                .new => 1,
                else => 9,
            };
        };
        const ctx = mode_contexts[weight];
        if (d.segmentation.get(b.segment, .skip) != null) {
            if (b.size < size_8x8) return error.InvalidVp9;
        } else if (b.size >= size_8x8) b.mode = t.readInterMode(ctx);
        b.interp = d.h.interp;
        if (d.h.interp == 4) {
            const left = if (t.left) |x| x.interp else 3;
            const above = if (t.above) |x| x.interp else 3;
            const c = if (left == above) left else if (left == 3) above else if (above == 3) left else 3;
            b.interp = r.tree(&entropy.interp_tree, &d.p.interp[c]);
            t.counts.interp[c][b.interp] += 1;
        }
        if (b.size >= size_8x8) {
            for (0..count) |i| {
                if (b.mode == .zero) continue;
                const list = t.findMotion(b.refs[i], null);
                b.mv[i] = list[@intFromBool(b.mode == .near)].lower(d.h.high_precision);
            }
            if (b.mode == .new) for (b.mv[0..count]) |*mv| {
                mv.* = try t.readMotion(mv.*);
            };
            b.mvs = @splat(b.mv);
            return;
        }
        const wide = @as(usize, 1) << wide_log[b.size];
        const high = @as(usize, 1) << high_log[b.size];
        var best: ?[2]Mv = null;
        var y: usize = 0;
        while (y < 2) : (y += high) {
            var x: usize = 0;
            while (x < 2) : (x += wide) {
                const i = 2 * y + x;
                b.mode = t.readInterMode(ctx);
                var mv: [2]Mv = @splat(.{});
                switch (b.mode) {
                    .zero => {},
                    .new => {
                        if (best == null) {
                            best = @splat(.{});
                            for (best.?[0..count], b.refs[0..count]) |*to, ref| to.* = t.findMotion(ref, null)[0].lower(d.h.high_precision);
                        }
                        for (mv[0..count], best.?[0..count]) |*to, from| to.* = try t.readMotion(from);
                    },
                    else => for (mv[0..count], 0..) |*to, ref| {
                        to.* = t.quarterMotion(@intCast(i), ref, b.mode == .near);
                    },
                }
                for (0..high) |dy| for (0..wide) |dx| {
                    b.mvs[i + 2 * dy + dx] = mv;
                };
            }
        }
        b.mv = b.mvs[3];
    }

    fn readInterMode(t: *Tile, ctx: usize) Mode {
        const m = t.r.tree(&entropy.inter_mode_tree, &t.d.p.inter_mode[ctx]);
        t.counts.inter_mode[ctx][m] += 1;
        return @fromBackingInt(@backingInt(Mode.nearest) + m);
    }

    /// The motion predicted for a quarter of an 8x8 block.
    fn quarterMotion(t: *Tile, i: u2, ref: usize, near: bool) Mv {
        const b = t.b;
        if (i == 0) return t.findMotion(b.refs[ref], 0)[@intFromBool(near)];
        const nearest = b.mvs[if (i == 3) 2 else 0][ref];
        if (!near) return nearest;
        if (i == 3) for ([2]usize{ 1, 0 }) |k| {
            if (!b.mvs[k][ref].eql(nearest)) return b.mvs[k][ref];
        };
        for (t.findMotion(b.refs[ref], i)) |mv| if (!mv.eql(nearest)) return mv;
        return .{};
    }

    const List = struct {
        mv: [2]Mv = @splat(.{}),
        count: usize = 0,

        /// Whether the list is full now.
        fn add(l: *List, mv: Mv) bool {
            if (l.count == 1 and l.mv[0].eql(mv)) return false;
            l.mv[l.count] = mv;
            l.count += 1;
            return l.count == 2;
        }
    };

    /// The two likeliest motions relative to a frame, judging by blocks nearby and the last frame.
    fn findMotion(t: *Tile, ref: i8, quarter: ?u2) [2]Mv {
        var list: List = .{};
        t.collectMotion(&list, ref, quarter);
        const d = t.d;
        const b = t.b;
        const border = 16 * 8;
        const wide = @as(i32, 1) << (wide_log[b.size] -| 1);
        const high = @as(i32, 1) << (high_log[b.size] -| 1);
        const row: i32 = @intCast(t.row);
        const col: i32 = @intCast(t.col);
        for (&list.mv) |*mv| mv.* = .{
            .row = @intCast(std.math.clamp(mv.row, -row * 64 - border, (@as(i32, @intCast(d.rows)) - high - row) * 64 + border)),
            .col = @intCast(std.math.clamp(mv.col, -col * 64 - border, (@as(i32, @intCast(d.columns)) - wide - col) * 64 + border)),
        };
        return list.mv;
    }

    fn collectMotion(t: *const Tile, list: *List, ref: i8, quarter: ?u2) void {
        const d = t.d;
        const offsets = &candidates[t.b.size];
        for (offsets, 0..) |offset, i| {
            const n = t.neighbor(offset) orelse continue;
            for (n.refs, 0..) |r, k| if (r == ref) {
                var mv = n.mv[k];
                if (i < 2 and n.size < size_8x8) if (quarter) |q| {
                    mv = n.mvs[if (offset[1] == 0) 2 + @as(usize, q & 1) else 1 + @as(usize, q & 2)][k];
                };
                if (list.add(mv)) return;
                break;
            };
        }
        const old: ?*const Frame.Motion = if (d.use_previous_motion) &d.previous.?.motion[@as(usize, t.row) * d.columns + t.col] else null;
        if (old) |o| for (o.refs, o.mv) |r, mv| if (r == ref) {
            if (list.add(mv)) return;
            break;
        };
        for (offsets) |offset| {
            const n = t.neighbor(offset) orelse continue;
            if (t.addOther(list, ref, n.refs, n.mv, true)) return;
        }
        if (old) |o| _ = t.addOther(list, ref, o.refs, o.mv, false);
    }

    /// Adds motion relative to other frames, turned around if those are on the other side in time.
    fn addOther(t: *const Tile, list: *List, ref: i8, refs: [2]i8, mvs: [2]Mv, comptime _: bool) bool {
        const bias = &t.d.h.sign_bias;
        for (refs, mvs, 0..) |r, mv, i| {
            if (r <= 0 or r == ref) continue;
            if (i == 1 and mv.eql(mvs[0])) continue;
            const turned = bias[@intCast(r)] != bias[@intCast(ref)];
            if (list.add(if (turned) .{ .row = -mv.row, .col = -mv.col } else mv)) return true;
        }
        return false;
    }

    fn readMotion(t: *Tile, from: Mv) Error!Mv {
        const p = &t.d.p;
        const joint = t.r.tree(&entropy.joint_tree, &p.joints);
        t.counts.joints[joint] += 1;
        const high = t.d.h.high_precision and from.isSmall();
        var difference: [2]i32 = @splat(0);
        for (&difference, [2]bool{ joint >= 2, joint & 1 != 0 }, &p.components, &t.counts.components) |*to, present, *c, *counts| {
            if (!present) continue;
            to.* = t.readComponent(c, high);
            counts.add(to.*);
        }
        const row = from.row + difference[0];
        const col = from.col + difference[1];
        if (@abs(row) >= 1 << 14 or @abs(col) >= 1 << 14) return error.InvalidVp9;
        return .{ .row = @intCast(row), .col = @intCast(col) };
    }

    fn readComponent(t: *Tile, c: *const entropy.Component, use_high: bool) i32 {
        const r = &t.r;
        const negative = r.read(c.sign) != 0;
        const class = r.tree(&entropy.class_tree, &c.classes);
        var whole: i32 = 0;
        var base: i32 = 0;
        if (class == 0) whole = r.read(c.class0) else {
            for (c.bits[0..class], 0..) |p, i| whole |= @as(i32, r.read(p)) << @intCast(i);
            base = @as(i32, 2) << @intCast(class + 2);
        }
        const fraction: i32 = r.tree(&entropy.fraction_tree, if (class == 0) &c.class0_fraction[@intCast(whole)] else &c.fraction);
        const eighth: i32 = if (use_high) r.read(if (class == 0) c.class0_high else c.high) else 1;
        const v = base + (whole << 3 | fraction << 1 | eighth) + 1;
        return if (negative) -v else v;
    }

    fn predictInter(t: *Tile) void {
        const b = t.b;
        const d = t.d;
        for (b.refs, 0..) |ref, i| {
            if (ref <= 0) break;
            const from = d.slots[d.h.refs[@intCast(ref - 1)]].?;
            for (0..3) |plane| {
                const shift: u1 = @intFromBool(plane > 0);
                const w = @max(8, @as(usize, 4) << wide_log[b.size]) >> shift;
                const h = @max(8, @as(usize, 4) << high_log[b.size]) >> shift;
                if (b.size >= size_8x8) {
                    t.predictPart(from, plane, 0, 0, w, h, w, h, b.mv[i], b.interp, i > 0);
                } else if (plane > 0) {
                    var row: i32 = 0;
                    var col: i32 = 0;
                    for (b.mvs) |mv| {
                        row += mv[i].row;
                        col += mv[i].col;
                    }
                    t.predictPart(from, plane, 0, 0, w, h, 4, 4, .{ .row = quarterOf(row), .col = quarterOf(col) }, b.interp, i > 0);
                } else for (b.mvs, 0..) |mv, q| {
                    t.predictPart(from, plane, @intCast(q % 2 * 4), @intCast(q / 2 * 4), w, h, 4, 4, mv[i], b.interp, i > 0);
                }
            }
        }
    }

    fn quarterOf(v: i32) i16 {
        return @intCast(@divTrunc(if (v < 0) v - 2 else v + 2, 4));
    }

    fn predictPart(t: *Tile, from: *const Frame, plane: usize, x: i32, y: i32, block_w: usize, block_h: usize, w: usize, h: usize, mv: Mv, interp: u8, average: bool) void {
        const d = t.d;
        const shift: u1 = @intFromBool(plane > 0);
        const to = &d.frame.?.planes[plane];
        const left: i32 = @intCast(t.col * 8 >> shift);
        const top: i32 = @intCast(t.row * 8 >> shift);
        // In sixteenths of a pixel of this plane.
        var mx = @as(i32, mv.col) << (1 - shift);
        var my = @as(i32, mv.row) << (1 - shift);
        const out = to.data + @as(usize, @intCast(top + y)) * to.stride + @as(usize, @intCast(left + x));
        var m: predict.Motion = .{ .x = (left + x) * 16 + mx, .y = (top + y) * 16 + my };
        if (from.width != d.width or from.height != d.height) {
            const bw: i32 = @intCast(block_w);
            const bh: i32 = @intCast(block_h);
            const right_edge = (@as(i32, @intCast(d.columns * 8 >> shift)) - left - bw) * 16;
            const bottom_edge = (@as(i32, @intCast(d.rows * 8 >> shift)) - top - bh) * 16;
            mx = std.math.clamp(mx, -left * 16 - (4 + bw) * 16, right_edge + (4 + bw) * 16 - 16);
            my = std.math.clamp(my, -top * 16 - (4 + bh) * 16, bottom_edge + (4 + bh) * 16 - 16);
            const sx: i64 = @divTrunc(@as(i64, from.width) << 14, d.width);
            const sy: i64 = @divTrunc(@as(i64, from.height) << 14, d.height);
            const scale = struct {
                fn scale(v: i32, factor: i64) i32 {
                    return @intCast(v * factor >> 14);
                }
            }.scale;
            m = .{
                .x = scale(left + x, sx) * 16 + scale(mx, sx) + (scale((@as(i32, @intCast(t.col * 8)) + x) * 16, sx) & 15),
                .y = scale(top + y, sy) * 16 + scale(my, sy) + (scale((@as(i32, @intCast(t.row * 8)) + y) * 16, sy) & 15),
                .step_x = scale(16, sx),
                .step_y = scale(16, sy),
            };
        }
        predict.inter(from.planes[plane], m, w, h, interp, average, out, to.stride, &t.scratch);
    }

    /// Reads and adds what the prediction of a plane missed, predicting intra blocks on the way.
    /// Returns whether there was anything.
    fn residual(t: *Tile, plane: usize, comptime is_inter: bool) Error!bool {
        const d = t.d;
        const b = t.b;
        const shift: u1 = @intFromBool(plane > 0);
        const tx = if (plane > 0) b.uvTx() else b.tx;
        const step = @as(usize, 1) << tx;
        // In units of 4 pixels.
        const wide = @max(2, @as(usize, 1) << wide_log[b.size]) >> shift;
        const high = @max(2, @as(usize, 1) << high_log[b.size]) >> shift;
        const left = @as(usize, t.col) * 2 >> shift;
        const top = @as(usize, t.row) * 2 >> shift;
        const right_edge = @as(usize, d.columns) * 2 >> shift;
        const bottom_edge = @as(usize, d.rows) * 2 >> shift;
        const visible_w = @min(wide, right_edge - left);
        const visible_h = @min(high, bottom_edge - top);
        const to = &d.frame.?.planes[plane];
        const above_nonzero = d.above[plane][left..];
        const left_nonzero = t.left_nonzero[plane][(t.row & 7) * 2 >> shift ..];
        const quantizer = &d.quantizers[b.segment][shift];
        var any = false;
        var y: usize = 0;
        while (y < visible_h) : (y += step) {
            var x: usize = 0;
            while (x < visible_w) : (x += step) {
                const out = to.data + (top + y) * 4 * to.stride + (left + x) * 4;
                var kind: transform.Kind = .dct_dct;
                if (!is_inter) {
                    const mode = if (plane > 0) b.uv_mode else if (b.size < size_8x8) b.modes[2 * y + x] else b.mode;
                    var edges: predict.Edges = .{ .has_above = y > 0 or t.above != null, .has_left = x > 0 or t.left != null };
                    const room_x = (d.columns * 8 >> shift) - (left + x) * 4;
                    const room_y = (d.rows * 8 >> shift) - (top + y) * 4;
                    fillEdges(&edges, out, to.stride, step * 4, x + step < wide, room_x, room_y);
                    predict.intra(mode, tx, &edges, out, to.stride);
                    if (plane == 0 and !d.h.lossless and tx < 3) kind = kinds[@backingInt(mode)];
                }
                if (b.skip) continue;
                const a = above_nonzero[x..][0..step];
                const l = left_nonzero[y..][0..step];
                const ctx = @as(usize, @intFromBool(!std.mem.allEqual(u8, a, 0))) + @intFromBool(!std.mem.allEqual(u8, l, 0));
                const end = t.readCoefficients(tx, shift, is_inter, kind, ctx, quantizer);
                @memset(a, 0);
                @memset(l, 0);
                if (end == 0) continue;
                any = true;
                @memset(a[0..@min(step, visible_w - x)], 1);
                @memset(l[0..@min(step, visible_h - y)], 1);
                if (d.h.lossless) transform.walsh(&t.coefficients, out, to.stride) else transform.inverse(tx, kind, &t.coefficients, end, out, to.stride);
            }
        }
        return any;
    }

    fn fillEdges(e: *predict.Edges, out: [*]const u8, stride: usize, n: usize, has_right: bool, room_x: usize, room_y: usize) void {
        if (e.has_left) {
            const at = out - 1;
            const have = @min(n, room_y);
            for (e.left[0..have], 0..) |*v, i| v.* = at[i * stride];
            @memset(e.left[have..n], e.left[have - 1]);
        } else @memset(e.left[0..n], 129);
        if (!e.has_above) {
            @memset(&e.above, 127);
            return;
        }
        const above = out - stride;
        e.above[0] = if (e.has_left) (above - 1)[0] else 129;
        const have = @min(if (n == 4 and has_right) 8 else n, room_x);
        @memcpy(e.above[1..][0..have], above);
        @memset(e.above[1 + have .. 1 + 2 * n], e.above[have]);
    }

    fn readCoefficients(t: *Tile, tx: u2, plane: u1, is_inter: bool, kind: transform.Kind, first_ctx: usize, quantizer: *const [2]i32) usize {
        // Working on a copy keeps the state of the reader in registers.
        var r = t.r;
        defer t.r = r;
        const scan = &scans[tx][@backingInt(kind)];
        const order = scan.order;
        const p = &t.d.p.coefficients[tx][plane][@intFromBool(is_inter)];
        const counts = &t.counts.coefficients[tx][plane][@intFromBool(is_inter)];
        const ends = &t.counts.ends[tx][plane][@intFromBool(is_inter)];
        const bands: []const u8 = if (tx == 0) &bands_small else &bands_large;
        const halve: u1 = @intFromBool(tx == 3);
        var sizes: [1024]u8 = undefined;
        var ctx = first_ctx;
        var factor = quantizer[0];
        var c: usize = 0;
        while (c < order.len) {
            var band: usize = if (c < bands.len) bands[c] else 5;
            var nodes = &p[band][ctx];
            ends[band][ctx] += 1;
            if (r.read(nodes[0]) == 0) {
                counts[band][ctx][3] += 1;
                break;
            }
            while (r.read(nodes[1]) == 0) {
                counts[band][ctx][0] += 1;
                factor = quantizer[1];
                sizes[order[c]] = 0;
                c += 1;
                if (c >= order.len) return c;
                ctx = nextContext(scan, &sizes, c);
                band = if (c < bands.len) bands[c] else 5;
                nodes = &p[band][ctx];
            }
            const at = order[c];
            var value: i32 = 1;
            if (r.read(nodes[2]) == 0) {
                counts[band][ctx][1] += 1;
                sizes[at] = 1;
            } else {
                counts[band][ctx][2] += 1;
                value, sizes[at] = readLarge(&r, &tables.pareto[nodes[2] - 1]);
            }
            value = value *% factor >> halve;
            t.coefficients[at] = if (r.bit() != 0) -%value else value;
            factor = quantizer[1];
            c += 1;
            ctx = nextContext(scan, &sizes, c);
        }
        return c;
    }

    inline fn nextContext(scan: *const Scan, sizes: *const [1024]u8, c: usize) usize {
        const n = scan.neighbors[c];
        return (1 + @as(usize, sizes[n[0]]) + sizes[n[1]]) >> 1;
    }

    fn readLarge(r: *BoolReader, p: *const [8]u8) struct { i32, u8 } {
        if (r.read(p[0]) == 0) {
            if (r.read(p[1]) == 0) return .{ 2, 2 };
            return .{ 3 + @as(i32, r.read(p[2])), 3 };
        }
        if (r.read(p[3]) == 0) {
            if (r.read(p[4]) == 0) return .{ 5 + extra(r, &.{159}), 4 };
            return .{ 7 + extra(r, &.{ 165, 145 }), 4 };
        }
        if (r.read(p[5]) == 0) {
            if (r.read(p[6]) == 0) return .{ 11 + extra(r, &.{ 173, 148, 140 }), 5 };
            return .{ 19 + extra(r, &.{ 176, 155, 140, 135 }), 5 };
        }
        if (r.read(p[7]) == 0) return .{ 35 + extra(r, &.{ 180, 157, 141, 134, 130 }), 5 };
        return .{ 67 + extra(r, &.{ 254, 254, 254, 252, 249, 243, 230, 196, 177, 153, 140, 133, 130, 129 }), 5 };
    }

    fn extra(r: *BoolReader, p: []const u8) i32 {
        var v: i32 = 0;
        for (p) |x| v = v << 1 | r.read(x);
        return v;
    }
};

fn filterFrame(d: *Decoder) void {
    var group: Io.Group = .init;
    for (1..3) |plane| group.async(d.io, filterPlane, .{ d, plane });
    filterPlane(d, 0);
    group.await(d.io) catch |err| switch (err) {
        error.Canceled => d.io.recancel(),
    };
}

/// The filters of the 8x8 pixels at one position, one bit for each of up to 8 columns.
const Edges = struct { wide: u8 = 0, middle: u8 = 0, narrow: u8 = 0, inner: u8 = 0 };

fn filterPlane(d: *Decoder, plane: usize) void {
    var limits: [64]filter.Limits = undefined;
    for (&limits, 0..) |*l, level| l.* = .init(@intCast(level), d.h.sharpness);
    var row: u32 = 0;
    while (row < d.rows) : (row += 8) {
        var col: u32 = 0;
        while (col < d.columns) : (col += 8) d.filterSquare(plane, row, col, &limits);
    }
}

fn filterSquare(d: *Decoder, plane: usize, row: u32, col: u32, limits: *const [64]filter.Limits) void {
    const shift: u1 = @intFromBool(plane > 0);
    const step = @as(u32, 1) << shift;
    const to = &d.frame.?.planes[plane];
    const pixels = to.data + @as(usize, row) * 8 / step * to.stride + @as(usize, col) * 8 / step;
    var levels: [8][8]u6 = undefined;
    var across: [8]Edges = @splat(.{});
    const rows = @min(8, d.rows - row);
    const columns = @min(8, d.columns - col);
    var r: u32 = 0;
    while (r < rows) : (r += step) {
        var down: Edges = .{};
        const y = r >> shift;
        const edges = &across[y];
        const last_row = shift == 1 and row + r == d.rows - 1;
        var c: u32 = 0;
        while (c < columns) : (c += step) {
            const x = c >> shift;
            const b = d.grid[@as(usize, row + r) * d.columns + col + c];
            const mode_index = @intFromBool(b.mode.isInter() and b.mode != .zero);
            const level = d.levels[b.segment][@intCast(b.refs[0])][mode_index];
            levels[y][x] = level;
            if (level == 0) continue;
            const bit = @as(u8, 1) << @intCast(x);
            const last_col = shift == 1 and col + c == d.columns - 1;
            const inside = b.skip and b.isInter();
            const tx = if (plane > 0) b.uvTx() else b.tx;
            const mask = (@as(u32, 1) << (tx -| 1)) - 1;
            const wide = @as(u32, 1) << (wide_log[b.size] -| 1);
            const high = @as(u32, 1) << (high_log[b.size] -| 1);
            if ((!inside or c & (wide - 1) == 0) and x & mask == 0) {
                if (tx >= 2) (if (last_col) &down.middle else &down.wide).* |= bit else if (tx == 1 or x & 3 == 0) down.middle |= bit else down.narrow |= bit;
            }
            if ((!inside or r & (high - 1) == 0) and y & mask == 0) {
                if (tx >= 2) (if (last_row) &edges.middle else &edges.wide).* |= bit else if (tx == 1 or y & 3 == 0) edges.middle |= bit else edges.narrow |= bit;
            }
            if (!inside and tx == 0 and !last_col) edges.inner |= bit;
        }
        const first: u8 = if (col == 0) 0xFE else 0xFF;
        const line = pixels + @as(usize, y) * 8 * to.stride;
        for (0..8) |x| {
            const bit = @as(u8, 1) << @intCast(x);
            if ((down.wide | down.middle | down.narrow | edges.inner) & bit == 0) continue;
            const l = limits[levels[y][x]];
            const at = line + 8 * x;
            if (down.wide & first & bit != 0) filter.vertical(16, at, to.stride, l);
            if (down.middle & first & bit != 0) filter.vertical(8, at, to.stride, l);
            if (down.narrow & first & bit != 0) filter.vertical(4, at, to.stride, l);
            if (edges.inner & bit != 0) filter.vertical(4, at + 4, to.stride, l);
        }
    }
    r = 0;
    while (r < rows) : (r += step) {
        const y = r >> shift;
        const edges = &across[y];
        const line = pixels + @as(usize, y) * 8 * to.stride;
        const inner = if (shift == 1 and row + r == d.rows - 1) 0 else edges.inner;
        const top: u8 = if (row + r == 0) 0 else 0xFF;
        for (0..8) |x| {
            const bit = @as(u8, 1) << @intCast(x);
            if ((edges.wide | edges.middle | edges.narrow | inner) & bit == 0) continue;
            const l = limits[levels[y][x]];
            const at = line + 8 * x;
            if (edges.wide & top & bit != 0) filter.horizontal(16, at, to.stride, l);
            if (edges.middle & top & bit != 0) filter.horizontal(8, at, to.stride, l);
            if (edges.narrow & top & bit != 0) filter.horizontal(4, at, to.stride, l);
            if (inner & bit != 0) filter.horizontal(4, at + 4 * to.stride, to.stride, l);
        }
    }
}
