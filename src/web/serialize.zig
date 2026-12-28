const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("../js/js.zig");
const regexp = @import("../js/regexp.zig");
const collections = @import("../js/collections.zig");
const BigInt = @import("../js/bigint.zig").BigInt;
const typed_array = js.typed_array;
const b = @import("bind.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Error = b.Error;
const String = js.String;

const Tag = enum(u8) {
    undefined,
    null,
    true,
    false,
    int,
    double,
    narrow,
    wide,
    bigint,
    reference,
    date,
    regexp,
    array,
    object,
    map,
    set,
    buffer,
    view,
    boxed,
    error_,
    custom,
    hole,
    moved,
    port,
};

pub const Transfer = struct { buffers: []const Value, ports: []const Value, limit: usize = std.math.maxInt(usize) };

const data_view = 255;

const Encoder = struct {
    vm: *Vm,
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    seen: std.AutoHashMapUnmanaged(*Object, u32) = .empty,
    transfer: ?Transfer = null,

    fn refuse(e: *Encoder, what: []const u8) Error {
        return b.throwDom(e.vm, "DataCloneError", "{s} could not be cloned.", .{what});
    }

    fn raw(e: *Encoder, data: []const u8) Error!void {
        if (e.transfer) |t| if (data.len > t.limit -| e.out.items.len) return b.throwDom(e.vm, "DataCloneError", "Data cannot be cloned, out of memory.", .{});
        try e.out.appendSlice(e.a, data);
    }

    fn isMoved(e: *Encoder, o: *Object) Error!bool {
        const t = e.transfer orelse return false;
        for ([_][]const Value{ t.buffers, t.ports }, [_]Tag{ .moved, .port }) |list, kind| for (list, 0..) |v, i| if (v.isObject() and v.asObject() == o) {
            try e.tag(kind);
            try e.number(u32, @intCast(i));
            return true;
        };
        return false;
    }

    fn check(e: *Encoder, o: *Object) Error!void {
        if (e.transfer == null) return;
        switch (o.class) {
            .function, .native_function, .bound_function => return e.refuse("The function"),
            .symbol => return e.refuse("The symbol"),
            .platform, .host, .weak_map, .weak_set, .weak_ref, .finalization_registry, .generator, .async_generator, .promise, .proxy, .wasm_module, .wasm_instance, .wasm_memory, .wasm_table, .wasm_global, .module_namespace => return e.refuse("The object"),
            .array_buffer => {
                const x = o.cell(typed_array.Buffer);
                if (x.shared) return e.refuse("The SharedArrayBuffer");
                if (x.detached) return e.refuse("The detached ArrayBuffer");
            },
            else => {},
        }
    }

    fn tag(e: *Encoder, t: Tag) Error!void {
        try e.out.append(e.a, @backingInt(t));
    }

    fn number(e: *Encoder, T: type, n: T) Error!void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, n, .little);
        try e.out.appendSlice(e.a, &bytes);
    }

    fn string(e: *Encoder, s: *String) Error!void {
        switch (try s.slice(&e.vm.heap)) {
            .narrow => |n| {
                try e.tag(.narrow);
                try e.number(u32, @intCast(n.len));
                try e.raw(n);
            },
            .wide => |w| {
                try e.tag(.wide);
                try e.number(u32, @intCast(w.len));
                try e.raw(std.mem.sliceAsBytes(w));
            },
        }
    }

    fn value(e: *Encoder, v: Value) Error!void {
        if (v.isInt()) {
            try e.tag(.int);
            return e.number(i32, v.asInt());
        }
        if (v.isDouble()) {
            try e.tag(.double);
            return e.number(u64, @bitCast(v.asDouble()));
        }
        if (v.isString()) return e.string(v.asString());
        if (v.isBigInt()) {
            const n = v.asBigInt();
            try e.tag(.bigint);
            try e.number(u8, @intFromBool(n.negative));
            try e.number(u32, @intCast(n.limbs.len));
            for (n.limbs) |x| try e.number(u64, x);
            return;
        }
        if (v.isObject()) return e.object(v.asObject());
        if (v.isSymbol() and e.transfer != null) return e.refuse("The symbol");
        if (e.transfer != null) try e.raw("");
        try e.tag(switch (v) {
            .null => .null,
            .true => .true,
            .false => .false,
            .empty => .hole,
            else => .undefined,
        });
    }

    fn object(e: *Encoder, o: *Object) Error!void {
        const vm = e.vm;
        try vm.checkNative();
        const slot = try e.seen.getOrPut(e.a, o);
        if (slot.found_existing) {
            try e.tag(.reference);
            return e.number(u32, slot.value_ptr.*);
        }
        slot.value_ptr.* = e.seen.count() - 1;
        if (try e.isMoved(o)) return;
        try e.check(o);
        switch (o.class) {
            .array => {
                try e.tag(.array);
                try e.number(u32, o.length);
                const items = try e.a.dupe(Value, o.items());
                try e.number(u32, @intCast(items.len));
                for (items) |x| try e.value(x);
                try e.properties(o, @intCast(items.len));
            },
            .date => {
                try e.tag(.date);
                try e.number(u64, @bitCast(o.data.value.asNumber()));
            },
            .regexp => {
                const r = o.cell(regexp.RegExp);
                try e.tag(.regexp);
                try e.string(r.source);
                try e.string(r.flags);
            },
            .map, .set => {
                const m = o.cell(collections.MapData);
                try e.tag(if (o.class == .map) .map else .set);
                const at = e.out.items.len;
                try e.number(u32, 0);
                var count: u32 = 0;
                var sequence: u64 = 0;
                var hint: u32 = 0;
                while (m.nextFrom(&sequence, &hint)) |x| : (count += 1) {
                    const entry = x.*;
                    try e.value(entry.key);
                    if (o.class == .map) try e.value(entry.value);
                }
                std.mem.writeInt(u32, e.out.items[at..][0..4], count, .little);
            },
            .array_buffer => {
                const data = typed_array.bytesOf(.object(o)).?;
                try e.tag(.buffer);
                try e.number(u32, std.math.cast(u32, data.len) orelse return vm.throwRange("The value is too large to store", .{}));
                try e.raw(data);
            },
            .typed_array, .data_view => {
                const v = o.cell(typed_array.View);
                try e.tag(.view);
                try e.number(u8, if (o.class == .data_view) data_view else @backingInt(v.kind));
                try e.number(u32, std.math.cast(u32, v.offset) orelse return vm.throwRange("The value is too large to store", .{}));
                try e.number(u32, std.math.cast(u32, v.length()) orelse return vm.throwRange("The value is too large to store", .{}));
                try e.object(v.buffer);
            },
            .boolean, .number, .string, .bigint => {
                try e.tag(.boxed);
                try e.value(o.data.value);
            },
            .error_ => {
                try e.tag(.error_);
                for ([_]Vm.Name{ .name, .message, .stack }) |n| try e.string(try vm.toString(try vm.get(.object(o), vm.name(n))));
            },
            else => {
                if (!isPlain(o)) {
                    const parts = try vm.call(try vm.getNamed(b.pageOf(vm).prelude, "pack"), .undefined, &.{.object(o)});
                    if (parts.isObject()) {
                        try e.tag(.custom);
                        return e.value(parts);
                    }
                }
                try e.tag(.object);
                try e.properties(o, 0);
            },
        }
    }

    fn properties(e: *Encoder, o: *Object, from: u32) Error!void {
        const vm = e.vm;
        const at = e.out.items.len;
        try e.number(u32, 0);
        var list: std.ArrayList(Value) = .empty;
        defer list.deinit(vm.gpa);
        if (o.class == .array and o.shape.entries().len == 0) return;
        try vm.ownKeys(o, &list);
        var count: u32 = 0;
        for (list.items) |key| {
            if (key.isSymbol() or (key.isInt() and key.asInt() < from)) continue;
            const p = try vm.getOwn(o, key) orelse continue;
            if (!p.flags.enumerable) continue;
            try e.value(key);
            try e.value(try vm.get(.object(o), key));
            count += 1;
        }
        std.mem.writeInt(u32, e.out.items[at..][0..4], count, .little);
    }
};

