//! HTML tokenizer. Follows the WHATWG state machine's observable behaviour, but
//! is written as direct recursive scanning over a complete input buffer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const entities = @import("entities.zig");
const windows_1252 = @import("../net.zig").windows_1252;

const Tokenizer = @This();

arena: Allocator,
input: []const u8,
pos: usize = 0,
/// How to scan the next text run. Set by the tree builder after it inserts an
/// element with special content, and cleared when its end tag is found.
raw: ?Raw = null,

pub const Raw = struct {
    /// Tag name whose end tag terminates the raw text.
    end_tag: []const u8,
    /// RCDATA (title, textarea) decodes character references; RAWTEXT does not.
    decode: bool,
};

pub const Token = union(enum) {
    doctype: Doctype,
    start_tag: StartTag,
    end_tag: []const u8,
    comment: []const u8,
    text: []const u8,
    eof,

    pub const Doctype = struct { name: []const u8, quirks: bool };
    pub const StartTag = struct {
        name: []const u8,
        attributes: std.ArrayList(dom.Attribute),
        self_closing: bool,
    };
};

pub fn next(t: *Tokenizer) Allocator.Error!Token {
    if (t.raw) |raw| {
        t.raw = null;
        const end = t.findRawEnd(raw.end_tag);
        const text = t.input[t.pos..end];
        t.pos = end;
        if (text.len > 0) return .{ .text = if (raw.decode) try t.decode(text, false) else text };
    }
    if (t.pos >= t.input.len) return .eof;
    if (t.input[t.pos] == '<') if (try t.markup()) |token| return token;

    // A '<' that did not start markup is literal text, so begin the search past it.
    const start = t.pos;
    var end = start + 1;
    while (std.mem.findScalarPos(u8, t.input, end, '<')) |i| {
        if (i + 1 < t.input.len) switch (t.input[i + 1]) {
            'a'...'z', 'A'...'Z', '/', '!', '?' => {
                end = i;
                break;
            },
            else => {},
        };
        end = i + 1;
    } else end = t.input.len;
    t.pos = end;
    return .{ .text = try t.decode(t.input[start..end], false) };
}

/// Position of the `</name` that closes a raw text element, or end of input.
fn findRawEnd(t: *Tokenizer, name: []const u8) usize {
    var i = t.pos;
    while (std.mem.findPos(u8, t.input, i, "</")) |at| : (i = at + 2) {
        const rest = t.input[at + 2 ..];
        if (!std.ascii.startsWithIgnoreCase(rest, name)) continue;
        if (rest.len == name.len) return at;
        switch (rest[name.len]) {
            ' ', '\t', '\n', '\r', '\x0c', '/', '>' => return at,
            else => {},
        }
    }
    return t.input.len;
}

fn markup(t: *Tokenizer) Allocator.Error!?Token {
    const rest = t.input[t.pos + 1 ..];
    if (rest.len == 0) return null;
    switch (rest[0]) {
        'a'...'z', 'A'...'Z' => {
            t.pos += 1;
            return try t.startTag();
        },
        '/' => {
            if (rest.len < 2) return null;
            if (std.ascii.isAlphabetic(rest[1])) {
                t.pos += 2;
                return switch (try t.startTag()) {
                    .start_tag => |tag| .{ .end_tag = tag.name },
                    else => .eof,
                };
            }
            if (rest[1] == '>') { // "</>" is dropped entirely.
                t.pos += 3;
                return try t.next();
            }
            return t.bogusComment(2);
        },
        '!' => {
            if (std.mem.startsWith(u8, rest, "!--")) return t.comment();
            if (std.ascii.startsWithIgnoreCase(rest, "!doctype")) return try t.doctype();
            return t.bogusComment(2);
        },
        '?' => return t.bogusComment(1),
        else => return null,
    }
}

fn bogusComment(t: *Tokenizer, skip: usize) Token {
    const start = t.pos + skip;
    const end = std.mem.findScalarPos(u8, t.input, start, '>') orelse t.input.len;
    t.pos = @min(end + 1, t.input.len);
    return .{ .comment = t.input[start..end] };
}

fn comment(t: *Tokenizer) Token {
    const start = t.pos + 4;
    // "<!-->" and "<!--->" are complete, empty comments.
    inline for (.{ ">", "->" }) |abrupt| {
        if (std.mem.startsWith(u8, t.input[start..], abrupt)) {
            t.pos = start + abrupt.len;
            return .{ .comment = "" };
        }
    }
    var i = start;
    while (std.mem.findPos(u8, t.input, i, "--")) |at| : (i = at + 1) {
        const rest = t.input[at + 2 ..];
        const close: usize = if (std.mem.startsWith(u8, rest, ">")) 1 else if (std.mem.startsWith(u8, rest, "!>")) 2 else continue;
        t.pos = at + 2 + close;
        return .{ .comment = t.input[start..at] };
    }
    t.pos = t.input.len;
    return .{ .comment = t.input[start..] };
}

