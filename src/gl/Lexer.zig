const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Token = struct { kind: enum { word, int, uint, float, symbol, end }, text: []const u8, line: u32, spaced: bool = false };

const Macro = struct { parameters: ?[]const []const u8, body: []const Token };

const Lexer = @This();

arena: Allocator,
out: std.ArrayList(Token) = .empty,
macros: std.StringHashMapUnmanaged(Macro) = .empty,
message: []const u8 = "",
line: u32 = 1,
version: u32 = 100,
may_be_modern: bool = false,

pub const Error = error{ OutOfMemory, BadShader };

pub fn fail(l: *Lexer, line: u32, comptime format: []const u8, args: anytype) Error {
    l.message = try std.fmt.allocPrint(l.arena, "ERROR: 0:{d}: " ++ format ++ "\n", .{line} ++ args);
    return error.BadShader;
}

const symbols = [_][]const u8{ "<<=", ">>=", "++", "--", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<=", ">=", "==", "!=", "&&", "||", "^^", "<<", ">>" };

fn scan(l: *Lexer, text: []const u8, line: u32, to: *std.ArrayList(Token)) Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == 0x0b or c == 0x0c) {
            i += 1;
            continue;
        }
        const start = i;
        const spaced = i > 0 and std.ascii.isWhitespace(text[i - 1]);
        if (std.ascii.isAlphabetic(c) or c == '_') {
            while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
            try to.append(l.arena, .{ .kind = .word, .text = text[start..i], .line = line, .spaced = spaced });
        } else if (std.ascii.isDigit(c) or (c == '.' and i + 1 < text.len and std.ascii.isDigit(text[i + 1]))) {
            var is_float = false;
            if (c == '0' and i + 1 < text.len and (text[i + 1] | 32) == 'x') {
                i += 2;
                while (i < text.len and std.ascii.isHex(text[i])) i += 1;
            } else {
                while (i < text.len) : (i += 1) switch (text[i]) {
                    '0'...'9' => {},
                    '.' => is_float = true,
                    'e', 'E' => {
                        is_float = true;
                        if (i + 1 < text.len and (text[i + 1] == '+' or text[i + 1] == '-')) i += 1;
                    },
                    else => break,
                };
            }
            const suffix = if (l.version == 300 and i < text.len) text[i] | 32 else 0;
            const is_unsigned = !is_float and suffix == 'u';
            try to.append(l.arena, .{ .kind = if (is_float) .float else if (is_unsigned) .uint else .int, .text = text[start..i], .line = line, .spaced = spaced });
            if (is_unsigned or (is_float and suffix == 'f')) i += 1;
            if (i < text.len and std.ascii.isAlphabetic(text[i])) return l.fail(line, "'{s}' : invalid number", .{text[start .. i + 1]});
        } else {
            const n = for (symbols) |s| {
                if (std.mem.startsWith(u8, text[i..], s)) break s.len;
            } else 1;
            if (std.mem.findScalar(u8, "+-*/%<>=!&|^~?:;,.()[]{}#", c) == null) return l.fail(line, "'{c}' : invalid character", .{c});
            i += n;
            try to.append(l.arena, .{ .kind = .symbol, .text = text[start..i], .line = line, .spaced = spaced });
        }
    }
}

