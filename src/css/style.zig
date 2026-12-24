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
    display,
    color,
    background_color,
    font_size,
    font_weight,
    font_style,
    font_family,
    line_height,
    text_align,
    text_decoration_line,
    text_transform,
    text_indent,
    white_space,
    letter_spacing,
    vertical_align,
    visibility,
    list_style_type,
    box_sizing,
    width,
    height,
    min_width,
    max_width,
    min_height,
    max_height,
    margin_top,
    margin_right,
    margin_bottom,
    margin_left,
    padding_top,
    padding_right,
    padding_bottom,
    padding_left,
    border_top_width,
    border_right_width,
    border_bottom_width,
    border_left_width,
    border_top_style,
    border_right_style,
    border_bottom_style,
    border_left_style,
    border_top_color,
    border_right_color,
    border_bottom_color,
    border_left_color,
    background_image,
    background_size,
    background_repeat,
    background_position,
    border_top_left_radius,
    border_top_right_radius,
    border_bottom_right_radius,
    border_bottom_left_radius,
    overflow_x,
    overflow_y,
    float,
    clear,
    position,
    top,
    right,
    bottom,
    left,
    object_fit,
    filter,
    content,
    flex_direction,
    flex_wrap,
    flex_grow,
    flex_shrink,
    flex_basis,
    justify_content,
    align_items,
    align_self,
    align_content,
    row_gap,
    column_gap,
    grid_template_columns,
    grid_column_start,
    grid_column_end,
    // SVG.
    fill,
    fill_opacity,
    fill_rule,
    stroke,
    stroke_opacity,
    stroke_width,
    shape_rendering,
    // Shorthands.
    background,
    font,
    text_decoration,
    list_style,
    margin,
    padding,
    border,
    border_width,
    border_style,
    border_color,
    border_top,
    border_right,
    border_bottom,
    border_left,
    border_radius,
    overflow,
    flex,
    flex_flow,
    gap,
    grid_gap,
    grid_column,
    inset,
    // Logical properties, mapped assuming horizontal left-to-right text.
    margin_block,
    margin_inline,
    padding_block,
    padding_inline,
    margin_block_start,
    margin_block_end,
    margin_inline_start,
    margin_inline_end,
    padding_block_start,
    padding_block_end,
    padding_inline_start,
    padding_inline_end,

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
            .color, .font_size, .font_weight, .font_style, .font_family, .line_height, .text_align, .text_transform, .text_indent, .white_space, .letter_spacing, .visibility, .list_style_type, .fill, .fill_opacity, .fill_rule, .stroke, .stroke_opacity, .stroke_width, .shape_rendering => true,
            else => false,
        };
    }
};

pub const Display = enum { none, block, @"inline", inline_block, list_item, flex, inline_flex, grid, inline_grid };
pub const TextAlign = enum { left, right, center };
pub const TextTransform = enum { none, uppercase, lowercase, capitalize };
pub const VerticalAlign = enum { baseline, sub, super, top, middle, bottom };
pub const BorderStyle = enum { none, solid, dashed, dotted, double };
pub const ListStyle = enum { none, disc, circle, square, decimal, lower_alpha, upper_alpha, lower_roman, upper_roman };

pub const Float = enum { none, left, right };
pub const Clear = enum { none, left, right, both };
pub const Position = enum { static, relative, absolute, fixed, sticky };
pub const ObjectFit = enum { fill, contain, cover, none, scale_down };
pub const FlexDirection = enum {
    row,
    row_reverse,
    column,
    column_reverse,

    pub fn isRow(d: FlexDirection) bool {
        return d == .row or d == .row_reverse;
    }
};
pub const FlexWrap = enum { nowrap, wrap, wrap_reverse };
/// Placement along an axis. `normal` means `start` or `stretch`, depending on
/// the property.
pub const Align = enum { auto, normal, start, end, center, stretch, baseline, space_between, space_around, space_evenly };

/// The color of an SVG shape.
pub const Paint = union(enum) { none, current, color: Color };

/// Null dimensions are `auto`.
pub const BackgroundSize = union(enum) { contain, cover, size: [2]Length };

pub const Track = union(enum) { auto, fraction: f32, length: Length };

/// Where a grid item sits: a 1-based line, or a number of tracks to span.
pub const GridLine = union(enum) { auto, line: i16, span: u16 };

