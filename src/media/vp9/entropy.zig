//! The probabilities VP9 codes symbols with, and how they adapt to the symbols of a frame.
const std = @import("std");
const tables = @import("tables.zig");
const BoolReader = @import("BoolReader.zig");

pub const intra_mode_tree = [_]i8{ 0, 2, -9, 4, -1, 6, 8, 12, -2, 10, -4, -5, -3, 14, -8, 16, -6, -7 };
pub const inter_mode_tree = [_]i8{ -2, 2, 0, 4, -1, -3 };
pub const partition_tree = [_]i8{ 0, 2, -1, 4, -2, -3 };
pub const interp_tree = [_]i8{ 0, 2, -1, -2 };
pub const segment_tree = [_]i8{ 2, 4, 6, 8, 10, 12, 0, -1, -2, -3, -4, -5, -6, -7 };
pub const joint_tree = [_]i8{ 0, 2, -1, 4, -2, -3 };
pub const class_tree = [_]i8{ 0, 2, -1, 4, 6, 8, -2, -3, 10, 12, -4, -5, -6, 14, 16, 18, -7, -8, -9, -10 };
pub const fraction_tree = [_]i8{ 0, 2, -1, 4, -2, -3 };

pub const Component = struct {
    sign: u8 = 128,
    classes: [10]u8,
    class0: u8,
    bits: [10]u8 = .{ 136, 140, 148, 160, 176, 192, 224, 234, 234, 240 },
    class0_fraction: [2][3]u8 = .{ .{ 128, 128, 64 }, .{ 96, 112, 64 } },
    fraction: [3]u8 = .{ 64, 96, 64 },
    class0_high: u8 = 160,
    high: u8 = 128,
};

pub const Probabilities = struct {
    coefficients: [4][2][2][6][6][3]u8 = tables.coefficients,
    y_mode: [4][9]u8 = tables.y_mode,
    uv_mode: [10][9]u8 = tables.uv_mode,
    partition: [16][3]u8 = tables.partition,
    inter_mode: [7][3]u8 = tables.inter_mode,
    intra_inter: [4]u8 = tables.intra_inter,
    comp_inter: [5]u8 = tables.comp_inter,
    comp_ref: [5]u8 = tables.comp_ref,
    single_ref: [5][2]u8 = tables.single_ref,
    interp: [4][2]u8 = tables.interp,
    /// Indexed by the largest transform of the block less one, then by context.
    tx: [3][2][3]u8 = .{ .{ .{ 100, 0, 0 }, .{ 66, 0, 0 } }, .{ .{ 20, 152, 0 }, .{ 15, 101, 0 } }, .{ .{ 3, 136, 37 }, .{ 5, 52, 13 } } },
    skip: [3]u8 = .{ 192, 128, 64 },
    joints: [3]u8 = .{ 32, 64, 96 },
    components: [2]Component = .{
        .{ .classes = .{ 224, 144, 192, 168, 192, 176, 192, 198, 198, 245 }, .class0 = 216 },
        .{ .classes = .{ 216, 128, 176, 160, 176, 176, 192, 198, 198, 208 }, .class0 = 208 },
    },
};

pub const ComponentCounts = struct {
    sign: [2]u32,
    classes: [11]u32,
    class0: [2]u32,
    bits: [10][2]u32,
    class0_fraction: [2][4]u32,
    fraction: [4]u32,
    class0_high: [2]u32,
    high: [2]u32,

    /// Counts the difference between a motion vector and its prediction.
    pub fn add(c: *ComponentCounts, difference: i32) void {
        c.sign[@intFromBool(difference < 0)] += 1;
        const z: u32 = @abs(difference) - 1;
        const class: u5 = if (z < 16) 0 else @min(10, std.math.log2_int(u32, z >> 3));
        const offset = z - (if (class == 0) 0 else @as(u32, 2) << (class + 2));
        const d = offset >> 3;
        const f = offset >> 1 & 3;
        c.classes[class] += 1;
        if (class == 0) {
            c.class0[d] += 1;
            c.class0_fraction[d][f] += 1;
            c.class0_high[offset & 1] += 1;
        } else {
            for (c.bits[0..class], 0..) |*b, i| b[d >> @intCast(i) & 1] += 1;
            c.fraction[f] += 1;
            c.high[offset & 1] += 1;
        }
    }
};

