const std = @import("std");
const code = @import("code.zig");
const Numeric = code.Numeric;
const ValType = code.ValType;

pub const Trap = error{ DivideByZero, RemainderByZero, DivideOverflow, NotAnInteger };

fn Bits(comptime t: ValType) type {
    return if (t == .i32 or t == .f32) u32 else u64;
}

fn Float(comptime t: ValType) type {
    return if (t == .f32) f32 else f64;
}

/// What follows the type in a name, as in "add".
fn suffix(comptime n: Numeric) []const u8 {
    return @tagName(n)[4..];
}

fn is(comptime n: Numeric, comptime text: []const u8) bool {
    return comptime std.mem.eql(u8, suffix(n), text);
}

pub inline fn binary(comptime n: Numeric, x: u64, y: u64) Trap!u64 {
    @setEvalBranchQuota(100_000);
    const t = comptime n.signature().operand;
    const U = Bits(t);
    const a: U = @truncate(x);
    const b: U = @truncate(y);
    if (t == .f32 or t == .f64) return floatBinary(n, Float(t), @bitCast(a), @bitCast(b));
    const S = @Int(.signed, @bitSizeOf(U));
    const sa: S = @bitCast(a);
    const sb: S = @bitCast(b);
    const shift: std.math.Log2Int(U) = @truncate(b);
    if (comptime is(n, "eq")) return @intFromBool(a == b);
    if (comptime is(n, "ne")) return @intFromBool(a != b);
    if (comptime is(n, "lt_s")) return @intFromBool(sa < sb);
    if (comptime is(n, "lt_u")) return @intFromBool(a < b);
    if (comptime is(n, "gt_s")) return @intFromBool(sa > sb);
    if (comptime is(n, "gt_u")) return @intFromBool(a > b);
    if (comptime is(n, "le_s")) return @intFromBool(sa <= sb);
    if (comptime is(n, "le_u")) return @intFromBool(a <= b);
    if (comptime is(n, "ge_s")) return @intFromBool(sa >= sb);
    if (comptime is(n, "ge_u")) return @intFromBool(a >= b);
    if (comptime is(n, "add")) return a +% b;
    if (comptime is(n, "sub")) return a -% b;
    if (comptime is(n, "mul")) return a *% b;
    if (comptime is(n, "and")) return a & b;
    if (comptime is(n, "or")) return a | b;
    if (comptime is(n, "xor")) return a ^ b;
    if (comptime is(n, "shl")) return a << shift;
    if (comptime is(n, "shr_u")) return a >> shift;
    if (comptime is(n, "shr_s")) return @as(U, @bitCast(sa >> shift));
    if (comptime is(n, "rotl")) return std.math.rotl(U, a, shift);
    if (comptime is(n, "rotr")) return std.math.rotr(U, a, shift);
    if (b == 0) {
        @branchHint(.unlikely);
        return if (comptime is(n, "rem_s") or is(n, "rem_u")) error.RemainderByZero else error.DivideByZero;
    }
    if (comptime is(n, "div_u")) return a / b;
    if (comptime is(n, "rem_u")) return a % b;
    if (comptime is(n, "div_s")) {
        if (sb == -1 and sa == std.math.minInt(S)) return error.DivideOverflow;
        return @as(U, @bitCast(@divTrunc(sa, sb)));
    }
    if (comptime is(n, "rem_s")) return if (sb == -1) 0 else @as(U, @bitCast(@rem(sa, sb)));
    comptime unreachable;
}

inline fn floatBinary(comptime n: Numeric, F: type, a: F, b: F) u64 {
    @setEvalBranchQuota(100_000);
    if (comptime is(n, "eq")) return @intFromBool(a == b);
    if (comptime is(n, "ne")) return @intFromBool(a != b);
    if (comptime is(n, "lt")) return @intFromBool(a < b);
    if (comptime is(n, "gt")) return @intFromBool(a > b);
    if (comptime is(n, "le")) return @intFromBool(a <= b);
    if (comptime is(n, "ge")) return @intFromBool(a >= b);
    if (comptime is(n, "add")) return bits(F, a + b);
    if (comptime is(n, "sub")) return bits(F, a - b);
    if (comptime is(n, "mul")) return bits(F, a * b);
    if (comptime is(n, "div")) return bits(F, a / b);
    if (comptime is(n, "copysign")) return bits(F, std.math.copysign(a, b));
    if (a != a or b != b) return bits(F, a + b);
    if (comptime is(n, "min")) {
        if (a == b) return bits(F, if (std.math.signbit(a)) a else b);
        return bits(F, if (a < b) a else b);
    }
    if (comptime is(n, "max")) {
        if (a == b) return bits(F, if (std.math.signbit(a)) b else a);
        return bits(F, if (a > b) a else b);
    }
    comptime unreachable;
}

inline fn bits(F: type, v: F) u64 {
    return @as(@Int(.unsigned, @bitSizeOf(F)), @bitCast(v));
}

/// Rounds to the nearest integer, and to an even one from halfway between two.
fn nearest(F: type, v: F) F {
    const whole: F = 1 << std.math.floatMantissaBits(F);
    if (!(@abs(v) < whole)) return v;
    const down = @floor(@abs(v));
    const rest = @abs(v) - down;
    const up = rest > 0.5 or rest == 0.5 and @floor(down / 2) * 2 != down;
    return std.math.copysign(if (up) down + 1 else down, v);
}

