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
const BigInt = @import("bigint.zig").BigInt;
const number = @import("number.zig");
const helpers = @import("builtins/helpers.zig");

pub const Kind = enum(u8) {
    int8,
    uint8,
    uint8_clamped,
    int16,
    uint16,
    int32,
    uint32,
    float32,
    float64,
    bigint64,
    biguint64,

    fn Element(comptime k: Kind) type {
        return switch (k) {
            .int8 => i8,
            .uint8, .uint8_clamped => u8,
            .int16 => i16,
            .uint16 => u16,
            .int32 => i32,
            .uint32 => u32,
            .float32 => f32,
            .float64 => f64,
            .bigint64 => i64,
            .biguint64 => u64,
        };
    }

    pub fn size(k: Kind) usize {
        return switch (k) {
            inline else => |x| @sizeOf(x.Element()),
        };
    }

    fn isBig(k: Kind) bool {
        return k == .bigint64 or k == .biguint64;
    }

    fn title(k: Kind) []const u8 {
        return switch (k) {
            .int8 => "Int8Array",
            .uint8 => "Uint8Array",
            .uint8_clamped => "Uint8ClampedArray",
            .int16 => "Int16Array",
            .uint16 => "Uint16Array",
            .int32 => "Int32Array",
            .uint32 => "Uint32Array",
            .float32 => "Float32Array",
            .float64 => "Float64Array",
            .bigint64 => "BigInt64Array",
            .biguint64 => "BigUint64Array",
        };
    }

    pub fn prototype(k: Kind) Realm.Intrinsic {
        return @fromBackingInt(@intCast(@backingInt(Realm.Intrinsic.int8_array_prototype) + @backingInt(k)));
    }
};

pub const Buffer = struct {
    memory: []align(8) u8,
    length: usize,
    max_length: ?usize = null,
    detached: bool = false,
    shared: bool = false,
    owner: ?*anyopaque = null,

    pub fn trace(b: *Buffer, h: *Heap) void {
        if (b.owner) |o| h.markCell(o) else h.countExternal(b.memory.len);
    }

    pub fn finalize(b: *Buffer, gpa: Allocator) void {
        if (b.owner == null) gpa.free(b.memory);
    }

    pub fn bytes(b: *const Buffer) []align(8) u8 {
        return b.memory[0..b.length];
    }
};

pub const View = struct {
    buffer: *Object,
    buf: *Buffer,
    data: [*]u8,
    offset: usize,
    fixed: ?usize,
    kind: Kind,
    count: usize = 0,
    end: usize = 0,

    pub fn trace(v: *View, h: *Heap) void {
        h.markCell(v.buffer);
    }

    pub fn length(v: *const View) usize {
        const b = v.buffer.cell(Buffer);
        const size = v.kind.size();
        if (v.fixed) |n| return if (v.offset + n * size <= b.length) n else 0;
        return if (v.offset <= b.length) (b.length - v.offset) / size else 0;
    }

    fn outOfBounds(v: *const View) bool {
        const b = v.buffer.cell(Buffer);
        if (b.detached) return true;
        return v.offset + (v.fixed orelse 0) * v.kind.size() > b.length;
    }

    pub fn bytes(v: *const View) []u8 {
        const n = v.length() * v.kind.size();
        return if (n == 0) &.{} else v.buffer.cell(Buffer).memory[v.offset..][0..n];
    }
};

fn read(kind: Kind, bytes: [*]const u8, i: usize) Value {
    switch (kind) {
        inline .bigint64, .biguint64 => unreachable,
        inline else => |k| {
            const T = k.Element();
            const x = std.mem.bytesToValue(T, bytes[i * @sizeOf(T) ..][0..@sizeOf(T)]);
            return switch (@typeInfo(T)) {
                .float => .number(x),
                else => .from(x),
            };
        },
    }
}

pub fn fastGet(o: *const Object, i: usize) ?Value {
    const v = o.cell(View);
    if (v.kind.isBig() or i >= v.length()) return null;
    return read(v.kind, v.bytes().ptr, i);
}

pub fn fastSet(o: *const Object, i: usize, value: Value) bool {
    const v = o.cell(View);
    if (v.kind.isBig() or !value.isNumber()) return false;
    if (i < v.length()) store(v.kind, v.bytes().ptr, i, encode(v.kind, value.asNumber()));
    return true;
}

pub fn lengthOf(o: *const Object) usize {
    return o.cell(View).length();
}

pub fn isIndexKey(vm: *Vm, key: Value) bool {
    if (key.isInt()) return true;
    if (!key.isString()) return false;
    const s = key.asString().flat();
    if (s.len() == 0) return false;
    const c = s.at(0);
    if (!(c >= '0' and c <= '9') and c != '-' and c != 'N' and c != 'I') return false;
    if (s != .narrow) return false;
    _ = vm;
    if (std.mem.eql(u8, s.narrow, "-0")) return true;
    var buffer: [128]u8 = undefined;
    return std.mem.eql(u8, number.format(&buffer, number.parse(s)), s.narrow);
}

