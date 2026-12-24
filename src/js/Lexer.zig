const std = @import("std");
const Allocator = std.mem.Allocator;

const Lexer = @This();

arena: Allocator,
source: []const u8,
pos: usize = 0,
token: Token = .{},
message: []const u8 = "Invalid or unexpected token",

pub const Error = error{ OutOfMemory, SyntaxError };

pub const Tag = enum {
    eof,
    identifier,
    private_name,
    number,
    bigint,
    string,
    template,
    // zig fmt: off
    l_paren, r_paren, l_bracket, r_bracket, l_brace, r_brace,
    dot, ellipsis, question_dot, semicolon, comma, colon, question, arrow,
    lt, gt, le, ge, eq, ne, seq, sne,
    plus, minus, star, slash, percent, star_star, plus_plus, minus_minus,
    shl, shr, ushr, amp, pipe, caret, bang, tilde, amp_amp, pipe_pipe, question_question,
    assign, plus_assign, minus_assign, star_assign, slash_assign, percent_assign, star_star_assign,
    shl_assign, shr_assign, ushr_assign, amp_assign, pipe_assign, caret_assign,
    amp_amp_assign, pipe_pipe_assign, question_question_assign,
    kw_break, kw_case, kw_catch, kw_class, kw_const, kw_continue, kw_debugger, kw_default, kw_delete,
    kw_do, kw_else, kw_enum, kw_export, kw_extends, kw_false, kw_finally, kw_for, kw_function, kw_if,
    kw_import, kw_in, kw_instanceof, kw_new, kw_null, kw_return, kw_super, kw_switch, kw_this, kw_throw,
    kw_true, kw_try, kw_typeof, kw_var, kw_void, kw_while, kw_with, kw_,
    // zig fmt: on

    pub fn isKeyword(t: Tag) bool {
        return @backingInt(t) >= @backingInt(Tag.kw_break);
    }
};

pub const Token = struct {
    tag: Tag = .eof,
    start: u32 = 0,
    end: u32 = 0,
    newline_before: bool = false,
    escaped: bool = false,
    legacy_octal: bool = false,
    text: []const u8 = "",
    cooked: ?[]const u8 = null,
    template_tail: bool = false,
    number: f64 = 0,
};

const keywords = blk: {
    @setEvalBranchQuota(20000);
    const fields = @typeInfo(Tag).@"enum".field_names;
    var list: [64]struct { []const u8, Tag } = undefined;
    var n = 0;
    for (fields) |name| if (std.mem.startsWith(u8, name, "kw_")) {
        list[n] = .{ name[3..], @field(Tag, name) };
        n += 1;
    };
    const final = list[0..n].*;
    break :blk std.StaticStringMap(Tag).initComptime(final);
};

fn fail(l: *Lexer, message: []const u8) Error {
    l.message = message;
    return error.SyntaxError;
}

fn peek(l: *const Lexer, offset: usize) u8 {
    return if (l.pos + offset < l.source.len) l.source[l.pos + offset] else 0;
}

pub fn isIdentifierStart(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '$', '_', '\\', 0x80...0xFF => true,
        else => false,
    };
}

pub fn isIdentifierPart(c: u8) bool {
    return isIdentifierStart(c) or (c >= '0' and c <= '9');
}

