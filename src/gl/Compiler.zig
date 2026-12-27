const std = @import("std");
const Allocator = std.mem.Allocator;
const Lexer = @import("Lexer.zig");
const Token = Lexer.Token;
const Machine = @import("Machine.zig");
const Op = Machine.Op;
const Error = Lexer.Error;

const Lookup = @import("Texture.zig").Lookup;

pub const Base = enum { void, float, int, uint, bool, sampler2D, samplerCube, sampler3D, sampler2DArray, sampler2DShadow, samplerCubeShadow, sampler2DArrayShadow, isampler2D, isamplerCube, isampler3D, isampler2DArray, usampler2D, usamplerCube, usampler3D, usampler2DArray, record };

pub const Record = struct { name: []const u8, fields: []const Field };
pub const Field = struct { name: []const u8, type: Type, by_rows: bool = false };

pub const Type = struct {
    base: Base = .float,
    cols: u8 = 1,
    rows: u8 = 1,
    record: ?*const Record = null,
    len: u32 = 0,

    pub fn size(t: Type) usize {
        return t.element().unit() * @max(1, t.len);
    }

    pub fn leaf(t: Type, i: usize) Base {
        const r = t.record orelse return t.base;
        var from = i % t.unit();
        for (r.fields) |f| {
            const n = f.type.size();
            if (from < n) return f.type.leaf(from);
            from -= n;
        }
        unreachable;
    }

    fn unit(t: Type) usize {
        const r = t.record orelse return if (t.base == .void) 0 else @as(usize, t.cols) * t.rows;
        var n: usize = 0;
        for (r.fields) |f| n += f.type.size();
        return n;
    }

    pub fn element(t: Type) Type {
        var e = t;
        e.len = 0;
        return e;
    }

    fn eql(a: Type, b: Type) bool {
        return a.base == b.base and a.cols == b.cols and a.rows == b.rows and a.record == b.record and a.len == b.len;
    }

    fn isScalar(t: Type) bool {
        return t.cols == 1 and t.rows == 1 and t.len == 0 and t.record == null and t.base != .void;
    }

    fn isVector(t: Type) bool {
        return t.cols == 1 and t.rows > 1 and t.len == 0;
    }

    fn isMatrix(t: Type) bool {
        return t.cols > 1 and t.len == 0;
    }

    pub fn isSampler(t: Type) bool {
        return @backingInt(t.base) >= @backingInt(Base.sampler2D) and t.base != .record;
    }

    fn hasSampler(t: Type) bool {
        const r = t.record orelse return t.isSampler();
        for (r.fields) |f| if (f.type.hasSampler()) return true;
        return false;
    }

    pub fn name(t: Type) []const u8 {
        if (t.record) |r| return r.name;
        if (t.cols > 1) return ([3][3][]const u8{ .{ "mat2", "mat2x3", "mat2x4" }, .{ "mat3x2", "mat3", "mat3x4" }, .{ "mat4x2", "mat4x3", "mat4" } })[t.cols - 2][t.rows - 2];
        if (t.rows > 1) return switch (t.base) {
            .int => ([_][]const u8{ "ivec2", "ivec3", "ivec4" })[t.rows - 2],
            .uint => ([_][]const u8{ "uvec2", "uvec3", "uvec4" })[t.rows - 2],
            .bool => ([_][]const u8{ "bvec2", "bvec3", "bvec4" })[t.rows - 2],
            else => ([_][]const u8{ "vec2", "vec3", "vec4" })[t.rows - 2],
        };
        return @tagName(t.base);
    }
};

const Value = struct {
    type: Type,
    regs: []const u16,
    offset: ?u16 = null,
    writable: bool = false,
};

pub const Storage = enum { attribute, uniform, varying, output, block };
pub const Global = struct { name: []const u8, type: Type, reg: u16, storage: Storage, used: bool = false, location: ?u32 = null, is_flat: bool = false, is_named: bool = false };

const Function = struct { name: []const u8, result: Type, parameters: []const Parameter, body: ?usize, called: bool = false };
const Parameter = struct { name: []const u8, type: Type, in: bool, out: bool };
const Scope = std.StringHashMapUnmanaged(Value);
const Call = struct { result: Type, regs: []const u16, mask: u16 };
const Loop = struct { stop: u16, skip: u16 };

const Compiler = @This();

arena: Allocator,
lexer: Lexer,
is_fragment: bool,
tokens: []const Token = &.{},
at: usize = 0,
code: std.ArrayList(Machine.Instruction) = .empty,
next: u32 = 0,
constants: std.AutoHashMapUnmanaged(u32, u16) = .empty,
known: std.AutoHashMapUnmanaged(u16, f32) = .empty,
scopes: std.ArrayList(Scope) = .empty,
functions: std.ArrayList(Function) = .empty,
records: std.StringHashMapUnmanaged(*const Record) = .empty,
globals: std.ArrayList(Global) = .empty,
call: ?Call = null,
loop: ?Loop = null,
masks: u16 = 1,
depth: u32 = 0,
nesting: u32 = 0,
effects: u32 = 0,
default_float: bool,
discards: bool = false,
position: u16 = 0,
point_size: u16 = 0,
output: u16 = 0,
coordinates: u16 = 0,
facing: u16 = 0,
point: u16 = 0,
vertex_id: u16 = 0,
instance_id: u16 = 0,
fragment_depth: u16 = 0,
writes_depth: bool = false,
modern: bool = false,
may_be_modern: bool = false,
by_rows: bool = false,
lookups: std.ArrayList(Lookup) = .empty,

const unsized = std.math.maxInt(u32);

pub fn init(arena: Allocator, is_fragment: bool) Compiler {
    return .{ .arena = arena, .lexer = .{ .arena = arena }, .is_fragment = is_fragment, .default_float = !is_fragment };
}

fn fail(c: *Compiler, comptime format: []const u8, args: anytype) Error {
    return c.lexer.fail(c.tokens[@min(c.at, c.tokens.len - 1)].line, format, args);
}

fn peek(c: *Compiler) Token {
    return c.tokens[c.at];
}

fn is(c: *Compiler, text: []const u8) bool {
    return std.mem.eql(u8, c.tokens[c.at].text, text);
}

fn isAhead(c: *Compiler, n: usize, text: []const u8) bool {
    return c.at + n < c.tokens.len and std.mem.eql(u8, c.tokens[c.at + n].text, text);
}

fn take(c: *Compiler, text: []const u8) bool {
    if (!c.is(text)) return false;
    c.at += 1;
    return true;
}

fn expect(c: *Compiler, text: []const u8) Error!void {
    if (!c.take(text)) return c.fail("'{s}' : syntax error, expected '{s}'", .{ c.peek().text, text });
}

fn word(c: *Compiler) Error![]const u8 {
    const t = c.peek();
    if (t.kind != .word) return c.fail("'{s}' : syntax error, expected a name", .{t.text});
    c.at += 1;
    return t.text;
}

fn reserve(c: *Compiler, n: usize) Error!u16 {
    if (c.next + n > 60000) return c.fail("the shader is too complex", .{});
    const r: u16 = @intCast(c.next);
    c.next += @intCast(n);
    return r;
}

fn range(c: *Compiler, from: u16, n: usize) Error![]const u16 {
    const out = try c.arena.alloc(u16, n);
    for (out, 0..) |*r, i| r.* = @intCast(from + i);
    return out;
}

fn constant(c: *Compiler, x: f32) Error!u16 {
    const entry = try c.constants.getOrPut(c.arena, @bitCast(x));
    if (!entry.found_existing) {
        entry.value_ptr.* = try c.reserve(1);
        try c.known.put(c.arena, entry.value_ptr.*, x);
    }
    return entry.value_ptr.*;
}

fn push(c: *Compiler, i: Machine.Instruction) Error!void {
    if (c.code.items.len > 400_000) return c.fail("the shader is too complex", .{});
    try c.code.append(c.arena, i);
}

fn emit(c: *Compiler, op: Op, a: u16, b: u16, d: u16) Error!u16 {
    if (op.isPure() and op != .index) if (c.known.get(a)) |x| if (c.known.get(b)) |y| if (c.known.get(d)) |z| {
        return c.constant(Machine.compute(op, @splat(x), @splat(y), @splat(z))[0]);
    };
    const r = try c.reserve(1);
    try c.push(.{ .op = op, .dst = r, .a = a, .b = b, .c = d });
    return r;
}

fn isWhole(base: Base) bool {
    return base == .int or base == .uint;
}

fn typed(c: *const Compiler, op: Op, base: Base) Op {
    if (!c.modern or !isWhole(base)) return op;
    const u = base == .uint;
    return switch (op) {
        .add => .iadd,
        .sub => .isub,
        .mul => .imul,
        .div => if (u) .udiv else .idiv,
        .rem => if (u) .urem else .irem,
        .neg => .ineg,
        .abs => .iabs,
        .sign => .isign,
        .min => if (u) .umin else .imin,
        .max => if (u) .umax else .imax,
        .lt => if (u) .ult else .ilt,
        .le => if (u) .ule else .ile,
        .eq => .ieq,
        .ne => .ine,
        .shr => if (u) .ushr else .shr,
        else => op,
    };
}

fn whole(c: *Compiler, x: i32) Error!u16 {
    return c.constant(if (c.modern) @bitCast(x) else @floatFromInt(x));
}

fn knownWhole(c: *const Compiler, v: Value) ?i64 {
    if (!v.type.isScalar() or !isWhole(v.type.base) or v.offset != null) return null;
    const x = c.known.get(v.regs[0]) orelse return null;
    if (!c.modern) return @intFromFloat(x);
    return if (v.type.base == .uint) @as(u32, @bitCast(x)) else @as(i32, @bitCast(x));
}

fn one(c: *Compiler, op: Op, a: u16) Error!u16 {
    return c.emit(op, a, a, a);
}

fn two(c: *Compiler, op: Op, a: u16, b: u16) Error!u16 {
    return c.emit(op, a, b, b);
}

fn newMask(c: *Compiler) Error!u16 {
    if (c.masks >= Machine.max_masks) return c.fail("the shader is nested too deeply", .{});
    defer c.masks += 1;
    return c.masks;
}

fn refresh(c: *Compiler, saved: u16) Error!void {
    try c.push(.{ .op = .refresh, .dst = saved, .a = if (c.call) |x| x.mask else 0, .b = if (c.loop) |l| l.stop else 0, .c = if (c.loop) |l| l.skip else 0 });
}

fn load(c: *Compiler, v: Value) Error!Value {
    const offset = v.offset orelse return .{ .type = v.type, .regs = v.regs };
    const base = try c.reserve(v.regs.len);
    for (v.regs, 0..) |r, i| try c.push(.{ .op = .gather, .dst = @intCast(base + i), .a = r, .b = offset });
    return .{ .type = v.type, .regs = try c.range(base, v.regs.len) };
}

fn copy(c: *Compiler, v: Value) Error!Value {
    const from = try c.load(v);
    const base = try c.reserve(from.regs.len);
    for (from.regs, 0..) |r, i| try c.push(.{ .op = .mov, .dst = @intCast(base + i), .a = r });
    return .{ .type = v.type, .regs = try c.range(base, from.regs.len) };
}

fn contiguous(c: *Compiler, v: Value) Error!Value {
    const from = try c.load(v);
    for (from.regs, 0..) |r, i| {
        if (r != from.regs[0] + i) return c.copy(from);
    }
    return from;
}

fn assign(c: *Compiler, to: Value, from: Value) Error!void {
    if (!to.writable) return c.fail("'assign' : l-value required", .{});
    if (!to.type.eql(from.type)) return c.fail("'assign' : cannot convert from '{s}' to '{s}'", .{ from.type.name(), to.type.name() });
    var source = try c.load(from);
    for (source.regs) |r| if (std.mem.findScalar(u16, to.regs, r) != null) {
        source = try c.copy(source);
        break;
    };
    c.effects += 1;
    for (to.regs, source.regs) |t, s| try c.push(if (to.offset) |o| .{ .op = .scatter, .dst = t, .a = s, .b = o } else .{ .op = .store, .dst = t, .a = s });
}