fn isPlain(o: *const Object) bool {
    if (o.class != .object) return false;
    const prototype = o.prototype() orelse return true;
    return prototype.prototype() == null;
}

pub fn encode(vm: *Vm, a: Allocator, v: Value) Error![]const u8 {
    var e: Encoder = .{ .vm = vm, .a = a };
    try e.value(v);
    return e.out.items;
}

pub fn encodeMessage(vm: *Vm, a: Allocator, v: Value, transfer: Transfer) Error![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var e: Encoder = .{ .vm = vm, .a = arena.allocator(), .transfer = transfer };
    try e.value(v);
    return a.dupe(u8, e.out.items);
}

const Failure = Error || error{Malformed};

const Decoder = struct {
    vm: *Vm,
    bytes: []const u8,
    at: usize = 0,
    objects: std.ArrayList(Value) = .empty,
    transfer: Transfer = .{ .buffers = &.{}, .ports = &.{} },

    fn take(d: *Decoder, n: usize) error{Malformed}![]const u8 {
        if (n > d.bytes.len - d.at) return error.Malformed;
        defer d.at += n;
        return d.bytes[d.at..][0..n];
    }

    fn number(d: *Decoder, T: type) error{Malformed}!T {
        return std.mem.readInt(T, (try d.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn count(d: *Decoder) error{Malformed}!u32 {
        const n = try d.number(u32);
        return if (n > d.bytes.len - d.at) error.Malformed else n;
    }

    fn string(d: *Decoder) Failure!*String {
        const v = try d.value();
        return if (v.isString()) v.asString() else error.Malformed;
    }

    fn keep(d: *Decoder, v: Value) Allocator.Error!Value {
        try d.objects.append(d.vm.gpa, v);
        return v;
    }

    fn value(d: *Decoder) Failure!Value {
        const vm = d.vm;
        try vm.checkNative();
        const tag = std.enums.fromInt(Tag, (try d.take(1))[0]) orelse return error.Malformed;
        switch (tag) {
            .undefined => return .undefined,
            .null => return .null,
            .true => return .true,
            .false => return .false,
            .hole => return .empty,
            .int => return .int(try d.number(i32)),
            .double => return .number(@bitCast(try d.number(u64))),
            .narrow => return try vm.newStringSlice(.{ .narrow = try d.take(try d.count()) }),
            .wide => {
                const n = try d.count();
                const bytes = try d.take(@as(usize, n) * 2);
                const units = try vm.gpa.alloc(u16, n);
                defer vm.gpa.free(units);
                @memcpy(std.mem.sliceAsBytes(units), bytes);
                return try vm.newStringSlice(.{ .wide = units });
            },
            .bigint => {
                const is_negative = try d.number(u8) != 0;
                const n = try d.count();
                if (n == 0) return error.Malformed;
                const bytes = try d.take(@as(usize, n) * 8);
                const limbs = try vm.gpa.alloc(std.math.big.Limb, n);
                defer vm.gpa.free(limbs);
                @memcpy(std.mem.sliceAsBytes(limbs), bytes);
                return .bigint(try .fromConst(&vm.heap, .{ .limbs = limbs, .positive = !is_negative }));
            },
            .reference => {
                const i = try d.number(u32);
                if (i >= d.objects.items.len or !d.objects.items[i].isObject()) return error.Malformed;
                return d.objects.items[i];
            },
            .date => {
                const time: f64 = @bitCast(try d.number(u64));
                const o = try vm.newObjectFrom(.date_prototype, .date);
                o.data = .{ .value = .number(time) };
                return d.keep(.object(o));
            },
            .regexp => {
                const i = try d.reserve();
                const source = try d.string();
                const flags = try d.string();
                return d.fill(i, .object(try regexp.create(vm, source, flags)));
            },
            .moved, .port => {
                const list = if (tag == .moved) d.transfer.buffers else d.transfer.ports;
                const i = try d.number(u32);
                return d.keep(if (i < list.len) list[i] else return error.Malformed);
            },
            .array => return d.array(),
            .object => {
                const o = try vm.newObject();
                _ = try d.keep(.object(o));
                try d.properties(o);
                return .object(o);
            },
            .map, .set => {
                const is_map = tag == .map;
                const o = try collections.newMapObject(vm, if (is_map) .map else .set, vm.realm.get(if (is_map) .map_prototype else .set_prototype));
                _ = try d.keep(.object(o));
                const m = o.cell(collections.MapData);
                for (0..try d.count()) |_| {
                    const key = try d.whole();
                    try m.put(vm, key, if (is_map) try d.whole() else key);
                }
                return .object(o);
            },
            .buffer => {
                const bytes = try d.take(try d.count());
                const o = try typed_array.newBuffer(vm, bytes.len);
                @memcpy(typed_array.bytesOf(.object(o)).?, bytes);
                return d.keep(.object(o));
            },
            .view => return d.view(),
            .boxed => {
                const i = try d.reserve();
                const inner = try d.whole();
                if (inner.isObject() or inner.isNullish()) return error.Malformed;
                return d.fill(i, .object(try vm.toObject(inner)));
            },
            .error_ => {
                const i = try d.reserve();
                const name = try d.string();
                const message = try d.string();
                const stack = try d.string();
                const o = try vm.newError(try kindOf(vm, name), "");
                try vm.define(o, vm.name(.message), .string(message), .method);
                try vm.define(o, vm.name(.stack), .string(stack), .method);
                return d.fill(i, .object(o));
            },
            .custom => {
                const i = try d.reserve();
                const parts = try d.whole();
                const made = try vm.call(try vm.getNamed(b.pageOf(vm).prelude, "unpack"), .undefined, &.{parts});
                if (!made.isObject()) return error.Malformed;
                return d.fill(i, made);
            },
        }
    }

    fn whole(d: *Decoder) Failure!Value {
        const v = try d.value();
        return if (v == .empty) error.Malformed else v;
    }

    fn reserve(d: *Decoder) Allocator.Error!usize {
        _ = try d.keep(.undefined);
        return d.objects.items.len - 1;
    }

    fn fill(d: *Decoder, i: usize, v: Value) Value {
        d.objects.items[i] = v;
        return v;
    }

    fn array(d: *Decoder) Failure!Value {
        const vm = d.vm;
        const o = try vm.newArray(&.{});
        _ = try d.keep(.object(o));
        const length = try d.number(u32);
        const n = try d.count();
        if (n > length) return error.Malformed;
        for (0..n) |i| {
            const v = try d.value();
            try o.setElement(&vm.heap, @intCast(i), v);
        }
        try d.properties(o);
        if (o.length > length) return error.Malformed;
        o.length = length;
        return .object(o);
    }

    fn properties(d: *Decoder, o: *Object) Failure!void {
        const vm = d.vm;
        for (0..try d.count()) |_| {
            const key = try d.value();
            if (!key.isString() and !(key.isInt() and key.asInt() >= 0)) return error.Malformed;
            const v = try d.whole();
            const name = try vm.toKey(key);
            if (o.class == .array and name == vm.name(.length)) return error.Malformed;
            try vm.createData(o, name, v);
        }
    }

    fn view(d: *Decoder) Failure!Value {
        const vm = d.vm;
        const i = try d.reserve();
        const code = try d.number(u8);
        const offset: usize = try d.number(u32);
        const length: usize = try d.number(u32);
        const buffer = try d.value();
        if (!buffer.isObject() or buffer.asObject().class != .array_buffer) return error.Malformed;
        const available = buffer.asObject().cell(typed_array.Buffer).length;
        const kind: typed_array.Kind = if (code == data_view) .uint8 else std.enums.fromInt(typed_array.Kind, code) orelse return error.Malformed;
        if (offset % kind.size() != 0 or offset > available or length > (available - offset) / kind.size()) return error.Malformed;
        const o = try typed_array.newView(vm, kind, buffer.asObject(), offset, length, vm.realm.get(if (code == data_view) .data_view_prototype else kind.prototype()));
        if (code == data_view) o.class = .data_view;
        return d.fill(i, .object(o));
    }
};

fn kindOf(vm: *Vm, name: *String) Allocator.Error!Vm.ErrorKind {
    const text = try name.slice(&vm.heap);
    if (text != .narrow) return .error_;
    for ([_]struct { []const u8, Vm.ErrorKind }{
        .{ "TypeError", .type_error }, .{ "RangeError", .range_error },         .{ "SyntaxError", .syntax_error },
        .{ "EvalError", .eval_error }, .{ "ReferenceError", .reference_error }, .{ "URIError", .uri_error },
    }) |x| if (std.mem.eql(u8, x[0], text.narrow)) return x[1];
    return .error_;
}

pub fn decode(vm: *Vm, bytes: []const u8) Error!?Value {
    return decodeMessage(vm, bytes, .{ .buffers = &.{}, .ports = &.{} });
}

pub fn decodeMessage(vm: *Vm, bytes: []const u8, transfer: Transfer) Error!?Value {
    var d: Decoder = .{ .vm = vm, .bytes = bytes, .transfer = transfer };
    defer d.objects.deinit(vm.gpa);
    try vm.guard(&d.objects);
    defer vm.unguard();
    const v = d.whole() catch |err| return if (err == error.Malformed) null else @errorCast(err);
    return if (d.at == bytes.len) v else null;
}

const KeyTag = enum(u8) { end = 0, number = 0x10, date = 0x20, string = 0x30, bytes = 0x40, array = 0x50 };

fn ordered(d: f64) u64 {
    const bits: u64 = @bitCast(if (d == 0) @as(f64, 0) else d);
    return if (bits >> 63 != 0) ~bits else bits | (1 << 63);
}

fn unordered(bits: u64) f64 {
    return @bitCast(if (bits >> 63 != 0) bits & ~(@as(u64, 1) << 63) else ~bits);
}

fn appendUnit(a: Allocator, out: *std.ArrayList(u8), unit: u16) Allocator.Error!void {
    if (unit <= 0x7E) return out.append(a, @intCast(unit + 1));
    if (unit <= 0x407E) {
        const x = unit - 0x7F;
        return out.appendSlice(a, &.{ @intCast(0x80 | x >> 8), @truncate(x) });
    }
    try out.appendSlice(a, &.{ @intCast(0xC0 | unit >> 10), @truncate(unit >> 2), @truncate(unit << 6) });
}

pub fn encodeKey(vm: *Vm, a: Allocator, out: *std.ArrayList(u8), v: Value) Error!void {
    try vm.checkNative();
    if (v.isNumber()) return appendNumber(a, out, .number, v.asNumber());
    if (v.isString()) {
        const text = try v.asString().slice(&vm.heap);
        try out.append(a, @backingInt(KeyTag.string));
        for (0..text.len()) |i| try appendUnit(a, out, text.at(i));
        return out.append(a, 0);
    }
    if (!v.isObject()) return vm.throwType("The value is not a key", .{});
    const o = v.asObject();
    switch (o.class) {
        .date => try appendNumber(a, out, .date, o.data.value.asNumber()),
        .array_buffer => {
            try out.append(a, @backingInt(KeyTag.bytes));
            for (typed_array.bytesOf(v).?) |x| try appendUnit(a, out, x);
            try out.append(a, 0);
        },
        .array => {
            try out.append(a, @backingInt(KeyTag.array));
            for (0..o.length) |i| try encodeKey(vm, a, out, try vm.get(v, .int(@intCast(i))));
            try out.append(a, 0);
        },
        else => return vm.throwType("The value is not a key", .{}),
    }
}

fn appendNumber(a: Allocator, out: *std.ArrayList(u8), tag: KeyTag, d: f64) Allocator.Error!void {
    var bytes: [9]u8 = undefined;
    bytes[0] = @backingInt(tag);
    std.mem.writeInt(u64, bytes[1..], ordered(d), .big);
    try out.appendSlice(a, &bytes);
}

const KeyReader = struct {
    vm: *Vm,
    bytes: []const u8,
    at: usize = 0,

    fn take(r: *KeyReader) error{Malformed}!u8 {
        if (r.at >= r.bytes.len) return error.Malformed;
        defer r.at += 1;
        return r.bytes[r.at];
    }

    fn unit(r: *KeyReader) error{Malformed}!?u16 {
        const first: u16 = try r.take();
        if (first == 0) return null;
        if (first < 0x80) return first - 1;
        const second: u16 = try r.take();
        if (first < 0xC0) return ((first & 0x3F) << 8 | second) + 0x7F;
        return (first & 0x3F) << 10 | second << 2 | @as(u16, try r.take()) >> 6;
    }

    fn value(r: *KeyReader) Failure!?Value {
        const vm = r.vm;
        try vm.checkNative();
        switch (std.enums.fromInt(KeyTag, try r.take()) orelse return error.Malformed) {
            .end => return null,
            .number, .date => |tag| {
                if (r.bytes.len - r.at < 8) return error.Malformed;
                const d = unordered(std.mem.readInt(u64, r.bytes[r.at..][0..8], .big));
                r.at += 8;
                if (d != d) return error.Malformed;
                if (tag == .number) return .number(d);
                const o = try vm.newObjectFrom(.date_prototype, .date);
                o.data = .{ .value = .number(d) };
                return .object(o);
            },
            .string => {
                var units: std.ArrayList(u16) = .empty;
                defer units.deinit(vm.gpa);
                while (try r.unit()) |x| try units.append(vm.gpa, x);
                return try vm.newStringSlice(.{ .wide = units.items });
            },
            .bytes => {
                var list: std.ArrayList(u8) = .empty;
                defer list.deinit(vm.gpa);
                while (try r.unit()) |x| try list.append(vm.gpa, std.math.cast(u8, x) orelse return error.Malformed);
                const o = try typed_array.newBuffer(vm, list.items.len);
                @memcpy(typed_array.bytesOf(.object(o)).?, list.items);
                return .object(o);
            },
            .array => {
                const o = try vm.newArray(&.{});
                const slot = try vm.root(.object(o));
                defer vm.unroot(slot);
                while (try r.value()) |x| try o.push(&vm.heap, x);
                return .object(o);
            },
        }
    }
};

pub fn decodeKey(vm: *Vm, bytes: []const u8) Error!?Value {
    var r: KeyReader = .{ .vm = vm, .bytes = bytes };
    const v = r.value() catch |err| return if (err == error.Malformed) null else @errorCast(err);
    return if (r.at == bytes.len) v else null;
}

pub fn plainKeys(a: Allocator, bytes: []const u8) Allocator.Error!?[]const []const u8 {
    var r: KeyReader = .{ .vm = undefined, .bytes = bytes };
    if ((r.take() catch return null) != @backingInt(KeyTag.array)) return null;
    var list: std.ArrayList([]const u8) = .empty;
    while (true) switch (std.enums.fromInt(KeyTag, r.take() catch return null) orelse return null) {
        .end => return if (r.at == bytes.len) list.items else null,
        .string => {
            var out: std.ArrayList(u8) = .empty;
            while (r.unit() catch return null) |x| try out.append(a, if (x < 0x80) @intCast(x) else return null);
            try list.append(a, out.items);
        },
        else => return null,
    };
}
