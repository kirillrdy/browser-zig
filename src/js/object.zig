const std = @import("std");
const Allocator = std.mem.Allocator;
const Heap = @import("Heap.zig");
const Value = @import("value.zig").Value;
const string = @import("string.zig");
const Vm = @import("Vm.zig");

pub const Flags = packed struct(u8) {
    writable: bool = false,
    enumerable: bool = false,
    configurable: bool = false,
    accessor: bool = false,
    _: u4 = 0,

    pub const data: Flags = .{ .writable = true, .enumerable = true, .configurable = true };
    pub const method: Flags = .{ .writable = true, .configurable = true };
    pub const read_only: Flags = .{ .configurable = true };
    pub const constant: Flags = .{};
};

pub const Accessor = struct {
    getter: ?*Object = null,
    setter: ?*Object = null,

    pub fn trace(a: *Accessor, h: *Heap) void {
        h.markOptional(a.getter);
        h.markOptional(a.setter);
    }
};

pub const Entry = struct { key: Value, slot: u32, flags: Flags };

pub const PropertyTable = struct {
    entries: std.ArrayList(Entry) = .empty,
    buckets: []u32 = &.{},
    live_count: u32 = 0,

    const linear_limit = 6;

    pub fn trace(t: *PropertyTable, h: *Heap) void {
        for (t.entries.items) |e| h.mark(e.key);
        h.countExternal(t.entries.capacity * @sizeOf(Entry) + t.buckets.len * @sizeOf(u32));
    }

    pub fn finalize(t: *PropertyTable, gpa: Allocator) void {
        t.entries.deinit(gpa);
        if (t.buckets.len > 0) gpa.free(t.buckets);
    }

    inline fn bucketHash(key: Value, mask: usize) usize {
        const x = (@backingInt(key) >> 3) *% 0x9E37_79B9_7F4A_7C15;
        return @intCast((x >> 32) & mask);
    }

    fn growBuckets(t: *PropertyTable, gpa: Allocator, min_cap: usize) Allocator.Error!void {
        var cap: usize = 16;
        while (cap < min_cap) cap <<= 1;
        const new_buckets = try gpa.alloc(u32, cap);
        @memset(new_buckets, 0);
        const mask = cap - 1;
        for (t.entries.items, 0..) |e, i| {
            if (e.key == .empty) continue;
            var h = bucketHash(e.key, mask);
            while (new_buckets[h] != 0) h = (h + 1) & mask;
            new_buckets[h] = @intCast(i + 1);
        }
        if (t.buckets.len > 0) gpa.free(t.buckets);
        t.buckets = new_buckets;
    }

    fn append(t: *PropertyTable, h: *Heap, entry: Entry) Allocator.Error!void {
        const n: u32 = @intCast(t.entries.items.len);
        try t.entries.append(h.gpa, entry);
        errdefer _ = t.entries.pop();
        t.live_count += 1;
        if (n + 1 > linear_limit) {
            if (t.buckets.len == 0 or (n + 1) * 2 > t.buckets.len) {
                try t.growBuckets(h.gpa, (n + 1) * 2);
            } else {
                const mask = t.buckets.len - 1;
                var idx = bucketHash(entry.key, mask);
                while (t.buckets[idx] != 0) idx = (idx + 1) & mask;
                t.buckets[idx] = n + 1;
            }
        }
        h.external(@sizeOf(Entry));
    }

    pub inline fn find(t: *const PropertyTable, key: Value, count: u32) ?u32 {
        const items = t.entries.items;
        if (t.buckets.len == 0) {
            for (items[0..count], 0..) |e, i| if (e.key == key) return @intCast(i);
            return null;
        }
        const mask = t.buckets.len - 1;
        var h = bucketHash(key, mask);
        while (true) {
            const slot = t.buckets[h];
            if (slot == 0) return null;
            const idx = slot - 1;
            if (items[idx].key == key) return if (idx < count) idx else null;
            h = (h + 1) & mask;
        }
    }
};

