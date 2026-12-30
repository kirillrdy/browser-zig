const std = @import("std");
const platform = @import("../platform.zig");
const Allocator = std.mem.Allocator;
const Arena = @import("../Arena.zig");
const Budget = @import("Budget.zig");
const Heap = @import("Heap.zig");
const Value = @import("value.zig").Value;
const string = @import("string.zig");
const String = string.String;
const Symbol = string.Symbol;
const object = @import("object.zig");
const Object = object.Object;
const Shape = object.Shape;
const Flags = object.Flags;
const Accessor = object.Accessor;
const bytecode = @import("bytecode.zig");
const Code = bytecode.Code;
const Closure = bytecode.Closure;
const Upvalue = bytecode.Upvalue;
const Cache = bytecode.Cache;
pub const Realm = @import("Realm.zig");
const BigInt = @import("bigint.zig").BigInt;
const number = @import("number.zig");
const function = @import("function.zig");
const generator = @import("generator.zig");
const Generator = generator.Generator;
const promise = @import("promise.zig");
const typed_array = @import("typed_array.zig");
const proxy = @import("proxy.zig");
const Module = @import("Module.zig");
const interpreter = @import("interpreter.zig");
const native = @import("jit.zig");

const Vm = @This();

pub const Error = error{ JsException, OutOfMemory, Terminated };
pub const Call = function.Call;

gpa: Allocator,
heap: Heap,
atoms: string.Atoms = .{},
names: [name_count]Value = undefined,
symbols: [symbol_count]*Symbol = undefined,
symbol_registry: std.AutoHashMapUnmanaged(*String, *Symbol) = .empty,
single_characters: [256]*String = undefined,
stack: []Value,
stack_top: usize = 0,
frames: []Frame,
depth: u32 = 0,
exception: Value = .undefined,
realm: *Realm = undefined,
jobs: std.ArrayList(promise.Job) = .empty,
job_index: usize = 0,
native_base: usize = 0,
native_limit: usize = 0,
roots: std.ArrayList(Value) = .empty,
root_slots: std.ArrayList(u32) = .empty,
persistent: std.ArrayList(Value) = .empty,
interrupt: bool = false,
random: std.Random.DefaultPrng = .init(0x2545F4914F6CDD1D),
ready: bool = false,
has_realm: bool = false,
timezone: ?std.tz.Tz = null,
timezone_name: []const u8 = "UTC",
host: Host = .{},
regexp_cache: @import("regexp.zig").Cache = .empty,
regexp_scratch: @import("Pattern.zig").Scratch = .{},
guarded: std.ArrayList(*const std.ArrayList(Value)) = .empty,
joining: std.ArrayList(*Object) = .empty,
lookups: [16384]Lookup = undefined,
function_shapes: [2]Growth = @splat(.{}),
result_shape: Growth = .{},
absent: ?*Object = null,
realm_count: u32 = 0,
global_epochs: u32 = 0,
wasm: @import("../wasm/store.zig").State,
jit: native.State = .{},

pub const Growth = struct { from: ?*Shape = null, to: *Shape = undefined };

pub const Host = struct {
    context: ?*anyopaque = null,
    trace: ?*const fn (*anyopaque, *Heap) void = null,
    after_mark: ?*const fn (*anyopaque) void = null,
    unhandled_rejection: ?*const fn (*anyopaque, *Vm, *Object) void = null,
    import: ?*const fn (*anyopaque, *Vm, *Closure, []const u8) Error!Value = null,
    import_meta: ?*const fn (*anyopaque, *Vm, *Module) Error!Value = null,
    now_ms: ?*const fn (*anyopaque) f64 = null,
    job_queued: ?*const fn (*anyopaque) void = null,
};

pub const Frame = struct {
    code: *Code,
    closure: *Closure,
    callee: *Object,
    registers: [*]Value,
    pc: u32 = 0,
    destination: u16 = 0,
    is_entry: bool,
    is_construct: bool = false,
    this: Value,
    new_target: Value,
    arguments: []const Value,
    generator: ?*Generator = null,
    upvalues: ?*Upvalue = null,
    previous_top: usize,
    previous_realm: *Realm,
    resume_mode: ResumeMode = .next,
    resume_value: Value = .undefined,
    upvalue_table: [*]*Upvalue,
    return_address: usize = 0,

    pub const ResumeMode = enum(u8) { next, throw, return_ };
};

pub const Name = enum {
    // zig fmt: off
    empty, length, prototype, constructor, name, message, stack, cause, errors, value, done, next, get, set,
    enumerable, configurable, writable, then, callee, index, input, groups, indices, raw, toString, valueOf, toJSON, @"return", throw,
    lastIndex, source, flags, exec, global, ignoreCase, multiline, dotAll, unicode, unicodeSets, sticky, hasIndices, join,
    undefined, object, boolean, number, string, symbol, bigint, function, @"true", @"false", @"null",
    apply, construct, defineProperty, deleteProperty, getOwnPropertyDescriptor, getPrototypeOf, has, isExtensible, ownKeys,
    preventExtensions, setPrototypeOf, proxy, revoke, resolve, reject, promise, status, reason, fulfilled, rejected,
    default, url, add, size, keys, __proto__, NaN, Infinity,
    // zig fmt: on
};
const name_count = @typeInfo(Name).@"enum".field_names.len;

pub const WellKnown = enum {
    iterator,
    asyncIterator,
    hasInstance,
    toPrimitive,
    toStringTag,
    species,
    isConcatSpreadable,
    unscopables,
    match,
    matchAll,
    replace,
    search,
    split,
};
const symbol_count = @typeInfo(WellKnown).@"enum".field_names.len;

pub const max_depth = 12000;

pub const Options = struct {
    stack_size: usize = 1 << 20,
    least_threshold: usize = Heap.usual_threshold,
    marking: ?Allocator = null,
    budget: ?*Budget = null,
};

pub fn create(gpa: Allocator) Allocator.Error!*Vm {
    return createWith(gpa, .{});
}

pub fn createWith(gpa: Allocator, options: Options) Allocator.Error!*Vm {
    const vm = try gpa.create(Vm);
    errdefer gpa.destroy(vm);
    const heap: Heap = .{ .gpa = gpa, .marking = options.marking orelse gpa, .least_threshold = options.least_threshold, .threshold = options.least_threshold, .budget = options.budget };
    vm.* = .{ .gpa = gpa, .heap = heap, .stack = &.{}, .frames = &.{}, .wasm = .{ .types = .{ .gpa = gpa } } };
    @memset(&vm.lookups, .{});
    errdefer vm.release();
    vm.stack = try gpa.alloc(Value, options.stack_size);
    @memset(vm.stack, .undefined);
    vm.frames = try gpa.alloc(Frame, max_depth + 16);
    inline for (@typeInfo(Name).@"enum".field_names, 0..) |field, i| {
        vm.names[i] = .string(try vm.internLatin1(if (i == 0) "" else field));
    }
    inline for (@typeInfo(WellKnown).@"enum".field_names, 0..) |field, i| {
        const s = try vm.heap.create(Symbol);
        s.* = .{ .description = try vm.internLatin1("Symbol." ++ field) };
        vm.symbols[i] = s;
    }
    for (0..256) |c| vm.single_characters[c] = try vm.internLatin1(&.{@intCast(c)});
    vm.regexp_scratch.stopped = &vm.interrupt;
    vm.enterNative();
    vm.ready = true;
    return vm;
}

pub fn destroy(vm: *Vm) void {
    const gpa = vm.gpa;
    vm.release();
    gpa.destroy(vm);
}

fn release(vm: *Vm) void {
    const gpa = vm.gpa;
    vm.heap.deinit();
    vm.jit.deinit(gpa);
    vm.wasm.deinit();
    vm.atoms.deinit(gpa);
    vm.symbol_registry.deinit(gpa);
    vm.jobs.deinit(gpa);
    vm.roots.deinit(gpa);
    vm.regexp_cache.deinit(gpa);
    vm.regexp_scratch.deinit(gpa);
    vm.guarded.deinit(gpa);
    vm.joining.deinit(gpa);
    vm.root_slots.deinit(gpa);
    vm.persistent.deinit(gpa);
    gpa.free(vm.stack);
    gpa.free(vm.frames);
}

pub fn stop(vm: *Vm) void {
    @atomicStore(bool, &vm.interrupt, true, .seq_cst);
    @atomicStore(usize, &vm.jit.stack_limit, 0, .seq_cst);
}

pub inline fn isStopped(vm: *const Vm) bool {
    return @atomicLoad(bool, &vm.interrupt, .monotonic);
}

pub inline fn poll(vm: *const Vm) error{Terminated}!void {
    if (vm.isStopped()) {
        @branchHint(.cold);
        return error.Terminated;
    }
}

pub fn enterNative(vm: *Vm) void {
    const here = @frameAddress();
    vm.native_base = @min(here + 4096, platform.stackTop());
    vm.native_limit = here -| (6 << 20);
}

pub fn name(vm: *const Vm, n: Name) Value {
    return vm.names[@backingInt(n)];
}

pub fn wellKnown(vm: *const Vm, s: WellKnown) Value {
    return .symbol(vm.symbols[@backingInt(s)]);
}

pub fn internLatin1(vm: *Vm, text: []const u8) Allocator.Error!*String {
    return vm.atoms.internSlice(&vm.heap, .{ .narrow = text });
}

pub fn intern(vm: *Vm, text: []const u8) Allocator.Error!*String {
    for (text) |c| if (c >= 0x80) return vm.atoms.intern(&vm.heap, try .fromUtf8(&vm.heap, text));
    return vm.internLatin1(text);
}

pub fn keyFrom(vm: *Vm, text: []const u8) Allocator.Error!Value {
    if (string.arrayIndex(.{ .narrow = text })) |i| return .int(i);
    return .string(try vm.intern(text));
}

pub fn newString(vm: *Vm, text: []const u8) Allocator.Error!Value {
    if (text.len == 1 and text[0] < 0x80) return .string(vm.single_characters[text[0]]);
    return .string(try .fromUtf8(&vm.heap, text));
}

pub fn newStringSlice(vm: *Vm, text: String.Slice) Allocator.Error!Value {
    if (text.len() == 0) return vm.name(.empty);
    if (text.len() == 1 and text.at(0) < 256) return .string(vm.single_characters[text.at(0)]);
    return .string(try .fromSlice(&vm.heap, text));
}

pub fn utf8(vm: *Vm, gpa: Allocator, v: Value) Error![]u8 {
    const s = try vm.toString(v);
    return s.toUtf8(&vm.heap, gpa);
}

