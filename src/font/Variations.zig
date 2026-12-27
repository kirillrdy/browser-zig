const std = @import("std");
const Table = @import("TrueType.zig").Table;

const Variations = @This();

store: Table = .{},
coordinates: [max_axes]f32 = @splat(0),

pub const max_axes = 8;
pub const max_regions = 64;

fn fraction(t: Table, at: usize) f32 {
    return @as(f32, @floatFromInt(t.i16At(at))) / 16384;
}

pub fn isMoved(v: *const Variations) bool {
    if (v.store.bytes.len == 0) return false;
    for (v.coordinates) |c| if (c != 0) return true;
    return false;
}

fn part(v: *const Variations, outer: usize) ?Table {
    if (outer >= v.store.u16At(6)) return null;
    return v.store.from(v.store.u32At(8 + outer * 4));
}

fn regionScalar(v: *const Variations, index: usize) f32 {
    const regions = v.store.from(v.store.u32At(2));
    const axes = regions.u16At(0);
    const region = regions.from(4 + index * axes * 6);
    var scalar: f32 = 1;
    for (0..axes) |axis| {
        const start = fraction(region, axis * 6);
        const peak = fraction(region, axis * 6 + 2);
        const end = fraction(region, axis * 6 + 4);
        const at = if (axis < max_axes) v.coordinates[axis] else 0;
        if (peak == 0 or start > peak or peak > end or (start < 0 and end > 0) or at == peak) continue;
        scalar *= if (at <= start or at >= end) 0 else if (at < peak) (at - start) / (peak - start) else (end - at) / (end - peak);
    }
    return scalar;
}

pub fn scalars(v: *const Variations, outer: usize, out: *[max_regions]f32) usize {
    const data = v.part(outer) orelse return 0;
    const count: usize = @min(data.u16At(4), max_regions);
    for (out[0..count], 0..) |*to, i| to.* = v.regionScalar(data.u16At(6 + i * 2));
    return count;
}

pub fn delta(v: *const Variations, outer: usize, inner: usize) f32 {
    const data = v.part(outer) orelse return 0;
    if (inner >= data.u16At(0)) return 0;
    const count: usize = data.u16At(4);
    const is_long = data.u16At(2) & 0x8000 != 0;
    const wide: usize = @min(data.u16At(2) & 0x7FFF, count);
    const large: usize = if (is_long) 4 else 2;
    const small = large / 2;
    const row = data.from(6 + count * 2 + inner * (wide * large + (count - wide) * small));
    var total: f32 = 0;
    for (0..@min(count, max_regions)) |i| {
        const at = @min(i, wide) * large + (i -| wide) * small;
        const size = if (i < wide) large else small;
        const value: i32 = switch (size) {
            4 => @bitCast(row.u32At(at)),
            2 => row.i16At(at),
            else => @as(i8, @bitCast(row.u8At(at))),
        };
        if (value != 0) total += @as(f32, @floatFromInt(value)) * v.regionScalar(data.u16At(6 + i * 2));
    }
    return total;
}

pub fn mapped(map: Table, index: usize) [2]usize {
    if (map.bytes.len == 0) return .{ 0, index };
    const is_long = map.u8At(0) == 1;
    const format = map.u8At(1);
    const count: usize = if (is_long) map.u32At(2) else map.u16At(2);
    if (count == 0) return .{ 0, index };
    const size: usize = (format >> 4 & 3) + 1;
    const start: usize = if (is_long) 6 else 4;
    var entry: usize = 0;
    for (0..size) |k| entry = entry << 8 | map.u8At(start + @min(index, count - 1) * size + k);
    const bits: u6 = @intCast((format & 15) + 1);
    return .{ entry >> bits, entry & ((@as(usize, 1) << bits) - 1) };
}

test "deltas of damaged stores" {
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    for (0..5000) |_| {
        var data: [200]u8 = undefined;
        random.bytes(&data);
        data[0..12].* = .{ 0, 1, 0, 0, 0, 12, 0, 1, 0, 0, 0, 60 };
        data[12..16].* = .{ 0, 2, 0, 3 };
        data[60..64].* = .{ 0, 9, 0, 1 };
        data[64..66].* = .{ 0, 3 };
        const v: Variations = .{ .store = .{ .bytes = &data }, .coordinates = @splat(0.5) };
        const at = mapped(.{ .bytes = data[100..] }, random.int(u16));
        try std.testing.expect(std.math.isFinite(v.delta(at[0], at[1])));
        try std.testing.expect(std.math.isFinite(v.delta(0, random.uintLessThan(usize, 12))));
    }
}

test "a delta between two places" {
    const store = [_]u8{ 0, 1, 0, 0, 0, 12, 0, 1, 0, 0, 0, 22, 0, 1, 0, 1, 0, 0, 0x40, 0, 0x40, 0, 0, 2, 0, 1, 0, 1, 0, 0, 0, 10, 0xFF, 0x9C };
    const v: Variations = .{ .store = .{ .bytes = &store }, .coordinates = @splat(0.5) };
    try std.testing.expectEqual(5, v.delta(0, 0));
    try std.testing.expectEqual(-50, v.delta(0, 1));
    try std.testing.expectEqual(0, v.delta(0, 2));
    try std.testing.expectEqual(0, v.delta(1, 0));
}
