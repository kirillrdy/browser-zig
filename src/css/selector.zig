const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const same = dom.same;
const scanTo = @import("parser.zig").scanTo;
const trim = @import("parser.zig").trim;

pub const Selector = struct {
    compounds: []const Compound,
    specificity: Specificity,
    pseudo_element: PseudoElement = .none,
    slotted: []const Selector = &.{},
    weight: u32 = 1,
};

pub const Nesting = struct {
    parents: []const Selector,
    specificity: Specificity,
    weight: u32,
    budget: *u32,

    pub fn of(arena: Allocator, outer: []const Selector, budget: *u32) Allocator.Error!Nesting {
        var parents: std.ArrayList(Selector) = .empty;
        for (outer) |s| if (s.pseudo_element == .none) try parents.append(arena, s);
        return .{ .parents = parents.items, .specificity = highest(outer), .weight = weightOf(parents.items), .budget = budget };
    }
};

pub const PseudoElement = enum { none, before, after, placeholder, slotted, other };

pub const Context = struct {
    scope: ?*const Node = null,
    anchor: ?*const Node = null,
};

pub const Specificity = packed struct(u32) {
    types: u10 = 0,
    classes: u11 = 0,
    ids: u11 = 0,

    fn add(a: Specificity, b: Specificity) Specificity {
        return .{ .types = a.types +| b.types, .classes = a.classes +| b.classes, .ids = a.ids +| b.ids };
    }
};

pub const Compound = struct {
    parts: []const Simple,
    combinator: Combinator = .descendant,
    class_mask: u64 = 0,
    tag: dom.Tag = .unknown,

    pub fn init(parts: []const Simple, combinator: Combinator) Compound {
        var mask: u64 = 0;
        var tag: dom.Tag = .unknown;
        for (parts) |p| switch (p) {
            .class => |c| mask |= dom.Element.classMask(c),
            .type => |t| tag = dom.Tag.fromName(t),
            else => {},
        };
        return .{ .parts = parts, .combinator = combinator, .class_mask = mask, .tag = tag };
    }
};

pub const Combinator = enum { descendant, child, adjacent, sibling };

pub const Simple = union(enum) {
    universal,
    type: []const u8,
    id: []const u8,
    class: []const u8,
    attribute: Attribute,
    nth: Nth,
    root,
    empty,
    link,
    checked,
    disabled,
    enabled,
    not: []const Selector,
    is: []const Selector,
    lang: []const u8,
    host: ?[]const Selector,
    has: []const Selector,
    state: State,
    custom_state: []const u8,
    never,
};

pub const State = enum { hover, active, focus, focus_within, target, placeholder_shown, read_only, read_write, indeterminate, required, optional, defined, scope, valid, invalid };

pub const Attribute = struct {
    name: []const u8,
    op: Op,
    value: []const u8,
    ignore_case: bool,

    pub const Op = enum { exists, equals, word, dash, prefix, suffix, contains };
};

pub const Nth = struct { a: i32, b: i32, from_end: bool = false, of_type: bool = false };

const ParseError = Allocator.Error || error{Invalid};

pub fn parseList(arena: Allocator, text: []const u8) Allocator.Error!?[]const Selector {
    return parseListDepth(arena, text, 0) catch |err| switch (err) {
        error.Invalid => null,
        error.OutOfMemory => |e| e,
    };
}

pub fn parseNested(arena: Allocator, text: []const u8, nesting: *const Nesting) Allocator.Error!?[]const Selector {
    return nestedList(arena, text, nesting) catch |err| switch (err) {
        error.Invalid => null,
        error.OutOfMemory => |e| e,
    };
}

fn nestedList(arena: Allocator, text: []const u8, nesting: *const Nesting) ParseError![]const Selector {
    if (nesting.parents.len == 0) return error.Invalid;
    var out: std.ArrayList(Selector) = .empty;
    var pos: usize = 0;
    while (true) {
        const end = scanTo(text, pos, ",");
        const item = trim(text[pos..end]);
        if (item.len == 0) return error.Invalid;
        const is_relative = std.mem.findScalar(u8, ">+~", item[0]) != null or !mentionsParent(item);
        var p: Parser = .{ .arena = arena, .text = if (is_relative) try std.mem.concat(arena, u8, &.{ "& ", item }) else item, .depth = 0, .nesting = nesting };
        const s = try p.complex();
        try spend(nesting.budget, s.weight +| if (p.leads) nesting.weight +| s.weight *| @as(u32, @intCast(nesting.parents.len)) else 0);
        if (p.leads) {
            for (nesting.parents) |*parent| try out.append(arena, try joined(arena, s, parent));
        } else try out.append(arena, s);
        if (end >= text.len) return out.items;
        pos = end + 1;
    }
}

