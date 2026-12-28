const std = @import("std");
const Vm = @import("../Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("../value.zig").Value;
const String = @import("../string.zig").String;
const helpers = @import("helpers.zig");

const ms_per_day = 86400000.0;
const nan = std.math.nan(f64);

pub const Fields = struct { year: i64, month: u8, day: u8, hour: u8, minute: u8, second: u8, ms: u16, weekday: u8 };

fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divTrunc(153 * (month + @as(i64, if (month > 2) -3 else 9)) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub fn split(t: f64) Fields {
    const days: i64 = @trunc(@floor(t / ms_per_day));
    var rest: i64 = @trunc(t - @as(f64, @floatFromInt(days)) * ms_per_day);
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const month = if (mp < 10) mp + 3 else mp - 9;
    var f: Fields = undefined;
    f.day = @intCast(doy - @divTrunc(153 * mp + 2, 5) + 1);
    f.month = @intCast(month - 1);
    f.year = yoe + era * 400 + @as(i64, if (month <= 2) 1 else 0);
    f.weekday = @intCast(@mod(days + 4, 7));
    f.hour = @intCast(@divTrunc(rest, 3600000));
    rest = @mod(rest, 3600000);
    f.minute = @intCast(@divTrunc(rest, 60000));
    rest = @mod(rest, 60000);
    f.second = @intCast(@divTrunc(rest, 1000));
    f.ms = @intCast(@mod(rest, 1000));
    return f;
}

fn makeDay(year: f64, month: f64, day: f64) f64 {
    if (!std.math.isFinite(year) or !std.math.isFinite(month) or !std.math.isFinite(day)) return nan;
    const y = @trunc(year);
    const m = @trunc(month);
    const ym = y + @floor(m / 12);
    if (@abs(ym) > 400000) return nan;
    const mn: i64 = @trunc(m - @floor(m / 12) * 12);
    return @as(f64, @floatFromInt(daysFromCivil(@trunc(ym), mn + 1, 1))) + @trunc(day) - 1;
}

fn makeTime(h: f64, m: f64, s: f64, ms: f64) f64 {
    if (!std.math.isFinite(h) or !std.math.isFinite(m) or !std.math.isFinite(s) or !std.math.isFinite(ms)) return nan;
    return @trunc(h) * 3600000 + @trunc(m) * 60000 + @trunc(s) * 1000 + @trunc(ms);
}

fn makeDate(day: f64, time: f64) f64 {
    const t = day * ms_per_day + time;
    return if (std.math.isFinite(t)) t else nan;
}

fn clip(t: f64) f64 {
    if (!std.math.isFinite(t) or @abs(t) > 8.64e15) return nan;
    return @trunc(t) + 0;
}

pub fn offsetAt(vm: *const Vm, t: f64) f64 {
    const zone = vm.timezone orelse return 0;
    const seconds: i64 = @trunc(@floor(t / 1000));
    if (zone.transitions.len == 0) return if (zone.timetypes.len > 0) @as(f64, @floatFromInt(zone.timetypes[0].offset)) * 1000 else 0;
    var adjusted = seconds;
    const last = zone.transitions[zone.transitions.len - 1].ts;
    if (seconds > last) {
        const cycle: i64 = 12622780800;
        _ = cycle;
        const year = split(t).year;
        const back = @divFloor(year - 2037 + 27, 28) * 28;
        const shifted = daysFromCivil(year - back, 1, 1) - daysFromCivil(year, 1, 1);
        adjusted = seconds + shifted * 86400;
    }
    var low: usize = 0;
    var high: usize = zone.transitions.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (zone.transitions[mid].ts <= adjusted) low = mid + 1 else high = mid;
    }
    const kind = if (low == 0) &zone.timetypes[0] else zone.transitions[low - 1].timetype;
    return @as(f64, @floatFromInt(kind.offset)) * 1000;
}

pub fn toLocal(vm: *const Vm, t: f64) f64 {
    return t + offsetAt(vm, t);
}

fn toUtc(vm: *const Vm, t: f64) f64 {
    if (!std.math.isFinite(t)) return nan;
    const first = t - offsetAt(vm, t);
    const second = t - offsetAt(vm, first);
    if (toLocal(vm, second) == t) return second;
    return t - offsetAt(vm, t - 86400000);
}

fn now(vm: *Vm) f64 {
    return @floor(if (vm.host.now_ms) |f| f(vm.host.context.?) else 0);
}

fn fromParts(vm: *Vm, args: []const Value) Error!f64 {
    var n = [7]f64{ nan, 0, 1, 0, 0, 0, 0 };
    for (args[0..@min(7, args.len)], 0..) |a, i| n[i] = try vm.toNumber(a);
    if (n[0] == n[0]) {
        const y = @trunc(n[0]);
        if (y >= 0 and y <= 99) n[0] = 1900 + y;
    }
    return makeDate(makeDay(n[0], n[1], n[2]), makeTime(n[3], n[4], n[5], n[6]));
}

fn constructor(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return formatted(vm, now(vm), .full);
    var t: f64 = undefined;
    if (c.args.len == 0) t = now(vm) else if (c.args.len == 1) {
        if (c.args[0].isObject() and c.args[0].asObject().class == .date) t = c.args[0].asObject().data.value.asNumber() else {
            const p = try vm.toPrimitive(c.args[0], .default);
            t = if (p.isString()) try parseString(vm, p.asString()) else clip(try vm.toNumber(p));
        }
    } else t = clip(toUtc(vm, try fromParts(vm, c.args)));
    const o = try vm.newObjectWith(try vm.prototypeFor(c.new_target, .date_prototype), .date);
    o.data = .{ .value = .number(t) };
    return .object(o);
}

fn nowStatic(vm: *Vm, _: *const Call) Error!Value {
    return .number(now(vm));
}

fn utcStatic(vm: *Vm, c: *const Call) Error!Value {
    return .number(clip(try fromParts(vm, c.args)));
}

fn parseStatic(vm: *Vm, c: *const Call) Error!Value {
    return .number(try parseString(vm, try vm.toString(c.arg(0))));
}

const Scanner = struct {
    text: []const u8,
    i: usize = 0,

    fn digits(s: *Scanner, count: usize) ?f64 {
        if (s.i + count > s.text.len) return null;
        var n: f64 = 0;
        for (s.text[s.i..][0..count]) |c| {
            if (!std.ascii.isDigit(c)) return null;
            n = n * 10 + @as(f64, @floatFromInt(c - '0'));
        }
        s.i += count;
        return n;
    }

    fn take(s: *Scanner, c: u8) bool {
        if (s.i >= s.text.len or s.text[s.i] != c) return false;
        s.i += 1;
        return true;
    }

    fn done(s: *const Scanner) bool {
        return s.i >= s.text.len;
    }
};

fn parseIso(vm: *Vm, text: []const u8) ?f64 {
    var s: Scanner = .{ .text = text };
    var year: f64 = undefined;
    if (s.take('+')) year = s.digits(6) orelse return null else if (s.take('-')) {
        year = -(s.digits(6) orelse return null);
        if (year == 0) return null;
    } else year = s.digits(4) orelse return null;
    var month: f64 = 1;
    var day: f64 = 1;
    if (s.take('-')) {
        month = s.digits(2) orelse return null;
        if (s.take('-')) day = s.digits(2) orelse return null;
    }
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    var time: f64 = 0;
    var local = false;
    var offset: f64 = 0;
    if (s.take('T') or s.take('t') or s.take(' ')) {
        const h = s.digits(2) orelse return null;
        if (!s.take(':')) return null;
        const m = s.digits(2) orelse return null;
        var sec: f64 = 0;
        var ms: f64 = 0;
        if (s.take(':')) {
            sec = s.digits(2) orelse return null;
            if (s.take('.') or s.take(',')) {
                var scale: f64 = 100;
                const from = s.i;
                while (s.digits(1)) |d| : (scale /= 10) ms += d * scale;
                if (s.i == from) return null;
                ms = @floor(ms + 1e-6);
            }
        }
        if (h > 24 or m > 59 or sec > 59 or h == 24 and (m > 0 or sec > 0 or ms > 0)) return null;
        time = makeTime(h, m, sec, ms);
        if (!s.take('Z') and !s.take('z')) {
            const negative = !s.done() and s.text[s.i] == '-';
            if (s.take('+') or s.take('-')) {
                const oh = s.digits(2) orelse return null;
                _ = s.take(':');
                const om = s.digits(2) orelse return null;
                offset = (oh * 60 + om) * 60000;
                if (negative) offset = -offset;
            } else local = true;
        }
    }
    if (!s.done()) return null;
    const t = makeDate(makeDay(year, month - 1, day), time) - offset;
    return if (local) toUtc(vm, t) else t;
}

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

fn parseLoose(vm: *Vm, text: []const u8) ?f64 {
    var numbers: [3]f64 = undefined;
    var count: usize = 0;
    var month: ?f64 = null;
    var time: ?f64 = null;
    var offset: ?f64 = null;
    var afternoon: ?bool = null;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (std.ascii.isAlphabetic(c)) {
            const start = i;
            while (i < text.len and std.ascii.isAlphabetic(text[i])) i += 1;
            const word = text[start..i];
            if (std.ascii.eqlIgnoreCase(word, "am")) afternoon = false else if (std.ascii.eqlIgnoreCase(word, "pm")) afternoon = true else if (std.ascii.eqlIgnoreCase(word, "gmt") or std.ascii.eqlIgnoreCase(word, "utc") or std.ascii.eqlIgnoreCase(word, "z")) offset = offset orelse 0 else if (word.len >= 3) {
                for (month_names, 0..) |m, k| if (std.ascii.startsWithIgnoreCase(m, word)) {
                    month = @floatFromInt(k);
                };
            } else if (!std.ascii.eqlIgnoreCase(word, "t")) return null;
        } else if (std.ascii.isDigit(c)) {
            const start = i;
            while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
            const n = std.fmt.parseFloat(f64, text[start..i]) catch return null;
            if (i < text.len and text[i] == ':' and time == null) {
                var parts = [3]f64{ n, 0, 0 };
                var k: usize = 1;
                while (k < 3 and i < text.len and text[i] == ':') : (k += 1) {
                    i += 1;
                    const from = i;
                    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
                    parts[k] = std.fmt.parseFloat(f64, text[from..i]) catch return null;
                }
                if (parts[0] > 24 or parts[1] > 59 or parts[2] > 59) return null;
                time = makeTime(parts[0], parts[1], parts[2], 0);
            } else {
                if (count == 3) return null;
                numbers[count] = n;
                count += 1;
            }
        } else if ((c == '+' or c == '-') and time != null) {
            const start = i + 1;
            i = start;
            while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
            const n = std.fmt.parseFloat(f64, text[start..i]) catch return null;
            var minutes = if (i - start <= 2) n * 60 else @floor(n / 100) * 60 + @mod(n, 100);
            if (i < text.len and text[i] == ':') {
                const from = i + 1;
                i = from;
                while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
                minutes = n * 60 + (std.fmt.parseFloat(f64, text[from..i]) catch return null);
            }
            offset = if (c == '-') -minutes else minutes;
        } else if (c == '(') {
            while (i < text.len and text[i] != ')') i += 1;
        } else i += 1;
    }
    var year: f64 = undefined;
    var day: f64 = 1;
    if (month) |_| {
        if (count == 0) return null;
        if (count == 1) {
            if (numbers[0] > 31) year = numbers[0] else {
                day = numbers[0];
                year = 2001;
            }
        } else if (numbers[0] > 31) {
            year = numbers[0];
            day = numbers[1];
        } else {
            day = numbers[0];
            year = numbers[1];
        }
    } else {
        if (count < 3) return null;
        if (numbers[0] > 31) {
            year = numbers[0];
            month = numbers[1] - 1;
            day = numbers[2];
        } else {
            month = numbers[0] - 1;
            day = numbers[1];
            year = numbers[2];
        }
    }
    if (month.? < 0 or month.? > 11 or day < 1 or day > 31) return null;
    if (year < 50) year += 2000 else if (year < 100) year += 1900;
    var ms = time orelse 0;
    if (afternoon) |pm| {
        const h = @floor(ms / 3600000);
        if (h > 12) return null;
        if (pm and h < 12) ms += 12 * 3600000 else if (!pm and h == 12) ms -= 12 * 3600000;
    }
    const t = makeDate(makeDay(year, month.?, day), ms);
    return if (offset) |o| t - o * 60000 else toUtc(vm, t);
}