fn declare(c: *Compiler, name: []const u8, v: Value) Error!void {
    if (std.mem.startsWith(u8, name, "gl_")) return c.fail("'{s}' : reserved name", .{name});
    const scope = &c.scopes.items[c.scopes.items.len - 1];
    if (scope.contains(name)) return c.fail("'{s}' : redefinition", .{name});
    try scope.put(c.arena, name, v);
}

fn pushScope(c: *Compiler) Error!void {
    try c.scopes.append(c.arena, .empty);
}

fn popScope(c: *Compiler) void {
    _ = c.scopes.pop();
}

fn lookup(c: *Compiler, name: []const u8) ?Value {
    for (c.globals.items) |*g| if (std.mem.eql(u8, g.name, name)) {
        g.used = true;
    };
    if (std.mem.eql(u8, name, "gl_FragDepth")) c.writes_depth = true;
    var i = c.scopes.items.len;
    while (i > 0) {
        i -= 1;
        if (c.scopes.items[i].get(name)) |v| return v;
    }
    return null;
}

fn builtinType(name: []const u8, modern: bool) ?Type {
    const eql = std.mem.eql;
    inline for (.{ "void", "float", "int", "bool", "sampler2D", "samplerCube" }) |n| if (eql(u8, name, n)) return .{ .base = @field(Base, n) };
    if (modern and !eql(u8, name, "record")) if (std.meta.stringToEnum(Base, name)) |base| return .{ .base = base };
    if (modern and name.len == 6 and name[4] == 'x' and std.mem.startsWith(u8, name, "mat")) {
        const cols = name[3];
        const rows = name[5];
        return if (cols >= '2' and cols <= '4' and rows >= '2' and rows <= '4') .{ .cols = cols - '0', .rows = rows - '0' } else null;
    }
    if (name.len < 4) return null;
    const digit = name[name.len - 1];
    if (digit < '2' or digit > '4') return null;
    const n = digit - '0';
    const stem = name[0 .. name.len - 1];
    if (eql(u8, stem, "vec")) return .{ .rows = n };
    if (eql(u8, stem, "ivec")) return .{ .base = .int, .rows = n };
    if (modern and eql(u8, stem, "uvec")) return .{ .base = .uint, .rows = n };
    if (eql(u8, stem, "bvec")) return .{ .base = .bool, .rows = n };
    if (eql(u8, stem, "mat")) return .{ .cols = n, .rows = n };
    return null;
}

fn typeNamed(c: *Compiler, name: []const u8) ?Type {
    if (builtinType(name, c.modern)) |t| return t;
    if (c.records.get(name)) |r| return .{ .base = .record, .record = r };
    return null;
}

fn takePrecision(c: *Compiler) bool {
    return c.take("highp") or c.take("mediump") or c.take("lowp");
}

fn isType(c: *Compiler) bool {
    const t = c.peek();
    if (t.kind != .word) return false;
    for ([_][]const u8{ "const", "highp", "mediump", "lowp", "struct" }) |n| if (std.mem.eql(u8, t.text, n)) return true;
    if (c.typeNamed(t.text) == null or c.isAhead(1, "(")) return false;
    return builtinType(t.text, c.modern) != null or c.lookup(t.text) == null;
}

fn parseType(c: *Compiler) Error!Type {
    const precise = c.takePrecision();
    if (c.take("struct")) return c.parseRecord();
    const name = try c.word();
    var t = c.typeNamed(name) orelse {
        c.at -= 1;
        return c.fail("'{s}' : syntax error, unknown type", .{name});
    };
    if (t.base == .float and !precise and !c.default_float) return c.fail("'{s}' : No precision specified for (float)", .{name});
    if (c.modern and c.take("[")) t.len = if (c.take("]")) unsized else try c.arraySize();
    return t;
}

fn arraySize(c: *Compiler) Error!u32 {
    const v = try c.load(try c.conditional());
    try c.expect("]");
    if (c.knownWhole(v)) |n| if (n >= 1 and n <= 16384) return @intCast(n);
    return c.fail("'[]' : array size must be a positive constant integer", .{});
}

fn parseRecord(c: *Compiler) Error!Type {
    const name = if (c.is("{")) "struct" else try c.word();
    try c.expect("{");
    var fields: std.ArrayList(Field) = .empty;
    while (!c.take("}")) {
        const base = try c.parseType();
        while (true) {
            var f: Field = .{ .name = try c.word(), .type = base };
            if (c.take("[")) f.type.len = try c.arraySize();
            try fields.append(c.arena, f);
            if (!c.take(",")) break;
        }
        try c.expect(";");
    }
    const r = try c.arena.create(Record);
    r.* = .{ .name = name, .fields = fields.items };
    if (!std.mem.eql(u8, name, "struct")) try c.records.put(c.arena, name, r);
    return .{ .base = .record, .record = r };
}

fn vector(c: *Compiler, t: Type, comptime n: usize, regs: [n]u16) Error!Value {
    return .{ .type = t, .regs = try c.arena.dupe(u16, &regs) };
}

fn scalar(c: *Compiler, base: Base, r: u16) Error!Value {
    return c.vector(.{ .base = base }, 1, .{r});
}

fn number(c: *Compiler, base: Base, x: f32) Error!Value {
    return c.scalar(base, if (isWhole(base)) try c.whole(@intFromFloat(x)) else try c.constant(x));
}

fn primary(c: *Compiler) Error!Value {
    const t = c.peek();
    switch (t.kind) {
        .int, .uint => {
            c.at += 1;
            const is_octal = t.text.len > 1 and t.text[0] == '0' and std.ascii.isDigit(t.text[1]);
            const n = std.fmt.parseInt(u32, t.text[if (is_octal) 1 else 0..], if (is_octal) 8 else 0) catch return c.fail("'{s}' : integer overflow", .{t.text});
            return c.scalar(if (t.kind == .uint) .uint else .int, try c.whole(@bitCast(n)));
        },
        .float => {
            c.at += 1;
            return c.number(.float, std.fmt.parseFloat(f32, t.text) catch return c.fail("'{s}' : invalid number", .{t.text}));
        },
        .symbol => {
            if (!c.take("(")) return c.fail("'{s}' : syntax error", .{t.text});
            const v = try c.expression();
            try c.expect(")");
            return .{ .type = v.type, .regs = v.regs, .offset = v.offset, .writable = v.writable };
        },
        .end => return c.fail("unexpected end of file", .{}),
        .word => {},
    }
    c.at += 1;
    if (std.mem.eql(u8, t.text, "true")) return c.number(.bool, 1);
    if (std.mem.eql(u8, t.text, "false")) return c.number(.bool, 0);
    if (c.modern and c.is("[")) if (c.typeNamed(t.text)) |kind| if (builtinType(t.text, true) != null or c.lookup(t.text) == null) return c.constructArray(kind);
    if (c.is("(")) {
        if (c.lookup(t.text) == null) if (c.typeNamed(t.text)) |kind| return c.construct(kind);
        return c.callFunction(t.text);
    }
    return c.lookup(t.text) orelse {
        c.at -= 1;
        return c.fail("'{s}' : undeclared identifier", .{t.text});
    };
}

fn arguments(c: *Compiler) Error![]const Value {
    var list: std.ArrayList(Value) = .empty;
    try c.expect("(");
    if (c.is("void") and c.isAhead(1, ")")) c.at += 1;
    if (c.take(")")) return list.items;
    while (true) {
        try list.append(c.arena, try c.assignment());
        if (!c.take(",")) break;
    }
    try c.expect(")");
    return list.items;
}

fn converted(c: *Compiler, r: u16, from: Base, to: Base) Error!u16 {
    if (c.modern and from != to and (isWhole(from) or isWhole(to))) {
        if (isWhole(from) and isWhole(to)) return r;
        if (to == .bool) return c.two(.ine, r, try c.whole(0));
        if (to == .float) return c.one(if (from == .int) .float_from_int else .float_from_uint, r);
        if (from == .bool) return c.emit(.select, r, try c.whole(1), try c.whole(0));
        return c.one(if (to == .int) .int_from_float else .uint_from_float, r);
    }
    if (from == to or (from == .int and to == .float) or from == .bool) return r;
    if (to == .int) return c.one(.trunc, r);
    return c.two(.ne, r, try c.constant(0));
}

fn constructArray(c: *Compiler, element: Type) Error!Value {
    try c.expect("[");
    var t = element;
    t.len = if (c.take("]")) unsized else try c.arraySize();
    const given = try c.arguments();
    if (t.len == unsized) t.len = @intCast(given.len);
    if (given.len != t.len or given.len == 0) return c.fail("'constructor' : array constructor needs one argument per array element", .{});
    var regs: std.ArrayList(u16) = .empty;
    for (given) |v| {
        if (!v.type.eql(element)) return c.fail("'constructor' : cannot convert from '{s}' to '{s}'", .{ v.type.name(), element.name() });
        try regs.appendSlice(c.arena, (try c.load(v)).regs);
    }
    return .{ .type = t, .regs = regs.items };
}

fn construct(c: *Compiler, t: Type) Error!Value {
    const given = try c.arguments();
    if (t.record) |r| {
        if (given.len != r.fields.len) return c.fail("'constructor' : Number of constructor parameters does not match the number of structure fields", .{});
        var regs: std.ArrayList(u16) = .empty;
        for (given, r.fields) |v, f| {
            if (!v.type.eql(f.type)) return c.fail("'constructor' : Structure constructor arguments do not match structure fields", .{});
            try regs.appendSlice(c.arena, (try c.load(v)).regs);
        }
        return .{ .type = t, .regs = regs.items };
    }
    if (t.base == .void or t.isSampler() or given.len == 0) return c.fail("'constructor' : cannot construct this type", .{});
    const n = t.size();
    const regs = try c.arena.alloc(u16, n);
    if (given.len == 1) {
        const v = try c.load(given[0]);
        if (v.type.isMatrix() and t.isMatrix()) {
            for (regs, 0..) |*r, i| {
                const col = i / t.rows;
                const row = i % t.rows;
                r.* = if (col < v.type.cols and row < v.type.rows) v.regs[col * v.type.rows + row] else try c.constant(if (col == row) 1 else 0);
            }
            return .{ .type = t, .regs = regs };
        }
        if (v.type.isScalar() and !v.type.isSampler()) {
            const x = try c.converted(v.regs[0], v.type.base, t.base);
            for (regs, 0..) |*r, i| r.* = if (t.isMatrix() and i / t.rows != i % t.rows) try c.constant(0) else x;
            return .{ .type = t, .regs = regs };
        }
    }
    var filled: usize = 0;
    for (given) |g| {
        if (filled == n) return c.fail("'constructor' : too many arguments", .{});
        const v = try c.load(g);
        if (v.type.record != null or v.type.len > 0 or v.type.isSampler() or v.type.base == .void or (t.isMatrix() and v.type.isMatrix())) return c.fail("'constructor' : cannot convert from '{s}'", .{v.type.name()});
        for (v.regs) |r| {
            if (filled == n) break;
            regs[filled] = try c.converted(r, v.type.base, t.base);
            filled += 1;
        }
    }
    if (filled < n) return c.fail("'constructor' : not enough data provided for construction", .{});
    return .{ .type = t, .regs = regs };
}

fn subscript(c: *Compiler, v: Value) Error!Value {
    const i = try c.load(try c.expression());
    try c.expect("]");
    if (!i.type.isScalar() or !isWhole(i.type.base)) return c.fail("'[]' : integer expression required", .{});
    var t = v.type;
    var count: usize = undefined;
    if (t.len > 0) {
        count = t.len;
        t.len = 0;
    } else if (t.isMatrix()) {
        count = t.cols;
        t.cols = 1;
    } else if (t.isVector()) {
        count = t.rows;
        t.rows = 1;
    } else return c.fail("'[' : left of '[' is not of type array, matrix, or vector", .{});
    const stride = t.size();
    if (c.knownWhole(i)) |k| {
        if (k < 0 or k >= count) return c.fail("'[]' : index out of range '{d}'", .{k});
        const from = @as(usize, @intCast(k)) * stride;
        return .{ .type = t, .regs = v.regs[from..][0..stride], .offset = v.offset, .writable = v.writable };
    }
    var solid = v;
    for (v.regs, 0..) |r, n| if (r != v.regs[0] + n) {
        if (v.writable) return c.fail("'[]' : cannot index a swizzle", .{});
        solid = try c.contiguous(v);
        break;
    };
    var offset = try c.reserve(1);
    const position = if (c.modern) try c.one(if (i.type.base == .uint) .float_from_uint else .float_from_int, i.regs[0]) else i.regs[0];
    try c.push(.{ .op = .index, .dst = offset, .a = position, .b = @intCast(count), .c = @intCast(stride) });
    if (solid.offset) |o| offset = try c.two(.add, offset, o);
    return .{ .type = t, .regs = solid.regs[0..stride], .offset = offset, .writable = solid.writable };
}

