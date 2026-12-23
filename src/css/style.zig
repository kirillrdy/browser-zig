//! Computed styles: interprets declaration values and runs the cascade.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const parser = @import("parser.zig");
const selector = @import("selector.zig");
const color_mod = @import("color.zig");
const values = @import("values.zig");
const media = @import("media.zig");

pub const Color = color_mod.Color;
pub const Length = values.Length;

pub const Property = enum {
    custom,
    // Longhands.
    display, color, background_color, font_size, font_weight, font_style, font_family, line_height,
    text_align, text_decoration_line, text_transform, text_indent, white_space, letter_spacing,
    vertical_align, visibility, list_style_type, box_sizing, width, height, min_width, max_width, min_height,
    margin_top, margin_right, margin_bottom, margin_left,
    padding_top, padding_right, padding_bottom, padding_left,
    border_top_width, border_right_width, border_bottom_width, border_left_width,
    border_top_style, border_right_style, border_bottom_style, border_left_style,
    border_top_color, border_right_color, border_bottom_color, border_left_color,
    // Shorthands.
    background, font, text_decoration, list_style, margin, padding, border, border_width, border_style,
    border_color, border_top, border_right, border_bottom, border_left,
    // Logical properties, mapped assuming horizontal left-to-right text.
    margin_block, margin_inline, padding_block, padding_inline,
    margin_block_start, margin_block_end, margin_inline_start, margin_inline_end,
    padding_block_start, padding_block_end, padding_inline_start, padding_inline_end,

    pub fn fromName(name: []const u8) ?Property {
        var buf: [32]u8 = undefined;
        if (name.len > buf.len) return null;
        for (name, 0..) |c, i| {
            if (c == '_') return null;
            buf[i] = if (c == '-') '_' else std.ascii.toLower(c);
        }
        const p = std.meta.stringToEnum(Property, buf[0..name.len]) orelse return null;
        return if (p == .custom) null else p;
    }

    fn inherited(p: Property) bool {
        return switch (p) {
            .color, .font_size, .font_weight, .font_style, .font_family, .line_height, .text_align,
            .text_transform, .text_indent, .white_space, .letter_spacing, .visibility, .list_style_type => true,
            else => false,
        };
    }
};

pub const Display = enum { none, block, @"inline", inline_block, list_item };
pub const TextAlign = enum { left, right, center };
pub const TextTransform = enum { none, uppercase, lowercase, capitalize };
pub const VerticalAlign = enum { baseline, sub, super };
pub const BorderStyle = enum { none, solid, dashed, dotted, double };
pub const ListStyle = enum { none, disc, circle, square, decimal, lower_alpha, upper_alpha, lower_roman, upper_roman };

pub const WhiteSpace = enum {
    normal, nowrap, pre, pre_wrap, pre_line,

    pub fn collapses(ws: WhiteSpace) bool {
        return ws == .normal or ws == .nowrap or ws == .pre_line;
    }
    pub fn keepsNewlines(ws: WhiteSpace) bool {
        return ws == .pre or ws == .pre_wrap or ws == .pre_line;
    }
    pub fn wraps(ws: WhiteSpace) bool {
        return ws != .nowrap and ws != .pre;
    }
};

pub const LineHeight = union(enum) { normal, number: f32, px: f32 };

pub const Side = enum(u2) { top, right, bottom, left };

pub const Border = struct {
    width: f32 = 3,
    style: BorderStyle = .none,
    /// Null means `currentcolor`.
    color: ?Color = null,

    pub fn used(b: Border) f32 {
        return if (b.style == .none) 0 else b.width;
    }
};

pub const Style = struct {
    display: Display = .@"inline",
    color: Color = .black,
    background: Color = .transparent,
    font_size: f32 = 16,
    font_weight: u16 = 400,
    italic: bool = false,
    /// Raw comma-separated family list.
    font_family: []const u8 = "serif",
    line_height: LineHeight = .normal,
    text_align: TextAlign = .left,
    underline: bool = false,
    line_through: bool = false,
    text_transform: TextTransform = .none,
    text_indent: Length = .zero,
    white_space: WhiteSpace = .normal,
    letter_spacing: f32 = 0,
    vertical_align: VerticalAlign = .baseline,
    visible: bool = true,
    list_style: ListStyle = .disc,
    border_box: bool = false,
    width: Length = .auto,
    height: Length = .auto,
    min_width: Length = .auto,
    /// `.auto` stands for `none`.
    max_width: Length = .auto,
    min_height: Length = .auto,
    margin: [4]Length = @splat(.zero),
    padding: [4]Length = @splat(.zero),
    border: [4]Border = @splat(.{}),
    custom: ?*const CustomProperties = null,

    /// A fresh style for a child: inherited properties copied, others initial.
    pub fn inherit(parent: *const Style) Style {
        return .{
            .color = parent.color,
            .font_size = parent.font_size,
            .font_weight = parent.font_weight,
            .italic = parent.italic,
            .font_family = parent.font_family,
            .line_height = parent.line_height,
            .text_align = parent.text_align,
            // Decorations propagate to descendants rather than inherit, but the
            // visible result is the same in the common cases.
            .underline = parent.underline,
            .line_through = parent.line_through,
            .text_transform = parent.text_transform,
            .text_indent = parent.text_indent,
            .white_space = parent.white_space,
            .letter_spacing = parent.letter_spacing,
            .visible = parent.visible,
            .list_style = parent.list_style,
            .custom = parent.custom,
        };
    }
};

