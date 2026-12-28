const std = @import("std");
const Heap = @import("../Heap.zig");
const Vm = @import("../Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("../value.zig").Value;
const object = @import("../object.zig");
const Object = object.Object;
const collections = @import("../collections.zig");
const typed_array = @import("../typed_array.zig");
const objects = @import("object.zig");
const helpers = @import("helpers.zig");
const number = @import("../number.zig");

const max_length: f64 = 9007199254740991;

fn indexKey(vm: *Vm, i: usize) Error!Value {
    if (i <= std.math.maxInt(i32)) return .int(@intCast(i));
    return try vm.toKey(.number(@floatFromInt(i)));
}

fn at(vm: *Vm, o: *Object, i: usize) Error!Value {
    if (i < o.element_count and o.class == .array and o.elements[i] != .empty) return o.elements[i];
    try vm.poll();
    return try vm.getFrom(o, try indexKey(vm, i), .object(o));
}

fn has(vm: *Vm, o: *Object, i: usize) Error!bool {
    if (i < o.element_count and o.class == .array and o.elements[i] != .empty) return true;
    try vm.poll();
    return vm.hasProperty(o, try indexKey(vm, i));
}

fn put(vm: *Vm, o: *Object, i: usize, v: Value) Error!void {
    try vm.poll();
    return try vm.setProperty(.object(o), try indexKey(vm, i), v, true);
}

fn putLength(vm: *Vm, o: *Object, n: usize) Error!void {
    return try vm.setProperty(.object(o), vm.name(.length), .from(n), true);
}

fn remove(vm: *Vm, o: *Object, i: usize) Error!void {
    try vm.poll();
    const key = try indexKey(vm, i);
    if (!try vm.deleteOwn(o, key)) return vm.throwKey("Cannot delete property '{s}'", key);
}

fn isDense(vm: *Vm, o: *Object) bool {
    return vm.hasFastIteration(o) and o.element_count == o.length and o.extensible and o.length_writable and
        std.mem.findScalar(Value, o.items(), .empty) == null;
}

fn constructor(vm: *Vm, c: *const Call) Error!Value {
    const target: Value = if (c.isConstruct()) c.new_target else .object(c.callee);
    const o = try vm.newObjectWith(try vm.prototypeFor(target, .array_prototype), .array);
    if (c.args.len == 1 and c.args[0].isNumber()) {
        const d = c.args[0].asNumber();
        if (d < 0 or d != @trunc(d) or d > 4294967295) return vm.throwRange("Invalid array length", .{});
        o.length = @trunc(d);
        if (d <= 100_000) try o.reserveElements(&vm.heap, @trunc(d));
        return .object(o);
    }
    try o.reserveElements(&vm.heap, c.args.len);
    for (c.args) |v| try o.push(&vm.heap, v);
    return .object(o);
}

fn isArray(vm: *Vm, c: *const Call) Error!Value {
    return .boolean(try objects.isArray(vm, c.arg(0)));
}

fn makeFrom(vm: *Vm, target: Value, length: ?usize) Error!*Object {
    if (!Vm.isConstructor(target) or target == Value.object(vm.realm.get(.array))) return try vm.newArray(&.{});
    const r = try vm.construct(target, if (length) |n| &.{.from(n)} else &.{}, target);
    return r.asObject();
}

fn of(vm: *Vm, c: *const Call) Error!Value {
    const o = try makeFrom(vm, c.this, c.args.len);
    for (c.args, 0..) |v, i| try vm.createData(o, try indexKey(vm, i), v);
    try putLength(vm, o, c.args.len);
    return .object(o);
}

fn from(vm: *Vm, c: *const Call) Error!Value {
    const source = c.arg(0);
    const map = c.arg(1);
    if (map != .undefined and !Vm.isCallable(map)) return vm.throwType("Array.from: when provided, the second argument must be a function", .{});
    if (try vm.getMethod(source, vm.wellKnown(.iterator)) != null) {
        const o = try makeFrom(vm, c.this, null);
        const Context = struct { vm: *Vm, o: *Object, map: Value, this: Value, i: usize = 0 };
        var context: Context = .{ .vm = vm, .o = o, .map = map, .this = c.arg(2) };
        try vm.iterate(source, &context, struct {
            fn each(x: *Context, e: Value) Error!void {
                const v = if (x.map == .undefined) e else try x.vm.call(x.map, x.this, &.{ e, .from(x.i) });
                try x.vm.createData(x.o, try indexKey(x.vm, x.i), v);
                x.i += 1;
            }
        }.each);
        try putLength(vm, o, context.i);
        return .object(o);
    }
    const like = try vm.toObject(source);
    const n = try vm.lengthOf(like);
    const o = try makeFrom(vm, c.this, n);
    for (0..n) |i| {
        var v = try at(vm, like, i);
        if (map != .undefined) v = try vm.call(map, c.arg(2), &.{ v, .from(i) });
        try vm.createData(o, try indexKey(vm, i), v);
    }
    try putLength(vm, o, n);
    return .object(o);
}

fn fromAsync(vm: *Vm, c: *const Call) Error!Value {
    const source =
        \\(async function fromAsync(items, map, thisArg) {
        \\  if (map !== undefined && typeof map !== "function") throw new TypeError("map is not a function");
        \\  const out = typeof this === "function" ? new this() : [];
        \\  let i = 0;
        \\  if (items[Symbol.asyncIterator] ?? items[Symbol.iterator]) {
        \\    for await (const v of items) { Object.defineProperty(out, i, { value: map ? await map.call(thisArg, v, i) : v, writable: true, enumerable: true, configurable: true }); i++; }
        \\  } else {
        \\    for (; i < items.length; i++) { const v = await items[i]; Object.defineProperty(out, i, { value: map ? await map.call(thisArg, v, i) : v, writable: true, enumerable: true, configurable: true }); }
        \\  }
        \\  out.length = i;
        \\  return out;
        \\})
    ;
    return try vm.call(try vm.evaluate(source, ""), c.this, c.args);
}

fn speciesCreate(vm: *Vm, o: *Object, n: usize) Error!*Object {
    if (!try objects.isArray(vm, .object(o))) return newSized(vm, n);
    var target = try vm.get(.object(o), vm.name(.constructor));
    if (Vm.isConstructor(target)) {
        const r = vm.functionRealm(target.asObject());
        if (r != vm.realm and target == Value.object(r.get(.array))) target = .undefined;
    }
    if (target.isObject()) {
        if (target == Value.object(vm.realm.get(.array)) and vm.hasFastIteration(o)) return newSized(vm, n);
        target = try vm.get(target, vm.wellKnown(.species));
        if (target == .null) target = .undefined;
    }
    if (target == .undefined or target == Value.object(vm.realm.get(.array))) return newSized(vm, n);
    if (!Vm.isConstructor(target)) return vm.throwType("object.constructor[Symbol.species] is not a constructor", .{});
    return (try vm.construct(target, &.{.from(n)}, target)).asObject();
}

fn newSized(vm: *Vm, n: usize) Error!*Object {
    if (n > 4294967295) return vm.throwRange("Invalid array length", .{});
    const o = try vm.newArray(&.{});
    o.length = @intCast(n);
    return o;
}

fn push(vm: *Vm, c: *const Call) Error!Value {
    if (c.this.isObject()) {
        const o = c.this.asObject();
        if (vm.hasFastIteration(o) and o.element_count == o.length and o.extensible and o.length_writable) {
            for (c.args) |v| try o.push(&vm.heap, v);
            return .from(o.length);
        }
    }
    const o = try vm.toObject(c.this);
    const n = try vm.lengthOf(o);
    if (@as(f64, @floatFromInt(n)) + @as(f64, @floatFromInt(c.args.len)) > max_length) return vm.throwType("Pushing elements past the maximum array-like length", .{});
    for (c.args, 0..) |v, i| try put(vm, o, n + i, v);
    try putLength(vm, o, n + c.args.len);
    return .from(n + c.args.len);
}

fn pop(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    if (o.length > 0 and isPlain(vm, o) and o.elements[o.length - 1] != .empty) {
        o.length -= 1;
        o.element_count -= 1;
        return o.elements[o.element_count];
    }
    const n = try vm.lengthOf(o);
    if (n == 0) {
        try putLength(vm, o, 0);
        return .undefined;
    }
    const v = try at(vm, o, n - 1);
    try remove(vm, o, n - 1);
    try putLength(vm, o, n - 1);
    return v;
}

fn isPlain(vm: *Vm, o: *Object) bool {
    return vm.hasFastIteration(o) and o.element_count == o.length and o.extensible and o.length_writable;
}

fn shift(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    if (o.length > 0 and isDense(vm, o)) {
        const v = o.elements[0];
        const items = o.items();
        @memmove(items[0 .. items.len - 1], items[1..]);
        o.element_count -= 1;
        o.length -= 1;
        return v;
    }
    const n = try vm.lengthOf(o);
    if (n == 0) {
        try putLength(vm, o, 0);
        return .undefined;
    }
    const v = try at(vm, o, 0);
    for (1..n) |i| if (try has(vm, o, i)) try put(vm, o, i - 1, try at(vm, o, i)) else try remove(vm, o, i - 1);
    try remove(vm, o, n - 1);
    try putLength(vm, o, n - 1);
    return v;
}

fn unshift(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    const k = c.args.len;
    if (isDense(vm, o)) {
        const n = o.element_count;
        try o.reserveElements(&vm.heap, n + k);
        @memmove(o.elements[k .. n + k], o.elements[0..n]);
        @memcpy(o.elements[0..k], c.args);
        o.element_count = @intCast(n + k);
        o.length = o.element_count;
        return .from(o.length);
    }
    const n = try vm.lengthOf(o);
    if (k > 0) {
        if (@as(f64, @floatFromInt(n)) + @as(f64, @floatFromInt(k)) > max_length) return vm.throwType("Array-like length too large", .{});
        var i = n;
        while (i > 0) {
            i -= 1;
            if (try has(vm, o, i)) try put(vm, o, i + k, try at(vm, o, i)) else try remove(vm, o, i + k);
        }
        for (c.args, 0..) |v, j| try put(vm, o, j, v);
    }
    try putLength(vm, o, n + k);
    return .from(n + k);
}

fn slice(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    const n = try vm.lengthOf(o);
    const start = try vm.relativeIndex(c.arg(0), n, 0);
    const end = try vm.relativeIndex(c.arg(1), n, n);
    const count = end -| start;
    const r = try speciesCreate(vm, o, count);
    if (count > 0 and vm.hasFastIteration(o) and end <= o.element_count and r.class == .array and r.element_count == 0 and vm.hasFastIteration(r)) {
        try r.reserveElements(&vm.heap, count);
        @memcpy(r.elements[0..count], o.elements[start..end]);
        r.element_count = @intCast(count);
        r.length = @intCast(count);
        return .object(r);
    }
    var k: usize = 0;
    var i: usize = start;
    while (i < end) : (i += 1) {
        if (try has(vm, o, i)) try vm.createData(r, try indexKey(vm, k), try at(vm, o, i));
        k += 1;
    }
    try putLength(vm, r, k);
    return .object(r);
}

fn splice(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    const n = try vm.lengthOf(o);
    const start = try vm.relativeIndex(c.arg(0), n, 0);
    const inserted = if (c.args.len > 2) c.args[2..] else &.{};
    const count: usize = if (c.args.len == 0) 0 else if (c.args.len == 1) n - start else @trunc(std.math.clamp(try vm.toInteger(c.arg(1)), 0, @as(f64, @floatFromInt(n - start))));
    if (@as(f64, @floatFromInt(n)) + @as(f64, @floatFromInt(inserted.len)) - @as(f64, @floatFromInt(count)) > max_length) return vm.throwType("Array-like length too large", .{});
    const removed = try speciesCreate(vm, o, count);
    if (isDense(vm, o) and n == o.length and removed.class == .array and removed.element_count == 0 and vm.hasFastIteration(removed)) {
        try removed.reserveElements(&vm.heap, count);
        @memcpy(removed.elements[0..count], o.elements[start..][0..count]);
        removed.element_count = @intCast(count);
        removed.length = @intCast(count);
        const total = n - count + inserted.len;
        try o.reserveElements(&vm.heap, total);
        @memmove(o.elements[start + inserted.len .. total], o.elements[start + count .. n]);
        @memcpy(o.elements[start..][0..inserted.len], inserted);
        o.element_count = @intCast(total);
        o.length = o.element_count;
        return .object(removed);
    }
    for (0..count) |i| if (try has(vm, o, start + i)) try vm.createData(removed, try indexKey(vm, i), try at(vm, o, start + i));
    try putLength(vm, removed, count);
    if (inserted.len < count) {
        var i: usize = start;
        while (i < n - count) : (i += 1) if (try has(vm, o, i + count)) try put(vm, o, i + inserted.len, try at(vm, o, i + count)) else try remove(vm, o, i + inserted.len);
        i = n;
        while (i > n - count + inserted.len) : (i -= 1) try remove(vm, o, i - 1);
    } else if (inserted.len > count) {
        var i: usize = n - count;
        while (i > start) : (i -= 1) if (try has(vm, o, i + count - 1)) try put(vm, o, i + inserted.len - 1, try at(vm, o, i + count - 1)) else try remove(vm, o, i + inserted.len - 1);
    }
    for (inserted, 0..) |v, i| try put(vm, o, start + i, v);
    try putLength(vm, o, n - count + inserted.len);
    return .object(removed);
}

fn concat(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    const r = try speciesCreate(vm, o, 0);
    var n: usize = 0;
    for (0..c.args.len + 1) |k| {
        const e: Value = if (k == 0) .object(o) else c.args[k - 1];
        const spreadable = e.isObject() and blk: {
            const s = try vm.get(e, vm.wellKnown(.isConcatSpreadable));
            break :blk if (s != .undefined) s.truthy() else try objects.isArray(vm, e);
        };
        if (!spreadable) {
            try vm.createData(r, try indexKey(vm, n), e);
            n += 1;
            continue;
        }
        const x = e.asObject();
        const len = try vm.lengthOf(x);
        if (@as(f64, @floatFromInt(n)) + @as(f64, @floatFromInt(len)) > max_length) return vm.throwType("Array-like length too large", .{});
        if (isPlain(vm, x) and isPlain(vm, r) and r.length == n) {
            try r.reserveElements(&vm.heap, n + len);
            @memcpy(r.elements[n .. n + len], x.items());
            r.element_count = @intCast(n + len);
            r.length = r.element_count;
            n += len;
            continue;
        }
        for (0..len) |i| {
            if (try has(vm, x, i)) try vm.createData(r, try indexKey(vm, n), try at(vm, x, i));
            n += 1;
        }
    }
    try putLength(vm, r, n);
    return .object(r);
}

fn join(vm: *Vm, c: *const Call) Error!Value {
    return joinWith(vm, c, false);
}

fn toLocaleString(vm: *Vm, c: *const Call) Error!Value {
    return joinWith(vm, c, true);
}

fn joinWith(vm: *Vm, c: *const Call, locale: bool) Error!Value {
    const o = try receiver(vm, c);
    const n = try lengthFor(vm, o);
    const separator = if (locale or c.arg(0) == .undefined) vm.single_characters[','] else try vm.toString(c.arg(0));
    for (vm.joining.items) |x| if (x == o) return vm.name(.empty);
    try vm.joining.append(vm.gpa, o);
    defer _ = vm.joining.pop();
    var out: @import("../regexp.zig").Output = .{ .vm = vm };
    defer out.deinit();
    const between = try separator.slice(&vm.heap);
    for (0..n) |i| {
        if (i > 0) try out.append(between);
        const v = try at(vm, o, i);
        if (v.isNullish()) continue;
        if (v.isInt() and !locale) {
            var digits: [number.max_int_digits]u8 = undefined;
            try out.append(.{ .narrow = number.formatInt(&digits, v.asInt()) });
            continue;
        }
        const s = try vm.toString(if (locale) try vm.invoke(v, try vm.keyFrom("toLocaleString"), &.{}) else v);
        try out.append(try s.slice(&vm.heap));
    }
    std.mem.doNotOptimizeAway(separator);
    return out.finish();
}

fn toStringMethod(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    const f = try vm.get(.object(o), vm.name(.join));
    if (Vm.isCallable(f)) return try vm.call(f, .object(o), &.{});
    return try vm.call(try vm.get(.object(vm.realm.get(.object_prototype)), vm.name(.toString)), .object(o), &.{});
}

fn reverse(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    if (isDense(vm, o)) {
        std.mem.reverse(Value, o.items());
        return .object(o);
    }
    const n = try vm.lengthOf(o);
    for (0..n / 2) |i| {
        const j = n - 1 - i;
        const a_exists = try has(vm, o, i);
        const a = if (a_exists) try at(vm, o, i) else Value.undefined;
        const b_exists = try has(vm, o, j);
        const b = if (b_exists) try at(vm, o, j) else Value.undefined;
        if (b_exists) try put(vm, o, i, b) else if (a_exists) try remove(vm, o, i);
        if (a_exists) try put(vm, o, j, a) else if (b_exists) try remove(vm, o, j);
    }
    return .object(o);
}

fn receiver(vm: *Vm, c: *const Call) Error!*Object {
    if (c.native().magic & 0x100 != 0) {
        _ = try typed_array.viewOf(vm, c.this);
        return c.this.asObject();
    }
    return try vm.toObject(c.this);
}

fn lengthFor(vm: *Vm, o: *Object) Error!usize {
    return if (o.class == .typed_array) typed_array.lengthOf(o) else try vm.lengthOf(o);
}

fn includes(vm: *Vm, c: *const Call) Error!Value {
    const o = try receiver(vm, c);
    const n = try lengthFor(vm, o);
    if (n == 0) return .false;
    var i: usize = try vm.relativeIndex(c.arg(1), @intCast(n), 0);
    while (i < n) : (i += 1) if ((try at(vm, o, i)).sameValueZero(c.arg(0))) return .true;
    return .false;
}

fn indexOf(vm: *Vm, c: *const Call) Error!Value {
    const o = try receiver(vm, c);
    const n = try lengthFor(vm, o);
    if (n == 0) return .int(-1);
    var i: usize = try vm.relativeIndex(c.arg(1), @intCast(n), 0);
    const x = c.arg(0);
    while (i < n) : (i += 1) {
        if (i < o.element_count and o.class == .array) {
            if (o.elements[i] != .empty and o.elements[i].strictEquals(x)) return .from(i);
            if (o.elements[i] != .empty) continue;
        }
        if (try has(vm, o, i) and (try at(vm, o, i)).strictEquals(x)) return .from(i);
    }
    return .int(-1);
}

fn lastIndexOf(vm: *Vm, c: *const Call) Error!Value {
    const o = try receiver(vm, c);
    const n = try lengthFor(vm, o);
    if (n == 0) return .int(-1);
    var start: f64 = @floatFromInt(n - 1);
    if (c.args.len > 1) {
        const r = try vm.toInteger(c.arg(1));
        start = if (r >= 0) @min(r, start) else start + 1 + r;
    }
    if (start < 0) return .int(-1);
    var i: usize = @trunc(start);
    while (true) : (i -= 1) {
        if (try has(vm, o, i) and (try at(vm, o, i)).strictEquals(c.arg(0))) return .from(i);
        if (i == 0) return .int(-1);
    }
}

fn atMethod(vm: *Vm, c: *const Call) Error!Value {
    const o = try receiver(vm, c);
    const n: f64 = @floatFromInt(try lengthFor(vm, o));
    const r = try vm.toInteger(c.arg(0));
    const i = if (r < 0) n + r else r;
    if (i < 0 or i >= n) return .undefined;
    return at(vm, o, @trunc(i));
}

fn fill(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    const n = try vm.lengthOf(o);
    const start = try vm.relativeIndex(c.arg(1), n, 0);
    const end = try vm.relativeIndex(c.arg(2), n, n);
    if (start == 0 and end == n and n == o.length and n < 1 << 26 and vm.hasFastIteration(o) and o.extensible) {
        try o.reserveElements(&vm.heap, n);
        @memset(o.elements[0..n], c.arg(0));
        o.element_count = @intCast(n);
        return .object(o);
    }
    var i: usize = start;
    while (i < end) : (i += 1) try put(vm, o, i, c.arg(0));
    return .object(o);
}

fn copyWithin(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    const n = try vm.lengthOf(o);
    const to = try vm.relativeIndex(c.arg(0), n, 0);
    const start = try vm.relativeIndex(c.arg(1), n, 0);
    const end = try vm.relativeIndex(c.arg(2), n, n);
    const count = @min(end -| start, n - to);
    const backward = start < to and to < start + count;
    for (0..count) |k| {
        const i = if (backward) count - 1 - k else k;
        if (try has(vm, o, start + i)) try put(vm, o, to + i, try at(vm, o, start + i)) else try remove(vm, o, to + i);
    }
    return .object(o);
}

const Visit = enum(u32) { for_each, map, filter, some, every, find, find_index, find_last, find_last_index };

fn visit(vm: *Vm, c: *const Call) Error!Value {
    const o = try receiver(vm, c);
    const kind: Visit = @fromBackingInt(@intCast(c.native().magic & 0xFF));
    const n = try lengthFor(vm, o);
    const f = c.arg(0);
    if (!Vm.isCallable(f)) {
        const text = if (f.isObject()) try vm.gpa.dupe(u8, "#<Object>") else if (f.isSymbol()) try vm.gpa.dupe(u8, "Symbol()") else try vm.utf8(vm.gpa, f);
        defer vm.gpa.free(text);
        return vm.throwType("{s} is not a function", .{text});
    }
    const this = c.arg(1);
    const result: ?*Object = switch (kind) {
        .map => try speciesCreate(vm, o, n),
        .filter => try speciesCreate(vm, o, 0),
        else => null,
    };
    const finds = @backingInt(kind) >= @backingInt(Visit.find);
    const backward = kind == .find_last or kind == .find_last_index;
    var kept: usize = 0;
    for (0..n) |k| {
        const i = if (backward) n - 1 - k else k;
        if (!finds and !(i < o.element_count and o.elements[i] != .empty) and !try has(vm, o, i)) continue;
        const v = try at(vm, o, i);
        const r = try vm.call(f, this, &.{ v, .from(i), .object(o) });
        switch (kind) {
            .for_each => {},
            .map => try vm.createData(result.?, try indexKey(vm, i), r),
            .filter => if (r.truthy()) {
                try vm.createData(result.?, try indexKey(vm, kept), v);
                kept += 1;
            },
            .some => if (r.truthy()) return .true,
            .every => if (!r.truthy()) return .false,
            .find, .find_last => if (r.truthy()) return v,
            .find_index, .find_last_index => if (r.truthy()) return .from(i),
        }
    }
    return switch (kind) {
        .for_each, .find, .find_last => .undefined,
        .map, .filter => .object(result.?),
        .some => .false,
        .every => .true,
        .find_index, .find_last_index => .int(-1),
    };
}

fn reduce(vm: *Vm, c: *const Call) Error!Value {
    const o = try receiver(vm, c);
    const right = c.native().magic & 1 == 1;
    const n = try lengthFor(vm, o);
    if (!Vm.isCallable(c.arg(0))) return vm.throwType("callback is not a function", .{});
    var accumulator: ?Value = if (c.args.len > 1) c.args[1] else null;
    for (0..n) |k| {
        const i = if (right) n - 1 - k else k;
        if (!try has(vm, o, i)) continue;
        const v = try at(vm, o, i);
        accumulator = if (accumulator) |a| try vm.call(c.arg(0), .undefined, &.{ a, v, .from(i), .object(o) }) else v;
    }
    return accumulator orelse vm.throwType("Reduce of empty array with no initial value", .{});
}

fn flattenInto(vm: *Vm, target: *Object, source: *Object, depth: f64, map: Value, this: Value, next: *usize) Error!void {
    try vm.checkNative();
    const n = try vm.lengthOf(source);
    for (0..n) |i| {
        if (!try has(vm, source, i)) continue;
        var v = try at(vm, source, i);
        if (map != .undefined) v = try vm.call(map, this, &.{ v, .from(i), .object(source) });
        if (depth > 0 and try objects.isArray(vm, v)) {
            try flattenInto(vm, target, v.asObject(), depth - 1, .undefined, .undefined, next);
        } else {
            try vm.createData(target, try indexKey(vm, next.*), v);
            next.* += 1;
        }
    }
}

fn flat(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    _ = try vm.lengthOf(o);
    const depth = if (c.arg(0) == .undefined) 1 else try vm.toInteger(c.arg(0));
    const r = try speciesCreate(vm, o, 0);
    var n: usize = 0;
    try flattenInto(vm, r, o, depth, .undefined, .undefined, &n);
    return .object(r);
}

fn flatMap(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    _ = try vm.lengthOf(o);
    if (!Vm.isCallable(c.arg(0))) return vm.throwType("flatMap mapper function is not callable", .{});
    const r = try speciesCreate(vm, o, 0);
    var n: usize = 0;
    try flattenInto(vm, r, o, 1, c.arg(0), c.arg(1), &n);
    return .object(r);
}

const Sorter = struct {
    vm: *Vm,
    compare: Value,
    failure: ?Error = null,

    fn before(s: *Sorter, a: Value, b: Value) Error!bool {
        if (b == .undefined) return true;
        if (a == .undefined) return false;
        const vm = s.vm;
        if (s.compare != .undefined) {
            const r = try vm.call(s.compare, .undefined, &.{ a, b });
            const d = if (r.isInt()) @as(f64, @floatFromInt(r.asInt())) else try vm.toNumber(r);
            return !(d > 0);
        }
        if (a.isInt() and b.isInt() and a.asInt() >= 0 and b.asInt() >= 0 and a.asInt() < 10 and b.asInt() < 10) return a.asInt() <= b.asInt();
        const x = try (try vm.toString(a)).slice(&vm.heap);
        const y = try (try vm.toString(b)).slice(&vm.heap);
        return x.order(y) != .gt;
    }
};

pub fn sortValues(vm: *Vm, items: []Value, compare: Value) Error!void {
    var s: Sorter = .{ .vm = vm, .compare = compare };
    if (compare == .undefined and items.len > 1) {
        const strings = for (items) |v| {
            if (!v.isString() and v != .undefined) break false;
        } else true;
        if (!strings) {
            const pairs = try vm.gpa.alloc(Value, items.len * 2);
            defer vm.gpa.free(pairs);
            const texts = try vm.newArray(&.{});
            for (items) |v| try texts.push(&vm.heap, if (v == .undefined) v else .string(try vm.toString(v)));
            const order = try vm.gpa.alloc(u32, items.len);
            defer vm.gpa.free(order);
            for (order, 0..) |*x, i| {
                x.* = @intCast(i);
                if (texts.elements[i].isString()) _ = try texts.elements[i].asString().slice(&vm.heap);
            }
            std.mem.sort(u32, order, texts, struct {
                fn less(t: *Object, x: u32, y: u32) bool {
                    const a = t.elements[x];
                    const b = t.elements[y];
                    if (a == .undefined) return false;
                    if (b == .undefined) return true;
                    return a.asString().flat().order(b.asString().flat()) == .lt;
                }
            }.less);
            for (order, 0..) |x, i| pairs[i] = items[x];
            @memcpy(items, pairs[0..items.len]);
            return;
        }
    }
    const scratch = try vm.newArray(items);
    try mergeSort(&s, items, scratch.items());
    std.mem.doNotOptimizeAway(scratch);
}

fn mergeSort(s: *Sorter, items: []Value, scratch: []Value) Error!void {
    if (items.len <= 8) {
        for (1..@max(1, items.len)) |i| {
            const v = items[i];
            var j = i;
            while (j > 0 and !try s.before(items[j - 1], v)) : (j -= 1) items[j] = items[j - 1];
            items[j] = v;
        }
        return;
    }
    const middle = items.len / 2;
    try mergeSort(s, items[0..middle], scratch[0..middle]);
    try mergeSort(s, items[middle..], scratch[middle..]);
    if (try s.before(items[middle - 1], items[middle])) return;
    @memcpy(scratch, items);
    var i: usize = 0;
    var j = middle;
    for (items) |*out| {
        if (i < middle and (j == items.len or try s.before(scratch[i], scratch[j]))) {
            out.* = scratch[i];
            i += 1;
        } else {
            out.* = scratch[j];
            j += 1;
        }
    }
}

fn sort(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0) != .undefined and !Vm.isCallable(c.arg(0))) return vm.throwType("The comparison function must be either a function or undefined", .{});
    const o = try vm.toObject(c.this);
    const n = try vm.lengthOf(o);
    const list = try vm.newArray(&.{});
    for (0..n) |i| if (try has(vm, o, i)) try list.push(&vm.heap, try at(vm, o, i));
    try sortValues(vm, list.items(), c.arg(0));
    if (isDense(vm, o) and o.length == list.length) {
        @memcpy(o.items(), list.items());
        return .object(o);
    }
    for (list.items(), 0..) |v, i| try put(vm, o, i, v);
    var i: usize = list.length;
    while (i < n) : (i += 1) {
        try vm.poll();
        if (try vm.hasOwn(o, try indexKey(vm, i))) try remove(vm, o, i);
    }
    return .object(o);
}

