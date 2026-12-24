//! The entropy decoder of Opus. Symbols are read from the front of a frame, raw bits from its end.
const std = @import("std");
const RangeDecoder = @This();

data: []const u8,
at: usize = 0,
range: u32 = 128,
value: u32 = 0,
/// The byte that has been read, but used only in part.
rest: u32 = 0,
total_bits: i32 = 9,
/// Raw bits read from the end, but not used yet.
window: u64 = 0,
window_bits: u32 = 0,
end: usize = 0,

pub fn init(data: []const u8) RangeDecoder {
    var r: RangeDecoder = .{ .data = data };
    r.rest = r.nextByte();
    r.value = r.range - 1 - (r.rest >> 1);
    r.normalize();
    return r;
}

fn nextByte(r: *RangeDecoder) u32 {
    if (r.at >= r.data.len) return 0;
    r.at += 1;
    return r.data[r.at - 1];
}

fn normalize(r: *RangeDecoder) void {
    while (r.range <= 1 << 23) {
        r.total_bits += 8;
        r.range <<= 8;
        const old = r.rest;
        r.rest = r.nextByte();
        r.value = ((r.value << 8) + (255 & ~(old << 7 | r.rest >> 1))) & 0x7FFFFFFF;
    }
}

/// How many bits have been used, rounded up.
pub fn tell(r: *const RangeDecoder) i32 {
    return r.total_bits - (32 - @as(i32, @clz(r.range)));
}

/// The same in eighths of a bit.
pub fn tellFraction(r: *const RangeDecoder) i32 {
    const corrections = [8]u32{ 35733, 38967, 42495, 46340, 50535, 55109, 60097, 65535 };
    const log: i32 = 32 - @as(i32, @clz(r.range));
    const top = r.range >> @intCast(log - 16);
    const b = (top >> 12) - 8;
    return (r.total_bits << 3) - ((log << 3) + @as(i32, @intCast(b + @intFromBool(top > corrections[b]))));
}

/// Finds where in a distribution of the given total the next symbol lies. `update` must follow.
pub fn decode(r: *RangeDecoder, total: u32) u32 {
    return total - @min(r.value / (r.range / total) + 1, total);
}

pub fn update(r: *RangeDecoder, low: u32, high: u32, total: u32) void {
    const unit = r.range / total;
    const s = unit * (total - high);
    r.value -%= s;
    r.range = if (low > 0) unit * (high - low) else r.range - s;
    r.normalize();
}

/// Reads a bit which is one with a probability of 1 / 2^n.
pub fn bit(r: *RangeDecoder, n: u5) bool {
    const s = r.range >> n;
    const one = r.value < s;
    if (one) r.range = s else {
        r.value -= s;
        r.range -= s;
    }
    r.normalize();
    return one;
}

/// Reads a symbol from an inverse cumulative distribution that ends with 0 and has a total of 2^n.
pub fn symbol(r: *RangeDecoder, table: []const u8, n: u5) u8 {
    const unit = r.range >> n;
    var s = r.range;
    for (table, 0..) |x, i| {
        const above = s;
        s = unit * x;
        if (r.value >= s) {
            r.value -= s;
            r.range = above - s;
            r.normalize();
            return @intCast(i);
        }
    }
    unreachable;
}

/// Reads a number below `total`, all of which are equally likely.
pub fn uniform(r: *RangeDecoder, total: u32) u32 {
    const max = total - 1;
    const log: u32 = 32 - @clz(max);
    if (log <= 8) {
        const s = r.decode(total);
        r.update(s, s + 1, total);
        return s;
    }
    const low: u5 = @intCast(log - 8);
    const top = (max >> low) + 1;
    const s = r.decode(top);
    r.update(s, s + 1, top);
    return @min(max, s << low | r.bits(low));
}

pub fn bits(r: *RangeDecoder, n: u5) u32 {
    while (r.window_bits < n) {
        if (r.end < r.data.len) {
            r.end += 1;
            r.window |= @as(u64, r.data[r.data.len - r.end]) << @intCast(r.window_bits);
        }
        r.window_bits += 8;
    }
    const v: u32 = @intCast(r.window & ((@as(u64, 1) << n) - 1));
    r.window >>= n;
    r.window_bits -= n;
    r.total_bits += n;
    return v;
}
