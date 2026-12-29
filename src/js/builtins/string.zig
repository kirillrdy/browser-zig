const std = @import("std");
const Vm = @import("../Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("../value.zig").Value;
const string = @import("../string.zig");
const String = string.String;
const Object = @import("../object.zig").Object;
const number = @import("../number.zig");
const unicode = @import("../unicode.zig");
const regexp = @import("../regexp.zig");
const objects = @import("object.zig");
const helpers = @import("helpers.zig");

fn thisString(vm: *Vm, c: *const Call) Error!*String {
    if (c.this.isString()) return c.this.asString();
    if (c.this.isNullish()) return vm.throwType("String.prototype method called on null or undefined", .{});
    return try vm.toString(c.this);
}

fn constructor(vm: *Vm, c: *const Call) Error!Value {
    const s: Value = if (c.args.len == 0) vm.name(.empty) else if (!c.isConstruct() and c.args[0].isSymbol()) try objects.symbolText(vm, c.args[0].asSymbol()) else .string(try vm.toString(c.args[0]));
    if (!c.isConstruct()) return s;
    const o = try vm.newObjectWith(try vm.prototypeFor(c.new_target, .string_prototype), .string);
    o.data = .{ .value = s };
    return .object(o);
}

fn valueOf(vm: *Vm, c: *const Call) Error!Value {
    if (c.this.isString()) return c.this;
    if (c.this.isObject() and c.this.asObject().class == .string) return c.this.asObject().data.value;
    return vm.throwType("String.prototype.valueOf requires that 'this' be a String", .{});
}

fn fromCharCode(vm: *Vm, c: *const Call) Error!Value {
    if (c.args.len == 1) {
        const x: u16 = @truncate(try vm.toUint32(c.args[0]));
        return try vm.newStringSlice(.{ .wide = &.{x} });
    }
    const out = try vm.gpa.alloc(u16, c.args.len);
    defer vm.gpa.free(out);
    for (c.args, out) |a, *o| o.* = @truncate(try vm.toUint32(a));
    return .string(try .fromUtf16(&vm.heap, out));
}

fn fromCodePoint(vm: *Vm, c: *const Call) Error!Value {
    var out: std.ArrayList(u16) = .empty;
    defer out.deinit(vm.gpa);
    for (c.args) |a| {
        const d = try vm.toNumber(a);
        if (d != @trunc(d) or d < 0 or d > 0x10FFFF or d != d) return vm.throwRange("Invalid code point {d}", .{d});
        const x: u32 = @trunc(d);
        if (x < 0x10000) try out.append(vm.gpa, @intCast(x)) else {
            try out.append(vm.gpa, @intCast(0xD800 + ((x - 0x10000) >> 10)));
            try out.append(vm.gpa, @intCast(0xDC00 + ((x - 0x10000) & 0x3FF)));
        }
    }
    return .string(try .fromUtf16(&vm.heap, out.items));
}

fn raw(vm: *Vm, c: *const Call) Error!Value {
    const cooked = try vm.toObject(c.arg(0));
    const strings = try vm.toObject(try vm.get(.object(cooked), vm.name(.raw)));
    const n = try vm.lengthOf(strings);
    var s = vm.name(.empty).asString();
    for (0..n) |i| {
        s = try vm.concat(s, try vm.toString(try vm.get(.object(strings), .int(@intCast(i)))));
        if (i + 1 < n and i + 1 < c.args.len) s = try vm.concat(s, try vm.toString(c.args[i + 1]));
    }
    return .string(s);
}

fn charAt(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const i = try vm.toInteger(c.arg(0));
    if (i < 0 or i >= @as(f64, @floatFromInt(s.len))) return vm.name(.empty);
    return try vm.characterAt(s, @trunc(i));
}

fn charCodeAt(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const a = c.arg(0);
    if (a.isInt() and a.asInt() >= 0 and a.asInt() < s.len) return .int((try s.slice(&vm.heap)).at(@intCast(a.asInt())));
    const i = try vm.toInteger(a);
    if (i < 0 or i >= @as(f64, @floatFromInt(s.len))) return .number(std.math.nan(f64));
    return .int((try s.slice(&vm.heap)).at(@trunc(i)));
}

fn codePointAt(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const i = try vm.toInteger(c.arg(0));
    if (i < 0 or i >= @as(f64, @floatFromInt(s.len))) return .undefined;
    return .int((try s.slice(&vm.heap)).codePointAt(@trunc(i))[0]);
}

fn at(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const n: f64 = @floatFromInt(s.len);
    const r = try vm.toInteger(c.arg(0));
    const i = if (r < 0) n + r else r;
    if (i < 0 or i >= n) return .undefined;
    return try vm.characterAt(s, @trunc(i));
}

fn position(vm: *Vm, v: Value, len: usize, default: usize) Error!usize {
    if (v == .undefined) return default;
    return @trunc(std.math.clamp(try vm.toInteger(v), 0, @as(f64, @floatFromInt(len))));
}

fn indexOf(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const needle = try vm.toString(c.arg(0));
    const start = try position(vm, c.arg(1), s.len, 0);
    return if ((try s.slice(&vm.heap)).find(try needle.slice(&vm.heap), start)) |i| .from(i) else .int(-1);
}

fn lastIndexOf(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const needle = try vm.toString(c.arg(0));
    const d = try vm.toNumber(c.arg(1));
    const start: usize = if (d != d) s.len else @trunc(std.math.clamp(d, 0, @as(f64, @floatFromInt(s.len))));
    return if ((try s.slice(&vm.heap)).findLast(try needle.slice(&vm.heap), start)) |i| .from(i) else .int(-1);
}

fn plainNeedle(vm: *Vm, v: Value) Error!*String {
    if (try regexp.isRegExp(vm, v)) return vm.throwType("First argument must not be a regular expression", .{});
    return try vm.toString(v);
}

fn includes(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const needle = try plainNeedle(vm, c.arg(0));
    const start = try position(vm, c.arg(1), s.len, 0);
    return .boolean((try s.slice(&vm.heap)).find(try needle.slice(&vm.heap), start) != null);
}

fn startsWith(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const needle = try plainNeedle(vm, c.arg(0));
    const start = try position(vm, c.arg(1), s.len, 0);
    if (start + needle.len > s.len) return .false;
    return .boolean((try s.slice(&vm.heap)).sub(start, start + needle.len).eql(try needle.slice(&vm.heap)));
}

fn endsWith(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const needle = try plainNeedle(vm, c.arg(0));
    const end = try position(vm, c.arg(1), s.len, s.len);
    if (needle.len > end) return .false;
    return .boolean((try s.slice(&vm.heap)).sub(end - needle.len, end).eql(try needle.slice(&vm.heap)));
}

fn piece(vm: *Vm, s: *String, from: usize, to: usize) Error!Value {
    if (from >= to) return vm.name(.empty);
    if (from == 0 and to == s.len) return .string(s);
    return try vm.newStringSlice((try s.slice(&vm.heap)).sub(from, to));
}

fn slice(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const from = try vm.relativeIndex(c.arg(0), s.len, 0);
    const to = try vm.relativeIndex(c.arg(1), s.len, s.len);
    return piece(vm, s, from, to);
}

fn substring(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const a = try position(vm, c.arg(0), s.len, 0);
    const b = try position(vm, c.arg(1), s.len, s.len);
    return piece(vm, s, @min(a, b), @max(a, b));
}

fn substr(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const from = try vm.relativeIndex(c.arg(0), s.len, 0);
    const n: f64 = if (c.arg(1) == .undefined) @floatFromInt(s.len) else try vm.toInteger(c.arg(1));
    const count: usize = @trunc(std.math.clamp(n, 0, @as(f64, @floatFromInt(s.len - from))));
    return piece(vm, s, from, from + count);
}

fn convertCase(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const upper = c.native().magic == 1;
    const text = try s.slice(&vm.heap);
    if (text == .narrow) {
        const t = text.narrow;
        var changes = false;
        const ascii = for (t) |x| {
            if (x >= 0x80) break false;
            changes = changes or (if (upper) std.ascii.isLower(x) else std.ascii.isUpper(x));
        } else true;
        if (ascii) {
            if (!changes) return .string(s);
            const out = try vm.gpa.alloc(u8, t.len);
            defer vm.gpa.free(out);
            for (t, out) |x, *o| o.* = if (upper) std.ascii.toUpper(x) else std.ascii.toLower(x);
            return .string(try .fromLatin1(&vm.heap, out));
        }
    }
    var out = try unicode.convertCase(vm.gpa, text, upper);
    defer out.deinit(vm.gpa);
    return .string(try .fromUtf16(&vm.heap, out.items));
}

fn trim(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const m = c.native().magic;
    const t = number.trim(try s.slice(&vm.heap), m & 1 != 0, m & 2 != 0);
    if (t.len() == s.len) return .string(s);
    return try vm.newStringSlice(t);
}

fn pad(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const wanted = try vm.toLength(c.arg(0));
    if (wanted <= s.len) return .string(s);
    const filler = if (c.arg(1) == .undefined) vm.single_characters[' '] else try vm.toString(c.arg(1));
    if (filler.len == 0) return .string(s);
    if (wanted > String.max_length) return vm.throwRange("Invalid string length", .{});
    var out: regexp.Output = .{ .vm = vm };
    defer out.deinit();
    const f = try filler.slice(&vm.heap);
    var left = wanted - s.len;
    while (left > 0) {
        const n = @min(left, f.len());
        try out.append(f.sub(0, n));
        left -= n;
    }
    const fill = (try out.finish()).asString();
    return .string(if (c.native().magic == 0) try vm.concat(fill, s) else try vm.concat(s, fill));
}

fn repeat(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const n = try vm.toInteger(c.arg(0));
    if (n < 0 or std.math.isInf(n)) return vm.throwRange("Invalid count value: {d}", .{n});
    if (n == 0 or s.len == 0) return vm.name(.empty);
    if (n * @as(f64, @floatFromInt(s.len)) > String.max_length) return vm.throwRange("Invalid string length", .{});
    var out: regexp.Output = .{ .vm = vm };
    defer out.deinit();
    const t = try s.slice(&vm.heap);
    for (0..@trunc(n)) |_| try out.append(t);
    return out.finish();
}

fn concat(vm: *Vm, c: *const Call) Error!Value {
    var s = try thisString(vm, c);
    for (c.args) |a| s = try vm.concat(s, try vm.toString(a));
    return .string(s);
}

fn delegated(vm: *Vm, c: *const Call, which: Vm.WellKnown) Error!?Value {
    if (c.this.isNullish()) return vm.throwType("String.prototype method called on null or undefined", .{});
    const v = c.arg(0);
    if (!v.isObject()) return null;
    const f = try vm.getMethod(v, vm.wellKnown(which)) orelse return null;
    var args: [2]Value = .{ c.this, c.arg(1) };
    return try vm.call(f, v, args[0..@min(2, @max(1, c.args.len))]);
}

fn split(vm: *Vm, c: *const Call) Error!Value {
    if (try delegated(vm, c, .split)) |r| return r;
    const s = try thisString(vm, c);
    const limit = if (c.arg(1) == .undefined) std.math.maxInt(u32) else try vm.toUint32(c.arg(1));
    const separator = try vm.toString(c.arg(0));
    const list = try vm.newArray(&.{});
    if (limit == 0) return .object(list);
    if (c.arg(0) == .undefined) {
        try list.push(&vm.heap, .string(s));
        return .object(list);
    }
    const text = try s.slice(&vm.heap);
    const by = try separator.slice(&vm.heap);
    if (by.len() == 0) {
        for (0..@min(text.len(), limit)) |i| try list.push(&vm.heap, try vm.characterAt(s, i));
        return .object(list);
    }
    var from: usize = 0;
    while (text.find(by, from)) |i| {
        try list.push(&vm.heap, try vm.newStringSlice(text.sub(from, i)));
        if (list.length == limit) return .object(list);
        from = i + by.len();
    }
    try list.push(&vm.heap, if (from == 0) .string(s) else try vm.newStringSlice(text.sub(from, text.len())));
    return .object(list);
}

fn replace(vm: *Vm, c: *const Call) Error!Value {
    const all = c.native().magic == 1;
    if (c.this.isNullish()) return vm.throwType("String.prototype.replace called on null or undefined", .{});
    if (all and try regexp.isRegExp(vm, c.arg(0))) {
        const flags = try vm.get(c.arg(0), vm.name(.flags));
        if (flags.isNullish()) return vm.throwType("flags is null or undefined", .{});
        if ((try (try vm.toString(flags)).slice(&vm.heap)).find(.{ .narrow = "g" }, 0) == null) return vm.throwType("replaceAll must be called with a global RegExp", .{});
    }
    if (try delegated(vm, c, .replace)) |r| return r;
    const s = try thisString(vm, c);
    const needle = try vm.toString(c.arg(0));
    var replacement = c.arg(1);
    const functional = Vm.isCallable(replacement);
    if (!functional) replacement = .string(try vm.toString(replacement));
    const text = try s.slice(&vm.heap);
    const find = try needle.slice(&vm.heap);
    var out: regexp.Output = .{ .vm = vm };
    defer out.deinit();
    var from: usize = 0;
    var search: usize = 0;
    var any = false;
    while (text.find(find, search)) |i| {
        any = true;
        try out.append(text.sub(from, i));
        if (functional) {
            const r = try vm.toString(try vm.call(replacement, .undefined, &.{ .string(needle), .from(i), .string(s) }));
            try out.append(try r.slice(&vm.heap));
        } else try regexp.substitute(vm, &out, try replacement.asString().slice(&vm.heap), .{ .text = text, .from = i, .to = i + find.len(), .captures = &.{} });
        from = i + find.len();
        search = @max(from, i + 1);
        if (!all or search > text.len()) break;
    }
    if (!any) return .string(s);
    try out.append(text.sub(from, text.len()));
    return out.finish();
}

fn match(vm: *Vm, c: *const Call) Error!Value {
    const which: Vm.WellKnown = switch (c.native().magic) {
        0 => .match,
        1 => .matchAll,
        else => .search,
    };
    if (which == .matchAll and !c.this.isNullish() and try regexp.isRegExp(vm, c.arg(0))) {
        const flags = try vm.get(c.arg(0), vm.name(.flags));
        if (flags.isNullish()) return vm.throwType("flags is null or undefined", .{});
        if ((try (try vm.toString(flags)).slice(&vm.heap)).find(.{ .narrow = "g" }, 0) == null) return vm.throwType("String.prototype.matchAll called with a non-global RegExp argument", .{});
    }
    if (try delegated(vm, c, which)) |r| return r;
    const s = try thisString(vm, c);
    const source = if (c.arg(0) == .undefined) vm.name(.empty).asString() else try vm.toString(c.arg(0));
    _ = try source.slice(&vm.heap);
    const rx = try regexp.create(vm, source, if (which == .matchAll) vm.single_characters['g'] else vm.name(.empty).asString());
    return try vm.invoke(.object(rx), vm.wellKnown(which), &.{.string(s)});
}

fn normalize(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    var form: unicode.Form = .NFC;
    if (c.arg(0) != .undefined) {
        const text = try vm.utf8(vm.gpa, c.arg(0));
        defer vm.gpa.free(text);
        form = std.meta.stringToEnum(unicode.Form, text) orelse return vm.throwRange("The normalization form should be one of NFC, NFD, NFKC, NFKD.", .{});
    }
    var out = try unicode.normalize(vm.gpa, try s.slice(&vm.heap), form);
    defer out.deinit(vm.gpa);
    return .string(try .fromUtf16(&vm.heap, out.items));
}

fn collationKey(c: u21) struct { u32, u32 } {
    const lower = unicode.simpleLower(c);
    const group: u32 = if (c >= '0' and c <= '9') 1 else if (lower != c or unicode.simpleUpper(c) != c or c > 0x7F) 2 else 0;
    return .{ group << 24 | lower, @intFromBool(lower != c) };
}

fn compareLocale(vm: *Vm, a: String.Slice, b: String.Slice, numeric: bool, base_only: bool) Error!std.math.Order {
    var x = try unicode.normalize(vm.gpa, a, .NFD);
    defer x.deinit(vm.gpa);
    var y = try unicode.normalize(vm.gpa, b, .NFD);
    defer y.deinit(vm.gpa);
    var accent: std.math.Order = .eq;
    var case: std.math.Order = .eq;
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        const marks_a = skipMarks(x.items, &i);
        const marks_b = skipMarks(y.items, &j);
        if (accent == .eq) accent = std.mem.order(u16, marks_a, marks_b);
        if (i == x.items.len or j == y.items.len) break;
        const p = x.items[i];
        const q = y.items[j];
        if (numeric and p >= '0' and p <= '9' and q >= '0' and q <= '9') {
            const m = digits(x.items, &i);
            const n = digits(y.items, &j);
            if (m.len != n.len) return std.math.order(m.len, n.len);
            const o = std.mem.order(u16, m, n);
            if (o != .eq) return o;
            continue;
        }
        const k = collationKey(p);
        const l = collationKey(q);
        if (k[0] != l[0]) return std.math.order(k[0], l[0]);
        if (case == .eq) case = std.math.order(k[1], l[1]);
        i += 1;
        j += 1;
    }
    if (i < x.items.len) return .gt;
    if (j < y.items.len) return .lt;
    if (base_only) return .eq;
    return if (accent != .eq) accent else case;
}

