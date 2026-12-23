//! Lengths and `calc()` arithmetic.

const std = @import("std");
const parser = @import("parser.zig");
const Viewport = @import("style.zig").Viewport;

pub const Length = union(enum) {
    auto,
    value: struct { px: f32 = 0, percent: f32 = 0 },

    pub const zero: Length = .{ .value = .{} };

    pub fn px(v: f32) Length {
        return .{ .value = .{ .px = v } };
    }

    /// Used value in pixels, with `auto` as zero.
    pub fn resolve(l: Length, base: f32) f32 {
        return l.resolveOrNull(base) orelse 0;
    }

    /// Null for `auto`.
    pub fn resolveOrNull(l: Length, base: f32) ?f32 {
        return switch (l) {
            .auto => null,
            .value => |v| if (v.percent == 0) v.px else v.px + v.percent / 100 * base,
        };
    }
};

/// What relative units resolve against.
pub const Units = struct {
    em: f32,
    rem: f32,
    viewport: Viewport,
};

pub fn isWideKeyword(value: []const u8) bool {
    for ([_][]const u8{ "inherit", "initial", "unset", "revert", "revert-layer" }) |k| {
        if (std.ascii.eqlIgnoreCase(value, k)) return true;
    }
    return false;
}

/// Parses a length, percentage, or math function. Unitless numbers other than
/// zero are rejected.
pub fn parseLength(text: []const u8, units: Units) ?Length {
    var e: Evaluator = .{ .text = parser.trim(text), .units = units };
    const v = e.unary(0) orelse return null;
    if (e.pos != e.text.len) return null;
    if (v.number != 0 or !std.math.isFinite(v.px) or !std.math.isFinite(v.percent)) return null;
    const limit = 1e7; // Keeps layout arithmetic well inside f32 and i32 range.
    return .{ .value = .{ .px = std.math.clamp(v.px, -limit, limit), .percent = std.math.clamp(v.percent, -limit, limit) } };
}

/// A linear combination; at most one of `number` and the lengths is in use.
const Term = struct {
    number: f32 = 0,
    px: f32 = 0,
    percent: f32 = 0,

    fn add(a: Term, b: Term, sign: f32) Term {
        return .{ .number = a.number + sign * b.number, .px = a.px + sign * b.px, .percent = a.percent + sign * b.percent };
    }
    fn scale(a: Term, k: f32) Term {
        return .{ .number = a.number * k, .px = a.px * k, .percent = a.percent * k };
    }
    fn isNumber(a: Term) bool {
        return a.px == 0 and a.percent == 0;
    }
};