fn member(c: *Compiler, v: Value) Error!Value {
    const name = try c.word();
    if (c.modern and v.type.len > 0 and std.mem.eql(u8, name, "length")) {
        try c.expect("(");
        try c.expect(")");
        return c.scalar(.int, try c.whole(@intCast(v.type.len)));
    }
    if (v.type.record) |r| if (v.type.len == 0) {
        var from: usize = 0;
        for (r.fields) |f| {
            const n = f.type.size();
            if (std.mem.eql(u8, f.name, name)) return .{ .type = f.type, .regs = v.regs[from..][0..n], .offset = v.offset, .writable = v.writable };
            from += n;
        }
        return c.fail("'{s}' : no such field in structure", .{name});
    };
    if (!v.type.isVector() or name.len > 4) return c.fail("'{s}' : illegal vector field selection", .{name});
    const regs = try c.arena.alloc(u16, name.len);
    var writable = v.writable;
    const set = for ([_][]const u8{ "xyzw", "rgba", "stpq" }) |s| {
        if (std.mem.findScalar(u8, s, name[0]) != null) break s;
    } else return c.fail("'{s}' : illegal vector field selection", .{name});
    for (name, regs, 0..) |x, *r, i| {
        const k = std.mem.findScalar(u8, set, x) orelse return c.fail("'{s}' : illegal vector field selection", .{name});
        if (k >= v.type.rows) return c.fail("'{s}' : vector field selection out of range", .{name});
        r.* = v.regs[k];
        if (std.mem.findScalar(u8, name[0..i], x) != null) writable = false;
    }
    return .{ .type = .{ .base = v.type.base, .rows = @intCast(name.len) }, .regs = regs, .offset = v.offset, .writable = writable };
}

fn postfix(c: *Compiler) Error!Value {
    var v = try c.primary();
    while (true) {
        if (c.take("[")) v = try c.subscript(v) else if (c.take(".")) v = try c.member(v) else if (c.is("++") or c.is("--")) {
            const op: Op = if (c.is("++")) .add else .sub;
            c.at += 1;
            const old = try c.copy(v);
            try c.assign(v, try c.arithmetic(op, old, try c.number(v.type.base, 1)));
            v = old;
        } else return v;
    }
}

fn unary(c: *Compiler) Error!Value {
    c.nesting += 1;
    defer c.nesting -= 1;
    if (c.nesting > 200) return c.fail("the expression is nested too deeply", .{});
    if (c.is("++") or c.is("--")) {
        const op: Op = if (c.is("++")) .add else .sub;
        c.at += 1;
        const v = try c.unary();
        try c.assign(v, try c.arithmetic(op, try c.load(v), try c.number(v.type.base, 1)));
        return .{ .type = v.type, .regs = v.regs, .offset = v.offset };
    }
    if (c.take("+")) return c.load(try c.unary());
    if (c.take("-")) {
        const v = try c.load(try c.unary());
        if ((v.type.base != .float and !isWhole(v.type.base)) or v.type.len > 0) return c.fail("'-' : wrong operand type", .{});
        return c.map(.neg, v);
    }
    if (c.take("!")) {
        const v = try c.load(try c.unary());
        if (!v.type.isScalar() or v.type.base != .bool) return c.fail("'!' : wrong operand type", .{});
        return c.map(.not, v);
    }
    if (c.modern and c.take("~")) {
        const v = try c.load(try c.unary());
        if (!isWhole(v.type.base) or v.type.len > 0) return c.fail("'~' : wrong operand type", .{});
        return c.map(.bit_not, v);
    }
    return c.postfix();
}

fn map(c: *Compiler, op: Op, v: Value) Error!Value {
    const from = try c.load(v);
    const regs = try c.arena.alloc(u16, from.regs.len);
    for (regs, from.regs) |*r, x| r.* = try c.one(c.typed(op, v.type.base), x);
    return .{ .type = v.type, .regs = regs };
}

fn zip(c: *Compiler, op: Op, a: Value, b: Value) Error!Value {
    const wide = if (a.regs.len >= b.regs.len) a else b;
    const regs = try c.arena.alloc(u16, wide.regs.len);
    for (regs, 0..) |*r, i| r.* = try c.two(c.typed(op, a.type.base), a.regs[if (a.regs.len == 1) 0 else i], b.regs[if (b.regs.len == 1) 0 else i]);
    return .{ .type = wide.type, .regs = regs };
}

fn sum(c: *Compiler, terms: []const [2]u16) Error!u16 {
    var total: ?u16 = null;
    for (terms) |t| {
        const x = try c.two(.mul, t[0], t[1]);
        total = if (total) |y| try c.two(.add, y, x) else x;
    }
    return total.?;
}

fn arithmetic(c: *Compiler, op: Op, left: Value, right: Value) Error!Value {
    const a = try c.load(left);
    const b = try c.load(right);
    const x = a.type;
    const y = b.type;
    const shifts = op == .shl or op == .shr;
    const bitwise = switch (op) {
        .rem, .bit_and, .bit_or, .bit_xor, .shl, .shr => true,
        else => false,
    };
    const numeric = ((x.base == .float and !bitwise) or isWhole(x.base)) and (x.base == y.base or (shifts and isWhole(y.base))) and x.len == 0 and y.len == 0;
    const symbol = switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .rem => "%",
        .bit_and => "&",
        .bit_or => "|",
        .bit_xor => "^",
        .shl => "<<",
        .shr => ">>",
        else => "/",
    };
    if (numeric and op == .mul and (x.isMatrix() or y.isMatrix()) and !x.isScalar() and !y.isScalar()) {
        const inner = if (x.isMatrix()) x.cols else x.rows;
        if (inner != y.rows) return c.fail("'*' : wrong operand types '{s}' and '{s}'", .{ x.name(), y.name() });
        const rows: usize = if (x.isMatrix()) x.rows else 1;
        const cols: usize = if (y.isMatrix()) y.cols else 1;
        const regs = try c.arena.alloc(u16, rows * cols);
        for (0..cols) |col| for (0..rows) |row| {
            var terms: [4][2]u16 = undefined;
            for (0..inner) |k| terms[k] = .{ a.regs[if (x.isMatrix()) k * x.rows + row else k], b.regs[col * y.rows + k] };
            regs[col * rows + row] = try c.sum(terms[0..inner]);
        };
        return .{ .type = if (!x.isMatrix()) .{ .rows = @intCast(cols) } else .{ .cols = @intCast(cols), .rows = @intCast(rows) }, .regs = regs };
    }
    const fits = if (shifts) y.isScalar() or x.rows == y.rows else x.eql(y) or x.isScalar() or y.isScalar();
    if (!numeric or !fits) return c.fail("'{s}' : wrong operand types - no operation '{s}' exists that takes a left-hand operand of type '{s}' and a right operand of type '{s}' (or there is no acceptable conversion)", .{ symbol, symbol, x.name(), y.name() });
    const out = try c.zip(op, a, b);
    return if (op == .div and x.base == .int and !c.modern) c.map(.trunc, out) else out;
}

fn equal(c: *Compiler, left: Value, right: Value) Error!u16 {
    const a = try c.load(left);
    const b = try c.load(right);
    if (!a.type.eql(b.type) or (a.type.len > 0 and !c.modern) or a.type.hasSampler()) return c.fail("'==' : wrong operand types '{s}' and '{s}'", .{ a.type.name(), b.type.name() });
    var all: ?u16 = null;
    for (a.regs, b.regs, 0..) |x, y, i| {
        const same = try c.two(c.typed(.eq, a.type.leaf(i)), x, y);
        all = if (all) |z| try c.two(.both, z, same) else same;
    }
    return all.?;
}

fn condition(c: *Compiler, v: Value) Error!u16 {
    const x = try c.load(v);
    if (!x.type.isScalar() or x.type.base != .bool) return c.fail("boolean expression expected", .{});
    return x.regs[0];
}

fn guarded(c: *Compiler, reg: u16, op: Op, comptime parse: fn (*Compiler, u8) Error!Value, level: u8) Error!Value {
    const at = c.code.items.len;
    const saved = try c.newMask();
    const before = c.effects;
    const held = try c.reserve(1);
    try c.push(.{ .op = .mov, .dst = held, .a = reg });
    try c.push(.{ .op = .save, .dst = saved });
    try c.push(.{ .op = op, .a = held });
    const v = try c.load(try parse(c, level));
    if (c.effects == before) {
        for (c.code.items[at..][0..3]) |*i| i.op = .nop;
        c.masks -= 1;
        return v;
    }
    const kept = try c.copy(v);
    try c.refresh(saved);
    return kept;
}

fn parseLevel(c: *Compiler, level: u8) Error!Value {
    return c.binary(level);
}

fn parseAssignment(c: *Compiler, _: u8) Error!Value {
    return c.assignment();
}

fn binary(c: *Compiler, level: u8) Error!Value {
    if (level == 11) return c.unary();
    var v = try c.binary(level + 1);
    while (true) {
        const t = c.peek().text;
        const eql = std.mem.eql;
        switch (level) {
            0, 1, 2 => {
                if (!eql(u8, t, ([_][]const u8{ "||", "^^", "&&" })[level])) return v;
                c.at += 1;
                const a = try c.condition(v);
                if (level == 1) {
                    v = try c.scalar(.bool, try c.two(.ne, a, try c.condition(try c.binary(level + 1))));
                    continue;
                }
                const held = if (c.known.contains(a)) a else (try c.copy(try c.scalar(.bool, a))).regs[0];
                const b = try c.condition(try c.guarded(held, if (level == 0) .except else .only, parseLevel, level + 1));
                v = try c.scalar(.bool, try c.two(if (level == 0) .either else .both, held, b));
            },
            3, 4, 5 => {
                if (!c.modern or !eql(u8, t, ([_][]const u8{ "|", "^", "&" })[level - 3])) return v;
                c.at += 1;
                v = try c.arithmetic(([_]Op{ .bit_or, .bit_xor, .bit_and })[level - 3], v, try c.binary(level + 1));
            },
            6 => {
                const negated = eql(u8, t, "!=");
                if (!negated and !eql(u8, t, "==")) return v;
                c.at += 1;
                const same = try c.equal(v, try c.binary(level + 1));
                v = try c.scalar(.bool, if (negated) try c.one(.not, same) else same);
            },
            7 => {
                const less = t[0] == '<';
                if (!(less or t[0] == '>') or !(t.len == 1 or eql(u8, t[1..], "=")) or c.peek().kind != .symbol) return v;
                c.at += 1;
                const a = try c.load(v);
                const b = try c.load(try c.binary(level + 1));
                if (!a.type.isScalar() or !a.type.eql(b.type) or a.type.base == .bool or a.type.isSampler()) return c.fail("'{s}' : wrong operand types '{s}' and '{s}'", .{ t, a.type.name(), b.type.name() });
                const op = c.typed(if (t.len == 1) .lt else .le, a.type.base);
                v = try c.scalar(.bool, if (less) try c.two(op, a.regs[0], b.regs[0]) else try c.two(op, b.regs[0], a.regs[0]));
            },
            8, 9, 10 => {
                const op: Op = switch (level) {
                    8 => if (!c.modern) return v else if (eql(u8, t, "<<")) .shl else if (eql(u8, t, ">>")) .shr else return v,
                    9 => if (eql(u8, t, "+")) .add else if (eql(u8, t, "-")) .sub else return v,
                    else => if (eql(u8, t, "*")) .mul else if (eql(u8, t, "/")) .div else if (c.modern and eql(u8, t, "%")) .rem else return v,
                };
                c.at += 1;
                v = try c.arithmetic(op, v, try c.binary(level + 1));
            },
            else => unreachable,
        }
    }
}

