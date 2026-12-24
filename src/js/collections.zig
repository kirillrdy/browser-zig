const std = @import("std");
const Allocator = std.mem.Allocator;
const Heap = @import("Heap.zig");
const Vm = @import("Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const Object = object.Object;
const Realm = @import("Realm.zig");
const helpers = @import("builtins/helpers.zig");

pub const MapData = struct {
    entries: std.ArrayList(Entry) = .empty,
    index: std.HashMapUnmanaged(Value, u32, Context, 70) = .empty,
    sequence: u64 = 0,
    weak: bool = false,

    const Entry = struct { key: Value, value: Value, sequence: u64 };

    const Context = struct {
        pub fn hash(_: Context, v: Value) u64 {
            if (v.isString()) {
                const s = v.asString();
                if (s.hash == 0) s.hash = s.flat().hash();
                return @as(u64, s.hash) *% 0x9E37_79B9_7F4A_7C15;
            }
            if (v.isBigInt()) return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(v.asBigInt().limbs));
            return (Value.HashContext{}).hash(v);
        }
        pub fn eql(_: Context, a: Value, b: Value) bool {
            return a.sameValueZero(b);
        }
    };

    pub fn trace(m: *MapData, h: *Heap) void {
        h.countExternal(m.entries.capacity * @sizeOf(Entry) + m.index.capacity() * 13);
        if (m.weak) {
            h.ephemerons.append(h.gpa, m) catch @panic("out of memory during garbage collection");
            return;
        }
        for (m.entries.items) |e| {
            h.mark(e.key);
            h.mark(e.value);
        }
    }

    pub fn traceEphemerons(m: *MapData, h: *Heap) void {
        for (m.entries.items) |e| if (e.key != .empty and Heap.valueIsLive(e.key)) h.mark(e.value);
    }

    pub fn dropDead(m: *MapData) void {
        for (m.entries.items) |*e| if (e.key != .empty and !Heap.valueIsLive(e.key)) {
            _ = m.index.remove(e.key);
            e.* = .{ .key = .empty, .value = .undefined, .sequence = e.sequence };
        };
        m.compact();
    }

    pub fn finalize(m: *MapData, gpa: Allocator) void {
        m.entries.deinit(gpa);
        m.index.deinit(gpa);
    }

    fn normalize(vm: *Vm, key: Value) Allocator.Error!Value {
        if (key.isDouble()) return if (key.asDouble() == 0) .int(0) else .number(key.asDouble());
        if (key.isString()) _ = try key.asString().slice(&vm.heap);
        return key;
    }

    pub fn find(m: *const MapData, vm: *Vm, key: Value) Allocator.Error!?*Value {
        const i = m.index.get(try normalize(vm, key)) orelse return null;
        return &m.entries.items[i].value;
    }

    pub fn put(m: *MapData, vm: *Vm, raw: Value, value: Value) Allocator.Error!void {
        const key = try normalize(vm, raw);
        const slot = try m.index.getOrPut(vm.gpa, key);
        if (slot.found_existing) {
            m.entries.items[slot.value_ptr.*].value = value;
            return;
        }
        slot.value_ptr.* = @intCast(m.entries.items.len);
        try m.entries.append(vm.gpa, .{ .key = key, .value = value, .sequence = m.sequence });
        m.sequence += 1;
        vm.heap.external(@sizeOf(Entry) + 16);
    }

    pub fn remove(m: *MapData, vm: *Vm, key: Value) Allocator.Error!bool {
        const removed = m.index.fetchRemove(try normalize(vm, key)) orelse return false;
        const e = &m.entries.items[removed.value];
        e.key = .empty;
        e.value = .undefined;
        if (m.entries.items.len > 32 and m.index.count() * 2 < m.entries.items.len) m.compact();
        return true;
    }

    fn compact(m: *MapData) void {
        if (m.index.count() == m.entries.items.len) return;
        var n: u32 = 0;
        for (m.entries.items) |e| if (e.key != .empty) {
            m.entries.items[n] = e;
            m.index.getPtr(e.key).?.* = n;
            n += 1;
        };
        m.entries.shrinkRetainingCapacity(n);
    }

    pub fn clear(m: *MapData) void {
        m.entries.clearRetainingCapacity();
        m.index.clearRetainingCapacity();
    }

    pub fn nextFrom(m: *const MapData, sequence: *u64, hint: *u32) ?*const Entry {
        const items = m.entries.items;
        var i: usize = hint.*;
        if (i > items.len or (i < items.len and items[i].sequence < sequence.*) or (i > 0 and items[i - 1].sequence >= sequence.*)) {
            var low: usize = 0;
            var high: usize = items.len;
            while (low < high) {
                const mid = (low + high) / 2;
                if (items[mid].sequence < sequence.*) low = mid + 1 else high = mid;
            }
            i = low;
        }
        while (i < items.len) : (i += 1) if (items[i].key != .empty) {
            sequence.* = items[i].sequence + 1;
            hint.* = @intCast(i + 1);
            return &items[i];
        };
        return null;
    }
};