fn joined(arena: Allocator, s: Selector, parent: *const Selector) Allocator.Error!Selector {
    const last = s.compounds.len - 1;
    const compounds = try std.mem.concat(arena, Compound, &.{ s.compounds, parent.compounds[1..] });
    compounds[last] = Compound.init(
        try std.mem.concat(arena, Simple, &.{ parent.compounds[0].parts, s.compounds[last].parts }),
        parent.compounds[0].combinator,
    );
    var out = s;
    out.compounds = compounds;
    out.weight +|= parent.weight;
    return out;
}

fn spend(budget: *u32, weight: u32) error{Invalid}!void {
    if (weight > budget.*) return error.Invalid;
    budget.* -= weight;
}

fn mentionsParent(text: []const u8) bool {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '\\' => i += 1,
        '"', '\'' => |c| {
            if (quote == 0) quote = c else if (quote == c) quote = 0;
        },
        '&' => if (quote == 0) return true,
        else => {},
    };
    return false;
}

fn weightOf(list: []const Selector) u32 {
    var total: u32 = 0;
    for (list) |s| total +|= s.weight;
    return total;
}

fn highest(list: []const Selector) Specificity {
    var max: Specificity = .{};
    for (list) |s| {
        if (@as(u32, @bitCast(s.specificity)) > @as(u32, @bitCast(max))) max = s.specificity;
    }
    return max;
}

fn parseListDepth(arena: Allocator, text: []const u8, depth: usize) ParseError![]const Selector {
    return listWithin(arena, text, depth, null);
}

fn listWithin(arena: Allocator, text: []const u8, depth: usize, nesting: ?*const Nesting) ParseError![]const Selector {
    if (depth > 8) return error.Invalid;
    var out: std.ArrayList(Selector) = .empty;
    var pos: usize = 0;
    while (true) {
        const end = scanTo(text, pos, ",");
        var p: Parser = .{ .arena = arena, .text = trim(text[pos..end]), .depth = depth, .nesting = nesting };
        try out.append(arena, try p.complex());
        if (end >= text.len) return out.items;
        pos = end + 1;
    }
}