fn conditional(c: *Compiler) Error!Value {
    const v = try c.binary(0);
    if (!c.take("?")) return v;
    const test_reg = try c.condition(v);
    const held = if (c.known.contains(test_reg)) test_reg else (try c.copy(try c.scalar(.bool, test_reg))).regs[0];
    const yes = try c.guarded(held, .only, parseAssignment, 0);
    try c.expect(":");
    const no = try c.guarded(held, .except, parseAssignment, 0);
    if (!yes.type.eql(no.type) or yes.type.len > 0) return c.fail("'?:' : mismatching ternary operator operand types '{s}' and '{s}'", .{ yes.type.name(), no.type.name() });
    const regs = try c.arena.alloc(u16, yes.regs.len);
    for (regs, yes.regs, no.regs) |*r, a, b| r.* = if (a == b) a else try c.emit(.select, held, a, b);
    return .{ .type = yes.type, .regs = regs };
}

fn assignment(c: *Compiler) Error!Value {
    const v = try c.conditional();
    const t = c.peek();
    if (t.kind != .symbol) return v;
    if (c.take("=")) {
        try c.assign(v, try c.assignment());
        return .{ .type = v.type, .regs = v.regs, .offset = v.offset };
    }
    const op: Op = if (c.is("+=")) .add else if (c.is("-=")) .sub else if (c.is("*=")) .mul else if (c.is("/=")) .div else if (!c.modern) return v else if (c.is("%=")) .rem else if (c.is("<<=")) .shl else if (c.is(">>=")) .shr else if (c.is("&=")) .bit_and else if (c.is("|=")) .bit_or else if (c.is("^=")) .bit_xor else return v;
    c.at += 1;
    const right = try c.load(try c.assignment());
    try c.assign(v, try c.arithmetic(op, v, right));
    return .{ .type = v.type, .regs = v.regs, .offset = v.offset };
}

fn expression(c: *Compiler) Error!Value {
    var v = try c.assignment();
    while (c.take(",")) v = try c.load(try c.assignment());
    return v;
}

fn callFunction(c: *Compiler, name: []const u8) Error!Value {
    const given = try c.arguments();
    var exists = false;
    for (c.functions.items) |*f| {
        if (!std.mem.eql(u8, f.name, name)) continue;
        exists = true;
        if (f.parameters.len != given.len) continue;
        for (f.parameters, given) |p, v| {
            if (!p.type.eql(v.type)) break;
        } else return c.inlined(f, given);
    }
    if (!exists) if (try c.builtin(name, given)) |v| return v;
    return c.fail("'{s}' : no matching overloaded function found", .{name});
}

fn inlined(c: *Compiler, f: *Function, given: []const Value) Error!Value {
    const body = f.body orelse return c.fail("'{s}' : function is not defined", .{f.name});
    f.called = true;
    const before = c.effects;
    if (c.depth > 64) return c.fail("'{s}' : recursive function call", .{f.name});
    c.depth += 1;
    defer c.depth -= 1;
    const name = f.name;
    const result = f.result;
    const parameters = f.parameters;
    var scope: Scope = .empty;
    const locals = try c.arena.alloc(Value, given.len);
    for (parameters, given, locals) |p, v, *l| {
        if (p.type.hasSampler()) {
            l.* = try c.load(v);
        } else {
            l.* = if (p.in) try c.copy(v) else .{ .type = p.type, .regs = try c.range(try c.reserve(p.type.size()), p.type.size()) };
            l.writable = true;
        }
        if (p.name.len > 0) try scope.put(c.arena, p.name, l.*);
    }
    const n = result.size();
    const regs = try c.range(try c.reserve(n), n);
    const saved = .{ c.at, c.scopes, c.call, c.loop };
    const mask = try c.newMask();
    const outer = try c.newMask();
    try c.push(.{ .op = .save, .dst = outer });
    try c.push(.{ .op = .ones, .dst = mask });
    c.scopes = .empty;
    try c.scopes.append(c.arena, saved[1].items[0]);
    try c.scopes.append(c.arena, scope);
    c.call = .{ .result = result, .regs = regs, .mask = mask };
    c.loop = null;
    c.at = body;
    try c.block();
    c.at, c.scopes, c.call, c.loop = saved;
    try c.refresh(outer);
    c.masks = mask;
    c.effects = before;
    for (parameters, given, locals) |p, v, l| if (p.out) {
        if (!v.writable) return c.fail("'{s}' : Constant value cannot be passed for 'out' or 'inout' parameters.", .{name});
        try c.assign(v, .{ .type = l.type, .regs = l.regs });
    };
    c.effects = before + 1;
    return .{ .type = result, .regs = regs };
}

fn dot(c: *Compiler, a: Value, b: Value) Error!u16 {
    var terms: [4][2]u16 = undefined;
    for (a.regs, b.regs, 0..) |x, y, i| terms[i] = .{ x, y };
    return c.sum(terms[0..a.regs.len]);
}

fn scaled(c: *Compiler, v: Value, by: u16) Error!Value {
    return c.zip(.mul, v, try c.scalar(.float, by));
}

fn builtin(c: *Compiler, name: []const u8, raw: []const Value) Error!?Value {
    const eql = std.mem.eql;
    const args = try c.arena.alloc(Value, raw.len);
    for (args, raw) |*a, v| {
        a.* = try c.load(v);
        if (v.type.len > 0 or v.type.record != null or v.type.base == .void) return null;
    }
    if (c.modern) {
        if (std.mem.startsWith(u8, name, "texture") or std.mem.startsWith(u8, name, "texelFetch")) return c.lookupModern(name, args);
        if (args.len > 0) if (try c.modernBuiltin(name, raw, args)) |v| return v;
    } else if (std.mem.startsWith(u8, name, "texture")) return c.lookupTexture(name, args);
    if (args.len == 0) return null;
    const a = args[0];
    const same = for (args) |x| {
        if (!x.type.eql(a.type)) break false;
    } else true;
    const is_float = for (args) |x| {
        if (x.type.base != .float) break false;
    } else true;
    const is_generic = is_float and !a.type.isMatrix();
    const boolean: Type = .{ .base = .bool, .rows = a.type.rows };

    if (args.len == 1) {
        if (is_generic) {
            const unaries = [_]struct { []const u8, Op }{
                .{ "abs", .abs }, .{ "sign", .sign }, .{ "floor", .floor }, .{ "ceil", .ceil }, .{ "fract", .fract }, .{ "sqrt", .sqrt }, .{ "inversesqrt", .inversesqrt }, .{ "exp", .exp }, .{ "log", .log }, .{ "exp2", .exp2 }, .{ "log2", .log2 }, .{ "sin", .sin }, .{ "cos", .cos }, .{ "tan", .tan }, .{ "asin", .asin }, .{ "acos", .acos }, .{ "atan", .atan },
            };
            for (unaries) |u| if (eql(u8, name, u[0])) return try c.map(u[1], a);
            if (eql(u8, name, "radians")) return try c.scaled(a, try c.constant(std.math.pi / 180.0));
            if (eql(u8, name, "degrees")) return try c.scaled(a, try c.constant(180.0 / std.math.pi));
            if (eql(u8, name, "length")) return try c.scalar(.float, if (a.regs.len == 1) try c.one(.abs, a.regs[0]) else try c.one(.sqrt, try c.dot(a, a)));
            if (eql(u8, name, "normalize")) return if (a.regs.len == 1) try c.map(.sign, a) else try c.scaled(a, try c.one(.inversesqrt, try c.dot(a, a)));
            if (c.is_fragment) {
                if (eql(u8, name, "dFdx")) return try c.map(.dfdx, a);
                if (eql(u8, name, "dFdy")) return try c.map(.dfdy, a);
                if (eql(u8, name, "fwidth")) return try c.zip(.add, try c.map(.abs, try c.map(.dfdx, a)), try c.map(.abs, try c.map(.dfdy, a)));
            }
        }
        if (a.type.base == .bool and a.type.isVector()) {
            if (eql(u8, name, "not")) return try c.map(.not, a);
            const op: Op = if (eql(u8, name, "any")) .either else if (eql(u8, name, "all")) .both else return null;
            var r = a.regs[0];
            for (a.regs[1..]) |x| r = try c.two(op, r, x);
            return try c.scalar(.bool, r);
        }
        return null;
    }
    const b = args[1];
    const fits = is_generic and (same or b.type.isScalar());
    if (args.len == 2) {
        if (is_generic and same) {
            if (eql(u8, name, "pow")) return try c.zip(.pow, a, b);
            if (eql(u8, name, "atan")) return try c.zip(.atan2, a, b);
            if (eql(u8, name, "dot")) return try c.scalar(.float, try c.dot(a, b));
            if (eql(u8, name, "distance")) {
                const d = try c.zip(.sub, a, b);
                return try c.scalar(.float, try c.one(.sqrt, try c.dot(d, d)));
            }
            if (eql(u8, name, "reflect")) {
                const k = try c.two(.mul, try c.constant(2), try c.dot(b, a));
                return try c.zip(.sub, a, try c.scaled(b, k));
            }
            if (eql(u8, name, "cross") and a.type.rows == 3) {
                var out: [3]u16 = undefined;
                for (&out, 0..) |*r, i| {
                    const j = (i + 1) % 3;
                    const k = (i + 2) % 3;
                    r.* = try c.two(.sub, try c.two(.mul, a.regs[j], b.regs[k]), try c.two(.mul, a.regs[k], b.regs[j]));
                }
                return try c.vector(a.type, 3, out);
            }
        }
        if (fits) {
            if (eql(u8, name, "min")) return try c.zip(.min, a, b);
            if (eql(u8, name, "max")) return try c.zip(.max, a, b);
            if (eql(u8, name, "mod")) return try c.zip(.mod, a, b);
        }
        if (eql(u8, name, "step") and is_float and !b.type.isMatrix() and (same or a.type.isScalar())) {
            const out = try c.zip(.le, a, b);
            return .{ .type = b.type, .regs = out.regs };
        }
        if (eql(u8, name, "matrixCompMult") and same and a.type.isMatrix()) return try c.zip(.mul, a, b);
        if (same and a.type.isVector()) {
            const compares = [_]struct { []const u8, Op, bool }{ .{ "lessThan", .lt, false }, .{ "lessThanEqual", .le, false }, .{ "greaterThan", .lt, true }, .{ "greaterThanEqual", .le, true }, .{ "equal", .eq, false }, .{ "notEqual", .ne, false } };
            for (compares, 0..) |x, i| if (eql(u8, name, x[0]) and (a.type.base != .bool or i >= 4)) {
                const out = if (x[2]) try c.zip(x[1], b, a) else try c.zip(x[1], a, b);
                return .{ .type = boolean, .regs = out.regs };
            };
        }
        return null;
    }
    if (args.len != 3) return null;
    const d = args[2];
    if (eql(u8, name, "clamp") and is_generic and b.type.eql(d.type) and (same or b.type.isScalar())) return try c.zip(.min, try c.zip(.max, a, b), d);
    if (eql(u8, name, "mix") and is_generic and a.type.eql(b.type) and (same or d.type.isScalar())) return try c.zip(.add, a, try c.zip(.mul, try c.zip(.sub, b, a), d));
    if (eql(u8, name, "smoothstep") and is_float and !d.type.isMatrix() and a.type.eql(b.type) and (same or a.type.isScalar())) {
        const span = try c.zip(.sub, b, a);
        const t = try c.zip(.min, try c.zip(.max, try c.zip(.div, try c.zip(.sub, d, a), span), try c.number(.float, 0)), try c.number(.float, 1));
        const slope = try c.zip(.sub, try c.number(.float, 3), try c.zip(.mul, try c.number(.float, 2), t));
        return try c.zip(.mul, try c.zip(.mul, t, t), slope);
    }
    if (eql(u8, name, "faceforward") and is_generic and same) {
        const less = try c.two(.lt, try c.dot(d, b), try c.constant(0));
        const regs = try c.arena.alloc(u16, a.regs.len);
        for (regs, a.regs) |*r, x| r.* = try c.emit(.select, less, x, try c.one(.neg, x));
        return .{ .type = a.type, .regs = regs };
    }
    if (eql(u8, name, "refract") and is_generic and a.type.eql(b.type) and d.type.isScalar()) {
        const eta = d.regs[0];
        const facing = try c.dot(b, a);
        const unit = try c.constant(1);
        const k = try c.two(.sub, unit, try c.two(.mul, try c.two(.mul, eta, eta), try c.two(.sub, unit, try c.two(.mul, facing, facing))));
        const zero = try c.constant(0);
        const by = try c.two(.add, try c.two(.mul, eta, facing), try c.one(.sqrt, try c.two(.max, k, zero)));
        const bent = try c.zip(.sub, try c.scaled(a, eta), try c.scaled(b, by));
        const lost = try c.two(.lt, k, zero);
        const regs = try c.arena.alloc(u16, a.regs.len);
        for (regs, bent.regs) |*r, x| r.* = try c.emit(.select, lost, zero, x);
        return .{ .type = a.type, .regs = regs };
    }
    return null;
}

