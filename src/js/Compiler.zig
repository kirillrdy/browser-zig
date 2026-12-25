const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Node = ast.Node;
const Heap = @import("Heap.zig");
const Value = @import("value.zig").Value;
const string = @import("string.zig");
const String = string.String;
const bytecode = @import("bytecode.zig");
const Op = bytecode.Op;
const Instruction = bytecode.Instruction;
const Code = bytecode.Code;
const object = @import("object.zig");
const number = @import("number.zig");

const Compiler = @This();

arena: Allocator,
heap: *Heap,
atoms: *string.Atoms,
source: *bytecode.Source,
f: *Function = undefined,
position: u32 = 0,
message: []const u8 = "",
is_module: bool = false,
counter: u32 = 0,

pub const Error = error{ OutOfMemory, SyntaxError };
const Register = u16;

const Binding = struct {
    name: []const u8,
    storage: union(enum) { register: Register, upvalue: u16 },
    constant: bool = false,
    silent_constant: bool = false,
    checked: bool = false,
    always_check: bool = false,
};

const Scope = struct {
    bindings: std.StringArrayHashMapUnmanaged(Binding) = .empty,
    base: Register,
    captured: bool = false,
    with: ?[]const u8 = null,
    is_function: bool = false,
    parent: ?*Scope,
};

const Jumps = std.ArrayList(u32);

const Target = struct {
    kind: union(enum) {
        loop,
        block,
        switch_,
        iterator: struct { base: Register, is_async: bool },
        finally: struct { kind: Register, value: Register, entries: Jumps = .empty, actions: std.ArrayList(Action) = .empty },
    },
    labels: []const []const u8 = &.{},
    breaks: Jumps = .empty,
    continues: Jumps = .empty,
    register: Register = 0,
    parent: ?*Target,

    const Action = union(enum) { break_: *Target, continue_: *Target, return_ };
};

const Function = struct {
    parent: ?*Function,
    node: *const ast.Function,
    scope: ?*Scope = null,
    target: ?*Target = null,
    next_register: u32 = 0,
    register_count: u32 = 0,
    instructions: std.ArrayList(Instruction) = .empty,
    positions: std.ArrayList(u32) = .empty,
    constants: std.ArrayList(Value) = .empty,
    constant_map: std.HashMapUnmanaged(Value, u32, Value.HashContext, 70) = .empty,
    caches: std.ArrayList(bytecode.Cache) = .empty,
    functions: std.ArrayList(*Code) = .empty,
    handlers: std.ArrayList(bytecode.Handler) = .empty,
    upvalues: std.ArrayList(bytecode.UpvalueSource) = .empty,
    eval_envs: std.ArrayList([]const bytecode.EvalBinding) = .empty,
    regexps: std.ArrayList(bytecode.RegExpLiteral) = .empty,
    templates: std.ArrayList(bytecode.TemplateLiteral) = .empty,
    chain_exits: ?*Jumps = null,
    completion: ?Register = null,
    is_global: bool = false,
};

fn fail(c: *Compiler, message: []const u8) Error {
    c.message = message;
    return error.SyntaxError;
}

fn failName(c: *Compiler, comptime format: []const u8, name: []const u8) Error {
    return c.fail(try std.fmt.allocPrint(c.arena, format, .{name}));
}

pub fn compileDirectEval(c: *Compiler, program: *const ast.Program, env: []const bytecode.EvalBinding) Error!*Code {
    var f: Function = .{ .parent = null, .node = program.function, .is_global = true };
    c.f = &f;
    var scope: Scope = .{ .base = 0, .parent = null };
    f.scope = &scope;
    for (env, 0..) |eb, i| {
        const idx: u16 = @intCast(i);
        try scope.bindings.put(c.arena, eb.name, .{ .name = eb.name, .storage = .{ .upvalue = idx } });
        try f.upvalues.append(c.arena, .{ .from_parent_register = false, .index = idx });
    }
    const node = program.function;
    f.completion = c.temp();
    try c.emit(.load_value, 0, f.completion.?, 0, 0);
    var inner_scope: Scope = .{ .base = @intCast(f.next_register), .parent = &scope };
    f.scope = &inner_scope;
    for (node.variables) |name| {
        const r = try c.declare(name, .{});
        try c.loadConstant(r, .undefined);
    }
    try c.declareLexicals(node.body.lexicals, false);
    try c.hoistFunctions(&node.body);
    for (node.body.body) |s| try c.statement(s);
    try c.emit(.ret, 0, f.completion.?, 0, 0);
    return c.finish(&f, "");
}

pub fn compileScript(c: *Compiler, program: *const ast.Program) Error!*Code {
    var f: Function = .{ .parent = null, .node = program.function, .is_global = true };
    c.f = &f;
    const node = program.function;
    f.completion = c.temp();
    try c.emit(.load_value, 0, f.completion.?, 0, 0);
    for (node.body.lexicals) |l| try c.declareGlobal(l.name, if (l.kind == .const_) 2 else 1);
    for (node.variables) |name| try c.declareGlobal(name, 0);
    for (node.body.functions) |d| {
        const r = c.temp();
        try c.closure(d.function, r, d.function.name);
        try c.emitWide(.declare_global, 3, r, try c.cache(d.function.name));
        c.f.next_register = r;
    }
    for (node.body.body) |s| try c.statement(s);
    try c.emit(.ret, 0, f.completion.?, 0, 0);
    return c.finish(&f, "");
}

fn declareGlobal(c: *Compiler, name: []const u8, kind: u8) Error!void {
    try c.emitWide(.declare_global, kind, 0, try c.cache(name));
}

pub const ModuleCode = struct { code: *Code, names: []const []const u8, checked: []const bool };

pub fn compileModule(c: *Compiler, program: *const ast.Program) Error!ModuleCode {
    c.is_module = true;
    var f: Function = .{ .parent = null, .node = program.function };
    c.f = &f;
    var scope: Scope = .{ .base = 0, .parent = null };
    f.scope = &scope;
    const node = program.function;
    var names: std.ArrayList([]const u8) = .empty;
    var checked_names: std.ArrayList(bool) = .empty;
    const Declare = struct {
        fn add(self: *Compiler, s: *Scope, n: *std.ArrayList([]const u8), k: *std.ArrayList(bool), name: []const u8, is_constant: bool, checked: bool) Error!void {
            const entry = try s.bindings.getOrPut(self.arena, name);
            if (entry.found_existing) return;
            const index: u16 = @intCast(n.items.len);
            entry.value_ptr.* = .{ .name = name, .storage = .{ .upvalue = index }, .constant = is_constant, .checked = checked, .always_check = checked };
            try n.append(self.arena, name);
            try k.append(self.arena, checked);
            try self.f.upvalues.append(self.arena, .{ .from_parent_register = false, .index = index });
        }
    };
    for (program.imports) |i| try Declare.add(c, &scope, &names, &checked_names, i.local, true, true);
    for (node.body.lexicals) |l| try Declare.add(c, &scope, &names, &checked_names, l.name, l.kind == .const_, l.kind != .function);
    for (node.variables) |name| try Declare.add(c, &scope, &names, &checked_names, name, false, false);
    try c.emit(.initial_yield, 1, 0, 0, 0);
    if (node.uses_this) {
        const r = c.temp();
        try scope.bindings.put(c.arena, "this", .{ .name = "this", .storage = .{ .register = r } });
        try c.emit(.load_value, 0, r, 0, 0);
    }
    f.instructions.items[0] = .{ .op = .nop };
    try c.hoistFunctions(&node.body);
    try c.emit(.initial_yield, 0, 0, 0, 0);
    for (node.body.body) |s| try c.statement(s);
    const r = c.temp();
    try c.emit(.load_value, 0, r, 0, 0);
    try c.emit(.ret, 0, r, 0, 0);
    return .{ .code = try c.finish(&f, ""), .names = names.items, .checked = checked_names.items };
}

fn finish(c: *Compiler, f: *Function, name: []const u8) Error!*Code {
    const gpa = c.heap.gpa;
    if (f.register_count > 65000) return c.fail("Too many variables in function");
    const code = try c.heap.create(Code);
    const node = f.node;
    code.* = .{ .source = c.source, .name = try c.atom(name) };
    code.instructions = try gpa.dupe(Instruction, f.instructions.items);
    code.positions = try gpa.dupe(u32, f.positions.items);
    code.constants = try gpa.dupe(Value, f.constants.items);
    code.caches = try gpa.dupe(bytecode.Cache, f.caches.items);
    code.functions = try gpa.dupe(*Code, f.functions.items);
    code.handlers = try gpa.dupe(bytecode.Handler, f.handlers.items);
    code.upvalues = try gpa.dupe(bytecode.UpvalueSource, f.upvalues.items);
    if (f.eval_envs.items.len > 0) {
        const envs = try gpa.alloc([]const bytecode.EvalBinding, f.eval_envs.items.len);
        for (f.eval_envs.items, envs) |src_env, *dst_env| {
            const copy = try gpa.alloc(bytecode.EvalBinding, src_env.len);
            for (src_env, copy) |eb, *ceb| ceb.* = .{ .name = try gpa.dupe(u8, eb.name), .from_register = eb.from_register, .index = eb.index };
            dst_env.* = copy;
        }
        code.eval_envs = envs;
    }
    code.regexps = try gpa.dupe(bytecode.RegExpLiteral, f.regexps.items);
    code.templates = try gpa.dupe(bytecode.TemplateLiteral, f.templates.items);
    code.start = node.start;
    code.end = node.end;
    code.register_count = f.register_count;
    code.parameter_count = @intCast(node.parameters.len);
    code.length = node.length;
    code.strict = node.strict;
    code.is_async = node.is_async;
    code.is_generator = node.is_generator;
    code.kind = switch (node.kind) {
        .normal => .normal,
        .arrow => .arrow,
        .method, .getter, .setter => .method,
        .constructor, .derived_constructor => .constructor,
    };
    code.is_class_constructor = code.kind == .constructor;
    code.is_derived = node.kind == .derived_constructor;
    c.heap.external(f.instructions.items.len * 12 + f.caches.items.len * @sizeOf(bytecode.Cache));
    return code;
}

fn emit(c: *Compiler, op: Op, x: u8, a: Register, b: Register, d: Register) Error!void {
    try c.f.instructions.append(c.arena, .{ .op = op, .x = x, .a = a, .b = b, .c = d });
    try c.f.positions.append(c.arena, c.position);
}

fn emitWide(c: *Compiler, op: Op, x: u8, a: Register, bc: u32) Error!void {
    try c.f.instructions.append(c.arena, .wide(op, x, a, @bitCast(bc)));
    try c.f.positions.append(c.arena, c.position);
}

fn here(c: *Compiler) u32 {
    return @intCast(c.f.instructions.items.len);
}

fn jump(c: *Compiler, op: Op, a: Register, list: *Jumps) Error!void {
    try list.append(c.arena, c.here());
    try c.emitWide(op, 0, a, 0);
}

fn jumpTo(c: *Compiler, op: Op, a: Register, target: u32) Error!void {
    const at = c.here();
    try c.emitWide(op, 0, a, 0);
    c.patch(at, target);
}

fn patch(c: *Compiler, at: u32, target: u32) void {
    const i = &c.f.instructions.items[at];
    const offset = @as(i32, @intCast(target)) - @as(i32, @intCast(at)) - 1;
    i.* = .wide(i.op, i.x, i.a, offset);
}

