const std = @import("std");
const Allocator = std.mem.Allocator;
const Heap = @import("Heap.zig");
const Value = @import("value.zig").Value;
const String = @import("string.zig").String;
const object = @import("object.zig");
const jit = @import("jit.zig");

pub const Op = enum(u8) {
    data,
    nop,
    load_constant,
    load_int,
    load_value,
    move,
    get_upvalue,
    get_upvalue_checked,
    set_upvalue,
    set_upvalue_checked,
    init_upvalue,
    check_initialized,
    throw_constant,
    get_global,
    set_global,
    init_global,
    declare_global,
    get_property,
    set_property,
    get_index,
    set_index,
    get_super,
    set_super,
    get_private,
    set_private,
    define_private,
    has_private,
    delete_index,
    delete_global,
    add,
    sub,
    mul,
    div,
    mod,
    exp,
    bit_and,
    bit_or,
    bit_xor,
    shl,
    shr,
    ushr,
    eq,
    ne,
    seq,
    sne,
    lt,
    le,
    gt,
    ge,
    in,
    instanceof,
    negate,
    not,
    bit_not,
    typeof,
    to_number,
    to_numeric,
    to_string,
    to_key,
    increment,
    decrement,
    jump,
    jump_if_true,
    jump_if_false,
    jump_if_nullish,
    jump_if_undefined,
    jump_if_defined,
    jump_lt,
    jump_le,
    jump_gt,
    jump_ge,
    jump_seq,
    jump_eq,
    call,
    direct_eval,
    call_spread,
    construct,
    construct_spread,
    super_call,
    super_call_spread,
    ret,
    throw,
    new_object,
    new_array,
    array_push,
    array_hole,
    array_spread,
    define_field,
    define_index,
    define_method,
    set_literal_prototype,
    copy_properties,
    closure,
    set_home,
    set_name,
    class,
    set_fields,
    init_fields,
    new_private_name,
    regexp,
    template_object,
    load_this,
    load_callee,
    load_new_target,
    create_arguments,
    create_rest,
    get_iterator,
    iterator_next,
    iterator_step,
    iterator_close,
    iterator_result_value,
    for_in_start,
    for_in_next,
    initial_yield,
    yield,
    yield_star,
    yield_star_result,
    resume_yield,
    resume_delegate,
    generator_return,
    await,
    close_upvalues,
    require_object,
    with_has,
    to_object,
    import_call,
    import_meta,
    rethrow,
    leave,
    enter_native,
};

pub const Instruction = packed struct(u64) {
    op: Op,
    x: u8 = 0,
    a: u16 = 0,
    b: u16 = 0,
    c: u16 = 0,

    pub fn wide(op: Op, x: u8, a: u16, operand: i32) Instruction {
        const bits: u32 = @bitCast(operand);
        return .{ .op = op, .x = x, .a = a, .b = @truncate(bits), .c = @truncate(bits >> 16) };
    }

    pub fn bc(i: Instruction) i32 {
        return @bitCast(@as(u32, @truncate(@as(u64, @bitCast(i)) >> 32)));
    }

    pub fn index(i: Instruction) u32 {
        return @bitCast(i.bc());
    }

    pub fn cacheIndex(i: Instruction) u32 {
        return @as(u32, i.x) << 16 | i.c;
    }
};

pub const Cache = struct {
    key: Value,
    shape: ?*object.Shape = null,
    holder: ?*object.Object = null,
    next_shape: ?*object.Shape = null,
    slot: u32 = 0,
    epoch: u32 = 0,
    /// Compiled code has `quick_slot` built in, so objects of `quick_shape` need no other checks.
    quick_shape: ?*object.Shape = null,
    quick_place: *Value = undefined,
    quick_epoch: u32 = 0,
    quick_slot: u32 = no_slot,

    pub const no_slot = std.math.maxInt(u32);
    /// The property is found on a prototype, at `quick_place`.
    pub const inherited = no_slot - 1;

    pub fn fill(k: *Cache, shape: *object.Shape, holder: ?*object.Object, slot: u32, epoch: u32) void {
        k.shape = shape;
        k.holder = holder;
        k.slot = slot;
        k.epoch = epoch;
        if (holder) |h| {
            if (k.quick_slot != inherited) return;
            k.quick_place = h.slot(slot);
            k.quick_epoch = epoch;
        } else if (k.quick_slot != slot) return;
        k.quick_shape = shape;
    }

    /// Fixes what compiled code may assume, going by what has been seen so far.
    pub fn settle(k: *Cache) bool {
        const shape = k.shape orelse return false;
        if (k.next_shape != null) return false;
        k.quick_slot = if (k.holder == null) k.slot else inherited;
        k.fill(shape, k.holder, k.slot, k.epoch);
        return true;
    }
};

pub const Handler = struct { start: u32, end: u32, target: u32, register: u16, is_catch: bool };

pub const UpvalueSource = struct { from_parent_register: bool, index: u16 };
pub const EvalBinding = struct { name: []const u8, from_register: bool, index: u16 };

pub const Source = struct {
    text: []const u8,
    url: []const u8,

    pub fn finalize(s: *Source, gpa: Allocator) void {
        gpa.free(s.text);
        gpa.free(s.url);
    }

    pub fn trace(s: *Source, h: *Heap) void {
        h.countExternal(s.text.len);
    }

    pub fn location(s: *const Source, position: u32) struct { line: u32, column: u32 } {
        var line: u32 = 1;
        var start: usize = 0;
        for (s.text[0..@min(position, s.text.len)], 0..) |c, i| if (c == '\n') {
            line += 1;
            start = i + 1;
        };
        return .{ .line = line, .column = @intCast(position - start + 1) };
    }
};