fn parseString(vm: *Vm, s: *String) Error!f64 {
    const text = try s.toUtf8(&vm.heap, vm.gpa);
    defer vm.gpa.free(text);
    const trimmed = std.mem.trim(u8, text, " \t\n");
    return clip(parseIso(vm, trimmed) orelse parseLoose(vm, trimmed) orelse nan);
}

fn thisTime(vm: *Vm, c: *const Call) Error!f64 {
    if (!c.this.isObject() or c.this.asObject().class != .date) return vm.throwType("this is not a Date object.", .{});
    return c.this.asObject().data.value.asNumber();
}

const Field = enum(u32) { full_year, month, date, hours, minutes, seconds, milliseconds, day, year, time, offset };

fn getField(vm: *Vm, c: *const Call) Error!Value {
    const m = c.native().magic;
    const field: Field = @fromBackingInt(@intCast(m & 15));
    const t = try thisTime(vm, c);
    if (t != t) return .number(nan);
    if (field == .time) return .number(t);
    if (field == .offset) return .number(-offsetAt(vm, t) / 60000);
    const f = split(if (m & 16 != 0) t else toLocal(vm, t));
    return switch (field) {
        .full_year => .from(f.year),
        .year => .from(f.year - 1900),
        .month => .from(f.month),
        .date => .from(f.day),
        .hours => .from(f.hour),
        .minutes => .from(f.minute),
        .seconds => .from(f.second),
        .milliseconds => .from(f.ms),
        .day => .from(f.weekday),
        else => unreachable,
    };
}

