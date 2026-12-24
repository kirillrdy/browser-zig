const std = @import("std");

pub const ValType = enum(u8) {
    bottom = 0,
    externref = 0x6F,
    funcref = 0x70,
    f64 = 0x7C,
    f32 = 0x7D,
    i64 = 0x7E,
    i32 = 0x7F,

    pub fn isReference(t: ValType) bool {
        return t == .funcref or t == .externref;
    }

    pub fn only(t: ValType) []const ValType {
        return switch (t) {
            inline else => |x| &.{x},
        };
    }

    pub fn title(t: ValType) []const u8 {
        return if (t == .funcref) "anyfunc" else @tagName(t);
    }
};

pub const FuncType = struct {
    params: []const ValType,
    results: []const ValType,
};

pub const Access = enum(u8) {
    // zig fmt: off
    i32_load = 0x28, i64_load, f32_load, f64_load,
    i32_load8_s, i32_load8_u, i32_load16_s, i32_load16_u,
    i64_load8_s, i64_load8_u, i64_load16_s, i64_load16_u, i64_load32_s, i64_load32_u,
    i32_store, i64_store, f32_store, f64_store,
    i32_store8, i32_store16, i64_store8, i64_store16, i64_store32,
    // zig fmt: on

    pub fn isStore(a: Access) bool {
        return @backingInt(a) >= @backingInt(Access.i32_store);
    }

    pub fn valueType(a: Access) ValType {
        @setEvalBranchQuota(100_000);
        return switch (a) {
            inline else => |x| comptime std.meta.stringToEnum(ValType, @tagName(x)[0..3]).?,
        };
    }

    /// The integer stored in memory, which loads extend by its signedness.
    pub fn Stored(comptime a: Access) type {
        const text = @tagName(a);
        const suffix = text[if (a.isStore()) 9 else 8..];
        if (suffix.len == 0) return if (std.mem.endsWith(u8, text[0..3], "32")) u32 else u64;
        const signed = std.mem.endsWith(u8, suffix, "_s");
        const digits = if (std.mem.findScalar(u8, suffix, '_')) |i| suffix[0..i] else suffix;
        return @Int(if (signed) .signed else .unsigned, std.fmt.parseInt(u16, digits, 10) catch unreachable);
    }

    pub fn size(a: Access) u32 {
        return switch (a) {
            inline else => |x| @sizeOf(x.Stored()),
        };
    }
};