/// Custom properties set on one element, chained to those it inherits.
pub const CustomProperties = struct {
    parent: ?*const CustomProperties,
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn get(self: ?*const CustomProperties, name: []const u8) ?[]const u8 {
        var it = self;
        while (it) |c| : (it = c.parent) if (c.map.get(name)) |v| return v;
        return null;
    }
};

pub const Viewport = struct { width: f32, height: f32 };

pub const StyleMap = std.AutoHashMapUnmanaged(*const Node, *const Style);

pub const Sheets = struct {
    user_agent: *const parser.Stylesheet,
    author: []const parser.Stylesheet,
};

/// Computes a style for every element in the document.
pub fn computeStyles(
    arena: Allocator,
    document: *const dom.Document,
    sheets: Sheets,
    viewport: Viewport,
) Allocator.Error!StyleMap {
    var c: Cascade = .{ .arena = arena, .viewport = viewport };
    try c.addSheet(sheets.user_agent, .user_agent);
    for (sheets.author) |*sheet| try c.addSheet(sheet, .author);
    const initial: Style = .{};
    var child = document.root.first_child;
    while (child) |n| : (child = n.next) if (n.data == .element) try c.element(n, &initial, true);
    return c.styles;
}

const Origin = enum(u2) { user_agent, hint, author, inline_style };

/// One selector of one rule, filed under its most selective key.
const Candidate = struct {
    selector: *const selector.Selector,
    declarations: []const parser.Declaration,
    origin: Origin,
    order: u32,
};

const Bucket = std.StringHashMapUnmanaged(std.ArrayList(Candidate));

const Matched = struct {
    declaration: *const parser.Declaration,
    /// Sort key: importance, origin, specificity, then source order.
    key: u128,
};

