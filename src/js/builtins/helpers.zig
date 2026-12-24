const std = @import("std");
const Vm = @import("../Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const function = @import("../function.zig");
const Value = @import("../value.zig").Value;
const object = @import("../object.zig");
const Object = object.Object;

pub const Method = struct { []const u8, function.NativeFn, u32 };

pub fn keyOf(vm: *Vm, name: []const u8) Error!Value {
    if (std.mem.startsWith(u8, name, "@@")) return vm.wellKnown(std.meta.stringToEnum(Vm.WellKnown, name[2..]).?);
    return vm.keyFrom(name);
}

fn displayName(vm: *Vm, name: []const u8) Error!Value {
    if (!std.mem.startsWith(u8, name, "@@")) return .string(try vm.intern(name));
    var buffer: [64]u8 = undefined;
    return .string(try vm.internLatin1(std.fmt.bufPrint(&buffer, "[Symbol.{s}]", .{name[2..]}) catch unreachable));
}

pub fn methods(vm: *Vm, o: *Object, list: []const Method) Error!void {
    for (list) |m| {
        const f = try vm.newNative(try displayName(vm, m[0]), m[1], .{ .length = m[2] });
        try vm.define(o, try keyOf(vm, m[0]), .object(f), .method);
    }
}

pub fn constructor(vm: *Vm, name: []const u8, f: function.NativeFn, length: u32, prototype: *Object) Error!*Object {
    return constructorMagic(vm, name, f, length, prototype, 0);
}

pub fn constructorMagic(vm: *Vm, name: []const u8, f: function.NativeFn, length: u32, prototype: *Object, magic: u32) Error!*Object {
    return constructorOn(vm, vm.realm.global, name, f, length, prototype, magic);
}

pub fn constructorOn(vm: *Vm, holder: *Object, name: []const u8, f: function.NativeFn, length: u32, prototype: *Object, magic: u32) Error!*Object {
    const key = try vm.keyFrom(name);
    const o = try vm.newNative(key, f, .{ .length = length, .constructor = true, .magic = magic });
    try vm.define(o, vm.name(.prototype), .object(prototype), .constant);
    try vm.define(prototype, vm.name(.constructor), .object(o), .method);
    try vm.define(holder, key, .object(o), .method);
    return o;
}

pub fn getter(vm: *Vm, o: *Object, name: []const u8, f: function.NativeFn) Error!void {
    return accessor(vm, o, name, f, null, 0);
}

pub fn accessor(vm: *Vm, o: *Object, name: []const u8, get: function.NativeFn, set: ?function.NativeFn, magic: u32) Error!void {
    const own = (try displayName(vm, name)).asString();
    const h = &vm.heap;
    const String = @import("../string.zig").String;
    const g = try vm.newNative(.string(try vm.concat(try String.fromLatin1(h, "get "), own)), get, .{ .magic = magic });
    const s: ?*Object = if (set) |f| try vm.newNative(.string(try vm.concat(try String.fromLatin1(h, "set "), own)), f, .{ .length = 1, .magic = magic }) else null;
    try vm.defineAccessor(o, try keyOf(vm, name), g, s, .{ .configurable = true });
}

pub fn tag(vm: *Vm, o: *Object, text: []const u8) Error!void {
    try vm.define(o, vm.wellKnown(.toStringTag), .string(try vm.internLatin1(text)), .read_only);
}

pub fn constant(vm: *Vm, o: *Object, name: []const u8, v: Value) Error!void {
    try vm.define(o, try vm.keyFrom(name), v, .constant);
}

pub fn returnUndefined(_: *Vm, _: *const Call) Error!Value {
    return .undefined;
}

pub fn returnNull(_: *Vm, _: *const Call) Error!Value {
    return .null;
}

pub fn returnTrue(_: *Vm, _: *const Call) Error!Value {
    return .true;
}

pub fn returnFalse(_: *Vm, _: *const Call) Error!Value {
    return .false;
}

fn returnThis(_: *Vm, c: *const Call) Error!Value {
    return c.this;
}

pub fn speciesGetter(vm: *Vm, o: *Object) Error!void {
    return getter(vm, o, "@@species", returnThis);
}

pub fn thisMethod(vm: *Vm, o: *Object, name: []const u8) Error!void {
    return methods(vm, o, &.{.{ name, returnThis, 0 }});
}

pub fn speciesConstructor(vm: *Vm, o: Value, fallback: Value) Error!Value {
    const c = try vm.get(o, vm.name(.constructor));
    if (c == .undefined) return fallback;
    if (!c.isObject()) return vm.throwType("object.constructor is not an object", .{});
    const s = try vm.get(c, vm.wellKnown(.species));
    if (s.isNullish()) return fallback;
    if (!Vm.isConstructor(s)) return vm.throwType("object.constructor[Symbol.species] is not a constructor", .{});
    return s;
}

pub fn toDescriptor(vm: *Vm, v: Value) Error!Vm.Descriptor {
    if (!v.isObject()) return vm.throwType("Property description must be an object", .{});
    const o = v.asObject();
    var d: Vm.Descriptor = .{};
    if (try vm.hasProperty(o, vm.name(.enumerable))) d.enumerable = (try vm.get(v, vm.name(.enumerable))).truthy();
    if (try vm.hasProperty(o, vm.name(.configurable))) d.configurable = (try vm.get(v, vm.name(.configurable))).truthy();
    if (try vm.hasProperty(o, vm.name(.value))) d.value = try vm.get(v, vm.name(.value));
    if (try vm.hasProperty(o, vm.name(.writable))) d.writable = (try vm.get(v, vm.name(.writable))).truthy();
    if (try vm.hasProperty(o, vm.name(.get))) {
        d.getter = try vm.get(v, vm.name(.get));
        if (d.getter.? != .undefined and !Vm.isCallable(d.getter.?)) return vm.throwType("Getter must be a function", .{});
    }
    if (try vm.hasProperty(o, vm.name(.set))) {
        d.setter = try vm.get(v, vm.name(.set));
        if (d.setter.? != .undefined and !Vm.isCallable(d.setter.?)) return vm.throwType("Setter must be a function", .{});
    }
    if (d.isAccessor() and (d.value != null or d.writable != null)) return vm.throwType("Invalid property descriptor. Cannot both specify accessors and a value or writable attribute", .{});
    return d;
}

pub fn fromDescriptor(vm: *Vm, d: Vm.Descriptor) Error!*Object {
    const o = try vm.newObject();
    if (d.value) |v| try vm.createData(o, vm.name(.value), v);
    if (d.writable) |v| try vm.createData(o, vm.name(.writable), .boolean(v));
    if (d.getter) |v| try vm.createData(o, vm.name(.get), v);
    if (d.setter) |v| try vm.createData(o, vm.name(.set), v);
    if (d.enumerable) |v| try vm.createData(o, vm.name(.enumerable), .boolean(v));
    if (d.configurable) |v| try vm.createData(o, vm.name(.configurable), .boolean(v));
    return o;
}

pub fn fromProperty(vm: *Vm, p: Vm.Property) Error!Value {
    var d: Vm.Descriptor = .{ .enumerable = p.flags.enumerable, .configurable = p.flags.configurable };
    if (p.flags.accessor) {
        d.getter = if (p.getter) |g| .object(g) else .undefined;
        d.setter = if (p.setter) |s| .object(s) else .undefined;
    } else {
        d.value = p.value;
        d.writable = p.flags.writable;
    }
    return .object(try fromDescriptor(vm, d));
}
