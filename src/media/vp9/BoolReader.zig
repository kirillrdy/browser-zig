const std = @import("std");
const BoolReader = @This();

data: []const u8,
value: u64 = 0,
range: u32 = 255,
count: i32 = -8,

pub fn init(data: []const u8) error{InvalidVp9}!BoolReader {
    if (data.len == 0) return error.InvalidVp9;
    var r: BoolReader = .{ .data = data };
    if (r.read(128) != 0) return error.InvalidVp9;
    return r;
}

fn fill(r: *BoolReader) void {
    @branchHint(.unlikely);
    var shift: i32 = 48 - r.count;
    if (r.data.len >= 8) {
        const bits: u6 = @intCast((shift & ~@as(i32, 7)) + 8 - @as(i32, if (shift >= 56) 8 else 0));
        const next = std.mem.readInt(u64, r.data[0..8], .big) >> @intCast(64 - @as(u7, bits));
        r.value |= next << @intCast(shift + 8 - bits);
        r.count += bits;
        r.data = r.data[bits / 8 ..];
        return;
    }
    while (shift >= 0 and r.data.len > 0) : (shift -= 8) {
        r.value |= @as(u64, r.data[0]) << @intCast(shift);
        r.count += 8;
        r.data = r.data[1..];
    }
    if (r.data.len == 0) r.count += 1 << 28;
}

pub inline fn read(r: *BoolReader, probability: u8) u1 {
    if (r.count < 0) r.fill();
    const split = (r.range * probability + (256 - @as(u32, probability))) >> 8;
    const big = @as(u64, split) << 56;
    const is_one = r.value >= big;
    const range = if (is_one) r.range - split else split;
    const value = if (is_one) r.value - big else r.value;
    const shift: u5 = @intCast(@clz(range) - 24);
    r.range = range << shift;
    r.value = value << shift;
    r.count -= shift;
    return @intFromBool(is_one);
}

pub fn bit(r: *BoolReader) u1 {
    return r.read(128);
}

pub fn literal(r: *BoolReader, n: u5) u32 {
    var v: u32 = 0;
    for (0..n) |_| v = v << 1 | r.bit();
    return v;
}

pub inline fn tree(r: *BoolReader, comptime nodes: []const i8, probabilities: []const u8) u8 {
    var i: i8 = 0;
    while (true) {
        const at: usize = @intCast(i);
        i = nodes[at + r.read(probabilities[at >> 1])];
        if (i <= 0) return @intCast(-i);
    }
}
