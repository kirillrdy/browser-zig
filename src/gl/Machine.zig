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
    index,
    gather,
    scatter,
    dfdx,
    dfdy,
    texture,
    texture_bias,
    texture_lod,
    texture_cube,
    texture_cube_bias,
    texture_cube_lod,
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
        else => unreachable,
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
            .texture, .texture_bias, .texture_lod, .texture_cube, .texture_cube_bias, .texture_cube_lod => {
                const unit = toInt(regs[i.b][0]);
                const is_cube = @backingInt(i.op) >= @backingInt(Op.texture_cube);
                const how: Texture.Level = switch (i.op) {
                    .texture_bias, .texture_cube_bias => .{ .bias = regs[i.c] },
                    .texture_lod, .texture_cube_lod => .{ .exact = regs[i.c] },
                    else => .{ .bias = @splat(0) },
                };
                const out: *[4]V = regs[i.dst..][0..4];
                const bound = if (unit >= 0 and unit < m.textures.len) m.textures[@intCast(unit)] else null;
                if (bound) |t| if (t.is_cube == is_cube) {
                    out.* = t.sample(regs[i.a], regs[i.a + 1], if (is_cube) regs[i.a + 2] else @splat(0), how);
                    continue;
                };
                out.* = .{ @splat(0), @splat(0), @splat(0), @splat(1) };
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