fn skipSpace(l: *Lexer) Error!bool {
    var newline = l.pos == 0;
    while (l.pos < l.source.len) switch (l.source[l.pos]) {
        ' ', '\t', 0x0B, 0x0C => l.pos += 1,
        '\n', '\r' => {
            newline = true;
            l.pos += 1;
        },
        '/' => switch (l.peek(1)) {
            '/' => l.skipLine(),
            '*' => {
                const end = std.mem.findPos(u8, l.source, l.pos + 2, "*/") orelse return l.fail("Unterminated comment");
                const text = l.source[l.pos..end];
                if (std.mem.findAny(u8, text, "\r\n") != null or std.mem.find(u8, text, "\u{2028}") != null or
                    std.mem.find(u8, text, "\u{2029}") != null) newline = true;
                l.pos = end + 2;
            },
            else => return newline,
        },
        '<' => if (std.mem.startsWith(u8, l.source[l.pos..], "<!--")) l.skipLine() else return newline,
        '-' => if (newline and std.mem.startsWith(u8, l.source[l.pos..], "-->")) l.skipLine() else return newline,
        '#' => if (l.pos == 0 and l.peek(1) == '!') l.skipLine() else return newline,
        0xC2, 0xE1, 0xE2, 0xE3, 0xEF => {
            const len = std.unicode.utf8ByteSequenceLength(l.source[l.pos]) catch return newline;
            if (l.pos + len > l.source.len) return newline;
            switch (std.unicode.utf8Decode(l.source[l.pos..][0..len]) catch return newline) {
                0x2028, 0x2029 => newline = true,
                0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000, 0xFEFF => {},
                else => return newline,
            }
            l.pos += len;
        },
        else => return newline,
    };
    return newline;
}

fn skipLine(l: *Lexer) void {
    while (l.pos < l.source.len) : (l.pos += 1) {
        const c = l.source[l.pos];
        if (c == '\n' or c == '\r') return;
        if (c == 0xE2 and l.peek(1) == 0x80 and (l.peek(2) == 0xA8 or l.peek(2) == 0xA9)) return;
    }
}

pub fn next(l: *Lexer) Error!void {
    const newline = try l.skipSpace();
    l.token = .{ .start = @intCast(l.pos), .newline_before = newline };
    try l.scan();
    l.token.end = @intCast(l.pos);
}

fn take(l: *Lexer, tag: Tag, len: usize) void {
    l.token.tag = tag;
    l.pos += len;
}

fn scan(l: *Lexer) Error!void {
    if (l.pos >= l.source.len) return;
    const c = l.source[l.pos];
    const c1 = l.peek(1);
    const c2 = l.peek(2);
    switch (c) {
        'a'...'z', 'A'...'Z', '$', '_', '\\', 0x80...0xFF => try l.scanIdentifier(),
        '0'...'9' => try l.scanNumber(),
        '"', '\'' => try l.scanString(c),
        '`' => {
            l.pos += 1;
            try l.scanTemplate();
        },
        '#' => {
            l.pos += 1;
            if (!isIdentifierStart(c1)) return l.fail("Invalid or unexpected token");
            try l.scanIdentifier();
            l.token.tag = .private_name;
        },
        '(' => l.take(.l_paren, 1),
        ')' => l.take(.r_paren, 1),
        '[' => l.take(.l_bracket, 1),
        ']' => l.take(.r_bracket, 1),
        '{' => l.take(.l_brace, 1),
        '}' => l.take(.r_brace, 1),
        ';' => l.take(.semicolon, 1),
        ',' => l.take(.comma, 1),
        ':' => l.take(.colon, 1),
        '~' => l.take(.tilde, 1),
        '.' => if (c1 >= '0' and c1 <= '9') try l.scanNumber() else if (c1 == '.' and c2 == '.') l.take(.ellipsis, 3) else l.take(.dot, 1),
        '?' => if (c1 == '?') {
            if (c2 == '=') l.take(.question_question_assign, 3) else l.take(.question_question, 2);
        } else if (c1 == '.' and !(c2 >= '0' and c2 <= '9')) l.take(.question_dot, 2) else l.take(.question, 1),
        '=' => if (c1 == '=') {
            if (c2 == '=') l.take(.seq, 3) else l.take(.eq, 2);
        } else if (c1 == '>') l.take(.arrow, 2) else l.take(.assign, 1),
        '!' => if (c1 == '=') {
            if (c2 == '=') l.take(.sne, 3) else l.take(.ne, 2);
        } else l.take(.bang, 1),
        '+' => if (c1 == '+') l.take(.plus_plus, 2) else if (c1 == '=') l.take(.plus_assign, 2) else l.take(.plus, 1),
        '-' => if (c1 == '-') l.take(.minus_minus, 2) else if (c1 == '=') l.take(.minus_assign, 2) else l.take(.minus, 1),
        '*' => if (c1 == '*') {
            if (c2 == '=') l.take(.star_star_assign, 3) else l.take(.star_star, 2);
        } else if (c1 == '=') l.take(.star_assign, 2) else l.take(.star, 1),
        '/' => if (c1 == '=') l.take(.slash_assign, 2) else l.take(.slash, 1),
        '%' => if (c1 == '=') l.take(.percent_assign, 2) else l.take(.percent, 1),
        '<' => if (c1 == '<') {
            if (c2 == '=') l.take(.shl_assign, 3) else l.take(.shl, 2);
        } else if (c1 == '=') l.take(.le, 2) else l.take(.lt, 1),
        '>' => if (c1 == '>') {
            if (c2 == '>') {
                if (l.peek(3) == '=') l.take(.ushr_assign, 4) else l.take(.ushr, 3);
            } else if (c2 == '=') l.take(.shr_assign, 3) else l.take(.shr, 2);
        } else if (c1 == '=') l.take(.ge, 2) else l.take(.gt, 1),
        '&' => if (c1 == '&') {
            if (c2 == '=') l.take(.amp_amp_assign, 3) else l.take(.amp_amp, 2);
        } else if (c1 == '=') l.take(.amp_assign, 2) else l.take(.amp, 1),
        '|' => if (c1 == '|') {
            if (c2 == '=') l.take(.pipe_pipe_assign, 3) else l.take(.pipe_pipe, 2);
        } else if (c1 == '=') l.take(.pipe_assign, 2) else l.take(.pipe, 1),
        '^' => if (c1 == '=') l.take(.caret_assign, 2) else l.take(.caret, 1),
        else => return l.fail("Invalid or unexpected token"),
    }
}