fn land(c: *Compiler, list: *Jumps) void {
    c.landAt(list, c.here());
}

fn landAt(c: *Compiler, list: *Jumps, target: u32) void {
    for (list.items) |at| c.patch(at, target);
    list.clearRetainingCapacity();
}

fn temp(c: *Compiler) Register {
    const r = c.f.next_register;
    c.f.next_register += 1;
    c.f.register_count = @max(c.f.register_count, c.f.next_register);
    return @truncate(r);
}

fn atom(c: *Compiler, name: []const u8) Error!*String {
    return c.atoms.intern(c.heap, try String.fromUtf8(c.heap, name));
}

fn keyOf(c: *Compiler, name: []const u8) Error!Value {
    const s = try c.atom(name);
    if (string.arrayIndex(s.flat())) |i| return .int(i);
    return .string(s);
}

fn cache(c: *Compiler, name: []const u8) Error!u32 {
    try c.f.caches.append(c.arena, .{ .key = try c.keyOf(name) });
    return @intCast(c.f.caches.items.len - 1);
}

fn constant(c: *Compiler, v: Value) Error!u32 {
    const entry = try c.f.constant_map.getOrPut(c.arena, v);
    if (!entry.found_existing) {
        entry.value_ptr.* = @intCast(c.f.constants.items.len);
        try c.f.constants.append(c.arena, v);
    }
    return entry.value_ptr.*;
}

fn loadConstant(c: *Compiler, dst: Register, v: Value) Error!void {
    if (v.isInt()) return c.emitWide(.load_int, 0, dst, @bitCast(v.asInt()));
    switch (v) {
        .undefined => return c.emit(.load_value, 0, dst, 0, 0),
        .null => return c.emit(.load_value, 1, dst, 0, 0),
        .false => return c.emit(.load_value, 2, dst, 0, 0),
        .true => return c.emit(.load_value, 3, dst, 0, 0),
        .empty => return c.emit(.load_value, 4, dst, 0, 0),
        else => {},
    }
    try c.emitWide(.load_constant, 0, dst, try c.constant(v));
}

fn loadName(c: *Compiler, dst: Register, name: []const u8) Error!void {
    try c.loadConstant(dst, .string(try c.atom(name)));
}

fn loadKey(c: *Compiler, dst: Register, key: ast.Key) Error!void {
    switch (key) {
        .name => |name| try c.loadConstant(dst, try c.keyOf(name)),
        .number => |n| {
            var buffer: [128]u8 = undefined;
            try c.loadConstant(dst, try c.keyOf(number.format(&buffer, n)));
        },
        .computed => |e| {
            try c.into(e, dst);
            try c.emit(.to_key, 0, dst, dst, 0);
        },
        .private => return c.fail("Private names are not allowed here"),
    }
}

fn pushScope(c: *Compiler, scope: *Scope) void {
    scope.* = .{ .base = @intCast(c.f.next_register), .parent = c.f.scope };
    c.f.scope = scope;
}

fn popScope(c: *Compiler) Error!void {
    const scope = c.f.scope.?;
    if (scope.captured) try c.emit(.close_upvalues, 0, scope.base, 0, 0);
    c.f.scope = scope.parent;
    c.f.next_register = scope.base;
}

fn declare(c: *Compiler, name: []const u8, options: struct { constant: bool = false, checked: bool = false, silent: bool = false, always_check: bool = false }) Error!Register {
    const entry = try c.f.scope.?.bindings.getOrPut(c.arena, name);
    if (entry.found_existing and entry.value_ptr.storage == .register) {
        if (options.checked) entry.value_ptr.checked = true;
        return entry.value_ptr.storage.register;
    }
    const r = c.temp();
    entry.value_ptr.* = .{ .name = name, .storage = .{ .register = r }, .constant = options.constant, .checked = options.checked, .silent_constant = options.silent, .always_check = options.always_check };
    if (options.checked) try c.loadConstant(r, .empty);
    return r;
}

fn declareLexicals(c: *Compiler, lexicals: []const ast.Lexical, always_check: bool) Error!void {
    for (lexicals) |l| switch (l.kind) {
        .function => {
            const r = try c.declare(l.name, .{});
            try c.loadConstant(r, .undefined);
        },
        .parameter => _ = try c.declare(l.name, .{}),
        else => _ = try c.declare(l.name, .{ .constant = l.kind == .const_, .checked = true, .always_check = always_check }),
    };
}

fn hoistFunctions(c: *Compiler, b: *const ast.Block) Error!void {
    for (b.functions) |d| {
        const mark = c.f.next_register;
        const r = c.temp();
        try c.closure(d.function, r, d.function.name);
        try c.store(d.function.name, r, .initialize);
        c.f.next_register = mark;
    }
}

const Reference = struct {
    storage: union(enum) { register: Register, upvalue: u16, global },
    checked: bool = false,
    constant: bool = false,
    silent: bool = false,
};

const WithList = std.ArrayList(Reference);

fn resolve(c: *Compiler, f: *Function, name: []const u8, withs: ?*WithList) Error!Reference {
    var scope = f.scope;
    while (scope) |s| : (scope = s.parent) {
        if (s.with) |with| if (withs) |list| try list.append(c.arena, .{ .storage = .{ .register = s.bindings.get(with).?.storage.register } });
        const b = s.bindings.getPtr(name) orelse continue;
        return .{
            .storage = switch (b.storage) {
                .register => |r| .{ .register = r },
                .upvalue => |u| .{ .upvalue = u },
            },
            .checked = b.checked,
            .constant = b.constant,
            .silent = b.silent_constant,
        };
    }
    const parent = f.parent orelse return .{ .storage = .global };
    const first = if (withs) |list| list.items.len else 0;
    var reference = try c.resolve(parent, name, withs);
    if (withs) |list| for (list.items[first..]) |*w| try c.capture(f, w);
    try c.capture(f, &reference);
    return reference;
}

fn capture(c: *Compiler, f: *Function, reference: *Reference) Error!void {
    const source: bytecode.UpvalueSource = switch (reference.storage) {
        .global => return,
        .register => |r| blk: {
            var scope = f.parent.?.scope;
            while (scope) |s| : (scope = s.parent) if (r >= s.base) {
                s.captured = true;
                break;
            };
            break :blk .{ .from_parent_register = true, .index = r };
        },
        .upvalue => |u| .{ .from_parent_register = false, .index = u },
    };
    for (f.upvalues.items, 0..) |u, i| if (std.meta.eql(u, source)) {
        reference.storage = .{ .upvalue = @intCast(i) };
        return;
    };
    reference.storage = .{ .upvalue = @intCast(f.upvalues.items.len) };
    try f.upvalues.append(c.arena, source);
}

fn loadReference(c: *Compiler, reference: Reference, name: []const u8, dst: Register, quiet: bool) Error!void {
    switch (reference.storage) {
        .register => |r| {
            if (reference.checked) try c.emitWide(.check_initialized, 0, r, try c.constant(.string(try c.atom(name))));
            if (r != dst) try c.emit(.move, 0, dst, r, 0);
        },
        .upvalue => |u| {
            try c.emit(.get_upvalue, 0, dst, u, 0);
            if (reference.checked) try c.emitWide(.check_initialized, 0, dst, try c.constant(.string(try c.atom(name))));
        },
        .global => {
            if (std.mem.eql(u8, name, "undefined")) return c.loadConstant(dst, .undefined);
            try c.emitWide(.get_global, @intFromBool(quiet), dst, try c.cache(name));
        },
    }
}

fn withObject(c: *Compiler, reference: Reference) Error!Register {
    switch (reference.storage) {
        .register => |r| return r,
        .upvalue => |u| {
            const r = c.temp();
            try c.emit(.get_upvalue, 0, r, u, 0);
            return r;
        },
        .global => unreachable,
    }
}

fn load(c: *Compiler, name: []const u8, dst: Register, quiet: bool) Error!void {
    return c.loadWithThis(name, dst, null, quiet);
}

/// Leaves the object of a `with` statement and the key in registers, and jumps when it has no such property.
fn lookUpWith(c: *Compiler, with: Reference, name: []const u8, missing: *Jumps) Error!struct { Register, Register } {
    const o = try c.withObject(with);
    const has = c.temp();
    const key = c.temp();
    try c.loadConstant(key, try c.keyOf(name));
    try c.emit(.with_has, 0, has, o, key);
    try c.jump(.jump_if_false, has, missing);
    return .{ o, key };
}

fn loadWithThis(c: *Compiler, name: []const u8, dst: Register, this: ?Register, quiet: bool) Error!void {
    var withs: WithList = .empty;
    const reference = try c.resolve(c.f, name, &withs);
    var done: Jumps = .empty;
    for (withs.items) |w| {
        const mark = c.f.next_register;
        defer c.f.next_register = mark;
        var next: Jumps = .empty;
        const o, const key = try c.lookUpWith(w, name, &next);
        if (this) |t| try c.emit(.move, 0, t, o, 0);
        try c.emit(.get_index, 0, dst, o, key);
        try c.jump(.jump, 0, &done);
        c.land(&next);
    }
    if (this) |t| try c.loadConstant(t, .undefined);
    try c.loadReference(reference, name, dst, quiet);
    c.land(&done);
}

const StoreMode = enum { assign, initialize };

fn store(c: *Compiler, name: []const u8, src: Register, mode: StoreMode) Error!void {
    var withs: WithList = .empty;
    const reference = try c.resolve(c.f, name, if (mode == .assign) &withs else null);
    var done: Jumps = .empty;
    for (withs.items) |w| {
        const mark = c.f.next_register;
        defer c.f.next_register = mark;
        var next: Jumps = .empty;
        const o, const key = try c.lookUpWith(w, name, &next);
        try c.emit(.set_index, 0, o, key, src);
        try c.jump(.jump, 0, &done);
        c.land(&next);
    }
    if (mode == .assign) {
        if (reference.checked) {
            const mark = c.f.next_register;
            defer c.f.next_register = mark;
            const r = switch (reference.storage) {
                .register => |r| r,
                else => c.temp(),
            };
            if (reference.storage == .upvalue) try c.emit(.get_upvalue, 0, r, reference.storage.upvalue, 0);
            try c.emitWide(.check_initialized, 0, r, try c.constant(.string(try c.atom(name))));
        }
        if (reference.constant) {
            if (!reference.silent or c.f.node.strict) try c.emitWide(.throw_constant, 0, 0, try c.constant(.string(try c.atom(name))));
            return c.land(&done);
        }
    }
    switch (reference.storage) {
        .register => |r| if (r != src) try c.emit(.move, 0, r, src, 0),
        .upvalue => |u| try c.emit(.set_upvalue, 0, u, src, 0),
        .global => try c.emitWide(if (mode == .assign) .set_global else .init_global, @intFromBool(c.f.node.strict), src, try c.cache(name)),
    }
    if (mode == .initialize) if (c.findLocal(name)) |b| {
        if (!b.always_check) b.checked = false;
    };
    c.land(&done);
}

fn findLocal(c: *Compiler, name: []const u8) ?*Binding {
    var scope = c.f.scope;
    while (scope) |s| : (scope = s.parent) {
        if (s.with != null) return null;
        if (s.bindings.getPtr(name)) |b| return b;
    }
    return null;
}