fn parseForgiving(arena: Allocator, text: []const u8, depth: usize, nesting: ?*const Nesting) ParseError![]const Selector {
    if (depth > 8) return error.Invalid;
    var out: std.ArrayList(Selector) = .empty;
    var pos: usize = 0;
    while (pos <= text.len) {
        const end = scanTo(text, pos, ",");
        var p: Parser = .{ .arena = arena, .text = trim(text[pos..end]), .depth = depth, .nesting = nesting };
        if (p.complex()) |s| {
            if (s.pseudo_element == .none) try out.append(arena, s);
        } else |err| switch (err) {
            error.Invalid => {},
            error.OutOfMemory => |e| return e,
        }
        pos = end + 1;
    }
    return out.items;
}

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    pos: usize = 0,
    depth: usize,
    specificity: Specificity = .{},
    pseudo_element: PseudoElement = .none,
    slotted: []const Selector = &.{},
    nesting: ?*const Nesting = null,
    is_first: bool = true,
    leads: bool = false,
    weight: u32 = 0,

    fn list(p: *Parser, text: []const u8) ParseError![]const Selector {
        return p.weighed(try listWithin(p.arena, text, p.depth + 1, p.nesting));
    }

    fn weighed(p: *Parser, selectors: []const Selector) ParseError![]const Selector {
        p.weight +|= weightOf(selectors);
        if (p.nesting) |n| if (p.weight > n.budget.*) return error.Invalid;
        return selectors;
    }

    fn parent(p: *Parser) ParseError!Simple {
        p.pos += 1;
        const n = p.nesting orelse return .{ .state = .scope };
        p.specificity = p.specificity.add(n.specificity);
        if (p.depth == 0 and p.is_first and !p.leads) {
            p.leads = true;
            return .universal;
        }
        return .{ .is = try p.weighed(n.parents) };
    }

    fn peek(p: *Parser) u8 {
        return if (p.pos < p.text.len) p.text[p.pos] else 0;
    }

    fn complex(p: *Parser) ParseError!Selector {
        var compounds: std.ArrayList(Compound) = .empty;
        var combinator: Combinator = .descendant;
        while (true) {
            if (p.pseudo_element != .none) return error.Invalid;
            const parts = try p.compound();
            p.is_first = false;
            try compounds.append(p.arena, Compound.init(parts, combinator));
            const before = p.pos;
            p.skipWhitespace();
            if (p.pos >= p.text.len) break;
            combinator = switch (p.peek()) {
                '>' => .child,
                '+' => .adjacent,
                '~' => .sibling,
                else => {
                    if (p.pos == before) return error.Invalid;
                    combinator = .descendant;
                    continue;
                },
            };
            p.pos += 1;
            p.skipWhitespace();
        }
        std.mem.reverse(Compound, compounds.items);
        return .{ .compounds = compounds.items, .specificity = p.specificity, .pseudo_element = p.pseudo_element, .slotted = p.slotted, .weight = p.weight +| @as(u32, @intCast(compounds.items.len)) };
    }

    fn skipWhitespace(p: *Parser) void {
        while (p.pos < p.text.len and std.ascii.isWhitespace(p.text[p.pos])) p.pos += 1;
    }

    fn compound(p: *Parser) ParseError![]const Simple {
        var parts: std.ArrayList(Simple) = .empty;
        while (p.pos < p.text.len) {
            const part: Simple = switch (p.peek()) {
                '*' => blk: {
                    p.pos += 1;
                    break :blk .universal;
                },
                '#' => blk: {
                    p.pos += 1;
                    p.specificity.ids +|= 1;
                    break :blk .{ .id = try p.identifier() };
                },
                '.' => blk: {
                    p.pos += 1;
                    p.specificity.classes +|= 1;
                    break :blk .{ .class = try p.identifier() };
                },
                '&' => try p.parent(),
                '[' => try p.attribute(),
                ':' => try p.pseudo(),
                else => |c| blk: {
                    if (parts.items.len > 0 and (p.text[p.pos - 1] != '&' or !isIdentifierByte(c))) break;
                    if (!isIdentifierByte(c)) return error.Invalid;
                    p.specificity.types +|= 1;
                    break :blk .{ .type = try std.ascii.allocLowerString(p.arena, try p.identifier()) };
                },
            };
            try parts.append(p.arena, part);
        }
        if (parts.items.len == 0) return error.Invalid;
        return parts.items;
    }

    fn isIdentifierByte(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '\\' or c >= 0x80;
    }

    fn identifier(p: *Parser) ParseError![]const u8 {
        const start = p.pos;
        var escaped = false;
        while (p.pos < p.text.len and isIdentifierByte(p.text[p.pos])) : (p.pos += 1) {
            if (p.text[p.pos] == '\\') {
                escaped = true;
                p.pos += 1;
            }
        }
        p.pos = @min(p.pos, p.text.len);
        const raw = p.text[start..p.pos];
        if (raw.len == 0) return error.Invalid;
        if (!escaped) return raw;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '\\' and i + 1 < raw.len) i += 1;
            try out.append(p.arena, raw[i]);
        }
        return out.items;
    }

    fn attribute(p: *Parser) ParseError!Simple {
        const end = scanTo(p.text, p.pos + 1, "]");
        if (end >= p.text.len) return error.Invalid;
        const inner = trim(p.text[p.pos + 1 .. end]);
        p.pos = end + 1;
        p.specificity.classes +|= 1;
        const eq = std.mem.findScalar(u8, inner, '=') orelse return .{ .attribute = .{
            .name = try std.ascii.allocLowerString(p.arena, inner),
            .op = .exists,
            .value = "",
            .ignore_case = false,
        } };
        if (eq == 0) return error.Invalid;
        const op: Attribute.Op, const name_end = switch (inner[eq - 1]) {
            '~' => .{ .word, eq - 1 },
            '|' => .{ .dash, eq - 1 },
            '^' => .{ .prefix, eq - 1 },
            '$' => .{ .suffix, eq - 1 },
            '*' => .{ .contains, eq - 1 },
            else => .{ .equals, eq },
        };
        var value = trim(inner[eq + 1 ..]);
        var ignore_case = false;
        if (value.len > 0 and (value[0] == '"' or value[0] == '\'')) {
            const close = std.mem.findScalarPos(u8, value, 1, value[0]) orelse return error.Invalid;
            ignore_case = std.ascii.eqlIgnoreCase(trim(value[close + 1 ..]), "i");
            value = value[1..close];
        } else if (std.mem.findAny(u8, value, " \t\r\n")) |space| {
            ignore_case = std.ascii.eqlIgnoreCase(trim(value[space..]), "i");
            value = value[0..space];
        }
        return .{ .attribute = .{
            .name = try std.ascii.allocLowerString(p.arena, trim(inner[0..name_end])),
            .op = op,
            .value = value,
            .ignore_case = ignore_case,
        } };
    }

    fn pseudo(p: *Parser) ParseError!Simple {
        p.pos += 1;
        const is_element = p.peek() == ':';
        if (is_element) p.pos += 1;
        const name = try std.ascii.allocLowerString(p.arena, try p.identifier());
        var argument: ?[]const u8 = null;
        if (p.peek() == '(') {
            const end = scanTo(p.text, p.pos + 1, ")");
            if (end >= p.text.len) return error.Invalid;
            argument = trim(p.text[p.pos + 1 .. end]);
            p.pos = end + 1;
        }
        if (is_element) {
            if (std.mem.eql(u8, name, "slotted")) p.slotted = try p.list(argument orelse return error.Invalid);
            if (std.mem.eql(u8, name, "-webkit-input-placeholder") or std.mem.eql(u8, name, "-moz-placeholder")) return p.pseudoElement(.placeholder);
            return p.pseudoElement(std.meta.stringToEnum(PseudoElement, name) orelse .other);
        }

        const Kind = enum {
            root,
            empty,
            link,
            @"any-link",
            checked,
            disabled,
            enabled,
            @"first-child",
            @"last-child",
            @"only-child",
            @"first-of-type",
            @"last-of-type",
            @"nth-child",
            @"nth-last-child",
            @"nth-of-type",
            @"nth-last-of-type",
            not,
            is,
            where,
            matches,
            hover,
            active,
            focus,
            @"focus-visible",
            @"focus-within",
            visited,
            target,
            host,
            has,
            @"placeholder-shown",
            @"read-only",
            @"read-write",
            indeterminate,
            required,
            optional,
            defined,
            scope,
            before,
            after,
            @"first-line",
            @"first-letter",
            lang,
            valid,
            invalid,
            state,
        };
        const kind = std.meta.stringToEnum(Kind, name) orelse return error.Invalid;
        switch (kind) {
            .host => {
                p.specificity.classes +|= 1;
                const text = argument orelse return .{ .host = null };
                const hosts = try p.list(text);
                p.specificity = p.specificity.add(hosts[0].specificity);
                return .{ .host = hosts };
            },
            .has => {
                const text = argument orelse return error.Invalid;
                const absolute = try std.fmt.allocPrint(p.arena, ":scope {s}", .{text});
                return .{ .has = try p.list(absolute) };
            },
            .not, .is, .where, .matches => {
                const text = argument orelse return error.Invalid;
                const choices = if (kind == .not) try p.list(text) else try p.weighed(try parseForgiving(p.arena, text, p.depth + 1, p.nesting));
                if (kind != .where) p.specificity = p.specificity.add(highest(choices));
                return if (kind == .not) .{ .not = choices } else .{ .is = choices };
            },
            .before => return p.pseudoElement(.before),
            .after => return p.pseudoElement(.after),
            .@"first-line", .@"first-letter" => return p.pseudoElement(.other),
            else => p.specificity.classes +|= 1,
        }
        return switch (kind) {
            .root => .root,
            .lang => .{ .lang = argument orelse return error.Invalid },
            .empty => .empty,
            .link, .@"any-link" => .link,
            .checked => .checked,
            .disabled => .disabled,
            .enabled => .enabled,
            .@"first-child" => .{ .nth = .{ .a = 0, .b = 1 } },
            .@"last-child" => .{ .nth = .{ .a = 0, .b = 1, .from_end = true } },
            .@"first-of-type" => .{ .nth = .{ .a = 0, .b = 1, .of_type = true } },
            .@"last-of-type" => .{ .nth = .{ .a = 0, .b = 1, .from_end = true, .of_type = true } },
            .@"only-child" => .{ .is = try parseListDepth(p.arena, ":first-child:last-child", p.depth + 1) },
            .@"nth-child", .@"nth-last-child", .@"nth-of-type", .@"nth-last-of-type" => blk: {
                var nth = try parseNth(argument orelse return error.Invalid);
                nth.from_end = kind == .@"nth-last-child" or kind == .@"nth-last-of-type";
                nth.of_type = kind == .@"nth-of-type" or kind == .@"nth-last-of-type";
                break :blk .{ .nth = nth };
            },
            .hover => .{ .state = .hover },
            .active => .{ .state = .active },
            .focus, .@"focus-visible" => .{ .state = .focus },
            .@"focus-within" => .{ .state = .focus_within },
            .target => .{ .state = .target },
            .@"placeholder-shown" => .{ .state = .placeholder_shown },
            .@"read-only" => .{ .state = .read_only },
            .@"read-write" => .{ .state = .read_write },
            .indeterminate => .{ .state = .indeterminate },
            .required => .{ .state = .required },
            .optional => .{ .state = .optional },
            .defined => .{ .state = .defined },
            .valid => .{ .state = .valid },
            .invalid => .{ .state = .invalid },
            .state => .{ .custom_state = try wholeIdentifier(p.arena, argument orelse return error.Invalid) },
            .scope => .{ .state = .scope },
            else => .never,
        };
    }

    fn pseudoElement(p: *Parser, which: PseudoElement) Simple {
        p.specificity.types +|= 1;
        p.pseudo_element = which;
        return .universal;
    }
};