fn elementValue(vm: *Vm, v: *const View, i: usize) Error!Value {
    const bytes = v.bytes();
    return switch (v.kind) {
        .bigint64 => .bigint(try .fromInt(&vm.heap, std.mem.bytesToValue(i64, bytes[i * 8 ..][0..8]))),
        .biguint64 => .bigint(try .fromUnsigned(&vm.heap, std.mem.bytesToValue(u64, bytes[i * 8 ..][0..8]))),
        else => read(v.kind, bytes.ptr, i),
    };
}

pub fn getIndex(vm: *Vm, o: *Object, key: Value) ?Error!Value {
    if (!key.isInt() or key.asInt() < 0) return null;
    const v = o.cell(View);
    const i: usize = @intCast(key.asInt());
    if (i >= v.length()) return null;
    return elementValue(vm, v, i);
}

fn toBigInt(vm: *Vm, v: Value) Error!*BigInt {
    return @import("builtins/number.zig").toBigInt(vm, v);
}

fn convert(vm: *Vm, kind: Kind, v: Value) Error!u64 {
    if (kind.isBig()) return (try toBigInt(vm, v)).low64();
    return encode(kind, if (v.isInt()) @floatFromInt(v.asInt()) else try vm.toNumber(v));
}

fn encode(kind: Kind, d: f64) u64 {
    return switch (kind) {
        .float32 => @as(u32, @bitCast(@as(f32, @floatCast(d)))),
        .float64 => @bitCast(d),
        .uint8_clamped => if (d != d) 0 else blk: {
            const x = std.math.clamp(d, 0, 255);
            const f = @floor(x);
            const n: u64 = @trunc(f);
            break :blk if (x - f > 0.5 or x - f == 0.5 and n & 1 == 1) n + 1 else n;
        },
        else => @as(u32, @bitCast(number.toInt32(d))),
    };
}

fn store(kind: Kind, bytes: [*]u8, i: usize, raw: u64) void {
    switch (kind.size()) {
        1 => bytes[i] = @truncate(raw),
        2 => std.mem.writeInt(u16, bytes[i * 2 ..][0..2], @truncate(raw), .little),
        4 => std.mem.writeInt(u32, bytes[i * 4 ..][0..4], @truncate(raw), .little),
        else => std.mem.writeInt(u64, bytes[i * 8 ..][0..8], raw, .little),
    }
}

pub fn setIndex(vm: *Vm, o: *Object, key: Value, value: Value) Error!void {
    const v = o.cell(View);
    const raw = try convert(vm, v.kind, value);
    if (!key.isInt() or key.asInt() < 0) return;
    const i: usize = @intCast(key.asInt());
    if (i < v.length()) store(v.kind, v.bytes().ptr, i, raw);
}

pub fn newBuffer(vm: *Vm, length: usize) Error!*Object {
    return allocate(vm, length, null, vm.realm.get(.array_buffer_prototype), false);
}

fn allocate(vm: *Vm, length: usize, max: ?usize, prototype: *Object, shared: bool) Error!*Object {
    if (@max(length, max orelse 0) > 1 << 32) return vm.throwRange("Array buffer allocation failed", .{});
    const memory = vm.gpa.alignedAlloc(u8, .@"8", max orelse length) catch return vm.throwRange("Array buffer allocation failed", .{});
    @memset(memory, 0);
    vm.heap.external(memory.len);
    errdefer vm.gpa.free(memory);
    const b = try vm.heap.create(Buffer);
    b.* = .{ .memory = memory, .length = length, .max_length = max, .shared = shared };
    return try vm.newCellObject(prototype, .array_buffer, b);
}

pub fn adoptBuffer(vm: *Vm, memory: []align(8) u8, length: usize, max_length: ?usize) Error!*Object {
    errdefer vm.gpa.free(memory);
    const b = try vm.heap.create(Buffer);
    b.* = .{ .memory = memory, .length = length, .max_length = max_length };
    vm.heap.external(memory.len);
    return try vm.newCellObject(vm.realm.get(.array_buffer_prototype), .array_buffer, b);
}

pub fn borrowedBuffer(vm: *Vm, memory: []align(8) u8, owner: *anyopaque) Error!*Object {
    const b = try vm.heap.create(Buffer);
    b.* = .{ .memory = memory, .length = memory.len, .owner = owner };
    return try vm.newCellObject(vm.realm.get(.array_buffer_prototype), .array_buffer, b);
}

pub fn newArray(vm: *Vm, kind: Kind, length: usize) Error!*Object {
    return newView(vm, kind, try newBuffer(vm, length * kind.size()), 0, length, vm.realm.get(kind.prototype()));
}

pub fn newView(vm: *Vm, kind: Kind, buffer: *Object, offset: usize, length: ?usize, prototype: *Object) Error!*Object {
    const v = try vm.heap.create(View);
    const buf = buffer.cell(Buffer);
    const data: [*]u8 = if (offset < buf.memory.len) buf.memory.ptr + offset else buf.memory.ptr;
    v.* = .{ .buffer = buffer, .buf = buf, .data = data, .offset = offset, .fixed = length, .kind = kind };
    if (length) |n| if (buf.max_length == null) {
        v.count = n;
        v.end = offset + n * kind.size();
    };
    return try vm.newCellObject(prototype, .typed_array, v);
}

