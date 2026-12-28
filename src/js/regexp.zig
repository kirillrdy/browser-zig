const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = @import("../Arena.zig");
const Heap = @import("Heap.zig");
const Vm = @import("Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("value.zig").Value;
const string = @import("string.zig");
const String = string.String;
const object = @import("object.zig");
const Object = object.Object;
const Realm = @import("Realm.zig");
const Pattern = @import("Pattern.zig");
const helpers = @import("builtins/helpers.zig");

pub const Program = struct {
    arena: Arena.State,
    pattern: Pattern,

    pub fn finalize(p: *Program, gpa: Allocator) void {
        p.arena.promote(gpa).deinit();
    }
};

pub const RegExp = struct {
    source: *String,
    flags: *String,
    program: *Program,

    pub fn trace(r: *RegExp, h: *Heap) void {
        h.markCell(r.source);
        h.markCell(r.flags);
        h.markCell(r.program);
    }
};

pub const StringIterator = struct {
    matcher: Value = .undefined,
    text: *String,
    index: u32 = 0,
    global: bool = false,
    unicode: bool = false,
    done: bool = false,

    pub fn trace(i: *StringIterator, h: *Heap) void {
        h.mark(i.matcher);
        h.markCell(i.text);
    }
};

pub const Cache = std.AutoHashMapUnmanaged([2]*String, *Program);

fn compile(vm: *Vm, source: *String, flags: *String) Error!*Program {
    const key: [2]*String = .{ source, flags };
    if (vm.regexp_cache.get(key)) |p| return p;
    const parsed = Pattern.Flags.parse(flags.flat()) orelse {
        const text = try flags.toUtf8(&vm.heap, vm.gpa);
        defer vm.gpa.free(text);
        return vm.throwError(.syntax_error, "Invalid flags supplied to RegExp constructor '{s}'", .{text});
    };
    var arena: Arena = .init(vm.gpa);
    errdefer arena.deinit();
    var scratch: Arena = .init(vm.gpa);
    defer scratch.deinit();
    var diagnostics: Pattern.Diagnostics = .{};
    const pattern = Pattern.compile(arena.allocator(), scratch.allocator(), source.flat(), parsed, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPattern => {
            const text = try source.toUtf8(&vm.heap, vm.gpa);
            defer vm.gpa.free(text);
            return vm.throwError(.syntax_error, "Invalid regular expression: /{s}/: {s}", .{ text, diagnostics.message });
        },
    };
    const p = try vm.heap.create(Program);
    p.* = .{ .arena = arena.state, .pattern = pattern };
    if (vm.regexp_cache.count() > 2000) vm.regexp_cache.clearRetainingCapacity();
    try vm.regexp_cache.put(vm.gpa, key, p);
    return p;
}

fn initialize(vm: *Vm, prototype: *Object, source: *String, flags: *String) Error!*Object {
    const s = try vm.atoms.intern(&vm.heap, source);
    const f = try vm.atoms.intern(&vm.heap, flags);
    const program = try compile(vm, s, f);
    const r = try vm.heap.create(RegExp);
    r.* = .{ .source = s, .flags = f, .program = program };
    const o = try vm.newCellObject(prototype, .regexp, r);
    try o.addProperty(&vm.heap, vm.name(.lastIndex), .int(0), .{ .writable = true });
    return o;
}

pub fn create(vm: *Vm, source: *String, flags: *String) Error!*Object {
    return initialize(vm, vm.realm.get(.regexp_prototype), source, flags);
}

pub fn isRegExp(vm: *Vm, v: Value) Error!bool {
    if (!v.isObject()) return false;
    const m = try vm.get(v, vm.wellKnown(.match));
    if (m != .undefined) return m.truthy();
    return v.asObject().class == .regexp;
}

fn constructor(vm: *Vm, c: *const Call) Error!Value {
    const pattern = c.arg(0);
    const flags = c.arg(1);
    const like = try isRegExp(vm, pattern);
    if (!c.isConstruct() and like and flags == .undefined) {
        const own = try vm.get(pattern, vm.name(.constructor));
        if (own == Value.object(c.callee)) return pattern;
    }
    var source: Value = pattern;
    var own_flags: Value = flags;
    if (pattern.isObject() and pattern.asObject().class == .regexp) {
        const r = pattern.asObject().cell(RegExp);
        source = .string(r.source);
        if (flags == .undefined) own_flags = .string(r.flags);
    } else if (like) {
        source = try vm.get(pattern, vm.name(.source));
        if (flags == .undefined) own_flags = try vm.get(pattern, vm.name(.flags));
    }
    const p = try vm.prototypeFor(if (c.isConstruct()) c.new_target else .object(c.callee), .regexp_prototype);
    const s = if (source == .undefined) vm.name(.empty).asString() else try vm.toString(source);
    const f = if (own_flags == .undefined) vm.name(.empty).asString() else try vm.toString(own_flags);
    _ = try s.slice(&vm.heap);
    _ = try f.slice(&vm.heap);
    return .object(try initialize(vm, p, s, f));
}

fn thisRegExp(vm: *Vm, v: Value) Error!*Object {
    if (!v.isObject() or v.asObject().class != .regexp) return vm.throwType("Receiver is not a RegExp", .{});
    return v.asObject();
}

fn compileMethod(vm: *Vm, c: *const Call) Error!Value {
    const o = try thisRegExp(vm, c.this);
    const n = (try constructor(vm, &.{ .this = .undefined, .args = c.args, .new_target = .object(vm.realm.get(.regexp)), .callee = vm.realm.get(.regexp) })).asObject();
    o.data = n.data;
    try vm.put(o, vm.name(.lastIndex), .int(0));
    return c.this;
}

pub fn matchRaw(vm: *Vm, o: *Object, text: String.Slice, start: usize, sticky: bool) Error!?[]const u32 {
    return o.cell(RegExp).program.pattern.exec(vm.gpa, &vm.regexp_scratch, text, start, sticky) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Terminated => error.Terminated,
        error.TooComplex => vm.throwRange("Regular expression too complex", .{}),
    };
}