fn wholeIdentifier(arena: Allocator, text: []const u8) ParseError![]const u8 {
    var p: Parser = .{ .arena = arena, .text = text, .depth = 0 };
    if (text.len == 0 or std.ascii.isDigit(text[0])) return error.Invalid;
    const name = try p.identifier();
    return if (p.pos == text.len) name else error.Invalid;
}

fn parseNth(text: []const u8) error{Invalid}!Nth {
    if (std.ascii.eqlIgnoreCase(text, "odd")) return .{ .a = 2, .b = 1 };
    if (std.ascii.eqlIgnoreCase(text, "even")) return .{ .a = 2, .b = 0 };
    var buf: [32]u8 = undefined;
    var len: usize = 0;
    for (text) |c| {
        if (std.ascii.isWhitespace(c)) continue;
        if (len == buf.len) return error.Invalid;
        buf[len] = std.ascii.toLower(c);
        len += 1;
    }
    const compact = buf[0..len];
    const n = std.mem.findScalar(u8, compact, 'n') orelse
        return .{ .a = 0, .b = std.fmt.parseInt(i16, compact, 10) catch return error.Invalid };
    const a_text = compact[0..n];
    const b_text = compact[n + 1 ..];
    const a: i32 = if (a_text.len == 0 or std.mem.eql(u8, a_text, "+")) 1 else if (std.mem.eql(u8, a_text, "-")) -1 else std.fmt.parseInt(i16, a_text, 10) catch return error.Invalid;
    const b: i32 = if (b_text.len == 0) 0 else std.fmt.parseInt(i16, b_text, 10) catch return error.Invalid;
    return .{ .a = a, .b = b };
}