pub const Shape = struct {
    prototype: ?*Object,
    table: *PropertyTable,
    count: u32 = 0,
    slot_count: u32 = 0,
    dictionary: bool = false,
    transitions: union(enum) { none, few: FewTransitions, many: *TransitionMap } = .none,

    const TransitionKey = struct { key: Value, flags: Flags };
    const Transition = struct { key: TransitionKey, shape: *Shape };
    const FewTransitions = struct { items: [4]Transition, len: u8 };
    const TransitionMap = std.HashMapUnmanaged(TransitionKey, *Shape, TransitionContext, 80);
    const TransitionContext = struct {
        pub fn hash(_: TransitionContext, t: TransitionKey) u64 {
            return (Value.HashContext{}).hash(t.key) +% @as(u64, @as(u8, @bitCast(t.flags))) *% 0x9E37_79B9_7F4A_7C15;
        }
        pub fn eql(_: TransitionContext, a: TransitionKey, b: TransitionKey) bool {
            return a.key == b.key and a.flags == b.flags;
        }
    };

    pub fn trace(s: *Shape, h: *Heap) void {
        h.markOptional(s.prototype);
        h.markCell(s.table);
        switch (s.transitions) {
            .none => {},
            .few => |*f| for (f.items[0..f.len]) |t| {
                h.mark(t.key.key);
                h.markCell(t.shape);
            },
            .many => |m| {
                var it = m.iterator();
                while (it.next()) |e| {
                    h.mark(e.key_ptr.key);
                    h.markCell(e.value_ptr.*);
                }
            },
        }
    }

    pub const lazy_finalize = true;

    pub fn finalize(s: *Shape, gpa: Allocator) void {
        if (s.transitions == .many) {
            s.transitions.many.deinit(gpa);
            gpa.destroy(s.transitions.many);
        }
    }

    pub fn init(h: *Heap, prototype: ?*Object) Allocator.Error!*Shape {
        const table = try h.create(PropertyTable);
        table.* = .{};
        const s = try h.create(Shape);
        s.* = .{ .prototype = prototype, .table = table };
        return s;
    }

    pub inline fn find(s: *const Shape, key: Value) ?*Entry {
        const i = s.table.find(key, s.count) orelse return null;
        return &s.table.entries.items[i];
    }

    pub fn entries(s: *const Shape) []Entry {
        return s.table.entries.items[0..s.count];
    }

    pub fn add(s: *Shape, h: *Heap, key: Value, flags: Flags) Allocator.Error!*Shape {
        const transition: TransitionKey = .{ .key = key, .flags = flags };
        switch (s.transitions) {
            .none => {},
            .few => |*f| for (f.items[0..f.len]) |t| {
                if (t.key.key == key and t.key.flags == flags) return t.shape;
            },
            .many => |m| if (m.get(transition)) |shape| return shape,
        }
        const entry: Entry = .{ .key = key, .slot = s.slot_count, .flags = flags };
        var table = s.table;
        if (table.entries.items.len != s.count) {
            table = try h.create(PropertyTable);
            table.* = .{};
            for (s.entries()) |e| try table.append(h, e);
        }
        try table.append(h, entry);
        const next = try h.create(Shape);
        next.* = .{ .prototype = s.prototype, .table = table, .count = s.count + 1, .slot_count = s.slot_count + 1 };
        switch (s.transitions) {
            .none => {
                var items: [4]Transition = undefined;
                items[0] = .{ .key = transition, .shape = next };
                s.transitions = .{ .few = .{ .items = items, .len = 1 } };
            },
            .few => |*f| {
                if (f.len < f.items.len) {
                    f.items[f.len] = .{ .key = transition, .shape = next };
                    f.len += 1;
                } else {
                    const map = try h.gpa.create(TransitionMap);
                    map.* = .empty;
                    for (f.items[0..f.len]) |t| try map.put(h.gpa, t.key, t.shape);
                    try map.put(h.gpa, transition, next);
                    s.transitions = .{ .many = map };
                    h.registerFinalizer(s);
                }
            },
            .many => |m| try m.put(h.gpa, transition, next),
        }
        return next;
    }

    pub fn toDictionary(s: *const Shape, h: *Heap, prototype: ?*Object) Allocator.Error!*Shape {
        const next = try init(h, prototype);
        next.dictionary = true;
        for (s.entries()) |e| if (e.key != .empty) try next.table.append(h, e);
        next.count = @intCast(next.table.entries.items.len);
        next.slot_count = s.slot_count;
        return next;
    }
};