fn localRegister(c: *Compiler, name: []const u8) ?Register {
    const b = c.findLocal(name) orelse return null;
    if (b.checked or b.storage != .register) return null;
    return b.storage.register;
}

fn operand(c: *Compiler, n: *const Node) Error!Register {
    switch (n.data) {
        .identifier => |name| if (c.localRegister(name)) |r| return r,
        .this => if (c.localRegister("this")) |r| return r,
        else => {},
    }
    const r = c.temp();
    try c.into(n, r);
    return r;
}

fn stableOperand(c: *Compiler, n: *const Node, following: ?*const Node) Error!Register {
    if (following) |x| if (n.data == .identifier and !isPure(x)) {
        const r = c.temp();
        try c.into(n, r);
        return r;
    };
    return c.operand(n);
}

fn isPure(n: *const Node) bool {
    return switch (n.data) {
        .number, .string, .bigint, .identifier, .this, .null, .true, .false, .function, .regexp => true,
        .member => |m| isPure(m.object),
        .index => |i| isPure(i.object) and isPure(i.key),
        .unary => |u| u.op != .delete and isPure(u.argument),
        .binary => |b| isPure(b.left) and isPure(b.right),
        .logical => |l| isPure(l.left) and isPure(l.right),
        else => false,
    };
}

fn canWriteDirectly(n: *const Node) bool {
    return switch (n.data) {
        .number, .string, .bigint, .identifier, .this, .null, .true, .false, .binary, .member, .index, .call, .new, .unary, .function => true,
        .conditional => |k| canWriteDirectly(k.then) and canWriteDirectly(k.otherwise),
        else => false,
    };
}

fn discard(c: *Compiler, n: *const Node) Error!void {
    const mark = c.f.next_register;
    defer c.f.next_register = mark;
    switch (n.data) {
        .update => |u| {
            c.position = n.pos;
            try c.update(u, null);
        },
        .sequence => |list| for (list) |e| try c.discard(e),
        .logical => |l| {
            var end: Jumps = .empty;
            if (l.op == .nullish) {
                var evaluate: Jumps = .empty;
                try c.jump(.jump_if_nullish, try c.operand(l.left), &evaluate);
                try c.jump(.jump, 0, &end);
                c.land(&evaluate);
            } else try c.branch(l.left, l.op == .or_, &end);
            c.f.next_register = mark;
            try c.discard(l.right);
            c.land(&end);
        },
        .conditional => |k| {
            var otherwise: Jumps = .empty;
            var end: Jumps = .empty;
            try c.branch(k.condition, false, &otherwise);
            try c.discard(k.then);
            try c.jump(.jump, 0, &end);
            c.land(&otherwise);
            try c.discard(k.otherwise);
            c.land(&end);
        },
        else => _ = try c.operand(n),
    }
}

fn named(c: *Compiler, n: *const Node, dst: Register, name: []const u8) Error!void {
    if (!n.parens or n.data == .function) switch (n.data) {
        .function => |f| if (f.name.len == 0) {
            c.position = n.pos;
            return c.closure(f, dst, name);
        },
        .class => |class| if (class.name == null) {
            c.position = n.pos;
            return c.classExpression(class, dst, name);
        },
        else => {},
    };
    return c.into(n, dst);
}

fn into(c: *Compiler, n: *const Node, dst: Register) Error!void {
    const mark = c.f.next_register;
    defer c.f.next_register = mark;
    c.position = n.pos;
    switch (n.data) {
        .number => |x| try c.loadConstant(dst, .number(x)),
        .string => |s| try c.loadName(dst, s),
        .bigint => |s| try c.loadConstant(dst, .bigint(@import("bigint.zig").BigInt.parse(c.heap, s) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidBigInt => return c.fail("Invalid BigInt literal"),
        })),
        .null => try c.loadConstant(dst, .null),
        .true => try c.loadConstant(dst, .true),
        .false => try c.loadConstant(dst, .false),
        .regexp => |r| {
            try c.emitWide(.regexp, 0, dst, @intCast(c.f.regexps.items.len));
            try c.f.regexps.append(c.arena, .{ .pattern = try c.atom(r.pattern), .flags = try c.atom(r.flags) });
        },
        .template => |t| try c.template(t, dst),
        .tagged => {
            const base = c.temp();
            _ = c.temp();
            try c.callee(n.data.tagged.tag, base);
            const strings = c.temp();
            try c.templateObject(n.data.tagged.quasi, strings);
            for (n.data.tagged.quasi.expressions) |e| try c.into(e, c.temp());
            c.position = n.pos;
            try c.emit(.call, 0, dst, base, @intCast(n.data.tagged.quasi.expressions.len + 1));
        },
        .identifier => |name| try c.load(name, dst, false),
        .this => try c.loadThis(dst),
        .super => return c.fail("'super' keyword unexpected here"),
        .new_target => try c.loadSpecial("new.target", dst),
        .import_meta => try c.emit(.import_meta, 0, dst, 0, 0),
        .array => |items| try c.array(items, dst),
        .object => |properties| try c.objectLiteral(properties, dst),
        .function => |f| try c.closure(f, dst, f.name),
        .class => |class| try c.classExpression(class, dst, class.name orelse ""),
        .unary => |u| try c.unary(u, dst),
        .update => |u| try c.update(u, dst),
        .binary => |b| {
            const left = try c.stableOperand(b.left, b.right);
            const right = try c.operand(b.right);
            c.position = n.pos;
            const op: Op = switch (b.op) {
                inline else => |o| @field(Op, @tagName(o)),
            };
            try c.emit(op, 0, dst, left, right);
        },
        .logical => |l| {
            const target = if (dst >= mark or !c.isBindingRegister(dst)) dst else c.temp();
            try c.into(l.left, target);
            var end: Jumps = .empty;
            switch (l.op) {
                .and_ => try c.jump(.jump_if_false, target, &end),
                .or_ => try c.jump(.jump_if_true, target, &end),
                .nullish => {
                    var evaluate: Jumps = .empty;
                    try c.jump(.jump_if_nullish, target, &evaluate);
                    try c.jump(.jump, 0, &end);
                    c.land(&evaluate);
                },
            }
            try c.into(l.right, target);
            c.land(&end);
            if (target != dst) try c.emit(.move, 0, dst, target, 0);
        },
        .assign => |a| try c.assign(n, a, dst),
        .conditional => |k| {
            var otherwise: Jumps = .empty;
            var end: Jumps = .empty;
            try c.branch(k.condition, false, &otherwise);
            c.f.next_register = mark;
            try c.into(k.then, dst);
            try c.jump(.jump, 0, &end);
            c.land(&otherwise);
            try c.into(k.otherwise, dst);
            c.land(&end);
        },
        .call => |call| try c.compileCall(n, call, dst),
        .new => |call| {
            const base = c.temp();
            const target = c.temp();
            try c.into(call.callee, base);
            try c.emit(.move, 0, target, base, 0);
            if (try c.arguments(call.arguments)) |count| {
                c.position = n.pos;
                try c.emit(.construct, 0, dst, base, count);
            } else {
                c.position = n.pos;
                try c.emit(.construct_spread, 0, dst, base, 0);
            }
        },
        .member, .index, .private_member => _ = try c.member(n, dst, null),
        .private_in => |p| {
            const key = c.temp();
            try c.loadPrivate(p.name, key);
            const o = try c.operand(p.right);
            try c.emit(.has_private, 0, dst, o, key);
        },
        .optional_chain => |inner| {
            var exits: Jumps = .empty;
            const saved = c.f.chain_exits;
            c.f.chain_exits = &exits;
            const target = c.temp();
            try c.into(inner, target);
            c.f.chain_exits = saved;
            var end: Jumps = .empty;
            try c.jump(.jump, 0, &end);
            c.land(&exits);
            try c.loadConstant(target, .undefined);
            c.land(&end);
            try c.emit(.move, 0, dst, target, 0);
        },
        .sequence => |list| {
            for (list[0 .. list.len - 1]) |e| try c.discard(e);
            try c.into(list[list.len - 1], dst);
        },
        .spread => return c.fail("Unexpected token '...'"),
        .yield => |y| try c.yield(y.argument, y.delegate, dst),
        .await => |e| {
            const r = try c.operand(e);
            c.position = n.pos;
            try c.emit(.await, 0, dst, r, 0);
        },
        .import_call => |e| {
            const r = try c.operand(e);
            try c.emit(.import_call, 0, dst, r, 0);
        },
        else => return c.fail("Unexpected syntax"),
    }
}

fn isBindingRegister(c: *Compiler, r: Register) bool {
    var scope = c.f.scope;
    while (scope) |s| : (scope = s.parent) for (s.bindings.values()) |b| {
        if (b.storage == .register and b.storage.register == r) return true;
    };
    return false;
}

fn yield(c: *Compiler, argument: ?*Node, delegate: bool, dst: Register) Error!void {
    const is_async = c.f.node.is_async;
    if (delegate and is_async) {
        const base = c.temp();
        _ = c.temp();
        _ = c.temp();
        const mode = c.temp();
        const value = c.temp();
        const source = try c.operand(argument.?);
        try c.emit(.get_iterator, 1, base, source, 0);
        try c.loadConstant(value, .undefined);
        const start = c.here();
        var end: Jumps = .empty;
        try c.emit(.yield_star, 1, value, base, mode);
        try c.emit(.await, 0, value, value, 0);
        try c.jump(.yield_star_result, mode, &end);
        try c.emit(.yield, 1, value, value, 0);
        try c.jumpTo(.resume_delegate, 0, start);
        try c.emit(.await, 0, value, value, 0);
        try c.jumpTo(.jump, 0, start);
        c.land(&end);
        try c.emit(.move, 0, dst, value, 0);
        return;
    }
    if (delegate) {
        const base = c.temp();
        _ = c.temp();
        _ = c.temp();
        const source = try c.operand(argument.?);
        try c.emit(.get_iterator, 0, base, source, 0);
        try c.loadConstant(dst, .undefined);
        try c.emit(.yield_star, 0, dst, base, 0);
        return;
    }
    const r = c.temp();
    if (argument) |a| try c.into(a, r) else try c.loadConstant(r, .undefined);
    if (!is_async) return c.emit(.yield, 0, dst, r, 0);
    try c.emit(.await, 0, r, r, 0);
    try c.emit(.yield, 1, dst, r, 0);
    var over: Jumps = .empty;
    try c.jump(.resume_yield, dst, &over);
    try c.emit(.await, 0, dst, dst, 0);
    try c.emit(.generator_return, 0, dst, 0, 0);
    c.land(&over);
}

fn asyncIteratorNext(c: *Compiler, base: Register, value: Register, done: *Jumps) Error!void {
    const mark = c.f.next_register;
    defer c.f.next_register = mark;
    const call = c.temp();
    const this = c.temp();
    try c.emit(.move, 0, call, base + 1, 0);
    try c.emit(.move, 0, this, base, 0);
    try c.emit(.call, 0, value, call, 0);
    try c.emit(.await, 0, value, value, 0);
    const is_done = c.temp();
    try c.emit(.iterator_result_value, 0, value, value, is_done);
    try c.jump(.jump_if_true, is_done, done);
}

