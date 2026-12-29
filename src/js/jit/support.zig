const std = @import("std");
const Vm = @import("../Vm.zig");
const Value = @import("../value.zig").Value;
const bytecode = @import("../bytecode.zig");
const object = @import("../object.zig");
const interpreter = @import("../interpreter.zig");
const jit = @import("../jit.zig");
const function = @import("../function.zig");
const generator = @import("../generator.zig");
const object_builtins = @import("../builtins/object.zig");

pub const failed: u64 = std.math.maxInt(u64);
/// A frame has been pushed, and its code is at `Vm.jit.target`.
pub const entered_getter: u64 = std.math.maxInt(u64) - 1;

pub const Helper = *const fn (*Vm, *Vm.Frame, u32) callconv(.c) u64;

fn fail(vm: *Vm, err: Vm.Error) u64 {
    vm.jit.failure = err;
    return failed;
}

fn give(vm: *Vm, result: Vm.Error!Value) u64 {
    return @backingInt(result catch |err| return fail(vm, err));
}

pub fn step(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    frame.pc = index;
    return interpreter.step(vm) catch |err| fail(vm, err);
}

/// `back` is where a getter returns to.
pub fn getProperty(vm: *Vm, frame: *Vm.Frame, index: u32, back: usize) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const base = frame.registers[i.b];
    const cache = &frame.code.caches[i.cacheIndex()];
    if (base.isString()) if (vm.stringMember(cache.key)) |v| return @backingInt(v);
    if (base.isObject()) if (vm.knownGetter(base.asObject(), cache.key)) |getter| switch (getter.class) {
        .function => {
            const code = getter.cell(bytecode.Closure).code;
            if (code.call_entry != 0 and code.isPlain()) {
                vm.pushFrame(getter, base, .undefined, &.{}, false) catch |err| return fail(vm, err);
                vm.frames[vm.depth - 1].destination = i.a;
                frame.return_address = back;
                vm.jit.target = jit.entry(code, 0);
                return entered_getter;
            }
        },
        .native_function => {
            vm.checkNative() catch |err| return fail(vm, err);
            const n = getter.cell(function.Native);
            const saved = vm.realm;
            vm.realm = n.realm;
            const v = n.function(vm, &.{ .this = base, .args = &.{}, .callee = getter });
            vm.realm = saved;
            return give(vm, v);
        },
        else => {},
    };
    return give(vm, vm.getCached(base, cache));
}

pub fn setProperty(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    vm.setCached(frame.registers[i.a], &frame.code.caches[i.cacheIndex()], frame.registers[i.b], frame.code.strict) catch |err| return fail(vm, err);
    return 0;
}

pub fn getIndex(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const key = frame.registers[i.c];
    if (frame.registers[i.b].isObject() and key.isString()) if (vm.knownMember(frame.registers[i.b].asObject(), key.asString())) |v| return @backingInt(v);
    return give(vm, interpreter.getIndex(vm, frame.registers[i.b], key));
}

pub fn add(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    return give(vm, interpreter.add(vm, frame.registers[i.b], frame.registers[i.c]));
}

pub fn remainder(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const a = frame.registers[i.b];
    const b = frame.registers[i.c];
    if (a.isNumber() and b.isNumber()) return @backingInt(Value.number(interpreter.remainder(a.asNumber(), b.asNumber())));
    return give(vm, interpreter.arithmetic(vm, .mod, a, b));
}

pub fn typeOf(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    return @backingInt(vm.typeofName(frame.registers[frame.code.instructions[index].b]));
}

pub fn newObject(vm: *Vm, _: *Vm.Frame, _: u32) callconv(.c) u64 {
    const o = vm.newObject() catch |err| return fail(vm, err);
    return @backingInt(Value.object(o));
}

pub fn closure(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const o = vm.newClosure(frame.code.functions[frame.code.instructions[index].index()], frame) catch |err| return fail(vm, err);
    return @backingInt(Value.object(o));
}

pub fn newArray(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const count = frame.code.instructions[index].index();
    const o = vm.newObjectFrom(.array_prototype, .array) catch |err| return fail(vm, err);
    if (count > 0) o.reserveElements(&vm.heap, count) catch |err| return fail(vm, err);
    return @backingInt(Value.object(o));
}

pub fn arrayPush(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    frame.registers[i.a].asObject().push(&vm.heap, frame.registers[i.b]) catch |err| return fail(vm, err);
    return 0;
}

pub fn closeUpvalues(_: *Vm, frame: *Vm.Frame, _: u32) callconv(.c) u64 {
    Vm.closeUpvalues(frame, 0);
    return 0;
}

