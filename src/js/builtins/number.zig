const std = @import("std");
const Vm = @import("../Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("../value.zig").Value;
const string = @import("../string.zig");
const number = @import("../number.zig");
const BigInt = @import("../bigint.zig").BigInt;
const interpreter = @import("../interpreter.zig");
const helpers = @import("helpers.zig");

fn constructor(vm: *Vm, c: *const Call) Error!Value {
    var v: Value = .int(0);
    if (c.args.len > 0) {
        const n = try vm.toNumeric(c.args[0]);
        v = if (n.isBigInt()) .number(n.asBigInt().toNumber()) else n;
    }
    if (!c.isConstruct()) return v;
    const o = try vm.newObjectWith(try vm.prototypeFor(c.new_target, .number_prototype), .number);
    o.data = .{ .value = v };
    return .object(o);
}

fn thisNumber(vm: *Vm, c: *const Call) Error!f64 {
    if (c.this.isNumber()) return c.this.asNumber();
    if (c.this.isObject() and c.this.asObject().class == .number) return c.this.asObject().data.value.asNumber();
    return vm.throwType("Number.prototype method requires that 'this' be a Number", .{});
}

fn valueOf(vm: *Vm, c: *const Call) Error!Value {
    return .number(try thisNumber(vm, c));
}

fn formatted(vm: *Vm, d: f64) Error!Value {
    var buffer: [128]u8 = undefined;
    return try vm.newString(number.format(&buffer, d));
}

fn toStringMethod(vm: *Vm, c: *const Call) Error!Value {
    const d = try thisNumber(vm, c);
    const radix = if (c.arg(0) == .undefined) 10 else try vm.toInteger(c.arg(0));
    if (radix < 2 or radix > 36) return vm.throwRange("toString() radix must be between 2 and 36", .{});
    if (radix == 10 or d != d or std.math.isInf(d)) return formatted(vm, d);
    const text = try number.toRadix(vm.gpa, d, @trunc(radix));
    defer vm.gpa.free(text);
    return try vm.newString(text);
}

const Decimal = struct {
    digits: std.ArrayList(u8) = .empty,
    point: i32 = 0,

    fn deinit(x: *Decimal, gpa: std.mem.Allocator) void {
        x.digits.deinit(gpa);
    }

    fn init(gpa: std.mem.Allocator, d: f64) error{OutOfMemory}!Decimal {
        var out: Decimal = .{};
        errdefer out.deinit(gpa);
        const bits: u64 = @bitCast(d);
        const raw: i32 = @intCast(bits >> 52 & 0x7FF);
        var mantissa = bits & ((1 << 52) - 1);
        if (raw != 0) mantissa |= 1 << 52;
        const exponent: i32 = @as(i32, @max(raw, 1)) - 1075;
        var big: std.math.big.int.Managed = try .initSet(gpa, mantissa);
        defer big.deinit();
        if (exponent > 0) try big.shiftLeft(&big, @intCast(exponent));
        if (exponent < 0) {
            var five: std.math.big.int.Managed = try .initSet(gpa, 5);
            defer five.deinit();
            var power: std.math.big.int.Managed = try .init(gpa);
            defer power.deinit();
            try power.pow(&five, @intCast(-exponent));
            var product: std.math.big.int.Managed = try .init(gpa);
            defer product.deinit();
            try product.mul(&big, &power);
            big.swap(&product);
        }
        const text = big.toString(gpa, 10, .lower) catch return error.OutOfMemory;
        defer gpa.free(text);
        try out.digits.appendSlice(gpa, text);
        out.point = @as(i32, @intCast(text.len)) + @min(0, exponent);
        return out;
    }

    fn round(x: *Decimal, gpa: std.mem.Allocator, count: i32) error{OutOfMemory}!void {
        if (count < 0) {
            x.digits.clearRetainingCapacity();
            return;
        }
        const n: usize = @intCast(count);
        if (n >= x.digits.items.len) return;
        const up = x.digits.items[n] >= '5';
        x.digits.shrinkRetainingCapacity(n);
        if (!up) return;
        var i = n;
        while (i > 0) {
            i -= 1;
            if (x.digits.items[i] < '9') {
                x.digits.items[i] += 1;
                return;
            }
            x.digits.items[i] = '0';
        }
        try x.digits.insert(gpa, 0, '1');
        x.point += 1;
    }

    fn digit(x: *const Decimal, i: i32) u8 {
        return if (i >= 0 and i < x.digits.items.len) x.digits.items[@intCast(i)] else '0';
    }
};

pub fn fixed(gpa: std.mem.Allocator, d: f64, places: u32) error{OutOfMemory}![]u8 {
    var x: Decimal = try .init(gpa, @abs(d));
    defer x.deinit(gpa);
    try x.round(gpa, x.point + @as(i32, @intCast(places)));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (d < 0) try out.append(gpa, '-');
    if (x.point <= 0) try out.append(gpa, '0') else for (0..@intCast(x.point)) |i| try out.append(gpa, x.digit(@intCast(i)));
    if (places > 0) {
        try out.append(gpa, '.');
        for (0..places) |i| try out.append(gpa, x.digit(x.point + @as(i32, @intCast(i))));
    }
    return out.toOwnedSlice(gpa);
}

fn toFixed(vm: *Vm, c: *const Call) Error!Value {
    const d = try thisNumber(vm, c);
    const places = try vm.toInteger(c.arg(0));
    if (places < 0 or places > 100) return vm.throwRange("toFixed() digits argument must be between 0 and 100", .{});
    if (d != d or @abs(d) >= 1e21) return formatted(vm, d);
    const text = try fixed(vm.gpa, d, @trunc(places));
    defer vm.gpa.free(text);
    return try vm.newString(text);
}

fn exponential(vm: *Vm, d: f64, x: *const Decimal, digits: usize) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    if (d < 0) try out.append(vm.gpa, '-');
    try out.append(vm.gpa, x.digit(0));
    if (digits > 1) {
        try out.append(vm.gpa, '.');
        for (1..digits) |i| try out.append(vm.gpa, x.digit(@intCast(i)));
    }
    try out.print(vm.gpa, "e{s}{d}", .{ if (d != 0 and x.point - 1 < 0) "-" else "+", if (d == 0) 0 else @abs(x.point - 1) });
    return try vm.newString(out.items);
}