const Cascade = struct {
    arena: Allocator,
    viewport: Viewport,
    styles: StyleMap = .empty,
    by_id: Bucket = .empty,
    by_class: Bucket = .empty,
    by_type: Bucket = .empty,
    universal: std.ArrayList(Candidate) = .empty,
    order: u32 = 0,
    root_font_size: f32 = 16,
    matched: std.ArrayList(Matched) = .empty,

    fn addSheet(c: *Cascade, sheet: *const parser.Stylesheet, origin: Origin) Allocator.Error!void {
        const active = try c.arena.alloc(bool, sheet.media.len);
        for (sheet.media, active) |m, *a| {
            // Parents always precede their children in the list.
            a.* = (if (m.parent) |p| active[p] else true) and media.matches(m.query, c.viewport);
        }
        for (sheet.rules) |*rule| {
            c.order += 1;
            if (rule.media) |m| if (!active[m]) continue;
            for (rule.selectors) |*s| {
                const candidate: Candidate = .{ .selector = s, .declarations = rule.declarations, .origin = origin, .order = c.order };
                var id: ?[]const u8 = null;
                var class: ?[]const u8 = null;
                var tag: ?[]const u8 = null;
                for (s.compounds[0].parts) |part| switch (part) {
                    .id => |v| id = v,
                    .class => |v| class = v,
                    .type => |v| tag = v,
                    else => {},
                };
                const list = if (id) |k|
                    (try c.by_id.getOrPutValue(c.arena, k, .empty)).value_ptr
                else if (class) |k|
                    (try c.by_class.getOrPutValue(c.arena, k, .empty)).value_ptr
                else if (tag) |k|
                    (try c.by_type.getOrPutValue(c.arena, k, .empty)).value_ptr
                else
                    &c.universal;
                try list.append(c.arena, candidate);
            }
        }
    }

    fn element(c: *Cascade, node: *Node, parent: *const Style, is_root: bool) Allocator.Error!void {
        c.matched.clearRetainingCapacity();
        const e = node.element().?;
        if (node.attr("id")) |id| try c.collect(c.by_id.get(id), node);
        if (node.attr("class")) |class| {
            var it = std.mem.tokenizeAny(u8, class, " \t\r\n\x0c");
            while (it.next()) |name| try c.collect(c.by_class.get(name), node);
        }
        try c.collect(c.by_type.get(e.name), node);
        try c.collect(c.universal, node);
        try c.addDeclarations(try presentationalHints(c.arena, node), .hint, .{}, 0);
        if (node.attr("style")) |text| {
            try c.addDeclarations(try parser.parseDeclarations(c.arena, text), .inline_style, .{}, 0);
        }
        // Stable, so that declarations within one block keep their order.
        std.sort.block(Matched, c.matched.items, {}, struct {
            fn lessThan(_: void, a: Matched, b: Matched) bool {
                return a.key < b.key;
            }
        }.lessThan);

        const style = try c.arena.create(Style);
        style.* = .inherit(parent);
        try c.applyCustom(style);
        var ctx: Applier = .{
            .style = style,
            .parent = parent,
            .units = .{ .em = parent.font_size, .rem = if (is_root) 16 else c.root_font_size, .viewport = c.viewport },
        };
        // Font size first, because every other `em` depends on it.
        inline for (.{ true, false }) |font_pass| {
            for (c.matched.items) |m| {
                const d = m.declaration;
                if (d.property == .custom) continue;
                const is_font = d.property == .font_size or d.property == .font;
                if (font_pass and !is_font) continue;
                ctx.font_pass = font_pass;
                const value = if (std.mem.find(u8, d.value, "var(") != null)
                    (try substitute(c.arena, d.value, style.custom, 0)) orelse continue
                else
                    d.value;
                ctx.apply(d.property, parser.trim(value));
            }
            ctx.units.em = style.font_size;
        }
        if (is_root) {
            c.root_font_size = style.font_size;
            if (style.display != .none) style.display = .block;
        }
        try c.styles.put(c.arena, node, style);

        var child = node.first_child;
        while (child) |n| : (child = n.next) if (n.data == .element) try c.element(n, style, false);
    }

    fn collect(c: *Cascade, list: ?std.ArrayList(Candidate), node: *const Node) Allocator.Error!void {
        for ((list orelse return).items) |*candidate| {
            if (!selector.matches(candidate.selector, node)) continue;
            try c.addDeclarations(candidate.declarations, candidate.origin, candidate.selector.specificity, candidate.order);
        }
    }

    fn addDeclarations(
        c: *Cascade,
        declarations: []const parser.Declaration,
        origin: Origin,
        specificity: selector.Specificity,
        order: u32,
    ) Allocator.Error!void {
        for (declarations) |*d| {
            // For important declarations the origin order is reversed.
            const level: u128 = if (d.important) @as(u8, 7) - @backingInt(origin) else @backingInt(origin);
            const important_inline: u128 = if (d.important and origin == .inline_style) 1 else 0;
            const spec: u32 = @bitCast(specificity);
            const adjusted = if (important_inline == 1) @as(u128, 7) - @backingInt(Origin.author) else level;
            try c.matched.append(c.arena, .{
                .declaration = d,
                .key = adjusted << 65 | important_inline << 64 | @as(u128, spec) << 32 | order,
            });
        }
    }

    fn applyCustom(c: *Cascade, style: *Style) Allocator.Error!void {
        var own: ?*CustomProperties = null;
        for (c.matched.items) |m| {
            if (m.declaration.property != .custom) continue;
            const set = own orelse blk: {
                const new = try c.arena.create(CustomProperties);
                new.* = .{ .parent = style.custom };
                own = new;
                break :blk new;
            };
            try set.map.put(c.arena, m.declaration.custom_name, m.declaration.value);
        }
        if (own) |o| style.custom = o;
    }
};

const max_substitution = 16 * 1024;

/// Expands `var()` references. Returns null when one is undefined without a
/// fallback, which makes the declaration invalid.
fn substitute(arena: Allocator, text: []const u8, custom: ?*const CustomProperties, depth: usize) Allocator.Error!?[]const u8 {
    if (depth > 12) return null; // Also catches reference cycles.
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, "var(")) |at| {
        try out.appendSlice(arena, text[pos..at]);
        const start = at + "var(".len;
        const end = parser.scanTo(text, start, ")");
        const comma = parser.scanTo(text[0..end], start, ",");
        const name = parser.trim(text[start..comma]);
        var value: ?[]const u8 = null;
        if (CustomProperties.get(custom, name)) |v| value = try substitute(arena, v, custom, depth + 1);
        if (value == null and comma < end) value = try substitute(arena, text[comma + 1 .. end], custom, depth + 1);
        try out.appendSlice(arena, value orelse return null);
        if (out.items.len > max_substitution) return null;
        pos = @min(end + 1, text.len);
    }
    try out.appendSlice(arena, text[pos..]);
    return out.items;
}