pub fn setIndex(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    interpreter.setIndex(vm, frame, i) catch |err| return fail(vm, err);
    return 0;
}

pub fn defineField(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    interpreter.defineField(vm, frame, frame.code.instructions[index]) catch |err| return fail(vm, err);
    return 0;
}

pub fn forInStart(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    return give(vm, generator.ForIn.start(vm, frame.registers[frame.code.instructions[index].b]));
}

pub fn forInNext(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const f = frame.registers[frame.code.instructions[index].b].asCell(generator.ForIn);
    if (f.nextOwn()) |key| return @backingInt(key);
    const key = f.next(vm) catch |err| return fail(vm, err);
    return @backingInt(key orelse Value.empty);
}

pub fn looseEquals(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const x, const y = if (i.op == .jump_eq) .{ i.a, i.b } else .{ i.b, i.c };
    return @intFromBool(vm.looseEquals(frame.registers[x], frame.registers[y]) catch |err| return fail(vm, err));
}

pub fn inOp(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const target = frame.registers[i.c];
    if (!target.isObject()) return fail(vm, vm.throwType("Cannot use 'in' operator to search for a key in a non-object", .{}));
    const key = vm.toKey(frame.registers[i.b]) catch |err| return fail(vm, err);
    const has = vm.hasProperty(target.asObject(), key) catch |err| return fail(vm, err);
    return @backingInt(Value.boolean(has));
}

pub fn instanceOf(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const ok = vm.instanceOf(frame.registers[i.b], frame.registers[i.c]) catch |err| return fail(vm, err);
    return @backingInt(Value.boolean(ok));
}

pub fn copyProperties(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const excluded: []const Value = if (i.x == 1) frame.registers[i.c..][0..frame.code.instructions[index + 1].a] else &.{};
    interpreter.copyProperties(vm, frame.registers[i.a].asObject(), frame.registers[i.b], excluded) catch |err| return fail(vm, err);
    return 0;
}

pub fn createRest(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const o = vm.newArray(if (frame.arguments.len > i.b) frame.arguments[i.b..] else &.{}) catch |err| return fail(vm, err);
    return @backingInt(Value.object(o));
}

pub fn createArguments(vm: *Vm, frame: *Vm.Frame, _: u32) callconv(.c) u64 {
    const o = interpreter.createArguments(vm, frame) catch |err| return fail(vm, err);
    return @backingInt(Value.object(o));
}

pub fn arraySpread(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const Context = struct { vm: *Vm, o: *object.Object };
    vm.iterate(frame.registers[i.b], Context{ .vm = vm, .o = frame.registers[i.a].asObject() }, struct {
        fn each(c: Context, v: Value) Vm.Error!void {
            try c.o.push(&c.vm.heap, v);
        }
    }.each) catch |err| return fail(vm, err);
    return 0;
}

pub fn truthy(v: Value) callconv(.c) u64 {
    return @intFromBool(v.truthy());
}

pub fn strictEquals(a: Value, b: Value) callconv(.c) u64 {
    return @intFromBool(a.strictEquals(b));
}

fn pushed(vm: *Vm) u64 {
    const code = vm.frames[vm.depth - 1].code;
    if (!jit.warm(vm, code, interpreter.call_heat)) return 1;
    return jit.entry(code, 0);
}

pub fn call(vm: *Vm, frame: *Vm.Frame, index: u32, back: usize) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const callee = frame.registers[i.b];
    if (callee.isObject() and callee.asObject().class == .native_function) {
        const n = callee.asObject().cell(function.Native);
        if (n.function != &object_builtins.call and n.function != &object_builtins.apply) {
            vm.checkNative() catch |err| return fail(vm, err);
            const saved = vm.realm;
            vm.realm = n.realm;
            const v = n.function(vm, &.{ .this = frame.registers[i.b + 1], .args = frame.registers[i.b + 2 ..][0..i.c], .callee = callee.asObject() }) catch |err| {
                vm.realm = saved;
                return fail(vm, err);
            };
            vm.realm = saved;
            frame.return_address = back;
            frame.registers[i.a] = v;
            vm.jit.result = v;
            return 0;
        }
    }
    const entered = interpreter.beginCall(vm, frame, i) catch |err| return fail(vm, err);
    frame.return_address = back;
    if (entered) return pushed(vm);
    vm.jit.result = frame.registers[i.a];
    return 0;
}

pub fn callNativeGetter(vm: *Vm, frame: *Vm.Frame, index: u32, getter: *object.Object, receiver: Value) callconv(.c) u64 {
    frame.pc = index + 1;
    vm.checkNative() catch |err| return fail(vm, err);
    const n = getter.cell(function.Native);
    const saved = vm.realm;
    vm.realm = n.realm;
    const v = n.function(vm, &.{ .this = receiver, .args = &.{}, .callee = getter });
    vm.realm = saved;
    return give(vm, v);
}