pub const WhiteSpace = enum {
    normal,
    nowrap,
    pre,
    pre_wrap,
    pre_line,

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
        // Whole pixels, but never rounded away.
        return if (b.style == .none or b.width <= 0) 0 else @max(1, @floor(b.width));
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
    /// `.auto` stands for `none`.
    max_height: Length = .auto,
    margin: [4]Length = @splat(.zero),
    padding: [4]Length = @splat(.zero),
    border: [4]Border = @splat(.{}),
    /// Clockwise from the top left.
    radius: [4]Length = @splat(.zero),
    /// Address of the image as written.
    background_image: ?[]const u8 = null,
    background_size: BackgroundSize = .{ .size = .{ .auto, .auto } },
    background_repeat: [2]bool = .{ true, true },
    background_position: [2]Length = .{ .zero, .zero },
    /// Whether content that overflows is cut off.
    clip: bool = false,
    float: Float = .none,
    clear: Clear = .none,
    position: Position = .static,
    inset: [4]Length = @splat(.auto),
    object_fit: ObjectFit = .fill,
    invert: bool = false,
    /// Text of a pseudo-element, which exists only if this is set.
    content: ?[]const u8 = null,
    flex_direction: FlexDirection = .row,
    flex_wrap: FlexWrap = .nowrap,
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    flex_basis: Length = .auto,
    justify_content: Align = .normal,
    align_items: Align = .normal,
    align_self: Align = .auto,
    align_content: Align = .normal,
    gap: [2]Length = .{ .zero, .zero },
    grid_columns: []const Track = &.{},
    grid_column: [2]GridLine = .{ .auto, .auto },
    fill: Paint = .{ .color = .black },
    fill_opacity: f32 = 1,
    fill_evenodd: bool = false,
    stroke: Paint = .none,
    stroke_opacity: f32 = 1,
    stroke_width: f32 = 1,
    crisp_edges: bool = false,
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
            .fill = parent.fill,
            .fill_opacity = parent.fill_opacity,
            .fill_evenodd = parent.fill_evenodd,
            .stroke = parent.stroke,
            .stroke_opacity = parent.stroke_opacity,
            .stroke_width = parent.stroke_width,
            .crisp_edges = parent.crisp_edges,
        };
    }

    pub fn anyRadius(s: *const Style) bool {
        for (s.radius) |r| if (r.resolve(1) > 0) return true;
        return false;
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

/// The styles of one element.
pub const Computed = struct {
    style: *const Style,
    /// Set when the pseudo-element is to be generated.
    before: ?*const Style = null,
    after: ?*const Style = null,
};

pub const StyleMap = std.AutoHashMapUnmanaged(*const Node, Computed);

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
    /// Which part of an element is being styled.
    pseudo: selector.PseudoElement = .none,
    has_pseudo_elements: bool = false,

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
                if (s.pseudo_element == .other) continue;
                if (s.pseudo_element != .none) c.has_pseudo_elements = true;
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
        const e = node.element().?;
        const style = try c.compute(node, .none, parent, is_root);
        if (is_root) {
            c.root_font_size = style.font_size;
            if (style.display != .none) style.display = .block;
        }
        var computed: Computed = .{ .style = style };
        if (c.has_pseudo_elements and !e.tag.isVoid()) {
            inline for (.{ "before", "after" }) |which| {
                const s = try c.compute(node, @field(selector.PseudoElement, which), style, false);
                if (s.content != null and s.display != .none) @field(computed, which) = s;
            }
        }
        try c.styles.put(c.arena, node, computed);

        var child = node.first_child;
        while (child) |n| : (child = n.next) if (n.data == .element) try c.element(n, style, false);
    }

    fn compute(c: *Cascade, node: *Node, pseudo: selector.PseudoElement, parent: *const Style, is_root: bool) Allocator.Error!*Style {
        c.matched.clearRetainingCapacity();
        c.pseudo = pseudo;
        const e = node.element().?;
        if (node.attr("id")) |id| try c.collect(c.by_id.get(id), node);
        if (node.attr("class")) |class| {
            var it = std.mem.tokenizeAny(u8, class, " \t\r\n\x0c");
            while (it.next()) |name| try c.collect(c.by_class.get(name), node);
        }
        try c.collect(c.by_type.get(e.name), node);
        try c.collect(c.universal, node);
        if (pseudo == .none) try c.addDeclarations(try presentationalHints(c.arena, node), .hint, .{}, 0);
        if (pseudo == .none) if (node.attr("style")) |text| {
            try c.addDeclarations(try parser.parseDeclarations(c.arena, text), .inline_style, .{}, 0);
        };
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
            .arena = c.arena,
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
                try ctx.apply(d.property, parser.trim(value));
            }
            ctx.units.em = style.font_size;
        }
        blockify(style, parent);
        return style;
    }

    fn collect(c: *Cascade, list: ?std.ArrayList(Candidate), node: *const Node) Allocator.Error!void {
        for ((list orelse return).items) |*candidate| {
            if (candidate.selector.pseudo_element != c.pseudo or !selector.matches(candidate.selector, node)) continue;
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
    arena: Allocator,
    style: *Style,
    parent: *const Style,
    units: values.Units,
    /// While set, only the font size may be written.
    font_pass: bool = false,

    fn apply(a: *Applier, property: Property, value: []const u8) Allocator.Error!void {
        const eql = std.ascii.eqlIgnoreCase;
        switch (property) {
            .custom => {},
            .margin => try a.sides(.{ .margin_top, .margin_right, .margin_bottom, .margin_left }, value),
            .padding => try a.sides(.{ .padding_top, .padding_right, .padding_bottom, .padding_left }, value),
            .border_width => try a.sides(.{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width }, value),
            .border_style => try a.sides(.{ .border_top_style, .border_right_style, .border_bottom_style, .border_left_style }, value),
            .border_color => try a.sides(.{ .border_top_color, .border_right_color, .border_bottom_color, .border_left_color }, value),
            .margin_block => try a.pair(.margin_top, .margin_bottom, value),
            .margin_inline => try a.pair(.margin_left, .margin_right, value),
            .padding_block => try a.pair(.padding_top, .padding_bottom, value),
            .padding_inline => try a.pair(.padding_left, .padding_right, value),
            .margin_block_start => try a.apply(.margin_top, value),
            .margin_block_end => try a.apply(.margin_bottom, value),
            .margin_inline_start => try a.apply(.margin_left, value),
            .margin_inline_end => try a.apply(.margin_right, value),
            .padding_block_start => try a.apply(.padding_top, value),
            .padding_block_end => try a.apply(.padding_bottom, value),
            .padding_inline_start => try a.apply(.padding_left, value),
            .padding_inline_end => try a.apply(.padding_right, value),
            .border => for ([_]Side{ .top, .right, .bottom, .left }) |side| a.border(side, value),
            .border_top => a.border(.top, value),
            .border_right => a.border(.right, value),
            .border_bottom => a.border(.bottom, value),
            .border_left => a.border(.left, value),
            .background => try a.background(value),
            .font => try a.font(value),
            .list_style => {
                if (a.wide(.list_style_type, value)) return;
                var it: parser.ValueIterator = .{ .text = value };
                while (it.next()) |part| if (parseListStyle(part)) |v| {
                    a.style.list_style = v;
                };
            },
            .border_radius => {
                // The vertical radii after a slash are taken to be the same.
                const slash = std.mem.findScalar(u8, value, '/') orelse value.len;
                try a.sides(.{ .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius }, parser.trim(value[0..slash]));
            },
            .inset => try a.sides(.{ .top, .right, .bottom, .left }, value),
            .overflow => try a.pair(.overflow_x, .overflow_y, value),
            .gap, .grid_gap => try a.pair(.row_gap, .column_gap, value),
            .grid_column => {
                const slash = std.mem.findScalar(u8, value, '/');
                try a.apply(.grid_column_start, parser.trim(value[0 .. slash orelse value.len]));
                try a.apply(.grid_column_end, if (slash) |at| parser.trim(value[at + 1 ..]) else "auto");
            },
            .flex_flow => {
                if (values.isWideKeyword(value)) return a.pair(.flex_direction, .flex_wrap, value);
                var it: parser.ValueIterator = .{ .text = value };
                while (it.next()) |part| {
                    if (keyword(FlexDirection, part)) |d| a.style.flex_direction = d;
                    if (keyword(FlexWrap, part)) |w| a.style.flex_wrap = w;
                }
            },
            .flex => try a.flex(value),
            .text_decoration => try a.apply(.text_decoration_line, value),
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

    fn sides(a: *Applier, properties: [4]Property, value: []const u8) Allocator.Error!void {
        var it: parser.ValueIterator = .{ .text = value };
        const top = it.next() orelse return;
        const right = it.next() orelse top;
        const bottom = it.next() orelse top;
        const left = it.next() orelse right;
        if (it.next() != null) return;
        for (properties, [_][]const u8{ top, right, bottom, left }) |p, v| try a.apply(p, v);
    }

    fn pair(a: *Applier, first: Property, second: Property, value: []const u8) Allocator.Error!void {
        var it: parser.ValueIterator = .{ .text = value };
        const start = it.next() orelse return;
        try a.apply(first, start);
        try a.apply(second, it.next() orelse start);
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

    fn background(a: *Applier, value: []const u8) Allocator.Error!void {
        if (a.font_pass) return;
        if (values.isWideKeyword(value)) {
            for ([_]Property{ .background_color, .background_image, .background_size, .background_repeat, .background_position }) |p| try a.apply(p, value);
            return;
        }

        // The colour lives in the last layer.
        var start: usize = 0;
        while (true) {
            const end = parser.scanTo(value, start, ",");
            if (end >= value.len) break;
            start = end + 1;
        }
        const initial: Style = .{};
        for ([_]Property{ .background_image, .background_size, .background_repeat, .background_position }) |p| copy(a.style, &initial, p);
        var result: Color = .transparent;
        var position: std.ArrayList(u8) = .empty;
        var size: std.ArrayList(u8) = .empty;
        var after_slash = false;

        var it: parser.ValueIterator = .{ .text = value[start..] };
        while (it.next()) |part| {
            if (std.ascii.eqlIgnoreCase(part, "currentcolor")) result = a.style.color;
            if (color_mod.parse(part)) |c| result = c;
            if (parseUrl(part)) |url| a.style.background_image = url;
            if (std.ascii.findIgnoreCase(part, "repeat") != null) try a.longhand(.background_repeat, part);
            // `position / size`, with or without spaces around the slash.
            if (part[0] == '(' or std.mem.findScalar(u8, part, '(') != null) continue;
            var words = std.mem.splitScalar(u8, part, '/');
            var first = true;
            while (words.next()) |word| {
                if (!first) after_slash = true;
                first = false;
                if (!isPositionWord(word, a.units)) continue;
                const list = if (after_slash) &size else &position;
                try list.print(a.arena, "{s} ", .{word});
            }
        }
        a.style.background = result;
        if (position.items.len > 0) try a.longhand(.background_position, parser.trim(position.items));
        if (size.items.len > 0) try a.longhand(.background_size, parser.trim(size.items));
    }

    /// `none | auto | <grow> <shrink>? <basis>?`
    fn flex(a: *Applier, value: []const u8) Allocator.Error!void {
        if (a.font_pass) return;
        if (values.isWideKeyword(value)) {
            for ([_]Property{ .flex_grow, .flex_shrink, .flex_basis }) |p| try a.apply(p, value);
            return;
        }
        var numbers: [2]f32 = .{ 1, 1 };
        var count: usize = 0;
        // Leaving the basis out makes it zero.
        var basis: Length = .zero;
        if (std.ascii.eqlIgnoreCase(value, "none")) {
            numbers = .{ 0, 0 };
            basis = .auto;
        } else {
            var it: parser.ValueIterator = .{ .text = value };
            while (it.next()) |part| {
                if (std.fmt.parseFloat(f32, part)) |n| {
                    if (count == 2 or !(n >= 0 and n < 1e6)) return;
                    numbers[count] = n;
                    count += 1;
                } else |_| basis = parseSize(part, a.units) orelse return;
            }
        }
        a.style.flex_grow = numbers[0];
        a.style.flex_shrink = numbers[1];
        a.style.flex_basis = basis;
    }

    /// `[style || variant || weight || stretch]? size[/line-height]? family`
    fn font(a: *Applier, value: []const u8) Allocator.Error!void {
        if (values.isWideKeyword(value)) {
            for ([_]Property{ .font_size, .font_weight, .font_style, .font_family, .line_height }) |p| try a.apply(p, value);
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
            try a.apply(.line_height, if (slash < part.len) part[slash + 1 ..] else "normal");
            try a.apply(.font_weight, weight);
            try a.apply(.font_style, slant);
            a.style.font_family = family;
            return;
        }
    }

    fn longhand(a: *Applier, property: Property, value: []const u8) Allocator.Error!void {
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
            .max_height => s.max_height = parseSize(value, a.units) orelse return,
            .background_image => {
                const end = parser.scanTo(value, 0, ",");
                s.background_image = if (std.ascii.eqlIgnoreCase(value, "none")) null else parseUrl(parser.trim(value[0..end])) orelse return;
            },
            .background_size => {
                if (std.ascii.eqlIgnoreCase(value, "contain")) {
                    s.background_size = .contain;
                } else if (std.ascii.eqlIgnoreCase(value, "cover")) {
                    s.background_size = .cover;
                } else {
                    var it: parser.ValueIterator = .{ .text = value };
                    const w = parseSize(it.next() orelse return, a.units) orelse return;
                    const h = if (it.next()) |v| parseSize(v, a.units) orelse return else .auto;
                    s.background_size = .{ .size = .{ w, h } };
                }
            },
            .background_repeat => {
                const Keyword = enum { repeat, no_repeat, repeat_x, repeat_y, space, round };
                var it: parser.ValueIterator = .{ .text = value };
                const first = keyword(Keyword, it.next() orelse return) orelse return;
                const second = if (it.next()) |v| keyword(Keyword, v) orelse return else first;
                s.background_repeat = .{ first != .no_repeat and first != .repeat_y, second != .no_repeat and second != .repeat_x };
            },
            .background_position => {
                var it: parser.ValueIterator = .{ .text = value };
                var words: [2][]const u8 = .{ it.next() orelse return, "center" };
                if (it.next()) |v| words[1] = v;
                const vertical = std.ascii.eqlIgnoreCase(words[0], "top") or std.ascii.eqlIgnoreCase(words[0], "bottom");
                if (vertical or std.ascii.eqlIgnoreCase(words[1], "left") or std.ascii.eqlIgnoreCase(words[1], "right")) {
                    std.mem.swap([]const u8, &words[0], &words[1]);
                }
                const x = parsePosition(words[0], a.units) orelse return;
                s.background_position = .{ x, parsePosition(words[1], a.units) orelse return };
            },
            .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => {
                const i = @backingInt(property) - @backingInt(Property.border_top_left_radius);
                var it: parser.ValueIterator = .{ .text = value };
                s.radius[i] = values.parseLength(it.next() orelse return, a.units) orelse return;
            },
            .overflow_x, .overflow_y => {
                const Keyword = enum { visible, hidden, scroll, auto, clip, overlay };
                const k = keyword(Keyword, value) orelse return;
                // Clipping one axis turns `visible` on the other into `auto`.
                if (k != .visible) s.clip = true else if (property == .overflow_x) s.clip = false;
            },
            .float => {
                const Keyword = enum { none, left, right, inline_start, inline_end };
                s.float = switch (keyword(Keyword, value) orelse return) {
                    .none => .none,
                    .left, .inline_start => .left,
                    .right, .inline_end => .right,
                };
            },
            .clear => s.clear = keyword(Clear, value) orelse return,
            .position => s.position = keyword(Position, value) orelse return,
            .top, .right, .bottom, .left => {
                const i = @backingInt(property) - @backingInt(Property.top);
                s.inset[i] = if (std.ascii.eqlIgnoreCase(value, "auto")) .auto else values.parseLength(value, a.units) orelse return;
            },
            .object_fit => s.object_fit = keyword(ObjectFit, value) orelse return,
            .filter => s.invert = parseInvert(value),
            .content => s.content = if (std.ascii.eqlIgnoreCase(value, "none") or std.ascii.eqlIgnoreCase(value, "normal")) null else (try parseContent(a.arena, value)) orelse return,
            .flex_direction => s.flex_direction = keyword(FlexDirection, value) orelse return,
            .flex_wrap => s.flex_wrap = keyword(FlexWrap, value) orelse return,
            .flex_grow => s.flex_grow = parseFactor(value) orelse return,
            .flex_shrink => s.flex_shrink = parseFactor(value) orelse return,
            .flex_basis => s.flex_basis = parseSize(value, a.units) orelse return,
            .justify_content => s.justify_content = parseAlign(value) orelse return,
            .align_items => s.align_items = parseAlign(value) orelse return,
            .align_self => s.align_self = parseAlign(value) orelse return,
            .align_content => s.align_content = parseAlign(value) orelse return,
            .row_gap, .column_gap => {
                const v: Length = if (std.ascii.eqlIgnoreCase(value, "normal")) .zero else values.parseLength(value, a.units) orelse return;
                s.gap[if (property == .row_gap) 0 else 1] = v;
            },
            .grid_template_columns => s.grid_columns = if (std.ascii.eqlIgnoreCase(value, "none")) &.{} else (try parseTracks(a.arena, value, a.units)) orelse return,
            .grid_column_start => s.grid_column[0] = parseGridLine(value) orelse return,
            .grid_column_end => s.grid_column[1] = parseGridLine(value) orelse return,
            .fill => s.fill = parsePaint(value) orelse return,
            .stroke => s.stroke = parsePaint(value) orelse return,
            .fill_opacity => s.fill_opacity = parseOpacity(value) orelse return,
            .stroke_opacity => s.stroke_opacity = parseOpacity(value) orelse return,
            .fill_rule => s.fill_evenodd = std.ascii.eqlIgnoreCase(value, "evenodd"),
            // Lengths in SVG may leave out the unit.
            .stroke_width => s.stroke_width = std.fmt.parseFloat(f32, value) catch plainPx(value, a.units) orelse return,
            .shape_rendering => s.crisp_edges = std.ascii.eqlIgnoreCase(value, "crispedges") or std.ascii.eqlIgnoreCase(value, "optimizespeed"),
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
        .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => {
            const i = @backingInt(property) - @backingInt(Property.border_top_left_radius);
            dst.radius[i] = src.radius[i];
        },
        .top, .right, .bottom, .left => {
            const i = @backingInt(property) - @backingInt(Property.top);
            dst.inset[i] = src.inset[i];
        },
        .overflow_x, .overflow_y => dst.clip = src.clip,
        .filter => dst.invert = src.invert,
        .row_gap => dst.gap[0] = src.gap[0],
        .column_gap => dst.gap[1] = src.gap[1],
        .grid_template_columns => dst.grid_columns = src.grid_columns,
        .grid_column_start => dst.grid_column[0] = src.grid_column[0],
        .grid_column_end => dst.grid_column[1] = src.grid_column[1],
        .fill_rule => dst.fill_evenodd = src.fill_evenodd,
        .shape_rendering => dst.crisp_edges = src.crisp_edges,
        inline .max_height, .background_image, .background_size, .background_repeat, .background_position, .float, .clear, .position, .object_fit, .content, .flex_direction, .flex_wrap, .flex_grow, .flex_shrink, .flex_basis, .justify_content, .align_items, .align_self, .align_content, .fill, .fill_opacity, .stroke, .stroke_opacity, .stroke_width => |p| @field(dst, @tagName(p)) = @field(src, @tagName(p)),
        else => {},
    }
}

/// Children of flex and grid containers, floats and absolutely positioned
/// boxes are always block-level.
fn blockify(style: *Style, parent: *const Style) void {
    const in_flex = switch (parent.display) {
        .flex, .inline_flex, .grid, .inline_grid => true,
        else => false,
    };
    if (in_flex) style.float = .none;
    if (!in_flex and style.float == .none and style.position != .absolute and style.position != .fixed) return;
    style.display = switch (style.display) {
        .@"inline", .inline_block => .block,
        .inline_flex => .flex,
        .inline_grid => .grid,
        else => |d| d,
    };
}

// --- Value parsing ---

/// The address inside `url(...)`.
fn parseUrl(value: []const u8) ?[]const u8 {
    if (value.len < 5 or !std.ascii.startsWithIgnoreCase(value, "url(") or value[value.len - 1] != ')') return null;
    const inner = parser.trim(value[4 .. value.len - 1]);
    if (inner.len >= 2 and (inner[0] == '"' or inner[0] == '\'') and inner[inner.len - 1] == inner[0]) return inner[1 .. inner.len - 1];
    return inner;
}

fn isPositionWord(word: []const u8, units: values.Units) bool {
    for ([_][]const u8{ "auto", "contain", "cover" }) |k| if (std.ascii.eqlIgnoreCase(word, k)) return true;
    return parsePosition(word, units) != null;
}

fn parsePosition(word: []const u8, units: values.Units) ?Length {
    const Keyword = enum { left, top, center, right, bottom };
    const percent: f32 = switch (keyword(Keyword, word) orelse return values.parseLength(word, units)) {
        .left, .top => 0,
        .center => 50,
        .right, .bottom => 100,
    };
    return .{ .value = .{ .percent = percent } };
}

/// Only `invert()` by the full amount is supported.
fn parseInvert(value: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(value, "invert(")) return false;
    const amount = parser.trim(std.mem.trimEnd(u8, value["invert(".len..], ")"));
    return amount.len == 0 or std.mem.eql(u8, amount, "1") or std.mem.eql(u8, amount, "100%");
}

/// Joins the strings of a `content` value. Null if it has none, as with
/// counters and images.
fn parseContent(arena: Allocator, value: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it: parser.ValueIterator = .{ .text = value };
    var any = false;
    while (it.next()) |part| {
        if (part.len < 2 or (part[0] != '"' and part[0] != '\'')) continue;
        any = true;
        const text = part[1 .. part.len - 1];
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] != '\\') {
                try out.append(arena, text[i]);
                i += 1;
                continue;
            }
            i += 1;
            const start = i;
            while (i < text.len and i - start < 6 and std.ascii.isHex(text[i])) i += 1;
            if (i > start) {
                const cp = std.fmt.parseInt(u21, text[start..i], 16) catch 0xFFFD;
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch continue;
                try out.appendSlice(arena, buf[0..len]);
                if (i < text.len and text[i] == ' ') i += 1;
            } else if (i < text.len) {
                if (text[i] != '\n') try out.append(arena, text[i]);
                i += 1;
            }
        }
    }
    return if (any) out.items else null;
}

