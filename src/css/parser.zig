const std = @import("std");
const Allocator = std.mem.Allocator;
const selector = @import("selector.zig");
const Property = @import("style.zig").Property;

pub const Declaration = struct {
    property: Property,
    custom_name: []const u8 = "",
    value: []const u8,
    important: bool = false,
};

pub const Rule = struct {
    selectors: []const selector.Selector,
    declarations: []const Declaration,
    media: ?u32,
    layer: ?u32 = null,
    container: ?*const Container = null,
};

pub const Container = struct {
    name: []const u8,
    query: []const u8,
    parent: ?*const Container,
};

pub const Media = struct {
    query: []const u8,
    parent: ?u32,
};

pub const Stylesheet = struct {
    rules: []const Rule,
    media: []const Media,
    layers: []const []const u8 = &.{},
    imports: []const Import = &.{},
    fonts: []const FontRule = &.{},
};

pub const FontRule = struct { body: []const u8, media: ?u32 };

pub const Import = struct { url: []const u8, media: []const u8 };

const max_nesting = 32;

pub fn parseStylesheet(arena: Allocator, source: []const u8) Allocator.Error!Stylesheet {
    return parseWithMedia(arena, source, "");
}

pub fn parseWithMedia(arena: Allocator, source: []const u8, query: []const u8) Allocator.Error!Stylesheet {
    var p: Parser = .{ .arena = arena };
    if (query.len > 0) try p.media.append(arena, .{ .query = query, .parent = null });
    try p.ruleList(try stripComments(arena, source), if (query.len > 0) 0 else null, null, 0);
    return .{ .rules = p.rules.items, .media = p.media.items, .layers = p.layers.items, .imports = p.imports.items, .fonts = p.fonts.items };
}

fn parseImport(text: []const u8) ?Import {
    var it: ValueIterator = .{ .text = text };
    const first = it.next() orelse return null;
    const inner = if (std.ascii.startsWithIgnoreCase(first, "url(")) first[4 .. first.len - @intFromBool(first[first.len - 1] == ')')] else first;
    const url = std.mem.trim(u8, inner, " \t\r\n\"'");
    if (url.len == 0) return null;
    var rest = trim(text[it.pos..]);
    if (std.ascii.startsWithIgnoreCase(rest, "layer")) {
        _ = it.next();
        rest = trim(text[it.pos..]);
    }
    return .{ .url = url, .media = rest };
}