fn doctype(t: *Tokenizer) Allocator.Error!Token {
    const start = t.pos + "<!doctype".len;
    const end = std.mem.findScalarPos(u8, t.input, start, '>') orelse t.input.len;
    t.pos = @min(end + 1, t.input.len);
    var words = std.mem.tokenizeAny(u8, t.input[start..end], whitespace);
    const name = try std.ascii.allocLowerString(t.arena, words.next() orelse "");
    const rest = words.rest();
    const quirks = !std.mem.eql(u8, name, "html") or
        std.ascii.findIgnoreCase(rest, "-//W3C//DTD HTML 3.2") != null or
        (std.ascii.findIgnoreCase(rest, "-//W3C//DTD HTML 4.01 Transitional//") != null and
            std.ascii.findIgnoreCase(rest, "http://") == null);
    return .{ .doctype = .{ .name = name, .quirks = quirks } };
}

const whitespace = " \t\r\n\x0c";

fn skipWhitespace(t: *Tokenizer) void {
    t.pos = std.mem.findNonePos(u8, t.input, t.pos, whitespace) orelse t.input.len;
}

/// Scans a tag from its name onward. Input that ends inside the tag is
/// discarded, yielding `.eof`.
fn startTag(t: *Tokenizer) Allocator.Error!Token {
    const name_start = t.pos;
    t.pos = std.mem.findAnyPos(u8, t.input, t.pos, whitespace ++ "/>") orelse t.input.len;
    var tag: Token.StartTag = .{
        .name = try std.ascii.allocLowerString(t.arena, t.input[name_start..t.pos]),
        .attributes = .empty,
        .self_closing = false,
    };
    while (true) {
        t.skipWhitespace();
        if (t.pos >= t.input.len) return .eof;
        switch (t.input[t.pos]) {
            '>' => {
                t.pos += 1;
                return .{ .start_tag = tag };
            },
            '/' => {
                t.pos += 1;
                if (t.pos < t.input.len and t.input[t.pos] == '>') tag.self_closing = true;
            },
            else => try t.attribute(&tag),
        }
    }
}

fn attribute(t: *Tokenizer, tag: *Token.StartTag) Allocator.Error!void {
    const start = t.pos;
    // A leading '=' belongs to the name, hence the +1.
    t.pos = std.mem.findAnyPos(u8, t.input, start + 1, whitespace ++ "/>=") orelse t.input.len;
    const name = try std.ascii.allocLowerString(t.arena, t.input[start..t.pos]);
    t.skipWhitespace();

    var value: []const u8 = "";
    if (t.pos < t.input.len and t.input[t.pos] == '=') {
        t.pos += 1;
        t.skipWhitespace();
        if (t.pos >= t.input.len) return;
        const quote = t.input[t.pos];
        if (quote == '"' or quote == '\'') {
            const from = t.pos + 1;
            const end = std.mem.findScalarPos(u8, t.input, from, quote) orelse t.input.len;
            value = t.input[from..end];
            t.pos = @min(end + 1, t.input.len);
        } else {
            const from = t.pos;
            t.pos = std.mem.findAnyPos(u8, t.input, from, whitespace ++ ">") orelse t.input.len;
            value = t.input[from..t.pos];
        }
        value = try t.decode(value, true);
    }
    for (tag.attributes.items) |a| if (std.mem.eql(u8, a.name, name)) return;
    try tag.attributes.append(t.arena, .{ .name = name, .value = value });
}

/// Replaces character references and normalizes newlines. Returns `text` itself
/// when there is nothing to change.
fn decode(t: *Tokenizer, text: []const u8, in_attribute: bool) Allocator.Error![]const u8 {
    var i = std.mem.findAny(u8, text, "&\r\x00") orelse return text;
    var out: std.ArrayList(u8) = try .initCapacity(t.arena, text.len);
    try out.appendSlice(t.arena, text[0..i]);
    while (i < text.len) {
        switch (text[i]) {
            '&' => i += try t.reference(text[i..], in_attribute, &out),
            '\r' => {
                try out.append(t.arena, '\n');
                i += if (i + 1 < text.len and text[i + 1] == '\n') 2 else 1;
            },
            0 => i += 1,
            else => |c| {
                try out.append(t.arena, c);
                i += 1;
            },
        }
    }
    return out.items;
}

