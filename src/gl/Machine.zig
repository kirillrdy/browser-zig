const std = @import("std");
const Texture = @import("Texture.zig");

const lane_types = @import("lane.zig");

pub const lanes = lane_types.count;
pub const V = lane_types.V;
pub const toInt = lane_types.toInt;
pub const Mask = @Vector(lanes, bool);

pub const Op = enum(u8) {
    nop,
    mov,
    store,
    add,
    sub,
    mul,
    div,
    neg,
    abs,
    sign,
    floor,
    ceil,
    fract,
    trunc,
    min,
    max,
    sqrt,
    inversesqrt,
    pow,
    exp,
    log,
    exp2,
    log2,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    atan2,
    mod,
    lt,
    le,
    eq,
    ne,
    both,
    either,
    not,
    select,
    round,
    round_even,
    sinh,
    cosh,
    tanh,
    asinh,
    acosh,
    atanh,
    to_half,
    from_half,
    int_from_float,
    uint_from_float,
    float_from_int,
    float_from_uint,
    iadd,
    isub,
    imul,
    idiv,
    udiv,
    irem,
    urem,
    ineg,
    iabs,
    isign,
    imin,
    imax,
    umin,
    umax,
    ilt,
    ile,
    ult,
    ule,
    ieq,
    ine,
    bit_and,
    bit_or,
    bit_xor,
    bit_not,
    shl,
    shr,
    ushr,
    rem,
    index,
    gather,
    scatter,
    dfdx,
    dfdy,
    lookup,
    extent,
    save,
    ones,
    only,
    except,
    refresh,
    leave,
    discard,
    jump,
    jump_if_none,

    pub fn isPure(op: Op) bool {
        return @backingInt(op) >= @backingInt(Op.add) and @backingInt(op) <= @backingInt(Op.index);
    }
};

pub const Instruction = struct { op: Op, dst: u16 = 0, a: u16 = 0, b: u16 = 0, c: u16 = 0, target: u32 = 0 };

pub const max_masks = 256;

regs: []V,
masks: [max_masks]Mask = @splat(@splat(true)),
exec: Mask = @splat(true),
kept: Mask = @splat(true),
textures: []const ?Texture = &.{},
lookups: []const Texture.Lookup = &.{},

const Machine = @This();

fn truth(m: Mask) V {
    return @select(f32, m, @as(V, @splat(1)), @as(V, @splat(0)));
}

fn isTrue(v: V) Mask {
    return v != @as(V, @splat(0));
}

fn both(a: Mask, b: Mask) Mask {
    return @select(bool, a, b, @as(Mask, @splat(false)));
}

fn not(a: Mask) Mask {
    return @select(bool, a, @as(Mask, @splat(false)), @as(Mask, @splat(true)));
}

fn each(comptime f: fn (f32) f32, v: V) V {
    var out: [lanes]f32 = v;
    for (&out) |*x| x.* = f(x.*);
    return out;
}

fn asin(x: f32) f32 {
    return std.math.asin(std.math.clamp(x, -1, 1));
}

fn acos(x: f32) f32 {
    return std.math.acos(std.math.clamp(x, -1, 1));
}

fn atan(x: f32) f32 {
    return std.math.atan(x);
}

fn sinh(x: f32) f32 {
    return std.math.sinh(x);
}

fn cosh(x: f32) f32 {
    return std.math.cosh(x);
}

fn tanh(x: f32) f32 {
    return std.math.tanh(x);
}

fn asinh(x: f32) f32 {
    return std.math.asinh(x);
}

fn acosh(x: f32) f32 {
    return std.math.acosh(x);
}

fn atanh(x: f32) f32 {
    return std.math.atanh(x);
}

fn roundEven(x: f32) f32 {
    return if (@abs(x - @trunc(x)) == 0.5) 2 * @round(x / 2) else @round(x);
}

fn toHalf(x: f32) f32 {
    return @bitCast(@as(u32, @as(u16, @bitCast(@as(f16, @floatCast(x))))));
}

fn fromHalf(x: f32) f32 {
    return @as(f16, @bitCast(@as(u16, @truncate(@as(u32, @bitCast(x))))));
}

fn intFromFloat(x: f32) f32 {
    return @bitCast(toInt(x));
}

fn uintFromFloat(x: f32) f32 {
    if (!(x >= 0)) return @bitCast(toInt(x));
    const limit: f32 = 4294967040;
    return @bitCast(@as(u32, @intFromFloat(@min(x, limit))));
}