fn loadThis(c: *Compiler, dst: Register) Error!void {
    var f: ?*Function = c.f;
    while (f) |x| : (f = x.parent) if (x.node.kind != .arrow) {
        if (x.parent == null and x.is_global) return c.emit(.load_this, 0, dst, 0, 0);
        break;
    };
    try c.loadReference(try c.resolve(c.f, "this", null), "this", dst, false);
}

fn loadSpecial(c: *Compiler, name: []const u8, dst: Register) Error!void {
    const reference = try c.resolve(c.f, name, null);
    if (reference.storage == .global) return c.fail(if (name[0] == 'n') "new.target expression is not allowed here" else "'super' keyword unexpected here");
    try c.loadReference(reference, name, dst, false);
}

fn loadPrivate(c: *Compiler, name: []const u8, dst: Register) Error!void {
    const full = try std.fmt.allocPrint(c.arena, "#{s}", .{name});
    const reference = try c.resolve(c.f, full, null);
    if (reference.storage == .global) return c.failName("Private field '{s}' must be declared in an enclosing class", full);
    try c.loadReference(reference, full, dst, false);
}

fn template(c: *Compiler, t: ast.Template, dst: Register) Error!void {
    const acc = c.temp();
    try c.loadName(acc, t.cooked[0].?);
    for (t.expressions, t.cooked[1..]) |e, text| {
        const mark = c.f.next_register;
        const r = c.temp();
        try c.into(e, r);
        try c.emit(.to_string, 0, r, r, 0);
        try c.emit(.add, 0, acc, acc, r);
        if (text.?.len > 0) {
            try c.loadName(r, text.?);
            try c.emit(.add, 0, acc, acc, r);
        }
        c.f.next_register = mark;
    }
    try c.emit(.move, 0, dst, acc, 0);
}

fn templateObject(c: *Compiler, t: ast.Template, dst: Register) Error!void {
    const gpa = c.heap.gpa;
    const cooked = try gpa.alloc(Value, t.cooked.len);
    const raw = try gpa.alloc(Value, t.raw.len);
    for (t.cooked, cooked) |from, *to| to.* = if (from) |s| .string(try c.atom(s)) else .undefined;
    for (t.raw, raw) |from, *to| to.* = .string(try c.atom(from));
    try c.emitWide(.template_object, 0, dst, @intCast(c.f.templates.items.len));
    try c.f.templates.append(c.arena, .{ .cooked = cooked, .raw = raw });
}

fn array(c: *Compiler, items: []const ?*Node, out: Register) Error!void {
    const dst = c.temp();
    try c.emitWide(.new_array, 0, dst, @intCast(items.len));
    for (items) |item| {
        const mark = c.f.next_register;
        defer c.f.next_register = mark;
        const e = item orelse {
            try c.emit(.array_hole, 0, dst, 0, 0);
            continue;
        };
        if (e.data == .spread) {
            const r = try c.operand(e.data.spread);
            try c.emit(.array_spread, 0, dst, r, 0);
        } else try c.emit(.array_push, 0, dst, try c.operand(e), 0);
    }
    try c.emit(.move, 0, out, dst, 0);
}

const method_enumerable = 1;
const method_getter = 2;
const method_setter = 4;

fn objectLiteral(c: *Compiler, properties: []const ast.Property, out: Register) Error!void {
    const dst = c.temp();
    try c.emit(.new_object, 0, dst, 0, 0);
    for (properties) |p| {
        const mark = c.f.next_register;
        defer c.f.next_register = mark;
        switch (p.kind) {
            .spread => try c.emit(.copy_properties, 0, dst, try c.operand(p.value), 0),
            .shorthand_default => return c.fail("Invalid shorthand property initializer"),
            .value, .shorthand => {
                if (p.key == .name) {
                    if (p.kind == .value and std.mem.eql(u8, p.key.name, "__proto__")) {
                        try c.emit(.set_literal_prototype, 0, dst, try c.operand(p.value), 0);
                        continue;
                    }
                    const anonymous = p.value.data == .function or p.value.data == .class;
                    const r = if (anonymous) c.temp() else try c.operand(p.value);
                    if (anonymous) try c.named(p.value, r, p.key.name);
                    try c.emitCached(.define_field, dst, r, p.key.name);
                } else {
                    const key = c.temp();
                    try c.loadKey(key, p.key);
                    const r = c.temp();
                    try c.into(p.value, r);
                    if ((p.value.data == .function and p.value.data.function.name.len == 0) or (p.value.data == .class and p.value.data.class.name == null))
                        try c.emit(.set_name, 0, r, key, 0);
                    try c.emit(.define_index, 0, dst, key, r);
                }
            },
            .method, .get, .set => try c.method(dst, p.key, p.value.data.function, method_enumerable | @as(u8, switch (p.kind) {
                .get => method_getter,
                .set => method_setter,
                else => 0,
            })),
        }
    }
    try c.emit(.move, 0, out, dst, 0);
}

fn emitCached(c: *Compiler, op: Op, a: Register, b: Register, name: []const u8) Error!void {
    const i = try c.cache(name);
    if (i > std.math.maxInt(u24)) return c.fail("Function is too large");
    try c.emit(op, @intCast(i >> 16), a, b, @truncate(i));
}

fn method(c: *Compiler, target: Register, key: ast.Key, f: *const ast.Function, flags: u8) Error!void {
    const key_register = c.temp();
    if (key == .private) try c.loadPrivate(key.private, key_register) else try c.loadKey(key_register, key);
    const r = c.temp();
    try c.closure(f, r, f.name);
    try c.emit(.set_home, 0, r, target, 0);
    if (key == .computed or flags & (method_getter | method_setter) != 0 or key == .number) {
        const prefix: u8 = if (flags & method_getter != 0) 1 else if (flags & method_setter != 0) 2 else 0;
        try c.emit(.set_name, prefix, r, key_register, 0);
    }
    try c.emit(.define_method, flags, target, key_register, r);
}

fn unary(c: *Compiler, u: @FieldType(Node.Data, "unary"), dst: Register) Error!void {
    switch (u.op) {
        .typeof => {
            if (u.argument.data == .identifier) {
                const r = c.temp();
                try c.load(u.argument.data.identifier, r, true);
                return c.emit(.typeof, 0, dst, r, 0);
            }
            try c.emit(.typeof, 0, dst, try c.operand(u.argument), 0);
        },
        .void_ => {
            try c.discard(u.argument);
            try c.loadConstant(dst, .undefined);
        },
        .delete => try c.delete(u.argument, dst),
        .minus => {
            if (u.argument.data == .number) return c.loadConstant(dst, .number(-u.argument.data.number));
            try c.emit(.negate, 0, dst, try c.operand(u.argument), 0);
        },
        .plus => try c.emit(.to_number, 0, dst, try c.operand(u.argument), 0),
        .not => try c.emit(.not, 0, dst, try c.operand(u.argument), 0),
        .bit_not => try c.emit(.bit_not, 0, dst, try c.operand(u.argument), 0),
    }
}

fn delete(c: *Compiler, argument: *const Node, dst: Register) Error!void {
    switch (argument.data) {
        .member => |m| {
            const o = try c.operand(m.object);
            try c.chainCheck(o, m.optional);
            const key = c.temp();
            try c.loadConstant(key, try c.keyOf(m.name));
            try c.emit(.delete_index, 0, dst, o, key);
        },
        .index => |m| {
            const o = try c.operand(m.object);
            try c.chainCheck(o, m.optional);
            const key = try c.operand(m.key);
            try c.emit(.delete_index, 0, dst, o, key);
        },
        .optional_chain => |inner| {
            var exits: Jumps = .empty;
            const saved = c.f.chain_exits;
            c.f.chain_exits = &exits;
            try c.delete(inner, dst);
            c.f.chain_exits = saved;
            var end: Jumps = .empty;
            try c.jump(.jump, 0, &end);
            c.land(&exits);
            try c.loadConstant(dst, .true);
            c.land(&end);
        },
        .identifier => |name| {
            const reference = try c.resolve(c.f, name, null);
            if (reference.storage == .global) return c.emitWide(.delete_global, 0, dst, try c.cache(name));
            try c.loadConstant(dst, .false);
        },
        else => {
            try c.discard(argument);
            try c.loadConstant(dst, .true);
        },
    }
}

fn update(c: *Compiler, u: @FieldType(Node.Data, "update"), dst: ?Register) Error!void {
    const op: Op = if (u.delta > 0) .increment else .decrement;
    switch (u.argument.data) {
        .identifier => |name| {
            if (c.localRegister(name)) |r| if (!c.findLocal(name).?.constant) {
                if (dst) |d| if (!u.prefix) {
                    const old = c.temp();
                    try c.emit(.to_numeric, 0, old, r, 0);
                    try c.emit(op, 0, r, old, 0);
                    return c.emit(.move, 0, d, old, 0);
                };
                try c.emit(op, 0, r, r, 0);
                if (dst) |d| if (d != r) try c.emit(.move, 0, d, r, 0);
                return;
            };
            const old = c.temp();
            try c.load(name, old, false);
            const new = try c.step(op, old, dst, u.prefix);
            try c.store(name, new, .assign);
        },
        else => {
            var p = try c.place(u.argument);
            const old = c.temp();
            try c.loadPlace(&p, old);
            const new = try c.step(op, old, dst, u.prefix);
            try c.storePlace(&p, new);
        },
    }
}

fn step(c: *Compiler, op: Op, old: Register, dst: ?Register, prefix: bool) Error!Register {
    const new = c.temp();
    if (dst) |d| {
        if (prefix) {
            try c.emit(op, 0, new, old, 0);
            try c.emit(.move, 0, d, new, 0);
        } else {
            try c.emit(.to_numeric, 0, old, old, 0);
            try c.emit(op, 0, new, old, 0);
            try c.emit(.move, 0, d, old, 0);
        }
    } else try c.emit(op, 0, new, old, 0);
    return new;
}

const Place = union(enum) {
    named: struct { object: Register, name: []const u8 },
    indexed: struct { object: Register, key: Register },
    private: struct { object: Register, key: Register },
    super: struct { key: Register },
};

fn place(c: *Compiler, n: *const Node) Error!Place {
    switch (n.data) {
        .member => |m| {
            if (m.object.data == .super) {
                const key = c.temp();
                try c.loadConstant(key, try c.keyOf(m.name));
                return .{ .super = .{ .key = key } };
            }
            const o = c.temp();
            try c.into(m.object, o);
            return .{ .named = .{ .object = o, .name = m.name } };
        },
        .index => |m| {
            if (m.object.data == .super) {
                const key = c.temp();
                try c.into(m.key, key);
                return .{ .super = .{ .key = key } };
            }
            const o = c.temp();
            try c.into(m.object, o);
            const key = c.temp();
            try c.into(m.key, key);
            return .{ .indexed = .{ .object = o, .key = key } };
        },
        .private_member => |m| {
            const o = c.temp();
            try c.into(m.object, o);
            const key = c.temp();
            try c.loadPrivate(m.name, key);
            return .{ .private = .{ .object = o, .key = key } };
        },
        else => return c.fail("Invalid left-hand side in assignment"),
    }
}