fn expand(l: *Lexer, tokens: []const Token, to: *std.ArrayList(Token), hidden: []const []const u8) Error!void {
    if (hidden.len > 64) return l.fail(l.line, "macros are nested too deeply", .{});
    var i: usize = 0;
    outer: while (i < tokens.len) : (i += 1) {
        const t = tokens[i];
        const macro = if (t.kind == .word) l.macros.get(t.text) else null;
        if (std.mem.eql(u8, t.text, "__LINE__")) {
            try to.append(l.arena, .{ .kind = .int, .text = try std.fmt.allocPrint(l.arena, "{d}", .{t.line}), .line = t.line });
            continue;
        }
        const m = macro orelse {
            try to.append(l.arena, t);
            continue;
        };
        for (hidden) |h| if (std.mem.eql(u8, h, t.text)) {
            try to.append(l.arena, t);
            continue :outer;
        };
        var body: std.ArrayList(Token) = .empty;
        if (m.parameters) |parameters| {
            if (i + 1 >= tokens.len or !std.mem.eql(u8, tokens[i + 1].text, "(")) {
                try to.append(l.arena, t);
                continue;
            }
            var arguments: std.ArrayList([]const Token) = .empty;
            var depth: usize = 0;
            var from = i + 2;
            var j = i + 1;
            while (true) : (j += 1) {
                if (j >= tokens.len) return l.fail(t.line, "'{s}' : unterminated macro call", .{t.text});
                const s = tokens[j].text;
                if (std.mem.eql(u8, s, "(")) depth += 1;
                if (std.mem.eql(u8, s, ")")) depth -= 1;
                if (depth == 0 or (depth == 1 and std.mem.eql(u8, s, ","))) {
                    var argument: std.ArrayList(Token) = .empty;
                    try l.expand(tokens[from..j], &argument, hidden);
                    try arguments.append(l.arena, argument.items);
                    from = j + 1;
                }
                if (depth == 0) break;
            }
            i = j;
            if (arguments.items.len != parameters.len and !(parameters.len == 0 and arguments.items.len == 1)) return l.fail(t.line, "'{s}' : wrong number of macro arguments", .{t.text});
            for (m.body) |x| {
                const k = for (parameters, 0..) |p, k| {
                    if (std.mem.eql(u8, p, x.text)) break k;
                } else null;
                if (k) |n| try body.appendSlice(l.arena, arguments.items[n]) else try body.append(l.arena, x);
            }
        } else try body.appendSlice(l.arena, m.body);
        for (body.items) |*x| x.line = t.line;
        try l.expand(body.items, to, try std.mem.concat(l.arena, []const u8, &.{ hidden, &.{t.text} }));
    }
}

const Condition = struct {
    l: *Lexer,
    tokens: []const Token,
    at: usize = 0,

    fn take(c: *Condition, text: []const u8) bool {
        if (c.at >= c.tokens.len or !std.mem.eql(u8, c.tokens[c.at].text, text)) return false;
        c.at += 1;
        return true;
    }

    fn primary(c: *Condition) Error!i64 {
        if (c.take("!")) return @intFromBool(try c.primary() == 0);
        if (c.take("-")) return -%try c.primary();
        if (c.take("+")) return c.primary();
        if (c.take("~")) return ~try c.primary();
        if (c.take("(")) {
            const v = try c.binary(0);
            if (!c.take(")")) return c.l.fail(c.l.line, "'#if' : expected ')'", .{});
            return v;
        }
        if (c.at >= c.tokens.len) return c.l.fail(c.l.line, "'#if' : expected a value", .{});
        const t = c.tokens[c.at];
        c.at += 1;
        if (t.kind == .int or t.kind == .uint) return std.fmt.parseInt(i64, t.text, 0) catch 0;
        if (t.kind == .word) return 0;
        return c.l.fail(t.line, "'{s}' : unexpected in '#if'", .{t.text});
    }

    const levels = [_][]const []const u8{ &.{"||"}, &.{"&&"}, &.{"|"}, &.{"^"}, &.{"&"}, &.{ "==", "!=" }, &.{ "<=", ">=", "<", ">" }, &.{ "<<", ">>" }, &.{ "+", "-" }, &.{ "*", "/", "%" } };

    fn binary(c: *Condition, level: usize) Error!i64 {
        if (level == levels.len) return c.primary();
        var a = try c.binary(level + 1);
        outer: while (true) {
            for (levels[level]) |s| if (c.take(s)) {
                const v = try c.binary(level + 1);
                const eql = std.mem.eql;
                a = if (eql(u8, s, "||")) @intFromBool(a != 0 or v != 0) else if (eql(u8, s, "&&")) @intFromBool(a != 0 and v != 0) else if (eql(u8, s, "|")) a | v else if (eql(u8, s, "^")) a ^ v else if (eql(u8, s, "&")) a & v else if (eql(u8, s, "==")) @intFromBool(a == v) else if (eql(u8, s, "!=")) @intFromBool(a != v) else if (eql(u8, s, "<=")) @intFromBool(a <= v) else if (eql(u8, s, ">=")) @intFromBool(a >= v) else if (eql(u8, s, "<")) @intFromBool(a < v) else if (eql(u8, s, ">")) @intFromBool(a > v) else if (eql(u8, s, "<<")) a << @intCast(v & 63) else if (eql(u8, s, ">>")) a >> @intCast(v & 63) else if (eql(u8, s, "+")) a +% v else if (eql(u8, s, "-")) a -% v else if (eql(u8, s, "*")) a *% v else if (v == 0 or v == -1) return c.l.fail(c.l.line, "'{s}' : bad divisor in '#if'", .{s}) else if (eql(u8, s, "/")) @divTrunc(a, v) else @rem(a, v);
                continue :outer;
            };
            return a;
        }
    }
};

