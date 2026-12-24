//! Values and calls between JavaScript and WebAssembly.
const std = @import("std");
const Vm = @import("../js/Vm.zig");
const Value = @import("../js/value.zig").Value;
const Object = @import("../js/object.zig").Object;
const Native = @import("../js/function.zig").Native;
const BigInt = @import("../js/bigint.zig").BigInt;
const toBigInt = @import("../js/builtins/number.zig").toBigInt;
const code = @import("code.zig");
const ValType = code.ValType;
const store = @import("store.zig");
const Function = store.Function;
const interpreter = @import("interpreter.zig");
const Error = Vm.Error;

pub fn toValue(vm: *Vm, t: ValType, bits: u64) Error!Value {
    return switch (t) {
        .i32 => .int(@bitCast(@as(u32, @truncate(bits)))),
        .i64 => .bigint(try BigInt.fromInt(&vm.heap, @bitCast(bits))),
        .f32 => .from(@as(f32, @bitCast(@as(u32, @truncate(bits))))),
        .f64 => .number(@bitCast(bits)),
        .externref => @fromBackingInt(@intCast(bits)),
        .funcref => if (bits == 0) .null else .object(try functionObject(vm, @ptrFromInt(bits))),
        .bottom => unreachable,
    };
}

pub fn fromValue(vm: *Vm, t: ValType, v: Value) Error!u64 {
    return switch (t) {
        .i32 => @as(u32, @bitCast(try vm.toInt32(v))),
        .i64 => (try toBigInt(vm, v)).low64(),
        .f32 => @as(u32, @bitCast(@as(f32, @floatCast(try vm.toNumber(v))))),
        .f64 => @bitCast(try vm.toNumber(v)),
        .externref => @backingInt(v),
        .funcref => if (v == .null) 0 else @intFromPtr(exportedFunction(v) orelse return vm.throwType("WebAssembly objects are opaque: function-typed object expected", .{})),
        .bottom => unreachable,
    };
}

/// The function behind an object, if it is one that was exported by an instance.
pub fn exportedFunction(v: Value) ?*Function {
    if (!v.isObject() or v.asObject().class != .native_function) return null;
    const n = v.asObject().cell(Native);
    return if (n.function == callExported) n.captures[0].asCell(Function) else null;
}

pub fn functionObject(vm: *Vm, f: *Function) Error!*Object {
    if (f.object) |o| return o;
    var buffer: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&buffer, "{d}", .{f.index}) catch unreachable;
    const o = try vm.newNative(try vm.newString(name), callExported, .{
        .length = @intCast(vm.wasm.types.get(f.type).params.len),
        .captures = .{ .cell(f), .undefined, .undefined },
    });
    f.object = o;
    return o;
}

fn callExported(vm: *Vm, c: *const Vm.Call) Error!Value {
    const f = c.native().captures[0].asCell(Function);
    const t = vm.wasm.types.get(f.type);
    var few: [16]u64 = undefined;
    const slots = if (t.params.len + t.results.len <= few.len) few[0 .. t.params.len + t.results.len] else try vm.gpa.alloc(u64, t.params.len + t.results.len);
    defer if (slots.ptr != &few) vm.gpa.free(slots);
    // References among many arguments are only alive through the call's own.
    for (t.params, slots[0..t.params.len], 0..) |p, *s, i| s.* = try fromValue(vm, p, c.arg(i));
    const results = slots[t.params.len..];
    interpreter.call(vm, f, slots[0..t.params.len], results) catch |err| return raise(vm, err);
    switch (results.len) {
        0 => return .undefined,
        1 => return toValue(vm, t.results[0], results[0]),
        else => {
            const list = try vm.newArray(&.{});
            for (t.results, results) |r, bits| try list.push(&vm.heap, try toValue(vm, r, bits));
            return .object(list);
        },
    }
}

/// Calls a JavaScript function with the arguments in the slots, and puts the results there.
pub fn callHost(vm: *Vm, f: *Function, slots: [*]u64) Error!void {
    const t = vm.wasm.types.get(f.type);
    var few: [16]Value = undefined;
    const args = if (t.params.len <= few.len) few[0..t.params.len] else try vm.gpa.alloc(Value, t.params.len);
    defer if (args.ptr != &few) vm.gpa.free(args);
    @memset(args, .undefined);
    const list: std.ArrayList(Value) = .fromOwnedSlice(args);
    try vm.guard(&list);
    defer vm.unguard();
    for (t.params, args, 0..) |p, *a, i| a.* = try toValue(vm, p, slots[i]);
    const r = try vm.call(f.kind.host, .undefined, args);
    switch (t.results.len) {
        0 => {},
        1 => slots[0] = try fromValue(vm, t.results[0], r),
        else => {
            const all = try vm.newArray(&.{});
            const Context = struct { vm: *Vm, all: *Object };
            try vm.iterate(r, Context{ .vm = vm, .all = all }, struct {
                fn each(x: Context, v: Value) Error!void {
                    try x.all.push(&x.vm.heap, v);
                }
            }.each);
            if (all.element_count != t.results.len) return vm.throwType("multi-return length mismatch", .{});
            for (t.results, 0..) |want, i| slots[i] = try fromValue(vm, want, all.items()[i]);
        },
    }
}

pub fn raise(vm: *Vm, err: interpreter.Error) Error {
    const message = switch (err) {
        error.JsException, error.OutOfMemory, error.Terminated => |e| return e,
        error.StackOverflow => return vm.throwRange("Maximum call stack size exceeded", .{}),
        error.Unreachable => "unreachable",
        error.OutOfBounds => "memory access out of bounds",
        error.TableOutOfBounds => "table index is out of bounds",
        error.ElementOutOfBounds => "element segment out of bounds",
        error.DataOutOfBounds => "data segment out of bounds",
        error.BadIndirectCall => "null function or function signature mismatch",
        error.DivideByZero => "divide by zero",
        error.RemainderByZero => "remainder by zero",
        error.DivideOverflow => "divide result unrepresentable",
        error.NotAnInteger => "float unrepresentable in integer range",
    };
    return vm.throwError(.runtime_error, "{s}", .{message});
}