const Applier = struct {
    style: *Style,
    parent: *const Style,
    units: values.Units,
    /// While set, only the font size may be written.
    font_pass: bool = false,

    fn apply(a: *Applier, property: Property, value: []const u8) void {
        const eql = std.ascii.eqlIgnoreCase;
        switch (property) {
            .custom => {},
            .margin => a.sides(.{ .margin_top, .margin_right, .margin_bottom, .margin_left }, value),
            .padding => a.sides(.{ .padding_top, .padding_right, .padding_bottom, .padding_left }, value),
            .border_width => a.sides(.{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width }, value),
            .border_style => a.sides(.{ .border_top_style, .border_right_style, .border_bottom_style, .border_left_style }, value),
            .border_color => a.sides(.{ .border_top_color, .border_right_color, .border_bottom_color, .border_left_color }, value),
            .margin_block => a.pair(.margin_top, .margin_bottom, value),
            .margin_inline => a.pair(.margin_left, .margin_right, value),
            .padding_block => a.pair(.padding_top, .padding_bottom, value),
            .padding_inline => a.pair(.padding_left, .padding_right, value),
            .margin_block_start => a.apply(.margin_top, value),
            .margin_block_end => a.apply(.margin_bottom, value),
            .margin_inline_start => a.apply(.margin_left, value),
            .margin_inline_end => a.apply(.margin_right, value),
            .padding_block_start => a.apply(.padding_top, value),
            .padding_block_end => a.apply(.padding_bottom, value),
            .padding_inline_start => a.apply(.padding_left, value),
            .padding_inline_end => a.apply(.padding_right, value),
            .border => for ([_]Side{ .top, .right, .bottom, .left }) |side| a.border(side, value),
            .border_top => a.border(.top, value),
            .border_right => a.border(.right, value),
            .border_bottom => a.border(.bottom, value),
            .border_left => a.border(.left, value),
            .background => a.background(value),
            .font => a.font(value),
            .list_style => {
                if (a.wide(.list_style_type, value)) return;
                var it: parser.ValueIterator = .{ .text = value };
                while (it.next()) |part| if (parseListStyle(part)) |v| {
                    a.style.list_style = v;
                };
            },
            .text_decoration => a.apply(.text_decoration_line, value),
            else => {
                if (a.font_pass and property != .font_size) return;
                if (!eql(value, "inherit") and !eql(value, "initial") and !eql(value, "unset") and
                    !eql(value, "revert") and !eql(value, "revert-layer")) return a.longhand(property, value);
                _ = a.wide(property, value);
            },
        }
    }

    /// Handles the CSS-wide keywords for a longhand; returns whether it did.
    fn wide(a: *Applier, property: Property, value: []const u8) bool {
        const initial: Style = .{};
        const eql = std.ascii.eqlIgnoreCase;
        const source: *const Style = if (eql(value, "inherit"))
            a.parent
        else if (eql(value, "initial"))
            &initial
        else if (eql(value, "unset") or eql(value, "revert") or eql(value, "revert-layer"))
            (if (property.inherited()) a.parent else &initial)
        else
            return false;
        copy(a.style, source, property);
        return true;
    }

    fn sides(a: *Applier, properties: [4]Property, value: []const u8) void {
        var it: parser.ValueIterator = .{ .text = value };
        const top = it.next() orelse return;
        const right = it.next() orelse top;
        const bottom = it.next() orelse top;
        const left = it.next() orelse right;
        if (it.next() != null) return;
        for (properties, [_][]const u8{ top, right, bottom, left }) |p, v| a.apply(p, v);
    }

    fn pair(a: *Applier, first: Property, second: Property, value: []const u8) void {
        var it: parser.ValueIterator = .{ .text = value };
        const start = it.next() orelse return;
        a.apply(first, start);
        a.apply(second, it.next() orelse start);
    }

    fn border(a: *Applier, side: Side, value: []const u8) void {
        if (a.font_pass) return;
        var result: Border = .{};
        const i = @backingInt(side);
        if (std.ascii.eqlIgnoreCase(value, "inherit")) {
            a.style.border[i] = a.parent.border[i];
            return;
        }
        var it: parser.ValueIterator = .{ .text = value };
        while (it.next()) |part| {
            if (parseBorderWidth(part, a.units)) |w| {
                result.width = w;
            } else if (parseBorderStyle(part)) |s| {
                result.style = s;
            } else if (color_mod.parse(part)) |c| {
                result.color = c;
            } else if (!std.ascii.eqlIgnoreCase(part, "currentcolor") and !isWide(part)) return;
        }
        a.style.border[i] = result;
    }

    fn isWide(value: []const u8) bool {
        return std.ascii.eqlIgnoreCase(value, "initial") or std.ascii.eqlIgnoreCase(value, "unset");
    }

    fn background(a: *Applier, value: []const u8) void {
        if (a.font_pass or a.wide(.background_color, value)) return;
        // The colour lives in the last layer.
        var start: usize = 0;
        while (true) {
            const end = parser.scanTo(value, start, ",");
            if (end >= value.len) break;
            start = end + 1;
        }
        var result: Color = .transparent;
        var it: parser.ValueIterator = .{ .text = value[start..] };
        while (it.next()) |part| {
            if (std.ascii.eqlIgnoreCase(part, "currentcolor")) result = a.style.color;
            if (color_mod.parse(part)) |c| result = c;
        }
        a.style.background = result;
    }

    /// `[style || variant || weight || stretch]? size[/line-height]? family`
    fn font(a: *Applier, value: []const u8) void {
        if (values.isWideKeyword(value)) {
            for ([_]Property{ .font_size, .font_weight, .font_style, .font_family, .line_height }) |p| a.apply(p, value);
            return;
        }
        var it: parser.ValueIterator = .{ .text = value };
        var weight: []const u8 = "normal";
        var slant: []const u8 = "normal";
        while (it.next()) |part| {
            const slash = std.mem.findScalar(u8, part, '/') orelse part.len;
            const size = parseFontSize(part[0..slash], a.units, a.parent.font_size);
            // A bare number here is a weight: sizes need a unit.
            const is_number = if (std.fmt.parseFloat(f32, part)) |_| true else |_| false;
            if (size == null or is_number) {
                if (std.ascii.eqlIgnoreCase(part, "italic") or std.ascii.eqlIgnoreCase(part, "oblique")) slant = part;
                if (is_number or std.ascii.startsWithIgnoreCase(part, "bold") or std.ascii.eqlIgnoreCase(part, "lighter")) weight = part;
                continue;
            }
            const family = parser.trim(it.text[it.pos..]);
            if (family.len == 0) return;
            if (a.font_pass) {
                a.style.font_size = size.?;
                return;
            }
            a.apply(.line_height, if (slash < part.len) part[slash + 1 ..] else "normal");
            a.apply(.font_weight, weight);
            a.apply(.font_style, slant);
            a.style.font_family = family;
            return;
        }
    }

    fn longhand(a: *Applier, property: Property, value: []const u8) void {
        const s = a.style;
        switch (property) {
            .display => s.display = parseDisplay(value) orelse return,
            .color => s.color = if (std.ascii.eqlIgnoreCase(value, "currentcolor")) a.parent.color else color_mod.parse(value) orelse return,
            .background_color => s.background = if (std.ascii.eqlIgnoreCase(value, "currentcolor")) s.color else color_mod.parse(value) orelse return,
            .font_size => {
                // Written in the first pass; the second would see the wrong `em`.
                if (a.font_pass) s.font_size = parseFontSize(value, a.units, a.parent.font_size) orelse return;
            },
            .font_weight => s.font_weight = parseFontWeight(value, a.parent.font_weight) orelse return,
            .font_style => s.italic = std.ascii.startsWithIgnoreCase(value, "italic") or std.ascii.startsWithIgnoreCase(value, "oblique"),
            .font_family => s.font_family = value,
            .line_height => s.line_height = parseLineHeight(value, a.units) orelse return,
            .text_align => s.text_align = parseTextAlign(value) orelse return,
            .text_decoration_line => {
                s.underline = false;
                s.line_through = false;
                var it: parser.ValueIterator = .{ .text = value };
                while (it.next()) |part| {
                    if (std.ascii.eqlIgnoreCase(part, "underline")) s.underline = true;
                    if (std.ascii.eqlIgnoreCase(part, "line-through")) s.line_through = true;
                }
            },
            .text_transform => s.text_transform = keyword(TextTransform, value) orelse return,
            .text_indent => s.text_indent = values.parseLength(value, a.units) orelse return,
            .white_space => s.white_space = keyword(WhiteSpace, value) orelse return,
            .letter_spacing => s.letter_spacing = if (std.ascii.eqlIgnoreCase(value, "normal")) 0 else plainPx(value, a.units) orelse return,
            .vertical_align => s.vertical_align = keyword(VerticalAlign, value) orelse .baseline,
            .visibility => s.visible = std.ascii.eqlIgnoreCase(value, "visible"),
            .list_style_type => s.list_style = parseListStyle(value) orelse return,
            .box_sizing => s.border_box = std.ascii.eqlIgnoreCase(value, "border-box"),
            .width => s.width = parseSize(value, a.units) orelse return,
            .height => s.height = parseSize(value, a.units) orelse return,
            .min_width => s.min_width = parseSize(value, a.units) orelse return,
            .max_width => s.max_width = parseSize(value, a.units) orelse return,
            .min_height => s.min_height = parseSize(value, a.units) orelse return,
            .margin_top, .margin_right, .margin_bottom, .margin_left => {
                const i = @backingInt(property) - @backingInt(Property.margin_top);
                s.margin[i] = if (std.ascii.eqlIgnoreCase(value, "auto")) .auto else values.parseLength(value, a.units) orelse return;
            },
            .padding_top, .padding_right, .padding_bottom, .padding_left => {
                const i = @backingInt(property) - @backingInt(Property.padding_top);
                const v = values.parseLength(value, a.units) orelse return;
                if (v.value.px < 0 and v.value.percent == 0) return;
                s.padding[i] = v;
            },
            .border_top_width, .border_right_width, .border_bottom_width, .border_left_width => {
                const i = @backingInt(property) - @backingInt(Property.border_top_width);
                s.border[i].width = parseBorderWidth(value, a.units) orelse return;
            },
            .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => {
                const i = @backingInt(property) - @backingInt(Property.border_top_style);
                s.border[i].style = parseBorderStyle(value) orelse return;
            },
            .border_top_color, .border_right_color, .border_bottom_color, .border_left_color => {
                const i = @backingInt(property) - @backingInt(Property.border_top_color);
                s.border[i].color = if (std.ascii.eqlIgnoreCase(value, "currentcolor")) null else color_mod.parse(value) orelse return;
            },
            else => unreachable, // Shorthands are expanded in `apply`.
        }
    }
};