fn lookupTexture(c: *Compiler, name: []const u8, args: []const Value) Error!?Value {
    const eql = std.mem.eql;
    var stem = name;
    if (std.mem.endsWith(u8, stem, "EXT")) stem = stem[0 .. stem.len - 3];
    const exact = std.mem.endsWith(u8, stem, "Lod");
    if (exact) stem = stem[0 .. stem.len - 3];
    const is_cube = eql(u8, stem, "textureCube");
    const divides = eql(u8, stem, "texture2DProj");
    if (!is_cube and !divides and !eql(u8, stem, "texture2D")) return null;
    if (args.len < 2 or args.len > 3 or (exact and args.len != 3)) return null;
    if (args[0].type.base != (if (is_cube) Base.samplerCube else .sampler2D) or args[1].type.base != .float) return null;
    const rows = args[1].type.rows;
    if (is_cube and rows != 3 or divides and rows < 3 or !is_cube and !divides and rows != 2) return null;
    if (args.len == 3 and !(args[2].type.isScalar() and args[2].type.base == .float)) return null;
    var from = args[1];
    if (divides) from = try c.zip(.div, .{ .type = .{ .rows = 2 }, .regs = from.regs[0..2] }, try c.scalar(.float, from.regs[rows - 1]));
    const zero = try c.constant(0);
    const level = if (args.len == 3 and (exact or c.is_fragment)) args[2].regs[0] else zero;
    return try c.look(args[0], .float, .{
        .shape = if (is_cube) .cube else .flat,
        .method = if (exact or !c.is_fragment) .exact else .bias,
        .coordinates = .{ from.regs[0], from.regs[1], if (is_cube) from.regs[2] else zero },
        .level = level,
    });
}

fn look(c: *Compiler, sampler: Value, base: Base, l: Lookup) Error!Value {
    const out = try c.reserve(4);
    try c.push(.{ .op = .lookup, .dst = out, .b = sampler.regs[0], .target = @intCast(c.lookups.items.len) });
    try c.lookups.append(c.arena, l);
    if (l.reference != null) return c.scalar(.float, out);
    return .{ .type = .{ .base = base, .rows = 4 }, .regs = try c.range(out, 4) };
}

fn lookupModern(c: *Compiler, name: []const u8, args: []const Value) Error!?Value {
    if (args.len < 2 or !args[0].type.isSampler()) return null;
    const kind = @tagName(args[0].type.base);
    const base: Base = if (kind[0] == 'i') .int else if (kind[0] == 'u') .uint else .float;
    const stem = if (base == .float) kind else kind[1..];
    const is_shadow = std.mem.endsWith(u8, stem, "Shadow");
    const shape: @FieldType(Lookup, "shape") = if (std.mem.startsWith(u8, stem, "sampler2DArray")) .layers else if (std.mem.startsWith(u8, stem, "sampler2D")) .flat else if (std.mem.startsWith(u8, stem, "samplerCube")) .cube else .volume;
    if (std.mem.eql(u8, name, "textureSize")) {
        if (args.len != 2 or !args[1].type.isScalar() or !isWhole(args[1].type.base)) return null;
        const out = try c.reserve(3);
        try c.push(.{ .op = .extent, .dst = out, .a = args[1].regs[0], .b = args[0].regs[0] });
        const n: usize = if (shape == .flat or shape == .cube) 2 else 3;
        return .{ .type = .{ .base = .int, .rows = @intCast(n) }, .regs = try c.range(out, n) };
    }
    const fetches = std.mem.startsWith(u8, name, "texelFetch");
    var rest = name[if (fetches) "texelFetch".len else "texture".len..];
    var divides = false;
    var exact = false;
    var sloped = false;
    var moved = false;
    for ([_][]const u8{ "Proj", "Lod", "Grad", "Offset" }, [_]*bool{ &divides, &exact, &sloped, &moved }) |part, flag| if (std.mem.startsWith(u8, rest, part)) {
        flag.* = true;
        rest = rest[part.len..];
    };
    if (rest.len > 0 or (fetches and (divides or exact or sloped or is_shadow or shape == .cube)) or (divides and (shape == .cube or shape == .layers)) or (moved and shape == .cube)) return null;
    const p = args[1];
    if (p.type.base != (if (fetches) Base.int else .float) or p.type.isMatrix()) return null;
    const dims: usize = if (shape == .flat) 2 else 3;
    var rows = dims + @intFromBool(is_shadow);
    if (is_shadow and shape == .flat and divides) rows = 4 else if (divides) rows = if (shape == .flat and p.type.rows == 4) 4 else dims + 1;
    if (p.type.rows != rows) return null;
    const zero = try c.constant(0);
    var from = p;
    if (divides) from = try c.zip(.div, .{ .type = .{ .rows = @intCast(rows - 1) }, .regs = p.regs[0 .. rows - 1] }, try c.scalar(.float, p.regs[rows - 1]));
    var l: Lookup = .{
        .shape = shape,
        .method = if (fetches) .fetch else if (sloped) .gradient else if (exact or !c.is_fragment) .exact else .bias,
        .is_whole = base != .float,
        .coordinates = .{ from.regs[0], from.regs[1], if (dims == 3) from.regs[2] else zero },
        .level = zero,
    };
    if (is_shadow) l.reference = from.regs[if (divides) 2 else dims];
    var i: usize = 2;
    if (fetches or exact) {
        if (args.len <= i or !args[i].type.isScalar() or args[i].type.base != (if (fetches) Base.int else .float)) return null;
        l.level = args[i].regs[0];
        i += 1;
    }
    const across: usize = if (shape == .flat or shape == .layers) 2 else 3;
    if (sloped) {
        if (args.len < i + 2) return null;
        for (&l.gradients, args[i..][0..2]) |*g, v| {
            if (v.type.base != .float or v.type.rows != across or v.type.isMatrix()) return null;
            g.* = .{ v.regs[0], v.regs[1], if (across == 3) v.regs[2] else zero };
        }
        i += 2;
    }
    if (moved) {
        if (args.len <= i or args[i].type.base != .int or args[i].type.rows != across) return null;
        for (args[i].regs, l.offset[0..across]) |r, *o| {
            o.* = @bitCast(c.known.get(r) orelse return c.fail("'{s}' : texture offset must be a constant expression", .{name}));
            if (o.* < -8 or o.* > 7) return c.fail("'{s}' : texture offset is out of range", .{name});
        }
        i += 1;
    }
    if (args.len == i + 1 and !fetches and !exact and !sloped and c.is_fragment and args[i].type.isScalar() and args[i].type.base == .float) {
        l.level = args[i].regs[0];
        i += 1;
    }
    if (args.len != i) return null;
    return try c.look(args[0], base, l);
}

fn minor(c: *Compiler, m: []const u16, n: usize, rows: []const usize, cols: []const usize) Error!u16 {
    if (rows.len == 1) return m[cols[0] * n + rows[0]];
    var total: ?u16 = null;
    for (cols, 0..) |col, i| {
        var others: [3]usize = undefined;
        var k: usize = 0;
        for (cols) |x| if (x != col) {
            others[k] = x;
            k += 1;
        };
        const x = try c.two(.mul, m[col * n + rows[0]], try c.minor(m, n, rows[1..], others[0..k]));
        total = if (total) |y| try c.two(if (i % 2 == 0) .add else .sub, y, x) else x;
    }
    return total.?;
}

fn packed_(c: *Compiler, v: Value, scale: f32, low: f32) Error!Value {
    var halves: [2]u16 = undefined;
    for (&halves, v.regs) |*h, r| {
        const x = try c.two(.min, try c.two(.max, r, try c.constant(low)), try c.constant(1));
        h.* = try c.one(.int_from_float, try c.one(.round, try c.two(.mul, x, try c.constant(scale))));
    }
    return c.joined(halves);
}

fn joined(c: *Compiler, halves: [2]u16) Error!Value {
    const low = try c.two(.bit_and, halves[0], try c.whole(0xFFFF));
    return c.scalar(.uint, try c.two(.bit_or, low, try c.two(.shl, halves[1], try c.whole(16))));
}