pub fn builtinExec(vm: *Vm, o: *Object, s: *String) Error!?*Object {
    const captures = try matchFrom(vm, o, s) orelse return null;
    return try resultObject(vm, o.cell(RegExp).program, s, captures);
}

fn matchFrom(vm: *Vm, o: *Object, s: *String) Error!?[]const u32 {
    const flags = o.cell(RegExp).program.pattern.flags;
    const slot = &o.inline_slots[0];
    var last: u53 = if (slot.isInt() and slot.asInt() >= 0) @intCast(slot.asInt()) else try vm.toLength(slot.*);
    const text = try s.slice(&vm.heap);
    const uses = flags.global or flags.sticky;
    if (!uses) last = 0;
    if (last > text.len()) {
        if (uses) try vm.put(o, vm.name(.lastIndex), .int(0));
        return null;
    }
    const captures = try matchRaw(vm, o, text, last, flags.sticky) orelse {
        if (uses) try vm.put(o, vm.name(.lastIndex), .int(0));
        return null;
    };
    if (uses) try vm.put(o, vm.name(.lastIndex), .from(captures[1]));
    return captures;
}

fn captureValue(vm: *Vm, text: String.Slice, captures: []const u32, i: usize) Error!Value {
    if (captures[i * 2] == Pattern.none or captures[i * 2 + 1] == Pattern.none) return .undefined;
    return try vm.newStringSlice(text.sub(captures[i * 2], captures[i * 2 + 1]));
}

fn groupsObject(vm: *Vm, p: *const Program, values: []const Value) Error!Value {
    if (p.pattern.names.len == 0) return .undefined;
    const o = try vm.newObjectWith(null, .object);
    for (p.pattern.names) |n| {
        const key: Value = .string(try vm.atoms.internSlice(&vm.heap, .{ .wide = n.text }));
        if (values[n.index] == .undefined and o.shape.find(key) != null) continue;
        try vm.createData(o, key, values[n.index]);
    }
    return .object(o);
}

fn resultObject(vm: *Vm, p: *const Program, s: *String, captures: []const u32) Error!*Object {
    const text = try s.slice(&vm.heap);
    const n = p.pattern.group_count;
    const o = try vm.newArray(&.{});
    try o.reserveElements(&vm.heap, n);
    for (0..n) |i| try o.push(&vm.heap, try captureValue(vm, text, captures, i));
    try o.addProperty(&vm.heap, vm.name(.index), .from(captures[0]), .data);
    try o.addProperty(&vm.heap, vm.name(.input), .string(s), .data);
    try o.addProperty(&vm.heap, vm.name(.groups), try groupsObject(vm, p, o.items()), .data);
    if (p.pattern.flags.has_indices) {
        const list = try vm.newArray(&.{});
        for (0..n) |i| try list.push(&vm.heap, if (captures[i * 2] == Pattern.none or captures[i * 2 + 1] == Pattern.none) .undefined else .object(try vm.newArray(&.{ .from(captures[i * 2]), .from(captures[i * 2 + 1]) })));
        try list.addProperty(&vm.heap, vm.name(.groups), try groupsObject(vm, p, list.items()), .data);
        try o.addProperty(&vm.heap, vm.name(.indices), .object(list), .data);
    }
    return o;
}

