const std = @import("std");
const Vm = @import("../Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const function = @import("../function.zig");
const Value = @import("../value.zig").Value;
const string = @import("../string.zig");
const String = string.String;
const object = @import("../object.zig");
const Object = object.Object;
const Realm = @import("../Realm.zig");
const bytecode = @import("../bytecode.zig");
const interpreter = @import("../interpreter.zig");
const helpers = @import("helpers.zig");

fn constructor(vm: *Vm, c: *const Call) Error!Value {
    if (c.isConstruct() and c.new_target != Value.object(c.callee)) return .object(try vm.newObjectWith(try vm.prototypeFor(c.new_target, .object_prototype), .object));
    if (c.arg(0).isNullish()) return .object(try vm.newObject());
    return .object(try vm.toObject(c.arg(0)));
}

fn keyList(vm: *Vm, v: Value, comptime kind: enum { keys, values, entries }) Error!Value {
    const o = try vm.toObject(v);
    const list = try vm.newArray(&.{});
    if (kind == .keys and o.class == .object and !o.shape.dictionary) {
        try list.reserveElements(&vm.heap, @as(usize, o.element_count) + o.shape.count);
        for (o.items(), 0..) |x, i| if (x != .empty) try list.push(&vm.heap, try vm.keyToValue(.int(@intCast(i))));
        var n = list.element_count;
        for (o.shape.entries()) |e| if (e.flags.enumerable and e.key.isString()) {
            list.elements[n] = e.key;
            n += 1;
        };
        list.element_count = n;
        list.length = n;
        return .object(list);
    }
    var keys: std.ArrayList(Value) = .empty;
    defer keys.deinit(vm.gpa);
    try vm.guard(&keys);
    defer vm.unguard();
    try vm.ownKeys(o, &keys);
    try list.reserveElements(&vm.heap, keys.items.len);
    const plain = o.class == .object or o.class == .array;
    for (keys.items) |key| {
        if (key.isSymbol()) continue;
        if (plain and key.isString()) {
            const e = o.shape.find(key) orelse continue;
            if (!e.flags.enumerable) continue;
        } else {
            const p = try vm.getOwn(o, key) orelse continue;
            if (!p.flags.enumerable) continue;
        }
        if (kind == .keys) {
            try list.push(&vm.heap, try vm.keyToValue(key));
            continue;
        }
        const x = try vm.getFrom(o, key, .object(o));
        try list.push(&vm.heap, if (kind == .values) x else .object(try vm.newArray(&.{ try vm.keyToValue(key), x })));
    }
    return .object(list);
}

fn keysStatic(vm: *Vm, c: *const Call) Error!Value {
    return keyList(vm, c.arg(0), .keys);
}

fn valuesStatic(vm: *Vm, c: *const Call) Error!Value {
    return keyList(vm, c.arg(0), .values);
}

fn entriesStatic(vm: *Vm, c: *const Call) Error!Value {
    return keyList(vm, c.arg(0), .entries);
}

fn protoHasCustomAccessor(vm: *const Vm, start: ?*Object) bool {
    var it = start;
    while (it) |p| : (it = p.shape.prototype) {
        if (p.class == .proxy) return true;
        for (p.shape.entries()) |e| {
            if (e.flags.accessor and e.key != vm.name(.__proto__)) return true;
        }
    }
    return false;
}

fn assign(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.arg(0));
    var keys: std.ArrayList(Value) = .empty;
    defer keys.deinit(vm.gpa);
    var guarded = false;
    defer if (guarded) vm.unguard();
    for (c.args[@min(1, c.args.len)..]) |source| {
        if (source.isNullish()) continue;
        const from = try vm.toObject(source);
        const shape = from.shape;
        if (from.class == .object and !shape.dictionary and from.element_count == 0) {
            if (o.shape.count == 0 and o.class == .object and o.element_count == 0 and !protoHasCustomAccessor(vm, o.shape.prototype)) {
                const has_proto_key = for (shape.entries()) |e| {
                    if (e.key == vm.name(.__proto__)) break true;
                } else false;
                if (!has_proto_key and try from.copyInto(&vm.heap, o)) continue;
            }
            const safe_direct = o != from and o.class == .object and !protoHasCustomAccessor(vm, o.shape.prototype) and blk: {
                for (o.shape.entries()) |oe| if (oe.flags.accessor) break :blk false;
                for (shape.entries()) |fe| if (fe.flags.accessor or fe.key == vm.name(.__proto__)) break :blk false;
                break :blk true;
            };
            if (safe_direct) {
                var has_sym = false;
                const entries = shape.entries();
                for (entries) |e| {
                    if (e.key.isSymbol()) {
                        has_sym = true;
                        continue;
                    }
                    if (!e.flags.enumerable) continue;
                    try vm.setProperty(.object(o), e.key, from.slot(e.slot).*, true);
                }
                if (has_sym) {
                    for (entries) |e| {
                        if (!e.key.isSymbol() or !e.flags.enumerable) continue;
                        try vm.setProperty(.object(o), e.key, from.slot(e.slot).*, true);
                    }
                }
                continue;
            }
        }
        if (!guarded) {
            try vm.guard(&keys);
            guarded = true;
        }
        keys.clearRetainingCapacity();
        try vm.ownKeys(from, &keys);
        const is_plain = from.class == .object and !shape.dictionary;
        for (keys.items) |key| {
            if (is_plain and from.shape == shape and !key.isInt()) {
                const e = shape.find(key).?;
                if (!e.flags.enumerable) continue;
                if (!e.flags.accessor) {
                    try vm.setProperty(.object(o), key, from.slot(e.slot).*, true);
                    continue;
                }
            }
            const p = try vm.getOwn(from, key) orelse continue;
            if (!p.flags.enumerable) continue;
            const v = if (p.flags.accessor or from.class == .proxy) try vm.getFrom(from, key, .object(from)) else p.value;
            try vm.setProperty(.object(o), key, v, true);
        }
    }
    return .object(o);
}