fn copy(dst: *Style, src: *const Style, property: Property) void {
    switch (property) {
        .display => dst.display = src.display,
        .color => dst.color = src.color,
        .background_color => dst.background = src.background,
        .font_size => dst.font_size = src.font_size,
        .font_weight => dst.font_weight = src.font_weight,
        .font_style => dst.italic = src.italic,
        .font_family => dst.font_family = src.font_family,
        .line_height => dst.line_height = src.line_height,
        .text_align => dst.text_align = src.text_align,
        .text_decoration_line => {
            dst.underline = src.underline;
            dst.line_through = src.line_through;
        },
        .text_transform => dst.text_transform = src.text_transform,
        .text_indent => dst.text_indent = src.text_indent,
        .white_space => dst.white_space = src.white_space,
        .letter_spacing => dst.letter_spacing = src.letter_spacing,
        .vertical_align => dst.vertical_align = src.vertical_align,
        .visibility => dst.visible = src.visible,
        .list_style_type => dst.list_style = src.list_style,
        .box_sizing => dst.border_box = src.border_box,
        .width => dst.width = src.width,
        .height => dst.height = src.height,
        .min_width => dst.min_width = src.min_width,
        .max_width => dst.max_width = src.max_width,
        .min_height => dst.min_height = src.min_height,
        .margin_top, .margin_right, .margin_bottom, .margin_left => {
            const i = @backingInt(property) - @backingInt(Property.margin_top);
            dst.margin[i] = src.margin[i];
        },
        .padding_top, .padding_right, .padding_bottom, .padding_left => {
            const i = @backingInt(property) - @backingInt(Property.padding_top);
            dst.padding[i] = src.padding[i];
        },
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width => {
            const i = @backingInt(property) - @backingInt(Property.border_top_width);
            dst.border[i].width = src.border[i].width;
        },
        .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => {
            const i = @backingInt(property) - @backingInt(Property.border_top_style);
            dst.border[i].style = src.border[i].style;
        },
        .border_top_color, .border_right_color, .border_bottom_color, .border_left_color => {
            const i = @backingInt(property) - @backingInt(Property.border_top_color);
            dst.border[i].color = src.border[i].color;
        },
        else => {},
    }
}