const Evaluator = struct {
    text: []const u8,
    pos: usize = 0,
    units: Units,

    fn skip(e: *Evaluator) void {
        while (e.pos < e.text.len and std.ascii.isWhitespace(e.text[e.pos])) e.pos += 1;
    }

    fn peek(e: *Evaluator) u8 {
        return if (e.pos < e.text.len) e.text[e.pos] else 0;
    }

    fn sum(e: *Evaluator, depth: usize) ?Term {
        var left = e.product(depth) orelse return null;
        while (true) {
            e.skip();
            const op = e.peek();
            if (op != '+' and op != '-') return left;
            e.pos += 1;
            left = left.add(e.product(depth) orelse return null, if (op == '+') 1 else -1);
        }
    }

    fn product(e: *Evaluator, depth: usize) ?Term {
        e.skip();
        var left = e.unary(depth) orelse return null;
        while (true) {
            e.skip();
            const op = e.peek();
            if (op != '*' and op != '/') return left;
            e.pos += 1;
            e.skip();
            const right = e.unary(depth) orelse return null;
            if (op == '/') {
                if (!right.isNumber() or right.number == 0) return null;
                left = left.scale(1 / right.number);
            } else if (right.isNumber()) {
                left = left.scale(right.number);
            } else if (left.isNumber()) {
                left = right.scale(left.number);
            } else return null;
        }
    }

    fn unary(e: *Evaluator, depth: usize) ?Term {
        if (depth > 16) return null;
        if (e.peek() == '(') {
            e.pos += 1;
            return e.closed(depth);
        }
        if (std.ascii.isAlphabetic(e.peek())) return e.function(depth);
        return e.dimension();
    }

    fn closed(e: *Evaluator, depth: usize) ?Term {
        const v = e.sum(depth + 1) orelse return null;
        e.skip();
        if (e.peek() != ')') return null;
        e.pos += 1;
        return v;
    }

    fn function(e: *Evaluator, depth: usize) ?Term {
        const open = std.mem.findScalarPos(u8, e.text, e.pos, '(') orelse return null;
        const name = e.text[e.pos..open];
        e.pos = open + 1;
        if (std.ascii.eqlIgnoreCase(name, "calc")) return e.closed(depth);
        const Name = enum { min, max, clamp };
        const which = std.meta.stringToEnum(Name, name) orelse return null;
        var args: [8]Term = undefined;
        var n: usize = 0;
        while (n < args.len) {
            args[n] = e.sum(depth + 1) orelse return null;
            n += 1;
            e.skip();
            const c = e.peek();
            e.pos += 1;
            if (c == ')') break;
            if (c != ',') return null;
        } else return null;
        if (which == .clamp) {
            if (n != 3) return null;
            return e.larger(args[0], e.smaller(args[1], args[2]));
        }
        var best = args[0];
        for (args[1..n]) |a| best = if (which == .min) e.smaller(best, a) else e.larger(best, a);
        return best;
    }

    /// Percentages have no base yet, so comparisons approximate it with the
    /// viewport width, which is right for the usual `min(100%, 40rem)`.
    fn magnitude(e: *Evaluator, t: Term) f32 {
        return t.number + t.px + t.percent / 100 * e.units.viewport.width;
    }
    fn smaller(e: *Evaluator, a: Term, b: Term) Term {
        return if (e.magnitude(a) <= e.magnitude(b)) a else b;
    }
    fn larger(e: *Evaluator, a: Term, b: Term) Term {
        return if (e.magnitude(a) >= e.magnitude(b)) a else b;
    }

    fn dimension(e: *Evaluator) ?Term {
        const start = e.pos;
        if (e.peek() == '+' or e.peek() == '-') e.pos += 1;
        while (std.ascii.isDigit(e.peek()) or e.peek() == '.') e.pos += 1;
        // An exponent, but not the start of "em" or "ex".
        if (std.ascii.toLower(e.peek()) == 'e' and e.pos + 1 < e.text.len) {
            const c = e.text[e.pos + 1];
            if (std.ascii.isDigit(c) or ((c == '-' or c == '+') and e.pos + 2 < e.text.len and std.ascii.isDigit(e.text[e.pos + 2]))) {
                e.pos += 2;
                while (std.ascii.isDigit(e.peek())) e.pos += 1;
            }
        }
        const n = std.fmt.parseFloat(f32, e.text[start..e.pos]) catch return null;
        const unit_start = e.pos;
        while (std.ascii.isAlphabetic(e.peek()) or e.peek() == '%') e.pos += 1;
        const unit = e.text[unit_start..e.pos];
        if (unit.len == 0) return .{ .number = n };
        if (std.mem.eql(u8, unit, "%")) return .{ .percent = n };
        const Unit = enum { px, em, rem, ex, ch, pt, pc, in, cm, mm, q, vw, vh, vmin, vmax, dvw, dvh, svw, svh, lvw, lvh };
        var buf: [4]u8 = undefined;
        if (unit.len > buf.len) return null;
        const u = e.units;
        const factor: f32 = switch (std.meta.stringToEnum(Unit, std.ascii.lowerString(&buf, unit)) orelse return null) {
            .px => 1,
            .em => u.em,
            .rem => u.rem,
            .ex, .ch => u.em / 2,
            .pt => 96.0 / 72.0,
            .pc => 16,
            .in => 96,
            .cm => 96.0 / 2.54,
            .mm => 96.0 / 25.4,
            .q => 96.0 / 101.6,
            .vw, .dvw, .svw, .lvw => u.viewport.width / 100,
            .vh, .dvh, .svh, .lvh => u.viewport.height / 100,
            .vmin => @min(u.viewport.width, u.viewport.height) / 100,
            .vmax => @max(u.viewport.width, u.viewport.height) / 100,
        };
        return .{ .px = n * factor };
    }
};

test parseLength {
    const units: Units = .{ .em = 10, .rem = 16, .viewport = .{ .width = 1000, .height = 500 } };
    const Case = struct { []const u8, ?f32 };
    for ([_]Case{
        .{ "0", 0 },                       .{ "12px", 12 },             .{ "-.5em", -5 },
        .{ "2REM", 32 },                   .{ "72pt", 96 },             .{ "50%", 100 },
        .{ "10vw", 100 },                  .{ "1e1px", 10 },            .{ "5", null },
        .{ "px", null },                   .{ "1px 2px", null },        .{ "calc(100% - 2 * (10px + 1em))", 160 },
        .{ "calc(10px / 0)", null },       .{ "min(100%, 30px)", 30 },  .{ "clamp(1px, 50vw, 20px)", 20 },
        .{ "calc(1px * 2px)", null },      .{ "calc(5)", null },        .{ "max(1em, 3px)", 10 },
    }) |case| {
        const got = if (parseLength(case[0], units)) |l| l.resolve(200) else null;
        std.testing.expectEqual(case[1], got) catch |err| {
            std.debug.print("length: {s}\n", .{case[0]});
            return err;
        };
    }
}