fn toExponential(vm: *Vm, c: *const Call) Error!Value {
    const d = try thisNumber(vm, c);
    const places = try vm.toInteger(c.arg(0));
    if (d != d or std.math.isInf(d)) return formatted(vm, d);
    if (places < 0 or places > 100) return vm.throwRange("toExponential() argument must be between 0 and 100", .{});
    if (c.arg(0) == .undefined) {
        var buffer: [64]u8 = undefined;
        const digits, const point = number.shortest(&buffer, @abs(d));
        var x: Decimal = .{ .point = point };
        defer x.deinit(vm.gpa);
        try x.digits.appendSlice(vm.gpa, digits);
        return exponential(vm, d, &x, @max(1, digits.len));
    }
    var x: Decimal = try .init(vm.gpa, @abs(d));
    defer x.deinit(vm.gpa);
    const n: i32 = @trunc(places);
    try x.round(vm.gpa, n + 1);
    return exponential(vm, d, &x, @intCast(n + 1));
}

fn toPrecision(vm: *Vm, c: *const Call) Error!Value {
    const d = try thisNumber(vm, c);
    if (c.arg(0) == .undefined) return formatted(vm, d);
    const p = try vm.toInteger(c.arg(0));
    if (d != d or std.math.isInf(d)) return formatted(vm, d);
    if (p < 1 or p > 100) return vm.throwRange("toPrecision() argument must be between 1 and 100", .{});
    var x: Decimal = try .init(vm.gpa, @abs(d));
    defer x.deinit(vm.gpa);
    const n: i32 = @trunc(p);
    try x.round(vm.gpa, n);
    const e = if (d == 0) 0 else x.point - 1;
    if (e < -6 or e >= n) return exponential(vm, d, &x, @intCast(n));
    const text = try fixedDigits(vm.gpa, &x, d, if (d == 0) 1 else x.point, @intCast(n - 1 - e));
    defer vm.gpa.free(text);
    return try vm.newString(text);
}