fn create(vm: *Vm, c: *const Call) Error!Value {
    if (!c.arg(0).isObject() and c.arg(0) != .null) return vm.throwType("Object prototype may only be an Object or null", .{});
    const o = try vm.newObjectWith(c.arg(0).toObjectOrNull(), .object);
    if (c.arg(1) != .undefined) try defineAll(vm, o, c.arg(1));
    return .object(o);
}

fn defineAll(vm: *Vm, o: *Object, source: Value) Error!void {
    const from = try vm.toObject(source);
    var keys: std.ArrayList(Value) = .empty;
    defer keys.deinit(vm.gpa);
    try vm.guard(&keys);
    defer vm.unguard();
    try vm.ownKeys(from, &keys);
    const list = try vm.newArray(&.{});
    var descriptors: std.ArrayList(struct { Value, Vm.Descriptor }) = .empty;
    defer descriptors.deinit(vm.gpa);
    for (keys.items) |key| {
        const p = try vm.getOwn(from, key) orelse continue;
        if (!p.flags.enumerable) continue;
        const d = try helpers.toDescriptor(vm, try vm.getFrom(from, key, .object(from)));
        for ([_]?Value{ d.value, d.getter, d.setter }) |v| if (v) |x| try list.push(&vm.heap, x);
        try descriptors.append(vm.gpa, .{ key, d });
    }
    for (descriptors.items) |e| if (!try vm.defineOwn(o, e[0], e[1])) return vm.throwKey("Cannot redefine property: {s}", e[0]);
    std.mem.doNotOptimizeAway(list);
}

fn definePropertyStatic(vm: *Vm, c: *const Call) Error!Value {
    if (!c.arg(0).isObject()) return vm.throwType("Object.defineProperty called on non-object", .{});
    const key = try vm.toKey(c.arg(1));
    const d = try helpers.toDescriptor(vm, c.arg(2));
    if (!try vm.defineOwn(c.arg(0).asObject(), key, d)) return vm.throwKey("Cannot redefine property: {s}", key);
    return c.arg(0);
}

fn definePropertiesStatic(vm: *Vm, c: *const Call) Error!Value {
    if (!c.arg(0).isObject()) return vm.throwType("Object.defineProperties called on non-object", .{});
    try defineAll(vm, c.arg(0).asObject(), c.arg(1));
    return c.arg(0);
}

fn getOwnPropertyDescriptor(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.arg(0));
    const p = try vm.getOwn(o, try vm.toKey(c.arg(1))) orelse return .undefined;
    return helpers.fromProperty(vm, p);
}

fn getOwnPropertyDescriptors(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.arg(0));
    const r = try vm.newObject();
    var keys: std.ArrayList(Value) = .empty;
    defer keys.deinit(vm.gpa);
    try vm.guard(&keys);
    defer vm.unguard();
    try vm.ownKeys(o, &keys);
    for (keys.items) |key| if (try vm.getOwn(o, key)) |p| try vm.createData(r, key, try helpers.fromProperty(vm, p));
    return .object(r);
}

fn ownNames(vm: *Vm, v: Value, symbols: bool, strings: bool) Error!Value {
    const o = try vm.toObject(v);
    const list = try vm.newArray(&.{});
    var keys: std.ArrayList(Value) = .empty;
    defer keys.deinit(vm.gpa);
    try vm.guard(&keys);
    defer vm.unguard();
    try vm.ownKeys(o, &keys);
    for (keys.items) |key| if (if (key.isSymbol()) symbols else strings) try list.push(&vm.heap, try vm.keyToValue(key));
    return .object(list);
}

fn getOwnPropertyNames(vm: *Vm, c: *const Call) Error!Value {
    return ownNames(vm, c.arg(0), false, true);
}

fn getOwnPropertySymbols(vm: *Vm, c: *const Call) Error!Value {
    return ownNames(vm, c.arg(0), true, false);
}

fn getPrototypeOf(vm: *Vm, c: *const Call) Error!Value {
    return .from(try vm.getPrototypeOf(try vm.toObject(c.arg(0))));
}

fn setPrototypeOf(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0).isNullish()) return vm.throwType("Object.setPrototypeOf called on null or undefined", .{});
    if (!c.arg(1).isObject() and c.arg(1) != .null) return vm.throwType("Object prototype may only be an Object or null", .{});
    if (c.arg(0).isObject() and !try vm.setPrototypeOf(c.arg(0).asObject(), c.arg(1).toObjectOrNull())) return vm.throwType("Cannot set prototype of this object", .{});
    return c.arg(0);
}