fn skipMarks(text: []const u16, i: *usize) []const u16 {
    const start = i.*;
    while (i.* < text.len and text[i.*] >= 0x300 and text[i.*] < 0x370) i.* += 1;
    return text[start..i.*];
}

fn digits(text: []const u16, i: *usize) []const u16 {
    while (i.* + 1 < text.len and text[i.*] == '0' and text[i.* + 1] >= '0' and text[i.* + 1] <= '9') i.* += 1;
    const start = i.*;
    while (i.* < text.len and text[i.*] >= '0' and text[i.*] <= '9') i.* += 1;
    return text[start..i.*];
}

fn localeCompare(vm: *Vm, c: *const Call) Error!Value {
    return compareWith(vm, try thisString(vm, c), try vm.toString(c.arg(0)), c.arg(2));
}

/// Compares like `Intl.Collator` with the given options.
pub fn compareWith(vm: *Vm, a: *String, b: *String, options: Value) Error!Value {
    var numeric = false;
    var base_only = false;
    if (options.isObject()) {
        numeric = (try vm.getNamed(options, "numeric")).truthy();
        const sensitivity = try vm.getNamed(options, "sensitivity");
        if (sensitivity.isString()) base_only = sensitivity.asString().flat().eql(.{ .narrow = "base" });
    }
    return .int(switch (try compareLocale(vm, try a.slice(&vm.heap), try b.slice(&vm.heap), numeric, base_only)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    });
}