fn setField(vm: *Vm, c: *const Call) Error!Value {
    const m = c.native().magic;
    const field: Field = @fromBackingInt(@intCast(m & 15));
    const utc = m & 16 != 0;
    var t = try thisTime(vm, c);
    const o = c.this.asObject();
    var args: [4]f64 = @splat(0);
    const n = @min(c.args.len, 4);
    for (0..n) |i| args[i] = try vm.toNumber(c.args[i]);
    if (field == .time) {
        t = clip(if (n == 0) nan else args[0]);
        o.data = .{ .value = .number(t) };
        return .number(t);
    }
    if (n == 0) args[0] = nan;
    if (t != t and field != .full_year and field != .year) return .number(nan);
    if (t != t) t = 0 else if (!utc) t = toLocal(vm, t);
    const f = split(t);
    var p = [7]f64{ @floatFromInt(f.year), @floatFromInt(f.month), @floatFromInt(f.day), @floatFromInt(f.hour), @floatFromInt(f.minute), @floatFromInt(f.second), @floatFromInt(f.ms) };
    if (field == .year) {
        const y = @trunc(args[0]);
        p[0] = if (y >= 0 and y <= 99) y + 1900 else args[0];
    } else {
        const start = @backingInt(field);
        const limit: usize = if (start <= 2) 3 else 7;
        for (0..@max(1, n)) |i| {
            if (start + i < limit) p[start + i] = args[i];
        }
    }
    const r = makeDate(makeDay(p[0], p[1], p[2]), makeTime(p[3], p[4], p[5], p[6]));
    const v = clip(if (utc) r else toUtc(vm, r));
    o.data = .{ .value = .number(v) };
    return .number(v);
}