pub const Iterator = struct {
    target: ?*Object,
    sequence: u64 = 0,
    hint: u32 = 0,
    kind: Kind,

    pub const Kind = enum { keys, values, entries };

    pub fn trace(i: *Iterator, h: *Heap) void {
        h.markOptional(i.target);
    }
};

pub const WeakRef = struct {
    target: Value,

    pub fn trace(w: *WeakRef, h: *Heap) void {
        h.mark(w.target);
    }
};

fn dataOf(vm: *Vm, v: Value, class: object.Class, comptime method: []const u8) Error!*MapData {
    if (!v.isObject() or v.asObject().class != class) return vm.throwType("Method {s} called on incompatible receiver", .{method});
    return v.asObject().cell(MapData);
}

const Collection = enum(u32) { map, set, weak_map, weak_set };

fn classOf(kind: Collection) object.Class {
    return switch (kind) {
        inline else => |k| @field(object.Class, @tagName(k)),
    };
}

pub fn newMapObject(vm: *Vm, class: object.Class, prototype: *Object) Error!*Object {
    const m = try vm.heap.create(MapData);
    m.* = .{ .weak = class == .weak_map or class == .weak_set };
    return vm.newCellObject(prototype, class, m);
}

fn construct(vm: *Vm, c: *const Call) Error!Value {
    const kind: Collection = @fromBackingInt(@intCast(c.native().magic));
    if (!c.isConstruct()) return vm.throwType("Constructor requires 'new'", .{});
    const o = try newMapObject(vm, classOf(kind), try vm.prototypeFor(c.new_target, switch (kind) {
        inline else => |k| @field(Realm.Intrinsic, @tagName(k) ++ "_prototype"),
    }));
    if (c.arg(0).isNullish()) return .object(o);
    const is_map = kind == .map or kind == .weak_map;
    const adder = try vm.get(.object(o), vm.name(if (is_map) .set else .add));
    if (!Vm.isCallable(adder)) return vm.throwType("adder is not a function", .{});
    const Context = struct { vm: *Vm, o: Value, adder: Value, is_map: bool };
    try vm.iterate(c.arg(0), Context{ .vm = vm, .o = .object(o), .adder = adder, .is_map = is_map }, struct {
        fn each(x: Context, v: Value) Error!void {
            if (x.is_map) {
                if (!v.isObject()) return x.vm.throwType("Iterator value is not an entry object", .{});
                const k = try x.vm.get(v, .int(0));
                _ = try x.vm.call(x.adder, x.o, &.{ k, try x.vm.get(v, .int(1)) });
            } else _ = try x.vm.call(x.adder, x.o, &.{v});
        }
    }.each);
    return .object(o);
}