pub const Class = enum(u8) {
    object,
    array,
    function,
    native_function,
    bound_function,
    error_,
    boolean,
    number,
    string,
    symbol,
    bigint,
    date,
    regexp,
    arguments,
    map,
    set,
    weak_map,
    weak_set,
    weak_ref,
    finalization_registry,
    array_iterator,
    collection_iterator,
    string_iterator,
    regexp_iterator,
    for_in_iterator,
    generator,
    async_generator,
    promise,
    proxy,
    array_buffer,
    typed_array,
    data_view,
    wasm_module,
    wasm_instance,
    wasm_memory,
    wasm_table,
    wasm_global,
    module_namespace,
    host,
    platform,

    fn ownsCell(c: Class) bool {
        return switch (c) {
            .object, .array, .arguments, .error_, .boolean, .number, .string, .symbol, .bigint, .date, .host, .platform => false,
            else => true,
        };
    }

    fn holdsValue(c: Class) bool {
        return switch (c) {
            .boolean, .number, .string, .symbol, .bigint, .date, .error_ => true,
            else => false,
        };
    }
};

pub const HostClass = struct {
    name: []const u8,
    get: ?*const fn (*Vm, *Object, Value) Vm.Error!?Value = null,
    set: ?*const fn (*Vm, *Object, Value, Value) Vm.Error!bool = null,
    delete: ?*const fn (*Vm, *Object, Value) Vm.Error!bool = null,
    keys: ?*const fn (*Vm, *Object, *std.ArrayList(Value)) Vm.Error!void = null,
    trace: ?*const fn (*Object, *Heap) void = null,
    finalize: ?*const fn (*Object, Allocator) void = null,
};