pub fn root(vm: *Vm, v: Value) Allocator.Error!u32 {
    if (vm.root_slots.pop()) |i| {
        vm.roots.items[i] = v;
        return i;
    }
    try vm.roots.append(vm.gpa, v);
    try vm.root_slots.ensureTotalCapacity(vm.gpa, vm.roots.capacity);
    return @intCast(vm.roots.items.len - 1);
}

pub fn guard(vm: *Vm, list: *const std.ArrayList(Value)) Allocator.Error!void {
    try vm.guarded.append(vm.gpa, list);
}

pub fn unguard(vm: *Vm) void {
    _ = vm.guarded.pop();
}

pub fn unroot(vm: *Vm, i: u32) void {
    vm.roots.items[i] = .undefined;
    vm.root_slots.appendAssumeCapacity(i);
}

pub noinline fn collect(vm: *Vm) void {
    const h = &vm.heap;
    if (h.collecting) return;
    h.collecting = true;
    defer h.collecting = false;
    h.markAll(&vm.names);
    h.markOptional(vm.absent);
    for (vm.symbols) |s| h.markCell(s);
    for (vm.single_characters) |s| h.markCell(s);
    var registry = vm.symbol_registry.iterator();
    while (registry.next()) |e| {
        h.markCell(e.key_ptr.*);
        h.markCell(e.value_ptr.*);
    }
    h.markAll(vm.stack[0..vm.stack_top]);
    @memset(vm.stack[vm.stack_top..@min(vm.stack.len, vm.stack_top + 4096)], .undefined);
    for (vm.frames[0..vm.depth]) |*f| {
        h.markCell(f.code);
        h.markCell(f.closure);
        h.markCell(f.callee);
        h.mark(f.this);
        h.mark(f.new_target);
        h.mark(f.resume_value);
        h.markAll(f.arguments);
        h.markOptional(f.generator);
        h.markCell(f.previous_realm);
        var u = f.upvalues;
        while (u) |x| : (u = x.next) h.markCell(x);
    }
    vm.wasm.trace(h);
    h.mark(vm.exception);
    if (vm.has_realm) h.markCell(vm.realm);
    h.markAll(vm.roots.items);
    h.markAll(vm.persistent.items);
    for (vm.guarded.items) |list| h.markAll(list.items);
    var cached = vm.regexp_cache.iterator();
    while (cached.next()) |e| {
        h.markCell(e.key_ptr[0]);
        h.markCell(e.key_ptr[1]);
        h.markCell(e.value_ptr.*);
    }
    for (vm.jobs.items[vm.job_index..]) |*job| job.trace(h);
    if (vm.host.trace) |f| f(vm.host.context.?, h);
    markNativeStack(h, vm.native_base);
    h.drain();
    if (vm.host.after_mark) |f| f(vm.host.context.?);
    vm.forgetDead();
    vm.atoms.dropDead();
    h.sweep();
}

fn forgetDead(vm: *Vm) void {
    for (&vm.lookups) |*l| {
        const shape = l.shape orelse continue;
        const holder_lives = if (l.holder) |o| Heap.isMarked(o) else true;
        if (!Heap.isMarked(shape) or !holder_lives or !Heap.valueIsLive(l.key)) l.* = .{};
    }
    for ([_]*Growth{ &vm.function_shapes[0], &vm.function_shapes[1], &vm.result_shape }) |g| {
        const from = g.from orelse continue;
        if (!Heap.isMarked(from) or !Heap.isMarked(g.to)) g.* = .{};
    }
}

noinline fn markNativeStack(h: *Heap, base: usize) void {
    var registers: [6]usize = @splat(0);
    if (@import("builtin").cpu.arch == .x86_64) {
        registers[0] = asm volatile (""
            : [out] "={rbx}" (-> usize),
        );
        registers[1] = asm volatile ("movq %%rbp, %[out]"
            : [out] "=r" (-> usize),
        );
        registers[2] = asm volatile (""
            : [out] "={r12}" (-> usize),
        );
        registers[3] = asm volatile (""
            : [out] "={r13}" (-> usize),
        );
        registers[4] = asm volatile (""
            : [out] "={r14}" (-> usize),
        );
        registers[5] = asm volatile (""
            : [out] "={r15}" (-> usize),
        );
    }
    for (registers) |r| h.markConservatively(r);
    var address = std.mem.alignBackward(usize, @intFromPtr(&registers), 8);
    while (address < base) : (address += 8) h.markConservatively(@as(*const usize, @ptrFromInt(address)).*);
}

pub fn throw(vm: *Vm, v: Value) Error {
    vm.exception = v;
    return error.JsException;
}

pub const ErrorKind = enum { error_, type_error, range_error, syntax_error, reference_error, eval_error, uri_error, compile_error, link_error, runtime_error };

pub fn throwError(vm: *Vm, kind: ErrorKind, comptime format: []const u8, args: anytype) Error {
    @branchHint(.cold);
    const text = try std.fmt.allocPrint(vm.gpa, format, args);
    defer vm.gpa.free(text);
    return vm.throw(.object(try vm.newError(kind, text)));
}

pub fn throwType(vm: *Vm, comptime format: []const u8, args: anytype) Error {
    @branchHint(.cold);
    return vm.throwError(.type_error, format, args);
}

pub fn throwRange(vm: *Vm, comptime format: []const u8, args: anytype) Error {
    @branchHint(.cold);
    return vm.throwError(.range_error, format, args);
}

pub fn newError(vm: *Vm, kind: ErrorKind, message: []const u8) Error!*Object {
    const o = try vm.newObjectFrom(switch (kind) {
        .error_ => .error_prototype,
        inline else => |k| @field(Realm.Intrinsic, @tagName(k) ++ "_prototype"),
    }, .error_);
    o.data = .{ .value = .undefined };
    try o.addProperty(&vm.heap, vm.name(.message), try vm.newString(message), .method);
    try vm.captureStack(o);
    return o;
}

pub fn captureStack(vm: *Vm, o: *Object) Error!void {
    var w: std.Io.Writer.Allocating = .init(vm.gpa);
    defer w.deinit();
    const saved = vm.exception;
    const title = vm.errorTitle(o) catch |err| switch (err) {
        error.JsException => blk: {
            vm.exception = saved;
            break :blk vm.name(.empty);
        },
        else => return err,
    };
    const text = try title.asString().toUtf8(&vm.heap, vm.gpa);
    defer vm.gpa.free(text);
    w.writer.writeAll(text) catch return error.OutOfMemory;
    var i = vm.depth;
    var shown: u32 = 0;
    while (i > 0 and shown < vm.realm.stack_trace_limit) : (shown += 1) {
        i -= 1;
        const f = &vm.frames[i];
        const at = f.code.source.location(if (f.code.positions.len > 0) f.code.positions[@min(f.pc -| 1, f.code.positions.len - 1)] else 0);
        const own = try f.code.name.toUtf8(&vm.heap, vm.gpa);
        defer vm.gpa.free(own);
        w.writer.print("\n    at {s} ({s}:{d}:{d})", .{ if (own.len > 0) own else "<anonymous>", f.code.source.url, at.line, at.column }) catch return error.OutOfMemory;
    }
    const key = vm.name(.stack);
    const s = try vm.newString(w.written());
    if (o.shape.find(key)) |e| o.slot(e.slot).* = s else try o.addProperty(&vm.heap, key, s, .method);
}

pub fn errorTitle(vm: *Vm, o: *Object) Error!Value {
    const own_name = try vm.get(.object(o), vm.name(.name));
    const message = try vm.get(.object(o), vm.name(.message));
    const a = if (own_name == .undefined) try vm.newString("Error") else Value.string(try vm.toString(own_name));
    const b = if (message == .undefined) vm.name(.empty) else Value.string(try vm.toString(message));
    if (a.asString().len == 0) return b;
    if (b.asString().len == 0) return a;
    return .string(try vm.concat(try vm.concat(a.asString(), try .fromLatin1(&vm.heap, ": ")), b.asString()));
}

pub fn concat(vm: *Vm, a: *String, b: *String) Error!*String {
    if (@as(usize, a.len) + b.len > String.max_length) return vm.throwRange("Invalid string length", .{});
    return try .concat(&vm.heap, a, b);
}

pub fn newObject(vm: *Vm) Allocator.Error!*Object {
    return try vm.newObjectFrom(.object_prototype, .object);
}

pub fn newObjectFrom(vm: *Vm, prototype: Realm.Intrinsic, class: object.Class) Allocator.Error!*Object {
    return try vm.newObjectWith(vm.realm.get(prototype), class);
}

pub fn newObjectWith(vm: *Vm, prototype: ?*Object, class: object.Class) Allocator.Error!*Object {
    return try .init(&vm.heap, try Object.shapeFor(&vm.heap, prototype), class);
}

pub fn newCellObject(vm: *Vm, prototype: *Object, class: object.Class, cell: *anyopaque) Allocator.Error!*Object {
    const o = try vm.newObjectWith(prototype, class);
    o.data = .{ .cell = cell };
    return o;
}

pub fn newArray(vm: *Vm, values: []const Value) Allocator.Error!*Object {
    const o = try vm.newObjectFrom(.array_prototype, .array);
    if (values.len > 0) {
        try o.reserveElements(&vm.heap, values.len);
        @memcpy(o.elements[0..values.len], values);
        o.element_count = @intCast(values.len);
        o.length = o.element_count;
    }
    return o;
}

pub const NativeOptions = struct {
    length: u32 = 0,
    constructor: bool = false,
    magic: u32 = 0,
    captures: [3]Value = @splat(.undefined),
    prototype: ?*Object = null,
    host: ?*const anyopaque = null,
};

pub fn newNative(vm: *Vm, own_name: Value, f: function.NativeFn, options: NativeOptions) Allocator.Error!*Object {
    const object_builtins = @import("builtins/object.zig");
    const n = try vm.heap.create(function.Native);
    const dispatch: function.Native.Dispatch = if (f == &object_builtins.call) .call_fn else if (f == &object_builtins.apply) .apply_fn else .direct;
    n.* = .{ .function = f, .realm = vm.realm, .constructor = options.constructor, .dispatch = dispatch, .magic = options.magic, .captures = options.captures, .host = options.host };
    const o = try vm.newCellObject(options.prototype orelse vm.realm.get(.function_prototype), .native_function, n);
    o.callable = true;
    try o.addProperty(&vm.heap, vm.name(.length), .from(options.length), .read_only);
    try o.addProperty(&vm.heap, vm.name(.name), own_name, .read_only);
    return o;
}