fn parseFactor(value: []const u8) ?f32 {
    const n = std.fmt.parseFloat(f32, value) catch return null;
    return if (n >= 0 and n < 1e6) n else null;
}

fn parseOpacity(value: []const u8) ?f32 {
    const percent = std.mem.endsWith(u8, value, "%");
    const n = std.fmt.parseFloat(f32, if (percent) value[0 .. value.len - 1] else value) catch return null;
    if (std.math.isNan(n)) return null;
    return std.math.clamp(if (percent) n / 100 else n, 0, 1);
}

fn parsePaint(value: []const u8) ?Paint {
    if (std.ascii.eqlIgnoreCase(value, "none")) return .none;
    if (std.ascii.eqlIgnoreCase(value, "currentcolor")) return .current;
    return .{ .color = color_mod.parse(value) orelse return null };
}

fn parseAlign(value: []const u8) ?Align {
    const Keyword = enum { flex_start, flex_end, left, right, self_start, self_end };
    if (keyword(Keyword, value)) |k| return switch (k) {
        .flex_start, .left, .self_start => .start,
        .flex_end, .right, .self_end => .end,
    };
    return keyword(Align, value);
}

fn parseGridLine(value: []const u8) ?GridLine {
    if (std.ascii.eqlIgnoreCase(value, "auto")) return .auto;
    if (std.ascii.startsWithIgnoreCase(value, "span ")) {
        const n = std.fmt.parseInt(u16, parser.trim(value[5..]), 10) catch return null;
        return .{ .span = std.math.clamp(n, 1, max_tracks) };
    }
    const n = std.fmt.parseInt(i16, value, 10) catch return null;
    return if (n == 0) null else .{ .line = std.math.clamp(n, -max_tracks, max_tracks) };
}