pub fn isPristine(vm: *Vm, v: Value) bool {
    if (!v.isObject()) return false;
    const o = v.asObject();
    const r = vm.realm;
    const p = r.get(.regexp_prototype);
    if (o.class != .regexp or o.shape.prototype != p or o.shape.slot_count != 1 or !o.inline_slots[0].isInt()) return false;
    if (!o.shape.entries()[0].flags.writable) return false;
    if (r.regexp_epoch == vm.heap.prototype_epoch) return true;
    if (p.shape != r.regexp_shape) return false;
    const e = p.shape.find(vm.name(.exec)) orelse return false;
    if (p.slot(e.slot).* != r.regexp_exec) return false;
    r.regexp_epoch = vm.heap.prototype_epoch;
    return true;
}

pub fn execute(vm: *Vm, v: Value, s: *String) Error!?*Object {
    if (!isPristine(vm, v)) {
        const f = try vm.get(v, vm.name(.exec));
        if (Vm.isCallable(f)) {
            const r = try vm.call(f, v, &.{.string(s)});
            if (r == .null) return null;
            if (!r.isObject()) return vm.throwType("object null is not a function", .{});
            return r.asObject();
        }
    }
    return builtinExec(vm, try thisRegExp(vm, v), s);
}

fn execMethod(vm: *Vm, c: *const Call) Error!Value {
    const o = try thisRegExp(vm, c.this);
    return if (try builtinExec(vm, o, try vm.toString(c.arg(0)))) |r| .object(r) else .null;
}

fn testMethod(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject()) return vm.throwType("RegExp.prototype.test called on incompatible receiver", .{});
    const s = try vm.toString(c.arg(0));
    if (isPristine(vm, c.this)) return .boolean(try matchFrom(vm, c.this.asObject(), s) != null);
    return .boolean(try execute(vm, c.this, s) != null);
}

fn toStringMethod(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject()) return vm.throwType("RegExp.prototype.toString requires that 'this' be an Object", .{});
    const slash = vm.single_characters['/'];
    const s = try vm.concat(slash, try vm.toString(try vm.get(c.this, vm.name(.source))));
    const t = try vm.concat(s, slash);
    return .string(try vm.concat(t, try vm.toString(try vm.get(c.this, vm.name(.flags)))));
}

fn sourceGetter(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject()) return vm.throwType("RegExp.prototype.source getter called on non-object", .{});
    if (c.this.asObject().class != .regexp) {
        if (c.this.asObject() == vm.realm.get(.regexp_prototype)) return try vm.newString("(?:)");
        return vm.throwType("RegExp.prototype.source getter called on non-RegExp object", .{});
    }
    const text = c.this.asObject().cell(RegExp).source.flat();
    if (text.len() == 0) return try vm.newString("(?:)");
    var out: std.ArrayList(u16) = .empty;
    defer out.deinit(vm.gpa);
    var in_class = false;
    var i: usize = 0;
    while (i < text.len()) : (i += 1) {
        const x = text.at(i);
        switch (x) {
            '\\' => if (i + 1 < text.len()) {
                try out.append(vm.gpa, x);
                i += 1;
                if (escapedLine(text.at(i))) |e| try out.appendSlice(vm.gpa, e[1..]) else try out.append(vm.gpa, text.at(i));
                continue;
            },
            '[' => in_class = true,
            ']' => in_class = false,
            '/' => if (!in_class) try out.append(vm.gpa, '\\'),
            else => if (escapedLine(x)) |e| {
                try out.appendSlice(vm.gpa, e);
                continue;
            },
        }
        try out.append(vm.gpa, x);
    }
    return .string(try .fromUtf16(&vm.heap, out.items));
}

fn escapedLine(c: u16) ?[]const u16 {
    return switch (c) {
        '\n' => &.{ '\\', 'n' },
        '\r' => &.{ '\\', 'r' },
        0x2028 => &.{ '\\', 'u', '2', '0', '2', '8' },
        0x2029 => &.{ '\\', 'u', '2', '0', '2', '9' },
        else => null,
    };
}