pub const Numeric = enum(u8) {
    // zig fmt: off
    i32_eqz = 0x45, i32_eq, i32_ne, i32_lt_s, i32_lt_u, i32_gt_s, i32_gt_u, i32_le_s, i32_le_u, i32_ge_s, i32_ge_u,
    i64_eqz, i64_eq, i64_ne, i64_lt_s, i64_lt_u, i64_gt_s, i64_gt_u, i64_le_s, i64_le_u, i64_ge_s, i64_ge_u,
    f32_eq, f32_ne, f32_lt, f32_gt, f32_le, f32_ge,
    f64_eq, f64_ne, f64_lt, f64_gt, f64_le, f64_ge,
    i32_clz, i32_ctz, i32_popcnt, i32_add, i32_sub, i32_mul, i32_div_s, i32_div_u, i32_rem_s, i32_rem_u,
    i32_and, i32_or, i32_xor, i32_shl, i32_shr_s, i32_shr_u, i32_rotl, i32_rotr,
    i64_clz, i64_ctz, i64_popcnt, i64_add, i64_sub, i64_mul, i64_div_s, i64_div_u, i64_rem_s, i64_rem_u,
    i64_and, i64_or, i64_xor, i64_shl, i64_shr_s, i64_shr_u, i64_rotl, i64_rotr,
    f32_abs, f32_neg, f32_ceil, f32_floor, f32_trunc, f32_nearest, f32_sqrt,
    f32_add, f32_sub, f32_mul, f32_div, f32_min, f32_max, f32_copysign,
    f64_abs, f64_neg, f64_ceil, f64_floor, f64_trunc, f64_nearest, f64_sqrt,
    f64_add, f64_sub, f64_mul, f64_div, f64_min, f64_max, f64_copysign,
    i32_wrap_i64, i32_trunc_f32_s, i32_trunc_f32_u, i32_trunc_f64_s, i32_trunc_f64_u,
    i64_extend_i32_s, i64_extend_i32_u, i64_trunc_f32_s, i64_trunc_f32_u, i64_trunc_f64_s, i64_trunc_f64_u,
    f32_convert_i32_s, f32_convert_i32_u, f32_convert_i64_s, f32_convert_i64_u, f32_demote_f64,
    f64_convert_i32_s, f64_convert_i32_u, f64_convert_i64_s, f64_convert_i64_u, f64_promote_f32,
    i32_reinterpret_f32, i64_reinterpret_f64, f32_reinterpret_i32, f64_reinterpret_i64,
    i32_extend8_s, i32_extend16_s, i64_extend8_s, i64_extend16_s, i64_extend32_s,
    // These follow the 0xFC prefix, as 0 to 7.
    i32_trunc_sat_f32_s, i32_trunc_sat_f32_u, i32_trunc_sat_f64_s, i32_trunc_sat_f64_u,
    i64_trunc_sat_f32_s, i64_trunc_sat_f32_u, i64_trunc_sat_f64_s, i64_trunc_sat_f64_u,
    // zig fmt: on

    pub const Signature = struct { operand: ValType, result: ValType, binary: bool };

    fn within(n: Numeric, first: Numeric, last: Numeric) bool {
        return @backingInt(n) >= @backingInt(first) and @backingInt(n) <= @backingInt(last);
    }

    pub fn isIntCompare(n: Numeric) bool {
        return n.within(.i32_eq, .i32_ge_u) or n.within(.i64_eq, .i64_ge_u);
    }

    pub fn isCommutative(n: Numeric) bool {
        return switch (n) {
            .i32_eq, .i32_ne, .i32_add, .i32_mul, .i32_and, .i32_or, .i32_xor => true,
            .i64_eq, .i64_ne, .i64_add, .i64_mul, .i64_and, .i64_or, .i64_xor => true,
            else => false,
        };
    }

    pub fn inverse(n: Numeric) Numeric {
        return switch (n) {
            .i32_eq => .i32_ne,
            .i32_ne => .i32_eq,
            .i32_lt_s => .i32_ge_s,
            .i32_lt_u => .i32_ge_u,
            .i32_gt_s => .i32_le_s,
            .i32_gt_u => .i32_le_u,
            .i32_le_s => .i32_gt_s,
            .i32_le_u => .i32_gt_u,
            .i32_ge_s => .i32_lt_s,
            .i32_ge_u => .i32_lt_u,
            .i64_eq => .i64_ne,
            .i64_ne => .i64_eq,
            .i64_lt_s => .i64_ge_s,
            .i64_lt_u => .i64_ge_u,
            .i64_gt_s => .i64_le_s,
            .i64_gt_u => .i64_le_u,
            .i64_le_s => .i64_gt_s,
            .i64_le_u => .i64_gt_u,
            .i64_ge_s => .i64_lt_s,
            .i64_ge_u => .i64_lt_u,
            else => unreachable,
        };
    }

    fn describe(n: Numeric) Signature {
        const text = @tagName(n);
        const own = std.meta.stringToEnum(ValType, text[0..3]).?;
        const compares = n.within(.i32_eqz, .f64_ge);
        var operand = own;
        if (!compares) for ([_]ValType{ .i32, .i64, .f32, .f64 }) |t| {
            if (std.mem.find(u8, text[3..], @tagName(t)) != null) operand = t;
        };
        return .{
            .operand = operand,
            .result = if (compares) .i32 else own,
            .binary = compares and n != .i32_eqz and n != .i64_eqz or n.within(.i32_add, .i32_rotr) or n.within(.i64_add, .i64_rotr) or
                n.within(.f32_add, .f32_copysign) or n.within(.f64_add, .f64_copysign),
        };
    }

    const signatures = blk: {
        @setEvalBranchQuota(100_000);
        const fields = std.enums.values(Numeric);
        var list: [fields.len]Signature = undefined;
        for (fields, 0..) |n, i| list[i] = n.describe();
        break :blk list;
    };

    pub fn signature(n: Numeric) Signature {
        return signatures[n.index()];
    }

    pub fn index(n: Numeric) u16 {
        return @as(u16, @backingInt(n)) - @backingInt(Numeric.i32_eqz);
    }

    pub const count = @typeInfo(Numeric).@"enum".field_names.len;
};