fn fixedDigits(gpa: std.mem.Allocator, x: *const Decimal, d: f64, point: i32, places: u32) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (d < 0) try out.append(gpa, '-');
    if (point <= 0) try out.append(gpa, '0') else for (0..@intCast(point)) |i| try out.append(gpa, x.digit(@intCast(i)));
    if (places > 0) {
        try out.append(gpa, '.');
        for (0..places) |i| try out.append(gpa, x.digit(point + @as(i32, @intCast(i))));
    }
    return out.toOwnedSlice(gpa);
}

fn isFiniteNumber(v: Value) bool {
    return v.isNumber() and std.math.isFinite(v.asNumber());
}

fn numberIs(_: *Vm, c: *const Call) Error!Value {
    const v = c.arg(0);
    return .boolean(switch (c.native().magic) {
        0 => isFiniteNumber(v),
        1 => v.isNumber() and v.asNumber() != v.asNumber(),
        2 => isFiniteNumber(v) and @trunc(v.asNumber()) == v.asNumber(),
        else => isFiniteNumber(v) and @trunc(v.asNumber()) == v.asNumber() and @abs(v.asNumber()) <= 9007199254740991,
    });
}

fn globalIs(vm: *Vm, c: *const Call) Error!Value {
    const d = try vm.toNumber(c.arg(0));
    return .boolean(if (c.native().magic == 0) std.math.isFinite(d) else d != d);
}

fn parseFloat(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0).isInt()) return c.arg(0);
    const s = try vm.toString(c.arg(0));
    return .number(number.parsePrefix(try s.slice(&vm.heap)));
}

fn parseInt(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0).isInt() and c.arg(1) == .undefined) return c.arg(0);
    const s = try vm.toString(c.arg(0));
    var radix = try vm.toInt32(c.arg(1));
    const text = number.trim(try s.slice(&vm.heap), true, false);
    var i: usize = 0;
    var negative = false;
    if (text.len() > 0 and (text.at(0) == '-' or text.at(0) == '+')) {
        negative = text.at(0) == '-';
        i = 1;
    }
    var strip = true;
    if (radix != 0) {
        if (radix < 2 or radix > 36) return .number(std.math.nan(f64));
        strip = radix == 16;
    } else radix = 10;
    if (strip and i + 1 < text.len() and text.at(i) == '0' and (text.at(i + 1) | 32) == 'x') {
        i += 2;
        radix = 16;
    }
    const start = i;
    var d: f64 = 0;
    const r: f64 = @floatFromInt(radix);
    while (i < text.len()) : (i += 1) {
        const x = text.at(i);
        if (x > 0x7F) break;
        const v = std.fmt.charToDigit(@intCast(x), @intCast(radix)) catch break;
        d = d * r + @as(f64, @floatFromInt(v));
    }
    if (i == start) return .number(std.math.nan(f64));
    if (radix == 10 and d > 9007199254740991) {
        const digits = text.sub(start, i);
        d = number.parse(digits);
    } else if (d > 9007199254740991 and @popCount(@as(u32, @intCast(radix))) == 1) d = exactPower(text.sub(start, i), @intCast(radix));
    return .number(if (negative) -d else d);
}

fn exactPower(text: string.String.Slice, radix: u8) f64 {
    const bits: u32 = @ctz(radix);
    var value: u128 = 0;
    var dropped: i32 = 0;
    var sticky = false;
    for (0..text.len()) |i| {
        const v = std.fmt.charToDigit(@intCast(text.at(i)), radix) catch 0;
        if (value >> 100 == 0) value = value << @intCast(bits) | v else {
            dropped += @intCast(bits);
            sticky = sticky or v != 0;
        }
    }
    if (sticky) value |= 1;
    return std.math.ldexp(@as(f64, @floatFromInt(value)), dropped);
}

pub fn toBigInt(vm: *Vm, v: Value) Error!*BigInt {
    const p = try vm.toPrimitive(v, .number);
    if (p.isBigInt()) return p.asBigInt();
    if (p.isBoolean()) return .fromInt(&vm.heap, @intFromBool(p == .true));
    if (p.isString()) {
        const r = try vm.parseBigInt(p.asString()) orelse return vm.throwError(.syntax_error, "Cannot convert string to a BigInt", .{});
        return r.asBigInt();
    }
    return vm.throwType("Cannot convert value to a BigInt", .{});
}