fn loadPlace(c: *Compiler, p: *Place, dst: Register) Error!void {
    switch (p.*) {
        .named => |m| try c.emitCached(.get_property, dst, m.object, m.name),
        .indexed => |m| {
            try c.emit(.to_key, 1, m.key, m.key, m.object);
            try c.emit(.get_index, 0, dst, m.object, m.key);
        },
        .private => |m| try c.emit(.get_private, 0, dst, m.object, m.key),
        .super => |m| {
            const this = c.temp();
            try c.loadThis(this);
            try c.emit(.get_super, 0, dst, this, m.key);
        },
    }
}

fn storePlace(c: *Compiler, p: *Place, src: Register) Error!void {
    switch (p.*) {
        .named => |m| try c.emitCached(.set_property, m.object, src, m.name),
        .indexed => |m| try c.emit(.set_index, 0, m.object, m.key, src),
        .private => |m| try c.emit(.set_private, 0, m.object, m.key, src),
        .super => |m| {
            const this = c.temp();
            try c.loadThis(this);
            try c.emit(.set_super, 0, this, m.key, src);
        },
    }
}

fn assign(c: *Compiler, n: *const Node, a: @FieldType(Node.Data, "assign"), dst: Register) Error!void {
    switch (a.op) {
        .plain => switch (a.target.data) {
            .identifier => |name| {
                if (c.localRegister(name)) |r| if (!c.findLocal(name).?.constant and (canWriteDirectly(a.value))) {
                    try c.named(a.value, r, name);
                    if (dst != r) try c.emit(.move, 0, dst, r, 0);
                    return;
                };
                const r = c.temp();
                try c.named(a.value, r, name);
                c.position = n.pos;
                try c.store(name, r, .assign);
                try c.emit(.move, 0, dst, r, 0);
            },
            .member => |m| if (m.object.data != .super) {
                const o = try c.stableOperand(m.object, a.value);
                const v = try c.operand(a.value);
                c.position = n.pos;
                try c.emitCached(.set_property, o, v, m.name);
                try c.emit(.move, 0, dst, v, 0);
            } else try c.assignPlace(a, dst),
            .index => |m| if (m.object.data != .super) {
                const o = c.temp();
                try c.into(m.object, o);
                const k = try c.stableOperand(m.key, a.value);
                const v = try c.operand(a.value);
                c.position = n.pos;
                try c.emit(.set_index, 0, o, k, v);
                try c.emit(.move, 0, dst, v, 0);
            } else try c.assignPlace(a, dst),
            .private_member => try c.assignPlace(a, dst),
            else => {
                const v = c.temp();
                try c.into(a.value, v);
                try c.destructure(a.target, v, .assign);
                try c.emit(.move, 0, dst, v, 0);
            },
        },
        .binary => |b| {
            const op: Op = switch (b) {
                inline else => |o| @field(Op, @tagName(o)),
            };
            if (a.target.data == .identifier) {
                const name = a.target.data.identifier;
                if (c.localRegister(name)) |r| if (!c.findLocal(name).?.constant) {
                    const left = try c.stableOperand(a.target, a.value);
                    const right = try c.operand(a.value);
                    c.position = n.pos;
                    try c.emit(op, 0, r, left, right);
                    if (dst != r) try c.emit(.move, 0, dst, r, 0);
                    return;
                };
                const old = c.temp();
                try c.load(name, old, false);
                const right = try c.operand(a.value);
                c.position = n.pos;
                try c.emit(op, 0, old, old, right);
                try c.store(name, old, .assign);
                return c.emit(.move, 0, dst, old, 0);
            }
            var p = try c.place(a.target);
            const old = c.temp();
            c.position = n.pos;
            try c.loadPlace(&p, old);
            const right = try c.operand(a.value);
            c.position = n.pos;
            try c.emit(op, 0, old, old, right);
            try c.storePlace(&p, old);
            try c.emit(.move, 0, dst, old, 0);
        },
        .logical => |l| {
            const v = c.temp();
            var p: Place = undefined;
            const name: ?[]const u8 = if (a.target.data == .identifier) a.target.data.identifier else null;
            if (name) |x| try c.load(x, v, false) else {
                p = try c.place(a.target);
                try c.loadPlace(&p, v);
            }
            var end: Jumps = .empty;
            switch (l) {
                .and_ => try c.jump(.jump_if_false, v, &end),
                .or_ => try c.jump(.jump_if_true, v, &end),
                .nullish => {
                    var evaluate: Jumps = .empty;
                    try c.jump(.jump_if_nullish, v, &evaluate);
                    try c.jump(.jump, 0, &end);
                    c.land(&evaluate);
                },
            }
            if (name) |x| {
                try c.named(a.value, v, x);
                try c.store(x, v, .assign);
            } else {
                try c.into(a.value, v);
                try c.storePlace(&p, v);
            }
            c.land(&end);
            try c.emit(.move, 0, dst, v, 0);
        },
    }
}

fn assignPlace(c: *Compiler, a: @FieldType(Node.Data, "assign"), dst: Register) Error!void {
    var p = try c.place(a.target);
    const v = try c.operand(a.value);
    try c.storePlace(&p, v);
    try c.emit(.move, 0, dst, v, 0);
}

fn chainCheck(c: *Compiler, r: Register, optional: bool) Error!void {
    if (optional) try c.jump(.jump_if_nullish, r, c.f.chain_exits.?);
}

fn member(c: *Compiler, n: *const Node, dst: Register, this: ?Register) Error!void {
    const base = switch (n.data) {
        inline .member, .index, .private_member => |m| m.object,
        else => unreachable,
    };
    const optional = switch (n.data) {
        inline .member, .index, .private_member => |m| m.optional,
        else => unreachable,
    };
    if (base.data == .super) {
        const receiver = this orelse c.temp();
        try c.loadThis(receiver);
        const key = c.temp();
        if (n.data == .member) try c.loadConstant(key, try c.keyOf(n.data.member.name)) else try c.into(n.data.index.key, key);
        return c.emit(.get_super, 0, dst, receiver, key);
    }
    const o = if (this) |t| blk: {
        try c.into(base, t);
        break :blk t;
    } else try c.stableOperand(base, if (n.data == .index) n.data.index.key else null);
    try c.chainCheck(o, optional);
    switch (n.data) {
        .member => |m| {
            c.position = n.pos;
            try c.emitCached(.get_property, dst, o, m.name);
        },
        .index => |m| {
            const k = try c.operand(m.key);
            c.position = n.pos;
            try c.emit(.get_index, 0, dst, o, k);
        },
        .private_member => |m| {
            const k = c.temp();
            try c.loadPrivate(m.name, k);
            try c.emit(.get_private, 0, dst, o, k);
        },
        else => unreachable,
    }
}

fn callee(c: *Compiler, n: *const Node, base: Register) Error!void {
    const mark = c.f.next_register;
    defer c.f.next_register = mark;
    switch (n.data) {
        .member, .index, .private_member => try c.member(n, base, base + 1),
        .identifier => |name| try c.loadWithThis(name, base, base + 1, false),
        else => {
            try c.into(n, base);
            try c.loadConstant(base + 1, .undefined);
        },
    }
}

fn arguments(c: *Compiler, list: []const *Node) Error!?u16 {
    var spread = false;
    for (list) |a| spread = spread or a.data == .spread;
    if (!spread) {
        for (list) |a| try c.into(a, c.temp());
        return @intCast(list.len);
    }
    const items = try c.arena.alloc(?*Node, list.len);
    for (list, items) |a, *i| i.* = a;
    try c.array(items, c.temp());
    return null;
}

fn compileCall(c: *Compiler, n: *const Node, call: @FieldType(Node.Data, "call"), dst: Register) Error!void {
    const base = c.temp();
    const this = c.temp();
    if (call.callee.data == .super) {
        try c.loadSpecial("%callee", base);
        try c.loadSpecial("new.target", this);
        const result = c.temp();
        const mark = c.f.next_register;
        _ = mark;
        c.f.next_register = result;
        if (try c.arguments(call.arguments)) |count| {
            c.position = n.pos;
            try c.emit(.super_call, 0, base, base, count);
        } else {
            c.position = n.pos;
            try c.emit(.super_call_spread, 0, base, base, 0);
        }
        const reference = try c.resolve(c.f, "this", null);
        switch (reference.storage) {
            .register => |r| {
                try c.emit(.check_initialized, 1, r, 0, 0);
                try c.emit(.move, 0, r, base, 0);
            },
            .upvalue => |u| {
                try c.emit(.get_upvalue, 0, this, u, 0);
                try c.emit(.check_initialized, 1, this, 0, 0);
                try c.emit(.set_upvalue, 0, u, base, 0);
            },
            .global => return c.fail("'super' keyword unexpected here"),
        }
        const active = c.temp();
        try c.loadSpecial("%callee", active);
        try c.emit(.init_fields, 0, base, active, 0);
        return c.emit(.move, 0, dst, base, 0);
    }
    try c.callee(call.callee, base);
    try c.chainCheck(base, call.optional);
    if (try c.arguments(call.arguments)) |count| {
        c.position = n.pos;
        if (!call.optional and call.callee.data == .identifier and std.mem.eql(u8, call.callee.data.identifier, "eval") and !c.f.is_global) {
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var list: std.ArrayList(bytecode.EvalBinding) = .empty;
            var pf: ?*Function = c.f;
            while (pf) |ff| : (pf = ff.parent) {
                var sc = ff.scope;
                while (sc) |s| : (sc = s.parent) {
                    for (s.bindings.keys()) |bname| {
                        if (std.mem.eql(u8, bname, "this") or std.mem.eql(u8, bname, "%callee") or std.mem.eql(u8, bname, "new.target") or std.mem.eql(u8, bname, "arguments") or (bname.len > 0 and bname[0] == '%')) continue;
                        if (seen.contains(bname)) continue;
                        try seen.put(c.arena, bname, {});
                        const ref = try c.resolve(c.f, bname, null);
                        switch (ref.storage) {
                            .register => |r| {
                                var cs = c.f.scope;
                                while (cs) |cs_item| : (cs = cs_item.parent) if (r >= cs_item.base) {
                                    cs_item.captured = true;
                                    break;
                                };
                                try list.append(c.arena, .{ .name = bname, .from_register = true, .index = r });
                            },
                            .upvalue => |u| try list.append(c.arena, .{ .name = bname, .from_register = false, .index = u }),
                            .global => {},
                        }
                    }
                }
            }
            const env_id: u16 = @intCast(c.f.eval_envs.items.len);
            try c.f.eval_envs.append(c.arena, list.items);
            try c.emit(.direct_eval, @intCast(@min(count, 255)), dst, base, env_id);
        } else {
            try c.emit(.call, 0, dst, base, count);
        }
    } else {
        c.position = n.pos;
        try c.emit(.call_spread, 0, dst, base, 0);
    }
}

fn branch(c: *Compiler, n: *const Node, when: bool, out: *Jumps) Error!void {
    const mark = c.f.next_register;
    defer c.f.next_register = mark;
    switch (n.data) {
        .logical => |l| if (l.op != .nullish) {
            if ((l.op == .or_) == when) {
                try c.branch(l.left, when, out);
                return c.branch(l.right, when, out);
            }
            var skip: Jumps = .empty;
            try c.branch(l.left, !when, &skip);
            try c.branch(l.right, when, out);
            return c.land(&skip);
        },
        .unary => |u| if (u.op == .not) return c.branch(u.argument, !when, out),
        .true, .false => {
            if ((n.data == .true) == when) try c.jump(.jump, 0, out);
            return;
        },
        .binary => |b| {
            const op: ?Op = switch (b.op) {
                .lt => .jump_lt,
                .le => .jump_le,
                .gt => .jump_gt,
                .ge => .jump_ge,
                .seq, .sne => .jump_seq,
                .eq, .ne => .jump_eq,
                else => null,
            };
            if (op) |o| {
                const left = try c.stableOperand(b.left, b.right);
                const right = try c.operand(b.right);
                const negated = b.op == .sne or b.op == .ne;
                c.position = n.pos;
                try c.emit(o, @intFromBool(when != negated), left, right, 0);
                return c.jump(.data, 0, out);
            }
        },
        else => {},
    }
    const r = try c.operand(n);
    try c.jump(if (when) .jump_if_true else .jump_if_false, r, out);
}

