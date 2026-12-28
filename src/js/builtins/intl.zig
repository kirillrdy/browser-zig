const std = @import("std");
const Vm = @import("../Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("../value.zig").Value;
const Object = @import("../object.zig").Object;
const numbers = @import("number.zig");
const dates = @import("date.zig");
const strings = @import("string.zig");
const helpers = @import("helpers.zig");

fn group(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const start: usize = @intFromBool(text.len > 0 and text[0] == '-');
    const end = std.mem.findScalar(u8, text, '.') orelse text.len;
    try out.appendSlice(gpa, text[0..start]);
    for (text[start..end], start..) |c, i| {
        if (i > start and (end - i) % 3 == 0) try out.append(gpa, ',');
        try out.append(gpa, c);
    }
    try out.appendSlice(gpa, text[end..]);
    return out.toOwnedSlice(gpa);
}

fn formatNumber(vm: *Vm, c: *const Call) Error!Value {
    const options = c.arg(1);
    const v = try vm.toNumeric(c.arg(0));
    const d = if (v.isBigInt()) v.asBigInt().toNumber() else v.asNumber();
    if (d != d) return try vm.newString("NaN");
    if (std.math.isInf(d)) return try vm.newString(if (d < 0) "-∞" else "∞");
    var minimum: ?u32 = null;
    var maximum: ?u32 = null;
    var grouping = true;
    var percent = false;
    var currency = false;
    if (options.isObject()) {
        const a = try vm.getNamed(options, "minimumFractionDigits");
        if (a != .undefined) minimum = @trunc(std.math.clamp(try vm.toInteger(a), 0, 100));
        const b = try vm.getNamed(options, "maximumFractionDigits");
        if (b != .undefined) maximum = @trunc(std.math.clamp(try vm.toInteger(b), 0, 100));
        const g = try vm.getNamed(options, "useGrouping");
        if (g != .undefined) grouping = g.truthy();
        const style = try vm.getNamed(options, "style");
        if (style.isString()) {
            percent = style.asString().flat().eql(.{ .narrow = "percent" });
            currency = style.asString().flat().eql(.{ .narrow = "currency" });
        }
    }
    const low: u32 = minimum orelse if (currency) 2 else 0;
    const high: u32 = maximum orelse @max(low, @as(u32, if (percent) 0 else if (currency) 2 else 3));
    if (low > high) return vm.throwRange("maximumFractionDigits value is out of range.", .{});
    const text = try numbers.fixed(vm.gpa, if (percent) d * 100 else d, high);
    defer vm.gpa.free(text);
    var end = text.len;
    if (high > 0) {
        while (end > text.len - (high - low) and text[end - 1] == '0') end -= 1;
        if (text[end - 1] == '.') end -= 1;
    }
    const grouped = if (grouping) try group(vm.gpa, text[0..end]) else try vm.gpa.dupe(u8, text[0..end]);
    defer vm.gpa.free(grouped);
    const negative = grouped.len > 0 and grouped[0] == '-';
    const out = try std.fmt.allocPrint(vm.gpa, "{s}{s}{s}{s}", .{ if (negative) "-" else "", if (currency) "$" else "", grouped[@intFromBool(negative)..], if (percent) "%" else "" });
    defer vm.gpa.free(out);
    return try vm.newString(out);
}

fn localeNumber(vm: *Vm, c: *const Call) Error!Value {
    const v = if (c.this.isObject() and c.this.asObject().class == .number) c.this.asObject().data.value else c.this;
    if (!v.isNumber()) return vm.throwType("Number.prototype.toLocaleString requires that 'this' be a Number", .{});
    return formatNumber(vm, &.{ .this = .undefined, .args = &.{ v, c.arg(1) }, .callee = c.callee });
}

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

const Style = enum { none, numeric, @"2-digit", short, long, narrow };

fn styleOf(vm: *Vm, options: Value, name: []const u8) Error!Style {
    if (!options.isObject()) return .none;
    const v = try vm.getNamed(options, name);
    if (v == .undefined) return .none;
    const text = try vm.utf8(vm.gpa, v);
    defer vm.gpa.free(text);
    return std.meta.stringToEnum(Style, text) orelse .numeric;
}

fn formatDate(vm: *Vm, c: *const Call) Error!Value {
    const options = c.arg(1);
    const defaults = c.native().magic;
    var t: f64 = undefined;
    const v = c.arg(0);
    if (v.isObject() and v.asObject().class == .date) t = v.asObject().data.value.asNumber() else if (v == .undefined) t = @floor(if (vm.host.now_ms) |f| f(vm.host.context.?) else 0) else t = try vm.toNumber(v);
    if (t != t) {
        if (defaults & 4 != 0) return try vm.newString("Invalid Date");
        return vm.throwRange("Invalid time value", .{});
    }
    var utc = false;
    if (options.isObject()) {
        const zone = try vm.getNamed(options, "timeZone");
        if (zone.isString()) utc = zone.asString().flat().eql(.{ .narrow = "UTC" });
    }
    const f = dates.split(if (utc) t else dates.toLocal(vm, t));
    var weekday = try styleOf(vm, options, "weekday");
    var year = try styleOf(vm, options, "year");
    var month = try styleOf(vm, options, "month");
    var day = try styleOf(vm, options, "day");
    var hour = try styleOf(vm, options, "hour");
    var minute = try styleOf(vm, options, "minute");
    var second = try styleOf(vm, options, "second");
    var date_style: Style = .none;
    var time_style: Style = .none;
    if (options.isObject()) {
        for ([_][]const u8{ "dateStyle", "timeStyle" }, 0..) |name, i| {
            const s = try vm.getNamed(options, name);
            if (s == .undefined) continue;
            const text = try vm.utf8(vm.gpa, s);
            defer vm.gpa.free(text);
            const kind: Style = if (std.mem.eql(u8, text, "short")) .numeric else if (std.mem.eql(u8, text, "medium")) .short else .long;
            if (i == 0) date_style = kind else time_style = kind;
            if (i == 0) {
                month = kind;
                day = .numeric;
                year = if (kind == .numeric) .@"2-digit" else .numeric;
                if (std.mem.eql(u8, text, "full")) weekday = .long;
            } else {
                hour = .numeric;
                minute = .@"2-digit";
                if (kind != .numeric) second = .@"2-digit";
            }
        }
    }
    const any_date = weekday != .none or year != .none or month != .none or day != .none;
    const any_time = hour != .none or minute != .none or second != .none;
    if (!any_date and !any_time) {
        if (defaults & 1 != 0) {
            year = .numeric;
            month = .numeric;
            day = .numeric;
        }
        if (defaults & 2 != 0) {
            hour = .numeric;
            minute = .@"2-digit";
            second = .@"2-digit";
        }
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    const gpa = vm.gpa;
    const textual = month == .short or month == .long or month == .narrow;
    if (weekday != .none) try out.appendSlice(gpa, if (weekday == .long) day_names[f.weekday] else day_names[f.weekday][0..if (weekday == .narrow) 1 else 3]);
    if (textual) {
        if (out.items.len > 0) try out.appendSlice(gpa, ", ");
        try out.appendSlice(gpa, if (month == .long) month_names[f.month] else month_names[f.month][0..if (month == .narrow) 1 else 3]);
        if (day != .none) if (day == .@"2-digit") try out.print(gpa, " {d:0>2}", .{f.day}) else try out.print(gpa, " {d}", .{f.day});
        if (year != .none) {
            try out.appendSlice(gpa, if (day != .none) ", " else " ");
            if (year == .@"2-digit") try out.print(gpa, "{d:0>2}", .{@as(u64, @intCast(@mod(f.year, 100)))}) else try out.print(gpa, "{d}", .{f.year});
        }
    } else {
        var first = true;
        if (month != .none) {
            if (out.items.len > 0) try out.appendSlice(gpa, ", ");
            if (month == .@"2-digit") try out.print(gpa, "{d:0>2}", .{f.month + 1}) else try out.print(gpa, "{d}", .{f.month + 1});
            first = false;
        }
        if (day != .none) {
            if (!first) try out.append(gpa, '/') else if (out.items.len > 0) try out.append(gpa, ' ');
            if (day == .@"2-digit") try out.print(gpa, "{d:0>2}", .{f.day}) else try out.print(gpa, "{d}", .{f.day});
            first = false;
        }
        if (year != .none) {
            if (!first) try out.append(gpa, '/') else if (out.items.len > 0) try out.append(gpa, ' ');
            if (year == .@"2-digit") try out.print(gpa, "{d:0>2}", .{@as(u64, @intCast(@mod(f.year, 100)))}) else try out.print(gpa, "{d}", .{f.year});
        }
    }
    if (hour != .none or minute != .none or second != .none) {
        if (out.items.len > 0) try out.appendSlice(gpa, if (date_style == .long and time_style != .none) " at " else ", ");
        var twelve = true;
        if (options.isObject()) {
            const h12 = try vm.getNamed(options, "hour12");
            if (h12 != .undefined) twelve = h12.truthy() else {
                const cycle = try vm.getNamed(options, "hourCycle");
                if (cycle.isString() and cycle.asString().len == 3) twelve = cycle.asString().flat().at(1) == '1';
            }
        }
        if (hour != .none) {
            const h: u8 = if (twelve) (if (f.hour % 12 == 0) 12 else f.hour % 12) else f.hour;
            if (hour == .@"2-digit" or !twelve) try out.print(gpa, "{d:0>2}", .{h}) else try out.print(gpa, "{d}", .{h});
        }
        if (minute != .none) {
            if (hour != .none) try out.append(gpa, ':');
            if (hour != .none or second != .none) try out.print(gpa, "{d:0>2}", .{f.minute}) else try out.print(gpa, "{d}", .{f.minute});
        }
        if (second != .none) {
            if (minute != .none) try out.append(gpa, ':');
            if (minute != .none) try out.print(gpa, "{d:0>2}", .{f.second}) else try out.print(gpa, "{d}", .{f.second});
        }
        if (hour != .none and twelve) try out.appendSlice(gpa, if (f.hour < 12) " AM" else " PM");
    }
    return try vm.newString(out.items);
}

fn localeDate(vm: *Vm, c: *const Call) Error!Value {
    if (!c.this.isObject() or c.this.asObject().class != .date) return vm.throwType("this is not a Date object.", .{});
    return formatDate(vm, &.{ .this = .undefined, .args = &.{ c.this, c.arg(1) }, .callee = c.callee });
}

fn compare(vm: *Vm, c: *const Call) Error!Value {
    const a = try vm.toString(c.arg(0));
    const b = try vm.toString(c.arg(1));
    var numeric = false;
    var base = false;
    if (c.arg(2).isObject()) {
        numeric = (try vm.getNamed(c.arg(2), "numeric")).truthy();
        const s = try vm.getNamed(c.arg(2), "sensitivity");
        if (s.isString()) base = s.asString().flat().eql(.{ .narrow = "base" });
    }
    return .int(switch (try strings.compareLocale(vm, try a.slice(&vm.heap), try b.slice(&vm.heap), numeric, base)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    });
}

const source =
    \\(function (formatNumber, formatDate, compare, defaultTimeZone) {
    \\  "use strict";
    \\  const Intl = {};
    \\  const locale = (l) => { const x = Array.isArray(l) ? l[0] : l; return x === undefined ? "en-US" : String(x); };
    \\  const define = (o, name, value) => Object.defineProperty(o, name, { value, writable: true, configurable: true });
    \\  const add = (name, make) => {
    \\    const f = { [name]: function (locales, options) { const self = new.target ? this : Object.create(f.prototype); Object.defineProperty(self, "_", { value: { locale: locale(locales), ...options } }); return self; } }[name];
    \\    define(f, "supportedLocalesOf", (l) => l === undefined ? [] : Array.isArray(l) ? l.slice() : [l]);
    \\    Object.defineProperty(f.prototype, Symbol.toStringTag, { value: "Intl." + name, configurable: true });
    \\    const methods = make();
    \\    methods.resolvedOptions ??= function () { return { numberingSystem: "latn", calendar: "gregory", timeZone: defaultTimeZone, ...this._ }; };
    \\    for (const key of Object.keys(methods)) {
    \\      if (key === "format" || key === "compare") Object.defineProperty(f.prototype, key, { get() { const self = this, m = methods[key]; return (...args) => m.apply(self, args); }, configurable: true });
    \\      else define(f.prototype, key, methods[key]);
    \\    }
    \\    define(Intl, name, f);
    \\  };
    \\  add("NumberFormat", () => ({ format(v) { return formatNumber(v, this._); }, formatToParts(v) { return [{ type: "literal", value: formatNumber(v, this._) }]; } }));
    \\  add("DateTimeFormat", () => ({ format(v) { return formatDate(v, this._); }, formatToParts(v) { return [{ type: "literal", value: formatDate(v, this._) }]; }, formatRange(a, b) { return formatDate(a, this._) + " – " + formatDate(b, this._); } }));
    \\  add("Collator", () => ({ compare(a, b) { return compare(a, b, this._); } }));
    \\  add("PluralRules", () => ({ select(n) { if (this._.type === "ordinal") { const a = n % 10, b = n % 100; return a === 1 && b !== 11 ? "one" : a === 2 && b !== 12 ? "two" : a === 3 && b !== 13 ? "few" : "other"; } return n === 1 ? "one" : "other"; } }));
    \\  add("ListFormat", () => ({ format(list) { const a = [...list], w = this._.type === "disjunction" ? "or" : "and"; return a.length < 2 ? a.join("") : a.length === 2 ? a.join(` ${w} `) : a.slice(0, -1).join(", ") + `, ${w} ` + a[a.length - 1]; } }));
    \\  add("RelativeTimeFormat", () => ({ format(v, unit) { unit = String(unit).replace(/s$/, ""); const n = Math.abs(v), t = formatNumber(n) + " " + unit + (n === 1 ? "" : "s"); return v < 0 || Object.is(v, -0) ? t + " ago" : "in " + t; } }));
    \\  add("Segmenter", () => ({ segment(text) { return { *[Symbol.iterator]() { let i = 0; for (const segment of text) { yield { segment, index: i, input: text }; i += segment.length; } } }; } }));
    \\  define(Intl, "getCanonicalLocales", (l) => l === undefined ? [] : Array.isArray(l) ? l.slice() : [l]);
    \\  Object.defineProperty(Intl, Symbol.toStringTag, { value: "Intl", configurable: true });
    \\  return Intl;
    \\})
;

fn load(vm: *Vm, c: *const Call) Error!Value {
    const n = c.native();
    if (n.captures[0] != .undefined) return n.captures[0];
    const format_date = try vm.newNative(try vm.keyFrom("formatDate"), formatDate, .{ .length = 2, .magic = 1 });
    const format_number = try vm.newNative(try vm.keyFrom("formatNumber"), formatNumber, .{ .length = 2 });
    const collate = try vm.newNative(try vm.keyFrom("compare"), compare, .{ .length = 3 });
    const tz = try vm.newString(vm.timezone_name);
    n.captures[0] = try vm.call(try vm.evaluate(source, "browser:intl"), .undefined, &.{ .object(format_number), .object(format_date), .object(collate), tz });
    try vm.define(vm.realm.global, try vm.keyFrom("Intl"), n.captures[0], .method);
    return n.captures[0];
}

fn replace(vm: *Vm, c: *const Call) Error!Value {
    try vm.define(vm.realm.global, try vm.keyFrom("Intl"), c.arg(0), .method);
    return .undefined;
}

pub fn install(vm: *Vm) Error!void {
    const key = try vm.keyFrom("Intl");
    const getter = try vm.newNative(key, load, .{});
    const setter = try vm.newNative(key, replace, .{ .length = 1 });
    try vm.defineAccessor(vm.realm.global, key, getter, setter, .{ .configurable = true });
    try helpers.methods(vm, vm.realm.get(.number_prototype), &.{.{ "toLocaleString", localeNumber, 0 }});
    inline for (.{ .{ "toLocaleString", 7 }, .{ "toLocaleDateString", 5 }, .{ "toLocaleTimeString", 6 } }) |m| {
        const name = try vm.keyFrom(m[0]);
        try vm.define(vm.realm.get(.date_prototype), name, .object(try vm.newNative(name, localeDate, .{ .magic = m[1] })), .method);
    }
}
