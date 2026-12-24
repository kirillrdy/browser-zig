const std = @import("std");
const Allocator = std.mem.Allocator;
const Heap = @import("Heap.zig");
const big = std.math.big;
const Limb = std.math.big.Limb;

pub const BigInt = struct {
    limbs: []Limb,
    negative: bool,

    pub const ParseError = error{ OutOfMemory, InvalidBigInt };

    pub fn finalize(b: *BigInt, gpa: Allocator) void {
        gpa.free(b.limbs);
    }

    pub fn trace(b: *BigInt, h: *Heap) void {
        h.countExternal(b.limbs.len * 8);
    }

    pub fn value(b: *const BigInt) big.int.Const {
        return .{ .limbs = b.limbs, .positive = !b.negative };
    }

    pub fn fromConst(h: *Heap, c: big.int.Const) Allocator.Error!*BigInt {
        const b = try h.create(BigInt);
        b.* = .{ .limbs = &.{}, .negative = false };
        var n = c.limbs.len;
        while (n > 1 and c.limbs[n - 1] == 0) n -= 1;
        b.limbs = try h.gpa.dupe(Limb, c.limbs[0..n]);
        b.negative = !c.positive and !(n == 1 and b.limbs[0] == 0);
        return b;
    }

    pub fn fromManaged(h: *Heap, m: *big.int.Managed) Allocator.Error!*BigInt {
        defer m.deinit();
        return fromConst(h, m.toConst());
    }

    pub fn fromInt(h: *Heap, i: i64) Allocator.Error!*BigInt {
        var m: big.int.Managed = try .initSet(h.gpa, i);
        return fromManaged(h, &m);
    }

    pub fn fromUnsigned(h: *Heap, i: u64) Allocator.Error!*BigInt {
        var m: big.int.Managed = try .initSet(h.gpa, i);
        return fromManaged(h, &m);
    }

    pub fn fromNumber(h: *Heap, d: f64) Allocator.Error!*BigInt {
        const bits: u64 = @bitCast(@abs(d));
        const exponent = @as(i32, @intCast(bits >> 52)) - 1075;
        const mantissa = (bits & ((1 << 52) - 1)) | (1 << 52);
        if (@abs(d) < 1 << 53) return fromInt(h, @intFromFloat(d));
        var m: big.int.Managed = try .initSet(h.gpa, mantissa);
        try m.shiftLeft(&m, @intCast(exponent));
        if (d < 0) m.negate();
        return fromManaged(h, &m);
    }

    pub fn parse(h: *Heap, source: []const u8) ParseError!*BigInt {
        var s = source;
        var base: u8 = 10;
        var negative = false;
        if (s.len > 2 and s[0] == '0') switch (s[1]) {
            'x', 'X' => base = 16,
            'o', 'O' => base = 8,
            'b', 'B' => base = 2,
            else => {},
        };
        if (base != 10) s = s[2..] else if (s.len > 1 and (s[0] == '-' or s[0] == '+')) {
            negative = s[0] == '-';
            s = s[1..];
        }
        for (s) |c| _ = std.fmt.charToDigit(c, base) catch return error.InvalidBigInt;
        var m: big.int.Managed = try .init(h.gpa);
        m.setString(base, s) catch |err| {
            m.deinit();
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidBigInt;
        };
        if (negative) m.negate();
        return fromManaged(h, &m);
    }

    pub fn format(b: *const BigInt, gpa: Allocator, base: u8) Allocator.Error![]u8 {
        return b.value().toStringAlloc(gpa, base, .lower);
    }

    pub fn isZero(b: *const BigInt) bool {
        return b.limbs.len == 0 or (b.limbs.len == 1 and b.limbs[0] == 0);
    }

    pub fn order(a: *const BigInt, b: *const BigInt) std.math.Order {
        return a.value().order(b.value());
    }

    pub fn toNumber(b: *const BigInt) f64 {
        var r: f64 = 0;
        const n = b.limbs.len;
        if (n <= 1) r = @floatFromInt(if (n == 0) 0 else b.limbs[0]) else {
            const top = @clz(b.limbs[n - 1]);
            const wide = @as(u128, b.limbs[n - 1]) << 64 | b.limbs[n - 2];
            var head: u64 = @truncate((wide << top) >> 64);
            var sticky = (wide << top) & 0xFFFF_FFFF_FFFF_FFFF != 0;
            for (b.limbs[0 .. n - 2]) |l| sticky = sticky or l != 0;
            if (sticky) head |= 1;
            const shift = (n - 1) * 64 - top;
            if (shift > 2000) r = std.math.inf(f64) else r = std.math.ldexp(@as(f64, @floatFromInt(head)), @intCast(shift));
        }
        return if (b.negative) -r else r;
    }

    pub fn orderNumber(b: *const BigInt, d: f64) ?std.math.Order {
        if (d != d) return null;
        const x = b.toNumber();
        if (x != d or std.math.isInf(d)) return if (std.math.isInf(d)) (if (d > 0) .lt else .gt) else std.math.order(x, d);
        return .eq;
    }

    pub const Op = enum { add, sub, mul, div, mod, exp, bit_and, bit_or, bit_xor, shl, shr };
    pub const OpError = error{ OutOfMemory, DivisionByZero, NegativeExponent, TooBig };

    pub fn apply(h: *Heap, op: Op, a: *const BigInt, b: *const BigInt) OpError!*BigInt {
        const gpa = h.gpa;
        var x = try a.value().toManaged(gpa);
        defer x.deinit();
        var y = try b.value().toManaged(gpa);
        defer y.deinit();
        var r: big.int.Managed = try .init(gpa);
        errdefer r.deinit();
        switch (op) {
            .add => try r.add(&x, &y),
            .sub => try r.sub(&x, &y),
            .mul => try r.mul(&x, &y),
            .div, .mod => {
                if (b.isZero()) return error.DivisionByZero;
                var q: big.int.Managed = try .init(gpa);
                defer q.deinit();
                if (op == .div) try r.divTrunc(&q, &x, &y) else try q.divTrunc(&r, &x, &y);
            },
            .exp => {
                if (b.negative) return error.NegativeExponent;
                const e = b.value().toInt(u32) catch return error.TooBig;
                if (a.limbs.len * 64 * @as(u64, e) > 1 << 30 and !(a.limbs.len == 1 and a.limbs[0] <= 1)) return error.TooBig;
                if (a.limbs.len == 1 and a.limbs[0] <= 1) {
                    try r.set(if (a.limbs[0] == 0) @as(i32, @intFromBool(e == 0)) else if (a.negative and e & 1 == 1) @as(i32, -1) else 1);
                } else try r.pow(&x, e);
            },
            .bit_and => try r.bitAnd(&x, &y),
            .bit_or => try r.bitOr(&x, &y),
            .bit_xor => try r.bitXor(&x, &y),
            .shl, .shr => {
                const left = (op == .shl) != b.negative;
                const n: u32 = if (b.limbs.len > 1 or b.limbs[0] > 1 << 30) std.math.maxInt(u32) else @intCast(b.limbs[0]);
                if (left) {
                    if (n == std.math.maxInt(u32) and !a.isZero()) return error.TooBig;
                    if (!a.isZero()) try r.shiftLeft(&x, n);
                } else if (n == std.math.maxInt(u32)) {
                    try r.set(@as(i32, if (a.negative) -1 else 0));
                } else try r.shiftRight(&x, n);
            },
        }
        return fromManaged(h, &r);
    }

    pub fn negate(b: *const BigInt, h: *Heap) Allocator.Error!*BigInt {
        var c = b.value();
        c.positive = !c.positive;
        return fromConst(h, c);
    }

    pub fn truncate(b: *const BigInt, h: *Heap, bits: usize, signed: bool) Allocator.Error!*BigInt {
        if (bits == 0) return fromInt(h, 0);
        var x = try b.value().toManaged(h.gpa);
        defer x.deinit();
        var r: big.int.Managed = try .init(h.gpa);
        try r.truncate(&x, if (signed) .signed else .unsigned, bits);
        return fromManaged(h, &r);
    }

    pub fn low64(b: *const BigInt) u64 {
        const l: u64 = if (b.limbs.len == 0) 0 else b.limbs[0];
        return if (b.negative) 0 -% l else l;
    }
};