/// Walks the elements below `top` in document order and gives those that match.
pub const Search = struct {
    list: []const Selector,
    top: *Node,
    at: ?*Node,
    context: Context,
    only: ?*const Simple,
    single: ?*const Compound,

    pub fn init(list: []const Selector, top: *Node, context: Context) Search {
        const is_single = context.scope == null and list.len == 1 and list[0].compounds.len == 1;
        const is_simple = is_single and list[0].compounds[0].parts.len == 1;
        return .{
            .list = list,
            .top = top,
            .at = top,
            .context = context,
            .only = if (is_simple) &list[0].compounds[0].parts[0] else null,
            .single = if (is_single and !is_simple) &list[0].compounds[0] else null,
        };
    }

    pub fn next(s: *Search) ?*Node {
        if (s.only) |part| switch (part.*) {
            .class => |class| {
                const mask = dom.Element.classMask(class);
                while (s.step()) |n| {
                    const e = &n.data.element;
                    e.ensureClass();
                    const text = e.class_value orelse continue;
                    if ((e.class_bloom & mask) != mask) continue;
                    if (hasWord(text, class)) return n;
                }
            },
            .type => |name| {
                const tag = dom.Tag.fromName(name);
                if (tag != .unknown) {
                    while (s.step()) |n| {
                        const e = &n.data.element;
                        if (e.namespace == .html) {
                            if (e.tag == tag) return n;
                        } else if (same(name, e.name) or std.ascii.eqlIgnoreCase(name, e.name)) return n;
                    }
                } else {
                    while (s.step()) |n| if (matchSimple(part, n, s.context)) return n;
                }
            },
            .attribute => |*a| while (s.step()) |n| {
                const text = n.attr(a.name) orelse continue;
                if (matchAttribute(a, text)) return n;
            },
            else => while (s.step()) |n| if (matchSimple(part, n, s.context)) return n,
        } else if (s.single) |c0| {
            const tag = c0.tag;
            const mask = c0.class_mask;
            while (s.step()) |n| {
                const e = &n.data.element;
                if (tag != .unknown and e.namespace == .html and e.tag != tag) continue;
                if (mask != 0) {
                    e.ensureClass();
                    if ((e.class_bloom & mask) != mask) continue;
                }
                if (matchParts(c0, n, e, s.context)) return n;
            }
        } else while (s.step()) |n| if (matchesAny(s.list, n, s.context)) return n;
        return null;
    }

    inline fn step(s: *Search) ?*Node {
        while (s.at) |n| {
            s.at = n.first_child orelse n.followingSkippingChildren(s.top);
            const found = s.at orelse return null;
            if (found.data == .element) return found;
        }
        return null;
    }
};