/// Gives `o` a method whose name is `key`.
pub fn defineNative(vm: *Vm, o: *Object, key: Value, f: function.NativeFn, options: NativeOptions) Error!*Object {
    const method = try vm.newNative(key, f, options);
    try vm.define(o, key, .object(method), .method);
    return method;
}

pub fn newClosure(vm: *Vm, code: *Code, frame: *Frame) Allocator.Error!*Object {
    if (code.upvalues.len == 0) {
        const c = try vm.heap.create(Closure);
        c.* = .{ .code = code, .realm = vm.realm, .module = frame.closure.module };
        if (code.kind == .arrow) c.home = frame.closure.home;
        return try vm.functionObject(c);
    }
    const size = code.upvalues.len * @sizeOf(*Upvalue);
    const large = size > Heap.max_cell - @sizeOf(Closure);
    const c = try vm.heap.createWithTail(Closure, if (large) 0 else size);
    c.* = .{ .code = code, .realm = vm.realm, .module = frame.closure.module };
    if (large) {
        c.owned = try vm.gpa.alloc(*Upvalue, code.upvalues.len);
        c.external = c.owned.?.ptr;
        vm.heap.registerFinalizer(c);
    }
    const own = frame.closure.upvalues();
    const tail = c.upvalues().ptr;
    for (code.upvalues, 0..) |u, i| {
        tail[i] = if (u.from_parent_register) try vm.openUpvalue(frame, &frame.registers[u.index]) else own[u.index];
        c.upvalue_count += 1;
    }
    if (code.kind == .arrow) c.home = frame.closure.home;
    return try vm.functionObject(c);
}

pub fn functionObject(vm: *Vm, c: *Closure) Allocator.Error!*Object {
    const code = c.code;
    const o = try vm.newObjectFrom(if (code.is_generator) (if (code.is_async) .async_generator_function_prototype else .generator_function_prototype) else if (code.is_async) .async_function_prototype else .function_prototype, .function);
    o.data = .{ .cell = c };
    o.callable = true;
    const has_prototype = !code.is_generator and code.kind == .normal and !code.is_async;
    const growth = &vm.function_shapes[@intFromBool(has_prototype)];
    if (!code.is_generator and growth.from == o.shape) {
        o.inline_slots[0..3].* = .{ .int(code.length), .string(code.name), if (has_prototype) .empty else .undefined };
        o.shape = growth.to;
        return o;
    }
    const before = o.shape;
    try o.addProperty(&vm.heap, vm.name(.length), .int(code.length), .read_only);
    try o.addProperty(&vm.heap, vm.name(.name), .string(code.name), .read_only);
    if (code.is_generator) {
        const p = try vm.newObjectFrom(if (code.is_async) .async_generator_prototype else .generator_prototype, .object);
        try o.addProperty(&vm.heap, vm.name(.prototype), .object(p), .{ .writable = true });
        return o;
    }
    if (has_prototype) try o.addProperty(&vm.heap, vm.name(.prototype), .empty, .{ .writable = true });
    growth.* = .{ .from = before, .to = o.shape };
    return o;
}

pub fn materializePrototype(vm: *Vm, f: *Object, slot: *Value) Allocator.Error!void {
    const saved = vm.realm;
    vm.realm = f.cell(Closure).realm;
    defer vm.realm = saved;
    const p = try vm.newObject();
    try p.addProperty(&vm.heap, vm.name(.constructor), .object(f), .method);
    slot.* = .object(p);
}

fn openUpvalue(vm: *Vm, frame: *Frame, location: *Value) Allocator.Error!*Upvalue {
    var link = &frame.upvalues;
    while (link.*) |u| : (link = &u.next) {
        if (u.location == location) return u;
        if (@intFromPtr(u.location) < @intFromPtr(location)) break;
    }
    const u = try vm.heap.create(Upvalue);
    u.* = .{ .location = location, .next = link.*, .owner = frame.generator };
    link.* = u;
    return u;
}

pub fn closeUpvalues(frame: *Frame, from: u32) void {
    const limit = @intFromPtr(&frame.registers[from]);
    while (frame.upvalues) |u| {
        if (@intFromPtr(u.location) < limit) return;
        frame.upvalues = u.next;
        u.close();
    }
}

pub fn toKey(vm: *Vm, v: Value) Error!Value {
    if (v.isInt() and v.asInt() >= 0) return v;
    if (v.isString()) return try vm.stringKey(v.asString());
    if (v.isSymbol()) return v;
    const p = try vm.toPrimitive(v, .string);
    if (p.isSymbol()) return p;
    return try vm.stringKey(try vm.toString(p));
}

pub fn stringKey(vm: *Vm, s: *String) Error!Value {
    if (s.atom and s.len > 0 and (s.flat().at(0) > '9' or s.flat().at(0) < '0')) return .string(s);
    if (s.len <= 10 and s.len > 0) if (string.arrayIndex(try s.slice(&vm.heap))) |i| return .int(i);
    if (s.atom) return .string(s);
    return .string(try vm.atoms.intern(&vm.heap, s));
}

pub fn keyToValue(vm: *Vm, key: Value) Error!Value {
    return if (key.isInt()) .string(try vm.toString(key)) else key;
}

pub fn describeKey(vm: *Vm, key: Value) Error![]u8 {
    if (key.isSymbol()) {
        const d = key.asSymbol().description orelse return vm.gpa.dupe(u8, "Symbol()");
        const text = try d.toUtf8(&vm.heap, vm.gpa);
        defer vm.gpa.free(text);
        if (key.asSymbol().private) return vm.gpa.dupe(u8, text);
        return std.fmt.allocPrint(vm.gpa, "Symbol({s})", .{text});
    }
    return vm.utf8(vm.gpa, key);
}

pub fn throwKey(vm: *Vm, comptime format: []const u8, key: Value) Error {
    return vm.throwKeyError(.type_error, format, key);
}

pub fn throwKeyError(vm: *Vm, kind: ErrorKind, comptime format: []const u8, key: Value) Error {
    const text = try vm.describeKey(key);
    defer vm.gpa.free(text);
    return vm.throwError(kind, format, .{text});
}

pub const Property = struct {
    value: Value = .undefined,
    getter: ?*Object = null,
    setter: ?*Object = null,
    flags: Flags,
};

pub const Descriptor = struct {
    value: ?Value = null,
    getter: ?Value = null,
    setter: ?Value = null,
    writable: ?bool = null,
    enumerable: ?bool = null,
    configurable: ?bool = null,

    pub fn data(value: Value, flags: Flags) Descriptor {
        return .{ .value = value, .writable = flags.writable, .enumerable = flags.enumerable, .configurable = flags.configurable };
    }

    pub fn isAccessor(d: Descriptor) bool {
        return d.getter != null or d.setter != null;
    }
};

pub fn nextGlobalEpoch(vm: *Vm) u32 {
    vm.global_epochs += 1;
    return vm.global_epochs;
}

fn propertyAt(o: *Object, e: *const object.Entry) Property {
    const v = o.slot(e.slot).*;
    if (e.flags.accessor) {
        const a = v.asCell(Accessor);
        return .{ .getter = a.getter, .setter = a.setter, .flags = e.flags };
    }
    return .{ .value = v, .flags = e.flags };
}

pub fn getOwn(vm: *Vm, o: *Object, key: Value) Error!?Property {
    switch (o.class) {
        .array => if (key == vm.name(.length)) return .{ .value = .from(o.length), .flags = .{ .writable = o.length_writable } },
        .string => {
            const s = o.data.value.asString();
            if (key == vm.name(.length)) return .{ .value = .from(s.len), .flags = .constant };
            if (key.isInt() and key.asInt() < s.len) return .{ .value = try vm.characterAt(s, @intCast(key.asInt())), .flags = .{ .enumerable = true } };
        },
        .typed_array => if (typed_array.isIndexKey(key)) {
            const v = typed_array.getIndex(vm, o, key) orelse return null;
            return .{ .value = try v, .flags = .data };
        },
        .proxy => return proxy.getOwn(vm, o, key),
        .module_namespace => return o.cell(Module).namespaceGet(vm, key),
        .host => if (o.data.host.class.get) |f| if (try f(vm, o, key)) |v| return .{ .value = v, .flags = .data },
        else => {},
    }
    if (key.isInt()) {
        const i: u32 = @intCast(key.asInt());
        if (i < o.element_count and o.elements[i] != .empty) return .{ .value = o.elements[i], .flags = .data };
        if (!o.shape.dictionary) return null;
    }
    const e = o.shape.find(key) orelse return null;
    if (o.class == .function and o.slot(e.slot).* == .empty) try vm.materializePrototype(o, o.slot(e.slot));
    return propertyAt(o, e);
}

pub fn getPrototypeOf(vm: *Vm, o: *Object) Error!?*Object {
    if (o.class == .proxy) return proxy.getPrototypeOf(vm, o);
    return o.shape.prototype;
}

pub fn setPrototypeOf(vm: *Vm, o: *Object, p: ?*Object) Error!bool {
    if (o.class == .proxy) return proxy.setPrototypeOf(vm, o, p);
    if (o.shape.prototype == p) return true;
    if (!o.extensible) return false;
    var it = p;
    while (it) |x| : (it = x.shape.prototype) {
        if (x == o) return false;
        if (x.class == .proxy) break;
    }
    try o.setPrototypeRaw(&vm.heap, p);
    return true;
}

pub fn isExtensible(vm: *Vm, o: *Object) Error!bool {
    if (o.class == .proxy) return proxy.isExtensible(vm, o);
    return o.extensible;
}

pub fn preventExtensions(vm: *Vm, o: *Object) Error!bool {
    if (o.class == .proxy) return proxy.preventExtensions(vm, o);
    o.extensible = false;
    return true;
}

pub fn get(vm: *Vm, base: Value, key: Value) Error!Value {
    if (base.isObject()) return try vm.getFrom(base.asObject(), key, base);
    if (base.isString()) {
        const s = base.asString();
        if (key == vm.name(.length)) return .from(s.len);
        if (key.isInt() and key.asInt() < s.len) return try vm.characterAt(s, @intCast(key.asInt()));
    }
    const p = vm.prototypeOfPrimitive(base) orelse {
        const text = try vm.describeKey(key);
        defer vm.gpa.free(text);
        return vm.throwType("Cannot read properties of {s} (reading '{s}')", .{ if (base == .null) "null" else "undefined", text });
    };
    return try vm.getFrom(p, key, base);
}

pub fn getNamed(vm: *Vm, base: Value, text: []const u8) Error!Value {
    return try vm.get(base, try vm.keyFrom(text));
}