fn preventExtensions(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0).isObject() and !try vm.preventExtensions(c.arg(0).asObject())) return vm.throwType("Cannot prevent extensions", .{});
    return c.arg(0);
}

fn isExtensible(vm: *Vm, c: *const Call) Error!Value {
    return .boolean(c.arg(0).isObject() and try vm.isExtensible(c.arg(0).asObject()));
}

fn freeze(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0).isObject()) try interpreter.freeze(vm, c.arg(0).asObject());
    return c.arg(0);
}

fn seal(vm: *Vm, c: *const Call) Error!Value {
    if (!c.arg(0).isObject()) return c.arg(0);
    const o = c.arg(0).asObject();
    if (!try vm.preventExtensions(o)) return vm.throwType("Cannot seal", .{});
    var keys: std.ArrayList(Value) = .empty;
    defer keys.deinit(vm.gpa);
    try vm.guard(&keys);
    defer vm.unguard();
    try vm.ownKeys(o, &keys);
    for (keys.items) |key| if (!try vm.defineOwn(o, key, .{ .configurable = false })) return vm.throwKey("Cannot redefine property: {s}", key);
    return c.arg(0);
}

fn integrity(vm: *Vm, v: Value, frozen: bool) Error!Value {
    if (!v.isObject()) return .true;
    const o = v.asObject();
    if (try vm.isExtensible(o)) return .false;
    var keys: std.ArrayList(Value) = .empty;
    defer keys.deinit(vm.gpa);
    try vm.guard(&keys);
    defer vm.unguard();
    try vm.ownKeys(o, &keys);
    for (keys.items) |key| if (try vm.getOwn(o, key)) |p| {
        if (p.flags.configurable or frozen and !p.flags.accessor and p.flags.writable) return .false;
    };
    return .true;
}

fn isFrozen(vm: *Vm, c: *const Call) Error!Value {
    return integrity(vm, c.arg(0), true);
}

fn isSealed(vm: *Vm, c: *const Call) Error!Value {
    return integrity(vm, c.arg(0), false);
}

fn is(_: *Vm, c: *const Call) Error!Value {
    return .boolean(c.arg(0).sameValue(c.arg(1)));
}

fn fromEntries(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0).isNullish()) return vm.throwType("undefined is not iterable", .{});
    const o = try vm.newObject();
    const Context = struct { vm: *Vm, o: *Object };
    try vm.iterate(c.arg(0), Context{ .vm = vm, .o = o }, struct {
        fn each(x: Context, e: Value) Error!void {
            if (!e.isObject()) return x.vm.throwType("Iterator value is not an entry object", .{});
            const k = try x.vm.get(e, .int(0));
            const v = try x.vm.get(e, .int(1));
            try x.vm.createData(x.o, try x.vm.toKey(k), v);
        }
    }.each);
    return .object(o);
}

fn hasOwn(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.arg(0));
    return .boolean(try vm.hasOwn(o, try vm.toKey(c.arg(1))));
}

fn groupBy(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.newObjectWith(null, .object);
    if (c.arg(0).isNullish()) return vm.throwType("undefined is not iterable", .{});
    if (!Vm.isCallable(c.arg(1))) return vm.throwType("callback is not a function", .{});
    const Context = struct { vm: *Vm, o: *Object, f: Value, i: u32 = 0 };
    var context: Context = .{ .vm = vm, .o = o, .f = c.arg(1) };
    try vm.iterate(c.arg(0), &context, struct {
        fn each(x: *Context, e: Value) Error!void {
            const key = try x.vm.toKey(try x.vm.call(x.f, .undefined, &.{ e, .from(x.i) }));
            x.i += 1;
            const list = try x.vm.getFrom(x.o, key, .undefined);
            if (list.isObject()) try list.asObject().push(&x.vm.heap, e) else try x.vm.createData(x.o, key, .object(try x.vm.newArray(&.{e})));
        }
    }.each);
    return .object(o);
}

fn hasOwnProperty(vm: *Vm, c: *const Call) Error!Value {
    const key = try vm.toKey(c.arg(0));
    return .boolean(try vm.hasOwn(try vm.toObject(c.this), key));
}

fn isPrototypeOf(vm: *Vm, c: *const Call) Error!Value {
    if (!c.arg(0).isObject()) return .false;
    const o = try vm.toObject(c.this);
    var it = try vm.getPrototypeOf(c.arg(0).asObject());
    while (it) |x| : (it = try vm.getPrototypeOf(x)) if (x == o) return .true;
    return .false;
}

fn propertyIsEnumerable(vm: *Vm, c: *const Call) Error!Value {
    const key = try vm.toKey(c.arg(0));
    const p = try vm.getOwn(try vm.toObject(c.this), key) orelse return .false;
    return .boolean(p.flags.enumerable);
}

pub fn isArray(vm: *Vm, v: Value) Error!bool {
    if (!v.isObject()) return false;
    var o = v.asObject();
    while (o.class == .proxy) o = o.cell(@import("../proxy.zig").Proxy).target orelse return vm.throwType("Cannot perform 'IsArray' on a proxy that has been revoked", .{});
    return o.class == .array;
}

