const std = @import("std");
const Heap = @import("Heap.zig");
const Vm = @import("Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const Object = object.Object;
const helpers = @import("builtins/helpers.zig");

pub const Proxy = struct {
    target: ?*Object,
    handler: ?*Object,
    constructor: bool,

    pub fn trace(p: *Proxy, h: *Heap) void {
        h.markOptional(p.target);
        h.markOptional(p.handler);
    }
};

const Trap = struct { target: *Object, handler: Value, function: ?Value };

fn trap(vm: *Vm, o: *Object, name: Vm.Name) Error!Trap {
    try vm.checkNative();
    const p = o.cell(Proxy);
    const handler: Value = .object(p.handler orelse return vm.throwType("Cannot perform '{s}' on a proxy that has been revoked", .{@tagName(name)}));
    return .{ .target = p.target.?, .handler = handler, .function = try vm.getMethod(handler, vm.name(name)) };
}

pub fn create(vm: *Vm, target: Value, handler: Value) Error!*Object {
    if (!target.isObject() or !handler.isObject()) return vm.throwType("Cannot create proxy with a non-object as target or handler", .{});
    const p = try vm.heap.create(Proxy);
    p.* = .{ .target = target.asObject(), .handler = handler.asObject(), .constructor = Vm.isConstructor(target) };
    const o = try vm.newObjectWith(null, .proxy);
    o.data = .{ .cell = p };
    o.callable = target.asObject().callable;
    return o;
}

pub fn getPrototypeOf(vm: *Vm, o: *Object) Error!?*Object {
    const t = try trap(vm, o, .getPrototypeOf);
    const f = t.function orelse return vm.getPrototypeOf(t.target);
    const r = try vm.call(f, t.handler, &.{.object(t.target)});
    if (!r.isObject() and r != .null) return vm.throwType("'getPrototypeOf' on proxy: trap returned neither object nor null", .{});
    if (!try vm.isExtensible(t.target) and try vm.getPrototypeOf(t.target) != r.toObjectOrNull())
        return vm.throwType("'getPrototypeOf' on proxy: proxy target is non-extensible but the trap did not return its actual prototype", .{});
    return r.toObjectOrNull();
}

pub fn setPrototypeOf(vm: *Vm, o: *Object, p: ?*Object) Error!bool {
    const t = try trap(vm, o, .setPrototypeOf);
    const f = t.function orelse return vm.setPrototypeOf(t.target, p);
    if (!(try vm.call(f, t.handler, &.{ .object(t.target), .from(p) })).truthy()) return false;
    if (!try vm.isExtensible(t.target) and try vm.getPrototypeOf(t.target) != p)
        return vm.throwType("'setPrototypeOf' on proxy: trap returned truish for setting a new prototype on the non-extensible proxy target", .{});
    return true;
}

pub fn isExtensible(vm: *Vm, o: *Object) Error!bool {
    const t = try trap(vm, o, .isExtensible);
    const f = t.function orelse return vm.isExtensible(t.target);
    const r = (try vm.call(f, t.handler, &.{.object(t.target)})).truthy();
    if (r != try vm.isExtensible(t.target)) return vm.throwType("'isExtensible' on proxy: trap result does not reflect extensibility of proxy target", .{});
    return r;
}

pub fn preventExtensions(vm: *Vm, o: *Object) Error!bool {
    const t = try trap(vm, o, .preventExtensions);
    const f = t.function orelse return vm.preventExtensions(t.target);
    const r = (try vm.call(f, t.handler, &.{.object(t.target)})).truthy();
    if (r and try vm.isExtensible(t.target)) return vm.throwType("'preventExtensions' on proxy: trap returned truish but the proxy target is extensible", .{});
    return r;
}

pub fn getOwn(vm: *Vm, o: *Object, key: Value) Error!?Vm.Property {
    if (key.isSymbol() and key.asSymbol().private) return null;
    const t = try trap(vm, o, .getOwnPropertyDescriptor);
    const f = t.function orelse return try vm.getOwn(t.target, key);
    const r = try vm.call(f, t.handler, &.{ .object(t.target), try vm.keyToValue(key) });
    if (!r.isObject() and r != .undefined) return vm.throwType("'getOwnPropertyDescriptor' on proxy: trap returned neither object nor undefined", .{});
    const actual = try vm.getOwn(t.target, key);
    if (r == .undefined) {
        const a = actual orelse return null;
        if (!a.flags.configurable or !try vm.isExtensible(t.target)) return vm.throwKey("'getOwnPropertyDescriptor' on proxy: trap returned undefined for property '{s}' which is non-configurable in the proxy target", key);
        return null;
    }
    const d = try helpers.toDescriptor(vm, r);
    const flags: object.Flags = .{
        .writable = d.writable orelse false,
        .enumerable = d.enumerable orelse false,
        .configurable = d.configurable orelse false,
        .accessor = d.isAccessor(),
    };
    if (actual) |a| {
        if (!a.flags.configurable and flags.configurable) return vm.throwKey("'getOwnPropertyDescriptor' on proxy: trap returned descriptor for property '{s}' that is incompatible with the existing property in the proxy target", key);
        if (!flags.configurable and a.flags.configurable) return vm.throwKey("'getOwnPropertyDescriptor' on proxy: trap reported non-configurability for property '{s}' which is configurable in the proxy target", key);
    } else {
        if (!try vm.isExtensible(t.target) or !flags.configurable) return vm.throwKey("'getOwnPropertyDescriptor' on proxy: trap returned descriptor for property '{s}' that does not exist in the proxy target", key);
    }
    return .{
        .value = d.value orelse .undefined,
        .getter = if (d.getter) |g| g.toObjectOrNull() else null,
        .setter = if (d.setter) |s| s.toObjectOrNull() else null,
        .flags = flags,
    };
}

pub fn defineOwn(vm: *Vm, o: *Object, key: Value, d: Vm.Descriptor) Error!bool {
    const t = try trap(vm, o, .defineProperty);
    const f = t.function orelse return vm.defineOwn(t.target, key, d);
    if (!(try vm.call(f, t.handler, &.{ .object(t.target), try vm.keyToValue(key), .object(try helpers.fromDescriptor(vm, d)) })).truthy()) return false;
    const actual = try vm.getOwn(t.target, key);
    if (actual == null) {
        if (!try vm.isExtensible(t.target) or d.configurable == false) return vm.throwKey("'defineProperty' on proxy: trap returned truish for adding property '{s}' to the non-extensible proxy target", key);
    } else if (d.configurable == false and actual.?.flags.configurable) {
        return vm.throwKey("'defineProperty' on proxy: trap returned truish for defining non-configurable property '{s}' which is either non-existent or configurable in the proxy target", key);
    }
    return true;
}

pub fn has(vm: *Vm, o: *Object, key: Value) Error!bool {
    const t = try trap(vm, o, .has);
    const f = t.function orelse return vm.hasProperty(t.target, key);
    const r = (try vm.call(f, t.handler, &.{ .object(t.target), try vm.keyToValue(key) })).truthy();
    if (!r) if (try vm.getOwn(t.target, key)) |a| if (!a.flags.configurable or !try vm.isExtensible(t.target))
        return vm.throwKey("'has' on proxy: trap returned falsish for property '{s}' which exists in the proxy target as non-configurable", key);
    return r;
}

pub fn get(vm: *Vm, o: *Object, key: Value, receiver: Value) Error!Value {
    const t = try trap(vm, o, .get);
    const f = t.function orelse return try vm.getFrom(t.target, key, receiver);
    const v = try vm.call(f, t.handler, &.{ .object(t.target), try vm.keyToValue(key), receiver });
    if (t.target.class != .proxy) if (try vm.getOwn(t.target, key)) |a| if (!a.flags.configurable) {
        if (!a.flags.accessor and !a.flags.writable and !v.sameValue(a.value) or a.flags.accessor and a.getter == null and v != .undefined)
            return vm.throwKey("'get' on proxy: property '{s}' is a read-only and non-configurable data property on the proxy target but the proxy did not return its actual value", key);
    };
    return v;
}

pub fn set(vm: *Vm, o: *Object, key: Value, value: Value, receiver: Value) Error!bool {
    const t = try trap(vm, o, .set);
    const f = t.function orelse return vm.setOn(t.target, key, value, receiver);
    if (!(try vm.call(f, t.handler, &.{ .object(t.target), try vm.keyToValue(key), value, receiver })).truthy()) return false;
    if (try vm.getOwn(t.target, key)) |a| if (!a.flags.configurable) {
        if (!a.flags.accessor and !a.flags.writable and !value.sameValue(a.value) or a.flags.accessor and a.setter == null)
            return vm.throwKey("'set' on proxy: trap returned truish for property '{s}' which exists in the proxy target as a non-configurable and non-writable data property with a different value", key);
    };
    return true;
}

pub fn delete(vm: *Vm, o: *Object, key: Value) Error!bool {
    const t = try trap(vm, o, .deleteProperty);
    const f = t.function orelse return vm.deleteOwn(t.target, key);
    if (!(try vm.call(f, t.handler, &.{ .object(t.target), try vm.keyToValue(key) })).truthy()) return false;
    if (try vm.getOwn(t.target, key)) |a| if (!a.flags.configurable or !try vm.isExtensible(t.target))
        return vm.throwKey("'deleteProperty' on proxy: trap returned truish for property '{s}' which is non-configurable in the proxy target", key);
    return true;
}

pub fn ownKeys(vm: *Vm, o: *Object, list: *std.ArrayList(Value)) Error!void {
    const t = try trap(vm, o, .ownKeys);
    const f = t.function orelse return vm.ownKeys(t.target, list);
    const r = try vm.call(f, t.handler, &.{.object(t.target)});
    if (!r.isObject()) return vm.throwType("CreateListFromArrayLike called on non-object", .{});
    try vm.guard(list);
    defer vm.unguard();
    const start = list.items.len;
    for (0..try vm.lengthOf(r.asObject())) |i| {
        const v = try vm.get(r, .int(@intCast(i)));
        if (!v.isString() and !v.isSymbol()) return vm.throwType("ownKeys trap result must contain only strings and symbols", .{});
        const key = try vm.toKey(v);
        for (list.items[start..]) |k| if (k == key) return vm.throwType("'ownKeys' on proxy: trap returned duplicate entries", .{});
        try list.append(vm.gpa, key);
    }
    var actual: std.ArrayList(Value) = .empty;
    defer actual.deinit(vm.gpa);
    try vm.guard(&actual);
    defer vm.unguard();
    try vm.ownKeys(t.target, &actual);
    const extensible = try vm.isExtensible(t.target);
    for (actual.items) |key| {
        const found = std.mem.findScalar(Value, list.items[start..], key) != null;
        if (found) continue;
        const p = try vm.getOwn(t.target, key) orelse continue;
        if (!extensible or !p.flags.configurable) return vm.throwKey("'ownKeys' on proxy: trap result did not include '{s}'", key);
    }
    if (!extensible and list.items.len - start != actual.items.len) return vm.throwType("'ownKeys' on proxy: trap returned extra keys but proxy target is non-extensible", .{});
}

pub fn call(vm: *Vm, o: *Object, this: Value, args: []const Value) Error!Value {
    const t = try trap(vm, o, .apply);
    const f = t.function orelse return try vm.call(.object(t.target), this, args);
    return try vm.call(f, t.handler, &.{ .object(t.target), this, .object(try vm.newArray(args)) });
}

pub fn construct(vm: *Vm, o: *Object, args: []const Value, new_target: Value) Error!Value {
    const t = try trap(vm, o, .construct);
    const f = t.function orelse return try vm.construct(.object(t.target), args, new_target);
    const r = try vm.call(f, t.handler, &.{ .object(t.target), .object(try vm.newArray(args)), new_target });
    if (!r.isObject()) return vm.throwType("proxy [[Construct]] must return an object", .{});
    return r;
}

fn constructorFn(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return vm.throwType("Constructor Proxy requires 'new'", .{});
    return .object(try create(vm, c.arg(0), c.arg(1)));
}

fn revoke(_: *Vm, c: *const Call) Error!Value {
    const n = c.native();
    if (n.captures[0].isObject()) {
        const p = n.captures[0].asObject().cell(Proxy);
        p.target = null;
        p.handler = null;
        n.captures[0] = .undefined;
    }
    return .undefined;
}

fn revocable(vm: *Vm, c: *const Call) Error!Value {
    const p = try create(vm, c.arg(0), c.arg(1));
    const o = try vm.newObject();
    try vm.createData(o, vm.name(.proxy), .object(p));
    try vm.createData(o, vm.name(.revoke), .object(try vm.newNative(vm.name(.empty), revoke, .{ .captures = .{ .object(p), .undefined, .undefined } })));
    return .object(o);
}

pub fn install(vm: *Vm) Error!void {
    const f = try vm.newNative(try vm.keyFrom("Proxy"), constructorFn, .{ .length = 2, .constructor = true });
    try vm.define(vm.realm.global, try vm.keyFrom("Proxy"), .object(f), .method);
    try helpers.methods(vm, f, &.{.{ "revocable", revocable, 2 }});
}