// --- Value parsing ---

/// Matches an enum whose field names are the CSS keywords with '_' for '-'.
fn keyword(comptime T: type, value: []const u8) ?T {
    var buf: [24]u8 = undefined;
    if (value.len > buf.len) return null;
    for (value, 0..) |c, i| buf[i] = if (c == '-') '_' else std.ascii.toLower(c);
    return std.meta.stringToEnum(T, buf[0..value.len]);
}

fn parseDisplay(value: []const u8) ?Display {
    const Keyword = enum {
        none, block, @"inline", inline_block, list_item, flow_root, contents, flex, inline_flex, grid,
        inline_grid, table, inline_table, table_row, table_cell, table_row_group, table_header_group,
        table_footer_group, table_caption, table_column, table_column_group,
    };
    return switch (keyword(Keyword, value) orelse return null) {
        .none, .table_column, .table_column_group => .none,
        .@"inline", .contents => .@"inline",
        .inline_block, .inline_flex, .inline_grid, .inline_table => .inline_block,
        .list_item => .list_item,
        // Flex, grid and tables are laid out as plain blocks for now.
        else => .block,
    };
}

fn parseListStyle(value: []const u8) ?ListStyle {
    if (std.ascii.eqlIgnoreCase(value, "lower-latin")) return .lower_alpha;
    if (std.ascii.eqlIgnoreCase(value, "upper-latin")) return .upper_alpha;
    return keyword(ListStyle, value);
}

fn parseTextAlign(value: []const u8) ?TextAlign {
    const Keyword = enum { left, right, center, start, end, justify, _webkit_center };
    return switch (keyword(Keyword, value) orelse return null) {
        .left, .start, .justify => .left,
        .right, .end => .right,
        .center, ._webkit_center => .center,
    };
}