pub fn bytesOf(v: Value) ?[]u8 {
    if (!v.isObject()) return null;
    const o = v.asObject();
    return switch (o.class) {
        .array_buffer => o.cell(Buffer).bytes(),
        .typed_array, .data_view => o.cell(View).bytes(),
        else => null,
    };
}

pub fn toIndex(vm: *Vm, v: Value) Error!usize {
    if (v == .undefined) return 0;
    const d = try vm.toInteger(v);
    if (d < 0 or d > 9007199254740991) return vm.throwRange("Invalid typed array length or offset", .{});
    return @trunc(d);
}

fn bufferOf(vm: *Vm, c: *const Call, shared: bool) Error!*Buffer {
    if (c.this.isObject() and c.this.asObject().class == .array_buffer) {
        const b = c.this.asObject().cell(Buffer);
        if (b.shared == shared) return b;
    }
    return vm.throwType("Method ArrayBuffer.prototype called on incompatible receiver", .{});
}

fn bufferConstructor(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return vm.throwType("Constructor ArrayBuffer requires 'new'", .{});
    const shared = c.native().magic == 1;
    const length = try toIndex(vm, c.arg(0));
    var max: ?usize = null;
    if (c.arg(1).isObject()) {
        const m = try vm.getNamed(c.arg(1), "maxByteLength");
        if (m != .undefined) max = try toIndex(vm, m);
    }
    const p = try vm.prototypeFor(c.new_target, if (shared) .shared_array_buffer_prototype else .array_buffer_prototype);
    if (max) |m| if (length > m) return vm.throwRange("Invalid array buffer max length", .{});
    return .object(try allocate(vm, length, max, p, shared));
}

fn isView(_: *Vm, c: *const Call) Error!Value {
    const v = c.arg(0);
    return .boolean(v.isObject() and (v.asObject().class == .typed_array or v.asObject().class == .data_view));
}

fn bufferGetter(vm: *Vm, c: *const Call) Error!Value {
    const m = c.native().magic;
    const b = try bufferOf(vm, c, m >= 8);
    return switch (m & 7) {
        0 => .from(if (b.detached) 0 else b.length),
        1 => .from(if (b.detached) 0 else b.max_length orelse b.length),
        2 => .boolean(b.max_length != null),
        else => .boolean(b.detached),
    };
}

fn bufferSlice(vm: *Vm, c: *const Call) Error!Value {
    const shared = c.native().magic == 1;
    const b = try bufferOf(vm, c, shared);
    if (b.detached) return vm.throwType("Cannot perform slice on a detached ArrayBuffer", .{});
    const len: u53 = @intCast(b.length);
    const from = try vm.relativeIndex(c.arg(0), len, 0);
    const to = @max(from, try vm.relativeIndex(c.arg(1), len, len));
    const fallback = try vm.get(.object(vm.realm.global), try vm.keyFrom(if (shared) "SharedArrayBuffer" else "ArrayBuffer"));
    const constructor = try helpers.speciesConstructor(vm, c.this, fallback);
    const r = try vm.construct(constructor, &.{.from(to - from)}, constructor);
    if (!r.isObject() or r.asObject().class != .array_buffer or r.asObject() == c.this.asObject()) return vm.throwType("Species constructor did not return an ArrayBuffer", .{});
    const other = r.asObject().cell(Buffer);
    if (other.shared != shared or other.detached or other.length < to - from) return vm.throwType("Species constructor returned an invalid ArrayBuffer", .{});
    if (b.detached) return vm.throwType("Cannot perform slice on a detached ArrayBuffer", .{});
    const end = @min(to, b.length);
    if (end > from) @memcpy(other.memory[0 .. end - from], b.memory[from..end]);
    return r;
}

fn bufferResize(vm: *Vm, c: *const Call) Error!Value {
    const b = try bufferOf(vm, c, c.native().magic == 1);
    const max = b.max_length orelse return vm.throwType("Method called on a non-resizable ArrayBuffer", .{});
    const n = try toIndex(vm, c.arg(0));
    if (b.detached) return vm.throwType("Cannot resize a detached ArrayBuffer", .{});
    if (n > max or b.shared and n < b.length) return vm.throwRange("Invalid length for ArrayBuffer resize", .{});
    if (n < b.length) @memset(b.memory[n..b.length], 0);
    b.length = n;
    return .undefined;
}

fn bufferTransfer(vm: *Vm, c: *const Call) Error!Value {
    const b = try bufferOf(vm, c, false);
    const n = if (c.arg(0) == .undefined) b.length else try toIndex(vm, c.arg(0));
    if (b.detached) return vm.throwType("Cannot transfer a detached ArrayBuffer", .{});
    if (b.owner != null) return vm.throwType("Cannot transfer the ArrayBuffer of a WebAssembly.Memory", .{});
    const keep = c.native().magic == 0;
    const r = try allocate(vm, n, if (keep) b.max_length else null, vm.realm.get(.array_buffer_prototype), false);
    const k = @min(n, b.length);
    @memcpy(r.cell(Buffer).memory[0..k], b.memory[0..k]);
    detach(vm.gpa, b);
    return .object(r);
}