fn Methods(comptime kind: Collection) type {
    return struct {
        const class = classOf(kind);
        const weak = kind == .weak_map or kind == .weak_set;

        fn data(vm: *Vm, c: *const Call) Error!*MapData {
            return dataOf(vm, c.this, class, @tagName(kind));
        }

        fn canBeWeak(v: Value) bool {
            return v.isObject() or (v.isSymbol() and !v.asSymbol().registered);
        }

        fn get(vm: *Vm, c: *const Call) Error!Value {
            return if (try (try data(vm, c)).find(vm, c.arg(0))) |v| v.* else .undefined;
        }

        fn has(vm: *Vm, c: *const Call) Error!Value {
            return .boolean(try (try data(vm, c)).find(vm, c.arg(0)) != null);
        }

        fn set(vm: *Vm, c: *const Call) Error!Value {
            const m = try data(vm, c);
            if (weak and !canBeWeak(c.arg(0))) return vm.throwType("Invalid value used as weak map key", .{});
            try m.put(vm, c.arg(0), c.arg(1));
            return c.this;
        }

        fn add(vm: *Vm, c: *const Call) Error!Value {
            const m = try data(vm, c);
            if (weak and !canBeWeak(c.arg(0))) return vm.throwType("Invalid value used in weak set", .{});
            try m.put(vm, c.arg(0), .undefined);
            return c.this;
        }

        fn delete(vm: *Vm, c: *const Call) Error!Value {
            return .boolean(try (try data(vm, c)).remove(vm, c.arg(0)));
        }

        fn clear(vm: *Vm, c: *const Call) Error!Value {
            (try data(vm, c)).clear();
            return .undefined;
        }

        fn size(vm: *Vm, c: *const Call) Error!Value {
            return .from((try data(vm, c)).index.count());
        }

        fn forEach(vm: *Vm, c: *const Call) Error!Value {
            const m = try data(vm, c);
            if (!Vm.isCallable(c.arg(0))) return vm.throwType("callback is not a function", .{});
            var sequence: u64 = 0;
            var hint: u32 = 0;
            while (m.nextFrom(&sequence, &hint)) |e| _ = try vm.call(c.arg(0), c.arg(1), &.{ if (kind == .map) e.value else e.key, e.key, c.this });
            return .undefined;
        }

        fn iterator(vm: *Vm, c: *const Call) Error!Value {
            _ = try data(vm, c);
            const it = try vm.heap.create(Iterator);
            it.* = .{ .target = c.this.asObject(), .kind = @fromBackingInt(@intCast(c.native().magic)) };
            return .object(try vm.newCellObject(vm.realm.get(if (kind == .map) .map_iterator_prototype else .set_iterator_prototype), .collection_iterator, it));
        }
    };
}

fn iteratorNext(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject() or c.this.asObject().class != .collection_iterator) return vm.throwType("next method called on incompatible receiver", .{});
    const it = c.this.asObject().cell(Iterator);
    const target = it.target orelse return vm.iterResult(.undefined, true);
    const e = target.cell(MapData).nextFrom(&it.sequence, &it.hint) orelse {
        it.target = null;
        return vm.iterResult(.undefined, true);
    };
    const value = if (target.class == .set) e.key else e.value;
    return vm.iterResult(switch (it.kind) {
        .keys => e.key,
        .values => value,
        .entries => .object(try vm.newArray(&.{ e.key, value })),
    }, false);
}

fn weakRefConstructor(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return vm.throwType("Constructor WeakRef requires 'new'", .{});
    if (!c.arg(0).isObject() and !c.arg(0).isSymbol()) return vm.throwType("WeakRef: target must be an object", .{});
    const w = try vm.heap.create(WeakRef);
    w.* = .{ .target = c.arg(0) };
    return .object(try vm.newCellObject(try vm.prototypeFor(c.new_target, .weak_ref_prototype), .weak_ref, w));
}

fn deref(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject() or c.this.asObject().class != .weak_ref) return vm.throwType("WeakRef.prototype.deref called on incompatible receiver", .{});
    return c.this.asObject().cell(WeakRef).target;
}

fn registryConstructor(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return vm.throwType("Constructor FinalizationRegistry requires 'new'", .{});
    if (!Vm.isCallable(c.arg(0))) return vm.throwType("FinalizationRegistry: cleanup must be callable", .{});
    const w = try vm.heap.create(WeakRef);
    w.* = .{ .target = c.arg(0) };
    return .object(try vm.newCellObject(try vm.prototypeFor(c.new_target, .finalization_registry_prototype), .finalization_registry, w));
}