const Parser = struct {
    arena: Allocator,
    rules: std.ArrayList(Rule) = .empty,
    media: std.ArrayList(Media) = .empty,
    layers: std.ArrayList([]const u8) = .empty,
    imports: std.ArrayList(Import) = .empty,
    fonts: std.ArrayList(FontRule) = .empty,
    container: ?*const Container = null,

    fn layerNamed(p: *Parser, name: []const u8, parent: ?u32) Allocator.Error!u32 {
        const full = if (parent) |outer| try std.mem.concat(p.arena, u8, &.{ p.layers.items[outer], ".", name }) else name;
        for (p.layers.items, 0..) |l, i| if (std.mem.eql(u8, l, full)) return @intCast(i);
        try p.layers.append(p.arena, full);
        return @intCast(p.layers.items.len - 1);
    }

    fn ruleList(p: *Parser, text: []const u8, media: ?u32, layer: ?u32, depth: usize) Allocator.Error!void {
        if (depth > max_nesting) return;
        var pos: usize = 0;
        while (true) {
            while (pos < text.len and (std.ascii.isWhitespace(text[pos]) or text[pos] == '}' or text[pos] == ';')) pos += 1;
            if (pos >= text.len) return;
            const prelude_end = scanTo(text, pos, if (text[pos] == '@') "{;" else "{");
            const prelude = trim(text[pos..prelude_end]);
            if (prelude_end >= text.len) return;
            if (text[prelude_end] == ';') {
                pos = prelude_end + 1;
                if (depth == 0 and p.rules.items.len == 0 and std.ascii.startsWithIgnoreCase(prelude, "@import")) {
                    if (parseImport(prelude["@import".len..])) |i| try p.imports.append(p.arena, i);
                }
                if (std.ascii.startsWithIgnoreCase(prelude, "@layer ")) {
                    var names = std.mem.splitScalar(u8, prelude["@layer ".len..], ',');
                    while (names.next()) |name| _ = try p.layerNamed(trim(name), layer);
                }
                continue;
            }
            const body_end = scanTo(text, prelude_end + 1, "}");
            const body = text[prelude_end + 1 .. body_end];
            pos = @min(body_end + 1, text.len);

            if (prelude.len > 0 and prelude[0] == '@') {
                try p.atRule(prelude, body, media, layer, depth);
                continue;
            }
            const selectors = try selector.parseList(p.arena, prelude) orelse continue;
            const declarations = try parseDeclarations(p.arena, body);
            if (declarations.len == 0) continue;
            try p.rules.append(p.arena, .{ .selectors = selectors, .declarations = declarations, .media = media, .layer = layer, .container = p.container });
        }
    }

    fn atRule(p: *Parser, prelude: []const u8, body: []const u8, media: ?u32, layer: ?u32, depth: usize) Allocator.Error!void {
        const name_end = std.mem.findAny(u8, prelude, " \t\r\n\x0c(") orelse prelude.len;
        const name = prelude[1..name_end];
        const condition = trim(prelude[name_end..]);
        if (std.ascii.eqlIgnoreCase(name, "media")) {
            try p.media.append(p.arena, .{ .query = condition, .parent = media });
            try p.ruleList(body, @intCast(p.media.items.len - 1), layer, depth + 1);
        } else if (std.ascii.eqlIgnoreCase(name, "container")) {
            const outer = p.container;
            defer p.container = outer;
            const open = std.mem.findScalar(u8, condition, '(') orelse return;
            const word_end = std.mem.findAny(u8, condition, " \t\r\n(").?;
            const is_named = open > 0 and condition[word_end] != '(' and !std.ascii.eqlIgnoreCase(condition[0..word_end], "not");
            const inner = try p.arena.create(Container);
            inner.* = .{ .name = if (is_named) condition[0..word_end] else "", .query = if (is_named) trim(condition[word_end..]) else condition, .parent = outer };
            p.container = inner;
            try p.ruleList(body, media, layer, depth + 1);
        } else if (std.ascii.eqlIgnoreCase(name, "layer")) {
            const layer_name = if (condition.len > 0) condition else try std.fmt.allocPrint(p.arena, "#{x}", .{@intFromPtr(body.ptr)});
            try p.ruleList(body, media, try p.layerNamed(layer_name, layer), depth + 1);
        } else if (std.ascii.eqlIgnoreCase(name, "font-face")) {
            try p.fonts.append(p.arena, .{ .body = body, .media = media });
        } else if (std.ascii.eqlIgnoreCase(name, "supports")) {
            if (supports(condition)) try p.ruleList(body, media, layer, depth + 1);
        }
    }
};

pub fn supports(condition: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(condition, "not")) return !supports(trim(condition[3..]));
    if (std.ascii.startsWithIgnoreCase(condition, "selector(")) return true;
    var it: ValueIterator = .{ .text = condition };
    var result = false;
    var joined = true;
    while (it.next()) |part| {
        if (std.ascii.eqlIgnoreCase(part, "and")) {
            if (!result) return false;
            joined = true;
        } else if (std.ascii.eqlIgnoreCase(part, "or")) {
            if (result) return true;
            joined = true;
        } else if (joined and part.len > 2 and part[0] == '(') {
            const inner = trim(part[1 .. part.len - 1]);
            if (inner[0] == '(' or std.ascii.startsWithIgnoreCase(inner, "not")) {
                result = supports(inner);
            } else {
                const property, const value = std.mem.cutScalar(u8, inner, ':') orelse return false;
                result = std.mem.startsWith(u8, trim(property), "--") or supportsDeclaration(trim(property), trim(value));
            }
            joined = false;
        }
    }
    return result;
}

pub fn supportsDeclaration(property: []const u8, value: []const u8) bool {
    if (value.len == 0) return false;
    for ([_][]const u8{ "subgrid", "masonry", "-webkit-hyphens" }) |unsupported| {
        if (std.mem.eql(u8, value, unsupported) or std.mem.eql(u8, property, unsupported)) return false;
    }
    const known = Property.fromName(property) orelse return false;
    return known != .mask or std.ascii.eqlIgnoreCase(value, "none") or std.mem.startsWith(u8, value, "url(#");
}