fn evaluate(l: *Lexer, tokens: []const Token) Error!bool {
    var plain: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < tokens.len) : (i += 1) {
        if (!std.mem.eql(u8, tokens[i].text, "defined")) {
            try plain.append(l.arena, tokens[i]);
            continue;
        }
        const wrapped = i + 1 < tokens.len and std.mem.eql(u8, tokens[i + 1].text, "(");
        i += if (wrapped) 2 else 1;
        if (i >= tokens.len) return l.fail(l.line, "'defined' : expected a name", .{});
        try plain.append(l.arena, .{ .kind = .int, .text = if (l.macros.contains(tokens[i].text)) "1" else "0", .line = l.line });
        if (wrapped) i += 1;
    }
    var expanded: std.ArrayList(Token) = .empty;
    try l.expand(plain.items, &expanded, &.{});
    var c: Condition = .{ .l = l, .tokens = expanded.items };
    const v = try c.binary(0);
    if (c.at != c.tokens.len) return l.fail(l.line, "'{s}' : unexpected in '#if'", .{c.tokens[c.at].text});
    return v != 0;
}

pub fn define(l: *Lexer, name: []const u8, value: []const u8) Error!void {
    const body = try l.arena.dupe(Token, &.{.{ .kind = .int, .text = value, .line = 0 }});
    try l.macros.put(l.arena, name, .{ .parameters = null, .body = body });
}