pub fn prototypeOfPrimitive(vm: *Vm, v: Value) ?*Object {
    return switch (v.typeOf()) {
        .string => vm.realm.get(.string_prototype),
        .number => vm.realm.get(.number_prototype),
        .boolean => vm.realm.get(.boolean_prototype),
        .symbol => vm.realm.get(.symbol_prototype),
        .bigint => vm.realm.get(.bigint_prototype),
        else => null,
    };
}

pub fn characterAt(vm: *Vm, s: *String, i: usize) Error!Value {
    const c = (try s.slice(&vm.heap)).at(i);
    if (c < 256) return .string(vm.single_characters[c]);
    return .string(try .fromUtf16(&vm.heap, &.{c}));
}

pub fn stringMember(vm: *Vm, key: Value) ?Value {
    const p = vm.realm.get(.string_prototype);
    const seen = vm.lookup(p.shape, key);
    if (seen.shape != p.shape or seen.key != key or seen.holder != null or seen.place.accessor or key == vm.name(.length)) return null;
    const v = p.slot(seen.place.slot).*;
    return if (v == .empty) null else v;
}

pub fn knownMember(vm: *Vm, o: *Object, s: *String) ?Value {
    if (!s.atom) return null;
    switch (o.class) {
        .object, .function, .array => {},
        else => return null,
    }
    const key: Value = .string(s);
    const seen = vm.lookup(o.shape, key);
    if (seen.shape != o.shape or seen.key != key or seen.place.accessor) return null;
    if (seen.holder != null and seen.epoch != vm.heap.prototype_epoch) return null;
    const v = (seen.holder orelse o).slot(seen.place.slot).*;
    return if (v == .empty) null else v;
}

pub fn knownSlot(vm: *Vm, o: *Object, s: *String) ?*Value {
    if (!s.atom or (o.class != .object and o.class != .function)) return null;
    const key: Value = .string(s);
    const seen = vm.lookup(o.shape, key);
    if (seen.shape != o.shape or seen.key != key or seen.holder != null or seen.place.accessor or !seen.place.writable) return null;
    return o.slot(seen.place.slot);
}

pub fn getFrom(vm: *Vm, start: *Object, key: Value, receiver: Value) Error!Value {
    var it: ?*Object = start;
    var cachable = !key.isInt();
    if (cachable) switch (start.class) {
        .typed_array, .module_namespace, .host, .proxy => {},
        else => {
            const seen = vm.lookup(start.shape, key);
            if (seen.shape == start.shape and seen.key == key and (seen.holder == null or seen.epoch == vm.heap.prototype_epoch)) {
                const v = (seen.holder orelse start).slot(seen.place.slot).*;
                if (seen.place.accessor) return try vm.call(.object(v.asCell(Accessor).getter orelse return .undefined), receiver, &.{});
                if (v != .empty) return v;
            }
        },
    };
    while (it) |o| {
        switch (o.class) {
            .array => if (key == vm.name(.length)) return .from(o.length),
            .string => if (key.isInt() or key == vm.name(.length)) {
                if (try vm.getOwn(o, key)) |p| return try vm.propertyValue(p, receiver);
                it = o.shape.prototype;
                continue;
            },
            .module_namespace, .host => {
                cachable = false;
                if (try vm.getOwn(o, key)) |p| return try vm.propertyValue(p, receiver);
                it = o.shape.prototype;
                continue;
            },
            .typed_array => {
                cachable = false;
                if (typed_array.isIndexKey(key)) return if (typed_array.getIndex(vm, o, key)) |v| v else .undefined;
            },
            .proxy => return proxy.get(vm, o, key, receiver),
            else => {},
        }
        if (key.isInt()) {
            const i: u32 = @intCast(key.asInt());
            if (i < o.element_count and o.elements[i] != .empty) return o.elements[i];
            if (!o.shape.dictionary) {
                it = o.shape.prototype;
                continue;
            }
        }
        if (o.shape.find(key)) |e| {
            const slot = o.slot(e.slot);
            if (cachable and (o == start or !start.shape.dictionary)) vm.lookup(start.shape, key).* = .{
                .shape = start.shape,
                .key = key,
                .holder = if (o == start) null else o,
                .epoch = vm.heap.prototype_epoch,
                .place = .{ .slot = @intCast(e.slot), .writable = e.flags.writable, .accessor = e.flags.accessor },
            };
            if (e.flags.accessor) {
                const getter = slot.asCell(Accessor).getter orelse return .undefined;
                return try vm.call(.object(getter), receiver, &.{});
            }
            if (slot.* == .empty and o.class == .function) try vm.materializePrototype(o, slot);
            return slot.*;
        }
        it = o.shape.prototype;
    }
    if (cachable and !start.shape.dictionary) vm.lookup(start.shape, key).* = .{
        .shape = start.shape,
        .key = key,
        .holder = try vm.absentHolder(),
        .epoch = vm.heap.prototype_epoch,
    };
    return .undefined;
}

fn propertyValue(vm: *Vm, p: Property, receiver: Value) Error!Value {
    if (!p.flags.accessor) return p.value;
    return try vm.call(.object(p.getter orelse return .undefined), receiver, &.{});
}

/// The getter that reading `key` calls, when an earlier read found one.
pub fn knownGetter(vm: *Vm, o: *Object, key: Value) ?*Object {
    switch (o.class) {
        .object, .array, .function, .platform => {},
        else => return null,
    }
    const seen = vm.lookup(o.shape, key);
    if (seen.shape != o.shape or seen.key != key or !seen.place.accessor) return null;
    if (seen.holder != null and seen.epoch != vm.heap.prototype_epoch) return null;
    return (seen.holder orelse o).slot(seen.place.slot).asCell(Accessor).getter;
}

pub fn getCached(vm: *Vm, base: Value, cache: *Cache) Error!Value {
    if (!base.isObject()) {
        if (base.isString()) {
            if (cache.key == vm.name(.length)) return .from(base.asString().len);
            if (!cache.key.isInt()) {
                const sp = vm.realm.get(.string_prototype);
                const seen = vm.lookup(sp.shape, cache.key);
                if (seen.shape == sp.shape and seen.key == cache.key and (seen.holder == null or seen.epoch == vm.heap.prototype_epoch)) {
                    const holder = seen.holder orelse sp;
                    const v = holder.slot(seen.place.slot).*;
                    if (!seen.place.accessor and v != .empty) {
                        cache.fill(sp.shape, holder, seen.place.slot, vm.heap.prototype_epoch);
                        return v;
                    }
                }
            }
        }
        return try vm.get(base, cache.key);
    }
    const o = base.asObject();
    switch (o.class) {
        .string, .module_namespace, .host, .typed_array, .proxy => return try vm.getFrom(o, cache.key, base),
        .array => if (cache.key == vm.name(.length)) return .from(o.length),
        else => {},
    }
    if (cache.key.isInt()) return try vm.getFrom(o, cache.key, base);
    const seen = vm.lookup(o.shape, cache.key);
    if (seen.shape == o.shape and seen.key == cache.key and (seen.holder == null or seen.epoch == vm.heap.prototype_epoch)) {
        const v = (seen.holder orelse o).slot(seen.place.slot).*;
        if (seen.place.accessor) {
            const getter = v.asCell(Accessor).getter orelse return .undefined;
            return try vm.call(.object(getter), base, &.{});
        }
        if (v != .empty) {
            cache.fill(o.shape, seen.holder, seen.place.slot, seen.epoch);
            return v;
        }
    }
    var it: ?*Object = o;
    while (it) |holder| : (it = holder.shape.prototype) {
        switch (holder.class) {
            .string, .module_namespace, .host, .typed_array, .proxy => return try vm.getFrom(holder, cache.key, base),
            .array => if (cache.key == vm.name(.length)) return .from(holder.length),
            else => {},
        }
        const e = holder.shape.find(cache.key) orelse continue;
        const slot = holder.slot(e.slot);
        if (holder == o or !o.shape.dictionary) seen.* = .{
            .shape = o.shape,
            .key = cache.key,
            .holder = if (holder == o) null else holder,
            .epoch = vm.heap.prototype_epoch,
            .place = .{ .slot = @intCast(e.slot), .writable = e.flags.writable, .accessor = e.flags.accessor },
        };
        if (e.flags.accessor) {
            const getter = slot.asCell(Accessor).getter orelse return .undefined;
            return try vm.call(.object(getter), base, &.{});
        }
        if (slot.* == .empty and holder.class == .function) try vm.materializePrototype(holder, slot);
        if (holder == o or !o.shape.dictionary) cache.fill(o.shape, if (holder == o) null else holder, e.slot, vm.heap.prototype_epoch);
        return slot.*;
    }
    if (!o.shape.dictionary) {
        const holder = try vm.absentHolder();
        seen.* = .{ .shape = o.shape, .key = cache.key, .holder = holder, .epoch = vm.heap.prototype_epoch };
        cache.fill(o.shape, holder, 0, vm.heap.prototype_epoch);
    }
    return .undefined;
}

/// Whether an earlier search found that neither `o` nor its prototypes have `key`.
pub fn knownAbsent(vm: *Vm, o: *Object, key: Value) bool {
    const seen = vm.lookup(o.shape, key);
    return seen.shape == o.shape and seen.key == key and seen.holder != null and seen.holder == vm.absent and seen.epoch == vm.heap.prototype_epoch;
}

fn absentHolder(vm: *Vm) Error!*Object {
    if (vm.absent) |o| return o;
    const o = try vm.newObjectWith(null, .object);
    o.inline_slots[0] = .undefined;
    vm.absent = o;
    return o;
}

pub const Lookup = struct {
    shape: ?*object.Shape = null,
    key: Value = .undefined,
    holder: ?*Object = null,
    place: Place = .{ .slot = 0 },
    epoch: u32 = 0,

    pub const Place = packed struct(u32) { slot: u30, writable: bool = false, accessor: bool = false };
    pub const factor = 0x9E37_79B9_7F4A_7C15;
    pub const shift = 50;
};

fn lookup(vm: *Vm, shape: *const object.Shape, key: Value) *Lookup {
    const mixed = ((@intFromPtr(shape) >> 4) ^ (@backingInt(key) >> 3)) *% Lookup.factor;
    return &vm.lookups[mixed >> Lookup.shift];
}