fn toStringMethod(vm: *Vm, c: *const Call) Error!Value {
    if (c.this == .undefined) return try vm.newString("[object Undefined]");
    if (c.this == .null) return try vm.newString("[object Null]");
    const o = try vm.toObject(c.this);
    const fallback = if (try isArray(vm, .object(o))) "Array" else switch (o.class) {
        .arguments => "Arguments",
        .error_ => "Error",
        .boolean => "Boolean",
        .number => "Number",
        .string => "String",
        .date => "Date",
        .regexp => "RegExp",
        else => if (o.callable) "Function" else "Object",
    };
    const t = try vm.get(.object(o), vm.wellKnown(.toStringTag));
    if (!t.isString()) {
        var buffer: [32]u8 = undefined;
        return .string(try vm.internLatin1(std.fmt.bufPrint(&buffer, "[object {s}]", .{fallback}) catch unreachable));
    }
    const s = try vm.concat(try .fromLatin1(&vm.heap, "[object "), t.asString());
    return .string(try vm.concat(s, vm.single_characters[']']));
}

fn toLocaleString(vm: *Vm, c: *const Call) Error!Value {
    return try vm.invoke(c.this, vm.name(.toString), &.{});
}

fn valueOf(vm: *Vm, c: *const Call) Error!Value {
    return .object(try vm.toObject(c.this));
}

fn protoGetter(vm: *Vm, c: *const Call) Error!Value {
    return .from(try vm.getPrototypeOf(try vm.toObject(c.this)));
}

fn protoSetter(vm: *Vm, c: *const Call) Error!Value {
    if (c.this.isNullish()) return vm.throwType("Object.prototype.__proto__ called on null or undefined", .{});
    const p = c.arg(0);
    if (!p.isObject() and p != .null or !c.this.isObject()) return .undefined;
    if (!try vm.setPrototypeOf(c.this.asObject(), p.toObjectOrNull())) return vm.throwType("Cannot set prototype of this object", .{});
    return .undefined;
}

fn legacyDefine(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    if (!Vm.isCallable(c.arg(1))) return vm.throwType("Object.prototype.__defineGetter__: Expecting function", .{});
    const key = try vm.toKey(c.arg(0));
    const d: Vm.Descriptor = if (c.native().magic == 0) .{ .getter = c.arg(1), .enumerable = true, .configurable = true } else .{ .setter = c.arg(1), .enumerable = true, .configurable = true };
    if (!try vm.defineOwn(o, key, d)) return vm.throwKey("Cannot redefine property: {s}", key);
    return .undefined;
}

fn legacyLookup(vm: *Vm, c: *const Call) Error!Value {
    const key = try vm.toKey(c.arg(0));
    var it: ?*Object = try vm.toObject(c.this);
    while (it) |o| : (it = try vm.getPrototypeOf(o)) if (try vm.getOwn(o, key)) |p| {
        if (!p.flags.accessor) return .undefined;
        const f = if (c.native().magic == 0) p.getter else p.setter;
        return if (f) |x| .object(x) else .undefined;
    };
    return .undefined;
}

fn functionConstructor(vm: *Vm, c: *const Call) Error!Value {
    const kind = c.native().magic;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    for (c.args, 0..) |a, i| {
        if (i + 1 == c.args.len) break;
        if (i > 0) try out.append(vm.gpa, ',');
        const text = try vm.utf8(vm.gpa, a);
        defer vm.gpa.free(text);
        try out.appendSlice(vm.gpa, text);
    }
    const body = if (c.args.len == 0) try vm.gpa.dupe(u8, "") else try vm.utf8(vm.gpa, c.args[c.args.len - 1]);
    defer vm.gpa.free(body);
    const f = try vm.createFunction(out.items, body, kind & 1 != 0, kind & 2 != 0);
    if (c.isConstruct() and c.new_target != Value.object(c.callee)) {
        const p = try vm.prototypeFor(c.new_target, switch (kind) {
            0 => .function_prototype,
            1 => .async_function_prototype,
            2 => .generator_function_prototype,
            else => .async_generator_function_prototype,
        });
        if (p != f.asObject().shape.prototype) try f.asObject().setPrototypeRaw(&vm.heap, p);
    }
    return f;
}

pub fn call(vm: *Vm, c: *const Call) Error!Value {
    if (!Vm.isCallable(c.this)) return vm.throwType("Function.prototype.call was called on a non-function", .{});
    return try vm.call(c.this, c.arg(0), c.args[@min(1, c.args.len)..]);
}

pub fn listFrom(vm: *Vm, v: Value, list: *std.ArrayList(Value)) Error!void {
    if (!v.isObject()) return vm.throwType("CreateListFromArrayLike called on non-object", .{});
    const o = v.asObject();
    const n = try vm.lengthOf(o);
    if (n > 500_000) return vm.throwRange("Maximum call stack size exceeded", .{});
    try list.ensureTotalCapacity(vm.gpa, n);
    for (0..n) |i| list.appendAssumeCapacity(if (o.class == .array and i < o.element_count and o.elements[i] != .empty) o.elements[i] else try vm.get(v, .int(@intCast(i))));
}

pub fn apply(vm: *Vm, c: *const Call) Error!Value {
    if (!Vm.isCallable(c.this)) return vm.throwType("Function.prototype.apply was called on a non-function", .{});
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(vm.gpa);
    try vm.guard(&list);
    defer vm.unguard();
    if (!c.arg(1).isNullish()) try listFrom(vm, c.arg(1), &list);
    return try vm.call(c.this, c.arg(0), list.items);
}