fn copy(vm: *Vm, o: *Object, n: usize) Error!*Object {
    if (n > 4294967295) return vm.throwRange("Invalid array length", .{});
    const r = try vm.newArray(&.{});
    try r.reserveElements(&vm.heap, @min(n, 1 << 20));
    for (0..n) |i| try r.push(&vm.heap, try at(vm, o, i));
    return r;
}

fn toSorted(vm: *Vm, c: *const Call) Error!Value {
    if (c.arg(0) != .undefined and !Vm.isCallable(c.arg(0))) return vm.throwType("The comparison function must be either a function or undefined", .{});
    const o = try vm.toObject(c.this);
    const r = try copy(vm, o, try vm.lengthOf(o));
    try sortValues(vm, r.items(), c.arg(0));
    return .object(r);
}

fn toReversed(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    const n = try vm.lengthOf(o);
    if (n > 4294967295) return vm.throwRange("Invalid array length", .{});
    const r = try vm.newArray(&.{});
    for (0..n) |i| try r.push(&vm.heap, try at(vm, o, n - 1 - i));
    return .object(r);
}

fn toSpliced(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    const n = try vm.lengthOf(o);
    const start = try vm.relativeIndex(c.arg(0), n, 0);
    const count: usize = if (c.args.len == 0) 0 else if (c.args.len == 1) n - start else @trunc(std.math.clamp(try vm.toInteger(c.arg(1)), 0, @as(f64, @floatFromInt(n - start))));
    const inserted = if (c.args.len > 2) c.args[2..] else &.{};
    const total = n - count + inserted.len;
    if (@as(f64, @floatFromInt(total)) > max_length) return vm.throwType("Array-like length too large", .{});
    if (total > 4294967295) return vm.throwRange("Invalid array length", .{});
    const r = try vm.newArray(&.{});
    for (0..start) |i| try r.push(&vm.heap, try at(vm, o, i));
    for (inserted) |v| try r.push(&vm.heap, v);
    for (start + count..n) |i| try r.push(&vm.heap, try at(vm, o, i));
    return .object(r);
}

