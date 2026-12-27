const std = @import("std");
const Allocator = std.mem.Allocator;
const Header = @import("Header.zig");
const Picture = @import("Picture.zig");
const tables = @import("tables.zig");

const Frame = @This();

header: *const Header,
sequence: *const Header.Sequence,
picture: Picture,
columns: usize,
rows: usize,
stride: usize,
arena: std.heap.ArenaAllocator,
sharp_blocks: []u8,
strengths: []i8,
strength_stride: usize,
luma_sizes: []u8,
chroma_sizes: []u8,
luma_levels: [][2]u8,
chroma_levels: [][2]u8,
segments: []u8,
vectors: []Vector,
units: [3]Units,
weights: ?*const Weights,

pub const Vector = struct {
    x: i32 = absent,
    y: i32 = 0,
    size: u8 = tables.block_4x4,

    pub const absent = std.math.minInt(i32);
};

pub const Unit = struct {
    kind: enum(u8) { none, wiener, self_guided } = .none,
    vertical: [3]i8 = .{ 3, -7, 15 },
    horizontal: [3]i8 = .{ 3, -7, 15 },
    set: u8 = 0,
    projection: [2]i8 = .{ -32, 31 },
};

pub const Units = struct { items: []Unit = &.{}, columns: usize = 0, rows: usize = 0, shift: u4 = 0 };

pub const Weights = [3][19][1024]u8;

pub fn init(gpa: Allocator, h: *const Header, s: *const Header.Sequence) Allocator.Error!Frame {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const stride = std.mem.alignForward(usize, h.columns, 32) + 32;
    const rows = std.mem.alignForward(usize, h.rows, 32);
    const count = stride * rows;
    const filters = h.levels[0] != 0 or h.levels[1] != 0;
    const filtered = if (filters) count else 0;
    const filtered_chroma = if (s.is_gray) 0 else filtered;
    var f: Frame = .{
        .header = h,
        .sequence = s,
        .picture = undefined,
        .columns = h.columns,
        .rows = h.rows,
        .stride = stride,
        .arena = undefined,
        .sharp_blocks = try a.alloc(u8, count / 4),
        .strengths = try a.alloc(i8, stride / 16 * (rows / 16)),
        .strength_stride = stride / 16,
        .luma_sizes = try a.alloc(u8, filtered),
        .chroma_sizes = try a.alloc(u8, filtered_chroma),
        .luma_levels = try a.alloc([2]u8, filtered),
        .chroma_levels = try a.alloc([2]u8, filtered_chroma),
        .segments = try a.alloc(u8, if (h.has_segments) count else 0),
        .vectors = try a.alloc(Vector, if (h.block_copy) count else 0),
        .units = @splat(.{}),
        .weights = null,
    };
    @memset(f.sharp_blocks, 0);
    @memset(f.strengths, -1);
    @memset(f.segments, 0);
    @memset(f.vectors, .{});
    for (&f.units, h.restoration, 0..) |*u, kind, plane| {
        if (kind != .none) u.* = try unitsOf(a, h, s, plane);
    }
    if (h.matrices) |levels| f.weights = try weightsOf(a, levels);
    f.picture = try .init(gpa, h.width, h.height, s.depth, s.half_x, s.half_y, s.planes());
    f.arena = arena;
    return f;
}

pub fn deinit(f: *Frame, gpa: Allocator) void {
    f.picture.deinit(gpa);
    f.arena.deinit();
}

fn unitsOf(a: Allocator, h: *const Header, s: *const Header.Sequence, plane: usize) Allocator.Error!Units {
    const half_x: u1 = if (plane > 0) s.half_x else 0;
    const half_y: u1 = if (plane > 0) s.half_y else 0;
    const shift = h.restoration_shift[@min(plane, 1)];
    const columns = unitCount((h.upscaled_width + half_x) >> half_x, shift);
    const rows = unitCount((h.height + half_y) >> half_y, shift);
    const items = try a.alloc(Unit, columns * rows);
    @memset(items, .{});
    return .{ .items = items, .columns = columns, .rows = rows, .shift = shift };
}

fn unitCount(size: u32, shift: u4) usize {
    return @max((size + (@as(u32, 1) << shift >> 1)) >> shift, 1);
}

fn weightsOf(a: Allocator, levels: [3]u4) Allocator.Error!*const Weights {
    const w = try a.create(Weights);
    for (w, levels, 0..) |*plane, level, p| {
        if (level == 15) continue;
        const start = @as(usize, level) * 2080;
        const oblong = matrices[start + @as(usize, @intFromBool(p > 0)) * 512 ..][0..512];
        const square = matrices[start + 1024 + @as(usize, @intFromBool(p > 0)) * 528 ..][0..528];
        for (plane, tables.tx_sizes) |*out, tx| {
            const width: usize = @min(@as(usize, tx.w) * 4, 32);
            const height: usize = @min(@as(usize, tx.h) * 4, 32);
            for (0..width) |x| for (0..height) |y| {
                out[x * height + y] = if (width == height)
                    triangular(square, sampleAt(x, 32 / width), sampleAt(y, 32 / height))
                else if (width > height)
                    oblong[sampleAt(y, 16 / height) * 32 + sampleAt(x, 32 / width)]
                else
                    oblong[sampleAt(x, 16 / width) * 32 + sampleAt(y, 32 / height)];
            };
        }
    }
    return w;
}

const matrices = @embedFile("matrices.bin");

fn sampleAt(i: usize, step: usize) usize {
    return i * step + @as(usize, switch (step) {
        8 => 3,
        4 => 1,
        else => 0,
    });
}

fn triangular(m: *const [528]u8, x: usize, y: usize) u8 {
    const row = @max(x, y);
    return m[row * (row + 1) / 2 + @min(x, y)];
}