fn nothing(_: *Vm, _: *const Call) Error!Value {
    return .undefined;
}

fn groupBy(vm: *Vm, c: *const Call) Error!Value {
    const o = try newMapObject(vm, .map, vm.realm.get(.map_prototype));
    if (!Vm.isCallable(c.arg(1))) return vm.throwType("callback is not a function", .{});
    const Context = struct { vm: *Vm, m: *MapData, f: Value, i: u32 = 0 };
    var context: Context = .{ .vm = vm, .m = o.cell(MapData), .f = c.arg(1) };
    try vm.iterate(c.arg(0), &context, struct {
        fn each(x: *Context, v: Value) Error!void {
            const key = try x.vm.call(x.f, .undefined, &.{ v, .from(x.i) });
            x.i += 1;
            if (try x.m.find(x.vm, key)) |list| try list.asObject().push(&x.vm.heap, v) else try x.m.put(x.vm, key, .object(try x.vm.newArray(&.{v})));
        }
    }.each);
    return .object(o);
}

pub fn install(vm: *Vm) Error!void {
    inline for (.{ .{ Collection.map, "Map" }, .{ Collection.set, "Set" }, .{ Collection.weak_map, "WeakMap" }, .{ Collection.weak_set, "WeakSet" } }) |entry| {
        const kind = entry[0];
        const M = Methods(kind);
        const p = vm.realm.get(@field(Realm.Intrinsic, @tagName(kind) ++ "_prototype"));
        const f = try helpers.constructorMagic(vm, entry[1], construct, 0, p, @backingInt(kind));
        try helpers.methods(vm, p, &.{ .{ "has", M.has, 1 }, .{ "delete", M.delete, 1 } });
        if (kind == .map or kind == .weak_map) try helpers.methods(vm, p, &.{ .{ "get", M.get, 1 }, .{ "set", M.set, 2 } }) else try helpers.methods(vm, p, &.{.{ "add", M.add, 1 }});
        if (!M.weak) {
            try helpers.methods(vm, p, &.{ .{ "clear", M.clear, 0 }, .{ "forEach", M.forEach, 1 } });
            try helpers.getter(vm, p, "size", M.size);
            try helpers.speciesGetter(vm, f);
            const values = try vm.newNative(try vm.keyFrom("values"), M.iterator, .{ .magic = @backingInt(Iterator.Kind.values) });
            const entries = try vm.newNative(try vm.keyFrom("entries"), M.iterator, .{ .magic = @backingInt(Iterator.Kind.entries) });
            const keys = if (kind == .set) values else try vm.newNative(try vm.keyFrom("keys"), M.iterator, .{ .magic = @backingInt(Iterator.Kind.keys) });
            try vm.define(p, try vm.keyFrom("values"), .object(values), .method);
            try vm.define(p, try vm.keyFrom("entries"), .object(entries), .method);
            try vm.define(p, try vm.keyFrom("keys"), .object(keys), .method);
            try vm.define(p, vm.wellKnown(.iterator), .object(if (kind == .map) entries else values), .method);
            const ip = vm.realm.get(if (kind == .map) .map_iterator_prototype else .set_iterator_prototype);
            try helpers.methods(vm, ip, &.{.{ "next", iteratorNext, 0 }});
            try helpers.tag(vm, ip, entry[1] ++ " Iterator");
            if (kind == .map) try helpers.methods(vm, f, &.{.{ "groupBy", groupBy, 2 }});
        }
        try helpers.tag(vm, p, entry[1]);
    }
    const w = vm.realm.get(.weak_ref_prototype);
    _ = try helpers.constructor(vm, "WeakRef", weakRefConstructor, 1, w);
    try helpers.methods(vm, w, &.{.{ "deref", deref, 0 }});
    try helpers.tag(vm, w, "WeakRef");
    const r = vm.realm.get(.finalization_registry_prototype);
    _ = try helpers.constructor(vm, "FinalizationRegistry", registryConstructor, 1, r);
    try helpers.methods(vm, r, &.{ .{ "register", nothing, 2 }, .{ "unregister", nothing, 1 } });
    try helpers.tag(vm, r, "FinalizationRegistry");
}