pub const Counts = struct {
    /// Zero, one, larger tokens and the end of the block.
    coefficients: [4][2][2][6][6][4]u32,
    /// How often the end of the block was a possibility.
    ends: [4][2][2][6][6]u32,
    y_mode: [4][10]u32,
    uv_mode: [10][10]u32,
    partition: [16][4]u32,
    inter_mode: [7][4]u32,
    intra_inter: [4][2]u32,
    comp_inter: [5][2]u32,
    comp_ref: [5][2]u32,
    single_ref: [5][2][2]u32,
    interp: [4][3]u32,
    tx: [3][2][4]u32,
    skip: [3][2]u32,
    joints: [4]u32,
    components: [2]ComponentCounts,

    pub fn merge(to: *Counts, from: *const Counts) void {
        comptime std.debug.assert(@sizeOf(Counts) % 4 == 0);
        const a: *[@sizeOf(Counts) / 4]u32 = @ptrCast(to);
        const b: *const [@sizeOf(Counts) / 4]u32 = @ptrCast(from);
        for (a, b) |*x, y| x.* += y;
    }
};

fn weighted(old: u8, counts: [2]u32, saturation: u32, max_factor: u32, comptime rounded: bool) u8 {
    const total = counts[0] + counts[1];
    if (total == 0) return old;
    const p: u32 = @intCast(std.math.clamp((@as(u64, counts[0]) * 256 + (total >> 1)) / total, 1, 255));
    const count = @min(total, saturation);
    const factor = if (rounded) mode_factors[count] else max_factor * count / saturation;
    return @intCast((old * (256 - factor) + p * factor + 128) >> 8);
}

const mode_factors = [21]u32{ 0, 6, 12, 19, 25, 32, 38, 44, 51, 57, 64, 70, 76, 83, 89, 96, 102, 108, 115, 121, 128 };

fn mergeOne(old: u8, counts: [2]u32) u8 {
    return weighted(old, counts, 20, 128, true);
}

fn mergeTree(comptime nodes: []const i8, new: []u8, old: []const u8, counts: []const u32) void {
    _ = mergeNode(nodes, 0, new, old, counts);
}

fn mergeNode(comptime nodes: []const i8, i: usize, new: []u8, old: []const u8, counts: []const u32) u32 {
    var branch: [2]u32 = undefined;
    for (&branch, nodes[i..][0..2]) |*b, next| {
        b.* = if (next <= 0) counts[@intCast(-next)] else mergeNode(nodes, @intCast(next), new, old, counts);
    }
    new[i >> 1] = mergeOne(old[i >> 1], branch);
    return branch[0] + branch[1];
}

pub fn adaptCoefficients(new: *Probabilities, old: *const Probabilities, counts: *const Counts, max_factor: u32) void {
    for (0..4) |tx| for (0..2) |plane| for (0..2) |ref| for (0..6) |band| for (0..@as(usize, if (band == 0) 3 else 6)) |ctx| {
        const c = &counts.coefficients[tx][plane][ref][band][ctx];
        const branches = [3][2]u32{ .{ c[3], counts.ends[tx][plane][ref][band][ctx] -% c[3] }, .{ c[0], c[1] + c[2] }, .{ c[1], c[2] } };
        const from = &old.coefficients[tx][plane][ref][band][ctx];
        for (&new.coefficients[tx][plane][ref][band][ctx], from, branches) |*p, o, b| p.* = weighted(o, b, 24, max_factor, false);
    };
}