pub fn setCached(vm: *Vm, base: Value, cache: *Cache, value: Value, strict: bool) Error!void {
    if (base.isObject()) {
        const o = base.asObject();
        const plain = switch (o.class) {
            .string, .module_namespace, .host, .typed_array, .proxy => false,
            .array => cache.key != vm.name(.length),
            else => true,
        } and !cache.key.isInt();
        if (plain) {
            const seen = vm.lookup(o.shape, cache.key);
            if (seen.shape == o.shape and seen.key == cache.key) {
                if (seen.holder == null and seen.place.writable and !seen.place.accessor) {
                    cache.next_shape = null;
                    cache.fill(o.shape, null, seen.place.slot, 0);
                    o.slot(seen.place.slot).* = value;
                    return;
                }
                if (seen.place.accessor and (seen.holder == null or seen.epoch == vm.heap.prototype_epoch)) {
                    const setter = (seen.holder orelse o).slot(seen.place.slot).asCell(Accessor).setter orelse {
                        if (strict) return vm.throwKey("Cannot assign to read only property '{s}' of object", cache.key);
                        return;
                    };
                    _ = try vm.call(.object(setter), base, &.{value});
                    return;
                }
            }
            if (o.shape.find(cache.key)) |e| {
                if (e.flags.writable and !e.flags.accessor) {
                    seen.* = .{ .shape = o.shape, .key = cache.key, .place = .{ .slot = @intCast(e.slot), .writable = true } };
                    cache.next_shape = null;
                    cache.fill(o.shape, null, e.slot, 0);
                    o.slot(e.slot).* = value;
                    return;
                }
            } else if (o.extensible and !o.shape.dictionary) {
                const before = o.shape;
                const epoch = vm.heap.prototype_epoch;
                try vm.setProperty(base, cache.key, value, strict);
                if (o.shape != before and !o.shape.dictionary and o.shape.count == before.count + 1 and epoch == vm.heap.prototype_epoch) {
                    if (o.shape.find(cache.key)) |e| if (e.slot == before.slot_count and !e.flags.accessor) {
                        cache.shape = before;
                        cache.next_shape = o.shape;
                        cache.slot = e.slot;
                        cache.epoch = epoch;
                    };
                }
                return;
            }
        }
    }
    return try vm.setProperty(base, cache.key, value, strict);
}

pub fn setProperty(vm: *Vm, base: Value, key: Value, value: Value, strict: bool) Error!void {
    const ok = if (base.isObject()) try vm.setOn(base.asObject(), key, value, base) else blk: {
        const p = vm.prototypeOfPrimitive(base) orelse {
            const text = try vm.describeKey(key);
            defer vm.gpa.free(text);
            return vm.throwType("Cannot set properties of {s} (setting '{s}')", .{ if (base == .null) "null" else "undefined", text });
        };
        break :blk try vm.setOn(p, key, value, base);
    };
    if (!ok and strict) return vm.throwKey("Cannot assign to read only property '{s}' of object", key);
}

pub fn put(vm: *Vm, o: *Object, key: Value, value: Value) Error!void {
    return try vm.setProperty(.object(o), key, value, true);
}

pub fn putNamed(vm: *Vm, o: *Object, text: []const u8, value: Value) Error!void {
    return vm.put(o, try vm.keyFrom(text), value);
}

pub fn setOn(vm: *Vm, start: *Object, key: Value, value: Value, receiver: Value) Error!bool {
    if (!key.isInt()) switch (start.class) {
        .object, .function, .platform => {
            const seen = vm.lookup(start.shape, key);
            if (seen.shape == start.shape and seen.key == key and (seen.holder == null or seen.epoch == vm.heap.prototype_epoch)) {
                if (seen.place.accessor) {
                    const setter = (seen.holder orelse start).slot(seen.place.slot).asCell(Accessor).setter orelse return false;
                    _ = try vm.call(.object(setter), receiver, &.{value});
                    return true;
                }
                if (seen.holder == null and seen.place.writable and receiver.isObject() and receiver.asObject() == start) {
                    start.slot(seen.place.slot).* = value;
                    return true;
                }
            }
        },
        else => {},
    };
    var it: ?*Object = start;
    var is_plain = !key.isInt() and !start.shape.dictionary;
    while (it) |o| : (it = o.shape.prototype) {
        const own = receiver.isObject() and receiver.asObject() == o;
        switch (o.class) {
            .proxy => return proxy.set(vm, o, key, value, receiver),
            .typed_array => if (typed_array.isIndexKey(key)) {
                if (own) {
                    try typed_array.setIndex(vm, o, key, value);
                    return true;
                }
                if (typed_array.getIndex(vm, o, key) == null) return true;
            },
            .host => if (own) if (o.data.host.class.set) |f| if (try f(vm, o, key, value)) return true,
            .array => if (key == vm.name(.length) and own) return vm.setArrayLength(o, value),
            else => {},
        }
        switch (o.class) {
            .object, .function, .platform => {},
            else => is_plain = false,
        }
        if (key.isInt() and own) {
            const i: u32 = @intCast(key.asInt());
            if (i < o.element_count and o.elements[i] != .empty) {
                o.elements[i] = value;
                return true;
            }
        }
        var found_entry: ?*object.Entry = null;
        const p = switch (o.class) {
            .string, .array, .module_namespace, .typed_array => try vm.getOwn(o, key) orelse continue,
            else => blk: {
                if (key.isInt() and key.asInt() < o.element_count and o.elements[@intCast(key.asInt())] != .empty) break :blk Property{ .flags = .data };
                found_entry = o.shape.find(key) orelse continue;
                break :blk propertyAt(o, found_entry.?);
            },
        };
        if (p.flags.accessor) {
            if (is_plain and found_entry != null) vm.lookup(start.shape, key).* = .{
                .shape = start.shape,
                .key = key,
                .holder = if (o == start) null else o,
                .epoch = vm.heap.prototype_epoch,
                .place = .{ .slot = @intCast(found_entry.?.slot), .writable = false, .accessor = true },
            };
            const setter = p.setter orelse return false;
            _ = try vm.call(.object(setter), receiver, &.{value});
            return true;
        }
        if (!p.flags.writable) return false;
        if (own) {
            const e = found_entry orelse o.shape.find(key) orelse return false;
            o.slot(e.slot).* = value;
            return true;
        }
        is_plain = false;
        break;
    }
    if (!receiver.isObject()) return false;
    const o = receiver.asObject();
    if (o != start or o.class == .proxy) {
        if (try vm.getOwn(o, key)) |p| {
            if (p.flags.accessor or !p.flags.writable) return false;
            return vm.defineOwn(o, key, .{ .value = value });
        }
        return vm.defineOwn(o, key, .data(value, .data));
    }
    if (!o.extensible) return false;
    if (o.class == .module_namespace) return false;
    if (is_plain) vm.lookup(o.shape, key).* = .{ .shape = o.shape, .key = key, .holder = try vm.absentHolder(), .epoch = vm.heap.prototype_epoch };
    try vm.addNew(o, key, value, .data) orelse return false;
    return true;
}

fn addNew(vm: *Vm, o: *Object, key: Value, value: Value, flags: Flags) Error!?void {
    if (key.isInt()) {
        const i: u32 = @intCast(key.asInt());
        if (o.class == .array and i >= o.length and !o.length_writable) return null;
        if (flags == Flags.data and !(o.shape.dictionary and o.hasSparse())) {
            if (o.canBeDense(i)) {
                if (o.is_prototype) vm.heap.prototype_epoch +%= 1;
                return try o.setElement(&vm.heap, i, value);
            }
        }
        if (o.element_count > 0) try o.makeSparse(&vm.heap);
        if (!o.shape.dictionary) o.shape = try o.shape.toDictionary(&vm.heap, o.shape.prototype);
        try o.addProperty(&vm.heap, key, value, flags);
        if (o.class == .array and i >= o.length) o.length = i + 1;
        return;
    }
    try o.addProperty(&vm.heap, key, value, flags);
}

pub fn setArrayLength(vm: *Vm, o: *Object, value: Value) Error!bool {
    const n = try vm.toNumber(value);
    if (n < 0 or n > 4294967295 or @floor(n) != n) return vm.throwRange("Invalid array length", .{});
    const len: u32 = @intFromFloat(n);
    if (len == o.length) return true;
    if (!o.length_writable) return false;
    if (len < o.element_count) o.element_count = len;
    if (len < o.length and o.shape.dictionary and o.hasSparse()) {
        var kept = len;
        for (o.shape.entries()) |e| if (e.key.isInt() and e.key.asInt() >= kept and !e.flags.configurable) {
            kept = @intCast(e.key.asInt() + 1);
        };
        while (true) {
            const key = for (o.shape.entries()) |e| {
                if (e.key.isInt() and e.key.asInt() >= kept) break e.key;
            } else break;
            try o.removeProperty(&vm.heap, key);
        }
        o.length = kept;
        return kept == len;
    }
    o.length = len;
    return true;
}

pub fn defineOwn(vm: *Vm, o: *Object, key: Value, d: Descriptor) Error!bool {
    switch (o.class) {
        .proxy => return proxy.defineOwn(vm, o, key, d),
        .typed_array => if (typed_array.isIndexKey(key)) {
            if (typed_array.getIndex(vm, o, key) == null) return false;
            if (d.configurable == false or d.enumerable == false or d.isAccessor() or d.writable == false) return false;
            if (d.value) |v| try typed_array.setIndex(vm, o, key, v);
            return true;
        },
        .array => if (key == vm.name(.length)) {
            if (d.isAccessor() or d.configurable == true or d.enumerable == true) return false;
            if (d.value) |v| if (!try vm.setArrayLength(o, v)) return false;
            if (d.writable) |w| {
                if (w and !o.length_writable) return false;
                o.length_writable = w;
            }
            return true;
        },
        .host => if (d.value) |v| if (o.data.host.class.set) |f| if (try f(vm, o, key, v)) return true,
        .module_namespace => return false,
        else => {},
    }
    const current = try vm.getOwn(o, key) orelse {
        if (!o.extensible) return false;
        const flags: Flags = .{
            .writable = d.writable orelse false,
            .enumerable = d.enumerable orelse false,
            .configurable = d.configurable orelse false,
            .accessor = d.isAccessor(),
        };
        const v = if (d.isAccessor()) try vm.newAccessor(d.getter, d.setter) else d.value orelse .undefined;
        try vm.addNew(o, key, v, flags) orelse return false;
        return true;
    };
    if (!current.flags.configurable) {
        if (d.configurable == true) return false;
        if (d.enumerable) |e| if (e != current.flags.enumerable) return false;
        if (d.isAccessor()) {
            if (!current.flags.accessor) return false;
            if (d.getter) |g| if (g.toObjectOrNull() != current.getter) return false;
            if (d.setter) |s| if (s.toObjectOrNull() != current.setter) return false;
        } else if (d.value != null or d.writable != null) {
            if (current.flags.accessor) return false;
            if (!current.flags.writable) {
                if (d.writable == true) return false;
                if (d.value) |v| if (!v.sameValue(current.value)) return false;
            }
        }
    }
    if (o.class == .string and (key.isInt() or key == vm.name(.length)) and o.shape.find(key) == null and !(key.isInt() and key.asInt() < o.element_count)) return true;
    if (o.class == .host and o.shape.find(key) == null and !(key.isInt() and key.asInt() < o.element_count)) return false;
    var flags = current.flags;
    if (d.enumerable) |e| flags.enumerable = e;
    if (d.configurable) |x| flags.configurable = x;
    const to_accessor = d.isAccessor();
    const to_data = !to_accessor and (d.value != null or d.writable != null);
    if (to_accessor) {
        flags.accessor = true;
        flags.writable = false;
    } else if (to_data) {
        if (current.flags.accessor) flags.writable = false;
        flags.accessor = false;
        if (d.writable) |w| flags.writable = w;
    }
    const v: Value = if (to_accessor)
        try vm.newAccessor(d.getter orelse .from(current.getter), d.setter orelse .from(current.setter))
    else if (flags.accessor) try vm.newAccessor(.from(current.getter), .from(current.setter)) else d.value orelse current.value;
    if (key.isInt() and key.asInt() < o.element_count and o.elements[@intCast(key.asInt())] != .empty) {
        if (flags == Flags.data) {
            o.elements[@intCast(key.asInt())] = v;
            return true;
        }
        const length = o.length;
        try o.makeSparse(&vm.heap);
        o.length = length;
    }
    try o.setFlags(&vm.heap, key, flags);
    if (o.is_prototype) vm.heap.prototype_epoch +%= 1;
    o.slot(o.shape.find(key).?.slot).* = v;
    return true;
}