fn divide(comptime T: type, comptime remainder: bool, a: V, b: V) V {
    const x: [lanes]T = @bitCast(@as([lanes]f32, a));
    const y: [lanes]T = @bitCast(@as([lanes]f32, b));
    var out: [lanes]T = undefined;
    for (&out, x, y) |*o, p, q| {
        const is_negation = if (T == i32) q == -1 else false;
        o.* = if (q == 0) 0 else if (is_negation) (if (remainder) 0 else 0 -% p) else if (remainder) @rem(p, q) else @divTrunc(p, q);
    }
    return @bitCast(out);
}

const Ints = @Vector(lanes, i32);
const Words = @Vector(lanes, u32);

fn computeWhole(op: Op, a: V, b: V) V {
    const x: Ints = @bitCast(a);
    const y: Ints = @bitCast(b);
    const p: Words = @bitCast(a);
    const q: Words = @bitCast(b);
    const zero: Ints = @splat(0);
    const one: Ints = @splat(1);
    const by: @Vector(lanes, u5) = @truncate(q);
    return switch (op) {
        .float_from_int => @floatFromInt(x),
        .float_from_uint => @floatFromInt(p),
        .iadd => @bitCast(x +% y),
        .isub => @bitCast(x -% y),
        .imul => @bitCast(x *% y),
        .idiv => divide(i32, false, a, b),
        .udiv => divide(u32, false, a, b),
        .irem => divide(i32, true, a, b),
        .urem => divide(u32, true, a, b),
        .ineg => @bitCast(zero -% x),
        .iabs => @bitCast(@select(i32, x < zero, zero -% x, x)),
        .isign => @bitCast(@select(i32, x > zero, one, @select(i32, x < zero, zero - one, zero))),
        .imin => @bitCast(@min(x, y)),
        .imax => @bitCast(@max(x, y)),
        .umin => @bitCast(@min(p, q)),
        .umax => @bitCast(@max(p, q)),
        .ilt => truth(x < y),
        .ile => truth(x <= y),
        .ult => truth(p < q),
        .ule => truth(p <= q),
        .ieq => truth(x == y),
        .ine => truth(x != y),
        .bit_and => @bitCast(p & q),
        .bit_or => @bitCast(p | q),
        .bit_xor => @bitCast(p ^ q),
        .bit_not => @bitCast(~p),
        .shl => @bitCast(p << by),
        .shr => @bitCast(x >> by),
        .ushr => @bitCast(p >> by),
        else => unreachable,
    };
}

pub fn compute(op: Op, a: V, b: V, c: V) V {
    const zero: V = @splat(0);
    const one: V = @splat(1);
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
        .neg => -a,
        .abs => @abs(a),
        .sign => @select(f32, a > zero, one, @select(f32, a < zero, -one, zero)),
        .floor => @floor(a),
        .ceil => @ceil(a),
        .fract => a - @floor(a),
        .trunc => @trunc(a),
        .min => @select(f32, b < a, b, a),
        .max => @select(f32, a < b, b, a),
        .sqrt => @sqrt(a),
        .inversesqrt => one / @sqrt(a),
        .pow => @select(f32, a == zero, @select(f32, b == zero, one, zero), @exp2(b * @log2(a))),
        .exp => @exp(a),
        .log => @log(a),
        .exp2 => @exp2(a),
        .log2 => @log2(a),
        .sin => @sin(a),
        .cos => @cos(a),
        .tan => @sin(a) / @cos(a),
        .asin => each(asin, a),
        .acos => each(acos, a),
        .atan => each(atan, a),
        .atan2 => blk: {
            var out: [lanes]f32 = undefined;
            const y: [lanes]f32 = a;
            const x: [lanes]f32 = b;
            for (&out, y, x) |*o, p, q| o.* = std.math.atan2(p, q);
            break :blk out;
        },
        .mod => a - b * @floor(a / b),
        .lt => truth(a < b),
        .le => truth(a <= b),
        .eq => truth(a == b),
        .ne => truth(a != b),
        .both => truth(both(isTrue(a), isTrue(b))),
        .either => @select(f32, isTrue(a), one, truth(isTrue(b))),
        .not => truth(a == zero),
        .select => @select(f32, isTrue(a), b, c),
        .round => @round(a),
        .round_even => each(roundEven, a),
        .sinh => each(sinh, a),
        .cosh => each(cosh, a),
        .tanh => each(tanh, a),
        .asinh => each(asinh, a),
        .acosh => each(acosh, a),
        .atanh => each(atanh, a),
        .to_half => each(toHalf, a),
        .from_half => each(fromHalf, a),
        .int_from_float => each(intFromFloat, a),
        .uint_from_float => each(uintFromFloat, a),
        else => computeWhole(op, a, b),
    };
}