const flag_names = [_]struct { Vm.Name, u8, []const u8 }{
    .{ .hasIndices, 'd', "has_indices" },   .{ .global, 'g', "global" },  .{ .ignoreCase, 'i', "ignore_case" },
    .{ .multiline, 'm', "multiline" },      .{ .dotAll, 's', "dot_all" }, .{ .unicode, 'u', "unicode" },
    .{ .unicodeSets, 'v', "unicode_sets" }, .{ .sticky, 'y', "sticky" },
};

fn flagGetter(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject()) return vm.throwType("RegExp flag getter called on non-object", .{});
    const o = c.this.asObject();
    if (o.class != .regexp) {
        if (o == vm.realm.get(.regexp_prototype)) return .undefined;
        return vm.throwType("RegExp flag getter called on non-RegExp object", .{});
    }
    const f = o.cell(RegExp).program.pattern.flags;
    inline for (flag_names, 0..) |n, i| if (c.native().magic == i) return .boolean(@field(f, n[2]));
    unreachable;
}

fn flagsGetter(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject()) return vm.throwType("RegExp.prototype.flags getter called on non-object", .{});
    var buffer: [8]u8 = undefined;
    var n: usize = 0;
    for (flag_names) |f| if ((try vm.get(c.this, vm.name(f[0]))).truthy()) {
        buffer[n] = f[1];
        n += 1;
    };
    return .string(try vm.internLatin1(buffer[0..n]));
}

fn advance(text: String.Slice, i: usize, unicode: bool) usize {
    if (!unicode or i >= text.len()) return i + 1;
    return i + text.codePointAt(i)[1];
}

fn hasFlag(s: *String, c: u16) Error!bool {
    const text = s.flat();
    for (0..text.len()) |i| if (text.at(i) == c) return true;
    return false;
}

fn flagsOf(vm: *Vm, rx: Value) Error!*String {
    if (isPristine(vm, rx)) return rx.asObject().cell(RegExp).flags;
    const f = try vm.toString(try vm.get(rx, vm.name(.flags)));
    _ = try f.slice(&vm.heap);
    return f;
}

fn matchMethod(vm: *Vm, c: *const Call) Error!Value {
    const rx = c.this;
    if (!rx.isObject()) return vm.throwType("RegExp.prototype.@@match called on non-object", .{});
    const s = try vm.toString(c.arg(0));
    const flags = try flagsOf(vm, rx);
    if (!try hasFlag(flags, 'g')) return if (try execute(vm, rx, s)) |r| .object(r) else .null;
    const unicode = try hasFlag(flags, 'u') or try hasFlag(flags, 'v');
    try vm.setProperty(rx, vm.name(.lastIndex), .int(0), true);
    const list = try vm.newArray(&.{});
    if (isPristine(vm, rx)) {
        const text = try s.slice(&vm.heap);
        const sticky = try hasFlag(flags, 'y');
        var at: usize = 0;
        while (at <= text.len()) {
            const m = try matchRaw(vm, rx.asObject(), text, at, sticky) orelse break;
            const from = m[0];
            const to = m[1];
            try list.push(&vm.heap, try vm.newStringSlice(text.sub(from, to)));
            at = if (to == from) advance(text, to, unicode) else to;
        }
        return if (list.length == 0) .null else .object(list);
    }
    while (try execute(vm, rx, s)) |r| {
        const m = try vm.toString(try vm.get(.object(r), .int(0)));
        try list.push(&vm.heap, .string(m));
        if (m.len == 0) try advanceLast(vm, rx, s, unicode);
    }
    return if (list.length == 0) .null else .object(list);
}

fn advanceLast(vm: *Vm, rx: Value, s: *String, unicode: bool) Error!void {
    const last = try vm.toLength(try vm.get(rx, vm.name(.lastIndex)));
    try vm.setProperty(rx, vm.name(.lastIndex), .from(advance(try s.slice(&vm.heap), last, unicode)), true);
}