pub fn detach(gpa: Allocator, b: *Buffer) void {
    if (b.owner == null) gpa.free(b.memory);
    b.memory = &.{};
    b.length = 0;
    b.detached = true;
}

pub fn viewOf(vm: *Vm, v: Value) Error!*View {
    if (!v.isObject() or v.asObject().class != .typed_array) return vm.throwType("this is not a typed array.", .{});
    const view = v.asObject().cell(View);
    if (view.outOfBounds()) return vm.throwType("Cannot perform the operation on a detached ArrayBuffer", .{});
    return view;
}

fn abstractConstructor(vm: *Vm, _: *const Call) Error!Value {
    return vm.throwType("Abstract class TypedArray not directly constructable", .{});
}

fn construct(vm: *Vm, c: *const Call) Error!Value {
    const kind: Kind = @fromBackingInt(@intCast(c.native().magic));
    if (!c.isConstruct()) return vm.throwType("Constructor {s} requires 'new'", .{kind.title()});
    const size = kind.size();
    const first = c.arg(0);
    if (!first.isObject()) {
        const n = try toIndex(vm, first);
        const p = try vm.prototypeFor(c.new_target, kind.prototype());
        if (n > 1 << 32) return vm.throwRange("Invalid typed array length: {d}", .{n});
        return .object(try newView(vm, kind, try newBuffer(vm, n * size), 0, n, p));
    }
    const p = try vm.prototypeFor(c.new_target, kind.prototype());
    const o = first.asObject();
    if (o.class == .array_buffer) {
        const offset = try toIndex(vm, c.arg(1));
        if (offset % size != 0) return vm.throwRange("start offset of {s} should be a multiple of {d}", .{ kind.title(), size });
        const wanted: ?usize = if (c.arg(2) == .undefined) null else try toIndex(vm, c.arg(2));
        const b = o.cell(Buffer);
        if (b.detached) return vm.throwType("Cannot perform Construct on a detached ArrayBuffer", .{});
        if (wanted) |n| {
            if (offset + n * size > b.length) return vm.throwRange("Invalid typed array length: {d}", .{n});
            return .object(try newView(vm, kind, o, offset, n, p));
        }
        if (b.max_length != null) {
            if (offset > b.length) return vm.throwRange("Start offset {d} is outside the bounds of the buffer", .{offset});
            return .object(try newView(vm, kind, o, offset, null, p));
        }
        if (b.length % size != 0) return vm.throwRange("byte length of {s} should be a multiple of {d}", .{ kind.title(), size });
        if (offset > b.length) return vm.throwRange("Start offset {d} is outside the bounds of the buffer", .{offset});
        return .object(try newView(vm, kind, o, offset, (b.length - offset) / size, p));
    }
    if (o.class == .typed_array) {
        const from = try viewOf(vm, first);
        const n = from.length();
        if (from.kind.isBig() != kind.isBig()) return vm.throwType("Cannot mix BigInt and other types, use explicit conversions", .{});
        const r = try newView(vm, kind, try newBuffer(vm, n * size), 0, n, p);
        try copyElements(vm, r.cell(View), 0, from);
        return .object(r);
    }
    const list = try collect(vm, first);
    const r = try newView(vm, kind, try newBuffer(vm, list.length * size), 0, list.length, p);
    for (0..list.length) |i| try setIndex(vm, r, .int(@intCast(i)), if (i < list.element_count and list.elements[i] != .empty) list.elements[i] else .undefined);
    return .object(r);
}

fn copyElements(vm: *Vm, to: *View, at: usize, from: *View) Error!void {
    const n = from.length();
    if (to.kind == from.kind or to.kind.size() == 1 and from.kind.size() == 1 and to.kind != .uint8_clamped) {
        const s = to.kind.size();
        @memmove(to.bytes()[at * s ..][0 .. n * s], from.bytes());
        return;
    }
    if (to.buffer.cell(Buffer).memory.ptr == from.buffer.cell(Buffer).memory.ptr) {
        const copy = try vm.gpa.dupe(u8, from.bytes());
        defer vm.gpa.free(copy);
        for (0..n) |i| store(to.kind, to.bytes().ptr, at + i, try convert(vm, to.kind, if (from.kind.isBig()) try elementValue(vm, from, i) else read(from.kind, copy.ptr, i)));
        return;
    }
    for (0..n) |i| store(to.kind, to.bytes().ptr, at + i, try convert(vm, to.kind, try elementValue(vm, from, i)));
}

fn collect(vm: *Vm, v: Value) Error!*Object {
    const list = try vm.newArray(&.{});
    if (try vm.getMethod(v, vm.wellKnown(.iterator)) != null) {
        const Context = struct { vm: *Vm, list: *Object };
        try vm.iterate(v, Context{ .vm = vm, .list = list }, struct {
            fn each(x: Context, e: Value) Error!void {
                try x.list.push(&x.vm.heap, e);
            }
        }.each);
        return list;
    }
    const o = try vm.toObject(v);
    const n = try vm.lengthOf(o);
    if (n > 1 << 30) return vm.throwRange("Invalid typed array length: {d}", .{n});
    for (0..n) |i| try list.push(&vm.heap, try vm.get(v, .int(@intCast(i))));
    return list;
}