fn newAccessor(vm: *Vm, getter: ?Value, setter: ?Value) Error!Value {
    const a = try vm.heap.create(Accessor);
    a.* = .{ .getter = if (getter) |g| g.toObjectOrNull() else null, .setter = if (setter) |s| s.toObjectOrNull() else null };
    return .cell(a);
}

pub fn define(vm: *Vm, o: *Object, key: Value, value: Value, flags: Flags) Error!void {
    if (!try vm.defineOwn(o, key, .data(value, flags))) return vm.throwKey("Cannot redefine property: {s}", key);
}

pub fn createData(vm: *Vm, o: *Object, key: Value, value: Value) Error!void {
    if (key.isInt() and o.class == .array and o.extensible and key.asInt() == o.element_count and o.element_count == o.length and !o.shape.dictionary and o.length_writable)
        return o.setElement(&vm.heap, @intCast(key.asInt()), value);
    return vm.define(o, key, value, .data);
}

pub fn defineAccessor(vm: *Vm, o: *Object, key: Value, getter: ?*Object, setter: ?*Object, flags: Flags) Error!void {
    const ok = try vm.defineOwn(o, key, .{
        .getter = if (getter) |g| .object(g) else if (setter == null) .undefined else null,
        .setter = if (setter) |s| .object(s) else null,
        .enumerable = flags.enumerable,
        .configurable = flags.configurable,
    });
    if (!ok) return vm.throwKey("Cannot redefine property: {s}", key);
}

pub fn deleteOwn(vm: *Vm, o: *Object, key: Value) Error!bool {
    switch (o.class) {
        .proxy => return proxy.delete(vm, o, key),
        .typed_array => if (typed_array.isIndexKey(key)) return typed_array.getIndex(vm, o, key) == null,
        .host => if (o.data.host.class.delete) |f| if (try f(vm, o, key)) return true,
        else => {},
    }
    if (key.isInt()) {
        const i: u32 = @intCast(key.asInt());
        if (i < o.element_count and o.elements[i] != .empty) {
            o.elements[i] = .empty;
            if (i + 1 == o.element_count and o.class != .array) o.element_count -= 1;
            return true;
        }
    }
    const p = try vm.getOwn(o, key) orelse return true;
    if (!p.flags.configurable) return false;
    if (o.class == .module_namespace) return false;
    try o.removeProperty(&vm.heap, key);
    return true;
}

pub fn hasOwn(vm: *Vm, o: *Object, key: Value) Error!bool {
    switch (o.class) {
        .object, .function, .array => if (!key.isInt()) {
            if (o.class == .array and key == vm.name(.length)) return true;
            const seen = vm.lookup(o.shape, key);
            if (seen.shape == o.shape and seen.key == key) {
                if (seen.holder == null) return true;
                if (seen.epoch == vm.heap.prototype_epoch) return false;
            }
            const e = o.shape.find(key) orelse return false;
            seen.* = .{ .shape = o.shape, .key = key, .place = .{ .slot = @intCast(e.slot), .writable = e.flags.writable, .accessor = e.flags.accessor } };
            return true;
        },
        else => {},
    }
    return try vm.getOwn(o, key) != null;
}

pub fn hasProperty(vm: *Vm, start: *Object, key: Value) Error!bool {
    var it: ?*Object = start;
    while (it) |o| : (it = o.shape.prototype) {
        if (o.class == .proxy) return proxy.has(vm, o, key);
        if (try vm.hasOwn(o, key)) return true;
        if (o.class == .typed_array and typed_array.isIndexKey(key)) return false;
    }
    return false;
}

pub fn ownKeys(vm: *Vm, o: *Object, list: *std.ArrayList(Value)) Error!void {
    const gpa = vm.gpa;
    if (o.class == .proxy) return proxy.ownKeys(vm, o, list);
    switch (o.class) {
        .string => for (0..o.data.value.asString().len) |i| try list.append(gpa, .int(@intCast(i))),
        .typed_array => for (0..typed_array.lengthOf(o)) |i| try list.append(gpa, .int(@intCast(i))),
        .module_namespace => return o.cell(Module).namespaceKeys(vm, list),
        .host => if (o.data.host.class.keys) |f| try f(vm, o, list),
        else => {},
    }
    try list.ensureUnusedCapacity(gpa, @as(usize, o.element_count) + o.shape.count + 1);
    for (o.items(), 0..) |v, i| if (v != .empty) list.appendAssumeCapacity(.int(@intCast(i)));
    if (o.shape.dictionary) {
        const start = list.items.len;
        for (o.shape.entries()) |e| if (e.key.isInt()) try list.append(gpa, e.key);
        std.mem.sort(Value, list.items[start..], {}, struct {
            fn less(_: void, a: Value, b: Value) bool {
                return a.asInt() < b.asInt();
            }
        }.less);
    }
    if (o.class == .array or o.class == .string) try list.append(gpa, vm.name(.length));
    var has_symbols = false;
    for (o.shape.entries()) |e| {
        if (e.key.isString()) try list.append(gpa, e.key);
        has_symbols = has_symbols or e.key.isSymbol();
    }
    if (has_symbols) for (o.shape.entries()) |e| if (e.key.isSymbol() and !e.key.asSymbol().private) try list.append(gpa, e.key);
}

pub fn toObject(vm: *Vm, v: Value) Error!*Object {
    if (v.isObject()) return v.asObject();
    const p = vm.prototypeOfPrimitive(v) orelse return vm.throwType("Cannot convert undefined or null to object", .{});
    const o = try vm.newObjectWith(p, switch (v.typeOf()) {
        .string => .string,
        .number => .number,
        .boolean => .boolean,
        .symbol => .symbol,
        .bigint => .bigint,
        else => unreachable,
    });
    o.data = .{ .value = v };
    return o;
}

pub const Hint = enum { default, string, number };

pub fn toPrimitive(vm: *Vm, v: Value, hint: Hint) Error!Value {
    if (!v.isObject()) return v;
    const exotic = try vm.get(v, vm.wellKnown(.toPrimitive));
    if (!exotic.isNullish()) {
        const r = try vm.call(exotic, v, &.{switch (hint) {
            .default => vm.name(.default),
            .string => vm.name(.string),
            .number => vm.name(.number),
        }});
        if (r.isObject()) return vm.throwType("Cannot convert object to primitive value", .{});
        return r;
    }
    const order: [2]Name = if (hint == .string) .{ .toString, .valueOf } else .{ .valueOf, .toString };
    for (order) |n| {
        const f = try vm.get(v, vm.name(n));
        if (!isCallable(f)) continue;
        const r = try vm.call(f, v, &.{});
        if (!r.isObject()) return r;
    }
    return vm.throwType("Cannot convert object to primitive value", .{});
}

pub fn toNumber(vm: *Vm, v: Value) Error!f64 {
    if (v.isNumber()) return v.asNumber();
    return switch (v.typeOf()) {
        .number => unreachable,
        .undefined => std.math.nan(f64),
        .null => 0,
        .boolean => if (v == .true) 1 else 0,
        .string => number.parse(try v.asString().slice(&vm.heap)),
        .symbol => vm.throwType("Cannot convert a Symbol value to a number", .{}),
        .bigint => vm.throwType("Cannot convert a BigInt value to a number", .{}),
        .object => vm.toNumber(try vm.toPrimitive(v, .number)),
    };
}

pub fn toNumeric(vm: *Vm, v: Value) Error!Value {
    if (v.isNumber()) return v;
    const p = try vm.toPrimitive(v, .number);
    if (p.isBigInt()) return p;
    return .number(try vm.toNumber(p));
}

pub fn toInteger(vm: *Vm, v: Value) Error!f64 {
    if (v.isInt()) return @floatFromInt(v.asInt());
    const d = try vm.toNumber(v);
    if (d != d) return 0;
    return @trunc(d) + 0;
}

pub fn toInt32(vm: *Vm, v: Value) Error!i32 {
    if (v.isInt()) return v.asInt();
    return number.toInt32(try vm.toNumber(v));
}

pub fn toUint32(vm: *Vm, v: Value) Error!u32 {
    return @bitCast(try vm.toInt32(v));
}

pub fn toLength(vm: *Vm, v: Value) Error!u53 {
    const d = try vm.toInteger(v);
    return if (d <= 0) 0 else @intFromFloat(@min(d, 9007199254740991));
}

pub fn lengthOf(vm: *Vm, o: *Object) Error!u53 {
    if (o.class == .array) return o.length;
    return vm.toLength(try vm.get(.object(o), vm.name(.length)));
}

pub fn relativeIndex(vm: *Vm, v: Value, len: u53, default: u53) Error!u53 {
    if (v == .undefined) return default;
    const d = try vm.toInteger(v);
    const l: f64 = @floatFromInt(len);
    return @intFromFloat(if (d < 0) @max(0, l + d) else @min(d, l));
}