fn matchAllMethod(vm: *Vm, c: *const Call) Error!Value {
    const rx = c.this;
    if (!rx.isObject()) return vm.throwType("RegExp.prototype.@@matchAll called on non-object", .{});
    const s = try vm.toString(c.arg(0));
    const species = try helpers.speciesConstructor(vm, rx, .object(vm.realm.get(.regexp)));
    const flags = try flagsOf(vm, rx);
    const matcher = try vm.construct(species, &.{ rx, .string(flags) }, species);
    try vm.setProperty(matcher, vm.name(.lastIndex), .from(try vm.toLength(try vm.get(rx, vm.name(.lastIndex)))), true);
    const it = try vm.heap.create(StringIterator);
    it.* = .{ .matcher = matcher, .text = s, .global = try hasFlag(flags, 'g'), .unicode = try hasFlag(flags, 'u') or try hasFlag(flags, 'v') };
    return .object(try vm.newCellObject(vm.realm.get(.regexp_iterator_prototype), .regexp_iterator, it));
}

fn matchAllNext(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject() or c.this.asObject().class != .regexp_iterator) return vm.throwType("next method called on incompatible receiver", .{});
    const it = c.this.asObject().cell(StringIterator);
    if (it.done) return try vm.iterResult(.undefined, true);
    const r = try execute(vm, it.matcher, it.text) orelse {
        it.done = true;
        return try vm.iterResult(.undefined, true);
    };
    if (!it.global) it.done = true else if ((try vm.toString(try vm.get(.object(r), .int(0)))).len == 0) try advanceLast(vm, it.matcher, it.text, it.unicode);
    return try vm.iterResult(.object(r), false);
}

fn searchMethod(vm: *Vm, c: *const Call) Error!Value {
    const rx = c.this;
    if (!rx.isObject()) return vm.throwType("RegExp.prototype.@@search called on non-object", .{});
    const s = try vm.toString(c.arg(0));
    const previous = try vm.get(rx, vm.name(.lastIndex));
    if (!previous.sameValue(.int(0))) try vm.setProperty(rx, vm.name(.lastIndex), .int(0), true);
    const r = try execute(vm, rx, s);
    const now = try vm.get(rx, vm.name(.lastIndex));
    if (!now.sameValue(previous)) try vm.setProperty(rx, vm.name(.lastIndex), previous, true);
    return if (r) |o| vm.get(.object(o), vm.name(.index)) else .int(-1);
}

fn splitMethod(vm: *Vm, c: *const Call) Error!Value {
    const rx = c.this;
    if (!rx.isObject()) return vm.throwType("RegExp.prototype.@@split called on non-object", .{});
    const s = try vm.toString(c.arg(0));
    const text = try s.slice(&vm.heap);
    const list = try vm.newArray(&.{});
    if (isPristine(vm, rx)) {
        const flags = rx.asObject().cell(RegExp).program.pattern.flags;
        const limit = if (c.arg(1) == .undefined) std.math.maxInt(u32) else try vm.toUint32(c.arg(1));
        if (limit == 0) return .object(list);
        if (text.len() == 0) {
            if (try matchRaw(vm, rx.asObject(), text, 0, true) == null) try list.push(&vm.heap, .string(s));
            return .object(list);
        }
        var from: usize = 0;
        var at: usize = 0;
        while (at < text.len()) {
            const m = try matchRaw(vm, rx.asObject(), text, at, flags.sticky) orelse {
                if (!flags.sticky) break;
                at = advance(text, at, flags.full());
                continue;
            };
            if (m[0] >= text.len()) break;
            if (m[1] == from or m[1] == m[0] and m[0] == from) {
                at = advance(text, @max(at, m[0]), flags.full());
                continue;
            }
            try list.push(&vm.heap, try vm.newStringSlice(text.sub(from, m[0])));
            if (list.length == limit) return .object(list);
            from = m[1];
            const end = m[1];
            const empty = m[1] == m[0];
            for (1..m.len / 2) |i| {
                try list.push(&vm.heap, try captureValue(vm, text, m, i));
                if (list.length == limit) return .object(list);
            }
            at = if (empty) advance(text, end, flags.full()) else end;
        }
        try list.push(&vm.heap, try vm.newStringSlice(text.sub(from, text.len())));
        return .object(list);
    }
    const species = try helpers.speciesConstructor(vm, rx, .object(vm.realm.get(.regexp)));
    var flags = try flagsOf(vm, rx);
    const unicode = try hasFlag(flags, 'u') or try hasFlag(flags, 'v');
    if (!try hasFlag(flags, 'y')) flags = try vm.concat(flags, vm.single_characters['y']);
    const splitter = try vm.construct(species, &.{ rx, .string(flags) }, species);
    const limit = if (c.arg(1) == .undefined) std.math.maxInt(u32) else try vm.toUint32(c.arg(1));
    if (limit == 0) return .object(list);
    if (text.len() == 0) {
        if (try execute(vm, splitter, s) == null) try list.push(&vm.heap, .string(s));
        return .object(list);
    }
    var from: usize = 0;
    var at: usize = 0;
    while (at < text.len()) {
        try vm.setProperty(splitter, vm.name(.lastIndex), .from(at), true);
        const r = try execute(vm, splitter, s) orelse {
            at = advance(text, at, unicode);
            continue;
        };
        const end = @min(try vm.toLength(try vm.get(splitter, vm.name(.lastIndex))), text.len());
        if (end == from) {
            at = advance(text, at, unicode);
            continue;
        }
        try list.push(&vm.heap, try vm.newStringSlice(text.sub(from, at)));
        if (list.length == limit) return .object(list);
        from = end;
        const n = try vm.lengthOf(r);
        for (1..@max(1, n)) |i| {
            try list.push(&vm.heap, try vm.get(.object(r), .int(@intCast(i))));
            if (list.length == limit) return .object(list);
        }
        at = from;
    }
    try list.push(&vm.heap, try vm.newStringSlice(text.sub(from, text.len())));
    return .object(list);
}