fn create(vm: *Vm, constructor: Value, length: usize) Error!*Object {
    const r = try vm.construct(constructor, &.{.from(length)}, constructor);
    const v = try viewOf(vm, r);
    if (v.length() < length) return vm.throwType("Derived TypedArray constructor created an array which was too small", .{});
    return r.asObject();
}

fn speciesCreate(vm: *Vm, o: Value, args: []const Value) Error!*Object {
    const kind = o.asObject().cell(View).kind;
    const fallback = try vm.get(.object(vm.realm.get(kind.prototype())), vm.name(.constructor));
    const constructor = try helpers.speciesConstructor(vm, o, fallback);
    const r = try vm.construct(constructor, args, constructor);
    const v = try viewOf(vm, r);
    if (args.len == 1 and args[0].isNumber() and @as(f64, @floatFromInt(v.length())) < args[0].asNumber()) return vm.throwType("Derived TypedArray constructor created an array which was too small", .{});
    if (v.kind.isBig() != kind.isBig()) return vm.throwType("Content type mismatch between typed arrays", .{});
    return r.asObject();
}

fn ofStatic(vm: *Vm, c: *const Call) Error!Value {
    if (!Vm.isConstructor(c.this)) return vm.throwType("this is not a constructor", .{});
    const r = try create(vm, c.this, c.args.len);
    for (c.args, 0..) |v, i| try vm.put(r, .int(@intCast(i)), v);
    return .object(r);
}

fn fromStatic(vm: *Vm, c: *const Call) Error!Value {
    if (!Vm.isConstructor(c.this)) return vm.throwType("this is not a constructor", .{});
    const map = c.arg(1);
    if (map != .undefined and !Vm.isCallable(map)) return vm.throwType("map function is not callable", .{});
    const list = try collect(vm, c.arg(0));
    const r = try create(vm, c.this, list.length);
    for (0..list.length) |i| {
        var v = try vm.get(.object(list), .int(@intCast(i)));
        if (map != .undefined) v = try vm.call(map, c.arg(2), &.{ v, .from(i) });
        try vm.put(r, .int(@intCast(i)), v);
    }
    return .object(r);
}

fn viewGetter(vm: *Vm, c: *const Call) Error!Value {
    const m = c.native().magic;
    if (m == 4) {
        if (!c.this.isObject() or c.this.asObject().class != .typed_array) return .undefined;
        return .string(try vm.internLatin1(c.this.asObject().cell(View).kind.title()));
    }
    if (!c.this.isObject() or c.this.asObject().class != .typed_array) return vm.throwType("this is not a typed array.", .{});
    const v = c.this.asObject().cell(View);
    return switch (m) {
        0 => .object(v.buffer),
        1 => .from(if (v.outOfBounds()) 0 else v.length() * v.kind.size()),
        2 => .from(if (v.outOfBounds()) 0 else v.offset),
        else => .from(if (v.outOfBounds()) 0 else v.length()),
    };
}

fn set(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject() or c.this.asObject().class != .typed_array) return vm.throwType("this is not a typed array.", .{});
    const o = c.this.asObject();
    const v = o.cell(View);
    const at = try vm.toInteger(c.arg(1));
    if (at < 0) return vm.throwRange("offset is out of bounds", .{});
    if (v.outOfBounds()) return vm.throwType("Cannot perform set on a detached ArrayBuffer", .{});
    const n: f64 = @floatFromInt(v.length());
    if (c.arg(0).isObject() and c.arg(0).asObject().class == .typed_array) {
        const from = try viewOf(vm, c.arg(0));
        if (from.kind.isBig() != v.kind.isBig()) return vm.throwType("Cannot mix BigInt and other types, use explicit conversions", .{});
        if (at + @as(f64, @floatFromInt(from.length())) > n) return vm.throwRange("offset is out of bounds", .{});
        try copyElements(vm, v, @trunc(at), from);
        return .undefined;
    }
    const source = try vm.toObject(c.arg(0));
    const count = try vm.lengthOf(source);
    if (at + @as(f64, @floatFromInt(count)) > n) return vm.throwRange("offset is out of bounds", .{});
    const start: usize = @trunc(at);
    for (0..count) |i| try setIndex(vm, o, .int(@intCast(start + i)), try vm.get(.object(source), .int(@intCast(i))));
    return .undefined;
}

fn subarray(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject() or c.this.asObject().class != .typed_array) return vm.throwType("this is not a typed array.", .{});
    const v = c.this.asObject().cell(View);
    const len: u53 = @intCast(if (v.outOfBounds()) 0 else v.length());
    const from = try vm.relativeIndex(c.arg(0), len, 0);
    const to = @max(from, try vm.relativeIndex(c.arg(1), len, len));
    const offset: Value = .from(v.offset + from * v.kind.size());
    if (v.fixed == null and c.arg(1) == .undefined) return .object(try speciesCreate(vm, c.this, &.{ .object(v.buffer), offset }));
    return .object(try speciesCreate(vm, c.this, &.{ .object(v.buffer), offset, .from(to - from) }));
}