pub const Object = struct {
    shape: *Shape,
    inline_slots: [inline_count]Value = @splat(.undefined),
    slots: [*]Value = undefined,
    slot_capacity: u32 = 0,
    length: u32 = 0,
    elements: [*]Value = undefined,
    element_count: u32 = 0,
    element_capacity: u32 = 0,
    data: Data = .{ .none = {} },
    child_shape: ?*Shape = null,
    class: Class = .object,
    extensible: bool = true,
    is_prototype: bool = false,
    callable: bool = false,
    length_writable: bool = true,
    is_html_dda: bool = false,

    pub const lazy_finalize = true;
    pub const inline_count = 4;

    pub const Data = union {
        none: void,
        cell: *anyopaque,
        value: Value,
        host: struct { class: *const HostClass, ptr: ?*anyopaque },
    };

    pub fn init(h: *Heap, shape: *Shape, class: Class) Allocator.Error!*Object {
        const o = try h.create(Object);
        o.* = .{ .shape = shape, .class = class };
        if (class == .host or class == .platform) h.registerFinalizer(o);
        return o;
    }

    pub fn trace(o: *Object, h: *Heap) void {
        h.markCell(o.shape);
        h.markOptional(o.child_shape);
        h.markAll(&o.inline_slots);
        const n = o.shape.slot_count;
        if (n > inline_count and o.slot_capacity > 0) h.markAll(o.slots[0..@min(n - inline_count, o.slot_capacity)]);
        h.markAll(o.elements[0..o.element_count]);
        h.countExternal((@as(usize, o.slot_capacity) + o.element_capacity) * 8);
        if (o.class.ownsCell()) h.markCell(o.data.cell) else if (o.class.holdsValue()) h.mark(o.data.value) else if (o.class == .host or o.class == .platform) {
            if (o.data.host.class.trace) |f| f(o, h);
        }
    }

    pub fn finalizeIn(o: *Object, h: *Heap) void {
        const gpa = h.gpa;
        if (o.slot_capacity > 0) h.pool.free(gpa, o.slots[0..o.slot_capacity]);
        if (o.element_capacity > 0) h.pool.free(gpa, o.elements[0..o.element_capacity]);
        if (o.class == .host or o.class == .platform) if (o.data.host.class.finalize) |f| f(o, gpa);
    }

    /// Gives an object without properties those of `o` at once, or does nothing if that is not certain to be the same.
    pub fn copyInto(o: *const Object, h: *Heap, to: *Object) Allocator.Error!bool {
        const shape = o.shape;
        if (o.class != .object or to.class != .object or shape.dictionary or o.element_count > 0) return false;
        if (to.shape.count != 0 or to.shape.dictionary or to.element_count > 0 or !to.extensible or to.is_prototype or to.shape.prototype != shape.prototype) return false;
        for (shape.entries()) |e| if (e.flags != Flags.data or !e.key.isString()) return false;
        try to.reserveSlots(h, shape.slot_count);
        for (0..shape.slot_count) |i| to.slot(@intCast(i)).* = @constCast(o).slot(@intCast(i)).*;
        to.shape = shape;
        return true;
    }

    pub fn cell(o: *const Object, T: type) *T {
        return @ptrCast(@alignCast(o.data.cell));
    }

    pub fn prototype(o: *const Object) ?*Object {
        return o.shape.prototype;
    }

    pub fn slot(o: *Object, i: u32) *Value {
        return if (i < inline_count) &o.inline_slots[i] else &o.slots[i - inline_count];
    }

    pub fn items(o: *const Object) []Value {
        return o.elements[0..o.element_count];
    }

    pub fn reserveSlots(o: *Object, h: *Heap, count: u32) Allocator.Error!void {
        if (count <= inline_count + o.slot_capacity) return;
        const capacity = @max(4, (count - inline_count) + (count - inline_count) / 2);
        const memory = if (o.slot_capacity == 0) try h.pool.alloc(h.gpa, capacity) else try h.pool.realloc(h.gpa, o.slots[0..o.slot_capacity], capacity);
        h.external((memory.len - o.slot_capacity) * 8);
        if (o.slot_capacity == 0 and o.element_capacity == 0) h.registerFinalizer(o);
        o.slots = memory.ptr;
        o.slot_capacity = @intCast(memory.len);
    }

    pub fn addProperty(o: *Object, h: *Heap, key: Value, value: Value, flags: Flags) Allocator.Error!void {
        if (o.is_prototype) h.prototype_epoch +%= 1;
        if (!o.shape.dictionary and o.shape.count >= 512) o.shape = try o.shape.toDictionary(h, o.shape.prototype);
        const index = o.shape.slot_count;
        try o.reserveSlots(h, index + 1);
        if (o.shape.dictionary) {
            try o.shape.table.append(h, .{ .key = key, .slot = index, .flags = flags });
            o.shape.count += 1;
            o.shape.slot_count += 1;
        } else o.shape = try o.shape.add(h, key, flags);
        o.slot(index).* = value;
    }

    pub fn setFlags(o: *Object, h: *Heap, key: Value, flags: Flags) Allocator.Error!void {
        if (o.is_prototype) h.prototype_epoch +%= 1;
        const e = o.shape.find(key).?;
        if (e.flags == flags) return;
        o.shape = try o.shape.toDictionary(h, o.shape.prototype);
        o.shape.find(key).?.flags = flags;
    }

    pub fn removeProperty(o: *Object, h: *Heap, key: Value) Allocator.Error!void {
        if (o.is_prototype) h.prototype_epoch +%= 1;
        const e = o.shape.find(key) orelse return;
        o.slot(e.slot).* = .undefined;
        if (!o.shape.dictionary) o.shape = try o.shape.toDictionary(h, o.shape.prototype) else {
            const old = o.shape;
            const next = try h.create(Shape);
            next.* = old.*;
            o.shape = next;
        }
        const table = o.shape.table;
        const i = table.find(key, o.shape.count).?;
        table.entries.items[i].key = .empty;
        table.live_count -|= 1;
        if (o.shape.count > 32) {
            if (table.live_count * 2 < o.shape.count) try o.compact(h);
        } else if (table.live_count == 0 and o.shape.count > PropertyTable.linear_limit) try o.compact(h);
    }

    fn compact(o: *Object, h: *Heap) Allocator.Error!void {
        const old = o.shape;
        const next = try Shape.init(h, old.prototype);
        next.dictionary = true;
        const values = try h.gpa.alloc(Value, old.count);
        defer h.gpa.free(values);
        var n: u32 = 0;
        for (old.entries()) |e| if (e.key != .empty) {
            values[n] = o.slot(e.slot).*;
            try next.table.append(h, .{ .key = e.key, .slot = n, .flags = e.flags });
            n += 1;
        };
        next.count = n;
        next.slot_count = n;
        o.shape = next;
        for (values[0..n], 0..) |v, i| o.slot(@intCast(i)).* = v;
    }

    pub fn setPrototypeRaw(o: *Object, h: *Heap, new: ?*Object) Allocator.Error!void {
        if (o.is_prototype) h.prototype_epoch +%= 1;
        if (o.shape.prototype == new) return;
        if (new) |p| p.is_prototype = true;
        if (!o.shape.dictionary) {
            var shape = try shapeFor(h, new);
            for (o.shape.entries()) |e| shape = try shape.add(h, e.key, e.flags);
            if (shape.slot_count == o.shape.slot_count) {
                o.shape = shape;
                return;
            }
        }
        o.shape = try o.shape.toDictionary(h, new);
    }

    pub fn shapeFor(h: *Heap, new: ?*Object) Allocator.Error!*Shape {
        const p = new orelse return Shape.init(h, null);
        if (p.child_shape) |s| return s;
        p.is_prototype = true;
        const s = try Shape.init(h, p);
        p.child_shape = s;
        return s;
    }

    pub fn reserveElements(o: *Object, h: *Heap, count: usize) Allocator.Error!void {
        if (count <= o.element_capacity) return;
        const capacity = @max(4, count, o.element_capacity + o.element_capacity / 2);
        if (capacity > std.math.maxInt(u32)) return error.OutOfMemory;
        const memory = if (o.element_capacity == 0) try h.pool.alloc(h.gpa, capacity) else try h.pool.realloc(h.gpa, o.elements[0..o.element_capacity], capacity);
        h.external((memory.len - o.element_capacity) * 8);
        if (o.element_capacity == 0 and o.slot_capacity == 0) h.registerFinalizer(o);
        o.elements = memory.ptr;
        o.element_capacity = @intCast(memory.len);
    }

    pub fn hasSparse(o: *const Object) bool {
        if (!o.shape.dictionary) return false;
        for (o.shape.entries()) |e| if (e.key.isInt()) return true;
        return false;
    }

    pub fn canBeDense(o: *const Object, index: u32) bool {
        if (index <= o.element_count +| 1024) return true;
        if (index >= o.element_count *| 4 +| 1024) return false;
        var used: usize = 0;
        for (o.elements[0..o.element_count]) |v| used += @intFromBool(v != .empty);
        return used * 8 >= index;
    }

    pub fn setElement(o: *Object, h: *Heap, index: u32, value: Value) Allocator.Error!void {
        if (index >= o.element_count) {
            try o.reserveElements(h, @as(usize, index) + 1);
            @memset(o.elements[o.element_count..index], .empty);
            o.element_count = index + 1;
        }
        o.elements[index] = value;
        if (o.class == .array and index >= o.length) o.length = index + 1;
    }

    pub fn push(o: *Object, h: *Heap, value: Value) Allocator.Error!void {
        try o.setElement(h, if (o.class == .array) o.length else o.element_count, value);
    }

    pub fn makeSparse(o: *Object, h: *Heap) Allocator.Error!void {
        if (!o.shape.dictionary) o.shape = try o.shape.toDictionary(h, o.shape.prototype);
        for (0..o.element_count) |i| if (o.elements[i] != .empty) {
            try o.addProperty(h, .int(@intCast(i)), o.elements[i], .data);
        };
        o.element_count = 0;
    }
};