pub const RegExpLiteral = struct { pattern: *String, flags: *String };
pub const TemplateLiteral = struct { cooked: []const Value, raw: []const Value, object: ?*object.Object = null, realm: u32 = 0 };

pub const Code = struct {
    instructions: []const Instruction = &.{},
    positions: []const u32 = &.{},
    constants: []const Value = &.{},
    caches: []Cache = &.{},
    functions: []const *Code = &.{},
    handlers: []const Handler = &.{},
    upvalues: []const UpvalueSource = &.{},
    eval_envs: []const []const EvalBinding = &.{},
    regexps: []const RegExpLiteral = &.{},
    templates: []TemplateLiteral = &.{},
    source: *Source,
    name: *String,
    start: u32 = 0,
    end: u32 = 0,
    register_count: u32 = 0,
    parameter_count: u16 = 0,
    length: u16 = 0,
    strict: bool = false,
    kind: Kind = .normal,
    is_async: bool = false,
    is_generator: bool = false,
    is_class_constructor: bool = false,
    is_derived: bool = false,
    heat: u32 = 0,
    native: ?*jit.Native = null,
    call_entry: usize = 0,
    construct_entry: usize = 0,

    pub const Kind = enum { normal, arrow, method, constructor };

    pub fn isConstructor(c: *const Code) bool {
        return (c.kind == .normal or c.kind == .constructor) and !c.is_async and !c.is_generator;
    }

    pub fn isPlain(c: *const Code) bool {
        return !c.is_generator and !c.is_async and !c.is_class_constructor;
    }

    pub fn trace(c: *Code, h: *Heap) void {
        h.markCell(c.source);
        h.markCell(c.name);
        h.markAll(c.constants);
        for (c.caches) |*k| h.mark(k.key);
        if (c.caches.len > 0 or c.native != null) h.codes.append(h.marking, c) catch @panic("out of memory during garbage collection");
        for (c.functions) |f| h.markCell(f);
        for (c.regexps) |r| {
            h.markCell(r.pattern);
            h.markCell(r.flags);
        }
        for (c.templates) |t| {
            h.markAll(t.cooked);
            h.markAll(t.raw);
            h.markOptional(t.object);
        }
        h.countExternal(c.instructions.len * 12 + c.caches.len * @sizeOf(Cache));
        if (c.native) |n| h.countExternal(n.memory.len + n.entries.len * 4);
    }

    /// The caches do not keep what they refer to alive.
    pub fn forgetDead(c: *Code) void {
        if (c.native) |n| {
            for (n.sites) |*s| {
                if (!isLive(s.callee)) s.callee = null;
                if (!isLive(s.native_callee)) s.native_callee = null;
            }
            for (n.construct_sites) |*s| {
                if (!isLive(s.callee) or !isLive(s.instance_shape) or !isLive(s.callee_shape)) s.callee = null;
                if (s.expected_proto.isObject() and !Heap.isMarked(s.expected_proto.asObject())) s.callee = null;
            }
        }
        for (c.caches) |*k| {
            if (!isLive(k.quick_shape)) k.quick_shape = null;
            if (k.shape == null and k.holder == null and k.next_shape == null) continue;
            if (isLive(k.shape) and isLive(k.holder) and isLive(k.next_shape)) continue;
            k.shape = null;
            k.holder = null;
            k.next_shape = null;
        }
    }

    fn isLive(cell: anytype) bool {
        return if (cell) |x| Heap.isMarked(x) else true;
    }

    pub fn finalize(c: *Code, gpa: Allocator) void {
        if (c.native) |n| n.destroy(gpa);
        gpa.free(c.instructions);
        gpa.free(c.positions);
        gpa.free(c.constants);
        gpa.free(c.caches);
        gpa.free(c.functions);
        gpa.free(c.handlers);
        gpa.free(c.upvalues);
        for (c.eval_envs) |env| {
            for (env) |eb| gpa.free(eb.name);
            gpa.free(env);
        }
        gpa.free(c.eval_envs);
        gpa.free(c.regexps);
        for (c.templates) |t| {
            gpa.free(t.cooked);
            gpa.free(t.raw);
        }
        gpa.free(c.templates);
    }
};

pub const Upvalue = struct {
    location: *Value,
    closed: Value = .empty,
    owner: ?*@import("generator.zig").Generator = null,
    next: ?*Upvalue = null,

    pub fn trace(u: *Upvalue, h: *Heap) void {
        h.mark(u.location.*);
        if (u.location != &u.closed) h.markOptional(u.owner);
    }

    pub fn close(u: *Upvalue) void {
        u.closed = u.location.*;
        u.location = &u.closed;
    }
};

pub const Closure = struct {
    code: *Code,
    home: ?*object.Object = null,
    fields: ?*object.Object = null,
    realm: *@import("Realm.zig"),
    module: ?*@import("Module.zig") = null,
    upvalue_count: u32 = 0,
    external: ?[*]*Upvalue = null,
    owned: ?[]*Upvalue = null,

    pub const lazy_finalize = true;

    pub fn finalize(c: *Closure, gpa: Allocator) void {
        if (c.owned) |o| gpa.free(o);
    }

    pub inline fn upvalues(c: *Closure) []*Upvalue {
        const table: [*]*Upvalue = c.external orelse @ptrFromInt(@intFromPtr(c) + @sizeOf(Closure));
        return table[0..c.upvalue_count];
    }

    pub fn trace(c: *Closure, h: *Heap) void {
        h.markCell(c.code);
        h.markOptional(c.home);
        h.markOptional(c.fields);
        h.markCell(c.realm);
        h.markOptional(c.module);
        for (c.upvalues()) |u| h.markCell(u);
    }
};