pub fn matches(selector: *const Selector, node: *const Node) bool {
    return matchFrom(selector.compounds, node, .{});
}

pub fn matchesIn(selector: *const Selector, node: *const Node, context: Context) bool {
    return matchFrom(selector.compounds, node, context);
}

/// Matches a selector whose `compounds[0]` was already verified (single-part id/class/type bucket hit).
pub fn matchesRest(selector: *const Selector, node: *const Node, context: Context) bool {
    if (context.scope) |s| if (node == s.host) return false;
    const rest = selector.compounds[1..];
    if (rest.len == 0) return true;
    return matchCombinator(selector.compounds[0].combinator, rest, node, context);
}

pub fn mayMatch(compound: *const Compound, node: *const Node) bool {
    const e = &@constCast(node).data.element;
    if (compound.tag != .unknown and e.namespace == .html and e.tag != compound.tag) return false;
    if (compound.class_mask != 0) {
        e.ensureClass();
        if ((e.class_bloom & compound.class_mask) != compound.class_mask) return false;
    }
    for (compound.parts) |*part| switch (part.*) {
        .type, .id, .class => if (!matchSimple(part, node, .{})) return false,
        else => {},
    };
    return true;
}

fn isHostCompound(compound: *const Compound) bool {
    for (compound.parts) |p| switch (p) {
        .host => return true,
        .is => |list| for (list) |s| if (isHostCompound(&s.compounds[0])) return true,
        else => {},
    };
    return false;
}

inline fn matchParts(c0: *const Compound, node: *const Node, e: *const dom.Element, context: Context) bool {
    const tag_ok = c0.tag != .unknown and e.namespace == .html;
    for (c0.parts) |*part| {
        if (tag_ok and part.* == .type) continue;
        if (!matchSimple(part, node, context)) return false;
    }
    return true;
}

fn matchCombinator(combinator: Combinator, rest: []const Compound, node: *const Node, context: Context) bool {
    switch (combinator) {
        .child => return matchFrom(rest, parentIn(node, context) orelse return false, context),
        .adjacent => return matchFrom(rest, node.prevElement() orelse return false, context),
        .descendant => {
            var it = parentIn(node, context);
            while (it) |n| : (it = parentIn(n, context)) if (matchFrom(rest, n, context)) return true;
            return false;
        },
        .sibling => {
            var it = node.prevElement();
            while (it) |n| : (it = n.prevElement()) if (matchFrom(rest, n, context)) return true;
            return false;
        },
    }
}

fn matchFrom(compounds: []const Compound, node: *const Node, context: Context) bool {
    const c0 = &compounds[0];
    if (context.scope) |s| if (node == s.host and !isHostCompound(c0)) return false;
    const e = &@constCast(node).data.element;
    if (c0.tag != .unknown and e.namespace == .html and e.tag != c0.tag) return false;
    if (c0.class_mask != 0) {
        e.ensureClass();
        if ((e.class_bloom & c0.class_mask) != c0.class_mask) return false;
    }
    if (!matchParts(c0, node, e, context)) return false;
    const rest = compounds[1..];
    if (rest.len == 0) return true;
    return matchCombinator(c0.combinator, rest, node, context);
}

fn parentElement(node: *const Node) ?*const Node {
    const p = node.parent orelse return null;
    return if (p.data == .element) p else null;
}