fn step(comptime along_x: bool, v: V) V {
    const x: [lanes]f32 = v;
    var out: [lanes]f32 = undefined;
    for (&out, 0..) |*o, i| {
        const from = if (along_x) i & ~@as(usize, 1) else i & ~@as(usize, 4);
        o.* = x[from + @as(usize, if (along_x) 1 else 4)] - x[from];
    }
    return out;
}

fn bound(m: *const Machine, v: V) ?*const Texture {
    const unit = toInt(v[0]);
    if (unit < 0 or unit >= m.textures.len) return null;
    return if (m.textures[@intCast(unit)]) |*t| t else null;
}

pub fn run(m: *Machine, code: []const Instruction) void {
    m.exec = @splat(true);
    m.kept = @splat(true);
    var pc: usize = 0;
    var budget: u32 = 4_000_000;
    const regs = m.regs.ptr;
    while (pc < code.len) : (pc += 1) {
        const i = code[pc];
        switch (i.op) {
            .nop => {},
            .mov => regs[i.dst] = regs[i.a],
            .store => regs[i.dst] = @select(f32, m.exec, regs[i.a], regs[i.dst]),
            .index => {
                const last: V = @splat(@floatFromInt(i.b - 1));
                const v = @trunc(regs[i.a]);
                const clamped = @select(f32, v > @as(V, @splat(0)), @select(f32, v < last, v, last), @as(V, @splat(0)));
                regs[i.dst] = clamped * @as(V, @splat(@floatFromInt(i.c)));
            },
            .gather => {
                const at: [lanes]f32 = regs[i.b];
                var out: [lanes]f32 = undefined;
                for (&out, at, 0..) |*o, x, lane| o.* = @as(*const [lanes]f32, @ptrCast(&regs[i.a + @as(usize, @intFromFloat(x))]))[lane];
                regs[i.dst] = out;
            },
            .scatter => {
                const at: [lanes]f32 = regs[i.b];
                const from: [lanes]f32 = regs[i.a];
                const exec: [lanes]bool = m.exec;
                for (at, from, exec, 0..) |x, v, on, lane| if (on) {
                    const to: *[lanes]f32 = @ptrCast(&regs[i.dst + @as(usize, @intFromFloat(x))]);
                    to[lane] = v;
                };
            },
            .dfdx => regs[i.dst] = step(true, regs[i.a]),
            .dfdy => regs[i.dst] = step(false, regs[i.a]),
            .lookup => {
                const l = m.lookups[i.target];
                const out: *[4]V = regs[i.dst..][0..4];
                if (m.bound(regs[i.b])) |t| if (t.shape == l.shape and (t.format == .whole) == l.is_whole) {
                    out.* = t.sample(l, regs);
                    continue;
                };
                const one: V = @bitCast(@as(Ints, @splat(1)));
                out.* = .{ @splat(0), @splat(0), @splat(0), if (l.is_whole) one else @splat(1) };
            },
            .extent => {
                const out: *[3]V = regs[i.dst..][0..3];
                out.* = @splat(@splat(0));
                const level: i32 = @bitCast(@as([lanes]f32, regs[i.a])[0]);
                if (m.bound(regs[i.b])) |t| if (level >= 0 and level < t.levels) {
                    const n: u32 = @intCast(level);
                    for (out, [_]u32{ Texture.shrunk(t.width, n), Texture.shrunk(t.height, n), t.depthAt(n) }) |*o, size| o.* = @bitCast(@as(Words, @splat(size)));
                };
            },
            .save => m.masks[i.dst] = m.exec,
            .ones => m.masks[i.dst] = @splat(true),
            .only => m.exec = both(m.exec, isTrue(regs[i.a])),
            .except => m.exec = both(m.exec, not(isTrue(regs[i.a]))),
            .refresh => m.exec = both(both(both(m.masks[i.dst], m.kept), both(m.masks[i.a], m.masks[i.b])), m.masks[i.c]),
            .leave => {
                m.masks[i.dst] = both(m.masks[i.dst], not(m.exec));
                m.exec = @splat(false);
            },
            .discard => {
                m.kept = both(m.kept, not(m.exec));
                m.exec = @splat(false);
            },
            .jump => {
                budget -|= 1;
                if (budget > 0) pc = i.target - 1;
            },
            .jump_if_none => if (!@reduce(.Or, m.exec)) {
                pc = i.target - 1;
            },
            else => regs[i.dst] = compute(i.op, regs[i.a], regs[i.b], regs[i.c]),
        }
    }
}