/// Upper bound on the columns of a grid.
pub const max_tracks = 100;

fn parseTracks(arena: Allocator, value: []const u8, units: values.Units) Allocator.Error!?[]const Track {
    var out: std.ArrayList(Track) = .empty;
    var it: parser.ValueIterator = .{ .text = value };
    while (it.next()) |part| {
        if (part[0] == '[') continue; // Line names.
        if (std.ascii.startsWithIgnoreCase(part, "repeat(") and part[part.len - 1] == ')') {
            const inner = part["repeat(".len .. part.len - 1];
            const comma = std.mem.findScalar(u8, inner, ',') orelse return null;
            // `auto-fill` depends on the container's size and is not supported.
            const n = std.fmt.parseInt(u16, parser.trim(inner[0..comma]), 10) catch return null;
            const tracks = (try parseTracks(arena, parser.trim(inner[comma + 1 ..]), units)) orelse return null;
            for (0..@min(n, max_tracks)) |_| try out.appendSlice(arena, tracks);
        } else try out.append(arena, parseTrack(part, units) orelse return null);
        if (out.items.len > max_tracks) return null;
    }
    return out.items;
}

fn parseTrack(value: []const u8, units: values.Units) ?Track {
    if (std.ascii.startsWithIgnoreCase(value, "minmax(") and value[value.len - 1] == ')') {
        // The upper limit decides in the common cases.
        const comma = parser.scanTo(value, "minmax(".len, ",");
        if (comma >= value.len) return null;
        return parseTrack(parser.trim(value[comma + 1 .. value.len - 1]), units);
    }
    const Keyword = enum { auto, min_content, max_content };
    if (keyword(Keyword, value) != null) return .auto;
    if (std.ascii.endsWithIgnoreCase(value, "fr")) return .{ .fraction = parseFactor(value[0 .. value.len - 2]) orelse return null };
    return .{ .length = values.parseLength(value, units) orelse return null };
}