pub fn parseDeclarations(arena: Allocator, text: []const u8) Allocator.Error![]const Declaration {
    var out: std.ArrayList(Declaration) = .empty;
    var pos: usize = 0;
    while (pos < text.len) {
        const end = scanTo(text, pos, ";{");
        if (end < text.len and text[end] == '{') {
            pos = @min(scanTo(text, end + 1, "}") + 1, text.len);
            continue;
        }
        const item = text[pos..end];
        pos = @min(end + 1, text.len);
        const raw_name, const raw_value = std.mem.cutScalar(u8, item, ':') orelse continue;
        const name = trim(raw_name);
        var value = trim(raw_value);
        var important = false;
        if (std.mem.findScalarLast(u8, value, '!')) |bang| {
            if (std.ascii.eqlIgnoreCase(trim(value[bang + 1 ..]), "important")) {
                important = true;
                value = trim(value[0..bang]);
            }
        }
        if (std.mem.startsWith(u8, name, "--")) {
            try out.append(arena, .{ .property = .custom, .custom_name = name, .value = value, .important = important });
        } else if (value.len > 0) {
            const property = Property.fromName(name) orelse continue;
            try out.append(arena, .{ .property = property, .value = value, .important = important });
        }
    }
    return out.items;
}

pub fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n\x0c");
}

pub fn scanTo(text: []const u8, start: usize, stops: []const u8) usize {
    var i = start;
    var depth: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (depth == 0 and std.mem.findScalar(u8, stops, c) != null) return i;
        switch (c) {
            '\\' => i += 1,
            '"', '\'' => {
                i += 1;
                while (i < text.len and text[i] != c and text[i] != '\n') : (i += 1) {
                    if (text[i] == '\\') i += 1;
                }
            },
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return text.len;
}

pub const ValueIterator = struct {
    text: []const u8,
    pos: usize = 0,

    pub fn next(it: *ValueIterator) ?[]const u8 {
        while (it.pos < it.text.len and std.ascii.isWhitespace(it.text[it.pos])) it.pos += 1;
        if (it.pos >= it.text.len) return null;
        const start = it.pos;
        it.pos = scanTo(it.text, start, " \t\r\n\x0c");
        return it.text[start..it.pos];
    }
};

pub fn stripComments(arena: Allocator, source: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, source, "/*") == null) return source;
    var out: std.ArrayList(u8) = try .initCapacity(arena, source.len);
    var i: usize = 0;
    while (i < source.len) {
        const c = source[i];
        if (c == '/' and i + 1 < source.len and source[i + 1] == '*') {
            i = if (std.mem.findPos(u8, source, i + 2, "*/")) |e| e + 2 else source.len;
            out.appendAssumeCapacity(' ');
        } else if (c == '"' or c == '\'') {
            const start = i;
            i += 1;
            while (i < source.len and source[i] != c and source[i] != '\n') : (i += 1) {
                if (source[i] == '\\') i += 1;
            }
            i = @min(i + 1, source.len);
            out.appendSliceAssumeCapacity(source[start..i]);
        } else {
            out.appendAssumeCapacity(c);
            i += 1;
        }
    }
    return out.items;
}

test "rules, comments, at-rules and recovery" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const sheet = try parseStylesheet(arena.allocator(),
        \\@import url("x.css"); /* } */
        \\p, .a { color: red; bogus: 1; width : 10px !important; }
        \\p:unknown-thing, b { color: blue }
        \\@media (max-width: 10px) { @media print { i { color: red } } u { color: red } }
        \\@font-face { font-family: x }
        \\q { background: url("a;b}c"); --My-Var: { x } ; color: green
    );
    try std.testing.expectEqualStrings("x.css", sheet.imports[0].url);
    try std.testing.expectEqual(4, sheet.rules.len);
    try std.testing.expectEqual(2, sheet.rules[0].selectors.len);
    try std.testing.expectEqual(2, sheet.rules[0].declarations.len);
    try std.testing.expect(sheet.rules[0].declarations[1].important);
    try std.testing.expectEqualStrings("10px", sheet.rules[0].declarations[1].value);
    try std.testing.expectEqual(0, sheet.media[sheet.rules[1].media.?].parent.?);
    try std.testing.expectEqual(0, sheet.rules[2].media.?);
    try std.testing.expectEqualStrings("url(\"a;b}c\")", sheet.rules[3].declarations[0].value);
}