fn bigIntConstructor(vm: *Vm, c: *const Call) Error!Value {
    if (c.isConstruct()) return vm.throwType("BigInt is not a constructor", .{});
    const p = try vm.toPrimitive(c.arg(0), .number);
    if (p.isNumber()) {
        const d = p.asNumber();
        if (d != @trunc(d) or !std.math.isFinite(d)) return vm.throwRange("The number cannot be converted to a BigInt because it is not an integer", .{});
        return .bigint(try .fromNumber(&vm.heap, d));
    }
    return .bigint(try toBigInt(vm, p));
}

fn thisBigInt(vm: *Vm, c: *const Call) Error!*BigInt {
    if (c.this.isBigInt()) return c.this.asBigInt();
    if (c.this.isObject() and c.this.asObject().class == .bigint) return c.this.asObject().data.value.asBigInt();
    return vm.throwType("BigInt.prototype method requires that 'this' be a BigInt", .{});
}

fn bigIntToString(vm: *Vm, c: *const Call) Error!Value {
    const b = try thisBigInt(vm, c);
    const radix = if (c.arg(0) == .undefined or c.native().magic == 1) 10 else try vm.toInteger(c.arg(0));
    if (radix < 2 or radix > 36) return vm.throwRange("toString() radix must be between 2 and 36", .{});
    const text = try b.format(vm.gpa, @trunc(radix));
    defer vm.gpa.free(text);
    return try vm.newString(text);
}

fn bigIntValueOf(vm: *Vm, c: *const Call) Error!Value {
    return .bigint(try thisBigInt(vm, c));
}

fn bigIntTruncate(vm: *Vm, c: *const Call) Error!Value {
    const bits = try @import("../typed_array.zig").toIndex(vm, c.arg(0));
    const b = try toBigInt(vm, c.arg(1));
    if (bits > 1 << 30) return .bigint(b);
    return .bigint(try b.truncate(&vm.heap, bits, c.native().magic == 1));
}

const Unary = enum(u32) { abs, acos, acosh, asin, asinh, atan, atanh, cbrt, ceil, clz32, cos, cosh, exp, expm1, floor, fround, log, log1p, log10, log2, round, sign, sin, sinh, sqrt, tan, tanh, trunc };

fn unary(vm: *Vm, c: *const Call) Error!Value {
    const v = c.arg(0);
    const kind: Unary = @fromBackingInt(@intCast(c.native().magic));
    if (v.isInt()) switch (kind) {
        .ceil, .floor, .round, .trunc => return v,
        .abs => if (v.asInt() != std.math.minInt(i32)) return .int(@intCast(@abs(v.asInt()))),
        else => {},
    };
    const d = if (v.isNumber()) v.asNumber() else try vm.toNumber(v);
    return .number(switch (kind) {
        .abs => @abs(d),
        .acos => std.math.acos(d),
        .acosh => std.math.acosh(d),
        .asin => std.math.asin(d),
        .asinh => std.math.asinh(d),
        .atan => std.math.atan(d),
        .atanh => std.math.atanh(d),
        .cbrt => std.math.cbrt(d),
        .ceil => @ceil(d),
        .clz32 => @floatFromInt(@clz(@as(u32, @bitCast(number.toInt32(d))))),
        .cos => @cos(d),
        .cosh => std.math.cosh(d),
        .exp => @exp(d),
        .expm1 => std.math.expm1(d),
        .floor => @floor(d),
        .fround => @as(f32, @floatCast(d)),
        .log => @log(d),
        .log1p => std.math.log1p(d),
        .log10 => @log10(d),
        .log2 => @log2(d),
        .round => if (@abs(d) >= 4503599627370496 or d != d) d else blk: {
            const f = @floor(d);
            const r = if (d - f >= 0.5) f + 1 else f;
            break :blk if (r == 0 and std.math.signbit(d)) -0.0 else r;
        },
        .sign => if (d > 0) 1 else if (d < 0) -1 else d,
        .sin => @sin(d),
        .sinh => std.math.sinh(d),
        .sqrt => @sqrt(d),
        .tan => @tan(d),
        .tanh => std.math.tanh(d),
        .trunc => @trunc(d),
    });
}