fn scanIdentifier(l: *Lexer) Error!void {
    const start = l.pos;
    while (l.pos < l.source.len and isIdentifierPart(l.source[l.pos])) : (l.pos += 1) {
        const c = l.source[l.pos];
        if (c == '\\') return l.scanEscapedIdentifier(start);
        if (c >= 0x80 and l.spaceHere()) break;
    }
    l.token.text = l.source[start..l.pos];
    if (l.token.text.len == 0) return l.fail("Invalid or unexpected token");
    l.token.tag = keywords.get(l.token.text) orelse .identifier;
}

fn spaceHere(l: *Lexer) bool {
    const len = std.unicode.utf8ByteSequenceLength(l.source[l.pos]) catch return false;
    if (l.pos + len > l.source.len) return false;
    return switch (std.unicode.utf8Decode(l.source[l.pos..][0..len]) catch return false) {
        0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

fn scanEscapedIdentifier(l: *Lexer, start: usize) Error!void {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(l.arena, l.source[start..l.pos]);
    while (l.pos < l.source.len and isIdentifierPart(l.source[l.pos])) {
        if (l.source[l.pos] == '\\') {
            if (l.peek(1) != 'u') return l.fail("Invalid Unicode escape sequence");
            l.pos += 2;
            const code = try l.scanUnicodeEscape() orelse return l.fail("Invalid Unicode escape sequence");
            const valid = if (code < 0x80) isIdentifierPart(@intCast(code)) and code != '\\' and
                (out.items.len > 0 or !std.ascii.isDigit(@intCast(code))) else code < 0xD800 or code > 0xDFFF;
            if (!valid) return l.fail("Invalid Unicode escape sequence");
            try appendCodePoint(l.arena, &out, code);
        } else {
            if (l.source[l.pos] >= 0x80 and l.spaceHere()) break;
            try out.append(l.arena, l.source[l.pos]);
            l.pos += 1;
        }
    }
    l.token.text = out.items;
    l.token.escaped = true;
    l.token.tag = if (keywords.has(out.items)) .kw_ else .identifier;
}

fn scanUnicodeEscape(l: *Lexer) Error!?u21 {
    if (l.peek(0) == '{') {
        l.pos += 1;
        var code: u32 = 0;
        var digits: usize = 0;
        while (l.peek(0) != '}') : (l.pos += 1) {
            code = code * 16 + (std.fmt.charToDigit(l.peek(0), 16) catch return null);
            if (code > 0x10FFFF) return null;
            digits += 1;
        }
        l.pos += 1;
        return if (digits == 0) null else @intCast(code);
    }
    return l.scanHex(4);
}

fn scanHex(l: *Lexer, count: usize) ?u21 {
    var code: u21 = 0;
    for (0..count) |i| code = code * 16 + (std.fmt.charToDigit(l.peek(i), 16) catch return null);
    l.pos += count;
    return code;
}

pub fn appendCodePoint(gpa: Allocator, out: *std.ArrayList(u8), code: u21) Allocator.Error!void {
    if (code >= 0xDC00 and code <= 0xDFFF and out.items.len >= 3) {
        const tail = out.items[out.items.len - 3 ..];
        if (tail[0] == 0xED and tail[1] >= 0xA0 and tail[1] <= 0xAF) {
            const high: u21 = 0xD000 | @as(u21, tail[1] & 0x3F) << 6 | (tail[2] & 0x3F);
            out.shrinkRetainingCapacity(out.items.len - 3);
            return appendCodePoint(gpa, out, 0x10000 + ((high - 0xD800) << 10) + (code - 0xDC00));
        }
    }
    var buffer: [4]u8 = undefined;
    const len = std.unicode.wtf8Encode(code, &buffer) catch unreachable;
    try out.appendSlice(gpa, buffer[0..len]);
}

fn scanNumber(l: *Lexer) Error!void {
    l.token.tag = .number;
    const start = l.pos;
    if (l.source[l.pos] == '0') {
        const base: u8 = switch (l.peek(1)) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 10,
        };
        if (base != 10) {
            l.pos += 2;
            const digits = l.pos;
            var value: f64 = 0;
            while (true) : (l.pos += 1) {
                if (l.peek(0) == '_') {
                    if (l.pos == digits or l.peek(1) == '_' or std.fmt.charToDigit(l.peek(1), base) == error.InvalidCharacter) return l.fail("Invalid numeric separator");
                    continue;
                }
                value = value * @as(f64, @floatFromInt(base)) + @as(f64, @floatFromInt(std.fmt.charToDigit(l.peek(0), base) catch break));
            }
            if (l.pos == digits) return l.fail("Invalid or unexpected token");
            const text = try l.withoutSeparators(l.source[start..l.pos]);
            if (l.peek(0) == 'n') return l.finishBigInt(text);
            l.token.number = if (text.len - 2 <= 12) value else parseRadix(text[2..], base);
            return l.checkAfterNumber();
        }
        if (std.ascii.isDigit(l.peek(1))) {
            l.token.legacy_octal = true;
            var octal = true;
            while (std.ascii.isDigit(l.peek(0))) : (l.pos += 1) if (l.peek(0) >= '8') {
                octal = false;
            };
            if (octal) {
                l.token.number = parseRadix(l.source[start..l.pos], 8);
                return l.checkAfterNumber();
            }
        }
    }
    try l.scanDigits();
    if (l.peek(0) == 'n' and !l.token.legacy_octal) return l.finishBigInt(try l.withoutSeparators(l.source[start..l.pos]));
    if (l.peek(0) == '.') {
        l.pos += 1;
        if (l.peek(0) == '_') return l.fail("Invalid numeric separator");
        try l.scanDigits();
    }
    if (l.peek(0) | 0x20 == 'e') {
        l.pos += 1;
        if (l.peek(0) == '+' or l.peek(0) == '-') l.pos += 1;
        if (!std.ascii.isDigit(l.peek(0))) return l.fail("Invalid or unexpected token");
        try l.scanDigits();
    }
    const text = try l.withoutSeparators(l.source[start..l.pos]);
    l.token.number = std.fmt.parseFloat(f64, text) catch return l.fail("Invalid number");
    return l.checkAfterNumber();
}

pub fn parseRadix(digits: []const u8, base: u8) f64 {
    var value: f64 = 0;
    const radix: f64 = @floatFromInt(base);
    if (!std.math.isPowerOfTwo(base)) {
        for (digits) |c| value = value * radix + @as(f64, @floatFromInt(std.fmt.charToDigit(c, base) catch 0));
        return value;
    }
    var mantissa: u64 = 0;
    var exponent: i32 = 0;
    var sticky = false;
    const bits = std.math.log2_int(u8, base);
    for (digits) |c| {
        const digit = std.fmt.charToDigit(c, base) catch 0;
        var b: u8 = bits;
        while (b > 0) {
            b -= 1;
            const bit = digit >> @intCast(b) & 1;
            if (mantissa >> 62 == 0) mantissa = mantissa << 1 | bit else {
                exponent += 1;
                if (bit != 0) sticky = true;
            }
        }
    }
    if (sticky) mantissa |= 1;
    return std.math.ldexp(@as(f64, @floatFromInt(mantissa)), exponent);
}

fn finishBigInt(l: *Lexer, text: []const u8) Error!void {
    l.pos += 1;
    l.token.tag = .bigint;
    l.token.text = text;
    return l.checkAfterNumber();
}

fn checkAfterNumber(l: *Lexer) Error!void {
    if (l.pos < l.source.len and isIdentifierPart(l.source[l.pos]) and !(l.source[l.pos] >= 0x80 and l.spaceHere()))
        return l.fail("Identifier directly after number");
}

fn scanDigits(l: *Lexer) Error!void {
    while (true) : (l.pos += 1) {
        const c = l.peek(0);
        if (c == '_') {
            if (l.pos == 0 or !std.ascii.isDigit(l.source[l.pos - 1]) or !std.ascii.isDigit(l.peek(1))) return l.fail("Invalid numeric separator");
        } else if (!std.ascii.isDigit(c)) return;
    }
}

fn withoutSeparators(l: *Lexer, text: []const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, text, '_') == null) return text;
    const out = try l.arena.alloc(u8, text.len);
    var n: usize = 0;
    for (text) |c| if (c != '_') {
        out[n] = c;
        n += 1;
    };
    return out[0..n];
}