pub fn callJsGetter(vm: *Vm, frame: *Vm.Frame, index: u32, back: usize, getter: *object.Object, receiver: Value) callconv(.c) u64 {
    frame.pc = index + 1;
    const code = getter.cell(bytecode.Closure).code;
    if (code.call_entry != 0 and code.isPlain()) {
        vm.pushFrame(getter, receiver, .undefined, &.{}, false) catch |err| return fail(vm, err);
        vm.frames[vm.depth - 1].destination = frame.code.instructions[index].a;
        frame.return_address = back;
        vm.jit.target = jit.entry(code, 0);
        return entered_getter;
    }
    return give(vm, vm.call(.object(getter), receiver, &.{}));
}

pub fn callNativeSetter(vm: *Vm, frame: *Vm.Frame, index: u32, setter: *object.Object, receiver: Value, value: Value) callconv(.c) u64 {
    frame.pc = index + 1;
    vm.checkNative() catch |err| return fail(vm, err);
    const n = setter.cell(function.Native);
    const saved = vm.realm;
    vm.realm = n.realm;
    const args = [1]Value{value};
    _ = n.function(vm, &.{ .this = receiver, .args = &args, .callee = setter }) catch |err| {
        vm.realm = saved;
        return fail(vm, err);
    };
    vm.realm = saved;
    return 0;
}

pub fn callNative(vm: *Vm, frame: *Vm.Frame, index: u32, callee: *object.Object, args_base: [*]const Value, argc: usize) callconv(.c) u64 {
    frame.pc = index + 1;
    vm.checkNative() catch |err| return fail(vm, err);
    const n = callee.cell(function.Native);
    const saved = vm.realm;
    vm.realm = n.realm;
    const v = n.function(vm, &.{ .this = args_base[0], .args = args_base[1..][0..argc], .callee = callee });
    vm.realm = saved;
    return give(vm, v);
}

pub fn callNativeApply(vm: *Vm, frame: *Vm.Frame, index: u32, callee: *object.Object, args_ptr: [*]const Value, argc: usize) callconv(.c) u64 {
    frame.pc = index + 1;
    vm.checkNative() catch |err| return fail(vm, err);
    const i = frame.code.instructions[index];
    const this_val = if (i.c >= 1) frame.registers[i.b + 2] else Value.undefined;
    var buf: [16]Value = undefined;
    if (argc > 0) @memcpy(buf[0..argc], args_ptr[0..argc]);
    const n = callee.cell(function.Native);
    const saved = vm.realm;
    vm.realm = n.realm;
    const v = n.function(vm, &.{ .this = this_val, .args = buf[0..argc], .callee = callee });
    vm.realm = saved;
    return give(vm, v);
}

pub fn construct(vm: *Vm, frame: *Vm.Frame, index: u32, back: usize, site_ptr: usize) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const entered = interpreter.beginConstruct(vm, frame, i) catch |err| return fail(vm, err);
    frame.return_address = back;
    if (entered) {
        const next = &vm.frames[vm.depth - 1];
        const entry = pushed(vm);
        if (site_ptr != 0 and entry > 1 and next.is_construct and next.this.isObject() and next.callee.class == .function) {
            const c = next.callee.cell(bytecode.Closure);
            if (!c.code.is_derived and c.code.construct_entry != 0) {
                if (next.callee.shape.find(vm.name(.prototype))) |e| {
                    if (!e.flags.accessor and e.slot < object.Object.inline_count) {
                        const proto_val = next.callee.inline_slots[e.slot];
                        if (proto_val.isObject()) {
                            const proto = proto_val.asObject();
                            if (proto.child_shape == next.this.asObject().shape) {
                                const site: *jit.ConstructSite = @ptrFromInt(site_ptr);
                                site.* = .{
                                    .callee = next.callee,
                                    .callee_shape = next.callee.shape,
                                    .expected_proto = proto_val,
                                    .instance_shape = next.this.asObject().shape,
                                    .closure = c,
                                    .code = c.code,
                                    .realm = c.realm,
                                    .upvalue_table = c.upvalues().ptr,
                                    .entry = c.code.construct_entry,
                                    .register_count = c.code.register_count,
                                    .proto_offset = @offsetOf(object.Object, "inline_slots") + @as(usize, e.slot) * 8,
                                };
                            }
                        }
                    }
                }
            }
        }
        return entry;
    }
    vm.jit.result = frame.registers[i.a];
    return 0;
}