fn modernBuiltin(c: *Compiler, name: []const u8, raw: []const Value, args: []const Value) Error!?Value {
    const eql = std.mem.eql;
    const a = args[0];
    const t = a.type;
    const boolean: Type = .{ .base = .bool, .rows = t.rows };
    const is_float = t.base == .float and !t.isMatrix();
    if (args.len == 1) {
        if (is_float) {
            const unaries = [_]struct { []const u8, Op }{ .{ "trunc", .trunc }, .{ "round", .round }, .{ "roundEven", .round_even }, .{ "sinh", .sinh }, .{ "cosh", .cosh }, .{ "tanh", .tanh }, .{ "asinh", .asinh }, .{ "acosh", .acosh }, .{ "atanh", .atanh } };
            for (unaries) |u| if (eql(u8, name, u[0])) return try c.map(u[1], a);
            if (eql(u8, name, "isnan")) return .{ .type = boolean, .regs = (try c.zip(.ne, a, a)).regs };
            if (eql(u8, name, "isinf")) return .{ .type = boolean, .regs = (try c.zip(.eq, try c.map(.abs, a), try c.number(.float, std.math.inf(f32)))).regs };
            if (eql(u8, name, "floatBitsToInt")) return .{ .type = .{ .base = .int, .rows = t.rows }, .regs = a.regs };
            if (eql(u8, name, "floatBitsToUint")) return .{ .type = .{ .base = .uint, .rows = t.rows }, .regs = a.regs };
            if (t.rows == 2) {
                if (eql(u8, name, "packSnorm2x16")) return try c.packed_(a, 32767, -1);
                if (eql(u8, name, "packUnorm2x16")) return try c.packed_(a, 65535, 0);
                if (eql(u8, name, "packHalf2x16")) return try c.joined(.{ try c.one(.to_half, a.regs[0]), try c.one(.to_half, a.regs[1]) });
            }
        }
        if (isWhole(t.base)) {
            if (eql(u8, name, if (t.base == .int) "intBitsToFloat" else "uintBitsToFloat")) return .{ .type = .{ .rows = t.rows }, .regs = a.regs };
            if (t.base == .int and eql(u8, name, "abs")) return try c.map(.abs, a);
            if (t.base == .int and eql(u8, name, "sign")) return try c.map(.sign, a);
            if (t.base == .uint and t.isScalar() and std.mem.startsWith(u8, name, "unpack")) {
                const sixteen = try c.whole(16);
                var out: [2]u16 = undefined;
                const signed = eql(u8, name, "unpackSnorm2x16");
                for (&out, 0..) |*o, i| {
                    const raised = if (i == 0) try c.two(.shl, a.regs[0], sixteen) else a.regs[0];
                    const part = try c.two(if (signed) .shr else .ushr, raised, sixteen);
                    o.* = if (eql(u8, name, "unpackHalf2x16")) try c.one(.from_half, part) else if (signed) try c.two(.max, try c.two(.div, try c.one(.float_from_int, part), try c.constant(32767)), try c.constant(-1)) else if (eql(u8, name, "unpackUnorm2x16")) try c.two(.div, try c.one(.float_from_int, part), try c.constant(65535)) else return null;
                }
                return try c.vector(.{ .rows = 2 }, 2, out);
            }
        }
        if (t.isMatrix()) {
            if (eql(u8, name, "transpose")) {
                const regs = try c.arena.alloc(u16, a.regs.len);
                for (regs, 0..) |*r, i| r.* = a.regs[i % t.cols * t.rows + i / t.cols];
                return .{ .type = .{ .cols = t.rows, .rows = t.cols }, .regs = regs };
            }
            if (t.cols != t.rows) return null;
            const n: usize = t.cols;
            const all = [_]usize{ 0, 1, 2, 3 };
            if (eql(u8, name, "determinant")) return try c.scalar(.float, try c.minor(a.regs, n, all[0..n], all[0..n]));
            if (eql(u8, name, "inverse")) {
                const regs = try c.arena.alloc(u16, n * n);
                for (regs, 0..) |*r, i| {
                    var rows: [3]usize = undefined;
                    var cols: [3]usize = undefined;
                    var p: usize = 0;
                    var q: usize = 0;
                    for (0..n) |k| {
                        if (k != i / n) {
                            rows[p] = k;
                            p += 1;
                        }
                        if (k != i % n) {
                            cols[q] = k;
                            q += 1;
                        }
                    }
                    r.* = try c.minor(a.regs, n, rows[0..p], cols[0..q]);
                    if ((i / n + i % n) % 2 == 1) r.* = try c.one(.neg, r.*);
                }
                var terms: [4][2]u16 = undefined;
                for (0..n) |k| terms[k] = .{ a.regs[k * n], regs[k] };
                const by = try c.two(.div, try c.constant(1), try c.sum(terms[0..n]));
                return try c.scaled(.{ .type = t, .regs = regs }, by);
            }
        }
        return null;
    }
    const b = args[1];
    if (args.len == 2) {
        if (eql(u8, name, "modf") and is_float and t.eql(b.type)) {
            const n = try c.map(.trunc, a);
            try c.assign(raw[1], n);
            return try c.zip(.sub, a, n);
        }
        if (isWhole(t.base) and t.base == b.type.base and (t.eql(b.type) or b.type.isScalar())) {
            if (eql(u8, name, "min")) return try c.zip(.min, a, b);
            if (eql(u8, name, "max")) return try c.zip(.max, a, b);
        }
        if (eql(u8, name, "outerProduct") and t.isVector() and is_float and b.type.isVector() and b.type.base == .float) {
            const regs = try c.arena.alloc(u16, a.regs.len * b.regs.len);
            for (regs, 0..) |*r, i| r.* = try c.two(.mul, a.regs[i % t.rows], b.regs[i / t.rows]);
            return .{ .type = .{ .cols = b.type.rows, .rows = t.rows }, .regs = regs };
        }
        return null;
    }
    if (args.len != 3) return null;
    const d = args[2];
    if (eql(u8, name, "clamp") and isWhole(t.base) and t.base == b.type.base and b.type.eql(d.type) and (t.eql(b.type) or b.type.isScalar())) return try c.zip(.min, try c.zip(.max, a, b), d);
    if (eql(u8, name, "mix") and t.eql(b.type) and !t.isMatrix() and d.type.base == .bool and d.type.rows == t.rows) {
        const regs = try c.arena.alloc(u16, a.regs.len);
        for (regs, a.regs, b.regs, d.regs) |*r, x, y, k| r.* = try c.emit(.select, k, y, x);
        return .{ .type = t, .regs = regs };
    }
    return null;
}

fn block(c: *Compiler) Error!void {
    try c.expect("{");
    while (!c.take("}")) try c.statement();
}

fn scoped(c: *Compiler) Error!void {
    try c.pushScope();
    defer c.popScope();
    try c.statement();
}

fn declaration(c: *Compiler) Error!void {
    const is_const = c.take("const");
    const base = try c.parseType();
    if (c.take(";")) return;
    while (true) {
        const name = try c.word();
        var t = base;
        if (c.take("[")) {
            if (t.len > 0) return c.fail("'{s}' : arrays of arrays are not supported", .{name});
            t.len = if (c.modern and c.take("]")) unsized else try c.arraySize();
        }
        if (t.base == .void or t.hasSampler()) return c.fail("'{s}' : illegal use of type '{s}'", .{ name, t.name() });
        if (c.take("=")) {
            const v = try c.load(try c.assignment());
            if (t.len == unsized) t.len = v.type.len;
            if (!v.type.eql(t) or (t.len > 0 and !c.modern)) return c.fail("'=' : cannot convert from '{s}' to '{s}'", .{ v.type.name(), t.name() });
            if (is_const) {
                const is_known = for (v.regs) |r| {
                    if (!c.known.contains(r)) break false;
                } else true;
                if (is_known and t.len > 0) {
                    const from = try c.reserve(v.regs.len);
                    for (v.regs, 0..) |r, i| try c.known.put(c.arena, @intCast(from + i), c.known.get(r).?);
                    try c.declare(name, .{ .type = t, .regs = try c.range(from, v.regs.len) });
                } else try c.declare(name, if (is_known) v else try c.copy(v));
            } else {
                var local = try c.copy(v);
                local.writable = true;
                try c.declare(name, local);
            }
        } else {
            if (is_const) return c.fail("'{s}' : variables with qualifier 'const' must be initialized", .{name});
            if (t.len == unsized) return c.fail("'{s}' : implicitly sized arrays must be initialized", .{name});
            const n = t.size();
            const local: Value = .{ .type = t, .regs = try c.range(try c.reserve(n), n), .writable = true };
            if (c.scopes.items.len > 1) for (local.regs) |r| try c.push(.{ .op = .mov, .dst = r, .a = try c.constant(0) });
            try c.declare(name, local);
        }
        if (!c.take(",")) break;
    }
    try c.expect(";");
}

fn choose(c: *Compiler) Error!void {
    try c.expect("(");
    const selector = try c.copy(try c.load(try c.expression()));
    if (!selector.type.isScalar() or !isWhole(selector.type.base)) return c.fail("'switch' : integer expression required", .{});
    try c.expect(")");
    if (!c.is("{")) return c.fail("'switch' : statement list expected", .{});
    try c.pushScope();
    defer c.popScope();
    const start = c.at;
    var labels: std.ArrayList(u16) = .empty;
    var other = try c.constant(0);
    var depth: usize = 0;
    while (true) : (c.at += 1) {
        if (c.peek().kind == .end) return c.fail("unexpected end of file", .{});
        if (c.is("{")) depth += 1;
        if (c.is("}")) depth -= 1;
        if (depth == 0) break;
        if (depth != 1 or !c.is("case")) continue;
        c.at += 1;
        const label = try c.load(try c.expression());
        if (c.knownWhole(label) == null or label.type.base != selector.type.base) return c.fail("'case' : constant integer expression of the same type required", .{});
        if (!c.is(":")) return c.fail("'case' : expected ':'", .{});
        const same = try c.two(.ieq, selector.regs[0], label.regs[0]);
        try labels.append(c.arena, same);
        other = try c.two(.either, other, same);
    }
    other = try c.one(.not, other);
    c.at = start + 1;
    const mark = c.masks;
    defer c.masks = mark;
    const outer = c.loop;
    const saved = try c.newMask();
    const stop = try c.newMask();
    try c.push(.{ .op = .save, .dst = saved });
    try c.push(.{ .op = .ones, .dst = stop });
    const on = try c.reserve(1);
    try c.push(.{ .op = .mov, .dst = on, .a = try c.constant(0) });
    c.loop = .{ .stop = stop, .skip = if (outer) |l| l.skip else 0 };
    var next: usize = 0;
    while (!c.take("}")) {
        const is_default = c.take("default");
        if (is_default or c.take("case")) {
            const same = if (is_default) other else blk: {
                _ = try c.expression();
                next += 1;
                break :blk labels.items[next - 1];
            };
            try c.expect(":");
            try c.push(.{ .op = .either, .dst = on, .a = on, .b = same });
            try c.refresh(saved);
            try c.push(.{ .op = .only, .a = on });
            continue;
        }
        if (next == 0 and c.code.items[c.code.items.len - 1].op == .mov) return c.fail("'switch' : statement before the first label", .{});
        try c.statement();
    }
    c.loop = outer;
    try c.refresh(saved);
}

fn statement(c: *Compiler) Error!void {
    c.nesting += 1;
    defer c.nesting -= 1;
    if (c.nesting > 200) return c.fail("statements are nested too deeply", .{});
    if (c.take(";")) return;
    if (c.is("{")) {
        try c.pushScope();
        defer c.popScope();
        return c.block();
    }
    if (c.take("precision")) return c.precision();
    if (c.isType()) return c.declaration();
    if (c.take("if")) return c.branch();
    if (c.modern and c.take("switch")) return c.choose();
    if (c.is("for") or c.is("while") or c.is("do")) return c.repeat();
    if (c.take("return")) {
        const call = c.call.?;
        if (!c.is(";")) {
            const v = try c.load(try c.expression());
            if (call.result.base == .void or !v.type.eql(call.result)) return c.fail("'return' : function return is not matching type", .{});
            for (call.regs, v.regs) |r, x| try c.push(.{ .op = .store, .dst = r, .a = x });
        } else if (call.result.base != .void) return c.fail("'return' : non-void function must return a value", .{});
        c.effects += 1;
        try c.push(.{ .op = .leave, .dst = call.mask });
        return c.expect(";");
    }
    if (c.is("break") or c.is("continue")) {
        const l = c.loop orelse return c.fail("'{s}' : statement only allowed in loops", .{c.peek().text});
        if (l.skip == 0 and !c.is("break")) return c.fail("'continue' : statement only allowed in loops", .{});
        try c.push(.{ .op = .leave, .dst = if (c.is("break")) l.stop else l.skip });
        c.at += 1;
        c.effects += 1;
        return c.expect(";");
    }
    if (c.take("discard")) {
        if (!c.is_fragment) return c.fail("'discard' : supported in fragment shaders only", .{});
        c.discards = true;
        c.effects += 1;
        try c.push(.{ .op = .discard });
        return c.expect(";");
    }
    _ = try c.expression();
    try c.expect(";");
}

fn patch(c: *Compiler, at: usize) void {
    c.code.items[at].target = @intCast(c.code.items.len);
}

fn branch(c: *Compiler) Error!void {
    try c.expect("(");
    const reg = (try c.copy(try c.scalar(.bool, try c.condition(try c.expression())))).regs[0];
    try c.expect(")");
    const mark = c.masks;
    defer c.masks = mark;
    const saved = try c.newMask();
    try c.push(.{ .op = .save, .dst = saved });
    try c.push(.{ .op = .only, .a = reg });
    var at = c.code.items.len;
    try c.push(.{ .op = .jump_if_none });
    try c.scoped();
    c.patch(at);
    try c.refresh(saved);
    if (!c.take("else")) return;
    try c.push(.{ .op = .except, .a = reg });
    at = c.code.items.len;
    try c.push(.{ .op = .jump_if_none });
    try c.scoped();
    c.patch(at);
    try c.refresh(saved);
}

fn check(c: *Compiler, stop: u16) Error!usize {
    const reg = (try c.copy(try c.scalar(.bool, try c.condition(try c.expression())))).regs[0];
    const saved = try c.newMask();
    try c.push(.{ .op = .save, .dst = saved });
    try c.push(.{ .op = .except, .a = reg });
    try c.push(.{ .op = .leave, .dst = stop });
    try c.push(.{ .op = .refresh, .dst = saved, .b = stop });
    const at = c.code.items.len;
    try c.push(.{ .op = .jump_if_none });
    return at;
}