pub fn toString(vm: *Vm, v: Value) Error!*String {
    if (v.isString()) return v.asString();
    return switch (v.typeOf()) {
        .string => unreachable,
        .undefined => vm.name(.undefined).asString(),
        .null => vm.name(.null).asString(),
        .boolean => vm.name(if (v == .true) .true else .false).asString(),
        .number => {
            if (v.isInt() and v.asInt() >= 0 and v.asInt() < 10) return vm.single_characters[@intCast('0' + v.asInt())];
            var digits: [number.max_int_digits]u8 = undefined;
            var buffer: [128]u8 = undefined;
            const text = if (v.isInt()) number.formatInt(&digits, v.asInt()) else number.format(&buffer, v.asDouble());
            return try .fromLatin1(&vm.heap, text);
        },
        .symbol => vm.throwType("Cannot convert a Symbol value to a string", .{}),
        .bigint => {
            const text = try v.asBigInt().format(vm.gpa, 10);
            defer vm.gpa.free(text);
            return .fromLatin1(&vm.heap, text);
        },
        .object => vm.toString(try vm.toPrimitive(v, .string)),
    };
}

pub fn typeofName(vm: *Vm, v: Value) Value {
    return vm.name(switch (v.typeOf()) {
        .undefined => .undefined,
        .null => .object,
        .boolean => .boolean,
        .number => .number,
        .string => .string,
        .symbol => .symbol,
        .bigint => .bigint,
        .object => if (v.asObject().callable) .function else .object,
    });
}

pub fn looseEquals(vm: *Vm, a: Value, b: Value) Error!bool {
    const ta = a.typeOf();
    const tb = b.typeOf();
    if (ta == tb) return a.strictEquals(b);
    if (a.isNullish() and b.isNullish()) return true;
    if (a.isNullish() or b.isNullish()) return false;
    if (ta == .object) return vm.looseEquals(try vm.toPrimitive(a, .default), b);
    if (tb == .object) return vm.looseEquals(a, try vm.toPrimitive(b, .default));
    if (ta == .symbol or tb == .symbol) return false;
    if (ta == .bigint or tb == .bigint) {
        const big = if (ta == .bigint) a else b;
        const other = if (ta == .bigint) b else a;
        if (other.isString()) {
            const parsed = try vm.parseBigInt(other.asString()) orelse return false;
            return big.strictEquals(parsed);
        }
        return big.asBigInt().orderNumber(try vm.toNumber(other)) == .eq;
    }
    return try vm.toNumber(a) == try vm.toNumber(b);
}

pub fn parseBigInt(vm: *Vm, s: *String) Error!?Value {
    const trimmed = number.trim(try s.slice(&vm.heap), true, true);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    try string.appendUtf8(vm.gpa, &out, trimmed);
    if (out.items.len == 0) return .bigint(try .fromInt(&vm.heap, 0));
    return .bigint(BigInt.parse(&vm.heap, out.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBigInt => return null,
    });
}

pub fn compare(vm: *Vm, a: Value, b: Value, left_first: bool) Error!?std.math.Order {
    if (a.isNumber() and b.isNumber()) return numberOrder(a.asNumber(), b.asNumber());
    const x, const y = if (left_first) blk: {
        const x = try vm.toPrimitive(a, .number);
        break :blk .{ x, try vm.toPrimitive(b, .number) };
    } else blk: {
        const y = try vm.toPrimitive(b, .number);
        break :blk .{ try vm.toPrimitive(a, .number), y };
    };
    if (x.isString() and y.isString()) return (try x.asString().slice(&vm.heap)).order(try y.asString().slice(&vm.heap));
    if (x.isBigInt() or y.isBigInt()) {
        if (x.isBigInt() and y.isBigInt()) return x.asBigInt().order(y.asBigInt());
        const other = if (x.isBigInt()) y else x;
        const big = if (x.isBigInt()) x.asBigInt() else y.asBigInt();
        const order = if (other.isString()) big.order((try vm.parseBigInt(other.asString()) orelse return null).asBigInt()) else big.orderNumber(try vm.toNumber(other)) orelse return null;
        return if (x.isBigInt()) order else order.invert();
    }
    return numberOrder(try vm.toNumber(x), try vm.toNumber(y));
}

fn numberOrder(x: f64, y: f64) ?std.math.Order {
    if (x != x or y != y) return null;
    return std.math.order(x, y);
}

pub fn isCallable(v: Value) bool {
    return v.isObject() and v.asObject().callable;
}

pub fn isConstructor(v: Value) bool {
    if (!v.isObject()) return false;
    const o = v.asObject();
    return switch (o.class) {
        .function => o.cell(Closure).code.isConstructor(),
        .native_function => o.cell(function.Native).constructor,
        .bound_function => isConstructor(.object(o.cell(function.Bound).target)),
        .proxy => o.callable and o.cell(proxy.Proxy).constructor,
        else => false,
    };
}

pub fn instanceOf(vm: *Vm, v: Value, target: Value) Error!bool {
    if (!target.isObject()) return vm.throwType("Right-hand side of 'instanceof' is not callable", .{});
    const f = try vm.get(target, vm.wellKnown(.hasInstance));
    if (!f.isNullish()) {
        if (f.hasClass(.native_function) and f.asObject().cell(function.Native).magic == ordinary_has_instance) return vm.ordinaryHasInstance(target, v);
        return (try vm.call(f, target, &.{v})).truthy();
    }
    if (!isCallable(target)) return vm.throwType("Right-hand side of 'instanceof' is not callable", .{});
    return vm.ordinaryHasInstance(target, v);
}

pub const ordinary_has_instance = 0x4841_5349;

pub fn ordinaryHasInstance(vm: *Vm, target: Value, v: Value) Error!bool {
    if (!isCallable(target)) return false;
    if (target.asObject().class == .bound_function) return vm.instanceOf(v, .object(target.asObject().cell(function.Bound).target));
    if (!v.isObject()) return false;
    const p = try vm.get(target, vm.name(.prototype));
    if (!p.isObject()) return vm.throwType("Function has non-object prototype in instanceof check", .{});
    var it = try vm.getPrototypeOf(v.asObject());
    while (it) |o| : (it = try vm.getPrototypeOf(o)) if (o == p.asObject()) return true;
    return false;
}

pub fn getMethod(vm: *Vm, v: Value, key: Value) Error!?Value {
    const f = try vm.get(v, key);
    if (f.isNullish()) return null;
    if (!isCallable(f)) return vm.throwKey("{s} is not a function", key);
    return f;
}

pub fn invoke(vm: *Vm, v: Value, key: Value, args: []const Value) Error!Value {
    const f = try vm.get(v, key);
    if (!isCallable(f)) return vm.throwKey("{s} is not a function", key);
    return try vm.call(f, v, args);
}

pub fn checkNative(vm: *Vm) Error!void {
    if (@frameAddress() < vm.native_limit or vm.depth >= max_depth) return vm.throwRange("Maximum call stack size exceeded", .{});
}

/// Calls the native function `f` in its own realm.
pub inline fn callNative(vm: *Vm, f: *Object, c: *const Call) Error!Value {
    const n = f.cell(function.Native);
    const saved = vm.realm;
    vm.realm = n.realm;
    defer vm.realm = saved;
    return n.function(vm, c);
}

pub fn call(vm: *Vm, f: Value, this: Value, args: []const Value) Error!Value {
    if (!isCallable(f)) return vm.throwType("{s} is not a function", .{@tagName(f.typeOf())});
    const o = f.asObject();
    try vm.checkNative();
    switch (o.class) {
        .function => {
            const code = o.cell(Closure).code;
            if (code.is_generator or code.is_async) return generator.start(vm, o, this, args);
            if (code.is_class_constructor) return vm.throwClassCall(code);
            try vm.pushFrame(o, this, .undefined, args, true);
            return try interpreter.run(vm, null);
        },
        .native_function => return vm.callNative(o, &.{ .this = this, .args = args, .callee = o }),
        .bound_function => {
            const b = o.cell(function.Bound);
            if (b.args.len == 0) return try vm.call(.object(b.target), b.this, args);
            const all = try std.mem.concat(vm.gpa, Value, &.{ b.args, args });
            defer vm.gpa.free(all);
            return try vm.call(.object(b.target), b.this, all);
        },
        .proxy => return proxy.call(vm, o, this, args),
        else => return vm.throwType("object is not a function", .{}),
    }
}

pub fn throwClassCall(vm: *Vm, code: *Code) Error {
    const own = try code.name.toUtf8(&vm.heap, vm.gpa);
    defer vm.gpa.free(own);
    return vm.throwType("Class constructor {s} cannot be invoked without 'new'", .{own});
}

pub fn construct(vm: *Vm, f: Value, args: []const Value, new_target: Value) Error!Value {
    if (!isConstructor(f)) return vm.throwType("{s} is not a constructor", .{@tagName(f.typeOf())});
    const o = f.asObject();
    try vm.checkNative();
    switch (o.class) {
        .function => {
            const c = o.cell(Closure);
            const this: Value = if (c.code.is_derived) .empty else .object(try vm.newObjectWith(try vm.prototypeFor(new_target, .object_prototype), .object));
            try vm.pushFrame(o, this, new_target, args, true);
            vm.frames[vm.depth - 1].is_construct = true;
            return try interpreter.run(vm, null);
        },
        .native_function => return vm.callNative(o, &.{ .this = .undefined, .args = args, .new_target = new_target, .callee = o }),
        .bound_function => {
            const b = o.cell(function.Bound);
            const all = try std.mem.concat(vm.gpa, Value, &.{ b.args, args });
            defer vm.gpa.free(all);
            return try vm.construct(.object(b.target), all, if (new_target == f) .object(b.target) else new_target);
        },
        .proxy => return proxy.construct(vm, o, args, new_target),
        else => unreachable,
    }
}

pub fn functionRealm(vm: *Vm, o: *Object) *Realm {
    return switch (o.class) {
        .function => o.cell(Closure).realm,
        .native_function => o.cell(function.Native).realm,
        .bound_function => vm.functionRealm(o.cell(function.Bound).target),
        .proxy => if (o.cell(proxy.Proxy).target) |t| vm.functionRealm(t) else vm.realm,
        else => vm.realm,
    };
}

pub fn prototypeFor(vm: *Vm, new_target: Value, fallback: Realm.Intrinsic) Error!*Object {
    if (new_target.isObject()) {
        const p = try vm.get(new_target, vm.name(.prototype));
        if (p.isObject()) return p.asObject();
        return vm.functionRealm(new_target.asObject()).get(fallback);
    }
    return vm.realm.get(fallback);
}