fn slice(vm: *Vm, c: *const Call) Error!Value {
    const v = try viewOf(vm, c.this);
    const len: u53 = @intCast(v.length());
    const from = try vm.relativeIndex(c.arg(0), len, 0);
    const to = @max(from, try vm.relativeIndex(c.arg(1), len, len));
    const count = to - from;
    const r = try speciesCreate(vm, c.this, &.{.from(count)});
    if (count == 0) return .object(r);
    _ = try viewOf(vm, c.this);
    const w = r.cell(View);
    const end = @min(to, v.length());
    if (end <= from) return .object(r);
    if (w.kind == v.kind) {
        const s = v.kind.size();
        const n = @min((end - from) * s, w.bytes().len);
        @memmove(w.bytes()[0..n], v.bytes()[from * s ..][0..n]);
    } else for (from..end) |i| try vm.put(r, .int(@intCast(i - from)), try elementValue(vm, v, i));
    return .object(r);
}

fn fill(vm: *Vm, c: *const Call) Error!Value {
    const v = try viewOf(vm, c.this);
    const raw = try convert(vm, v.kind, c.arg(0));
    const len: u53 = @intCast(v.length());
    const from = try vm.relativeIndex(c.arg(1), len, 0);
    const to = try vm.relativeIndex(c.arg(2), len, len);
    _ = try viewOf(vm, c.this);
    var i = from;
    while (i < @min(to, v.length())) : (i += 1) store(v.kind, v.bytes().ptr, i, raw);
    return c.this;
}

fn sortInto(vm: *Vm, target: *Object, compare: Value) Error!void {
    const v = target.cell(View);
    const n = v.length();
    if (compare == .undefined) {
        switch (v.kind) {
            inline else => |k| {
                const T = k.Element();
                const items = @as([]align(1) T, @ptrCast(v.bytes()));
                std.mem.sort(T, @alignCast(items), {}, struct {
                    fn less(_: void, p: T, q: T) bool {
                        if (@typeInfo(T) == .float) {
                            if (p != p) return false;
                            if (q != q) return true;
                            if (p == 0 and q == 0) return std.math.signbit(p) and !std.math.signbit(q);
                        }
                        return p < q;
                    }
                }.less);
            },
        }
        return;
    }
    const list = try vm.newArray(&.{});
    for (0..n) |i| try list.push(&vm.heap, try elementValue(vm, v, i));
    try @import("builtins/array.zig").sortValues(vm, list.items(), compare);
    for (list.items(), 0..) |x, i| try setIndex(vm, target, .int(@intCast(i)), x);
}

fn sort(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0) != .undefined and !Vm.isCallable(c.arg(0))) return vm.throwType("The comparison function must be either a function or undefined", .{});
    _ = try viewOf(vm, c.this);
    try sortInto(vm, c.this.asObject(), c.arg(0));
    return c.this;
}

fn copyOf(vm: *Vm, v: *View) Error!*Object {
    const r = try newArray(vm, v.kind, v.length());
    @memcpy(r.cell(View).bytes(), v.bytes());
    return r;
}

fn toSorted(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0) != .undefined and !Vm.isCallable(c.arg(0))) return vm.throwType("The comparison function must be either a function or undefined", .{});
    const r = try copyOf(vm, try viewOf(vm, c.this));
    try sortInto(vm, r, c.arg(0));
    return .object(r);
}

fn reverse(vm: *Vm, c: *const Call) Error!Value {
    const v = try viewOf(vm, c.this);
    const target = if (c.native().magic == 1) try copyOf(vm, v) else c.this.asObject();
    const bytes = target.cell(View).bytes();
    switch (v.kind.size()) {
        inline 1, 2, 4, 8 => |s| std.mem.reverse([s]u8, @ptrCast(bytes)),
        else => unreachable,
    }
    return .object(target);
}

fn with(vm: *Vm, c: *const Call) Error!Value {
    const v = try viewOf(vm, c.this);
    const n: f64 = @floatFromInt(v.length());
    const relative = try vm.toInteger(c.arg(0));
    const at = if (relative < 0) n + relative else relative;
    const x: Value = if (v.kind.isBig()) .bigint(try toBigInt(vm, c.arg(1))) else .number(try vm.toNumber(c.arg(1)));
    if (at < 0 or at >= @as(f64, @floatFromInt(v.length()))) return vm.throwRange("Invalid typed array index", .{});
    const r = try copyOf(vm, v);
    try setIndex(vm, r, .int(@trunc(at)), x);
    return .object(r);
}

