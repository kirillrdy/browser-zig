const std = @import("std");
const Vm = @import("../Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const function = @import("../function.zig");
const Value = @import("../value.zig").Value;
const object = @import("../object.zig");
const Object = object.Object;

pub const Method = struct { []const u8, function.NativeFn, u32 };

fn keyOf(vm: *Vm, name: []const u8) Error!Value {
    if (std.mem.startsWith(u8, name, "@@")) return vm.wellKnown(std.meta.stringToEnum(Vm.WellKnown, name[2..]).?);
    return vm.keyFrom(name);
}

fn displayName(vm: *Vm, name: []const u8) Error!Value {
    if (!std.mem.startsWith(u8, name, "@@")) return .string(try vm.intern(name));
    var buffer: [64]u8 = undefined;
    return .string(try vm.internLatin1(std.fmt.bufPrint(&buffer, "[Symbol.{s}]", .{name[2..]}) catch unreachable));
}

pub fn method(vm: *Vm, o: *Object, name: []const u8, f: function.NativeFn, length: u32, magic: u32) Error!*Object {
    const n = try vm.newNative(try displayName(vm, name), f, .{ .length = length, .magic = magic });
    try vm.define(o, try keyOf(vm, name), .object(n), .method);
    return n;
}

pub fn methods(vm: *Vm, o: *Object, list: []const Method) Error!void {
    for (list) |m| _ = try method(vm, o, m[0], m[1], m[2], 0);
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

/// Defines a global that `load` makes when it is first used. `load` gets `value` as its first capture.
pub fn lazyGlobal(vm: *Vm, name: []const u8, load: function.NativeFn, value: Value) Error!void {
    const key = try vm.keyFrom(name);
    const get = try vm.newNative(key, load, .{ .captures = .{ value, .undefined, .undefined } });
    const set = try vm.newNative(key, replaceGlobal, .{ .length = 1, .captures = .{ key, .undefined, .undefined } });
    try vm.defineAccessor(vm.realm.global, key, get, set, .{ .configurable = true });
}

fn replaceGlobal(vm: *Vm, c: *const Call) Error!Value {
    try vm.define(vm.realm.global, c.native().captures[0], c.arg(0), .method);
    return .undefined;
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

/// Puts everything that `iterable` gives into an array.
pub fn listFromIterable(vm: *Vm, iterable: Value) Error!*Object {
    const list = try vm.newArray(&.{});
    const Context = struct { vm: *Vm, list: *Object };
    try vm.iterate(iterable, Context{ .vm = vm, .list = list }, struct {
        fn each(x: Context, v: Value) Error!void {
            try x.list.push(&x.vm.heap, v);
        }
    }.each);
    return list;
}

fn field(vm: *Vm, v: Value, name: Vm.Name) Error!?Value {
    return if (try vm.hasProperty(v.asObject(), vm.name(name))) try vm.get(v, vm.name(name)) else null;
}

pub fn toDescriptor(vm: *Vm, v: Value) Error!Vm.Descriptor {
    if (!v.isObject()) return vm.throwType("Property description must be an object", .{});
    var d: Vm.Descriptor = .{};
    if (try field(vm, v, .enumerable)) |x| d.enumerable = x.truthy();
    if (try field(vm, v, .configurable)) |x| d.configurable = x.truthy();
    d.value = try field(vm, v, .value);
    if (try field(vm, v, .writable)) |x| d.writable = x.truthy();
    d.getter = try field(vm, v, .get);
    if (d.getter) |g| if (g != .undefined and !Vm.isCallable(g)) return vm.throwType("Getter must be a function", .{});
    d.setter = try field(vm, v, .set);
    if (d.setter) |s| if (s != .undefined and !Vm.isCallable(s)) return vm.throwType("Setter must be a function", .{});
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