fn parentIn(node: *const Node, context: Context) ?*const Node {
    const p = node.parent orelse return null;
    if (p.data == .element) return p;
    if (context.scope) |s| if (p == s) return s.host;
    return null;
}

fn matchState(state: State, node: *const Node, context: Context) bool {
    const doc = node.document;
    const e = node.element().?;
    return switch (state) {
        .hover => if (doc.hovered) |h| node.contains(h) else false,
        .active => if (doc.active) |h| node.contains(h) else false,
        .focus => doc.focused == node,
        .focus_within => if (doc.focused) |h| node.contains(h) else false,
        .target => doc.target == node,
        .placeholder_shown => (e.tag == .input or e.tag == .textarea) and node.attr("placeholder") != null and
            (if (node.state) |s| (if (s.value) |v| v.len == 0 else true) else true) and @as([]const u8, node.attr("value") orelse "").len == 0,
        .read_only => !isEditable(node),
        .read_write => isEditable(node),
        .indeterminate => if (node.state) |s| s.indeterminate else false,
        .required => node.attr("required") != null,
        .optional => (e.tag == .input or e.tag == .select or e.tag == .textarea) and node.attr("required") == null,
        .defined => std.mem.findScalar(u8, e.name, '-') == null or (if (node.state) |s| s.custom_state == .upgraded else false),
        .valid => validityOf(node) == .valid,
        .invalid => validityOf(node) == .invalid,
        .scope => if (context.anchor) |a| a == node else parentElement(node) == null,
    };
}

fn validityOf(node: *const Node) @import("../dom.zig").Validity {
    return (node.document.validity orelse return .none)(node);
}