const DestructureMode = StoreMode;

fn preparePlace(c: *Compiler, target: *const Node) Error!?Place {
    const inner = if (target.data == .default) target.data.default.target else target;
    return switch (inner.data) {
        .member, .index, .private_member => try c.place(inner),
        else => null,
    };
}

fn destructureInto(c: *Compiler, target: *const Node, src: Register, mode: DestructureMode, prepared: ?Place) Error!void {
    var p = prepared orelse return c.destructure(target, src, mode);
    if (target.data == .default) {
        var end: Jumps = .empty;
        try c.jump(.jump_if_defined, src, &end);
        try c.into(target.data.default.value, src);
        c.land(&end);
    }
    try c.storePlace(&p, src);
}

fn destructure(c: *Compiler, target: *const Node, src: Register, mode: DestructureMode) Error!void {
    const mark = c.f.next_register;
    defer c.f.next_register = mark;
    switch (target.data) {
        .identifier => |name| try c.store(name, src, mode),
        .member, .index, .private_member => {
            var p = try c.place(target);
            try c.storePlace(&p, src);
        },
        .default => |d| {
            const r = c.temp();
            try c.emit(.move, 0, r, src, 0);
            var end: Jumps = .empty;
            try c.jump(.jump_if_defined, r, &end);
            if (d.target.data == .identifier) try c.named(d.value, r, d.target.data.identifier) else try c.into(d.value, r);
            c.land(&end);
            try c.destructure(d.target, r, mode);
        },
        .object_pattern => |o| {
            c.position = target.pos;
            try c.emit(.require_object, 0, src, 0, 0);
            var keys: Register = 0;
            if (o.rest != null) {
                keys = @intCast(c.f.next_register);
                for (o.properties) |_| _ = c.temp();
            }
            for (o.properties, 0..) |p, i| {
                const inner = c.f.next_register;
                defer c.f.next_register = inner;
                const computed: ?Register = if (o.rest == null and p.key != .name) blk: {
                    const k = c.temp();
                    try c.loadKey(k, p.key);
                    if (p.key == .computed) try c.emit(.to_key, 0, k, k, 0);
                    break :blk k;
                } else null;
                if (o.rest != null) {
                    try c.loadKey(@intCast(keys + i), p.key);
                    if (p.key == .computed) try c.emit(.to_key, 0, @intCast(keys + i), @intCast(keys + i), 0);
                }
                const prepared = try c.preparePlace(p.target);
                const v = c.temp();
                if (o.rest == null and p.key == .name) {
                    try c.emitCached(.get_property, v, src, p.key.name);
                } else {
                    try c.emit(.get_index, 0, v, src, computed orelse @as(Register, @intCast(keys + i)));
                }
                try c.destructureInto(p.target, v, mode, prepared);
            }
            if (o.rest) |rest| {
                const prepared = try c.preparePlace(rest);
                const r = c.temp();
                try c.emit(.new_object, 0, r, 0, 0);
                try c.emit(.copy_properties, 1, r, src, keys);
                try c.emit(.data, 0, @intCast(o.properties.len), 0, 0);
                try c.destructureInto(rest, r, mode, prepared);
            }
        },
        .array_pattern => |a| {
            const base = c.temp();
            _ = c.temp();
            _ = c.temp();
            c.position = target.pos;
            try c.emit(.get_iterator, 0, base, src, 0);
            const start = c.here();
            for (a.items) |item| {
                const inner = c.f.next_register;
                defer c.f.next_register = inner;
                const prepared = if (item) |i| try c.preparePlace(i) else null;
                const v = c.temp();
                try c.emit(.iterator_step, 0, v, base, 0);
                if (item) |i| try c.destructureInto(i, v, mode, prepared);
            }
            if (a.rest) |rest| {
                const prepared = try c.preparePlace(rest);
                const v = c.temp();
                try c.emit(.iterator_step, 1, v, base, 0);
                try c.destructureInto(rest, v, mode, prepared);
            }
            const end = c.here();
            try c.emit(.iterator_close, 0, base, 0, 0);
            try c.closeOnThrow(base, start, end);
        },
        else => return c.fail("Invalid destructuring assignment target"),
    }
}

fn closeOnThrow(c: *Compiler, base: Register, start: u32, end: u32) Error!void {
    if (start == end) return;
    var over: Jumps = .empty;
    try c.jump(.jump, 0, &over);
    const exception = c.temp();
    try c.f.handlers.append(c.arena, .{ .start = start, .end = end, .target = c.here(), .register = exception, .is_catch = false });
    try c.emit(.iterator_close, 1, base, exception, 0);
    try c.emit(.rethrow, 0, exception, 0, 0);
    c.land(&over);
}

fn block(c: *Compiler, b: *const ast.Block) Error!void {
    var scope: Scope = undefined;
    c.pushScope(&scope);
    try c.declareLexicals(b.lexicals, false);
    try c.hoistFunctions(b);
    for (b.body) |s| try c.statement(s);
    try c.popScope();
}

fn labelsOf(c: *Compiler, n: *const Node) Error!struct { *const Node, []const []const u8 } {
    var labels: std.ArrayList([]const u8) = .empty;
    var it = n;
    while (it.data == .labeled) : (it = it.data.labeled.body) try labels.append(c.arena, it.data.labeled.label);
    return .{ it, labels.items };
}

fn statement(c: *Compiler, outer: *const Node) Error!void {
    const n, const labels = try c.labelsOf(outer);
    const mark = c.f.next_register;
    defer c.f.next_register = mark;
    c.position = n.pos;
    switch (n.data) {
        .for_, .for_in, .while_, .do_while => return c.loop(n, labels),
        .switch_ => return c.switchStatement(n, labels),
        else => {},
    }
    var target: Target = .{ .kind = .block, .labels = labels, .register = @intCast(mark), .parent = c.f.target };
    if (labels.len > 0) c.f.target = &target;
    defer if (labels.len > 0) {
        c.f.target = target.parent;
        c.land(&target.breaks);
    };
    switch (n.data) {
        .empty, .debugger => {},
        .expression => |e| if (c.f.completion) |r| try c.into(e, r) else try c.discard(e),
        .variables => |v| try c.variables(v),
        .function_declaration => |d| if (d.also_var and c.f.scope != null) {
            const r = c.localRegister(d.function.name) orelse return;
            if (c.f.scope.?.is_function) return;
            var scope = c.f.scope;
            while (scope) |s| : (scope = s.parent) if (s.bindings.fetchSwapRemove(d.function.name)) |kv| {
                defer s.bindings.putAssumeCapacity(kv.key, kv.value);
                try c.store(d.function.name, r, .assign);
                break;
            };
        },
        .class_declaration => |class| {
            const r = c.temp();
            try c.classExpression(class, r, class.name.?);
            try c.store(class.name.?, r, .initialize);
        },
        .export_default => |e| {
            const r = c.temp();
            try c.named(e, r, "default");
            try c.store("*default*", r, .initialize);
        },
        .block => |*b| try c.block(b),
        .if_ => |i| {
            var otherwise: Jumps = .empty;
            try c.branch(i.condition, false, &otherwise);
            try c.statement(i.then);
            if (i.otherwise) |o| {
                var end: Jumps = .empty;
                try c.jump(.jump, 0, &end);
                c.land(&otherwise);
                try c.statement(o);
                c.land(&end);
            } else c.land(&otherwise);
        },
        .return_ => |value| {
            const r = c.temp();
            if (value) |v| try c.into(v, r) else try c.loadConstant(r, .undefined);
            if (c.f.node.is_async and c.f.node.is_generator) try c.emit(.await, 0, r, r, 0);
            try c.emitReturn(r, c.f.target);
        },
        .break_ => |label| {
            var it = c.f.target;
            const found = while (it) |t| : (it = t.parent) {
                if (label) |l| {
                    if (hasLabel(t, l)) break t;
                } else if (t.kind == .loop or t.kind == .switch_) break t;
            } else return if (label) |l| c.failName("Undefined label '{s}'", l) else c.fail("Illegal break statement");
            try c.emitBreak(found, false, c.f.target);
        },
        .continue_ => |label| {
            var it = c.f.target;
            const found = while (it) |t| : (it = t.parent) {
                if (t.kind != .loop) continue;
                if (label) |l| {
                    if (hasLabel(t, l)) break t;
                } else break t;
            } else return if (label) |l| c.failName("Undefined label '{s}'", l) else c.fail("Illegal continue statement: no surrounding iteration statement");
            try c.emitBreak(found, true, c.f.target);
        },
        .throw => |e| {
            const r = try c.operand(e);
            c.position = n.pos;
            try c.emit(.throw, 0, r, 0, 0);
        },
        .try_ => try c.tryStatement(n),
        .with => |w| {
            var scope: Scope = undefined;
            c.pushScope(&scope);
            const name = try std.fmt.allocPrint(c.arena, "%with{d}", .{c.counter});
            c.counter += 1;
            const r = try c.declare(name, .{});
            try c.into(w.object, r);
            try c.emit(.to_object, 0, r, r, 0);
            scope.with = name;
            try c.statement(w.body);
            try c.popScope();
        },
        else => return c.fail("Unexpected statement"),
    }
}

fn hasLabel(t: *const Target, label: []const u8) bool {
    for (t.labels) |l| if (std.mem.eql(u8, l, label)) return true;
    return false;
}

fn emitBreak(c: *Compiler, target: *Target, is_continue: bool, from: ?*Target) Error!void {
    var it = from;
    while (it) |t| : (it = t.parent) {
        if (t == target) break;
        switch (t.kind) {
            .iterator => |i| try c.closeIterator(i.base, i.is_async),
            .finally => |*x| {
                try x.actions.append(c.arena, if (is_continue) .{ .continue_ = target } else .{ .break_ = target });
                try c.loadConstant(x.kind, .int(@intCast(x.actions.items.len)));
                try c.jump(.jump, 0, &x.entries);
                return;
            },
            else => {},
        }
    }
    if (c.f.next_register > target.register or c.f.scope != null) try c.emit(.close_upvalues, 0, target.register, 0, 0);
    try c.jump(.jump, 0, if (is_continue) &target.continues else &target.breaks);
}

fn closeIterator(c: *Compiler, base: Register, is_async: bool) Error!void {
    if (!is_async) return c.emit(.iterator_close, 0, base, 0, 0);
    const r = c.temp();
    try c.emit(.iterator_close, 2, base, r, 0);
    try c.emit(.await, 0, r, r, 0);
}