fn copyWithin(vm: *Vm, c: *const Call) Error!Value {
    const v = try viewOf(vm, c.this);
    const len: u53 = @intCast(v.length());
    const to = try vm.relativeIndex(c.arg(0), len, 0);
    const from = try vm.relativeIndex(c.arg(1), len, 0);
    const end = try vm.relativeIndex(c.arg(2), len, len);
    _ = try viewOf(vm, c.this);
    const now = v.length();
    if (end <= from or to >= now or from >= now) return c.this;
    const n = @min(end - from, len - to, now - to, now - from);
    const s = v.kind.size();
    @memmove(v.bytes()[to * s ..][0 .. n * s], v.bytes()[from * s ..][0 .. n * s]);
    return c.this;
}

fn mapMethod(vm: *Vm, c: *const Call) Error!Value {
    const v = try viewOf(vm, c.this);
    if (!Vm.isCallable(c.arg(0))) return vm.throwType("callback is not a function", .{});
    const n = v.length();
    const r = try speciesCreate(vm, c.this, &.{.from(n)});
    for (0..n) |i| {
        const x = if (i < v.length()) try elementValue(vm, v, i) else Value.undefined;
        try vm.put(r, .int(@intCast(i)), try vm.call(c.arg(0), c.arg(1), &.{ x, .from(i), c.this }));
    }
    return .object(r);
}

fn filter(vm: *Vm, c: *const Call) Error!Value {
    const v = try viewOf(vm, c.this);
    if (!Vm.isCallable(c.arg(0))) return vm.throwType("callback is not a function", .{});
    const kept = try vm.newArray(&.{});
    const n = v.length();
    for (0..n) |i| {
        const x = if (i < v.length()) try elementValue(vm, v, i) else Value.undefined;
        if ((try vm.call(c.arg(0), c.arg(1), &.{ x, .from(i), c.this })).truthy()) try kept.push(&vm.heap, x);
    }
    const r = try speciesCreate(vm, c.this, &.{.from(kept.length)});
    for (kept.items(), 0..) |x, i| try vm.put(r, .int(@intCast(i)), x);
    return .object(r);
}

fn dataViewConstructor(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return vm.throwType("Constructor DataView requires 'new'", .{});
    if (!c.arg(0).isObject() or c.arg(0).asObject().class != .array_buffer) return vm.throwType("First argument to DataView constructor must be an ArrayBuffer", .{});
    const o = c.arg(0).asObject();
    const offset = try toIndex(vm, c.arg(1));
    const b = o.cell(Buffer);
    if (b.detached) return vm.throwType("Cannot perform DataView on a detached ArrayBuffer", .{});
    if (offset > b.length) return vm.throwRange("Start offset {d} is outside the bounds of the buffer", .{offset});
    const wanted: ?usize = if (c.arg(2) == .undefined) null else try toIndex(vm, c.arg(2));
    if (wanted) |n| if (offset + n > b.length) return vm.throwRange("Invalid DataView length {d}", .{n});
    const p = try vm.prototypeFor(c.new_target, .data_view_prototype);
    if (b.detached) return vm.throwType("Cannot perform DataView on a detached ArrayBuffer", .{});
    if (offset + (wanted orelse 0) > b.length) return vm.throwRange("Invalid DataView length", .{});
    const v = try vm.heap.create(View);
    const data: [*]u8 = if (offset < b.memory.len) b.memory.ptr + offset else b.memory.ptr;
    v.* = .{ .buffer = o, .buf = b, .data = data, .offset = offset, .fixed = wanted orelse if (b.max_length != null) null else b.length - offset, .kind = .uint8 };
    return .object(try vm.newCellObject(p, .data_view, v));
}

fn dataViewOf(vm: *Vm, c: *const Call) Error!*View {
    if (!c.this.isObject() or c.this.asObject().class != .data_view) return vm.throwType("Method DataView.prototype called on incompatible receiver", .{});
    return c.this.asObject().cell(View);
}

fn dataViewGetter(vm: *Vm, c: *const Call) Error!Value {
    const v = try dataViewOf(vm, c);
    if (c.native().magic == 0) return .object(v.buffer);
    if (v.outOfBounds()) return vm.throwType("Cannot perform the operation on a detached ArrayBuffer", .{});
    return .from(if (c.native().magic == 1) v.length() else v.offset);
}

fn dataViewAccess(vm: *Vm, c: *const Call) Error!Value {
    const v = try dataViewOf(vm, c);
    const m = c.native().magic;
    const kind: Kind = @fromBackingInt(@intCast(m & 15));
    const writing = m & 16 != 0;
    const at = try toIndex(vm, c.arg(0));
    const raw = if (writing) try convert(vm, kind, c.arg(1)) else 0;
    const little = c.arg(if (writing) 2 else 1).truthy();
    if (v.outOfBounds()) return vm.throwType("Cannot perform the operation on a detached ArrayBuffer", .{});
    const s = kind.size();
    const bytes = v.bytes();
    if (at + s > bytes.len) return vm.throwRange("Offset is outside the bounds of the DataView", .{});
    var buffer: [8]u8 align(8) = @splat(0);
    if (writing) {
        store(kind, &buffer, 0, raw);
        if (!little) std.mem.reverse(u8, buffer[0..s]);
        @memcpy(bytes[at..][0..s], buffer[0..s]);
        return .undefined;
    }
    @memcpy(buffer[0..s], bytes[at..][0..s]);
    if (!little) std.mem.reverse(u8, buffer[0..s]);
    return switch (kind) {
        .bigint64 => .bigint(try .fromInt(&vm.heap, @bitCast(buffer))),
        .biguint64 => .bigint(try .fromUnsigned(&vm.heap, @bitCast(buffer))),
        else => read(kind, &buffer, 0),
    };
}