fn with(vm: *Vm, c: *const Call) Error!Value {
    const o = try vm.toObject(c.this);
    const n = try vm.lengthOf(o);
    const relative = try vm.toInteger(c.arg(0));
    const i = if (relative < 0) @as(f64, @floatFromInt(n)) + relative else relative;
    if (i < 0 or i >= @as(f64, @floatFromInt(n))) return vm.throwRange("Invalid index : {d}", .{relative});
    if (n > 4294967295) return vm.throwRange("Invalid array length", .{});
    const r = try vm.newArray(&.{});
    for (0..n) |k| try r.push(&vm.heap, if (@as(f64, @floatFromInt(k)) == i) c.arg(1) else try at(vm, o, k));
    return .object(r);
}

fn iterator(vm: *Vm, c: *const Call) Error!Value {
    const o = try receiver(vm, c);
    const it = try vm.heap.create(collections.Iterator);
    it.* = .{ .target = o, .kind = @fromBackingInt(@intCast(c.native().magic & 3)) };
    return .object(try vm.newCellObject(vm.realm.get(.array_iterator_prototype), .array_iterator, it));
}

fn iteratorNext(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject() or c.this.asObject().class != .array_iterator) return vm.throwType("next method called on incompatible receiver", .{});
    const it = c.this.asObject().cell(collections.Iterator);
    const o = it.target orelse return try vm.iterResult(.undefined, true);
    if (o.class == .typed_array) _ = try typed_array.viewOf(vm, .object(o));
    const i: usize = @intCast(it.sequence);
    if (i >= try lengthFor(vm, o)) {
        it.target = null;
        return try vm.iterResult(.undefined, true);
    }
    it.sequence += 1;
    if (it.kind == .keys) return try vm.iterResult(.from(i), false);
    const v = try at(vm, o, i);
    return try vm.iterResult(if (it.kind == .values) v else .object(try vm.newArray(&.{ .from(i), v })), false);
}