pub const Output = struct {
    vm: *Vm,
    narrow: std.ArrayList(u8) = .empty,
    wide: std.ArrayList(u16) = .empty,
    is_wide: bool = false,

    pub fn deinit(o: *Output) void {
        o.narrow.deinit(o.vm.gpa);
        o.wide.deinit(o.vm.gpa);
    }

    pub fn append(o: *Output, text: String.Slice) Error!void {
        const gpa = o.vm.gpa;
        switch (text) {
            .narrow => |t| if (o.is_wide) {
                try o.wide.ensureUnusedCapacity(gpa, t.len);
                for (t) |c| o.wide.appendAssumeCapacity(c);
            } else try o.narrow.appendSlice(gpa, t),
            .wide => |t| {
                if (!o.is_wide) {
                    o.is_wide = true;
                    try o.wide.ensureUnusedCapacity(gpa, o.narrow.items.len + t.len);
                    for (o.narrow.items) |c| o.wide.appendAssumeCapacity(c);
                }
                try o.wide.appendSlice(gpa, t);
            },
        }
    }

    pub fn finish(o: *Output) Error!Value {
        const n = if (o.is_wide) o.wide.items.len else o.narrow.items.len;
        if (n > String.max_length) return o.vm.throwRange("Invalid string length", .{});
        return if (o.is_wide) .string(try .fromUtf16(&o.vm.heap, o.wide.items)) else .string(try .fromLatin1(&o.vm.heap, o.narrow.items));
    }
};

pub const Substitution = struct {
    text: String.Slice,
    from: usize,
    to: usize,
    captures: []const Value,
    groups: Value = .undefined,
};

pub fn substitute(vm: *Vm, out: *Output, template: String.Slice, m: Substitution) Error!void {
    var start: usize = 0;
    var i: usize = 0;
    const n = template.len();
    while (i < n) {
        if (template.at(i) != '$' or i + 1 >= n) {
            i += 1;
            continue;
        }
        const c = template.at(i + 1);
        var end = i + 2;
        const piece: ?String.Slice = switch (c) {
            '$' => template.sub(i, i + 1),
            '&' => m.text.sub(m.from, m.to),
            '`' => m.text.sub(0, m.from),
            '\'' => m.text.sub(@min(m.to, m.text.len()), m.text.len()),
            '0'...'9' => blk: {
                var k: usize = c - '0';
                if (end < n and template.at(end) >= '0' and template.at(end) <= '9') {
                    const two = k * 10 + (template.at(end) - '0');
                    if (two >= 1 and two <= m.captures.len) {
                        k = two;
                        end += 1;
                    }
                }
                if (k == 0 or k > m.captures.len) break :blk null;
                const v = m.captures[k - 1];
                break :blk if (v == .undefined) .{ .narrow = "" } else try (try vm.toString(v)).slice(&vm.heap);
            },
            '<' => blk: {
                if (m.groups == .undefined) break :blk null;
                var close = end;
                while (close < n and template.at(close) != '>') close += 1;
                if (close == n) break :blk null;
                const key = try vm.toKey(try vm.newStringSlice(template.sub(end, close)));
                end = close + 1;
                const v = try vm.get(m.groups, key);
                break :blk if (v == .undefined) .{ .narrow = "" } else try (try vm.toString(v)).slice(&vm.heap);
            },
            else => null,
        };
        if (piece) |p| {
            try out.append(template.sub(start, i));
            try out.append(p);
            start = end;
            i = end;
        } else i += 1;
    }
    try out.append(template.sub(start, n));
}