pub fn install(vm: *Vm) Error!void {
    const array = @import("builtins/array.zig");
    inline for (.{ .{ "ArrayBuffer", Realm.Intrinsic.array_buffer_prototype }, .{ "SharedArrayBuffer", Realm.Intrinsic.shared_array_buffer_prototype } }, 0..) |entry, shared| {
        const p = vm.realm.get(entry[1]);
        const f = try helpers.constructorMagic(vm, entry[0], bufferConstructor, 1, p, shared);
        try helpers.tag(vm, p, entry[0]);
        try helpers.speciesGetter(vm, f);
        try helpers.accessor(vm, p, "byteLength", bufferGetter, null, shared * 8);
        try helpers.accessor(vm, p, "maxByteLength", bufferGetter, null, shared * 8 + 1);
        try helpers.accessor(vm, p, if (shared == 1) "growable" else "resizable", bufferGetter, null, shared * 8 + 2);
        const s = try vm.newNative(try vm.keyFrom("slice"), bufferSlice, .{ .length = 2, .magic = shared });
        try vm.define(p, try vm.keyFrom("slice"), .object(s), .method);
        const key = try vm.keyFrom(if (shared == 1) "grow" else "resize");
        try vm.define(p, key, .object(try vm.newNative(key, bufferResize, .{ .length = 1, .magic = shared })), .method);
        if (shared == 0) {
            try helpers.accessor(vm, p, "detached", bufferGetter, null, 3);
            try helpers.methods(vm, f, &.{.{ "isView", isView, 1 }});
            inline for (.{ "transfer", "transferToFixedLength" }, 0..) |name, i| {
                const k = try vm.keyFrom(name);
                try vm.define(p, k, .object(try vm.newNative(k, bufferTransfer, .{ .magic = i })), .method);
            }
        }
    }
    const p = vm.realm.get(.typed_array_prototype);
    const base = try vm.newNative(try vm.keyFrom("TypedArray"), abstractConstructor, .{ .constructor = true });
    vm.realm.set(.typed_array, base);
    try vm.define(base, vm.name(.prototype), .object(p), .constant);
    try vm.define(p, vm.name(.constructor), .object(base), .method);
    try helpers.speciesGetter(vm, base);
    try helpers.methods(vm, base, &.{ .{ "of", ofStatic, 0 }, .{ "from", fromStatic, 1 } });
    inline for (.{ "buffer", "byteLength", "byteOffset", "length", "@@toStringTag" }, 0..) |name, i| try helpers.accessor(vm, p, name, viewGetter, null, i);
    try helpers.methods(vm, p, &.{
        .{ "set", set, 1 },       .{ "subarray", subarray, 2 }, .{ "slice", slice, 2 },     .{ "fill", fill, 1 },
        .{ "sort", sort, 1 },     .{ "toSorted", toSorted, 1 }, .{ "with", with, 2 },       .{ "copyWithin", copyWithin, 2 },
        .{ "map", mapMethod, 1 }, .{ "filter", filter, 1 },     .{ "reverse", reverse, 0 },
    });
    const reversed = try vm.keyFrom("toReversed");
    try vm.define(p, reversed, .object(try vm.newNative(reversed, reverse, .{ .magic = 1 })), .method);
    try array.installShared(vm, p);
    inline for (@typeInfo(Kind).@"enum".field_names) |field| {
        const kind = @field(Kind, field);
        const own = vm.realm.get(kind.prototype());
        const f = try helpers.constructorMagic(vm, comptime kind.title(), construct, 3, own, @backingInt(kind));
        try f.setPrototypeRaw(&vm.heap, base);
        const size: Value = .from(kind.size());
        try helpers.constant(vm, f, "BYTES_PER_ELEMENT", size);
        try helpers.constant(vm, own, "BYTES_PER_ELEMENT", size);
    }
    const d = vm.realm.get(.data_view_prototype);
    _ = try helpers.constructor(vm, "DataView", dataViewConstructor, 1, d);
    try helpers.tag(vm, d, "DataView");
    inline for (.{ "buffer", "byteLength", "byteOffset" }, 0..) |name, i| try helpers.accessor(vm, d, name, dataViewGetter, null, i);
    inline for (@typeInfo(Kind).@"enum".field_names) |field| {
        const kind = @field(Kind, field);
        if (kind == .uint8_clamped) continue;
        const suffix = comptime kind.title()[0 .. kind.title().len - 5];
        inline for (.{ "get", "set" }, 0..) |verb, w| {
            const k = try vm.keyFrom(verb ++ suffix);
            try vm.define(d, k, .object(try vm.newNative(k, dataViewAccess, .{ .length = 1 + w, .magic = @as(u32, @backingInt(kind)) | w << 4 })), .method);
        }
    }
}
