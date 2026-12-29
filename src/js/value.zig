const std = @import("std");
const String = @import("string.zig").String;
const Symbol = @import("string.zig").Symbol;
const Object = @import("object.zig").Object;
const Class = @import("object.zig").Class;
const BigInt = @import("bigint.zig").BigInt;

pub const Value = enum(u64) {
    undefined = special(0),
    null = special(1),
    false = special(2),
    true = special(3),
    empty = special(4),
    generator_return = special(5),
    zero = @as(u64, int_tag) << 48,
    nan = 0x7FF8_0000_0000_0000,
    _,

    const int_tag = 0xFFF9;
    const object_tag = 0xFFFA;
    const string_tag = 0xFFFB;
    const symbol_tag = 0xFFFC;
    const special_tag = 0xFFFD;
    const bigint_tag = 0xFFFE;
    const cell_tag = 0xFFFF;
    const payload_mask = (1 << 48) - 1;

    fn special(n: u64) u64 {
        return @as(u64, special_tag) << 48 | n;
    }

    pub const Type = enum { undefined, null, boolean, number, string, symbol, bigint, object };

    fn tagOf(v: Value) u16 {
        return @truncate(@backingInt(v) >> 48);
    }

    fn make(tag: u16, payload: u64) Value {
        return @fromBackingInt(@intCast(@as(u64, tag) << 48 | payload));
    }

    fn pointer(v: Value, T: type) *T {
        return @ptrFromInt(@backingInt(v) & payload_mask);
    }

    pub fn int(i: i32) Value {
        return make(int_tag, @as(u32, @bitCast(i)));
    }

    pub fn double(d: f64) Value {
        if (d != d) return .nan;
        return @fromBackingInt(@intCast(@as(u64, @bitCast(d))));
    }

    pub fn number(d: f64) Value {
        if (d >= -2147483648 and d <= 2147483647) {
            const i: i32 = @intFromFloat(d);
            if (@as(f64, @floatFromInt(i)) == d and (i != 0 or !std.math.signbit(d))) return int(i);
        }
        return double(d);
    }

    pub fn from(x: anytype) Value {
        return switch (@TypeOf(x)) {
            Value => x,
            bool => boolean(x),
            i32, i16, i8, u8, u16 => int(x),
            comptime_int, u32, usize, i64, u64, u53, u21, c_int, isize => number(@floatFromInt(x)),
            f64, comptime_float => number(x),
            f32 => number(@floatCast(x)),
            *Object => object(x),
            ?*Object => if (x) |o| object(o) else .null,
            *String => string(x),
            *Symbol => symbol(x),
            *BigInt => bigint(x),
            void => .undefined,
            else => @compileError("no conversion from " ++ @typeName(@TypeOf(x))),
        };
    }

    pub fn boolean(b: bool) Value {
        return if (b) .true else .false;
    }

    pub fn object(o: *Object) Value {
        return make(object_tag, @intFromPtr(o));
    }

    pub fn string(s: *String) Value {
        return make(string_tag, @intFromPtr(s));
    }

    pub fn symbol(s: *Symbol) Value {
        return make(symbol_tag, @intFromPtr(s));
    }

    pub fn bigint(b: *BigInt) Value {
        return make(bigint_tag, @intFromPtr(b));
    }

    pub fn cell(ptr: *anyopaque) Value {
        return make(cell_tag, @intFromPtr(ptr));
    }

    pub fn isInt(v: Value) bool {
        return v.tagOf() == int_tag;
    }

    pub fn isDouble(v: Value) bool {
        return @backingInt(v) < @as(u64, int_tag) << 48;
    }

    pub fn isNumber(v: Value) bool {
        return @backingInt(v) < @as(u64, object_tag) << 48;
    }

    pub fn isObject(v: Value) bool {
        return v.tagOf() == object_tag;
    }

    pub fn isString(v: Value) bool {
        return v.tagOf() == string_tag;
    }

    pub fn isSymbol(v: Value) bool {
        return v.tagOf() == symbol_tag;
    }

    pub fn isBigInt(v: Value) bool {
        return v.tagOf() == bigint_tag;
    }

    pub fn isBoolean(v: Value) bool {
        return v == .true or v == .false;
    }

    pub fn isNullish(v: Value) bool {
        return v == .undefined or v == .null;
    }

    pub fn asInt(v: Value) i32 {
        return @bitCast(@as(u32, @truncate(@backingInt(v))));
    }

    pub fn asDouble(v: Value) f64 {
        return @bitCast(@backingInt(v));
    }

    pub fn asNumber(v: Value) f64 {
        return if (v.isInt()) @floatFromInt(v.asInt()) else v.asDouble();
    }

    pub fn asObject(v: Value) *Object {
        return v.pointer(Object);
    }

    pub fn asString(v: Value) *String {
        return v.pointer(String);
    }

    pub fn asSymbol(v: Value) *Symbol {
        return v.pointer(Symbol);
    }

    pub fn asBigInt(v: Value) *BigInt {
        return v.pointer(BigInt);
    }

    pub fn asCell(v: Value, T: type) *T {
        return v.pointer(T);
    }

    pub fn toObjectOrNull(v: Value) ?*Object {
        return if (v.isObject()) v.asObject() else null;
    }

    pub fn hasClass(v: Value, class: Class) bool {
        return v.isObject() and v.asObject().class == class;
    }

    pub fn heapPointer(v: Value) ?*anyopaque {
        return switch (v.tagOf()) {
            object_tag, string_tag, symbol_tag, bigint_tag, cell_tag => v.pointer(anyopaque),
            else => null,
        };
    }

    pub fn typeOf(v: Value) Type {
        return switch (v.tagOf()) {
            object_tag => .object,
            string_tag => .string,
            symbol_tag => .symbol,
            bigint_tag => .bigint,
            special_tag => switch (v) {
                .null => .null,
                .true, .false => .boolean,
                else => .undefined,
            },
            else => .number,
        };
    }

    pub fn truthy(v: Value) bool {
        return switch (v.tagOf()) {
            int_tag => v.asInt() != 0,
            object_tag, symbol_tag => true,
            string_tag => v.asString().len != 0,
            bigint_tag => !v.asBigInt().isZero(),
            special_tag => v == .true,
            else => v.asDouble() != 0 and v != .nan,
        };
    }

    pub inline fn strictEquals(a: Value, b: Value) bool {
        if (a == b) return a != .nan;
        const x = a.tagOf();
        const y = b.tagOf();
        if (x == y and (x == object_tag or x == int_tag or x == special_tag or x == symbol_tag)) return false;
        return a.strictEqualsSlow(b);
    }

    fn strictEqualsSlow(a: Value, b: Value) bool {
        if (a.isNumber() and b.isNumber()) return a.asNumber() == b.asNumber();
        if (a == b) return true;
        if (a.isString() and b.isString()) return a.asString().eql(b.asString());
        if (a.isBigInt() and b.isBigInt()) return a.asBigInt().order(b.asBigInt()) == .eq;
        return false;
    }

    pub fn sameValueZero(a: Value, b: Value) bool {
        if (a == .nan and b == .nan) return true;
        return a.strictEquals(b);
    }

    pub fn sameValue(a: Value, b: Value) bool {
        if (a.isNumber() and b.isNumber()) {
            const x = a.asNumber();
            const y = b.asNumber();
            if (x != x and y != y) return true;
            return x == y and std.math.signbit(x) == std.math.signbit(y);
        }
        return a.strictEquals(b);
    }

    pub const HashContext = struct {
        pub fn hash(_: HashContext, v: Value) u64 {
            var x = @backingInt(v);
            x = (x ^ (x >> 32)) *% 0x9E37_79B9_7F4A_7C15;
            return x ^ (x >> 29);
        }
        pub fn eql(_: HashContext, a: Value, b: Value) bool {
            return a == b;
        }
    };
};

test Value {
    try std.testing.expect(Value.number(3) == Value.int(3));
    try std.testing.expect(Value.number(-0.0).isDouble());
    try std.testing.expect(Value.number(std.math.nan(f64)) == .nan);
    try std.testing.expect(Value.number(-std.math.inf(f64)).isDouble());
    try std.testing.expectEqual(@as(f64, -5), Value.int(-5).asNumber());
    try std.testing.expect(Value.int(1).strictEquals(.double(1)));
    try std.testing.expect(!Value.undefined.truthy() and !Value.nan.truthy() and Value.int(2).truthy());
    try std.testing.expect(!Value.sameValue(.int(0), .double(-0.0)) and Value.sameValueZero(.int(0), .double(-0.0)));
}