fn bind(vm: *Vm, c: *const Call) Error!Value {
    if (!Vm.isCallable(c.this)) return vm.throwType("Bind must be called on a function", .{});
    const target = c.this.asObject();
    const args = try vm.gpa.dupe(Value, c.args[@min(1, c.args.len)..]);
    const b = vm.heap.create(function.Bound) catch |err| {
        vm.gpa.free(args);
        return err;
    };
    b.* = .{ .target = target, .this = c.arg(0), .args = args };
    const o = try vm.newObjectWith(try vm.getPrototypeOf(target), .bound_function);
    o.data = .{ .cell = b };
    o.callable = true;
    var length: Value = .int(0);
    if (try vm.hasOwn(target, vm.name(.length))) {
        const n = try vm.get(c.this, vm.name(.length));
        if (n.isNumber()) length = .number(@max(0, try vm.toInteger(n) - @as(f64, @floatFromInt(args.len))));
    }
    try o.addProperty(&vm.heap, vm.name(.length), length, .read_only);
    const own = try vm.get(c.this, vm.name(.name));
    const s = try vm.concat(try .fromLatin1(&vm.heap, "bound "), if (own.isString()) own.asString() else vm.name(.empty).asString());
    try o.addProperty(&vm.heap, vm.name(.name), .string(s), .read_only);
    return .object(o);
}

fn functionToString(vm: *Vm, c: *const Call) Error!Value {
    if (!Vm.isCallable(c.this)) return vm.throwType("Function.prototype.toString requires that 'this' be a Function", .{});
    const o = c.this.asObject();
    if (o.class == .function) {
        const code = o.cell(bytecode.Closure).code;
        if (!std.mem.startsWith(u8, code.source.url, "browser:") and code.end > code.start) return try vm.newString(code.source.text[code.start..code.end]);
    }
    const own: []u8 = blk: {
        const e = o.shape.find(vm.name(.name)) orelse break :blk try vm.gpa.dupe(u8, "");
        const v = o.slot(e.slot).*;
        break :blk if (v.isString()) try vm.utf8(vm.gpa, v) else try vm.gpa.dupe(u8, "");
    };
    defer vm.gpa.free(own);
    const text = try std.fmt.allocPrint(vm.gpa, "function {s}() {{ [native code] }}", .{own});
    defer vm.gpa.free(text);
    return try vm.newString(text);
}

fn hasInstance(vm: *Vm, c: *const Call) Error!Value {
    return .boolean(try vm.ordinaryHasInstance(c.this, c.arg(0)));
}

fn symbolConstructor(vm: *Vm, c: *const Call) Error!Value {
    if (c.isConstruct()) return vm.throwType("Symbol is not a constructor", .{});
    const d: ?*String = if (c.arg(0) == .undefined) null else try vm.toString(c.arg(0));
    const s = try vm.heap.create(string.Symbol);
    s.* = .{ .description = d };
    return .symbol(s);
}

fn symbolFor(vm: *Vm, c: *const Call) Error!Value {
    const s = try vm.toString(c.arg(0));
    _ = try s.slice(&vm.heap);
    const key = try vm.atoms.intern(&vm.heap, s);
    const e = try vm.symbol_registry.getOrPut(vm.gpa, key);
    if (!e.found_existing) {
        errdefer _ = vm.symbol_registry.remove(key);
        const symbol = try vm.heap.create(string.Symbol);
        symbol.* = .{ .description = key, .registered = true };
        e.value_ptr.* = symbol;
    }
    return .symbol(e.value_ptr.*);
}

fn symbolKeyFor(vm: *Vm, c: *const Call) Error!Value {
    if (!c.arg(0).isSymbol()) return vm.throwType("value is not a symbol", .{});
    const s = c.arg(0).asSymbol();
    return if (s.registered) .string(s.description.?) else .undefined;
}

fn thisSymbol(vm: *Vm, v: Value) Error!*string.Symbol {
    if (v.isSymbol()) return v.asSymbol();
    if (v.isObject() and v.asObject().class == .symbol) return v.asObject().data.value.asSymbol();
    return vm.throwType("Symbol method called on incompatible receiver", .{});
}

pub fn symbolText(vm: *Vm, s: *string.Symbol) Error!Value {
    var t = try String.fromLatin1(&vm.heap, "Symbol(");
    if (s.description) |d| t = try vm.concat(t, d);
    return .string(try vm.concat(t, vm.single_characters[')']));
}

fn symbolToString(vm: *Vm, c: *const Call) Error!Value {
    return symbolText(vm, try thisSymbol(vm, c.this));
}

fn symbolValueOf(vm: *Vm, c: *const Call) Error!Value {
    return .symbol(try thisSymbol(vm, c.this));
}

fn symbolDescription(vm: *Vm, c: *const Call) Error!Value {
    return if ((try thisSymbol(vm, c.this)).description) |d| .string(d) else .undefined;
}

fn booleanConstructor(vm: *Vm, c: *const Call) Error!Value {
    const v: Value = .boolean(c.arg(0).truthy());
    if (!c.isConstruct()) return v;
    const o = try vm.newObjectWith(try vm.prototypeFor(c.new_target, .boolean_prototype), .boolean);
    o.data = .{ .value = v };
    return .object(o);
}