pub fn run(l: *Lexer, source: []const u8) Error![]const Token {
    const clean = try l.arena.dupe(u8, source);
    var i: usize = 0;
    while (i < clean.len) {
        if (clean[i] == '\\') {
            var end = i + 1;
            if (end < clean.len and clean[end] == '\r') end += 1;
            if (end < clean.len and clean[end] == '\n') @memset(clean[i .. end + 1], ' ');
            i += 1;
        } else if (std.mem.startsWith(u8, clean[i..], "//")) {
            while (i < clean.len and clean[i] != '\n') : (i += 1) clean[i] = ' ';
        } else if (std.mem.startsWith(u8, clean[i..], "/*")) {
            const end = if (std.mem.findPos(u8, clean, i + 2, "*/")) |e| e + 2 else return l.fail(1, "unterminated comment", .{});
            while (i < end) : (i += 1) if (clean[i] != '\n') {
                clean[i] = ' ';
            };
        } else i += 1;
    }
    const State = struct { on: bool, taken: bool, outer: bool };
    var states: std.ArrayList(State) = .empty;
    var pending: std.ArrayList(Token) = .empty;
    var lines = std.mem.splitScalar(u8, clean, '\n');
    var number: u32 = 0;
    while (lines.next()) |text| {
        number += 1;
        l.line = number;
        const on = states.items.len == 0 or states.items[states.items.len - 1].on;
        const trimmed = std.mem.trim(u8, text, " \t\r");
        if (trimmed.len == 0 or trimmed[0] != '#') {
            if (on) try l.scan(text, number, &pending);
            continue;
        }
        var line: std.ArrayList(Token) = .empty;
        const word_end = std.mem.findAny(u8, std.mem.trimStart(u8, trimmed[1..], " \t"), " \t(") orelse std.mem.trimStart(u8, trimmed[1..], " \t").len;
        const directive = std.mem.trimStart(u8, trimmed[1..], " \t")[0..word_end];
        const rest = std.mem.trimStart(u8, trimmed[1..], " \t")[word_end..];
        const eql = std.mem.eql;
        if (eql(u8, directive, "if") or eql(u8, directive, "ifdef") or eql(u8, directive, "ifndef")) {
            var yes = false;
            if (on) {
                try l.scan(rest, number, &line);
                if (eql(u8, directive, "if")) yes = try l.evaluate(line.items) else {
                    if (line.items.len == 0) return l.fail(number, "'#{s}' : expected a name", .{directive});
                    yes = l.macros.contains(line.items[0].text) == eql(u8, directive, "ifdef");
                }
            }
            try states.append(l.arena, .{ .on = on and yes, .taken = yes, .outer = on });
            continue;
        }
        if (eql(u8, directive, "elif") or eql(u8, directive, "else")) {
            if (states.items.len == 0) return l.fail(number, "'#{s}' : without '#if'", .{directive});
            const s = &states.items[states.items.len - 1];
            var yes = !s.taken;
            if (yes and s.outer and eql(u8, directive, "elif")) {
                try l.scan(rest, number, &line);
                yes = try l.evaluate(line.items);
            }
            s.on = s.outer and yes;
            s.taken = s.taken or yes;
            continue;
        }
        if (eql(u8, directive, "endif")) {
            if (states.pop() == null) return l.fail(number, "'#endif' : without '#if'", .{});
            continue;
        }
        if (!on) continue;
        if (eql(u8, directive, "define")) {
            try l.scan(rest, number, &line);
            if (line.items.len == 0 or line.items[0].kind != .word) return l.fail(number, "'#define' : expected a name", .{});
            try l.flush(&pending);
            var from: usize = 1;
            var parameters: ?[]const []const u8 = null;
            if (line.items.len > 1 and eql(u8, line.items[1].text, "(") and !line.items[1].spaced) {
                var names: std.ArrayList([]const u8) = .empty;
                from = 2;
                while (from < line.items.len and !eql(u8, line.items[from].text, ")")) : (from += 1) if (line.items[from].kind == .word) try names.append(l.arena, line.items[from].text);
                from = @min(from + 1, line.items.len);
                parameters = names.items;
            }
            try l.macros.put(l.arena, line.items[0].text, .{ .parameters = parameters, .body = line.items[from..] });
        } else if (eql(u8, directive, "undef")) {
            try l.flush(&pending);
            _ = l.macros.remove(std.mem.trim(u8, rest, " \t"));
        } else if (eql(u8, directive, "error")) {
            return l.fail(number, "'#error' :{s}", .{rest});
        } else if (eql(u8, directive, "version")) {
            const wanted = std.mem.trim(u8, rest, " \t");
            if (l.may_be_modern and eql(u8, wanted, "300 es")) {
                if (pending.items.len > 0 or l.out.items.len > 0) return l.fail(number, "#version directive must occur before anything else", .{});
                l.version = 300;
                try l.define("__VERSION__", "300");
                for ([_][]const u8{ "GL_OES_standard_derivatives", "GL_EXT_shader_texture_lod" }) |n| _ = l.macros.remove(n);
            } else if (!eql(u8, wanted, "100")) return l.fail(number, "'{s}' : version number not supported", .{std.mem.trim(u8, rest, " \t")});
        } else if (!eql(u8, directive, "extension") and !eql(u8, directive, "pragma") and !eql(u8, directive, "line") and directive.len > 0) {
            return l.fail(number, "'{s}' : invalid directive name", .{directive});
        }
    }
    if (states.items.len > 0) return l.fail(number, "unterminated '#if'", .{});
    try l.flush(&pending);
    try l.out.append(l.arena, .{ .kind = .end, .text = "end of file", .line = number });
    return l.out.items;
}

fn flush(l: *Lexer, pending: *std.ArrayList(Token)) Error!void {
    try l.expand(pending.items, &l.out, &.{});
    pending.* = .empty;
}