fn emitReturn(c: *Compiler, value: Register, from: ?*Target) Error!void {
    var it = from;
    while (it) |t| : (it = t.parent) switch (t.kind) {
        .iterator => |i| try c.closeIterator(i.base, i.is_async),
        .finally => |*x| {
            try x.actions.append(c.arena, .return_);
            try c.emit(.move, 0, x.value, value, 0);
            try c.loadConstant(x.kind, .int(@intCast(x.actions.items.len)));
            try c.jump(.jump, 0, &x.entries);
            return;
        },
        else => {},
    };
    if (c.f.node.kind == .derived_constructor) {
        var is_object: Jumps = .empty;
        try c.jump(.jump_if_defined, value, &is_object);
        try c.loadThis(value);
        c.land(&is_object);
    }
    try c.emit(.ret, 0, value, 0, 0);
}

fn variables(c: *Compiler, v: @FieldType(Node.Data, "variables")) Error!void {
    for (v.declarators) |d| {
        const mark = c.f.next_register;
        defer c.f.next_register = mark;
        c.position = d.target.pos;
        const mode: StoreMode = if (v.kind == .var_) .assign else .initialize;
        if (d.target.data == .identifier) {
            const name = d.target.data.identifier;
            const value = d.value orelse {
                if (v.kind == .var_) continue;
                const r = c.temp();
                try c.loadConstant(r, .undefined);
                try c.store(name, r, .initialize);
                continue;
            };
            const local = c.findLocal(name);
            if (local) |b| if (b.storage == .register and canWriteDirectly(value) and (v.kind != .var_ or !b.checked)) {
                const is_checked = b.checked;
                if (!is_checked or !b.always_check) {
                    try c.named(value, b.storage.register, name);
                    c.findLocal(name).?.checked = false;
                    continue;
                }
            };
            const r = c.temp();
            try c.named(value, r, name);
            try c.store(name, r, mode);
        } else {
            const r = c.temp();
            try c.into(d.value.?, r);
            try c.destructure(d.target, r, mode);
        }
    }
}

fn loop(c: *Compiler, n: *const Node, labels: []const []const u8) Error!void {
    switch (n.data) {
        .while_ => |w| {
            var target: Target = .{ .kind = .loop, .labels = labels, .register = @intCast(c.f.next_register), .parent = c.f.target };
            c.f.target = &target;
            const start = c.here();
            var exit: Jumps = .empty;
            try c.branch(w.condition, false, &exit);
            try c.statement(w.body);
            c.landAt(&target.continues, start);
            try c.jumpTo(.jump, 0, start);
            c.land(&exit);
            c.f.target = target.parent;
            c.land(&target.breaks);
        },
        .do_while => |w| {
            var target: Target = .{ .kind = .loop, .labels = labels, .register = @intCast(c.f.next_register), .parent = c.f.target };
            c.f.target = &target;
            const start = c.here();
            try c.statement(w.body);
            c.land(&target.continues);
            var exit: Jumps = .empty;
            try c.branch(w.condition, false, &exit);
            try c.jumpTo(.jump, 0, start);
            c.land(&exit);
            c.f.target = target.parent;
            c.land(&target.breaks);
        },
        .for_ => |l| {
            var scope: Scope = undefined;
            c.pushScope(&scope);
            try c.declareLexicals(l.lexicals, false);
            if (l.init) |i| if (i.data == .variables) try c.variables(i.data.variables) else try c.discard(i);
            var target: Target = .{ .kind = .loop, .labels = labels, .register = @intCast(c.f.next_register), .parent = c.f.target };
            c.f.target = &target;
            const start = c.here();
            var exit: Jumps = .empty;
            if (l.condition) |k| try c.branch(k, false, &exit);
            try c.statement(l.body);
            c.land(&target.continues);
            if (scope.captured) try c.emit(.close_upvalues, 0, scope.base, 0, 0);
            if (l.update) |u| try c.discard(u);
            try c.jumpTo(.jump, 0, start);
            c.land(&exit);
            c.f.target = target.parent;
            c.land(&target.breaks);
            try c.popScope();
        },
        .for_in => |l| try c.forIn(n, l, labels),
        else => unreachable,
    }
}

fn forIn(c: *Compiler, n: *const Node, l: @FieldType(Node.Data, "for_in"), labels: []const []const u8) Error!void {
    const base = c.temp();
    _ = c.temp();
    _ = c.temp();
    const value = c.temp();
    if (l.left.data == .variables) if (l.left.data.variables.declarators[0].value) |_| try c.variables(l.left.data.variables);
    {
        var scope: Scope = undefined;
        c.pushScope(&scope);
        try c.declareLexicals(l.lexicals, false);
        const r = try c.operand(l.right);
        c.position = l.right.pos;
        switch (l.kind) {
            .in => try c.emit(.for_in_start, 0, base, r, 0),
            .of => try c.emit(.get_iterator, 0, base, r, 0),
            .await_of => try c.emit(.get_iterator, 1, base, r, 0),
        }
        try c.popScope();
    }
    var target: Target = .{ .kind = .loop, .labels = labels, .register = @intCast(c.f.next_register), .parent = c.f.target };
    c.f.target = &target;
    var closer: Target = .{ .kind = .{ .iterator = .{ .base = base, .is_async = l.kind == .await_of } }, .parent = &target };
    const start = c.here();
    var exit: Jumps = .empty;
    c.position = n.pos;
    switch (l.kind) {
        .in => {
            try c.emit(.for_in_next, 0, value, base, 0);
            try c.jump(.data, 0, &exit);
        },
        .of => {
            try c.emit(.iterator_next, 0, value, base, 0);
            try c.jump(.data, 0, &exit);
        },
        .await_of => try c.asyncIteratorNext(base, value, &exit),
    }
    const body_start = c.here();
    if (l.kind != .in) c.f.target = &closer;
    var continues: Target = .{ .kind = .loop, .labels = labels, .register = target.register, .parent = c.f.target };
    var scope: Scope = undefined;
    c.pushScope(&scope);
    try c.declareLexicals(l.lexicals, false);
    if (l.left.data == .variables) {
        const v = l.left.data.variables;
        try c.destructure(v.declarators[0].target, value, if (v.kind == .var_) .assign else .initialize);
    } else try c.destructure(l.left, value, .assign);
    var inner: Target = .{ .kind = .loop, .labels = labels, .register = target.register, .parent = c.f.target };
    _ = &continues;
    c.f.target = &inner;
    try c.statement(l.body);
    c.f.target = inner.parent;
    c.land(&inner.continues);
    try c.popScope();
    try c.jumpTo(.jump, 0, start);
    if (inner.breaks.items.len > 0) {
        c.land(&inner.breaks);
        if (l.kind != .in) try c.closeIterator(base, l.kind == .await_of);
        try c.jump(.jump, 0, &target.breaks);
    }
    const body_end = c.here();
    if (l.kind != .in) try c.closeOnThrow(base, body_start, body_end);
    c.f.target = target.parent;
    c.land(&exit);
    c.land(&target.breaks);
    c.land(&target.continues);
}

fn switchStatement(c: *Compiler, n: *const Node, labels: []const []const u8) Error!void {
    const s = n.data.switch_;
    const value = c.temp();
    try c.into(s.discriminant, value);
    var scope: Scope = undefined;
    c.pushScope(&scope);
    try c.declareLexicals(s.scope.lexicals, true);
    try c.hoistFunctions(&s.scope);
    var target: Target = .{ .kind = .switch_, .labels = labels, .register = @intCast(c.f.next_register), .parent = c.f.target };
    c.f.target = &target;
    const entries = try c.arena.alloc(Jumps, s.cases.len);
    var default: ?usize = null;
    for (s.cases, entries, 0..) |case, *entry, i| {
        entry.* = .empty;
        const condition = case.condition orelse {
            default = i;
            continue;
        };
        const mark = c.f.next_register;
        const r = try c.operand(condition);
        try c.emit(.jump_seq, 1, value, r, 0);
        try c.jump(.data, 0, entry);
        c.f.next_register = mark;
    }
    try c.jump(.jump, 0, if (default) |d| &entries[d] else &target.breaks);
    for (s.cases, entries) |case, *entry| {
        c.land(entry);
        for (case.body) |b| try c.statement(b);
    }
    c.f.target = target.parent;
    c.land(&target.breaks);
    try c.popScope();
}

fn tryStatement(c: *Compiler, n: *const Node) Error!void {
    const t = n.data.try_;
    var finally: Target = .{ .kind = .{ .finally = .{ .kind = 0, .value = 0 } }, .parent = c.f.target };
    if (t.finalizer != null) {
        finally.kind.finally.kind = c.temp();
        finally.kind.finally.value = c.temp();
        c.f.target = &finally;
    }
    const start = c.here();
    try c.block(&t.block);
    var end: Jumps = .empty;
    const block_end = c.here();
    if (t.handler) |*handler| {
        try c.jump(.jump, 0, &end);
        const exception = c.temp();
        if (block_end > start) try c.f.handlers.append(c.arena, .{ .start = start, .end = block_end, .target = c.here(), .register = exception, .is_catch = true });
        var scope: Scope = undefined;
        c.pushScope(&scope);
        if (t.parameter) |p| {
            if (p.data == .identifier) {
                const r = try c.declare(p.data.identifier, .{});
                try c.emit(.move, 0, r, exception, 0);
            } else {
                for (t.parameter_names) |l| _ = try c.declare(l.name, .{ .checked = true });
                try c.destructure(p, exception, .initialize);
            }
        }
        try c.block(handler);
        try c.popScope();
        c.land(&end);
    }
    const finalizer = if (t.finalizer) |*f| f else return;
    const x = &finally.kind.finally;
    c.f.target = finally.parent;
    try c.loadConstant(x.kind, .int(0));
    try c.jump(.jump, 0, &x.entries);
    const protected_end = c.here();
    if (protected_end > start) try c.f.handlers.append(c.arena, .{ .start = start, .end = protected_end, .target = c.here(), .register = x.value, .is_catch = false });
    try c.loadConstant(x.kind, .int(-1));
    c.land(&x.entries);
    const completion = c.f.completion;
    if (completion != null) c.f.completion = c.temp();
    try c.block(finalizer);
    c.f.completion = completion;
    const r = c.temp();
    var normal: Jumps = .empty;
    try c.jump(.jump_if_false, x.kind, &normal);
    for (x.actions.items, 1..) |action, i| {
        var next: Jumps = .empty;
        try c.loadConstant(r, .int(@intCast(i)));
        try c.emit(.jump_seq, 0, x.kind, r, 0);
        try c.jump(.data, 0, &next);
        switch (action) {
            .break_ => |target| try c.emitBreak(target, false, c.f.target),
            .continue_ => |target| try c.emitBreak(target, true, c.f.target),
            .return_ => try c.emitReturn(x.value, c.f.target),
        }
        c.land(&next);
    }
    try c.emit(.rethrow, 0, x.value, 0, 0);
    c.land(&normal);
}

fn closure(c: *Compiler, node: *const ast.Function, dst: Register, name: []const u8) Error!void {
    const position = c.position;
    const code = try c.function(node, name);
    c.position = position;
    try c.emitWide(.closure, 0, dst, @intCast(c.f.functions.items.len));
    try c.f.functions.append(c.arena, code);
}

