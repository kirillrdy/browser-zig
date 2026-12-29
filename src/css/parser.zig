const std = @import("std");
const Allocator = std.mem.Allocator;
const selector = @import("selector.zig");
const Property = @import("style.zig").Property;

pub const Declaration = struct {
    property: Property,
    custom_name: []const u8 = "",
    value: []const u8,
    important: bool = false,
    has_var: bool = false,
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
    outer: ?[]const selector.Selector = null,
    budget: u32 = 1 << 21,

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
            try p.styleRule(selectors, body, media, layer, depth);
        }
    }

    fn styleRule(p: *Parser, selectors: []const selector.Selector, body: []const u8, media: ?u32, layer: ?u32, depth: usize) Allocator.Error!void {
        if (depth > max_nesting) return;
        const outside = p.outer;
        defer p.outer = outside;
        p.outer = selectors;
        var nesting: ?selector.Nesting = null;
        var run: usize = 0;
        var pos: usize = 0;
        while (pos < body.len) {
            const end = scanTo(body, pos, ";{");
            const prelude = std.mem.trimStart(u8, body[pos..end], " \t\r\n\x0c}");
            if (end == body.len or body[end] == ';' or std.mem.startsWith(u8, prelude, "--")) {
                pos = @min(scanTo(body, end, ";") + 1, body.len);
                continue;
            }
            try p.declarations(selectors, body[run..pos], media, layer);
            const close = scanTo(body, end + 1, "}");
            pos = @min(close + 1, body.len);
            run = pos;
            const inner = body[end + 1 .. close];
            if (prelude.len > 0 and prelude[0] == '@') {
                try p.atRule(trim(prelude), inner, media, layer, depth);
                continue;
            }
            if (nesting == null) nesting = try .of(p.arena, selectors, &p.budget);
            const nested = try selector.parseNested(p.arena, trim(prelude), &nesting.?) orelse continue;
            try p.styleRule(nested, inner, media, layer, depth + 1);
        }
        try p.declarations(selectors, body[run..], media, layer);
    }

    fn declarations(p: *Parser, selectors: []const selector.Selector, text: []const u8, media: ?u32, layer: ?u32) Allocator.Error!void {
        const list = try parseDeclarations(p.arena, text);
        if (list.len == 0) return;
        try p.rules.append(p.arena, .{ .selectors = selectors, .declarations = list, .media = media, .layer = layer, .container = p.container });
    }

    fn block(p: *Parser, body: []const u8, media: ?u32, layer: ?u32, depth: usize) Allocator.Error!void {
        if (p.outer) |selectors| return p.styleRule(selectors, body, media, layer, depth);
        return p.ruleList(body, media, layer, depth);
    }

    fn atRule(p: *Parser, prelude: []const u8, body: []const u8, media: ?u32, layer: ?u32, depth: usize) Allocator.Error!void {
        const name_end = std.mem.findAny(u8, prelude, " \t\r\n\x0c(") orelse prelude.len;
        const name = prelude[1..name_end];
        const condition = trim(prelude[name_end..]);
        if (std.ascii.eqlIgnoreCase(name, "media")) {
            try p.media.append(p.arena, .{ .query = condition, .parent = media });
            try p.block(body, @intCast(p.media.items.len - 1), layer, depth + 1);
        } else if (std.ascii.eqlIgnoreCase(name, "container")) {
            const outer = p.container;
            defer p.container = outer;
            const open = std.mem.findScalar(u8, condition, '(') orelse return;
            const word_end = std.mem.findAny(u8, condition, " \t\r\n(").?;
            const is_named = open > 0 and condition[word_end] != '(' and !std.ascii.eqlIgnoreCase(condition[0..word_end], "not");
            const inner = try p.arena.create(Container);
            inner.* = .{ .name = if (is_named) condition[0..word_end] else "", .query = if (is_named) trim(condition[word_end..]) else condition, .parent = outer };
            p.container = inner;
            try p.block(body, media, layer, depth + 1);
        } else if (std.ascii.eqlIgnoreCase(name, "layer")) {
            const layer_name = if (condition.len > 0) condition else try std.fmt.allocPrint(p.arena, "#{x}", .{@intFromPtr(body.ptr)});
            try p.block(body, media, try p.layerNamed(layer_name, layer), depth + 1);
        } else if (std.ascii.eqlIgnoreCase(name, "font-face")) {
            try p.fonts.append(p.arena, .{ .body = body, .media = media });
        } else if (std.ascii.eqlIgnoreCase(name, "supports")) {
            if (supports(condition)) try p.block(body, media, layer, depth + 1);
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
    if (!@import("multicol.zig").accepts(known, value)) return false;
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
        const has_var = std.mem.find(u8, value, "var(") != null;
        if (std.mem.startsWith(u8, name, "--")) {
            try out.append(arena, .{ .property = .custom, .custom_name = name, .value = value, .important = important, .has_var = has_var });
        } else if (value.len > 0) {
            const property = Property.fromName(name) orelse continue;
            try out.append(arena, .{ .property = property, .value = value, .important = important, .has_var = has_var });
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
    const s0: u8 = if (stops.len > 0) stops[0] else 0;
    const s1: u8 = if (stops.len > 1) stops[1] else s0;
    if (stops.len <= 2) {
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (depth == 0 and (c == s0 or c == s1)) return i;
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
    var stop_table: [256]bool = @splat(false);
    for (stops) |s| stop_table[s] = true;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (depth == 0 and stop_table[c]) return i;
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

fn expectNested(arena: Allocator, css: []const u8, html: []const u8, expected: []const u8) !void {
    const sheet = try parseStylesheet(arena, css);
    const document = try @import("../html/TreeBuilder.zig").parse(arena, html);
    const node = document.findFragment("t").?;
    var best: u32 = 0;
    var value: []const u8 = "";
    for (sheet.rules) |rule| for (rule.selectors) |*s| {
        const weight: u32 = @bitCast(s.specificity);
        if (weight < best or !selector.matches(s, node)) continue;
        best = weight;
        value = rule.declarations[rule.declarations.len - 1].value;
    };
    try std.testing.expectEqualStrings(expected, value);
}

test "nested rules" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const html = "<div class=a><p class=c></p><b id=t class='b c' title='&'></b></div>";
    for ([_][2][]const u8{
        .{ ".a { color: red; .b { color: blue } }", "blue" },
        .{ ".a { > .b { color: blue } }", "blue" },
        .{ ".c { & + & { color: blue } }", "blue" },
        .{ ".b { &.c { color: blue } color: red }", "blue" },
        .{ "b { & { color: blue } color: red }", "red" },
        .{ ".b { .a & { color: blue } }", "blue" },
        .{ ".c { &b { color: blue } }", "blue" },
        .{ ".a { [title='&'] { color: blue } }", "blue" },
        .{ ".x, .a { .y, .b { color: blue } }", "blue" },
        .{ "#x, .a { .b { color: blue } } .a .b.c.b { color: red }", "blue" },
        .{ ".a { @supports (color: red) { .b { color: blue } } }", "blue" },
        .{ ".b { @supports (color: red) { color: blue } }", "blue" },
        .{ ".a { .b { &:not(.x) { color: blue } } }", "blue" },
        .{ ".b { :is(&, i) { color: red } .z { color: green } }", "red" },
        .{ ".a { :is(& > i, .b) { color: blue } }", "blue" },
        .{ ".a { .b:unknown { color: red } } .b { color: blue }", "blue" },
        .{ ".b::before { & { color: red } }", "" },
        .{ ".b { --x: { a: b }; color: blue }", "blue" },
    }) |case| expectNested(arena, case[0], html, case[1]) catch |err| {
        std.debug.print("nested: {s}\n", .{case[0]});
        return err;
    };
}

test "nested rules cannot multiply without end" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "&,&,&,&{", "& & &{", ":is(&,&,&) &{", "a,b,c{" }) |piece| {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, "a,b{");
        for (0..30) |_| try text.appendSlice(arena, piece);
        try text.appendSlice(arena, "color:red");
        const sheet = try parseStylesheet(arena, text.items);
        for (sheet.rules) |rule| for (rule.selectors) |s| try std.testing.expect(s.weight <= 1 << 21);
    }
}

test "damaged nested rules" {
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    const source = ".a,#b{color:red;&:hover,> .c &{x:y;@media print{&&{--v:{a:b};}}}:is(&,.d)+e::before{color:blue}@layer q{f{g:h}}}";
    for (0..4000) |_| {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        var text = source.*;
        for (0..r.uintLessThan(usize, 9)) |_| text[r.uintLessThan(usize, text.len)] = source[r.uintLessThan(usize, source.len)];
        _ = try parseStylesheet(arena_state.allocator(), text[0..r.uintAtMost(usize, text.len)]);
    }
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