const Style = enum(u32) { full, date, time, utc, iso, locale, locale_date, locale_time };

fn writeYear(out: *std.Io.Writer, year: i64) !void {
    if (year < 0) try out.print("-{d:0>6}", .{@abs(year)}) else try out.print("{d:0>4}", .{@as(u64, @intCast(year))});
}

fn formatted(vm: *Vm, t: f64, style: Style) Error!Value {
    if (t != t) {
        if (style == .iso) return vm.throwRange("Invalid time value", .{});
        return try vm.newString("Invalid Date");
    }
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    const f = split(if (style == .utc or style == .iso) t else toLocal(vm, t));
    write(vm, &w, f, t, style) catch unreachable;
    return try vm.newString(w.buffered());
}

fn write(vm: *Vm, w: *std.Io.Writer, f: Fields, t: f64, style: Style) !void {
    const day = day_names[f.weekday][0..3];
    const month = month_names[f.month][0..3];
    switch (style) {
        .iso => {
            if (f.year < 0 or f.year > 9999) try w.print("{c}{d:0>6}", .{ @as(u8, if (f.year < 0) '-' else '+'), @abs(f.year) }) else try w.print("{d:0>4}", .{@as(u64, @intCast(f.year))});
            return w.print("-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ f.month + 1, f.day, f.hour, f.minute, f.second, f.ms });
        },
        .utc => {
            try w.print("{s}, {d:0>2} {s} ", .{ day, f.day, month });
            try writeYear(w, f.year);
            return w.print(" {d:0>2}:{d:0>2}:{d:0>2} GMT", .{ f.hour, f.minute, f.second });
        },
        .full, .date => {
            try w.print("{s} {s} {d:0>2} ", .{ day, month, f.day });
            try writeYear(w, f.year);
            if (style == .full) try w.writeByte(' ');
        },
        .locale, .locale_date => {
            try w.print("{d}/{d}/{d}", .{ f.month + 1, f.day, f.year });
            if (style == .locale) try w.writeAll(", ");
        },
        else => {},
    }
    switch (style) {
        .full, .time => {
            const o: i64 = @trunc(offsetAt(vm, t) / 60000);
            const a = @abs(o);
            try w.print("{d:0>2}:{d:0>2}:{d:0>2} GMT{c}{d:0>2}{d:0>2}", .{ f.hour, f.minute, f.second, @as(u8, if (o < 0) '-' else '+'), a / 60, a % 60 });
        },
        .locale, .locale_time => try w.print("{d}:{d:0>2}:{d:0>2} {s}", .{ if (f.hour % 12 == 0) 12 else f.hour % 12, f.minute, f.second, if (f.hour < 12) "AM" else "PM" }),
        else => {},
    }
}

fn toStringMethod(vm: *Vm, c: *const Call) Error!Value {
    return formatted(vm, try thisTime(vm, c), @fromBackingInt(@intCast(c.native().magic)));
}

fn toJson(vm: *Vm, c: *const Call) Error!Value {
    const o: Value = .object(try vm.toObject(c.this));
    const p = try vm.toPrimitive(o, .number);
    if (p.isNumber() and !std.math.isFinite(p.asNumber())) return .null;
    return try vm.invoke(o, try vm.keyFrom("toISOString"), &.{});
}

fn toPrimitive(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject()) return vm.throwType("Date.prototype[Symbol.toPrimitive] called on non-object", .{});
    const hint = c.arg(0);
    const text = if (hint.isString()) hint.asString().flat() else String.Slice{ .narrow = "" };
    const strings = text.eql(.{ .narrow = "string" }) or text.eql(.{ .narrow = "default" });
    if (!strings and !text.eql(.{ .narrow = "number" })) return vm.throwType("Invalid hint", .{});
    for (if (strings) [_]Vm.Name{ .toString, .valueOf } else [_]Vm.Name{ .valueOf, .toString }) |n| {
        const f = try vm.get(c.this, vm.name(n));
        if (!Vm.isCallable(f)) continue;
        const r = try vm.call(f, c.this, &.{});
        if (!r.isObject()) return r;
    }
    return vm.throwType("Cannot convert object to primitive value", .{});
}