fn extreme(vm: *Vm, c: *const Call) Error!Value {
    const largest = c.native().magic == 1;
    if (c.args.len == 2 and c.args[0].isInt() and c.args[1].isInt()) return .int(if (largest) @max(c.args[0].asInt(), c.args[1].asInt()) else @min(c.args[0].asInt(), c.args[1].asInt()));
    var r: f64 = if (largest) -std.math.inf(f64) else std.math.inf(f64);
    for (c.args) |a| {
        const d = if (a.isNumber()) a.asNumber() else try vm.toNumber(a);
        if (d != d or r != r) r = std.math.nan(f64) else if (d == 0 and r == 0) {
            if (std.math.signbit(d) != largest) r = d;
        } else r = if (largest) @max(r, d) else @min(r, d);
    }
    return .number(r);
}

fn atan2(vm: *Vm, c: *const Call) Error!Value {
    const y = try vm.toNumber(c.arg(0));
    return .number(std.math.atan2(y, try vm.toNumber(c.arg(1))));
}

fn hypot(vm: *Vm, c: *const Call) Error!Value {
    var infinite = false;
    var nan = false;
    var largest: f64 = 0;
    const values = try vm.gpa.alloc(f64, c.args.len);
    defer vm.gpa.free(values);
    for (c.args, values) |a, *v| {
        v.* = @abs(try vm.toNumber(a));
        infinite = infinite or std.math.isInf(v.*);
        nan = nan or v.* != v.*;
        largest = @max(largest, v.*);
    }
    if (infinite) return .number(std.math.inf(f64));
    if (nan) return .number(std.math.nan(f64));
    if (largest == 0) return .int(0);
    var sum: f64 = 0;
    var compensation: f64 = 0;
    for (values) |v| {
        const r = v / largest;
        const y = r * r - compensation;
        const t = sum + y;
        compensation = (t - sum) - y;
        sum = t;
    }
    return .number(@sqrt(sum) * largest);
}

fn imul(vm: *Vm, c: *const Call) Error!Value {
    const a = try vm.toInt32(c.arg(0));
    return .int(a *% try vm.toInt32(c.arg(1)));
}

fn pow(vm: *Vm, c: *const Call) Error!Value {
    const a = try vm.toNumber(c.arg(0));
    return .number(interpreter.power(a, try vm.toNumber(c.arg(1))));
}

fn random(vm: *Vm, _: *const Call) Error!Value {
    return .double(vm.random.random().float(f64));
}

fn unreserved(c: u16, component: bool) bool {
    if (c > 0x7F) return false;
    const x: u8 = @intCast(c);
    return std.ascii.isAlphanumeric(x) or std.mem.findScalar(u8, "-_.!~*'()", x) != null or !component and std.mem.findScalar(u8, ";/?:@&=+$,#", x) != null;
}

fn encode(vm: *Vm, c: *const Call) Error!Value {
    const s = try vm.toString(c.arg(0));
    const text = try s.slice(&vm.heap);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    var i: usize = 0;
    while (i < text.len()) {
        const x = text.at(i);
        if (unreserved(x, c.native().magic == 1)) {
            try out.append(vm.gpa, @intCast(x));
            i += 1;
            continue;
        }
        const point, const n = text.codePointAt(i);
        if (point >= 0xD800 and point < 0xE000) return vm.throwError(.uri_error, "URI malformed", .{});
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(point, &bytes) catch unreachable;
        for (bytes[0..len]) |b| try out.print(vm.gpa, "%{X:0>2}", .{b});
        i += n;
    }
    return try vm.newString(out.items);
}

fn hexByte(text: string.String.Slice, i: usize) ?u8 {
    if (i + 2 >= text.len() or text.at(i) != '%') return null;
    if (text.at(i + 1) > 0x7F or text.at(i + 2) > 0x7F) return null;
    const a = std.fmt.charToDigit(@intCast(text.at(i + 1)), 16) catch return null;
    const b = std.fmt.charToDigit(@intCast(text.at(i + 2)), 16) catch return null;
    return a * 16 + b;
}