fn hasDollar(text: String.Slice) bool {
    return switch (text) {
        .narrow => |t| std.mem.findScalar(u8, t, '$') != null,
        .wide => |t| std.mem.findScalar(u16, t, '$') != null,
    };
}

fn replaceMethod(vm: *Vm, c: *const Call) Error!Value {
    const rx = c.this;
    if (!rx.isObject()) return vm.throwType("RegExp.prototype.@@replace called on non-object", .{});
    const s = try vm.toString(c.arg(0));
    var replacement = c.arg(1);
    const functional = Vm.isCallable(replacement);
    if (!functional) replacement = .string(try vm.toString(replacement));
    const flags = try flagsOf(vm, rx);
    const global = try hasFlag(flags, 'g');
    const unicode = try hasFlag(flags, 'u') or try hasFlag(flags, 'v');
    if (global) try vm.setProperty(rx, vm.name(.lastIndex), .int(0), true);
    const text = try s.slice(&vm.heap);
    var out: Output = .{ .vm = vm };
    defer out.deinit();
    var after: usize = 0;
    if (isPristine(vm, rx)) {
        const o = rx.asObject();
        const program = o.cell(RegExp).program;
        const sticky = program.pattern.flags.sticky;
        const plain = if (functional) false else !hasDollar(try replacement.asString().slice(&vm.heap));
        var at: usize = if (sticky and !global) try vm.toLength(o.inline_slots[0]) else 0;
        var any = false;
        while (at <= text.len()) {
            const m = try matchRaw(vm, o, text, at, sticky) orelse {
                if (sticky and !global) o.inline_slots[0] = .int(0);
                break;
            };
            any = true;
            const from = m[0];
            const to = m[1];
            try out.append(text.sub(after, from));
            if (plain) {
                try out.append(replacement.asString().flat());
            } else {
                const captures = try vm.newArray(&.{});
                for (0..m.len / 2) |i| try captures.push(&vm.heap, try captureValue(vm, text, m, i));
                const groups = try groupsObject(vm, program, captures.items());
                if (functional) {
                    try captures.push(&vm.heap, .from(from));
                    try captures.push(&vm.heap, .string(s));
                    if (groups != .undefined) try captures.push(&vm.heap, groups);
                    const r = try vm.toString(try vm.call(replacement, .undefined, captures.items()));
                    try out.append(try r.slice(&vm.heap));
                } else try substitute(vm, &out, replacement.asString().flat(), .{ .text = text, .from = from, .to = to, .captures = captures.items()[1..], .groups = groups });
            }
            after = to;
            if (!global) {
                if (sticky) o.inline_slots[0] = .from(to);
                break;
            }
            at = if (to == from) advance(text, to, unicode) else to;
        }
        if (!any) return .string(s);
        try out.append(text.sub(after, text.len()));
        return out.finish();
    }
    const results = try vm.newArray(&.{});
    while (try execute(vm, rx, s)) |r| {
        try results.push(&vm.heap, .object(r));
        if (!global) break;
        if ((try vm.toString(try vm.get(.object(r), .int(0)))).len == 0) try advanceLast(vm, rx, s, unicode);
    }
    for (0..results.length) |k| {
        const r = results.elements[k];
        const n = @max(1, try vm.lengthOf(r.asObject()));
        const matched = try vm.toString(try vm.get(r, .int(0)));
        const from: usize = @trunc(std.math.clamp(try vm.toInteger(try vm.get(r, vm.name(.index))), 0, @as(f64, @floatFromInt(text.len()))));
        const captures = try vm.newArray(&.{.string(matched)});
        for (1..n) |i| {
            const v = try vm.get(r, .int(@intCast(i)));
            try captures.push(&vm.heap, if (v == .undefined) v else .string(try vm.toString(v)));
        }
        var groups = try vm.get(r, vm.name(.groups));
        var produced: Value = undefined;
        if (functional) {
            try captures.push(&vm.heap, .from(from));
            try captures.push(&vm.heap, .string(s));
            if (groups != .undefined) try captures.push(&vm.heap, groups);
            produced = .string(try vm.toString(try vm.call(replacement, .undefined, captures.items())));
        } else {
            if (groups != .undefined) groups = .object(try vm.toObject(groups));
            var piece: Output = .{ .vm = vm };
            defer piece.deinit();
            try substitute(vm, &piece, try replacement.asString().slice(&vm.heap), .{ .text = text, .from = from, .to = @min(from + matched.len, text.len()), .captures = captures.items()[1..], .groups = groups });
            produced = try piece.finish();
        }
        if (from >= after) {
            try out.append(text.sub(after, from));
            try out.append(try produced.asString().slice(&vm.heap));
            after = @min(from + matched.len, text.len());
        }
    }
    if (after < text.len()) try out.append(text.sub(after, text.len()));
    return out.finish();
}