pub fn pushFrame(vm: *Vm, callee: *Object, this: Value, new_target: Value, args: []const Value, is_entry: bool) Error!void {
    const closure = callee.cell(Closure);
    const code = closure.code;
    try vm.poll();
    if (vm.heap.shouldCollect()) {
        _ = std.mem.doNotOptimizeAway(this);
        std.mem.doNotOptimizeAway(callee);
        const kept = vm.persistent.items.len;
        try vm.persistent.append(vm.gpa, this);
        try vm.persistent.append(vm.gpa, .object(callee));
        try vm.persistent.append(vm.gpa, new_target);
        try vm.persistent.appendSlice(vm.gpa, args);
        vm.collect();
        vm.persistent.shrinkRetainingCapacity(kept);
    }
    const top = vm.stack_top;
    if (top + code.register_count + 64 > vm.stack.len or vm.depth >= max_depth) return vm.throwRange("Maximum call stack size exceeded", .{});
    const registers = vm.stack[top..].ptr;
    const n = @min(args.len, code.parameter_count);
    switch (n) {
        inline 0...4 => |few| registers[0..few].* = args[0..few].*,
        else => @memcpy(registers[0..n], args[0..n]),
    }
    var unset: usize = n;
    while (unset < code.register_count) : (unset += 4) registers[unset..][0..4].* = @splat(.undefined);
    vm.stack_top = top + code.register_count;
    if (vm.depth > 0) vm.frames[vm.depth - 1].return_address = 0;
    vm.frames[vm.depth] = .{
        .code = code,
        .closure = closure,
        .callee = callee,
        .registers = registers,
        .is_entry = is_entry,
        .this = this,
        .new_target = new_target,
        .arguments = args,
        .previous_top = top,
        .previous_realm = vm.realm,
        .upvalue_table = closure.upvalues().ptr,
    };
    vm.depth += 1;
    vm.realm = closure.realm;
}

pub fn popFrame(vm: *Vm) void {
    vm.depth -= 1;
    const f = &vm.frames[vm.depth];
    vm.stack_top = f.previous_top;
    vm.realm = f.previous_realm;
}

pub fn handleException(vm: *Vm) bool {
    while (true) {
        const f = &vm.frames[vm.depth - 1];
        const at = f.pc -| 1;
        for (f.code.handlers) |h| {
            if (at < h.start or at >= h.end) continue;
            if (h.is_catch and vm.exception == .generator_return) continue;
            if (f.upvalues != null) closeUpvalues(f, h.register);
            f.registers[h.register] = vm.exception;
            f.pc = h.target;
            return true;
        }
        closeUpvalues(f, 0);
        const is_entry = f.is_entry;
        vm.popFrame();
        if (is_entry) return false;
    }
}

pub const CompileOptions = struct { url: []const u8 = "", strict: bool = false };

pub fn compileScript(vm: *Vm, source: []const u8, options: CompileOptions) Error!*Code {
    var arena: Arena = .init(vm.gpa);
    defer arena.deinit();
    const owned = try vm.newSource(source, options.url);
    var parser: @import("Parser.zig") = .init(arena.allocator(), owned.text);
    const program = parser.parseProgram(.{ .strict = options.strict }) catch |err| return vm.syntaxError(err, parser.message, owned, parser.position);
    var compiler: @import("Compiler.zig") = .{ .arena = arena.allocator(), .heap = &vm.heap, .atoms = &vm.atoms, .source = owned };
    return compiler.compileScript(program) catch |err| return vm.syntaxError(err, compiler.message, owned, compiler.position);
}

pub fn newSource(vm: *Vm, source: []const u8, url: []const u8) Error!*bytecode.Source {
    const s = try vm.heap.create(bytecode.Source);
    s.* = .{ .text = &.{}, .url = &.{} };
    s.text = try vm.gpa.dupe(u8, source);
    s.url = try vm.gpa.dupe(u8, url);
    return s;
}

pub fn syntaxError(vm: *Vm, err: anyerror, message: []const u8, source: *bytecode.Source, position: u32) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const at = source.location(position);
    return vm.throwError(.syntax_error, "{s} ({s}:{d}:{d})", .{ message, source.url, at.line, at.column });
}

pub fn runCode(vm: *Vm, code: *Code, this: Value) Error!Value {
    const c = try vm.heap.create(Closure);
    c.* = .{ .code = code, .realm = vm.realm };
    const f = try vm.functionObject(c);
    try vm.checkNative();
    try vm.pushFrame(f, this, .undefined, &.{}, true);
    return try interpreter.run(vm, null);
}

pub fn directEval(vm: *Vm, frame: *Frame, env_id: u16, arg: Value) Error!Value {
    if (!arg.isString()) return arg;
    const text = try vm.utf8(vm.gpa, arg);
    defer vm.gpa.free(text);
    const env = frame.code.eval_envs[env_id];
    var arena: Arena = .init(vm.gpa);
    defer arena.deinit();
    const owned = try vm.newSource(text, "eval");
    var parser: @import("Parser.zig") = .init(arena.allocator(), owned.text);
    const program = parser.parseProgram(.{ .strict = frame.code.strict }) catch |err| return vm.syntaxError(err, parser.message, owned, parser.position);
    var compiler: @import("Compiler.zig") = .{ .arena = arena.allocator(), .heap = &vm.heap, .atoms = &vm.atoms, .source = owned };
    const code = compiler.compileDirectEval(program, env) catch |err| return vm.syntaxError(err, compiler.message, owned, compiler.position);
    const size = env.len * @sizeOf(*Upvalue);
    const large = size > Heap.max_cell - @sizeOf(Closure);
    const cl = try vm.heap.createWithTail(Closure, if (large) 0 else size);
    cl.* = .{ .code = code, .realm = vm.realm, .module = frame.closure.module };
    if (large) {
        cl.owned = try vm.gpa.alloc(*Upvalue, env.len);
        cl.external = cl.owned.?.ptr;
        vm.heap.registerFinalizer(cl);
    }
    const own = frame.closure.upvalues();
    const tail = cl.upvalues().ptr;
    for (env, 0..) |eb, i| {
        tail[i] = if (eb.from_register) try vm.openUpvalue(frame, &frame.registers[eb.index]) else own[eb.index];
        cl.upvalue_count += 1;
    }
    const f = try vm.functionObject(cl);
    try vm.checkNative();
    try vm.pushFrame(f, frame.this, .undefined, &.{}, true);
    return try interpreter.run(vm, null);
}

pub fn evaluate(vm: *Vm, source: []const u8, url: []const u8) Error!Value {
    return vm.runCode(try vm.compileScript(source, .{ .url = url }), vm.realm.this);
}

pub fn createFunction(vm: *Vm, parameters: []const u8, body: []const u8, is_async: bool, is_generator: bool) Error!Value {
    var arena: Arena = .init(vm.gpa);
    defer arena.deinit();
    var parser: @import("Parser.zig") = .init(arena.allocator(), "");
    const parsed = parser.parseFunctionParts(parameters, body, is_async, is_generator);
    const source = try vm.newSource(parser.lexer.source, "anonymous");
    const program = parsed catch |err| return vm.syntaxError(err, parser.message, source, parser.position);
    var compiler: @import("Compiler.zig") = .{ .arena = arena.allocator(), .heap = &vm.heap, .atoms = &vm.atoms, .source = source };
    const code = compiler.compileScript(program) catch |err| return vm.syntaxError(err, compiler.message, source, compiler.position);
    return vm.runCode(code, .undefined);
}

pub fn runJobs(vm: *Vm) Error!void {
    while (vm.job_index < vm.jobs.items.len) {
        const job = vm.jobs.items[vm.job_index];
        vm.job_index += 1;
        try vm.poll();
        job.run(vm) catch |err| switch (err) {
            error.JsException => {},
            else => return err,
        };
    }
    vm.jobs.clearRetainingCapacity();
    vm.job_index = 0;
}

pub fn iterate(vm: *Vm, iterable: Value, context: anytype, comptime each: fn (@TypeOf(context), Value) Error!void) Error!void {
    if (iterable.isObject() and vm.hasFastIteration(iterable.asObject())) {
        const o = iterable.asObject();
        var i: u32 = 0;
        while (i < o.length) : (i += 1) try each(context, if (i < o.element_count and o.elements[i] != .empty) o.elements[i] else try vm.get(iterable, .int(@intCast(i))));
        return;
    }
    const f = try vm.getMethod(iterable, vm.wellKnown(.iterator)) orelse return vm.throwType("object is not iterable", .{});
    const iterator = try vm.call(f, iterable, &.{});
    if (!iterator.isObject()) return vm.throwType("Result of the Symbol.iterator method is not an object", .{});
    const next = try vm.get(iterator, vm.name(.next));
    while (true) {
        const result = try vm.call(next, iterator, &.{});
        if (!result.isObject()) return vm.throwType("Iterator result is not an object", .{});
        if ((try vm.get(result, vm.name(.done))).truthy()) return;
        const value = try vm.get(result, vm.name(.value));
        each(context, value) catch |err| {
            if (err != error.JsException) return err;
            const saved = vm.exception;
            if (vm.getMethod(iterator, vm.name(.@"return")) catch null) |r| _ = vm.call(r, iterator, &.{}) catch {};
            vm.exception = saved;
            return error.JsException;
        };
    }
}

pub fn hasFastIteration(vm: *Vm, o: *Object) bool {
    const r = vm.realm;
    if (o.class != .array or o.shape.prototype != r.get(.array_prototype)) return false;
    if (o.shape.dictionary) return false;
    if (r.iteration_epoch == vm.heap.prototype_epoch) return true;
    const p = r.get(.array_prototype);
    const e = p.shape.find(vm.wellKnown(.iterator)) orelse return false;
    if (e.flags.accessor or p.slot(e.slot).* != Value.object(r.get(.array_values))) return false;
    const ip = r.get(.array_iterator_prototype);
    const n = ip.shape.find(vm.name(.next)) orelse return false;
    if (n.flags.accessor or ip.slot(n.slot).* != Value.object(r.get(.array_iterator_next))) return false;
    r.iteration_epoch = vm.heap.prototype_epoch;
    return true;
}

pub fn iterResult(vm: *Vm, value: Value, done: bool) Error!Value {
    const o = try vm.newObject();
    const before = o.shape;
    if (vm.result_shape.from == before) {
        o.inline_slots[0..2].* = .{ value, .boolean(done) };
        o.shape = vm.result_shape.to;
        return .object(o);
    }
    try o.addProperty(&vm.heap, vm.name(.value), value, .data);
    try o.addProperty(&vm.heap, vm.name(.done), .boolean(done), .data);
    vm.result_shape = .{ .from = before, .to = o.shape };
    return .object(o);
}