pub fn adaptModes(new: *Probabilities, old: *const Probabilities, counts: *const Counts, switchable: bool, tx_select: bool, high_precision: bool) void {
    inline for (.{ "intra_inter", "comp_inter", "comp_ref", "skip" }) |name| {
        for (&@field(new, name), @field(old, name), @field(counts, name)) |*p, o, c| p.* = mergeOne(o, c);
    }
    for (&new.single_ref, old.single_ref, counts.single_ref) |*p, o, c| for (0..2) |i| {
        p[i] = mergeOne(o[i], c[i]);
    };
    for (&new.inter_mode, &old.inter_mode, &counts.inter_mode) |*p, *o, *c| mergeTree(&inter_mode_tree, p, o, c);
    for (&new.y_mode, &old.y_mode, &counts.y_mode) |*p, *o, *c| mergeTree(&intra_mode_tree, p, o, c);
    for (&new.uv_mode, &old.uv_mode, &counts.uv_mode) |*p, *o, *c| mergeTree(&intra_mode_tree, p, o, c);
    for (&new.partition, &old.partition, &counts.partition) |*p, *o, *c| mergeTree(&partition_tree, p, o, c);
    if (switchable) for (&new.interp, &old.interp, &counts.interp) |*p, *o, *c| mergeTree(&interp_tree, p, o, c);
    if (tx_select) for (0..3) |largest| for (0..2) |ctx| {
        const c = counts.tx[largest][ctx];
        for (0..largest + 1) |i| {
            var larger: u32 = 0;
            for (c[i + 1 .. largest + 2]) |n| larger += n;
            new.tx[largest][ctx][i] = mergeOne(old.tx[largest][ctx][i], .{ c[i], larger });
        }
    };
    mergeTree(&joint_tree, &new.joints, &old.joints, &counts.joints);
    for (&new.components, &old.components, &counts.components) |*p, *o, *c| {
        p.sign = mergeOne(o.sign, c.sign);
        mergeTree(&class_tree, &p.classes, &o.classes, &c.classes);
        p.class0 = mergeOne(o.class0, c.class0);
        for (&p.bits, o.bits, c.bits) |*x, y, z| x.* = mergeOne(y, z);
        for (&p.class0_fraction, &o.class0_fraction, &c.class0_fraction) |*x, *y, *z| mergeTree(&fraction_tree, x, y, z);
        mergeTree(&fraction_tree, &p.fraction, &o.fraction, &c.fraction);
        if (!high_precision) continue;
        p.class0_high = mergeOne(o.class0_high, c.class0_high);
        p.high = mergeOne(o.high, c.high);
    }
}

/// Reads a change to a probability, if there is one.
pub fn update(r: *BoolReader, p: *u8) void {
    if (r.read(252) == 0) return;
    const delta: usize = if (r.bit() == 0) r.literal(4) else if (r.bit() == 0) r.literal(4) + 16 else if (r.bit() == 0) r.literal(5) + 32 else blk: {
        const v = r.literal(7);
        break :blk 64 + (if (v < 65) v else (v << 1) - 65 + r.bit());
    };
    const v: i32 = deltas[@min(delta, 254)];
    const m: i32 = @as(i32, p.*) - 1;
    p.* = @intCast(if (m << 1 <= 255) 1 + recenter(v, m) else 255 - recenter(v, 254 - m));
}

/// Coarse steps come first, as they are the shortest to code.
const deltas: [255]u8 = blk: {
    @setEvalBranchQuota(5000);
    var out: [255]u8 = undefined;
    for (0..20) |i| out[i] = 7 + 13 * i;
    var n: usize = 20;
    for (1..254) |v| if (v % 13 != 7) {
        out[n] = v;
        n += 1;
    };
    out[254] = 253;
    break :blk out;
};

fn recenter(v: i32, m: i32) i32 {
    if (v > 2 * m) return v;
    return if (v & 1 != 0) m - ((v + 1) >> 1) else m + (v >> 1);
}

pub fn updateMotion(r: *BoolReader, p: []u8) void {
    for (p) |*x| if (r.read(252) != 0) {
        x.* = @intCast(r.literal(7) << 1 | 1);
    };
}