fn repeat(c: *Compiler) Error!void {
    const kind = c.peek().text;
    c.at += 1;
    try c.pushScope();
    defer c.popScope();
    const mark = c.masks;
    defer c.masks = mark;
    const outer = c.loop;
    const saved = try c.newMask();
    const l: Loop = .{ .stop = try c.newMask(), .skip = try c.newMask() };
    var update: ?usize = null;
    var after: usize = undefined;
    const is_for = kind[0] == 'f';
    const is_do = kind[0] == 'd';
    if (is_for) {
        try c.expect("(");
        if (c.isType()) try c.declaration() else if (!c.take(";")) {
            _ = try c.expression();
            try c.expect(";");
        }
    }
    try c.push(.{ .op = .save, .dst = saved });
    try c.push(.{ .op = .ones, .dst = l.stop });
    try c.push(.{ .op = .ones, .dst = l.skip });
    const top = c.code.items.len;
    c.loop = l;
    var exit: ?usize = null;
    if (!is_do) {
        if (!is_for) try c.expect("(");
        if (is_for and c.take(";")) {} else {
            exit = try c.check(l.stop);
            try c.expect(if (is_for) ";" else ")");
        }
        if (is_for) {
            if (!c.is(")")) update = c.at;
            var depth: usize = 1;
            while (depth > 0) : (c.at += 1) {
                if (c.is("(")) depth += 1;
                if (c.is(")")) depth -= 1;
                if (c.peek().kind == .end) return c.fail("unexpected end of file", .{});
            }
        }
    }
    try c.scoped();
    after = c.at;
    try c.push(.{ .op = .ones, .dst = l.skip });
    try c.refresh(saved);
    if (update) |u| {
        c.at = u;
        _ = try c.expression();
        try c.expect(")");
        c.at = after;
    }
    if (is_do) {
        try c.expect("while");
        try c.expect("(");
        exit = try c.check(l.stop);
        try c.expect(")");
        try c.expect(";");
    }
    const leave = c.code.items.len;
    try c.push(.{ .op = .jump_if_none });
    try c.push(.{ .op = .jump, .target = @intCast(top) });
    c.patch(leave);
    if (exit) |e| c.patch(e);
    c.loop = outer;
    try c.refresh(saved);
}

fn precision(c: *Compiler) Error!void {
    if (!c.takePrecision()) return c.fail("'{s}' : illegal precision qualifier", .{c.peek().text});
    const t = try c.word();
    if (std.mem.eql(u8, t, "float")) c.default_float = true;
    try c.expect(";");
}

fn skipBody(c: *Compiler) Error!void {
    var depth: usize = 0;
    while (true) {
        if (c.peek().kind == .end) return c.fail("unexpected end of file", .{});
        if (c.is("{")) depth += 1;
        if (c.is("}")) depth -= 1;
        c.at += 1;
        if (depth == 0) return;
    }
}

fn function(c: *Compiler, result: Type, name: []const u8) Error!void {
    var parameters: std.ArrayList(Parameter) = .empty;
    try c.expect("(");
    if (c.is("void") and c.isAhead(1, ")")) c.at += 1;
    while (!c.take(")")) {
        if (parameters.items.len > 0) try c.expect(",");
        const is_const = c.take("const");
        const in_out = c.take("inout");
        const out = !in_out and c.take("out");
        if (!in_out and !out) _ = c.take("in");
        if (is_const and (in_out or out)) return c.fail("'const' : qualifier not allowed with 'out'", .{});
        var p: Parameter = .{ .name = "", .type = try c.parseType(), .in = !out, .out = in_out or out };
        if (c.peek().kind == .word) p.name = try c.word();
        if (c.take("[")) p.type.len = try c.arraySize();
        try parameters.append(c.arena, p);
    }
    const body: ?usize = if (c.take(";")) null else c.at;
    if (body != null) try c.skipBody();
    for (c.functions.items) |*f| {
        if (!std.mem.eql(u8, f.name, name) or f.parameters.len != parameters.items.len) continue;
        for (f.parameters, parameters.items) |a, b| {
            if (!a.type.eql(b.type)) break;
        } else {
            if (!f.result.eql(result)) return c.fail("'{s}' : overloaded functions must have the same return type", .{name});
            if (body == null) return;
            if (f.body != null) return c.fail("'{s}' : function already has a body", .{name});
            f.body = body;
            f.parameters = parameters.items;
            return;
        }
    }
    try c.functions.append(c.arena, .{ .name = name, .result = result, .parameters = parameters.items, .body = body });
}

fn special(c: *Compiler, name: []const u8, t: Type, writable: bool) Error!u16 {
    const r = try c.reserve(t.size());
    try c.scopes.items[0].put(c.arena, name, .{ .type = t, .regs = try c.range(r, t.size()), .writable = writable });
    return r;
}

const Layout = struct { location: ?u32 = null, by_rows: ?bool = null };

fn layout(c: *Compiler, out: *Layout) Error!void {
    try c.expect("(");
    while (true) {
        const name = try c.word();
        const eql = std.mem.eql;
        if (eql(u8, name, "location")) {
            try c.expect("=");
            const n = c.knownWhole(try c.conditional()) orelse -1;
            if (n < 0 or n > 15) return c.fail("'location' : out of range", .{});
            out.location = @intCast(n);
        } else if (eql(u8, name, "row_major")) {
            out.by_rows = true;
        } else if (eql(u8, name, "column_major")) {
            out.by_rows = false;
        } else if (!eql(u8, name, "std140") and !eql(u8, name, "shared") and !eql(u8, name, "packed")) return c.fail("'{s}' : invalid layout qualifier", .{name});
        if (!c.take(",")) break;
    }
    try c.expect(")");
}

fn uniformBlock(c: *Compiler, by_rows: bool) Error!void {
    const name = try c.word();
    try c.expect("{");
    var fields: std.ArrayList(Field) = .empty;
    while (!c.take("}")) {
        var l: Layout = .{};
        while (c.take("layout")) try c.layout(&l);
        const base = try c.parseType();
        while (true) {
            var f: Field = .{ .name = try c.word(), .type = base, .by_rows = l.by_rows orelse by_rows };
            if (c.take("[")) f.type.len = try c.arraySize();
            if (f.type.len == unsized or f.type.base == .void or f.type.hasSampler()) return c.fail("'{s}' : illegal type in a uniform block", .{f.name});
            try fields.append(c.arena, f);
            if (!c.take(",")) break;
        }
        try c.expect(";");
    }
    if (fields.items.len == 0) return c.fail("'{s}' : uniform block has no members", .{name});
    const r = try c.arena.create(Record);
    r.* = .{ .name = name, .fields = fields.items };
    var t: Type = .{ .base = .record, .record = r };
    const instance = if (c.is(";")) null else try c.word();
    if (instance != null and c.take("[")) t.len = try c.arraySize();
    try c.expect(";");
    const from = try c.reserve(t.size());
    for (c.globals.items) |g| if (g.storage == .block and std.mem.eql(u8, g.name, name)) return c.fail("'{s}' : redefinition", .{name});
    try c.globals.append(c.arena, .{ .name = name, .type = t, .reg = from, .storage = .block, .used = true, .is_named = instance != null });
    if (instance) |n| return c.declare(n, .{ .type = t, .regs = try c.range(from, t.size()) });
    var at = from;
    for (fields.items) |f| {
        const n = f.type.size();
        try c.declare(f.name, .{ .type = f.type, .regs = try c.range(at, n) });
        at += @intCast(n);
    }
}

fn global(c: *Compiler) Error!bool {
    const start = c.at;
    var l: Layout = .{};
    var storage: ?Storage = null;
    var is_flat = false;
    var is_invariant = false;
    while (true) {
        if (c.take("layout")) try c.layout(&l) else if (c.take("flat")) is_flat = true else if (c.take("smooth") or c.take("centroid")) {} else if (c.take("invariant")) is_invariant = true else if (c.take("in")) storage = if (c.is_fragment) .varying else .attribute else if (c.take("out")) storage = if (c.is_fragment) .output else .varying else if (c.take("uniform")) storage = .uniform else break;
    }
    if (c.at == start) return false;
    const s = storage orelse {
        if (!is_invariant) return c.fail("'{s}' : syntax error", .{c.peek().text});
        while (true) {
            _ = try c.word();
            if (!c.take(",")) break;
        }
        try c.expect(";");
        return true;
    };
    if (s == .uniform) {
        if (c.take(";")) {
            c.by_rows = l.by_rows orelse c.by_rows;
            return true;
        }
        if (c.isAhead(1, "{") and !c.is("struct")) {
            try c.uniformBlock(l.by_rows orelse c.by_rows);
            return true;
        }
    }
    const base = try c.parseType();
    while (true) {
        const name = try c.word();
        var t = base;
        if (c.take("[")) t.len = try c.arraySize();
        const wrong = t.len == unsized or t.base == .void or switch (s) {
            .attribute => t.record != null or t.len > 0 or t.base == .bool or t.isSampler(),
            .output => t.record != null or t.isMatrix() or t.cols > 1 or t.base == .bool or t.isSampler(),
            .varying => t.hasSampler() or t.base == .bool,
            else => false,
        };
        if (wrong) return c.fail("'{s}' : cannot be of type '{s}'", .{ name, t.name() });
        if (s == .varying and !is_flat) for (0..t.size()) |i| if (isWhole(t.leaf(i))) return c.fail("'{s}' : must use 'flat' interpolation here", .{name});
        const r = try c.reserve(t.size());
        try c.declare(name, .{ .type = t, .regs = try c.range(r, t.size()), .writable = s == .output or (s == .varying and !c.is_fragment) });
        try c.globals.append(c.arena, .{ .name = name, .type = t, .reg = r, .storage = s, .location = l.location, .is_flat = is_flat });
        if (!c.take(",")) break;
    }
    try c.expect(";");
    return true;
}

