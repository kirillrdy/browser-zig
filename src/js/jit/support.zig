const std = @import("std");
const Vm = @import("../Vm.zig");
const Value = @import("../value.zig").Value;
const bytecode = @import("../bytecode.zig");
const object = @import("../object.zig");
const interpreter = @import("../interpreter.zig");
const jit = @import("../jit.zig");

pub const failed: u64 = std.math.maxInt(u64);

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

pub fn getProperty(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    return give(vm, vm.getCached(frame.registers[i.b], &frame.code.caches[i.cacheIndex()]));
}

pub fn setProperty(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    vm.setCached(frame.registers[i.a], &frame.code.caches[i.cacheIndex()], frame.registers[i.b], frame.code.strict) catch |err| return fail(vm, err);
    return 0;
}

pub fn getIndex(vm: *Vm, frame: *Vm.Frame, index: u32) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    return give(vm, interpreter.getIndex(vm, frame.registers[i.b], frame.registers[i.c]));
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
    const entered = interpreter.beginCall(vm, frame, i) catch |err| return fail(vm, err);
    frame.return_address = back;
    if (entered) return pushed(vm);
    vm.jit.result = frame.registers[i.a];
    return 0;
}

pub fn construct(vm: *Vm, frame: *Vm.Frame, index: u32, back: usize) callconv(.c) u64 {
    const i = frame.code.instructions[index];
    const entered = interpreter.beginConstruct(vm, frame, i) catch |err| return fail(vm, err);
    frame.return_address = back;
    if (entered) return pushed(vm);
    vm.jit.result = frame.registers[i.a];
    return 0;
}