fn decode(vm: *Vm, c: *const Call) Error!Value {
    const s = try vm.toString(c.arg(0));
    const source = try s.slice(&vm.heap);
    const padded: std.ArrayList(u16) = .empty;
    _ = padded;
    var out: @import("../regexp.zig").Output = .{ .vm = vm };
    defer out.deinit();
    var i: usize = 0;
    const text = source;
    while (i < text.len()) {
        if (text.at(i) != '%') {
            try out.append(text.sub(i, i + 1));
            i += 1;
            continue;
        }
        const first = hexAt(text, i) orelse return vm.throwError(.uri_error, "URI malformed", .{});
        const start = i;
        i += 3;
        if (first < 0x80) {
            if (c.native().magic == 0 and std.mem.findScalar(u8, ";/?:@&=+$,#", first) != null) try out.append(text.sub(start, i)) else try out.append(.{ .narrow = &.{first} });
            continue;
        }
        var bytes: [4]u8 = .{ first, 0, 0, 0 };
        const n = std.unicode.utf8ByteSequenceLength(first) catch return vm.throwError(.uri_error, "URI malformed", .{});
        for (1..n) |k| {
            bytes[k] = hexAt(text, i) orelse return vm.throwError(.uri_error, "URI malformed", .{});
            i += 3;
        }
        const point = std.unicode.utf8Decode(bytes[0..n]) catch return vm.throwError(.uri_error, "URI malformed", .{});
        if (point < 0x10000) try out.append(.{ .wide = &.{@intCast(point)} }) else try out.append(.{ .wide = &.{ @intCast(0xD800 + ((point - 0x10000) >> 10)), @intCast(0xDC00 + ((point - 0x10000) & 0x3FF)) } });
    }
    return out.finish();
}

fn hexAt(text: string.String.Slice, i: usize) ?u8 {
    if (i + 3 > text.len() or text.at(i) != '%') return null;
    if (i + 3 == text.len()) {
        if (text.at(i + 1) > 0x7F or text.at(i + 2) > 0x7F) return null;
        const a = std.fmt.charToDigit(@intCast(text.at(i + 1)), 16) catch return null;
        const b = std.fmt.charToDigit(@intCast(text.at(i + 2)), 16) catch return null;
        return a * 16 + b;
    }
    return hexByte(text, i);
}

fn escape(vm: *Vm, c: *const Call) Error!Value {
    const s = try vm.toString(c.arg(0));
    const text = try s.slice(&vm.heap);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    for (0..text.len()) |i| {
        const x = text.at(i);
        if (x < 0x80 and (std.ascii.isAlphanumeric(@intCast(x)) or std.mem.findScalar(u8, "@*_+-./", @intCast(x)) != null)) try out.append(vm.gpa, @intCast(x)) else if (x < 256) try out.print(vm.gpa, "%{X:0>2}", .{x}) else try out.print(vm.gpa, "%u{X:0>4}", .{x});
    }
    return try vm.newString(out.items);
}

fn unescape(vm: *Vm, c: *const Call) Error!Value {
    const s = try vm.toString(c.arg(0));
    const text = try s.slice(&vm.heap);
    var out: std.ArrayList(u16) = .empty;
    defer out.deinit(vm.gpa);
    var i: usize = 0;
    while (i < text.len()) {
        if (text.at(i) == '%') {
            if (hexAt(text, i)) |b| {
                try out.append(vm.gpa, b);
                i += 3;
                continue;
            }
            if (i + 6 <= text.len() and text.at(i + 1) == 'u') {
                var v: u16 = 0;
                const ok = for (2..6) |k| {
                    const x = text.at(i + k);
                    if (x > 0x7F) break false;
                    v = v << 4 | (std.fmt.charToDigit(@intCast(x), 16) catch break false);
                } else true;
                if (ok) {
                    try out.append(vm.gpa, v);
                    i += 6;
                    continue;
                }
            }
        }
        try out.append(vm.gpa, text.at(i));
        i += 1;
    }
    return .string(try .fromUtf16(&vm.heap, out.items));
}