fn function(c: *Compiler, node: *const ast.Function, name: []const u8) Error!*Code {
    var f: Function = .{ .parent = c.f, .node = node };
    c.f = &f;
    defer c.f = f.parent.?;
    var self_scope: Scope = .{ .base = 0, .parent = null };
    var scope: Scope = .{ .base = 0, .parent = null, .is_function = true };
    for (node.parameters) |_| _ = c.temp();
    const own_name = node.is_expression and node.name.len > 0 and node.kind == .normal;
    if (own_name) {
        f.scope = &self_scope;
        const r = try c.declare(node.name, .{ .constant = true, .silent = true });
        try c.emit(.load_callee, 0, r, 0, 0);
        scope.parent = &self_scope;
        scope.base = @intCast(f.next_register);
        self_scope.base = r;
        if (r > 0) self_scope.base = r;
    }
    f.scope = &scope;
    if (node.kind != .arrow) try c.declareSpecials(node);
    if (node.uses_arguments and node.kind != .arrow) {
        var shadowed = false;
        for (node.parameters) |p| shadowed = shadowed or (p.data == .identifier and std.mem.eql(u8, p.data.identifier, "arguments"));
        if (!shadowed) {
            const r = try c.declare("arguments", .{});
            try c.emit(.create_arguments, 0, r, 0, 0);
        }
    }
    if (node.simple_parameters) {
        scope.base = 0;
        for (node.parameters, 0..) |p, i| try scope.bindings.put(c.arena, p.data.identifier, .{ .name = p.data.identifier, .storage = .{ .register = @intCast(i) } });
    } else {
        for (node.parameters) |p| try c.declareNames(if (p.data == .spread) p.data.spread else p);
        for (node.parameters, 0..) |p, i| {
            const r: Register = @intCast(i);
            if (p.data == .spread) {
                try c.emit(.create_rest, 0, r, r, 0);
                try c.destructure(p.data.spread, r, .initialize);
            } else try c.destructure(p, r, .initialize);
        }
    }
    for (node.variables) |v| {
        if (scope.bindings.contains(v)) continue;
        try c.loadConstant(try c.declare(v, .{}), .undefined);
    }
    try c.declareLexicals(node.body.lexicals, false);
    try c.hoistFunctions(&node.body);
    if (node.is_generator) try c.emit(.initial_yield, 0, 0, 0, 0);
    if (node.kind == .constructor) {
        const callee_register = c.temp();
        try c.emit(.load_callee, 0, callee_register, 0, 0);
        const this = c.temp();
        try c.emit(.load_this, 0, this, 0, 0);
        try c.emit(.init_fields, 0, this, callee_register, 0);
    }
    if (node.expression_body) {
        const r = c.temp();
        try c.into(node.body.body[0], r);
        try c.emit(.ret, 0, r, 0, 0);
    } else {
        for (node.body.body) |s| try c.statement(s);
        const r = c.temp();
        try c.loadConstant(r, .undefined);
        try c.emitReturn(r, null);
    }
    return c.finish(&f, name);
}

fn declareSpecials(c: *Compiler, node: *const ast.Function) Error!void {
    if (node.kind == .derived_constructor) {
        _ = try c.declare("this", .{ .checked = true, .always_check = true });
    } else if (node.uses_this) try c.emit(.load_this, 0, try c.declare("this", .{}), 0, 0);
    if (node.uses_super or node.kind == .derived_constructor) {
        try c.emit(.load_new_target, 0, try c.declare("new.target", .{}), 0, 0);
        try c.emit(.load_callee, 0, try c.declare("%callee", .{}), 0, 0);
    }
}

fn declareNames(c: *Compiler, target: *const Node) Error!void {
    switch (target.data) {
        .identifier => |name| _ = try c.declare(name, .{ .checked = true }),
        .array_pattern => |a| {
            for (a.items) |item| if (item) |i| try c.declareNames(i);
            if (a.rest) |r| try c.declareNames(r);
        },
        .object_pattern => |o| {
            for (o.properties) |p| try c.declareNames(p.target);
            if (o.rest) |r| try c.declareNames(r);
        },
        .default => |d| try c.declareNames(d.target),
        else => {},
    }
}

fn defaultConstructor(c: *Compiler, class: *const ast.Class) Error!*const ast.Function {
    const f = try c.arena.create(ast.Function);
    f.* = .{ .kind = if (class.parent != null) .derived_constructor else .constructor, .strict = true, .start = class.start, .end = class.end };
    if (class.parent == null) return f;
    const nodes = try c.arena.alloc(Node, 6);
    nodes[0] = .{ .pos = class.start, .data = .{ .identifier = "args" } };
    nodes[1] = .{ .pos = class.start, .data = .{ .spread = &nodes[0] } };
    nodes[2] = .{ .pos = class.start, .data = .super };
    nodes[3] = .{ .pos = class.start, .data = .{ .call = .{ .callee = &nodes[2], .arguments = try c.arena.dupe(*Node, &.{&nodes[1]}), .optional = false } } };
    nodes[4] = .{ .pos = class.start, .data = .{ .expression = &nodes[3] } };
    f.parameters = try c.arena.dupe(*Node, &.{&nodes[1]});
    f.simple_parameters = false;
    f.uses_this = true;
    f.uses_super = true;
    f.body = .{ .body = try c.arena.dupe(*Node, &.{&nodes[4]}) };
    return f;
}

fn classExpression(c: *Compiler, class: *const ast.Class, dst: Register, name: []const u8) Error!void {
    var scope: Scope = undefined;
    c.pushScope(&scope);
    if (class.name) |own| _ = try c.declare(own, .{ .constant = true, .checked = true });
    for (class.members) |m| if (m.key == .private) {
        const full = try std.fmt.allocPrint(c.arena, "#{s}", .{m.key.private});
        if (scope.bindings.contains(full)) {
            if (m.kind != .get and m.kind != .set) return c.failName("Identifier '{s}' has already been declared", full);
            continue;
        }
        const r = try c.declare(full, .{ .constant = true });
        try c.emitWide(.new_private_name, 0, r, try c.constant(.string(try c.atom(full))));
    };
    const constructor = c.temp();
    const prototype = c.temp();
    const parent = c.temp();
    if (class.parent) |p| try c.into(p, parent);
    const code = try c.function(class.constructor orelse try c.defaultConstructor(class), name);
    code.start = class.start;
    code.end = class.end;
    c.position = class.start;
    try c.emit(.class, @intFromBool(class.parent != null), constructor, parent, 0);
    try c.emitWide(.data, 0, 0, @intCast(c.f.functions.items.len));
    try c.f.functions.append(c.arena, code);

    const key_names = try c.arena.alloc(?[]const u8, class.members.len);
    var has_instance = false;
    var has_static = false;
    for (class.members, key_names) |m, *key_name| {
        key_name.* = null;
        const target = if (m.static) constructor else prototype;
        const mark = c.f.next_register;
        defer c.f.next_register = mark;
        const flags: u8 = switch (m.kind) {
            .get => method_getter,
            .set => method_setter,
            else => 0,
        };
        switch (m.kind) {
            .method, .get, .set => {
                if (m.key == .private) {
                    if (m.static) has_static = true else has_instance = true;
                    const full = try std.fmt.allocPrint(c.arena, "%{s}{s}", .{ switch (m.kind) {
                        .get => "get ",
                        .set => "set ",
                        else => "",
                    }, m.key.private });
                    key_name.* = full;
                    continue;
                }
                try c.method(target, m.key, m.value.?.data.function, flags);
            },
            .field => {
                if (m.static) has_static = true else has_instance = true;
                if (m.key == .computed) key_name.* = try std.fmt.allocPrint(c.arena, "%key{d}", .{c.counter});
                c.counter += 1;
            },
            .static_block => has_static = true,
        }
    }
    for (class.members, key_names) |m, key_name| if (key_name) |own| {
        const r = try c.declare(own, .{});
        if (m.kind == .field) try c.loadKey(r, m.key) else {
            try c.closure(m.value.?.data.function, r, m.value.?.data.function.name);
            try c.emit(.set_home, 0, r, if (m.static) constructor else prototype, 0);
        }
    };
    if (class.name) |own| try c.store(own, constructor, .initialize);
    if (has_instance) {
        const r = c.temp();
        try c.fieldsFunction(class, key_names, false, r);
        try c.emit(.set_home, 0, r, prototype, 0);
        try c.emit(.set_fields, 0, constructor, r, 0);
    }
    if (has_static) {
        const r = c.temp();
        const this = c.temp();
        try c.fieldsFunction(class, key_names, true, r);
        try c.emit(.set_home, 0, r, constructor, 0);
        try c.emit(.move, 0, this, constructor, 0);
        try c.emit(.call, 0, r, r, 0);
    }
    try c.emit(.move, 0, dst, constructor, 0);
    if (scope.captured) try c.emit(.close_upvalues, 0, scope.base, 0, 0);
    scope.captured = false;
    try c.popScope();
}

fn fieldsFunction(c: *Compiler, class: *const ast.Class, key_names: []const ?[]const u8, static: bool, dst: Register) Error!void {
    const node = try c.arena.create(ast.Function);
    node.* = .{ .kind = .method, .strict = true, .uses_this = true, .uses_super = true, .start = class.start, .end = class.start };
    var f: Function = .{ .parent = c.f, .node = node };
    c.f = &f;
    var scope: Scope = .{ .base = 0, .parent = null };
    f.scope = &scope;
    try c.declareSpecials(node);
    const this = c.localRegister("this").?;
    for ([_]bool{ true, false }) |methods| for (class.members, key_names) |m, key_name| {
        if (m.static != static) continue;
        const is_method = m.kind == .method or m.kind == .get or m.kind == .set;
        if (is_method != methods) continue;
        const mark = c.f.next_register;
        defer c.f.next_register = mark;
        const key = c.temp();
        const value = c.temp();
        if (is_method) {
            const own = key_name orelse continue;
            try c.loadPrivate(m.key.private, key);
            try c.load(own, value, false);
            try c.emit(.define_private, switch (m.kind) {
                .get => method_getter,
                .set => method_setter,
                else => 8,
            }, this, key, value);
            continue;
        }
        if (m.kind == .static_block) {
            const base = value;
            const receiver = c.temp();
            try c.closure(m.value.?.data.function, base, "");
            try c.emit(.set_home, 0, base, this, 0);
            try c.emit(.move, 0, receiver, this, 0);
            try c.emit(.call, 0, base, base, 0);
            continue;
        }
        if (m.key == .private) try c.loadPrivate(m.key.private, key) else if (key_name) |own| try c.load(own, key, false) else try c.loadKey(key, m.key);
        if (m.value) |v| switch (m.key) {
            .name => |name| try c.named(v, value, name),
            .private => |name| try c.named(v, value, try std.fmt.allocPrint(c.arena, "#{s}", .{name})),
            else => {
                try c.into(v, value);
                if (v.data == .function and v.data.function.name.len == 0) try c.emit(.set_name, 0, value, key, 0);
            },
        } else try c.loadConstant(value, .undefined);
        try c.emit(if (m.key == .private) .define_private else .define_index, 0, this, key, value);
    };
    const r = c.temp();
    try c.loadConstant(r, .undefined);
    try c.emit(.ret, 0, r, 0, 0);
    const code = try c.finish(&f, "");
    c.f = f.parent.?;
    try c.emitWide(.closure, 0, dst, @intCast(c.f.functions.items.len));
    try c.f.functions.append(c.arena, code);
}
