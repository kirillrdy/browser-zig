const std = @import("std");
const tables = @import("tables.zig");

const Bits = @This();

data: []const u8,
at: usize = 0,
end: usize,
overrun: bool = false,

pub const padding = 16;

pub fn init(padded: []const u8) Bits {
    var n = padded.len - padding;
    while (n > 0 and padded[n - 1] == 0) n -= 1;
    return .{ .data = padded, .end = if (n == 0) 0 else n * 8 - 1 - @ctz(padded[n - 1]) };
}

pub fn hasMore(b: *const Bits) bool {
    return b.at < b.end;
}

pub fn peek(b: *const Bits) u32 {
    const word = std.mem.readInt(u64, b.data[b.at / 8 ..][0..8], .big);
    return @truncate(word << @intCast(b.at % 8) >> 32);
}

pub fn skip(b: *Bits, n: usize) void {
    b.at += n;
    if (b.at > b.end + 1) {
        b.at = b.end + 1;
        b.overrun = true;
    }
}

pub fn take(b: *Bits, n: u6) u32 {
    if (n == 0) return 0;
    const v = b.peek() >> @intCast(32 - n);
    b.skip(n);
    return v;
}

pub fn bit(b: *Bits) bool {
    return b.take(1) != 0;
}

pub fn ue(b: *Bits) u32 {
    const zeros = @clz(b.peek());
    if (zeros > 31) {
        b.overrun = true;
        b.at = b.end + 1;
        return 0;
    }
    b.skip(zeros);
    return b.take(@intCast(zeros + 1)) - 1;
}

pub fn se(b: *Bits) i32 {
    const v: i64 = b.ue();
    return @intCast(if (v & 1 != 0) (v + 1) >> 1 else -(v >> 1));
}

pub fn te(b: *Bits, count: u32) u32 {
    return if (count == 2) @intFromBool(!b.bit()) else b.ue();
}

const Entry = struct { length: u8 = 0, value: u8 = 0 };

fn direct(comptime width: u5, comptime codes: []const [2]u8) [1 << width]Entry {
    @setEvalBranchQuota(20000);
    var out: [1 << width]Entry = @splat(.{});
    for (codes, 0..) |c, value| {
        if (c[0] == 0) continue;
        const free = width - c[0];
        for (0..1 << free) |low| out[(@as(usize, c[1]) << free) + low] = .{ .length = c[0], .value = @intCast(value) };
    }
    return out;
}

fn byZeros(comptime codes: []const [2]u8) [16 * 8]Entry {
    @setEvalBranchQuota(20000);
    var out: [16 * 8]Entry = @splat(.{});
    for (codes, 0..) |c, value| {
        if (c[0] == 0) continue;
        const used = 8 - @clz(c[1]);
        const zeros = c[0] - used;
        const free = 4 - used;
        const rest = (c[1] - (1 << (used - 1))) << free;
        for (0..1 << free) |low| out[@as(usize, zeros) * 8 + rest + low] = .{ .length = c[0], .value = @intCast(value) };
    }
    return out;
}

const tokens = [3][16 * 8]Entry{ byZeros(tables.coefficient_tokens[0]), byZeros(tables.coefficient_tokens[1]), byZeros(tables.coefficient_tokens[2]) };
const chroma_tokens = direct(8, tables.coefficient_tokens[3]);
const zeros_tables = blk: {
    var out: [15][512]Entry = undefined;
    for (&out, tables.total_zeros) |*o, codes| o.* = direct(9, codes);
    break :blk out;
};
const chroma_zeros = blk: {
    var out: [3][8]Entry = undefined;
    for (&out, tables.chroma_total_zeros) |*o, codes| o.* = direct(3, codes);
    break :blk out;
};
const runs = blk: {
    var out: [6][8]Entry = undefined;
    for (&out, tables.run_before[0..6]) |*o, codes| o.* = direct(3, codes);
    break :blk out;
};