fn escapeStatic(vm: *Vm, c: *const Call) Error!Value {
    if (!c.arg(0).isString()) return vm.throwType("RegExp.escape requires a string", .{});
    const text = try c.arg(0).asString().slice(&vm.heap);
    var out: std.ArrayList(u16) = .empty;
    defer out.deinit(vm.gpa);
    var buffer: [16]u8 = undefined;
    for (0..text.len()) |i| {
        const x = text.at(i);
        const ascii: u8 = if (x < 0x80) @intCast(x) else 0;
        const piece: []const u8 = if (i == 0 and std.ascii.isAlphanumeric(ascii))
            std.fmt.bufPrint(&buffer, "\\x{x:0>2}", .{x}) catch unreachable
        else if (ascii != 0 and std.mem.findScalar(u8, "^$\\.*+?()[]{}|/", ascii) != null)
            std.fmt.bufPrint(&buffer, "\\{c}", .{ascii}) catch unreachable
        else switch (x) {
            '\t' => "\\t",
            '\n' => "\\n",
            0x0B => "\\v",
            0x0C => "\\f",
            '\r' => "\\r",
            else => if (ascii != 0 and std.mem.findScalar(u8, ",-=<>#&!%:;@~'`\" ", ascii) != null)
                std.fmt.bufPrint(&buffer, "\\x{x:0>2}", .{x}) catch unreachable
            else if (x == 0xA0) "\\xa0" else if (x == 0xFEFF or x == 0x2028 or x == 0x2029 or @import("number.zig").isSpace(x) or x >= 0xD800 and x < 0xE000 and !paired(text, i))
                std.fmt.bufPrint(&buffer, "\\u{x:0>4}", .{x}) catch unreachable
            else {
                try out.append(vm.gpa, x);
                continue;
            },
        };
        for (piece) |b| try out.append(vm.gpa, b);
    }
    return .string(try .fromUtf16(&vm.heap, out.items));
}

fn paired(text: String.Slice, i: usize) bool {
    const c = text.at(i);
    if (c < 0xDC00) return i + 1 < text.len() and text.at(i + 1) >= 0xDC00 and text.at(i + 1) < 0xE000;
    return i > 0 and text.at(i - 1) >= 0xD800 and text.at(i - 1) < 0xDC00;
}

pub fn install(vm: *Vm) Error!void {
    const p = vm.realm.get(.regexp_prototype);
    const f = try helpers.constructor(vm, "RegExp", constructor, 2, p);
    vm.realm.set(.regexp, f);
    try helpers.speciesGetter(vm, f);
    try helpers.methods(vm, f, &.{.{ "escape", escapeStatic, 1 }});
    try helpers.methods(vm, p, &.{
        .{ "exec", execMethod, 1 },       .{ "test", testMethod, 1 },     .{ "toString", toStringMethod, 0 },
        .{ "compile", compileMethod, 2 }, .{ "@@match", matchMethod, 1 }, .{ "@@matchAll", matchAllMethod, 1 },
        .{ "@@search", searchMethod, 1 }, .{ "@@split", splitMethod, 2 }, .{ "@@replace", replaceMethod, 2 },
    });
    try helpers.getter(vm, p, "source", sourceGetter);
    try helpers.getter(vm, p, "flags", flagsGetter);
    for (flag_names, 0..) |n, i| try helpers.accessor(vm, p, @tagName(n[0]), flagGetter, null, @intCast(i));
    const ip = vm.realm.get(.regexp_iterator_prototype);
    try helpers.methods(vm, ip, &.{.{ "next", matchAllNext, 0 }});
    try helpers.tag(vm, ip, "RegExp String Iterator");
    vm.realm.regexp_shape = p.shape;
    vm.realm.regexp_exec = p.slot(p.shape.find(vm.name(.exec)).?.slot).*;
}