fn booleanValueOf(vm: *Vm, c: *const Call) Error!Value {
    const v = if (c.this.isObject() and c.this.asObject().class == .boolean) c.this.asObject().data.value else c.this;
    if (!v.isBoolean()) return vm.throwType("Boolean method called on incompatible receiver", .{});
    return if (c.native().magic == 1) v else vm.name(if (v == .true) .true else .false);
}

const error_kinds = [_]struct { []const u8, Realm.Intrinsic }{
    .{ "Error", .error_prototype },                    .{ "TypeError", .type_error_prototype },
    .{ "RangeError", .range_error_prototype },         .{ "SyntaxError", .syntax_error_prototype },
    .{ "ReferenceError", .reference_error_prototype }, .{ "EvalError", .eval_error_prototype },
    .{ "URIError", .uri_error_prototype },             .{ "AggregateError", .aggregate_error_prototype },
    .{ "CompileError", .compile_error_prototype },     .{ "LinkError", .link_error_prototype },
    .{ "RuntimeError", .runtime_error_prototype },
};
const wasm_errors = error_kinds.len - 3;

fn installError(vm: *Vm, holder: *Object, i: usize) Error!*Object {
    const title, const which = error_kinds[i];
    const p = vm.realm.get(which);
    const e = try helpers.constructorOn(vm, holder, title, errorConstructor, if (which == .aggregate_error_prototype) 2 else 1, p, @intCast(i));
    try vm.define(p, vm.name(.name), try vm.newString(title), .method);
    try vm.define(p, vm.name(.message), vm.name(.empty), .method);
    return e;
}

pub fn installWasmErrors(vm: *Vm, holder: *Object) Error!void {
    const base = try vm.get(.object(vm.realm.get(.error_prototype)), vm.name(.constructor));
    for (wasm_errors..error_kinds.len) |i| try (try installError(vm, holder, i)).setPrototypeRaw(&vm.heap, base.asObject());
}

fn errorConstructor(vm: *Vm, c: *const Call) Error!Value {
    const kind = error_kinds[c.native().magic];
    const target: Value = if (c.isConstruct()) c.new_target else .object(c.callee);
    const o = try vm.newObjectWith(try vm.prototypeFor(target, kind[1]), .error_);
    o.data = .{ .value = .undefined };
    const shift: usize = @intFromBool(kind[1] == .aggregate_error_prototype);
    try o.addProperty(&vm.heap, vm.name(.stack), .undefined, .method);
    if (c.arg(shift) != .undefined) try vm.define(o, vm.name(.message), .string(try vm.toString(c.arg(shift))), .method);
    const options = c.arg(shift + 1);
    if (options.isObject() and try vm.hasProperty(options.asObject(), vm.name(.cause))) try vm.define(o, vm.name(.cause), try vm.get(options, vm.name(.cause)), .method);
    if (shift == 1) {
        const list = try vm.newArray(&.{});
        const Context = struct { vm: *Vm, list: *Object };
        try vm.iterate(c.arg(0), Context{ .vm = vm, .list = list }, struct {
            fn each(x: Context, v: Value) Error!void {
                try x.list.push(&x.vm.heap, v);
            }
        }.each);
        try vm.define(o, vm.name(.errors), .object(list), .method);
    }
    try vm.captureStack(o);
    return .object(o);
}

fn errorToString(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject()) return vm.throwType("Error.prototype.toString requires that 'this' be a JSReceiver", .{});
    return vm.errorTitle(c.this.asObject());
}

fn captureStackTrace(vm: *Vm, c: *const Call) Error!Value {
    if (!c.arg(0).isObject()) return vm.throwType("Invalid object passed to captureStackTrace", .{});
    try vm.captureStack(c.arg(0).asObject());
    return .undefined;
}

fn isError(_: *Vm, c: *const Call) Error!Value {
    return .boolean(c.arg(0).isObject() and c.arg(0).asObject().class == .error_);
}

fn targetOf(vm: *Vm, c: *const Call) Error!*Object {
    if (!c.arg(0).isObject()) return vm.throwType("Reflect method called on non-object", .{});
    return c.arg(0).asObject();
}

fn reflectApply(vm: *Vm, c: *const Call) Error!Value {
    if (!Vm.isCallable(c.arg(0))) return vm.throwType("Function.prototype.apply was called on a non-function", .{});
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(vm.gpa);
    try vm.guard(&list);
    defer vm.unguard();
    try listFrom(vm, c.arg(2), &list);
    return try vm.call(c.arg(0), c.arg(1), list.items);
}

fn reflectConstruct(vm: *Vm, c: *const Call) Error!Value {
    if (!Vm.isConstructor(c.arg(0))) return vm.throwType("target is not a constructor", .{});
    const new_target = if (c.args.len > 2) c.arg(2) else c.arg(0);
    if (!Vm.isConstructor(new_target)) return vm.throwType("newTarget is not a constructor", .{});
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(vm.gpa);
    try vm.guard(&list);
    defer vm.unguard();
    try listFrom(vm, c.arg(1), &list);
    return try vm.construct(c.arg(0), list.items, new_target);
}