/// Instructions address the frame's slots: locals first, then the operand stack.
/// `a` is the destination unless noted, and `x` the distance to jump in branches.
const Special = enum {
    /// a = b
    copy,
    /// a.. = b.., c slots
    copy_many,
    /// a = x, y
    constant,
    /// a = x is not zero ? b : c
    select,
    jump,
    /// if a
    jump_if,
    /// if not a
    jump_unless,
    /// Continue at one of the x + 1 following jumps, by a
    jump_table,
    /// Return c slots from b
    ret,
    /// Call the module's own function x with arguments from slot a
    call,
    /// Call the function x, an import
    call_import,
    /// Call the element at b of table c, which must have type x
    call_indirect,
    /// Not in code: calls whichever function the previous two found
    invoke,
    @"unreachable",
    global_get,
    /// global x = b
    global_set,
    memory_size,
    /// a = result of growing by b
    memory_grow,
    /// at a, from b, c bytes of segment x
    memory_init,
    data_drop,
    memory_copy,
    memory_fill,
    /// a = element b of table x
    table_get,
    /// element a of table x = b
    table_set,
    table_size,
    /// a = result of growing table x by c, filled with b
    table_grow,
    table_fill,
    /// at a in table x, from b in table y, c elements
    table_copy,
    /// at a in table y, from b in segment x, c elements
    table_init,
    elem_drop,
    ref_func,
};

const special_count = @typeInfo(Special).@"enum".field_names.len;
const access_count = @typeInfo(Access).@"enum".field_names.len;

/// The forms of a numeric instruction: a = b op c, a = b op constant,
/// and for comparisons a jump if a op b, or a op y.
pub const Form = enum { plain, constant, jump, jump_constant };

pub const Op = blk: {
    @setEvalBranchQuota(100_000);
    var names: []const []const u8 = @typeInfo(Special).@"enum".field_names ++ @typeInfo(Access).@"enum".field_names;
    for (@typeInfo(Form).@"enum".field_names) |form| for (@typeInfo(Numeric).@"enum".field_names) |n| {
        names = names ++ .{form ++ "_" ++ n};
    };
    break :blk @Enum(u16, .exhaustive, names, &std.simd.iota(u16, names.len));
};

pub fn accessOp(a: Access) Op {
    return @fromBackingInt(@intCast(special_count + @backingInt(a) - @backingInt(Access.i32_load)));
}

pub fn numericOp(n: Numeric, form: Form) Op {
    return @fromBackingInt(@intCast(special_count + access_count + @as(u16, @backingInt(form)) * Numeric.count + n.index()));
}

pub const Description = union(enum) {
    special,
    access: Access,
    numeric: struct { Numeric, Form },
};

pub fn describe(op: Op) Description {
    const i = @backingInt(op);
    if (i < special_count) return .special;
    if (i < special_count + access_count) return .{ .access = @fromBackingInt(@intCast(i - special_count + @backingInt(Access.i32_load))) };
    const n = i - special_count - access_count;
    return .{ .numeric = .{ @fromBackingInt(@intCast(n % Numeric.count + @backingInt(Numeric.i32_eqz))), @fromBackingInt(@intCast(n / Numeric.count)) } };
}

pub const Instruction = extern struct {
    op: Op,
    a: u16 = 0,
    b: u16 = 0,
    c: u16 = 0,
    x: u32 = 0,
    y: u32 = 0,

    pub fn wide(i: Instruction) u64 {
        return @as(u64, i.y) << 32 | i.x;
    }

    pub fn setWide(i: *Instruction, v: u64) void {
        i.x = @truncate(v);
        i.y = @intCast(v >> 32);
    }
};

pub const Code = struct {
    instructions: []const Instruction,
    param_count: u32,
    local_count: u32,
    frame_size: u32,
};

test describe {
    try std.testing.expectEqual(16, @sizeOf(Instruction));
    for (std.enums.values(Numeric)) |n| for (std.enums.values(Form)) |form| {
        const d = describe(numericOp(n, form)).numeric;
        try std.testing.expect(d[0] == n and d[1] == form);
    };
    for (std.enums.values(Access)) |a| try std.testing.expectEqual(a, describe(accessOp(a)).access);
    try std.testing.expectEqual(0xC4, @backingInt(Numeric.i64_extend32_s));
    try std.testing.expectEqual(0x3E, @backingInt(Access.i64_store32));
    try std.testing.expectEqual(Numeric.Signature{ .operand = .f64, .result = .i32, .binary = false }, Numeric.i32_trunc_sat_f64_u.signature());
    try std.testing.expectEqual(Numeric.Signature{ .operand = .i64, .result = .i64, .binary = false }, Numeric.i64_extend32_s.signature());
}