fn parseBorderStyle(value: []const u8) ?BorderStyle {
    const Keyword = enum { none, hidden, solid, dashed, dotted, double, groove, ridge, inset, outset };
    return switch (keyword(Keyword, value) orelse return null) {
        .none, .hidden => .none,
        .dashed => .dashed,
        .dotted => .dotted,
        .double => .double,
        .solid, .groove, .ridge, .inset, .outset => .solid,
    };
}

fn parseBorderWidth(value: []const u8, units: values.Units) ?f32 {
    const Keyword = enum { thin, medium, thick };
    if (keyword(Keyword, value)) |k| return switch (k) {
        .thin => 1,
        .medium => 3,
        .thick => 5,
    };
    const v = plainPx(value, units) orelse return null;
    return if (v < 0) null else v;
}

fn plainPx(value: []const u8, units: values.Units) ?f32 {
    const v = values.parseLength(value, units) orelse return null;
    return if (v.value.percent != 0) null else v.value.px;
}

fn parseSize(value: []const u8, units: values.Units) ?Length {
    const Keyword = enum { auto, none, fit_content, min_content, max_content };
    if (keyword(Keyword, value) != null) return .auto;
    const v = values.parseLength(value, units) orelse return null;
    return if (v.value.px < 0 and v.value.percent == 0) null else v;
}

fn parseLineHeight(value: []const u8, units: values.Units) ?LineHeight {
    if (std.ascii.eqlIgnoreCase(value, "normal")) return .normal;
    if (std.fmt.parseFloat(f32, value)) |n| {
        return if (n >= 0 and n < 1000) .{ .number = n } else null;
    } else |_| {}
    const v = values.parseLength(value, units) orelse return null;
    const px = v.resolve(units.em);
    return if (px >= 0) .{ .px = px } else null;
}

fn parseFontSize(value: []const u8, units: values.Units, parent: f32) ?f32 {
    const Keyword = enum { xx_small, x_small, small, medium, large, x_large, xx_large, xxx_large, smaller, larger };
    if (keyword(Keyword, value)) |k| return switch (k) {
        .xx_small => 9,
        .x_small => 10,
        .small => 13,
        .medium => 16,
        .large => 18,
        .x_large => 24,
        .xx_large => 32,
        .xxx_large => 48,
        .smaller => parent / 1.2,
        .larger => parent * 1.2,
    };
    const v = values.parseLength(value, units) orelse return null;
    const px = v.resolve(parent);
    return if (px >= 0) @min(px, 2000) else null;
}

fn parseFontWeight(value: []const u8, parent: u16) ?u16 {
    const Keyword = enum { normal, bold, bolder, lighter };
    if (keyword(Keyword, value)) |k| return switch (k) {
        .normal => 400,
        .bold => 700,
        .bolder => if (parent < 350) 400 else if (parent < 550) 700 else 900,
        .lighter => if (parent < 550) 100 else if (parent < 750) 400 else 700,
    };
    const n = std.fmt.parseFloat(f32, value) catch return null;
    return if (n >= 1 and n <= 1000) @intFromFloat(n) else null;
}

/// Translates legacy attributes such as `bgcolor` into declarations.
fn presentationalHints(arena: Allocator, node: *const Node) Allocator.Error![]const parser.Declaration {
    var out: std.ArrayList(parser.Declaration) = .empty;
    const e = node.element().?;
    for (e.attributes.items) |a| {
        const Name = enum { bgcolor, color, text, align_, width, height, size, face, hspace, nowrap };
        const key = if (std.mem.eql(u8, a.name, "align")) "align_" else a.name;
        const name = std.meta.stringToEnum(Name, key) orelse continue;
        const property: Property = switch (name) {
            .bgcolor => switch (e.tag) {
                .body, .table, .tr, .td, .th, .tbody, .thead, .tfoot => .background_color,
                else => continue,
            },
            .color => if (e.tag == .font) .color else continue,
            .text => if (e.tag == .body) .color else continue,
            .align_ => switch (e.tag) {
                .p, .div, .h1, .h2, .h3, .h4, .h5, .h6, .td, .th, .tr => .text_align,
                else => continue,
            },
            .width => switch (e.tag) {
                .table, .td, .th, .hr => .width,
                else => continue,
            },
            .size => if (e.tag == .font) .font_size else continue,
            .face => if (e.tag == .font) .font_family else continue,
            .nowrap => .white_space,
            .height, .hspace => continue,
        };
        const raw = parser.trim(a.value);
        const value: []const u8 = switch (name) {
            .size => legacyFontSize(raw) orelse continue,
            .nowrap => "nowrap",
            .width => if (std.mem.endsWith(u8, raw, "%")) raw else try std.fmt.allocPrint(arena, "{s}px", .{raw}),
            // "bgcolor=ff6600" is accepted without the '#'.
            .bgcolor, .color, .text => if (color_mod.parse(raw) == null) try std.fmt.allocPrint(arena, "#{s}", .{raw}) else raw,
            else => raw,
        };
        if (value.len > 0) try out.append(arena, .{ .property = property, .value = value });
    }
    return out.items;
}