fn hasCustomState(node: *const Node, name: []const u8) bool {
    const s = node.state orelse return false;
    for (s.custom_states) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

fn isEditable(node: *const Node) bool {
    const e = node.element().?;
    if (e.tag == .input or e.tag == .textarea) return node.attr("readonly") == null and node.attr("disabled") == null;
    return node.attr("contenteditable") != null;
}

fn matchSimple(simple: *const Simple, node: *const Node, context: Context) bool {
    const e = node.element().?;
    return switch (simple.*) {
        .universal => true,
        .never => false,
        .type => |name| same(name, e.name) or (e.namespace != .html and std.ascii.eqlIgnoreCase(name, e.name)),
        .id => |id| same(node.attr("id") orelse return false, id),
        .class => |class| blk: {
            const me = &@constCast(node).data.element;
            me.ensureClass();
            const text = me.class_value orelse break :blk false;
            break :blk hasWord(text, class);
        },
        .attribute => |*a| matchAttribute(a, node.attr(a.name) orelse return false),
        .root => parentElement(node) == null,
        .empty => node.first_child == null,
        .link => (e.tag == .a or e.tag == .area) and node.attr("href") != null,
        .checked => switch (e.tag) {
            .input, .option => node.isChecked(),
            else => false,
        },
        .disabled => node.isDisabled(),
        .enabled => node.canBeDisabled() and !node.isDisabled(),
        .not => |list| !matchesAny(list, node, context),
        .is => |list| matchesAny(list, node, context),
        .host => |list| if (context.scope) |s| s.host == node and (if (list) |l| matchesAny(l, node, .{}) else true) else false,
        .has => |list| matchHas(list, node),
        .state => |state| matchState(state, node, context),
        .custom_state => |name| hasCustomState(node, name),
        .nth => |nth| matchNth(nth, node),
        .lang => |lang| matchLang(lang, node),
    };
}

fn matchLang(languages: []const u8, node: *const Node) bool {
    var it: ?*const Node = node;
    const value = while (it) |n| : (it = n.parent) {
        if (n.attr("lang")) |l| break l;
    } else return false;
    var list = std.mem.tokenizeAny(u8, languages, " ,\"'");
    while (list.next()) |l| {
        if (std.ascii.startsWithIgnoreCase(value, l) and (value.len == l.len or value[l.len] == '-')) return true;
    }
    return false;
}

pub fn matchesAny(list: []const Selector, node: *const Node, context: Context) bool {
    for (list) |*s| if (matchFrom(s.compounds, node, context)) return true;
    return false;
}

fn matchHas(list: []const Selector, node: *const Node) bool {
    const top: *Node = @constCast(node);
    var it: ?*Node = top.following(top);
    while (it) |n| : (it = n.following(top)) {
        if (n.data == .element and matchesAny(list, n, .{ .anchor = node })) return true;
    }
    return false;
}

inline fn isSpace(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r' and c != 0x0b);
}

pub fn hasWord(text: []const u8, word: []const u8) bool {
    const wlen = word.len;
    if (wlen == 0 or text.len < wlen) return false;
    if (text.len == wlen) return same(text, word);
    const first = word[0];
    var at: usize = 0;
    while (at < text.len) {
        while (at < text.len and isSpace(text[at])) at += 1;
        const start = at;
        while (at < text.len and !isSpace(text[at])) at += 1;
        if (at - start == wlen and text[start] == first and std.mem.eql(u8, text[start..at], word)) return true;
    }
    return false;
}

fn matchAttribute(a: *const Attribute, value: []const u8) bool {
    if (a.op == .exists) return true;
    if (a.ignore_case) return switch (a.op) {
        .prefix => a.value.len > 0 and std.ascii.startsWithIgnoreCase(value, a.value),
        .suffix => a.value.len > 0 and std.ascii.endsWithIgnoreCase(value, a.value),
        .contains => a.value.len > 0 and std.ascii.findIgnoreCase(value, a.value) != null,
        else => std.ascii.eqlIgnoreCase(value, a.value),
    };
    return switch (a.op) {
        .exists => unreachable,
        .equals => same(value, a.value),
        .word => hasWord(value, a.value),
        .dash => std.mem.startsWith(u8, value, a.value) and (value.len == a.value.len or value[a.value.len] == '-'),
        .prefix => a.value.len > 0 and std.mem.startsWith(u8, value, a.value),
        .suffix => a.value.len > 0 and std.mem.endsWith(u8, value, a.value),
        .contains => a.value.len > 0 and std.mem.find(u8, value, a.value) != null,
    };
}

fn matchNth(nth: Nth, node: *const Node) bool {
    const name = node.element().?.name;
    var index: i32 = 1;
    var it = if (nth.from_end) node.nextElement() else node.prevElement();
    while (it) |n| : (it = if (nth.from_end) n.nextElement() else n.prevElement()) {
        if (!nth.of_type or std.mem.eql(u8, n.element().?.name, name)) index += 1;
    }
    const offset = index - nth.b;
    if (nth.a == 0) return offset == 0;
    return @rem(offset, nth.a) == 0 and @divTrunc(offset, nth.a) >= 0;
}

test "matching" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try @import("../html/TreeBuilder.zig").parse(arena,
        \\<div id=top class="a b"><p>1<p lang=en-US>2<p>3<a href=x.PDF id=l>k</a></div><span></span>
    );
    const link = doc.findFragment("l").?;
    const p3 = link.parent.?;
    const Case = struct { []const u8, *const Node, bool };
    for ([_]Case{
        .{ "a", link, true },                    .{ "#top a", link, true },                                .{ "div > a", link, false },
        .{ "div.a.b > P > a:link", link, true }, .{ "p + p a", link, true },                               .{ "p:first-child ~ p", p3, true },
        .{ "p:first-child + p", p3, false },     .{ ":nth-child(2n+1)", p3, true },                        .{ ":nth-child(even)", p3, false },
        .{ "p:last-child", p3, true },           .{ ":not(.x, div)", p3, true },                           .{ ":is(p, a)", p3, true },
        .{ "a[href$=pdf i]", link, true },       .{ "a[href$=pdf]", link, false },                         .{ "a[href$='pdf' i]", link, true },
        .{ "[lang|=en] + p", p3, true },         .{ "a:hover", link, false },                              .{ "a::before", link, true },
        .{ "a:lang(en)", link, false },          .{ "p:nth-child(2):lang(en)", p3.prevElement().?, true }, .{ "html:root a", link, true },
        .{ "p:nth-child(-n+2)", p3, false },     .{ "p:nth-last-of-type(1)", p3, true },
    }) |case| {
        const list = (try parseList(arena, case[0])) orelse return error.TestUnexpectedResult;
        std.testing.expectEqual(case[2], matches(&list[0], case[1])) catch |err| {
            std.debug.print("selector: {s}\n", .{case[0]});
            return err;
        };
    }
    try std.testing.expectEqual(null, try parseList(arena, "a, :bogus"));
    try std.testing.expectEqual(null, try parseList(arena, "a >"));
    try std.testing.expectEqual(null, try parseList(arena, ""));
    const spec = (try parseList(arena, "#a .b[c] d:not(#e)")).?[0].specificity;
    try std.testing.expectEqual(Specificity{ .ids = 2, .classes = 2, .types = 1 }, spec);
}
