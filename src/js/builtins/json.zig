const std = @import("std");
const Vm = @import("../Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("../value.zig").Value;
const string = @import("../string.zig");
const String = string.String;
const object = @import("../object.zig");
const Object = object.Object;
const number = @import("../number.zig");
const objects = @import("object.zig");
const helpers = @import("helpers.zig");

fn Reader(comptime Unit: type) type {
    return struct {
        vm: *Vm,
        text: []const Unit,
        i: usize = 0,
        keys: [64]?*String = @splat(null),
        depth: usize = 0,
        before: [8]Growth = @splat(.{}),

        const Self = @This();

        /// The shapes that the last object at some depth went through, as the next one is often like it.
        const Growth = struct { count: usize = 0, shapes: [16]*object.Shape = undefined };

        fn slice(text: []const Unit) String.Slice {
            return if (Unit == u8) .{ .narrow = text } else .{ .wide = text };
        }

        /// Reads the key, given that it is what `shape` added.
        fn expect(r: *Self, shape: *const object.Shape) bool {
            const key = shape.entries()[shape.count - 1].key.asString().flat();
            if (key != .narrow) return false;
            const n = key.narrow.len;
            const rest = r.text[r.i..];
            if (rest.len < n + 2 or rest[0] != '"' or rest[n + 1] != '"') return false;
            for (key.narrow, rest[1..][0..n]) |x, y| if (x != y) return false;
            r.i += n + 2;
            return true;
        }

        fn members(r: *Self, o: *Object) Error!void {
            const known = &r.before[(r.depth - 1) % r.before.len];
            var follows = true;
            var n: usize = 0;
            while (true) : (n += 1) {
                r.space();
                const guess: ?*object.Shape = if (follows and n < known.count) known.shapes[n] else null;
                const is_known = guess != null and r.expect(guess.?);
                var is_plain = true;
                const key: Value = if (is_known) .undefined else try r.propertyKey(&is_plain);
                r.space();
                if (r.peek() != ':') return r.fail();
                r.i += 1;
                const v = try r.value();
                if (is_known) {
                    try o.reserveSlots(&r.vm.heap, guess.?.slot_count);
                    o.slot(guess.?.slot_count - 1).* = v;
                    o.shape = guess.?;
                } else {
                    const count = o.shape.count;
                    if (key.isString() and o.shape.find(key) == null) try o.addProperty(&r.vm.heap, key, v, .data) else try r.vm.createData(o, key, v);
                    // What comes after a key that has escapes or is an index is not foreseen.
                    if (follows) known.count = n;
                    follows = follows and is_plain and key.isString() and n < known.shapes.len and !o.shape.dictionary and o.shape.count == count + 1;
                    if (follows) {
                        known.shapes[n] = o.shape;
                        known.count = n + 1;
                    }
                }
                r.space();
                const c = r.peek();
                if (c != ',' and c != '}') return r.fail();
                r.i += 1;
                if (c == '}') return;
            }
        }

        fn fail(r: *Self) Error {
            if (r.i >= r.text.len) return r.vm.throwError(.syntax_error, "Unexpected end of JSON input", .{});
            const s = try r.vm.newStringSlice(slice(r.text[r.i .. r.i + 1]));
            const token = try r.vm.utf8(r.vm.gpa, s);
            defer r.vm.gpa.free(token);
            return r.vm.throwError(.syntax_error, "Unexpected token '{s}' in JSON at position {d}", .{ token, r.i });
        }

        fn peek(r: *const Self) u16 {
            return if (r.i < r.text.len) r.text[r.i] else 0;
        }

        fn space(r: *Self) void {
            while (r.i < r.text.len) : (r.i += 1) switch (r.text[r.i]) {
                ' ', '\t', '\n', '\r' => {},
                else => return,
            };
        }

        fn word(r: *Self, comptime text: []const u8, v: Value) Error!Value {
            for (text) |c| {
                if (r.peek() != c) return r.fail();
                r.i += 1;
            }
            return v;
        }

        fn value(r: *Self) Error!Value {
            r.space();
            switch (r.peek()) {
                '{' => {
                    r.i += 1;
                    r.depth += 1;
                    defer r.depth -= 1;
                    try r.vm.checkNative();
                    const o = try r.vm.newObject();
                    r.space();
                    if (r.peek() == '}') {
                        r.i += 1;
                        return .object(o);
                    }
                    try r.members(o);
                    return .object(o);
                },
                '[' => {
                    r.i += 1;
                    try r.vm.checkNative();
                    const o = try r.vm.newArray(&.{});
                    r.space();
                    if (r.peek() == ']') {
                        r.i += 1;
                        return .object(o);
                    }
                    while (true) {
                        try o.push(&r.vm.heap, try r.value());
                        r.space();
                        const c = r.peek();
                        if (c != ',' and c != ']') return r.fail();
                        r.i += 1;
                        if (c == ']') return .object(o);
                    }
                },
                '"' => return r.text_(),
                't' => return r.word("true", .true),
                'f' => return r.word("false", .false),
                'n' => return r.word("null", .null),
                '-', '0'...'9' => {
                    const start = r.i;
                    if (r.peek() == '-') r.i += 1;
                    if (r.peek() == '0') r.i += 1 else try r.digits();
                    var integer = true;
                    if (r.peek() == '.') {
                        integer = false;
                        r.i += 1;
                        try r.digits();
                    }
                    if (r.peek() | 32 == 'e') {
                        integer = false;
                        r.i += 1;
                        if (r.peek() == '-' or r.peek() == '+') r.i += 1;
                        try r.digits();
                    }
                    if (integer and r.i - start < 10 and r.text[start] != '-') {
                        var n: i32 = 0;
                        for (start..r.i) |k| n = n * 10 + (r.text[k] - '0');
                        return .int(n);
                    }
                    return .number(number.parse(slice(r.text[start..r.i])));
                },
                else => return r.fail(),
            }
        }

        fn digits(r: *Self) Error!void {
            const start = r.i;
            while (r.peek() >= '0' and r.peek() <= '9') r.i += 1;
            if (r.i == start) return r.fail();
        }

        fn plain(r: *Self) ?[]const Unit {
            const start = r.i + 1;
            var i = start;
            const Block = @Vector(16, Unit);
            while (i + 16 <= r.text.len) : (i += 16) {
                const block: Block = r.text[i..][0..16].*;
                const quote = @as(u16, @bitCast(block == @as(Block, @splat('"'))));
                const slash = @as(u16, @bitCast(block == @as(Block, @splat('\\'))));
                const control = @as(u16, @bitCast(block < @as(Block, @splat(32))));
                const special = quote | slash | control;
                if (special == 0) continue;
                i += @ctz(special);
                if (r.text[i] != '"') return null;
                r.i = i + 1;
                return r.text[start..i];
            }
            while (i < r.text.len) : (i += 1) switch (r.text[i]) {
                '"' => {
                    r.i = i + 1;
                    return r.text[start..i];
                },
                '\\', 0...31 => return null,
                else => {},
            };
            return null;
        }

        fn propertyKey(r: *Self, is_plain: *bool) Error!Value {
            if (r.peek() != '"') return r.fail();
            if (r.plain()) |text| {
                const s = slice(text);
                if (string.arrayIndex(s)) |i| return .int(i);
                const n = s.len();
                if (n == 0) return .string(try r.vm.atoms.internSlice(&r.vm.heap, s));
                const seen = &r.keys[(@as(usize, s.at(0)) *% 7 +% @as(usize, s.at(n - 1)) *% 3 +% n) % r.keys.len];
                if (seen.*) |key| if (key.flat().eql(s)) return .string(key);
                const key = try r.vm.atoms.internSlice(&r.vm.heap, s);
                seen.* = key;
                return .string(key);
            }
            is_plain.* = false;
            return r.vm.toKey(try r.text_());
        }

        fn text_(r: *Self) Error!Value {
            if (r.plain()) |s| return r.vm.newStringSlice(slice(s));
            var out: std.ArrayList(u16) = .empty;
            defer out.deinit(r.vm.gpa);
            r.i += 1;
            while (true) {
                if (r.i >= r.text.len) return r.vm.throwError(.syntax_error, "Unterminated string in JSON at position {d}", .{r.i});
                const c = r.text[r.i];
                if (c < 32) return r.vm.throwError(.syntax_error, "Bad control character in string literal in JSON at position {d}", .{r.i});
                r.i += 1;
                if (c == '"') break;
                if (c != '\\') {
                    try out.append(r.vm.gpa, c);
                    continue;
                }
                const e = r.peek();
                try out.append(r.vm.gpa, switch (e) {
                    '"', '\\', '/' => e,
                    'b' => 8,
                    'f' => 12,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    'u' => blk: {
                        var v: u16 = 0;
                        for (0..4) |_| {
                            r.i += 1;
                            const x = r.peek();
                            v = v << 4 | (std.fmt.charToDigit(if (x < 0x80) @intCast(x) else 0, 16) catch return r.vm.throwError(.syntax_error, "Bad Unicode escape in JSON at position {d}", .{r.i}));
                        }
                        break :blk v;
                    },
                    else => return r.vm.throwError(.syntax_error, "Bad escaped character in JSON at position {d}", .{r.i}),
                });
                r.i += 1;
            }
            return .string(try .fromUtf16(&r.vm.heap, out.items));
        }
    };
}

pub fn parseText(vm: *Vm, s: *String) Error!Value {
    return switch (try s.slice(&vm.heap)) {
        .narrow => |text| try parseUnits(u8, vm, text),
        .wide => |text| try parseUnits(u16, vm, text),
    };
}

fn parseUnits(comptime Unit: type, vm: *Vm, text: []const Unit) Error!Value {
    var r: Reader(Unit) = .{ .vm = vm, .text = text };
    const v = try r.value();
    r.space();
    if (r.i < r.text.len) return r.fail();
    return v;
}

fn revive(vm: *Vm, holder: *Object, key: Value, f: Value) Error!Value {
    try vm.checkNative();
    const v = try vm.getFrom(holder, key, .object(holder));
    if (v.isObject()) {
        const o = v.asObject();
        var keys: std.ArrayList(Value) = .empty;
        defer keys.deinit(vm.gpa);
        try vm.guard(&keys);
        defer vm.unguard();
        if (try objects.isArray(vm, v)) {
            for (0..try vm.lengthOf(o)) |i| try keys.append(vm.gpa, .int(@intCast(i)));
        } else {
            var all: std.ArrayList(Value) = .empty;
            defer all.deinit(vm.gpa);
            try vm.ownKeys(o, &all);
            for (all.items) |k| {
                if (k.isSymbol()) continue;
                const p = try vm.getOwn(o, k) orelse continue;
                if (p.flags.enumerable) try keys.append(vm.gpa, k);
            }
        }
        for (keys.items) |k| {
            const x = try revive(vm, o, k, f);
            if (x == .undefined) _ = try vm.deleteOwn(o, k) else _ = try vm.defineOwn(o, k, .data(x, .data));
        }
    }
    return try vm.call(f, .object(holder), &.{ try vm.keyToValue(key), v });
}

fn parse(vm: *Vm, c: *const Call) Error!Value {
    const s = try vm.toString(c.arg(0));
    const v = try parseText(vm, s);
    if (!Vm.isCallable(c.arg(1))) return v;
    const root = try vm.newObject();
    try vm.createData(root, vm.name(.empty), v);
    return revive(vm, root, vm.name(.empty), c.arg(1));
}

const Writer = struct {
    vm: *Vm,
    out: @import("../regexp.zig").Output,
    replacer: Value = .undefined,
    allowed: ?*Object = null,
    gap: String.Slice = .{ .narrow = "" },
    stack: std.ArrayList(*Object) = .empty,

    fn text(w: *Writer, s: []const u8) Error!void {
        return w.out.append(.{ .narrow = s });
    }

    fn quote(w: *Writer, s: String.Slice) Error!void {
        try w.text("\"");
        var start: usize = 0;
        for (0..s.len()) |i| {
            const c = s.at(i);
            if (c >= 32 and c != '"' and c != '\\' and (c < 0xD800 or c >= 0xE000)) continue;
            var buffer: [8]u8 = undefined;
            const e: []const u8 = switch (c) {
                '"' => "\\\"",
                '\\' => "\\\\",
                8 => "\\b",
                12 => "\\f",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                else => blk: {
                    if (c >= 0xD800) {
                        const high = c < 0xDC00;
                        if (high and i + 1 < s.len() and s.at(i + 1) >= 0xDC00 and s.at(i + 1) < 0xE000) continue;
                        if (!high and i > 0 and s.at(i - 1) >= 0xD800 and s.at(i - 1) < 0xDC00) continue;
                    }
                    break :blk std.fmt.bufPrint(&buffer, "\\u{x:0>4}", .{c}) catch unreachable;
                },
            };
            try w.out.append(s.sub(start, i));
            try w.text(e);
            start = i + 1;
        }
        try w.out.append(s.sub(start, s.len()));
        try w.text("\"");
    }

    fn indent(w: *Writer) Error!void {
        if (w.gap.len() == 0) return;
        try w.text("\n");
        for (w.stack.items) |_| try w.out.append(w.gap);
    }

    fn write(w: *Writer, holder: ?*Object, key: Value, given: Value) Error!bool {
        const vm = w.vm;
        var v = given;
        if (v.isObject() or v.isBigInt()) {
            const f = try vm.get(v, vm.name(.toJSON));
            if (Vm.isCallable(f)) v = try vm.call(f, v, &.{try vm.keyToValue(key)});
        }
        if (w.replacer != .undefined) {
            const h = holder orelse blk: {
                const h = try vm.newObject();
                try vm.createData(h, vm.name(.empty), given);
                break :blk h;
            };
            v = try vm.call(w.replacer, .object(h), &.{ try vm.keyToValue(key), v });
        }
        if (v.isObject()) switch (v.asObject().class) {
            .number => v = .number(try vm.toNumber(v)),
            .string => v = .string(try vm.toString(v)),
            .boolean, .bigint => v = v.asObject().data.value,
            else => {},
        };
        switch (v.typeOf()) {
            .undefined, .symbol => return false,
            .null => try w.text("null"),
            .boolean => try w.text(if (v == .true) "true" else "false"),
            .number => {
                var buffer: [128]u8 = undefined;
                try w.text(if (std.math.isFinite(v.asNumber())) number.format(&buffer, v.asNumber()) else "null");
            },
            .string => try w.quote(try v.asString().slice(&vm.heap)),
            .bigint => return vm.throwType("Do not know how to serialize a BigInt", .{}),
            .object => {
                if (Vm.isCallable(v)) return false;
                try w.object(v.asObject());
            },
        }
        return true;
    }

    fn object(w: *Writer, o: *Object) Error!void {
        const vm = w.vm;
        try vm.checkNative();
        for (w.stack.items) |x| if (x == o) return vm.throwType("Converting circular structure to JSON", .{});
        try w.stack.append(vm.gpa, o);
        if (try objects.isArray(vm, .object(o))) {
            const n = try vm.lengthOf(o);
            try w.text("[");
            for (0..n) |i| {
                if (i > 0) try w.text(",");
                try w.indent();
                if (!try w.write(o, .int(@intCast(i)), try vm.get(.object(o), .int(@intCast(i))))) try w.text("null");
            }
            _ = w.stack.pop();
            if (n > 0) try w.indent();
            return w.text("]");
        }
        var keys: std.ArrayList(Value) = .empty;
        defer keys.deinit(vm.gpa);
        try vm.guard(&keys);
        defer vm.unguard();
        if (w.allowed) |a| try keys.appendSlice(vm.gpa, a.items()) else try vm.ownKeys(o, &keys);
        try w.text("{");
        var first = true;
        for (keys.items) |key| {
            if (key.isSymbol()) continue;
            if (w.allowed == null) {
                const p = try vm.getOwn(o, key) orelse continue;
                if (!p.flags.enumerable) continue;
            }
            const v = try vm.getFrom(o, key, .object(o));
            const narrow = w.out.narrow.items.len;
            const wide = w.out.wide.items.len;
            const was_wide = w.out.is_wide;
            if (!first) try w.text(",");
            try w.indent();
            try w.quote(try (try vm.toString(try vm.keyToValue(key))).slice(&vm.heap));
            try w.text(if (w.gap.len() > 0) ": " else ":");
            if (try w.write(o, key, v)) first = false else {
                if (was_wide) w.out.wide.shrinkRetainingCapacity(wide) else {
                    w.out.is_wide = false;
                    w.out.wide.clearRetainingCapacity();
                    w.out.narrow.shrinkRetainingCapacity(narrow);
                }
            }
        }
        _ = w.stack.pop();
        if (!first) try w.indent();
        try w.text("}");
    }
};

fn stringify(vm: *Vm, c: *const Call) Error!Value {
    var w: Writer = .{ .vm = vm, .out = .{ .vm = vm } };
    defer w.out.deinit();
    defer w.stack.deinit(vm.gpa);
    if (Vm.isCallable(c.arg(1))) w.replacer = c.arg(1) else if (try objects.isArray(vm, c.arg(1))) {
        const list = try vm.newArray(&.{});
        for (0..try vm.lengthOf(c.arg(1).asObject())) |i| {
            const v = try vm.get(c.arg(1), .int(@intCast(i)));
            const usable = v.isString() or v.isNumber() or v.isObject() and (v.asObject().class == .string or v.asObject().class == .number);
            if (!usable) continue;
            const key = try vm.toKey(.string(try vm.toString(v)));
            if (std.mem.findScalar(Value, list.items(), key) == null) try list.push(&vm.heap, key);
        }
        w.allowed = list;
    }
    var space = c.arg(2);
    if (space.isObject()) switch (space.asObject().class) {
        .number => space = .number(try vm.toNumber(space)),
        .string => space = .string(try vm.toString(space)),
        else => {},
    };
    if (space.isNumber()) {
        w.gap = .{ .narrow = "          "[0..@trunc(std.math.clamp(try vm.toInteger(space), 0, 10))] };
    } else if (space.isString()) {
        const s = try space.asString().slice(&vm.heap);
        w.gap = s.sub(0, @min(10, s.len()));
    }
    if (!try w.write(null, vm.name(.empty), c.arg(0))) return .undefined;
    std.mem.doNotOptimizeAway(space);
    return w.out.finish();
}

pub fn install(vm: *Vm) Error!void {
    const o = try vm.newObject();
    try vm.define(vm.realm.global, try vm.keyFrom("JSON"), .object(o), .method);
    try helpers.tag(vm, o, "JSON");
    try helpers.methods(vm, o, &.{ .{ "parse", parse, 2 }, .{ "stringify", stringify, 3 } });
}