fn reflectDefine(vm: *Vm, c: *const Call) Error!Value {
    const o = try targetOf(vm, c);
    const key = try vm.toKey(c.arg(1));
    return .boolean(try vm.defineOwn(o, key, try helpers.toDescriptor(vm, c.arg(2))));
}

fn reflectDelete(vm: *Vm, c: *const Call) Error!Value {
    const o = try targetOf(vm, c);
    return .boolean(try vm.deleteOwn(o, try vm.toKey(c.arg(1))));
}

fn reflectGet(vm: *Vm, c: *const Call) Error!Value {
    const o = try targetOf(vm, c);
    return try vm.getFrom(o, try vm.toKey(c.arg(1)), if (c.args.len > 2) c.arg(2) else c.arg(0));
}

fn reflectSet(vm: *Vm, c: *const Call) Error!Value {
    const o = try targetOf(vm, c);
    return .boolean(try vm.setOn(o, try vm.toKey(c.arg(1)), c.arg(2), if (c.args.len > 3) c.arg(3) else c.arg(0)));
}

fn reflectDescriptor(vm: *Vm, c: *const Call) Error!Value {
    const o = try targetOf(vm, c);
    const p = try vm.getOwn(o, try vm.toKey(c.arg(1))) orelse return .undefined;
    return helpers.fromProperty(vm, p);
}

fn reflectGetPrototype(vm: *Vm, c: *const Call) Error!Value {
    return .from(try vm.getPrototypeOf(try targetOf(vm, c)));
}

fn reflectSetPrototype(vm: *Vm, c: *const Call) Error!Value {
    const o = try targetOf(vm, c);
    if (!c.arg(1).isObject() and c.arg(1) != .null) return vm.throwType("Object prototype may only be an Object or null", .{});
    return .boolean(try vm.setPrototypeOf(o, c.arg(1).toObjectOrNull()));
}

fn reflectHas(vm: *Vm, c: *const Call) Error!Value {
    const o = try targetOf(vm, c);
    return .boolean(try vm.hasProperty(o, try vm.toKey(c.arg(1))));
}

fn reflectIsExtensible(vm: *Vm, c: *const Call) Error!Value {
    return .boolean(try vm.isExtensible(try targetOf(vm, c)));
}

fn reflectPreventExtensions(vm: *Vm, c: *const Call) Error!Value {
    return .boolean(try vm.preventExtensions(try targetOf(vm, c)));
}

fn reflectOwnKeys(vm: *Vm, c: *const Call) Error!Value {
    return ownNames(vm, .object(try targetOf(vm, c)), true, true);
}

fn magicMethod(vm: *Vm, o: *Object, name: []const u8, f: function.NativeFn, length: u32, magic: u32) Error!*Object {
    const key = try helpers.keyOf(vm, name);
    const n = try vm.newNative(key, f, .{ .length = length, .magic = magic });
    try vm.define(o, key, .object(n), .method);
    return n;
}