fn use(b: *Bits, e: Entry) u8 {
    if (e.length == 0) b.overrun = true;
    b.skip(e.length);
    return e.value;
}

pub const chroma_dc = 255;

pub fn coefficients(b: *Bits, context: u8, limit: u8, out: *[64]i32) u8 {
    const window = b.peek();
    const token: u8 = switch (context) {
        0...7 => blk: {
            const zeros: u5 = @intCast(@min(15, @clz(window)));
            const index = @as(usize, zeros) * 8 + (window << zeros >> 28 & 7);
            break :blk b.use(tokens[if (context < 2) 0 else if (context < 4) 1 else 2][index]);
        },
        chroma_dc => b.use(chroma_tokens[window >> 24]),
        else => blk: {
            const v: u8 = @intCast(window >> 26);
            b.skip(6);
            break :blk if (v == 3) 0 else v + 4;
        },
    };
    const total = token / 4;
    const ones = token % 4;
    if (total == 0 or b.overrun) return 0;
    if (total > limit or ones > total) {
        b.overrun = true;
        return 0;
    }
    var levels: [16]i32 = undefined;
    var suffix_length: u5 = if (total > 10 and ones < 3) 1 else 0;
    for (levels[0..total], 0..) |*level, i| {
        if (i < ones) {
            level.* = if (b.bit()) -1 else 1;
            continue;
        }
        const prefix: u5 = @intCast(@min(31, @clz(b.peek())));
        if (prefix > 25) {
            b.overrun = true;
            return 0;
        }
        b.skip(prefix + 1);
        const size: u5 = if (prefix == 14 and suffix_length == 0) 4 else if (prefix >= 15) prefix - 3 else suffix_length;
        var code: i32 = @as(i32, @min(15, prefix)) << suffix_length;
        code += @intCast(b.take(size));
        if (prefix >= 15 and suffix_length == 0) code += 15;
        if (prefix >= 16) code += (@as(i32, 1) << (prefix - 3)) - 4096;
        if (i == ones and ones < 3) code += 2;
        level.* = if (code & 1 == 0) (code + 2) >> 1 else (-code - 1) >> 1;
        if (suffix_length == 0) suffix_length = 1;
        if (@abs(level.*) > @as(u32, 3) << (suffix_length - 1) and suffix_length < 6) suffix_length += 1;
    }
    var left: u8 = 0;
    if (total < limit) {
        const bits = b.peek();
        left = b.use(if (context == chroma_dc) chroma_zeros[total - 1][bits >> 29] else zeros_tables[total - 1][bits >> 23]);
    }
    if (left + total > limit) {
        b.overrun = true;
        return 0;
    }
    var position = left + total - 1;
    for (levels[0..total], 1..) |level, done| {
        out[position] = level;
        if (done == total) break;
        var run: u8 = 0;
        if (left > 0) {
            const bits = b.peek();
            if (left <= 6) {
                run = b.use(runs[left - 1][bits >> 29]);
            } else if (bits >> 29 != 0) {
                run = @intCast(7 - (bits >> 29));
                b.skip(3);
            } else {
                run = @intCast(@clz(bits) + 4);
                b.skip(run - 3);
            }
            if (run > left) {
                b.overrun = true;
                return 0;
            }
            left -= run;
        }
        position -= run + 1;
    }
    return total;
}

test "Exp-Golomb codes" {
    var b: Bits = .init(&([_]u8{ 0b10100110, 0b01000010, 0b10000000 } ++ @as([padding]u8, @splat(0))));
    try std.testing.expectEqual(0, b.ue());
    try std.testing.expectEqual(1, b.ue());
    try std.testing.expectEqual(-1, b.se());
    try std.testing.expectEqual(2, b.se());
    try std.testing.expect(b.hasMore());
    try std.testing.expectEqual(4, b.ue());
    try std.testing.expect(!b.hasMore());
    try std.testing.expect(!b.overrun);
    _ = b.take(8);
    try std.testing.expect(b.overrun);
}