pub fn installShared(vm: *Vm, p: *Object) Error!void {
    const flag: u32 = if (p == vm.realm.get(.typed_array_prototype)) 0x100 else 0;
    const list = [_]struct { []const u8, @import("../function.zig").NativeFn, u32, u32 }{
        .{ "forEach", visit, 1, @backingInt(Visit.for_each) },              .{ "some", visit, 1, @backingInt(Visit.some) },
        .{ "every", visit, 1, @backingInt(Visit.every) },                   .{ "find", visit, 1, @backingInt(Visit.find) },
        .{ "findIndex", visit, 1, @backingInt(Visit.find_index) },          .{ "findLast", visit, 1, @backingInt(Visit.find_last) },
        .{ "findLastIndex", visit, 1, @backingInt(Visit.find_last_index) }, .{ "reduce", reduce, 1, 0 },
        .{ "reduceRight", reduce, 1, 1 },                                   .{ "includes", includes, 1, 0 },
        .{ "indexOf", indexOf, 1, 0 },                                      .{ "lastIndexOf", lastIndexOf, 1, 0 },
        .{ "at", atMethod, 1, 0 },                                          .{ "join", join, 1, 0 },
        .{ "keys", iterator, 0, 0 },                                        .{ "values", iterator, 0, 1 },
        .{ "entries", iterator, 0, 2 },                                     .{ "toLocaleString", toLocaleString, 0, 0 },
    };
    for (list) |m| {
        const key = try vm.keyFrom(m[0]);
        const f = try vm.newNative(key, m[1], .{ .length = m[2], .magic = m[3] | flag });
        try vm.define(p, key, .object(f), .method);
        if (std.mem.eql(u8, m[0], "values")) {
            try vm.define(p, vm.wellKnown(.iterator), .object(f), .method);
            if (flag == 0) vm.realm.set(.array_values, f);
        }
    }
    if (flag != 0) try vm.define(p, vm.name(.toString), try vm.get(.object(vm.realm.get(.array_prototype)), vm.name(.toString)), .method);
}