fn scanString(l: *Lexer, quote: u8) Error!void {
    l.token.tag = .string;
    l.pos += 1;
    const start = l.pos;
    while (l.pos < l.source.len) : (l.pos += 1) {
        const c = l.source[l.pos];
        if (c == quote) {
            l.token.text = l.source[start..l.pos];
            l.pos += 1;
            return;
        }
        if (c == '\\') break;
        if (c == '\n' or c == '\r') return l.fail("Invalid or unexpected token");
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(l.arena, l.source[start..l.pos]);
    l.token.escaped = true;
    while (l.pos < l.source.len) {
        const c = l.source[l.pos];
        l.pos += 1;
        if (c == quote) {
            l.token.text = out.items;
            return;
        }
        switch (c) {
            '\n', '\r' => break,
            '\\' => if (!try l.scanEscape(&out, false)) return l.fail("Invalid escape sequence"),
            else => try out.append(l.arena, c),
        }
    }
    return l.fail("Invalid or unexpected token");
}

fn scanEscape(l: *Lexer, out: *std.ArrayList(u8), in_template: bool) Error!bool {
    const c = l.peek(0);
    l.pos += 1;
    switch (c) {
        'n' => try out.append(l.arena, '\n'),
        't' => try out.append(l.arena, '\t'),
        'r' => try out.append(l.arena, '\r'),
        'b' => try out.append(l.arena, 0x08),
        'f' => try out.append(l.arena, 0x0C),
        'v' => try out.append(l.arena, 0x0B),
        '\r' => if (l.peek(0) == '\n') {
            l.pos += 1;
        },
        '\n' => {},
        'x' => try appendCodePoint(l.arena, out, l.scanHex(2) orelse return false),
        'u' => try appendCodePoint(l.arena, out, try l.scanUnicodeEscape() orelse return false),
        '0'...'7' => {
            if (c == '0' and !std.ascii.isDigit(l.peek(0))) {
                try out.append(l.arena, 0);
                return true;
            }
            if (in_template) return false;
            l.token.legacy_octal = true;
            var code: u21 = c - '0';
            var n: usize = 1;
            while (n < 3 and l.peek(0) >= '0' and l.peek(0) <= '7' and code * 8 + (l.peek(0) - '0') <= 255) : (n += 1) {
                code = code * 8 + (l.peek(0) - '0');
                l.pos += 1;
            }
            try appendCodePoint(l.arena, out, code);
        },
        '8', '9' => {
            if (in_template) return false;
            l.token.legacy_octal = true;
            try out.append(l.arena, c);
        },
        0xE2 => if (l.peek(0) == 0x80 and (l.peek(1) == 0xA8 or l.peek(1) == 0xA9)) {
            l.pos += 2;
        } else try out.append(l.arena, c),
        else => try out.append(l.arena, c),
    }
    return true;
}

pub fn scanTemplate(l: *Lexer) Error!void {
    l.token.tag = .template;
    const start = l.pos;
    var cooked: std.ArrayList(u8) = .empty;
    var valid = true;
    while (l.pos < l.source.len) {
        const c = l.source[l.pos];
        const tail = c == '`';
        if (tail or (c == '$' and l.peek(1) == '{')) {
            l.token.text = try l.normalizeNewlines(l.source[start..l.pos]);
            l.token.cooked = if (valid) cooked.items else null;
            l.token.template_tail = tail;
            l.pos += if (tail) 1 else 2;
            l.token.end = @intCast(l.pos);
            return;
        }
        l.pos += 1;
        switch (c) {
            '\\' => if (!try l.scanEscape(&cooked, true)) {
                valid = false;
            },
            '\r' => {
                if (l.peek(0) == '\n') l.pos += 1;
                try cooked.append(l.arena, '\n');
            },
            else => try cooked.append(l.arena, c),
        }
    }
    return l.fail("Unterminated template literal");
}

fn normalizeNewlines(l: *Lexer, text: []const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, text, '\r') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |c, i| {
        if (c == '\n' and i > 0 and text[i - 1] == '\r') continue;
        try out.append(l.arena, if (c == '\r') '\n' else c);
    }
    return out.items;
}

pub fn rescanRegExp(l: *Lexer) Error!struct { pattern: []const u8, flags: []const u8 } {
    l.pos = l.token.start + 1;
    const start = l.pos;
    var in_class = false;
    while (true) : (l.pos += 1) {
        if (l.pos >= l.source.len) return l.fail("Invalid regular expression: missing /");
        switch (l.source[l.pos]) {
            '\n', '\r' => return l.fail("Invalid regular expression: missing /"),
            '\\' => {
                l.pos += 1;
                if (l.peek(0) == '\n' or l.peek(0) == '\r') return l.fail("Invalid regular expression: missing /");
            },
            '[' => in_class = true,
            ']' => in_class = false,
            '/' => if (!in_class) break,
            else => {},
        }
    }
    const pattern = l.source[start..l.pos];
    l.pos += 1;
    const flags = l.pos;
    while (l.pos < l.source.len and isIdentifierPart(l.source[l.pos])) l.pos += 1;
    l.token.end = @intCast(l.pos);
    return .{ .pattern = pattern, .flags = l.source[flags..l.pos] };
}