pub fn install(vm: *Vm) Error!void {
    const g = vm.realm.global;
    const p = vm.realm.get(.number_prototype);
    const f = try helpers.constructor(vm, "Number", constructor, 1, p);
    try helpers.methods(vm, p, &.{
        .{ "toString", toStringMethod, 1 }, .{ "valueOf", valueOf, 0 }, .{ "toFixed", toFixed, 1 }, .{ "toExponential", toExponential, 1 }, .{ "toPrecision", toPrecision, 1 },
    });
    const constants = [_]struct { []const u8, f64 }{
        .{ "MAX_SAFE_INTEGER", 9007199254740991 },    .{ "MIN_SAFE_INTEGER", -9007199254740991 }, .{ "MAX_VALUE", std.math.floatMax(f64) },
        .{ "MIN_VALUE", std.math.floatTrueMin(f64) }, .{ "EPSILON", std.math.floatEps(f64) },     .{ "POSITIVE_INFINITY", std.math.inf(f64) },
        .{ "NEGATIVE_INFINITY", -std.math.inf(f64) }, .{ "NaN", std.math.nan(f64) },
    };
    for (constants) |k| try helpers.constant(vm, f, k[0], .number(k[1]));
    for ([_][]const u8{ "isFinite", "isNaN", "isInteger", "isSafeInteger" }, 0..) |name, i| {
        const key = try vm.keyFrom(name);
        try vm.define(f, key, .object(try vm.newNative(key, numberIs, .{ .length = 1, .magic = @intCast(i) })), .method);
        if (i < 2) try vm.define(g, key, .object(try vm.newNative(key, globalIs, .{ .length = 1, .magic = @intCast(i) })), .method);
    }
    try helpers.methods(vm, g, &.{ .{ "parseFloat", parseFloat, 1 }, .{ "parseInt", parseInt, 2 }, .{ "escape", escape, 1 }, .{ "unescape", unescape, 1 } });
    for ([_][]const u8{ "parseFloat", "parseInt" }) |name| try vm.define(f, try vm.keyFrom(name), try vm.getNamed(.object(g), name), .method);
    inline for (.{ .{ "encodeURI", encode, 0 }, .{ "encodeURIComponent", encode, 1 }, .{ "decodeURI", decode, 0 }, .{ "decodeURIComponent", decode, 1 } }) |m| {
        const key = try vm.keyFrom(m[0]);
        try vm.define(g, key, .object(try vm.newNative(key, m[1], .{ .length = 1, .magic = m[2] })), .method);
    }
    const bp = vm.realm.get(.bigint_prototype);
    const b = try helpers.constructor(vm, "BigInt", bigIntConstructor, 1, bp);
    try helpers.methods(vm, bp, &.{ .{ "toString", bigIntToString, 0 }, .{ "valueOf", bigIntValueOf, 0 } });
    const locale = try vm.keyFrom("toLocaleString");
    try vm.define(bp, locale, .object(try vm.newNative(locale, bigIntToString, .{ .magic = 1 })), .method);
    try helpers.tag(vm, bp, "BigInt");
    inline for (.{ "asUintN", "asIntN" }, 0..) |name, i| {
        const key = try vm.keyFrom(name);
        try vm.define(b, key, .object(try vm.newNative(key, bigIntTruncate, .{ .length = 2, .magic = i })), .method);
    }
    const math = try vm.newObject();
    try vm.define(g, try vm.keyFrom("Math"), .object(math), .method);
    try helpers.tag(vm, math, "Math");
    inline for (.{ .{ "E", std.math.e }, .{ "LN10", std.math.ln10 }, .{ "LN2", std.math.ln2 }, .{ "LOG10E", 0.4342944819032518 }, .{ "LOG2E", 1.4426950408889634 }, .{ "PI", std.math.pi }, .{ "SQRT1_2", 0.7071067811865476 }, .{ "SQRT2", 1.4142135623730951 } }) |k| try helpers.constant(vm, math, k[0], .number(k[1]));
    for (std.enums.values(Unary)) |u| {
        const key = try vm.keyFrom(@tagName(u));
        try vm.define(math, key, .object(try vm.newNative(key, unary, .{ .length = 1, .magic = @backingInt(u) })), .method);
    }
    inline for (.{ "min", "max" }, 0..) |name, i| {
        const key = try vm.keyFrom(name);
        try vm.define(math, key, .object(try vm.newNative(key, extreme, .{ .length = 2, .magic = i })), .method);
    }
    try helpers.methods(vm, math, &.{ .{ "atan2", atan2, 2 }, .{ "hypot", hypot, 2 }, .{ "imul", imul, 2 }, .{ "pow", pow, 2 }, .{ "random", random, 0 } });
}