pub fn compile(c: *Compiler, source: []const u8) Error!void {
    c.lexer.may_be_modern = c.may_be_modern;
    try c.lexer.define("GL_ES", "1");
    try c.lexer.define("__VERSION__", "100");
    if (c.is_fragment) try c.lexer.define("GL_FRAGMENT_PRECISION_HIGH", "1");
    try c.lexer.define("GL_OES_standard_derivatives", "1");
    try c.lexer.define("GL_EXT_shader_texture_lod", "1");
    c.tokens = try c.lexer.run(source);
    c.modern = c.lexer.version == 300;
    try c.pushScope();
    const limits = [_]struct { []const u8, f32 }{ .{ "gl_MaxVertexAttribs", 16 }, .{ "gl_MaxVertexUniformVectors", 1024 }, .{ "gl_MaxVaryingVectors", 16 }, .{ "gl_MaxVertexTextureImageUnits", 16 }, .{ "gl_MaxCombinedTextureImageUnits", 32 }, .{ "gl_MaxTextureImageUnits", 16 }, .{ "gl_MaxFragmentUniformVectors", 1024 }, .{ "gl_MaxDrawBuffers", 1 } };
    for (limits) |l| try c.scopes.items[0].put(c.arena, l[0], try c.number(.int, l[1]));
    if (c.modern) {
        const more = [_]struct { []const u8, f32 }{ .{ "gl_MaxVertexOutputVectors", 16 }, .{ "gl_MaxFragmentInputVectors", 15 }, .{ "gl_MinProgramTexelOffset", -8 }, .{ "gl_MaxProgramTexelOffset", 7 } };
        for (more) |l| try c.scopes.items[0].put(c.arena, l[0], try c.number(.int, l[1]));
        try c.scopes.items[0].put(c.arena, "gl_MaxDrawBuffers", try c.number(.int, 4));
    }
    if (c.is_fragment) {
        if (c.modern) c.fragment_depth = try c.special("gl_FragDepth", .{}, true) else c.output = try c.special("gl_FragColor", .{ .rows = 4 }, true);
        if (!c.modern) try c.scopes.items[0].put(c.arena, "gl_FragData", .{ .type = .{ .rows = 4, .len = 1 }, .regs = try c.range(c.output, 4), .writable = true });
        c.coordinates = try c.special("gl_FragCoord", .{ .rows = 4 }, false);
        c.facing = try c.special("gl_FrontFacing", .{ .base = .bool }, false);
        c.point = try c.special("gl_PointCoord", .{ .rows = 2 }, false);
    } else {
        c.position = try c.special("gl_Position", .{ .rows = 4 }, true);
        c.point_size = try c.special("gl_PointSize", .{}, true);
        if (c.modern) {
            c.vertex_id = try c.special("gl_VertexID", .{ .base = .int }, false);
            c.instance_id = try c.special("gl_InstanceID", .{ .base = .int }, false);
        }
    }
    while (c.peek().kind != .end) {
        if (c.take(";")) continue;
        if (c.take("precision")) {
            try c.precision();
            continue;
        }
        if (c.modern and try c.global()) continue;
        if (!c.modern and c.take("invariant") and !c.is("varying")) {
            _ = try c.word();
            try c.expect(";");
            continue;
        }
        const storage: ?Storage = if (c.modern) null else if (c.take("attribute")) .attribute else if (c.take("uniform")) .uniform else if (c.take("varying")) .varying else null;
        if (storage) |s| {
            if (s == .attribute and c.is_fragment) return c.fail("'attribute' : supported in vertex shaders only", .{});
            const base = try c.parseType();
            while (true) {
                const name = try c.word();
                var t = base;
                if (c.take("[")) t.len = try c.arraySize();
                if (s != .uniform and (t.base != .float or (s == .attribute and t.len > 0))) return c.fail("'{s}' : cannot be of type '{s}'", .{ name, t.name() });
                const r = try c.reserve(t.size());
                try c.declare(name, .{ .type = t, .regs = try c.range(r, t.size()), .writable = s == .varying and !c.is_fragment });
                try c.globals.append(c.arena, .{ .name = name, .type = t, .reg = r, .storage = s });
                if (!c.take(",")) break;
            }
            try c.expect(";");
            continue;
        }
        const start = c.at;
        if (!c.isType()) return c.fail("'{s}' : syntax error", .{c.peek().text});
        if (!c.is("const") and !c.is("struct")) {
            const t = try c.parseType();
            if (c.peek().kind == .word and c.isAhead(1, "(")) {
                const name = try c.word();
                try c.function(t, name);
                continue;
            }
            c.at = start;
        }
        try c.declaration();
    }
    const main = for (c.functions.items) |*f| {
        if (std.mem.eql(u8, f.name, "main") and f.parameters.len == 0 and f.body != null) break f;
    } else return c.fail("Missing main()", .{});
    _ = try c.inlined(main, &.{});
    const length = c.code.items.len;
    const used = try c.arena.alloc(bool, c.globals.items.len);
    for (used, c.globals.items) |*u, g| u.* = g.used;
    const discards = c.discards;
    for (0..c.functions.items.len) |i| {
        const f = &c.functions.items[i];
        if (f.called or f.body == null) continue;
        const given = try c.arena.alloc(Value, f.parameters.len);
        for (given, f.parameters) |*g, p| g.* = .{ .type = p.type, .regs = try c.range(try c.reserve(p.type.size()), p.type.size()), .writable = true };
        _ = try c.inlined(f, given);
    }
    c.code.shrinkRetainingCapacity(length);
    c.discards = discards;
    for (used, c.globals.items) |u, *g| g.used = u;
    var kept: usize = 0;
    const moved = try c.arena.alloc(u32, length + 1);
    for (c.code.items, 0..) |x, i| {
        moved[i] = @intCast(kept);
        if (x.op == .nop) continue;
        c.code.items[kept] = x;
        kept += 1;
    }
    moved[length] = @intCast(kept);
    c.code.shrinkRetainingCapacity(kept);
    for (c.code.items) |*x| if (x.op == .jump or x.op == .jump_if_none) {
        x.target = moved[x.target];
    };
}

pub fn prepare(c: *const Compiler, regs: []Machine.V) void {
    @memset(regs, @splat(0));
    var it = c.known.iterator();
    while (it.next()) |e| regs[e.key_ptr.*] = @splat(e.value_ptr.*);
}

fn expectOutput(body: []const u8, wanted: [4]f32) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c: Compiler = .init(a, true);
    errdefer std.debug.print("{s}\n{s}\n", .{ body, c.lexer.message });
    c.may_be_modern = true;
    const is_modern = std.mem.startsWith(u8, body, "#version 300 es\n");
    try c.compile(if (is_modern) body else try std.mem.concat(a, u8, &.{ "precision highp float;\n", body }));
    const regs = try a.alloc(Machine.V, c.next);
    c.prepare(regs);
    for (0..4) |i| regs[c.coordinates + i] = .{ 0.5, 1.5, 2.5, 3.5, 0.5, 1.5, 2.5, 3.5, 0.5, 1.5, 2.5, 3.5, 0.5, 1.5, 2.5, 3.5 };
    var m: Machine = .{ .regs = regs };
    m.run(c.code.items);
    const output = if (c.modern) c.globals.items[0].reg else c.output;
    for (wanted, 0..) |w, i| try std.testing.expectApproxEqAbs(w, regs[output + i][3], 1e-4);
}

fn expectFailure(source: []const u8, wanted: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var c: Compiler = .init(arena.allocator(), true);
    try std.testing.expectError(error.BadShader, c.compile(source));
    errdefer std.debug.print("{s}", .{c.lexer.message});
    try std.testing.expect(std.mem.find(u8, c.lexer.message, wanted) != null);
}

test "shaders compute" {
    try expectOutput("void main(){gl_FragColor=vec4(1.,2,3.5,float(7/2)).wzyx;}", .{ 3, 3.5, 2, 1 });
    try expectOutput("void main(){mat2 m=mat2(1.,2.,3.,4.);vec2 v=m*vec2(1.,10.);vec2 w=vec2(1.,10.)*m;gl_FragColor=vec4(v,w);}", .{ 31, 42, 21, 43 });
    try expectOutput("void main(){float s=0.;for(int i=0;i<10;i++){if(i==3)continue;if(float(i)>gl_FragCoord.x+3.)break;s+=float(i);}gl_FragColor=vec4(s);}", .{ 18, 18, 18, 18 });
    try expectOutput("float f(float x){if(x>3.)return 1.;for(int i=0;i<4;i++){if(i==2)return float(i)*10.;}return 5.;}void main(){gl_FragColor=vec4(f(gl_FragCoord.x),f(2.),f(4.),f(0.));}", .{ 1, 20, 1, 20 });
    try expectOutput("struct L{vec3 p;float k[3];};L g[2];void main(){int n=int(gl_FragCoord.x)-2;g[n].k[n+1]=7.;g[0].p.yx=vec2(1.,2.);g[1].p[n]=4.;gl_FragColor=vec4(g[1].k[2],g[0].p.xy,g[1].p.y);}", .{ 7, 2, 1, 4 });
    try expectOutput("void add(inout vec2 v,out float o,in float x){v+=x;o=x*2.;x=0.;}void main(){vec3 a=vec3(1.);float o;add(a.zx,o,3.);gl_FragColor=vec4(a,o);}", .{ 4, 1, 4, 6 });
    try expectOutput("#define TWICE(x) ((x)*2.)\n#define N 3\n#if N > 2 && defined(TWICE)\nconst int n=N+1;float a[n];\n#else\nbroken\n#endif\nvoid main(){a[n-1]=TWICE(1.5);gl_FragColor=vec4(a[3],mod(-1.,3.),clamp(5.,0.,1.),step(1.,2.));}", .{ 3, 2, 1, 1 });
    try expectOutput("int c=0;bool t(){c++;return true;}void main(){bool a=false&&t();bool b=true||t();bool d=gl_FragCoord.x>3.&&t();int k=d?c++:c--;gl_FragColor=vec4(c,k,a,b);}", .{ 2, 1, 0, 1 });
    try expectOutput("void main(){gl_FragColor=vec4(dot(vec3(1,2,3),vec3(4,5,6)),cross(vec3(1,0,0),vec3(0,1,0)).z,length(vec2(3,4)),smoothstep(0.,1.,.5));}", .{ 32, 1, 5, 0.5 });
    try expectOutput("void main(){int i=0;do{i++;if(i>5)break;}while(i<100);while(true){i+=2;if(i>10)break;}gl_FragColor=vec4(i,dFdx(gl_FragCoord.x),all(lessThan(vec2(1,2),vec2(2,3))),pow(2.,3.));}", .{ 12, 1, 1, 8 });
    try expectOutput("void main(){float x=0.;if(gl_FragCoord.x>3.){x=1.;if(gl_FragCoord.x>9.)x=2.;else x+=.5;}else x=9.;mat3 m=mat3(2.);m[1]=vec3(5.);gl_FragColor=vec4(x,m[1][2],m[2][2],m[0][1]);}", .{ 1.5, 5, 2, 0 });
}

const header = "#version 300 es\nprecision highp float;precision highp int;out vec4 o;\n";

test "modern shaders compute" {
    try expectOutput(header ++ "void main(){int a=-7;uint b=7u;o=vec4(a/2,a%4,int(b<<3u|1u),(a>>1)&15);}", .{ -3, -3, 57, 12 });
    try expectOutput(header ++ "void main(){uint h=2166136261u;h=(h^97u)*16777619u;h^=h>>16;o=vec4(h&255u,h>>24,~0u==0xffffffffu,float(4294967295u)/4294967296.);}", .{ 32, 228, 1, 1 });
    try expectOutput(header ++ "int f(int k){int r=0;switch(k){case 0:r=1;break;case 1:r=10;case 2:r+=5;break;default:r=99;}return r;}void main(){int x=int(gl_FragCoord.x)-1;o=vec4(f(0),f(x-1),f(x),f(x+9));}", .{ 1, 15, 5, 99 });
    try expectOutput(header ++ "void main(){int s=0;for(int i=0;i<6;i++){switch(i&1){case 0:continue;default:break;}s+=i;}const float k[3]=float[](5.,6.,7.);float v[]=float[2](1.,2.);o=vec4(s,k[int(gl_FragCoord.x)-1],k.length()+v.length(),v==float[2](1.,2.));}", .{ 9, 7, 5, 1 });
    try expectOutput(header ++ "void main(){mat4 m=mat4(2.,0,0,0,0,4.,0,0,0,0,1.,0,3.,5.,7.,1.);vec4 p=inverse(m)*vec4(5.,9.,8.,1.);o=vec4(p.xyz,determinant(m));}", .{ 1, 1, 1, 8 });
    try expectOutput(header ++ "void main(){mat2x3 m=mat2x3(1.,2.,3.,4.,5.,6.);vec3 a=m*vec2(1.,10.);vec2 b=vec3(1.,1.,1.)*m;o=vec4(a.z,b,(transpose(m)*m)[1][0]);}", .{ 63, 6, 15, 32 });
    try expectOutput(header ++ "void main(){vec2 h=unpackHalf2x16(packHalf2x16(vec2(1.5,-2.)));float i;float f=modf(3.25,i);o=vec4(h,f+i,unpackSnorm2x16(packSnorm2x16(vec2(.5,-1.))).y);}", .{ 1.5, -2, 3.25, -1 });
    try expectOutput(header ++ "void main(){o=vec4(roundEven(2.5),intBitsToFloat(floatBitsToInt(1.25)),mix(1.,2.,true),max(ivec2(1,-3),2).y+clamp(9,0,3));}", .{ 2, 1.25, 2, 5 });
    try expectFailure("#version 300 es\nprecision highp float;void main(){}", "not supported");
}

test "bad shaders are refused" {
    try expectFailure("float x;void main(){}", "No precision");
    try expectFailure("precision highp float;void main(){float x=1;}", "cannot convert");
    try expectFailure("void main(){int x=1+true;}", "wrong operand types");
    try expectFailure("void main(){y=1;}", "0:1: 'y' : undeclared");
    try expectFailure("\nvoid main(){int i=1", "0:2:");
    try expectFailure("int f(int x){return f(x);}void main(){f(1);}", "recursive");
    try expectFailure("int f(){return q;}void main(){}", "undeclared");
    try expectFailure("int f(){return 1;}", "Missing main");
    try expectFailure("uniform int u;void main(){u=1;}", "l-value");
}