fn loneSurrogate(text: String.Slice, i: usize) bool {
    const x = text.at(i);
    if (x < 0xD800 or x >= 0xE000) return false;
    if (x < 0xDC00) return !(i + 1 < text.len() and text.at(i + 1) >= 0xDC00 and text.at(i + 1) < 0xE000);
    return !(i > 0 and text.at(i - 1) >= 0xD800 and text.at(i - 1) < 0xDC00);
}

fn isWellFormed(vm: *Vm, c: *const Call) Error!Value {
    const text = try (try thisString(vm, c)).slice(&vm.heap);
    for (0..text.len()) |i| if (loneSurrogate(text, i)) return .false;
    return .true;
}

fn toWellFormed(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const text = try s.slice(&vm.heap);
    if (text == .narrow) return .string(s);
    const out = try vm.gpa.dupe(u16, text.wide);
    defer vm.gpa.free(out);
    for (out, 0..) |*o, i| if (loneSurrogate(text, i)) {
        o.* = 0xFFFD;
    };
    return .string(try .fromUtf16(&vm.heap, out));
}

const tags = [_]struct { []const u8, []const u8, []const u8 }{
    .{ "anchor", "a", "name" }, .{ "big", "big", "" },             .{ "blink", "blink", "" },       .{ "bold", "b", "" },
    .{ "fixed", "tt", "" },     .{ "fontcolor", "font", "color" }, .{ "fontsize", "font", "size" }, .{ "italics", "i", "" },
    .{ "link", "a", "href" },   .{ "small", "small", "" },         .{ "strike", "strike", "" },     .{ "sub", "sub", "" },
    .{ "sup", "sup", "" },
};