pub fn install(vm: *Vm) Error!void {
    const p = vm.realm.get(.array_prototype);
    const f = try helpers.constructor(vm, "Array", constructor, 1, p);
    vm.realm.set(.array, f);
    try helpers.speciesGetter(vm, f);
    try helpers.methods(vm, f, &.{ .{ "isArray", isArray, 1 }, .{ "of", of, 0 }, .{ "from", from, 1 }, .{ "fromAsync", fromAsync, 1 } });
    try helpers.methods(vm, p, &.{
        .{ "push", push, 1 },           .{ "pop", pop, 0 },       .{ "shift", shift, 0 },           .{ "unshift", unshift, 1 },
        .{ "slice", slice, 2 },         .{ "splice", splice, 2 }, .{ "concat", concat, 1 },         .{ "toString", toStringMethod, 0 },
        .{ "reverse", reverse, 0 },     .{ "fill", fill, 1 },     .{ "copyWithin", copyWithin, 2 }, .{ "flat", flat, 0 },
        .{ "flatMap", flatMap, 1 },     .{ "sort", sort, 1 },     .{ "toSorted", toSorted, 1 },     .{ "toReversed", toReversed, 0 },
        .{ "toSpliced", toSpliced, 2 }, .{ "with", with, 2 },
    });
    try installShared(vm, p);
    inline for (.{ .{ "map", Visit.map }, .{ "filter", Visit.filter } }) |m| {
        const key = try vm.keyFrom(m[0]);
        try vm.define(p, key, .object(try vm.newNative(key, visit, .{ .length = 1, .magic = @backingInt(m[1]) })), .method);
    }
    const blocked = try vm.newObjectWith(null, .object);
    for ([_][]const u8{ "at", "copyWithin", "entries", "fill", "find", "findIndex", "findLast", "findLastIndex", "flat", "flatMap", "includes", "keys", "toReversed", "toSorted", "toSpliced", "values" }) |name| try vm.createData(blocked, try vm.keyFrom(name), .true);
    try vm.define(p, vm.wellKnown(.unscopables), .object(blocked), .read_only);
    const ip = vm.realm.get(.array_iterator_prototype);
    const next = try vm.newNative(vm.name(.next), iteratorNext, .{});
    vm.realm.set(.array_iterator_next, next);
    try vm.define(ip, vm.name(.next), .object(next), .method);
    try helpers.tag(vm, ip, "Array Iterator");
}