pub fn install(vm: *Vm) Error!void {
    const p = vm.realm.get(.date_prototype);
    const f = try helpers.constructor(vm, "Date", constructor, 7, p);
    try helpers.methods(vm, f, &.{ .{ "now", nowStatic, 0 }, .{ "parse", parseStatic, 1 }, .{ "UTC", utcStatic, 7 } });
    const fields = [_]struct { []const u8, Field, u32 }{
        .{ "FullYear", .full_year, 3 },        .{ "Month", .month, 2 },     .{ "Date", .date, 1 },
        .{ "Hours", .hours, 4 },               .{ "Minutes", .minutes, 3 }, .{ "Seconds", .seconds, 2 },
        .{ "Milliseconds", .milliseconds, 1 }, .{ "Day", .day, 0 },
    };
    var buffer: [40]u8 = undefined;
    for (fields) |x| for ([_][]const u8{ "", "UTC" }, 0..) |zone, utc| {
        const magic = @backingInt(x[1]) | @as(u32, @intCast(utc)) << 4;
        const get = try vm.keyFrom(std.fmt.bufPrint(&buffer, "get{s}{s}", .{ zone, x[0] }) catch unreachable);
        try vm.define(p, get, .object(try vm.newNative(get, getField, .{ .magic = magic })), .method);
        if (x[1] == .day) continue;
        const set = try vm.keyFrom(std.fmt.bufPrint(&buffer, "set{s}{s}", .{ zone, x[0] }) catch unreachable);
        try vm.define(p, set, .object(try vm.newNative(set, setField, .{ .length = x[2], .magic = magic })), .method);
    };
    const others = [_]struct { []const u8, @import("../function.zig").NativeFn, u32, u32 }{
        .{ "getTime", getField, 0, @backingInt(Field.time) }, .{ "valueOf", getField, 0, @backingInt(Field.time) },
        .{ "getYear", getField, 0, @backingInt(Field.year) }, .{ "getTimezoneOffset", getField, 0, @backingInt(Field.offset) },
        .{ "setTime", setField, 1, @backingInt(Field.time) }, .{ "setYear", setField, 1, @backingInt(Field.year) },
        .{ "toString", toStringMethod, 0, 0 },                .{ "toDateString", toStringMethod, 0, 1 },
        .{ "toTimeString", toStringMethod, 0, 2 },            .{ "toUTCString", toStringMethod, 0, 3 },
        .{ "toISOString", toStringMethod, 0, 4 },             .{ "toLocaleString", toStringMethod, 0, 5 },
        .{ "toLocaleDateString", toStringMethod, 0, 6 },      .{ "toLocaleTimeString", toStringMethod, 0, 7 },
    };
    for (others) |x| {
        const key = try vm.keyFrom(x[0]);
        const n = try vm.newNative(key, x[1], .{ .length = x[2], .magic = x[3] });
        try vm.define(p, key, .object(n), .method);
        if (x[3] == 3 and x[1] == &toStringMethod) try vm.define(p, try vm.keyFrom("toGMTString"), .object(n), .method);
    }
    try helpers.methods(vm, p, &.{.{ "toJSON", toJson, 1 }});
    try vm.define(p, vm.wellKnown(.toPrimitive), .object(try vm.newNative(try vm.keyFrom("[Symbol.toPrimitive]"), toPrimitive, .{ .length = 1 })), .read_only);
}