fn html(vm: *Vm, c: *const Call) Error!Value {
    const t = tags[c.native().magic];
    const s = try thisString(vm, c);
    var out: regexp.Output = .{ .vm = vm };
    defer out.deinit();
    try out.append(.{ .narrow = "<" });
    try out.append(.{ .narrow = t[1] });
    if (t[2].len > 0) {
        const value = try (try vm.toString(c.arg(0))).slice(&vm.heap);
        try out.append(.{ .narrow = " " });
        try out.append(.{ .narrow = t[2] });
        try out.append(.{ .narrow = "=\"" });
        for (0..value.len()) |i| try out.append(if (value.at(i) == '"') .{ .narrow = "&quot;" } else value.sub(i, i + 1));
        try out.append(.{ .narrow = "\"" });
    }
    try out.append(.{ .narrow = ">" });
    try out.append(try s.slice(&vm.heap));
    try out.append(.{ .narrow = "</" });
    try out.append(.{ .narrow = t[1] });
    try out.append(.{ .narrow = ">" });
    return out.finish();
}

fn iterator(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisString(vm, c);
    const it = try vm.heap.create(regexp.StringIterator);
    it.* = .{ .text = s };
    return .object(try vm.newCellObject(vm.realm.get(.string_iterator_prototype), .string_iterator, it));
}