fn legacyFontSize(value: []const u8) ?[]const u8 {
    const sizes = [_][]const u8{ "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large" };
    const n = std.fmt.parseInt(i32, value, 10) catch return null;
    const relative = value[0] == '+' or value[0] == '-';
    return sizes[@intCast(std.math.clamp(if (relative) 3 + n else n, 1, 7) - 1)];
}

// --- Tests ---

const TestPage = struct {
    arena: std.heap.ArenaAllocator,
    doc: dom.Document,
    styles: StyleMap,

    fn init(html: []const u8, css: []const u8) !*TestPage {
        const page = try std.testing.allocator.create(TestPage);
        page.arena = .init(std.testing.allocator);
        const arena = page.arena.allocator();
        page.doc = try @import("../html/TreeBuilder.zig").parse(arena, html);
        const ua = try parser.parseStylesheet(arena, "div,p{display:block} a:link{color:blue;text-decoration:underline}");
        const author = try parser.parseStylesheet(arena, css);
        page.styles = try computeStyles(arena, &page.doc, .{ .user_agent = &ua, .author = &.{author} }, .{ .width = 800, .height = 600 });
        return page;
    }

    fn deinit(page: *TestPage) void {
        page.arena.deinit();
        std.testing.allocator.destroy(page);
    }

    fn get(page: *TestPage, id: []const u8) *const Style {
        return page.styles.get(page.doc.findFragment(id).?).?;
    }
};

test "cascade order, inheritance and units" {
    const page = try TestPage.init(
        "<div id=d class=c style='width:50%'><p id=p><a id=a href=x>x</a><b id=b>",
        \\div { color: red; font-size: 20px; margin: 1em 2em; width: 1px }
        \\.c { color: green } div { color: blue }
        \\#p { font: italic bold 2em/1.5 "A B", serif; padding: 1em; color: inherit; border-left: 2px solid }
        \\p { color: black !important; padding-left: 1rem }
        \\b { font-size: 50%; margin-left: calc(10px + 2 * 1em); color: initial; border: 1px dashed #123 }
        \\@media (max-width: 500px) { b { color: red } }
    );
    defer page.deinit();
    const d = page.get("d");
    try std.testing.expectEqual(Color.rgb(0x008000), d.color);
    try std.testing.expectEqual(20, d.margin[0].value.px);
    try std.testing.expectEqual(40, d.margin[3].value.px);
    try std.testing.expectEqual(50, d.width.value.percent);
    const p = page.get("p");
    try std.testing.expectEqual(Color.black, p.color);
    try std.testing.expectEqual(40, p.font_size);
    try std.testing.expectEqual(1.5, p.line_height.number);
    try std.testing.expectEqual(700, p.font_weight);
    try std.testing.expect(p.italic);
    try std.testing.expectEqualStrings("\"A B\", serif", p.font_family);
    try std.testing.expectEqual(40, p.padding[3].value.px);
    try std.testing.expectEqual(2, p.border[3].used());
    try std.testing.expectEqual(0, p.border[0].used());
    const a = page.get("a");
    try std.testing.expect(a.underline);
    try std.testing.expectEqual(Color.rgb(0x0000ff), a.color);
    const b = page.get("b");
    try std.testing.expectEqual(20, b.font_size);
    try std.testing.expectEqual(50, b.margin[3].value.px);
    try std.testing.expectEqual(.dashed, b.border[2].style);
    try std.testing.expectEqual(Color.black, b.color);
}

test "important inline styles and custom properties" {
    const page = try TestPage.init(
        "<div id=d style='color:red; --x: 3px'><p id=p style='color:red !important'>",
        \\div { color: green !important; padding: var(--x) var(--nope, 7px); width: var(--nope) }
        \\p { color: blue !important; --loop: var(--loop); margin: var(--loop, 4px); height: calc(var(--x) * 2) }
        \\:root { --x: 1px }
    );
    defer page.deinit();
    const d = page.get("d");
    try std.testing.expectEqual(Color.rgb(0x008000), d.color);
    try std.testing.expectEqual(3, d.padding[0].value.px);
    try std.testing.expectEqual(7, d.padding[1].value.px);
    try std.testing.expect(d.width == .auto);
    const p = page.get("p");
    try std.testing.expectEqual(Color.rgb(0xff0000), p.color);
    try std.testing.expectEqual(4, p.margin[0].value.px);
    try std.testing.expectEqual(6, p.height.value.px);
}