/// Matches an enum whose field names are the CSS keywords with '_' for '-'.
fn keyword(comptime T: type, value: []const u8) ?T {
    var buf: [24]u8 = undefined;
    if (value.len > buf.len) return null;
    for (value, 0..) |c, i| buf[i] = if (c == '-') '_' else std.ascii.toLower(c);
    return std.meta.stringToEnum(T, buf[0..value.len]);
}

fn parseDisplay(value: []const u8) ?Display {
    const Keyword = enum {
        none,
        block,
        @"inline",
        inline_block,
        list_item,
        flow_root,
        contents,
        flex,
        inline_flex,
        grid,
        inline_grid,
        table,
        inline_table,
        table_row,
        table_cell,
        table_row_group,
        table_header_group,
        table_footer_group,
        table_caption,
        table_column,
        table_column_group,
    };
    return switch (keyword(Keyword, value) orelse return null) {
        .none, .table_column, .table_column_group => .none,
        .@"inline", .contents => .@"inline",
        .inline_block, .inline_table => .inline_block,
        .flex => .flex,
        .inline_flex => .inline_flex,
        .grid => .grid,
        .inline_grid => .inline_grid,
        .list_item => .list_item,
        // Tables are laid out as plain blocks for now.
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
        if (svgProperty(e, a.name)) |property| {
            try out.append(arena, .{ .property = property, .value = parser.trim(a.value) });
            continue;
        }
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
                .table, .td, .th, .hr, .img => .width,
                else => continue,
            },
            .size => if (e.tag == .font) .font_size else continue,
            .face => if (e.tag == .font) .font_family else continue,
            .nowrap => .white_space,
            .height => if (e.tag == .img) .height else continue,
            .hspace => continue,
        };
        const raw = parser.trim(a.value);
        const value: []const u8 = switch (name) {
            .size => legacyFontSize(raw) orelse continue,
            .nowrap => "nowrap",
            .width, .height => if (std.mem.endsWith(u8, raw, "%")) raw else try std.fmt.allocPrint(arena, "{s}px", .{raw}),
            // "bgcolor=ff6600" is accepted without the '#'.
            .bgcolor, .color, .text => if (color_mod.parse(raw) == null) try std.fmt.allocPrint(arena, "#{s}", .{raw}) else raw,
            else => raw,
        };
        if (value.len > 0) try out.append(arena, .{ .property = property, .value = value });
    }
    return out.items;
}

/// SVG elements take many properties as attributes.
fn svgProperty(e: *const dom.Element, name: []const u8) ?Property {
    if (e.tag != .unknown and e.tag != .svg) return null;
    const property = Property.fromName(name) orelse return null;
    return switch (property) {
        .fill, .fill_opacity, .fill_rule, .stroke, .stroke_opacity, .stroke_width, .shape_rendering, .color, .display, .visibility => property,
        else => null,
    };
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
        return page.styles.get(page.doc.findFragment(id).?).?.style;
    }
};

test "cascade order, inheritance and units" {
    const page = try TestPage.init("<div id=d class=c style='width:50%'><p id=p><a id=a href=x>x</a><b id=b>",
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
    const page = try TestPage.init("<div id=d style='color:red; --x: 3px'><p id=p style='color:red !important'>",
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