fn integer(I: type, v: anytype, comptime saturate: bool) Trap!u64 {
    const info = @typeInfo(I).int;
    const size = info.bits - @intFromBool(info.signedness == .signed);
    const top: f64 = @floatFromInt(@as(u128, 1) << size);
    const bottom: f64 = if (info.signedness == .signed) -top else 0;
    const whole = @trunc(@as(f64, v));
    const r: I = if (whole >= bottom and whole < top)
        @intFromFloat(whole)
    else if (!saturate)
        return error.NotAnInteger
    else if (whole != whole) 0 else if (whole < 0) std.math.minInt(I) else std.math.maxInt(I);
    return @as(@Int(.unsigned, info.bits), @bitCast(r));
}

pub inline fn unary(comptime n: Numeric, x: u64) Trap!u64 {
    @setEvalBranchQuota(100_000);
    const s = comptime n.signature();
    const U = Bits(s.operand);
    const a: U = @truncate(x);
    const R = Bits(s.result);
    if (comptime is(n, "eqz")) return @intFromBool(a == 0);
    if (comptime is(n, "clz")) return @clz(a);
    if (comptime is(n, "ctz")) return @ctz(a);
    if (comptime is(n, "popcnt")) return @popCount(a);
    if (comptime is(n, "wrap_i64")) return @as(u32, @truncate(a));
    if (comptime std.mem.startsWith(u8, suffix(n), "reinterpret")) return a;
    if (comptime is(n, "extend_i32_u")) return a;
    if (comptime std.mem.startsWith(u8, suffix(n), "extend")) {
        const width = comptime if (is(n, "extend8_s")) 8 else if (is(n, "extend16_s")) 16 else 32;
        const small: @Int(.signed, width) = @truncate(@as(@Int(.signed, @bitSizeOf(U)), @bitCast(a)));
        return @as(R, @bitCast(@as(@Int(.signed, @bitSizeOf(R)), small)));
    }
    if (comptime std.mem.startsWith(u8, suffix(n), "convert")) {
        const signed = comptime std.mem.endsWith(u8, suffix(n), "_s");
        const v = if (signed) @as(@Int(.signed, @bitSizeOf(U)), @bitCast(a)) else a;
        const F = Float(s.result);
        return bits(F, @as(F, @floatFromInt(v)));
    }
    const F = Float(s.operand);
    const v: F = @bitCast(a);
    if (comptime std.mem.startsWith(u8, suffix(n), "trunc_")) {
        const signed = comptime std.mem.endsWith(u8, suffix(n), "_s");
        return integer(@Int(if (signed) .signed else .unsigned, @bitSizeOf(R)), v, comptime std.mem.startsWith(u8, suffix(n), "trunc_sat"));
    }
    const sign = @as(U, 1) << (@bitSizeOf(U) - 1);
    if (comptime is(n, "abs")) return a & ~sign;
    if (comptime is(n, "neg")) return a ^ sign;
    // Adding makes a signaling NaN quiet, which not all of the following would.
    if (v != v) return bits(Float(s.result), @floatCast(v + v));
    if (comptime is(n, "ceil")) return bits(F, @ceil(v));
    if (comptime is(n, "floor")) return bits(F, @floor(v));
    if (comptime is(n, "trunc")) return bits(F, @trunc(v));
    if (comptime is(n, "nearest")) return bits(F, nearest(F, v));
    if (comptime is(n, "sqrt")) return bits(F, @sqrt(v));
    if (comptime is(n, "demote_f64")) return bits(f32, @floatCast(v));
    if (comptime is(n, "promote_f32")) return bits(f64, v);
    comptime unreachable;
}

test unary {
    const expect = std.testing.expectEqual;
    for ([_][2]f64{ .{ 0.5, 0 }, .{ 1.5, 2 }, .{ 2.5, 2 }, .{ -0.5, -0.0 }, .{ -3.5, -4 }, .{ 0x1p60, 0x1p60 }, .{ 0.49999999999999994, 0 } }) |c| {
        try expect(@as(u64, @bitCast(c[1])), try unary(.f64_nearest, @bitCast(c[0])));
    }
    try expect(0xFFFF_FF80, try unary(.i32_extend8_s, 0x80));
    try expect(0xFFFF_FFFF_FFFF_FF80, try unary(.i64_extend8_s, 0x80));
    try expect(0xFFFF_FFFF_8000_0000, try unary(.i64_extend_i32_s, 0x8000_0000));
    try expect(0, try unary(.i32_trunc_f64_u, @bitCast(@as(f64, -0.9))));
    try expect(0x8000_0000, try unary(.i32_trunc_f64_s, @bitCast(@as(f64, -2147483648.9))));
    try std.testing.expectError(error.NotAnInteger, unary(.i32_trunc_f64_s, @bitCast(@as(f64, 2147483648))));
    try expect(0x7FFF_FFFF, try unary(.i32_trunc_sat_f64_s, @bitCast(@as(f64, 1e10))));
    try expect(0, try unary(.i64_trunc_sat_f64_s, @bitCast(std.math.nan(f64))));
    try expect(std.math.maxInt(u64), try unary(.i64_trunc_sat_f64_u, @bitCast(std.math.inf(f64))));
}

test binary {
    const expect = std.testing.expectEqual;
    try std.testing.expectError(error.DivideOverflow, binary(.i32_div_s, 0x8000_0000, 0xFFFF_FFFF));
    try std.testing.expectError(error.RemainderByZero, binary(.i64_rem_u, 1, 0));
    try expect(0, try binary(.i32_rem_s, 0x8000_0000, 0xFFFF_FFFF));
    try expect(0xFFFF_FFFF, try binary(.i32_rem_s, @as(u32, @bitCast(@as(i32, -5))), 2));
    try expect(2, try binary(.i32_shl, 1, 33));
    const minus = @as(u64, 1) << 63;
    try expect(minus, try binary(.f64_min, 0, minus));
    try expect(0, try binary(.f64_max, 0, minus));
}