/// Decodes one reference at the start of `text`; returns the bytes consumed.
fn reference(t: *Tokenizer, text: []const u8, in_attribute: bool, out: *std.ArrayList(u8)) Allocator.Error!usize {
    if (text.len > 2 and text[1] == '#') {
        const hex = text[2] == 'x' or text[2] == 'X';
        var i: usize = if (hex) 3 else 2;
        const digits = i;
        var value: u32 = 0;
        while (i < text.len) : (i += 1) {
            const d = std.fmt.charToDigit(text[i], if (hex) 16 else 10) catch break;
            value = @min(value * @as(u32, if (hex) 16 else 10) + d, 0x110000);
        }
        if (i > digits) {
            if (i < text.len and text[i] == ';') i += 1;
            try appendCodepoint(t.arena, out, sanitize(value));
            return i;
        }
    } else if (entities.longestMatch(text[1..])) |m| {
        const after = 1 + m.len;
        const terminated = text[after - 1] == ';';
        // In attributes "&copy=1" is almost certainly a query string.
        const literal = in_attribute and !terminated and after < text.len and
            (text[after] == '=' or std.ascii.isAlphanumeric(text[after]));
        if (!literal) {
            for (m.slice()) |cp| try appendCodepoint(t.arena, out, cp);
            return after;
        }
    }
    try out.append(t.arena, '&');
    return 1;
}

fn sanitize(value: u32) u21 {
    // Numeric references in the C1 range are really windows-1252 bytes.
    return switch (value) {
        0, 0xD800...0xDFFF => 0xFFFD,
        0x80...0x9F => windows_1252[value - 0x80],
        else => if (value > 0x10FFFF) 0xFFFD else @intCast(value),
    };
}

fn appendCodepoint(arena: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buf) catch return;
    try out.appendSlice(arena, buf[0..len]);
}

fn expectText(input: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var t: Tokenizer = .{ .arena = arena.allocator(), .input = input };
    try std.testing.expectEqualStrings(expected, (try t.next()).text);
    try std.testing.expect((try t.next()) == .eof);
}

test "character references" {
    try expectText("a &amp; b &lt;&#65;&#x42;&#150;&nope; &", "a & b <AB\u{2013}&nope; &");
    try expectText("1 < 2 &notit; x\r\ny", "1 < 2 \u{ac}it; x\ny");
}

test "tags and attributes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var t: Tokenizer = .{
        .arena = arena.allocator(),
        .input = "<A HREF='?a=1&copy=2' x=y/z checked x=dup>t</a ><br/><!-- c --><!doctype HTML></",
    };
    const a = (try t.next()).start_tag;
    try std.testing.expectEqualStrings("a", a.name);
    try std.testing.expectEqual(3, a.attributes.items.len);
    try std.testing.expectEqualStrings("?a=1&copy=2", a.attributes.items[0].value);
    try std.testing.expectEqualStrings("y/z", a.attributes.items[1].value);
    try std.testing.expectEqualStrings("t", (try t.next()).text);
    try std.testing.expectEqualStrings("a", (try t.next()).end_tag);
    try std.testing.expect((try t.next()).start_tag.self_closing);
    try std.testing.expectEqualStrings(" c ", (try t.next()).comment);
    try std.testing.expect(!(try t.next()).doctype.quirks);
    try std.testing.expectEqualStrings("</", (try t.next()).text);
}

test "raw text ends only at its own end tag" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var t: Tokenizer = .{
        .arena = arena.allocator(),
        .input = "if (a<b) '</scripty>' &amp;</SCRIPT>",
        .raw = .{ .end_tag = "script", .decode = false },
    };
    try std.testing.expectEqualStrings("if (a<b) '</scripty>' &amp;", (try t.next()).text);
    try std.testing.expectEqualStrings("script", (try t.next()).end_tag);
}

test "garbage never crashes or loops" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    const alphabet = "<>/!-=\"'& a#x;?\r\n\x00doctype";
    for (0..5000) |_| {
        defer _ = arena.reset(.retain_capacity);
        var buf: [40]u8 = undefined;
        for (&buf) |*c| c.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        var t: Tokenizer = .{ .arena = arena.allocator(), .input = &buf };
        var count: usize = 0;
        while ((try t.next()) != .eof) : (count += 1) try std.testing.expect(count <= buf.len);
    }
}