pub fn install(vm: *Vm) Error!void {
    const r = vm.realm;
    const p = r.get(.object_prototype);
    const f = try helpers.constructor(vm, "Object", constructor, 1, p);
    try helpers.methods(vm, f, &.{
        .{ "assign", assign, 2 },                                     .{ "create", create, 2 },
        .{ "defineProperty", definePropertyStatic, 3 },               .{ "defineProperties", definePropertiesStatic, 2 },
        .{ "keys", keysStatic, 1 },                                   .{ "values", valuesStatic, 1 },
        .{ "entries", entriesStatic, 1 },                             .{ "fromEntries", fromEntries, 1 },
        .{ "getOwnPropertyDescriptor", getOwnPropertyDescriptor, 2 }, .{ "getOwnPropertyDescriptors", getOwnPropertyDescriptors, 1 },
        .{ "getOwnPropertyNames", getOwnPropertyNames, 1 },           .{ "getOwnPropertySymbols", getOwnPropertySymbols, 1 },
        .{ "getPrototypeOf", getPrototypeOf, 1 },                     .{ "setPrototypeOf", setPrototypeOf, 2 },
        .{ "preventExtensions", preventExtensions, 1 },               .{ "isExtensible", isExtensible, 1 },
        .{ "freeze", freeze, 1 },                                     .{ "isFrozen", isFrozen, 1 },
        .{ "seal", seal, 1 },                                         .{ "isSealed", isSealed, 1 },
        .{ "is", is, 2 },                                             .{ "hasOwn", hasOwn, 2 },
        .{ "groupBy", groupBy, 2 },
    });
    try helpers.methods(vm, p, &.{
        .{ "hasOwnProperty", hasOwnProperty, 1 }, .{ "isPrototypeOf", isPrototypeOf, 1 },   .{ "propertyIsEnumerable", propertyIsEnumerable, 1 },
        .{ "toString", toStringMethod, 0 },       .{ "toLocaleString", toLocaleString, 0 }, .{ "valueOf", valueOf, 0 },
    });
    try helpers.accessor(vm, p, "__proto__", protoGetter, protoSetter, 0);
    _ = try magicMethod(vm, p, "__defineGetter__", legacyDefine, 2, 0);
    _ = try magicMethod(vm, p, "__defineSetter__", legacyDefine, 2, 1);
    _ = try magicMethod(vm, p, "__lookupGetter__", legacyLookup, 1, 0);
    _ = try magicMethod(vm, p, "__lookupSetter__", legacyLookup, 1, 1);

    const fp = r.get(.function_prototype);
    const function_constructor = try helpers.constructorMagic(vm, "Function", functionConstructor, 1, fp, 0);
    try helpers.methods(vm, fp, &.{ .{ "call", call, 1 }, .{ "apply", apply, 2 }, .{ "bind", bind, 1 }, .{ "toString", functionToString, 0 } });
    const has_instance = try vm.newNative(try vm.keyFrom("[Symbol.hasInstance]"), hasInstance, .{ .length = 1, .magic = Vm.ordinary_has_instance });
    try vm.define(fp, vm.wellKnown(.hasInstance), .object(has_instance), .constant);
    const thrower = r.get(.throw_type_error);
    try vm.defineAccessor(fp, vm.name(.callee), null, null, .{ .configurable = true });
    _ = try vm.deleteOwn(fp, vm.name(.callee));
    try vm.defineAccessor(fp, try vm.keyFrom("caller"), thrower, thrower, .{ .configurable = true });
    try vm.defineAccessor(fp, try vm.keyFrom("arguments"), thrower, thrower, .{ .configurable = true });
    inline for (.{
        .{ "AsyncFunction", Realm.Intrinsic.async_function_prototype, 1 },
        .{ "GeneratorFunction", Realm.Intrinsic.generator_function_prototype, 2 },
        .{ "AsyncGeneratorFunction", Realm.Intrinsic.async_generator_function_prototype, 3 },
    }) |e| {
        const own = r.get(e[1]);
        const n = try vm.newNative(try vm.keyFrom(e[0]), functionConstructor, .{ .length = 1, .constructor = true, .magic = e[2], .prototype = function_constructor });
        try vm.define(n, vm.name(.prototype), .object(own), .constant);
        try vm.define(own, vm.name(.constructor), .object(n), .read_only);
        try helpers.tag(vm, own, e[0]);
        if (e[2] != 1) {
            const gp = r.get(if (e[2] == 2) .generator_prototype else .async_generator_prototype);
            try vm.define(own, vm.name(.prototype), .object(gp), .read_only);
            try vm.define(gp, vm.name(.constructor), .object(own), .read_only);
            try helpers.tag(vm, gp, if (e[2] == 2) "Generator" else "AsyncGenerator");
        }
    }

    const sp = r.get(.symbol_prototype);
    const s = try helpers.constructor(vm, "Symbol", symbolConstructor, 0, sp);
    inline for (@typeInfo(Vm.WellKnown).@"enum".field_names) |field| try helpers.constant(vm, s, field, vm.wellKnown(@field(Vm.WellKnown, field)));
    try helpers.methods(vm, s, &.{ .{ "for", symbolFor, 1 }, .{ "keyFor", symbolKeyFor, 1 } });
    try helpers.methods(vm, sp, &.{ .{ "toString", symbolToString, 0 }, .{ "valueOf", symbolValueOf, 0 } });
    try helpers.getter(vm, sp, "description", symbolDescription);
    try helpers.tag(vm, sp, "Symbol");
    const to_primitive = try vm.newNative(try vm.keyFrom("[Symbol.toPrimitive]"), symbolValueOf, .{ .length = 1 });
    try vm.define(sp, vm.wellKnown(.toPrimitive), .object(to_primitive), .read_only);

    const bp = r.get(.boolean_prototype);
    _ = try helpers.constructor(vm, "Boolean", booleanConstructor, 1, bp);
    _ = try magicMethod(vm, bp, "toString", booleanValueOf, 0, 0);
    _ = try magicMethod(vm, bp, "valueOf", booleanValueOf, 0, 1);

    var error_constructor: ?*Object = null;
    for (0..wasm_errors) |i| {
        const e = try installError(vm, r.global, i);
        if (error_constructor) |base| try e.setPrototypeRaw(&vm.heap, base) else {
            error_constructor = e;
            try helpers.methods(vm, r.get(.error_prototype), &.{.{ "toString", errorToString, 0 }});
            try helpers.methods(vm, e, &.{ .{ "captureStackTrace", captureStackTrace, 2 }, .{ "isError", isError, 1 } });
            try vm.define(e, try vm.keyFrom("stackTraceLimit"), .int(10), .data);
        }
    }

    const reflect = try vm.newObject();
    try vm.define(r.global, try vm.keyFrom("Reflect"), .object(reflect), .method);
    try helpers.tag(vm, reflect, "Reflect");
    try helpers.methods(vm, reflect, &.{
        .{ "apply", reflectApply, 3 },                         .{ "construct", reflectConstruct, 2 },
        .{ "defineProperty", reflectDefine, 3 },               .{ "deleteProperty", reflectDelete, 2 },
        .{ "get", reflectGet, 2 },                             .{ "set", reflectSet, 3 },
        .{ "getOwnPropertyDescriptor", reflectDescriptor, 2 }, .{ "getPrototypeOf", reflectGetPrototype, 1 },
        .{ "setPrototypeOf", reflectSetPrototype, 2 },         .{ "has", reflectHas, 2 },
        .{ "isExtensible", reflectIsExtensible, 1 },           .{ "preventExtensions", reflectPreventExtensions, 1 },
        .{ "ownKeys", reflectOwnKeys, 1 },
    });
}
