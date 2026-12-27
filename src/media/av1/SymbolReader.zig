//! Ported from dav1d.
//! Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
//! Use of this source code is governed by a BSD 2-clause license.
const std = @import("std");

const SymbolReader = @This();

data: []const u8,
window: u64 = 0,
range: u32 = 0x8000,
count: i32 = -15,
adapts: bool,

pub fn init(data: []const u8, adapts: bool) SymbolReader {
    var r: SymbolReader = .{ .data = data, .adapts = adapts };
    r.refill();
    return r;
}

pub fn isPastEnd(r: *const SymbolReader) bool {
    return r.count <= -15;
}

fn refill(r: *SymbolReader) void {
    @branchHint(.unlikely);
    var at: i32 = 40 - r.count;
    var window = r.window;
    while (at >= 0) : (at -= 8) {
        if (r.data.len == 0) {
            window |= ~(~@as(u64, 0xFF) << @intCast(at));
            break;
        }
        window |= @as(u64, r.data[0] ^ 0xFF) << @intCast(at);
        r.data = r.data[1..];
    }
    r.window = window;
    r.count = 40 - at;
}

inline fn renormalize(r: *SymbolReader, window: u64, range: u32) void {
    const shift: u5 = @intCast(@clz(range) - 16);
    const count = r.count;
    r.window = window << shift;
    r.range = range << shift;
    r.count = count - shift;
    if (count >= 0 and count < shift) r.refill();
}

inline fn split(r: *SymbolReader, at: u32) u1 {
    const wide = @as(u64, at) << 48;
    const above = r.window >= wide;
    r.renormalize(if (above) r.window - wide else r.window, if (above) r.range - at else at);
    return @intFromBool(!above);
}

pub fn bit(r: *SymbolReader) u1 {
    return r.split(((r.range >> 8) << 7) + 4);
}

pub fn chance(r: *SymbolReader, probability: u32) u1 {
    return r.split(((r.range >> 8) * (probability >> 6) >> 1) + 4);
}

pub fn bits(r: *SymbolReader, n: u5) u32 {
    var v: u32 = 0;
    for (0..n) |_| v = v << 1 | r.bit();
    return v;
}

pub fn flag(r: *SymbolReader, cdf: *[2]u16) u1 {
    const p = cdf[0];
    const value = r.chance(p);
    if (r.adapts) {
        const seen = cdf[1];
        const rate: u4 = @intCast(4 + (seen >> 4));
        cdf[0] = if (value == 1) p + ((32768 - p) >> rate) else p - (p >> rate);
        cdf[1] = seen + @intFromBool(seen < 32);
    }
    return value;
}

pub fn symbol(r: *SymbolReader, cdf: anytype, last: usize) u8 {
    const len = @typeInfo(@TypeOf(cdf)).pointer.child;
    const size = @typeInfo(len).array.len;
    std.debug.assert(last < size);
    const target: u32 = @intCast(r.window >> 48);
    const scale = r.range >> 8;
    var upper: u32 = undefined;
    var lower = r.range;
    var value: usize = 0;
    while (true) : (value += 1) {
        upper = lower;
        lower = (scale * (cdf[value] >> 6) >> 1) + 4 * @as(u32, @intCast(last - value));
        if (target >= lower) break;
    }
    r.renormalize(r.window - (@as(u64, lower) << 48), upper - lower);
    if (r.adapts) adapt(size, cdf, last, value);
    return @intCast(value);
}

inline fn adapt(comptime size: usize, cdf: *[size]u16, last: usize, value: usize) void {
    const V = @Vector(size, u16);
    const seen = cdf[last];
    const rate: @Vector(size, u4) = @splat(@intCast(4 + (seen >> 4) + @intFromBool(last > 2)));
    const lanes = std.simd.iota(u16, size);
    const old: V = cdf.*;
    const raised = old +% ((@as(V, @splat(32768)) -% old) >> rate);
    const lowered = old -% (old >> rate);
    const adapted = @select(u16, lanes < @as(V, @splat(@intCast(value))), raised, lowered);
    cdf.* = @select(u16, lanes < @as(V, @splat(@intCast(last))), adapted, old);
    cdf[last] = seen + @intFromBool(seen < 32);
}

pub fn highToken(r: *SymbolReader, cdf: *[4]u16) u32 {
    var token: u32 = 3;
    for (0..4) |_| {
        const more = r.symbol(cdf, 3);
        token += more;
        if (more < 3) break;
    }
    return token;
}

pub fn golomb(r: *SymbolReader) u32 {
    var len: u5 = 0;
    while (r.bit() == 0) {
        len += 1;
        if (len == 31) break;
    }
    var value: u32 = 1;
    for (0..len) |_| value = value << 1 | r.bit();
    return value - 1;
}

pub fn uniform(r: *SymbolReader, n: u32) u32 {
    const len: u5 = @intCast(std.math.log2_int(u32, n) + 1);
    const short = (@as(u32, 1) << len) - n;
    const v = r.bits(len - 1);
    return if (v < short) v else (v << 1) - short + r.bit();
}

pub fn subexponential(r: *SymbolReader, reference: i32, n: i32, first: u5) i32 {
    var k = first;
    var base: u32 = 0;
    if (r.bit() == 1) {
        if (r.bit() == 1) k += r.bit() + @as(u5, 1);
        base = @as(u32, 1) << k;
    }
    const v: i32 = @intCast(r.bits(k) + base);
    return if (reference * 2 <= n) recenter(reference, v) else n - 1 - recenter(n - 1 - reference, v);
}

fn recenter(reference: i32, v: i32) i32 {
    if (v > reference * 2) return v;
    return if (v & 1 == 0) (v >> 1) + reference else reference - ((v + 1) >> 1);
}