fn iteratorNext(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject() or c.this.asObject().class != .string_iterator) return vm.throwType("next method called on incompatible receiver", .{});
    const it = c.this.asObject().cell(regexp.StringIterator);
    const text = try it.text.slice(&vm.heap);
    if (it.index >= text.len()) return try vm.iterResult(.undefined, true);
    const n = text.codePointAt(it.index)[1];
    it.index += n;
    return try vm.iterResult(try vm.newStringSlice(text.sub(it.index - n, it.index)), false);
}

pub fn install(vm: *Vm) Error!void {
    const p = vm.realm.get(.string_prototype);
    const f = try helpers.constructor(vm, "String", constructor, 1, p);
    try helpers.methods(vm, f, &.{ .{ "fromCharCode", fromCharCode, 1 }, .{ "fromCodePoint", fromCodePoint, 1 }, .{ "raw", raw, 1 } });
    try helpers.methods(vm, p, &.{
        .{ "toString", valueOf, 0 },            .{ "valueOf", valueOf, 0 },           .{ "charAt", charAt, 1 },
        .{ "charCodeAt", charCodeAt, 1 },       .{ "codePointAt", codePointAt, 1 },   .{ "at", at, 1 },
        .{ "indexOf", indexOf, 1 },             .{ "lastIndexOf", lastIndexOf, 1 },   .{ "includes", includes, 1 },
        .{ "startsWith", startsWith, 1 },       .{ "endsWith", endsWith, 1 },         .{ "slice", slice, 2 },
        .{ "substring", substring, 2 },         .{ "substr", substr, 2 },             .{ "repeat", repeat, 1 },
        .{ "concat", concat, 1 },               .{ "split", split, 2 },               .{ "normalize", normalize, 0 },
        .{ "localeCompare", localeCompare, 1 }, .{ "isWellFormed", isWellFormed, 0 }, .{ "toWellFormed", toWellFormed, 0 },
        .{ "@@iterator", iterator, 0 },
    });
    const magic = [_]struct { []const u8, @import("../function.zig").NativeFn, u32, u32 }{
        .{ "toUpperCase", convertCase, 0, 1 },       .{ "toLowerCase", convertCase, 0, 0 }, .{ "toLocaleUpperCase", convertCase, 0, 1 },
        .{ "toLocaleLowerCase", convertCase, 0, 0 }, .{ "trim", trim, 0, 3 },               .{ "trimStart", trim, 0, 1 },
        .{ "trimEnd", trim, 0, 2 },                  .{ "padStart", pad, 1, 0 },            .{ "padEnd", pad, 1, 1 },
        .{ "replace", replace, 2, 0 },               .{ "replaceAll", replace, 2, 1 },      .{ "match", match, 1, 0 },
        .{ "matchAll", match, 1, 1 },                .{ "search", match, 1, 2 },
    };
    for (magic) |m| {
        const key = try vm.keyFrom(m[0]);
        const n = try vm.newNative(key, m[1], .{ .length = m[2], .magic = m[3] });
        try vm.define(p, key, .object(n), .method);
        if (std.mem.eql(u8, m[0], "trimStart")) try vm.define(p, try vm.keyFrom("trimLeft"), .object(n), .method);
        if (std.mem.eql(u8, m[0], "trimEnd")) try vm.define(p, try vm.keyFrom("trimRight"), .object(n), .method);
    }
    for (tags, 0..) |t, i| {
        const key = try vm.keyFrom(t[0]);
        try vm.define(p, key, .object(try vm.newNative(key, html, .{ .length = @intFromBool(t[2].len > 0), .magic = @intCast(i) })), .method);
    }
    const ip = vm.realm.get(.string_iterator_prototype);
    try helpers.methods(vm, ip, &.{.{ "next", iteratorNext, 0 }});
    try helpers.tag(vm, ip, "String Iterator");
}
