const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = @import("../Arena.zig");
const dom = @import("../dom.zig");
const Node = dom.Node;
const parser = @import("parser.zig");
const selector = @import("selector.zig");
const color_mod = @import("color.zig");
const values = @import("values.zig");
const directions = @import("directions.zig");
const font_features = @import("font_features.zig");
const media = @import("media.zig");
const multicol = @import("multicol.zig");
const Image = @import("../Image.zig");

pub const Color = color_mod.Color;
pub const Length = values.Length;

pub const Property = enum {
    custom,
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
    text_decoration_color,
    text_decoration_thickness,
    text_decoration_skip_ink,
    text_underline_offset,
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
    fill,
    fill_opacity,
    fill_rule,
    stroke,
    stroke_opacity,
    stroke_width,
    shape_rendering,
    stop_color,
    stop_opacity,
    mask,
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
    margin_block,
    border_inline,
    border_block,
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
    opacity,
    z_index,
    transform,
    transform_origin,
    text_overflow,
    cursor,
    pointer_events,
    order,
    box_shadow,
    outline_width,
    outline_style,
    outline_color,
    outline_offset,
    outline,
    grid_template_rows,
    grid_row_start,
    grid_row_end,
    grid_row,
    grid_area,
    grid_template_areas,
    grid_auto_flow,
    grid_auto_rows,
    place_items,
    place_self,
    justify_items,
    justify_self,
    line_clamp,
    place_content,
    inset_block,
    inset_inline,
    border_collapse,
    border_spacing,
    overflow_wrap,
    word_break,
    aspect_ratio,
    text_anchor,
    dominant_baseline,
    stroke_dasharray,
    appearance,
    direction,
    user_select,
    translate,
    table_layout,
    container,
    container_type,
    container_name,
    font_synthesis,
    font_synthesis_weight,
    font_synthesis_style,
    font_variant,
    font_variant_ligatures,
    font_variant_caps,
    font_variant_numeric,
    font_variant_east_asian,
    font_variant_position,
    font_kerning,
    font_feature_settings,
    text_rendering,
    language,
    unicode_bidi,
    inset_inline_start,
    inset_inline_end,
    border_start_start_radius,
    border_start_end_radius,
    border_end_end_radius,
    border_end_start_radius,
    border_inline_start,
    border_inline_end,
    border_inline_start_width,
    border_inline_end_width,
    border_inline_start_style,
    border_inline_end_style,
    border_inline_start_color,
    border_inline_end_color,
    columns,
    column_count,
    column_width,
    column_fill,
    column_span,
    column_rule,
    column_rule_width,
    column_rule_style,
    column_rule_color,
    break_before,
    break_after,
    break_inside,
    page_break_before,
    page_break_after,
    page_break_inside,
    column_break_before,
    column_break_after,
    column_break_inside,
    orphans,
    widows,

    const aliases: std.StaticStringMap(Property) = .initComptime(.{
        .{ "inline_size", .width },                         .{ "block_size", .height },
        .{ "min_inline_size", .min_width },                 .{ "min_block_size", .min_height },
        .{ "max_inline_size", .max_width },                 .{ "max_block_size", .max_height },
        .{ "inset_block_start", .top },                     .{ "inset_block_end", .bottom },
        .{ "border_block_start", .border_top },             .{ "border_block_end", .border_bottom },
        .{ "border_block_start_width", .border_top_width }, .{ "border_block_end_width", .border_bottom_width },
        .{ "border_block_start_style", .border_top_style }, .{ "border_block_end_style", .border_bottom_style },
        .{ "border_block_start_color", .border_top_color }, .{ "border_block_end_color", .border_bottom_color },
        .{ "word_wrap", .overflow_wrap },                   .{ "grid_column_gap", .column_gap },
        .{ "grid_row_gap", .row_gap },
    });

    pub fn fromName(name: []const u8) ?Property {
        var buf: [32]u8 = undefined;
        const prefix = "-webkit-";
        const plain = if (std.mem.startsWith(u8, name, prefix)) name[prefix.len..] else name;
        if (plain.len > buf.len) return null;
        for (plain, 0..) |c, i| {
            if (c == '_') return null;
            buf[i] = if (c == '-') '_' else std.ascii.toLower(c);
        }
        const key = buf[0..plain.len];
        const p = std.meta.stringToEnum(Property, key) orelse return aliases.get(key);
        return switch (p) {
            .custom, .language => null,
            .column_break_before, .column_break_after, .column_break_inside => if (plain.len < name.len) p else null,
            else => p,
        };
    }

    pub fn physical(p: Property, is_rtl: bool) Property {
        return switch (p) {
            .margin_inline_start => if (is_rtl) .margin_right else .margin_left,
            .margin_inline_end => if (is_rtl) .margin_left else .margin_right,
            .padding_inline_start => if (is_rtl) .padding_right else .padding_left,
            .padding_inline_end => if (is_rtl) .padding_left else .padding_right,
            .inset_inline_start => if (is_rtl) .right else .left,
            .inset_inline_end => if (is_rtl) .left else .right,
            .border_start_start_radius => if (is_rtl) .border_top_right_radius else .border_top_left_radius,
            .border_start_end_radius => if (is_rtl) .border_top_left_radius else .border_top_right_radius,
            .border_end_end_radius => if (is_rtl) .border_bottom_left_radius else .border_bottom_right_radius,
            .border_end_start_radius => if (is_rtl) .border_bottom_right_radius else .border_bottom_left_radius,
            .border_inline_start => if (is_rtl) .border_right else .border_left,
            .border_inline_end => if (is_rtl) .border_left else .border_right,
            .border_inline_start_width => if (is_rtl) .border_right_width else .border_left_width,
            .border_inline_end_width => if (is_rtl) .border_left_width else .border_right_width,
            .border_inline_start_style => if (is_rtl) .border_right_style else .border_left_style,
            .border_inline_end_style => if (is_rtl) .border_left_style else .border_right_style,
            .border_inline_start_color => if (is_rtl) .border_right_color else .border_left_color,
            .border_inline_end_color => if (is_rtl) .border_left_color else .border_right_color,
            else => p,
        };
    }

    pub fn inherited(p: Property) bool {
        return switch (p) {
            .color, .font_size, .font_weight, .font_style, .font_family, .line_height, .text_align, .text_transform, .text_indent, .white_space, .text_underline_offset, .text_decoration_skip_ink, .letter_spacing, .visibility, .list_style_type, .fill, .fill_opacity, .fill_rule, .stroke, .stroke_opacity, .stroke_width, .shape_rendering, .cursor, .pointer_events, .border_collapse, .border_spacing, .overflow_wrap, .word_break, .text_anchor, .dominant_baseline, .stroke_dasharray, .direction, .user_select, .font_synthesis, .font_synthesis_weight, .font_synthesis_style, .font_variant, .font_variant_ligatures, .font_variant_caps, .font_variant_numeric, .font_variant_east_asian, .font_variant_position, .font_kerning, .font_feature_settings, .text_rendering, .language, .orphans, .widows => true,
            else => false,
        };
    }
};

pub const Display = enum { none, block, @"inline", inline_block, list_item, flex, inline_flex, grid, inline_grid, contents, flow_root, table, inline_table, table_row, table_cell, table_row_group, table_header_group, table_footer_group, table_caption, table_column, table_column_group };
pub const TextAlign = enum {
    start,
    end,
    left,
    right,
    center,

    pub fn resolve(a: TextAlign, is_rtl: bool) TextAlign {
        return switch (a) {
            .start => if (is_rtl) .right else .left,
            .end => if (is_rtl) .left else .right,
            else => a,
        };
    }
};
pub const UnicodeBidi = enum { normal, embed, isolate, bidi_override, isolate_override, plaintext };
pub const TextTransform = enum { none, uppercase, lowercase, capitalize };
pub const VerticalAlign = enum { baseline, sub, super, top, middle, bottom, text_top, text_bottom };
pub const BorderStyle = enum { none, solid, dashed, dotted, double, outset };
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
pub const Align = enum { auto, normal, start, end, center, stretch, baseline, space_between, space_around, space_evenly };

pub const Paint = union(enum) { none, current, color: Color, server: struct { id: []const u8, fallback: ?Color } };

pub const BackgroundSize = union(enum) { contain, cover, size: [2]Length };

pub const Track = union(enum) {
    auto,
    fraction: Fraction,
    length: Length,
    bounded: Bounded,

    pub const Bounded = struct { least: Length, most: Length };
    pub const Fraction = struct { factor: f32, least: ?Length = null };
};

pub const GridLine = union(enum) { auto, line: i16, span: u16 };

pub const WhiteSpace = enum {
    normal,
    nowrap,
    pre,
    pre_wrap,
    pre_line,
    break_spaces,

    pub fn collapses(ws: WhiteSpace) bool {
        return ws == .normal or ws == .nowrap or ws == .pre_line;
    }
    pub fn keepsNewlines(ws: WhiteSpace) bool {
        return ws == .pre or ws == .pre_wrap or ws == .pre_line or ws == .break_spaces;
    }
    pub fn wraps(ws: WhiteSpace) bool {
        return ws != .nowrap and ws != .pre;
    }
};

pub const LineHeight = union(enum) { normal, number: f32, px: f32 };

pub const Overflow = enum { visible, hidden, scroll, auto, clip };
pub const Cursor = enum { auto, default, pointer, text, move, crosshair, not_allowed, grab, wait, help, none, col_resize, row_resize, ew_resize, ns_resize };
pub const TextAnchor = enum { start, middle, end };
pub const DominantBaseline = enum { auto, middle, central, hanging, text_before_edge, text_after_edge, alphabetic, mathematical, ideographic };
pub const AutoFlow = enum { row, column };

pub const Shadow = struct { x: f32, y: f32, blur: f32, spread: f32, color: ?Color, inset: bool };

pub const TransformOp = union(enum) { translate: [2]Length, matrix: [6]f32 };

pub const Area = struct { name: []const u8, row: u16, column: u16, row_end: u16, column_end: u16 };

pub const Side = enum(u2) { top, right, bottom, left };

pub const Border = struct {
    width: f32 = 3,
    style: BorderStyle = .none,
    color: ?Color = null,
    collapsed: bool = false,

    pub fn used(b: Border) f32 {
        if (b.collapsed) return b.width;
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
    synthesis: @import("../font/Library.zig").Synthesis = .{ .weight = true, .style = true },
    font_family: []const u8 = "serif",
    variant: font_features.Variant = .{},
    feature_settings: []const u8 = "",
    language: []const u8 = "",
    line_height: LineHeight = .normal,
    text_align: TextAlign = .start,
    is_rtl: bool = false,
    unicode_bidi: UnicodeBidi = .normal,
    underline: bool = false,
    overline: bool = false,
    line_color: ?Color = null,
    line_thickness: ?f32 = null,
    underline_offset: ?f32 = null,
    skip_ink: bool = true,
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
    max_width: Length = .auto,
    min_height: Length = .auto,
    max_height: Length = .auto,
    margin: [4]Length = @splat(.zero),
    padding: [4]Length = @splat(.zero),
    border: [4]Border = @splat(.{}),
    radius: [4]Length = @splat(.zero),
    background_image: ?[]const u8 = null,
    background_size: BackgroundSize = .{ .size = .{ .auto, .auto } },
    background_repeat: [2]bool = .{ true, true },
    background_position: [2]Length = .{ .zero, .zero },
    clip: bool = false,
    float: Float = .none,
    clear: Clear = .none,
    position: Position = .static,
    inset: [4]Length = @splat(.auto),
    object_fit: ObjectFit = .fill,
    invert: bool = false,
    content: ?[]const u8 = null,
    flex_direction: FlexDirection = .row,
    flex_wrap: FlexWrap = .nowrap,
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    flex_basis: Length = .auto,
    justify_content: Align = .normal,
    align_items: Align = .normal,
    align_self: Align = .auto,
    justify_items: Align = .normal,
    justify_self: Align = .auto,
    align_content: Align = .normal,
    gap: [2]Length = .{ .auto, .auto },
    column_count: u32 = 0,
    column_width: ?f32 = null,
    column_rule: Border = .{},
    column_fill_auto: bool = false,
    column_span_all: bool = false,
    break_before: multicol.Break = .auto,
    break_after: multicol.Break = .auto,
    break_inside: multicol.Break = .auto,
    orphans: u32 = 2,
    widows: u32 = 2,
    grid_columns: []const Track = &.{},
    grid_column: [2]GridLine = .{ .auto, .auto },
    fill: Paint = .{ .color = .black },
    fill_opacity: f32 = 1,
    fill_evenodd: bool = false,
    stroke: Paint = .none,
    stroke_opacity: f32 = 1,
    stroke_width: f32 = 1,
    crisp_edges: bool = false,
    stop_color: Paint = .{ .color = .black },
    stop_opacity: f32 = 1,
    mask: ?[]const u8 = null,
    opacity: f32 = 1,
    z_index: ?i32 = null,
    transform: []const TransformOp = &.{},
    transform_origin: [2]Length = .{ .{ .value = .{ .percent = 50 } }, .{ .value = .{ .percent = 50 } } },
    overflow: [2]Overflow = .{ .visible, .visible },
    ellipsis: bool = false,
    cursor: Cursor = .auto,
    pointer_events: bool = true,
    order: i32 = 0,
    shadows: []const Shadow = &.{},
    outline: Border = .{},
    outline_offset: f32 = 0,
    grid_rows: []const Track = &.{},
    grid_row: [2]GridLine = .{ .auto, .auto },
    grid_areas: []const Area = &.{},
    grid_area: ?[]const u8 = null,
    grid_auto_flow: AutoFlow = .row,
    grid_auto_rows: Track = .auto,
    border_collapse: bool = false,
    table_fixed: bool = false,
    is_container: bool = false,
    container_name: []const u8 = "",
    border_spacing: [2]f32 = .{ 0, 0 },
    break_words: bool = false,
    break_all: bool = false,
    aspect_ratio: ?f32 = null,
    text_anchor: TextAnchor = .start,
    dominant_baseline: DominantBaseline = .auto,
    stroke_dasharray: []const f32 = &.{},
    appearance_none: bool = false,
    raise: ?Length = null,
    selectable: bool = true,
    was_inline: bool = false,
    line_clamp: u16 = 0,
    custom: ?*const CustomProperties = null,
    fonts: ?*@import("../font/WebFonts.zig") = null,

    pub fn inherit(parent: *const Style) Style {
        return .{
            .color = parent.color,
            .font_size = parent.font_size,
            .font_weight = parent.font_weight,
            .italic = parent.italic,
            .synthesis = parent.synthesis,
            .font_family = parent.font_family,
            .variant = parent.variant,
            .feature_settings = parent.feature_settings,
            .language = parent.language,
            .line_height = parent.line_height,
            .text_align = parent.text_align,
            .is_rtl = parent.is_rtl,
            .underline = parent.underline,
            .overline = parent.overline,
            .line_color = parent.line_color orelse if (parent.underline or parent.line_through or parent.overline) parent.color else null,
            .line_thickness = parent.line_thickness,
            .underline_offset = parent.underline_offset,
            .skip_ink = parent.skip_ink,
            .line_through = parent.line_through,
            .text_transform = parent.text_transform,
            .text_indent = parent.text_indent,
            .white_space = parent.white_space,
            .letter_spacing = parent.letter_spacing,
            .visible = parent.visible,
            .list_style = parent.list_style,
            .custom = parent.custom,
            .fonts = parent.fonts,
            .fill = parent.fill,
            .fill_opacity = parent.fill_opacity,
            .fill_evenodd = parent.fill_evenodd,
            .stroke = parent.stroke,
            .stroke_opacity = parent.stroke_opacity,
            .stroke_width = parent.stroke_width,
            .crisp_edges = parent.crisp_edges,
            .cursor = parent.cursor,
            .pointer_events = parent.pointer_events,
            .border_collapse = parent.border_collapse,
            .border_spacing = parent.border_spacing,
            .break_words = parent.break_words,
            .break_all = parent.break_all,
            .text_anchor = parent.text_anchor,
            .dominant_baseline = parent.dominant_baseline,
            .stroke_dasharray = parent.stroke_dasharray,
            .selectable = parent.selectable,
            .orphans = parent.orphans,
            .widows = parent.widows,
        };
    }

    pub fn anyRadius(s: *const Style) bool {
        for (s.radius) |r| if (r.resolve(1) > 0) return true;
        return false;
    }
};

pub const CustomProperties = struct {
    parent: ?*const CustomProperties,
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub const invalid: []const u8 = "invalid-custom-property";

    pub fn get(self: ?*const CustomProperties, name: []const u8) ?[]const u8 {
        var it = self;
        while (it) |c| : (it = c.parent) if (c.map.get(name)) |v| return if (v.ptr == invalid.ptr) null else v;
        return null;
    }
};

pub const Viewport = struct { width: f32, height: f32 };

pub const Computed = struct {
    style: *const Style,
    before: ?*const Style = null,
    after: ?*const Style = null,
    placeholder: ?*const Style = null,
};

pub const StyleMap = struct {
    pub fn get(_: StyleMap, node: *const Node) ?Computed {
        const c: *const Computed = @ptrCast(@alignCast(node.computed orelse return null));
        return c.*;
    }
};

pub const Sheets = @import("cascade.zig").Sheets;
pub const computeStyles = @import("cascade.zig").computeStyles;

const max_substitution = 16 * 1024;

pub fn substitute(arena: Allocator, text: []const u8, custom: ?*const CustomProperties, depth: usize) Allocator.Error!?[]const u8 {
    if (depth > 12) return null;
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

pub fn applyFont(arena: Allocator, style: *Style, parent: *const Style, text: []const u8) Allocator.Error!bool {
    var a: Applier = .{ .arena = arena, .style = style, .parent = parent, .units = .{ .em = parent.font_size, .rem = 16, .viewport = .{ .width = 1000, .height = 800 } }, .font_pass = true };
    const before = style.font_family;
    style.font_family = "";
    try a.font(text);
    a.font_pass = false;
    try a.font(text);
    if (style.font_family.len > 0) return true;
    style.font_family = before;
    return false;
}

pub const Applier = struct {
    arena: Allocator,
    style: *Style,
    parent: *const Style,
    units: values.Units,
    font_pass: bool = false,

    pub fn apply(a: *Applier, wanted: Property, value: []const u8) Allocator.Error!void {
        const property = wanted.physical(a.style.is_rtl);
        const eql = std.ascii.eqlIgnoreCase;
        switch (property) {
            .custom => {},
            .margin => try a.sides(.{ .margin_top, .margin_right, .margin_bottom, .margin_left }, value),
            .padding => try a.sides(.{ .padding_top, .padding_right, .padding_bottom, .padding_left }, value),
            .border_width => try a.sides(.{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width }, value),
            .border_style => try a.sides(.{ .border_top_style, .border_right_style, .border_bottom_style, .border_left_style }, value),
            .border_color => try a.sides(.{ .border_top_color, .border_right_color, .border_bottom_color, .border_left_color }, value),
            .margin_block => try a.pair(.margin_top, .margin_bottom, value),
            .margin_inline => try a.pair(.margin_inline_start, .margin_inline_end, value),
            .padding_block => try a.pair(.padding_top, .padding_bottom, value),
            .padding_inline => try a.pair(.padding_inline_start, .padding_inline_end, value),
            .margin_block_start => try a.apply(.margin_top, value),
            .margin_block_end => try a.apply(.margin_bottom, value),
            .padding_block_start => try a.apply(.padding_top, value),
            .padding_block_end => try a.apply(.padding_bottom, value),
            .border => for ([_]Side{ .top, .right, .bottom, .left }) |side| a.border(side, value),
            .border_top => a.border(.top, value),
            .border_right => a.border(.right, value),
            .border_bottom => a.border(.bottom, value),
            .border_left => a.border(.left, value),
            .border_inline => {
                a.border(.left, value);
                a.border(.right, value);
            },
            .border_block => {
                a.border(.top, value);
                a.border(.bottom, value);
            },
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
            .outline => {
                if (a.font_pass) return;
                if (values.isWideKeyword(value)) {
                    for ([_]Property{ .outline_width, .outline_style, .outline_color }) |p| try a.apply(p, value);
                    return;
                }
                var result: Border = .{};
                var it: parser.ValueIterator = .{ .text = value };
                while (it.next()) |part| {
                    if (parseBorderWidth(part, a.units)) |w| result.width = w else if (std.ascii.eqlIgnoreCase(part, "auto")) result.style = .solid else if (parseBorderStyle(part)) |st| result.style = st else if (color_mod.parse(part)) |c| result.color = c;
                }
                a.style.outline = result;
            },
            .place_items => try a.pair(.align_items, .justify_items, value),
            .place_self => try a.pair(.align_self, .justify_self, value),
            .place_content => try a.pair(.align_content, .justify_content, value),
            .inset_block => try a.pair(.top, .bottom, value),
            .inset_inline => try a.pair(.inset_inline_start, .inset_inline_end, value),
            .grid_row => {
                const slash = std.mem.findScalar(u8, value, '/');
                try a.apply(.grid_row_start, parser.trim(value[0 .. slash orelse value.len]));
                try a.apply(.grid_row_end, if (slash) |at| parser.trim(value[at + 1 ..]) else "auto");
            },
            .grid_area => {
                if (a.font_pass) return;
                if (std.mem.findScalar(u8, value, '/') == null and parseGridLine(value) == null) {
                    a.style.grid_area = value;
                    return;
                }
                var it = std.mem.splitScalar(u8, value, '/');
                for ([_]Property{ .grid_row_start, .grid_column_start, .grid_row_end, .grid_column_end }) |p| try a.apply(p, parser.trim(it.next() orelse "auto"));
            },
            .container => {
                const slash = std.mem.findScalar(u8, value, '/');
                try a.apply(.container_name, parser.trim(value[0 .. slash orelse value.len]));
                try a.apply(.container_type, if (slash) |at| parser.trim(value[at + 1 ..]) else "normal");
            },
            .text_decoration => try a.apply(.text_decoration_line, value),
            .page_break_before, .page_break_after, .page_break_inside, .column_break_before, .column_break_after, .column_break_inside => {
                if (a.font_pass) return;
                if (!a.wide(multicol.target(property), value)) multicol.apply(a.style, property, value, a.units);
            },
            else => {
                if (a.font_pass and property != .font_size) return;
                if (!eql(value, "inherit") and !eql(value, "initial") and !eql(value, "unset") and
                    !eql(value, "revert") and !eql(value, "revert-layer")) return a.longhand(property, value);
                _ = a.wide(property, value);
            },
        }
    }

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
        if (property == .font_size and !a.font_pass) return true;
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

    fn flex(a: *Applier, value: []const u8) Allocator.Error!void {
        if (a.font_pass) return;
        if (values.isWideKeyword(value)) {
            for ([_]Property{ .flex_grow, .flex_shrink, .flex_basis }) |p| try a.apply(p, value);
            return;
        }
        var numbers: [2]f32 = .{ 1, 1 };
        var count: usize = 0;
        var basis: Length = .zero;
        if (std.ascii.eqlIgnoreCase(value, "none")) {
            numbers = .{ 0, 0 };
            basis = .auto;
        } else {
            var it: parser.ValueIterator = .{ .text = value };
            while (it.next()) |part| {
                if (std.fmt.parseFloat(f32, part)) |n| {
                    if (!(n >= 0 and n < 1e6)) return;
                    if (count < 2) {
                        numbers[count] = n;
                        count += 1;
                    } else if (n != 0) return else basis = .zero;
                } else |_| basis = parseSize(part, a.units) orelse return;
            }
        }
        a.style.flex_grow = numbers[0];
        a.style.flex_shrink = numbers[1];
        a.style.flex_basis = basis;
    }

    fn font(a: *Applier, value: []const u8) Allocator.Error!void {
        if (values.isWideKeyword(value)) {
            for ([_]Property{ .font_size, .font_weight, .font_style, .font_family, .line_height, .font_variant, .font_kerning, .font_feature_settings }) |p| try a.apply(p, value);
            return;
        }
        var it: parser.ValueIterator = .{ .text = value };
        var weight: []const u8 = "normal";
        var slant: []const u8 = "normal";
        var caps: []const u8 = "normal";
        while (it.next()) |part| {
            const slash = std.mem.findScalar(u8, part, '/') orelse part.len;
            const size = parseFontSize(part[0..slash], a.units, a.parent.font_size);
            const is_number = if (std.fmt.parseFloat(f32, part)) |_| true else |_| false;
            if (size == null or is_number) {
                if (std.ascii.eqlIgnoreCase(part, "italic") or std.ascii.eqlIgnoreCase(part, "oblique")) slant = part;
                if (std.ascii.eqlIgnoreCase(part, "small-caps")) caps = part;
                if (is_number or std.ascii.startsWithIgnoreCase(part, "bold") or std.ascii.eqlIgnoreCase(part, "lighter")) weight = part;
                continue;
            }
            var family = parser.trim(it.text[it.pos..]);
            var line_height: []const u8 = if (slash < part.len) part[slash + 1 ..] else "normal";
            if (slash == part.len and family.len > 0 and family[0] == '/') {
                it.pos = std.mem.findScalarPos(u8, it.text, it.pos, '/').? + 1;
                line_height = it.next() orelse return;
                family = parser.trim(it.text[it.pos..]);
            } else if (line_height.len == 0) {
                line_height = it.next() orelse return;
                family = parser.trim(it.text[it.pos..]);
            }
            if (family.len == 0) return;
            if (a.font_pass) {
                a.style.font_size = size.?;
                return;
            }
            try a.apply(.line_height, line_height);
            try a.apply(.font_weight, weight);
            try a.apply(.font_style, slant);
            a.style.font_family = family;
            a.style.variant.reset();
            _ = a.style.variant.setCaps(caps);
            a.style.feature_settings = "";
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
                if (a.font_pass) s.font_size = parseFontSize(value, a.units, a.parent.font_size) orelse return;
            },
            .font_weight => s.font_weight = parseFontWeight(value, a.parent.font_weight) orelse return,
            .font_style => s.italic = isSlanted(value),
            .font_family => s.font_family = value,
            .line_height => s.line_height = parseLineHeight(value, a.units) orelse return,
            .text_align => s.text_align = parseTextAlign(value) orelse return,
            .text_decoration_line => {
                s.underline = false;
                s.overline = false;
                s.line_through = false;
                s.line_color = null;
                s.line_thickness = null;
                var it: parser.ValueIterator = .{ .text = value };
                while (it.next()) |part| {
                    if (std.ascii.eqlIgnoreCase(part, "underline")) s.underline = true;
                    if (std.ascii.eqlIgnoreCase(part, "overline")) s.overline = true;
                    if (std.ascii.eqlIgnoreCase(part, "line-through")) s.line_through = true;
                    if (std.ascii.eqlIgnoreCase(part, "currentcolor")) continue;
                    if (color_mod.parse(part)) |c| s.line_color = c else if (plainPx(part, a.units)) |w| s.line_thickness = w;
                }
            },
            .text_decoration_color => s.line_color = if (std.ascii.eqlIgnoreCase(value, "currentcolor")) null else color_mod.parse(value) orelse return,
            .text_decoration_thickness => s.line_thickness = if (std.ascii.eqlIgnoreCase(value, "auto")) null else plainPx(value, a.units) orelse return,
            .text_decoration_skip_ink => s.skip_ink = !std.ascii.eqlIgnoreCase(value, "none"),
            .text_underline_offset => s.underline_offset = if (std.ascii.eqlIgnoreCase(value, "auto")) null else plainPx(value, a.units) orelse return,
            .text_transform => s.text_transform = keyword(TextTransform, value) orelse return,
            .text_indent => s.text_indent = values.parseLength(value, a.units) orelse return,
            .white_space => s.white_space = keyword(WhiteSpace, value) orelse return,
            .letter_spacing => s.letter_spacing = if (std.ascii.eqlIgnoreCase(value, "normal")) 0 else plainPx(value, a.units) orelse return,
            .vertical_align => {
                s.raise = null;
                s.vertical_align = keyword(VerticalAlign, value) orelse blk: {
                    s.raise = values.parseLength(value, a.units) orelse return;
                    break :blk .baseline;
                };
            },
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
                const k: Overflow = if (std.ascii.eqlIgnoreCase(value, "overlay")) .auto else keyword(Overflow, value) orelse return;
                s.overflow[if (property == .overflow_x) 0 else 1] = k;
                s.clip = s.overflow[0] != .visible or s.overflow[1] != .visible;
            },
            .float => {
                const Keyword = enum { none, left, right, inline_start, inline_end };
                s.float = switch (keyword(Keyword, value) orelse return) {
                    .none => .none,
                    .left => .left,
                    .right => .right,
                    .inline_start => if (s.is_rtl) .right else .left,
                    .inline_end => if (s.is_rtl) .left else .right,
                };
            },
            .clear => {
                const Keyword = enum { inline_start, inline_end };
                s.clear = if (keyword(Keyword, value)) |k| (if ((k == .inline_start) == s.is_rtl) .right else .left) else keyword(Clear, value) orelse return;
            },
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
            .line_clamp => s.line_clamp = std.fmt.parseInt(u16, value, 10) catch 0,
            .justify_items => s.justify_items = parseAlign(value) orelse return,
            .justify_self => s.justify_self = parseAlign(value) orelse return,
            .align_content => s.align_content = parseAlign(value) orelse return,
            .row_gap, .column_gap => {
                const v: Length = if (std.ascii.eqlIgnoreCase(value, "normal")) .auto else values.parseLength(value, a.units) orelse return;
                s.gap[if (property == .row_gap) 0 else 1] = v;
            },
            .grid_template_columns => s.grid_columns = if (std.ascii.eqlIgnoreCase(value, "none")) &.{} else (try parseTracks(a.arena, value, a.units)) orelse return,
            .grid_column_start => s.grid_column[0] = parseGridLine(value) orelse return,
            .grid_column_end => s.grid_column[1] = parseGridLine(value) orelse return,
            .fill => s.fill = parsePaint(value) orelse return,
            .stroke => s.stroke = parsePaint(value) orelse return,
            .stop_color => s.stop_color = parsePaint(value) orelse return,
            .stop_opacity => s.stop_opacity = parseOpacity(value) orelse return,
            .mask => s.mask = if (parseReference(value)) |r| r.id else null,
            .fill_opacity => s.fill_opacity = parseOpacity(value) orelse return,
            .stroke_opacity => s.stroke_opacity = parseOpacity(value) orelse return,
            .fill_rule => s.fill_evenodd = std.ascii.eqlIgnoreCase(value, "evenodd"),
            .stroke_width => s.stroke_width = std.fmt.parseFloat(f32, value) catch plainPx(value, a.units) orelse return,
            .shape_rendering => s.crisp_edges = std.ascii.eqlIgnoreCase(value, "crispedges") or std.ascii.eqlIgnoreCase(value, "optimizespeed"),
            .opacity => s.opacity = parseOpacity(value) orelse return,
            .z_index => s.z_index = if (std.ascii.eqlIgnoreCase(value, "auto")) null else std.fmt.parseInt(i32, value, 10) catch return,
            .transform => s.transform = (try parseTransform(a.arena, value, a.units)) orelse return,
            .translate => {
                var it: parser.ValueIterator = .{ .text = value };
                const x = values.parseLength(it.next() orelse return, a.units) orelse return;
                const y = if (it.next()) |v| values.parseLength(v, a.units) orelse return else Length.zero;
                s.transform = try std.mem.concat(a.arena, TransformOp, &.{ &.{.{ .translate = .{ x, y } }}, s.transform });
            },
            .transform_origin => {
                var it: parser.ValueIterator = .{ .text = value };
                var words: [2][]const u8 = .{ it.next() orelse return, "center" };
                if (it.next()) |v| words[1] = v;
                if (std.ascii.eqlIgnoreCase(words[0], "top") or std.ascii.eqlIgnoreCase(words[0], "bottom") or std.ascii.eqlIgnoreCase(words[1], "left") or std.ascii.eqlIgnoreCase(words[1], "right")) {
                    std.mem.swap([]const u8, &words[0], &words[1]);
                }
                s.transform_origin = .{ parsePosition(words[0], a.units) orelse return, parsePosition(words[1], a.units) orelse return };
            },
            .text_overflow => s.ellipsis = std.ascii.eqlIgnoreCase(value, "ellipsis"),
            .cursor => {
                const at = std.mem.findScalarLast(u8, value, ',');
                s.cursor = keyword(Cursor, parser.trim(value[if (at) |i| i + 1 else 0..])) orelse .default;
            },
            .pointer_events => s.pointer_events = !std.ascii.eqlIgnoreCase(value, "none"),
            .user_select => s.selectable = !std.ascii.eqlIgnoreCase(value, "none"),
            .order => s.order = std.fmt.parseInt(i32, value, 10) catch return,
            .box_shadow => s.shadows = (try parseShadows(a.arena, value, a.units)) orelse return,
            .outline_width => s.outline.width = parseBorderWidth(value, a.units) orelse return,
            .outline_style => s.outline.style = if (std.ascii.eqlIgnoreCase(value, "auto")) .solid else parseBorderStyle(value) orelse return,
            .outline_color => s.outline.color = if (std.ascii.eqlIgnoreCase(value, "currentcolor")) null else color_mod.parse(value) orelse return,
            .outline_offset => s.outline_offset = plainPx(value, a.units) orelse return,
            .grid_template_rows => s.grid_rows = if (std.ascii.eqlIgnoreCase(value, "none")) &.{} else (try parseTracks(a.arena, value, a.units)) orelse return,
            .grid_row_start => s.grid_row[0] = parseGridLine(value) orelse return,
            .grid_row_end => s.grid_row[1] = parseGridLine(value) orelse return,
            .grid_template_areas => s.grid_areas = (try parseAreas(a.arena, value)) orelse return,
            .grid_auto_flow => s.grid_auto_flow = if (std.ascii.startsWithIgnoreCase(value, "column")) .column else .row,
            .grid_auto_rows => s.grid_auto_rows = parseTrack(value, a.units) orelse return,
            .container_type => s.is_container = std.ascii.eqlIgnoreCase(value, "inline-size") or std.ascii.eqlIgnoreCase(value, "size"),
            .container_name => s.container_name = if (std.ascii.eqlIgnoreCase(value, "none")) "" else value,
            .table_layout => s.table_fixed = std.ascii.eqlIgnoreCase(value, "fixed"),
            .border_collapse => s.border_collapse = std.ascii.eqlIgnoreCase(value, "collapse"),
            .border_spacing => {
                var it: parser.ValueIterator = .{ .text = value };
                const x = plainPx(it.next() orelse return, a.units) orelse return;
                s.border_spacing = .{ x, if (it.next()) |v| plainPx(v, a.units) orelse return else x };
            },
            .overflow_wrap => s.break_words = !std.ascii.eqlIgnoreCase(value, "normal"),
            .word_break => {
                s.break_all = std.ascii.eqlIgnoreCase(value, "break-all");
                if (std.ascii.eqlIgnoreCase(value, "break-word")) s.break_words = true;
            },
            .aspect_ratio => {
                const slash = std.mem.findScalar(u8, value, '/') orelse value.len;
                const w = std.fmt.parseFloat(f32, parser.trim(value[0..slash])) catch return;
                const h = if (slash < value.len) std.fmt.parseFloat(f32, parser.trim(value[slash + 1 ..])) catch return else 1;
                s.aspect_ratio = if (w > 0 and h > 0) w / h else null;
            },
            .text_anchor => s.text_anchor = keyword(TextAnchor, value) orelse return,
            .dominant_baseline => s.dominant_baseline = keyword(DominantBaseline, value) orelse return,
            .stroke_dasharray => {
                var list: std.ArrayList(f32) = .empty;
                var it = std.mem.tokenizeAny(u8, value, " ,\t\n");
                while (it.next()) |v| try list.append(a.arena, std.fmt.parseFloat(f32, v) catch plainPx(v, a.units) orelse break);
                s.stroke_dasharray = list.items;
            },
            .appearance => s.appearance_none = std.ascii.eqlIgnoreCase(value, "none"),
            .direction => s.is_rtl = (keyword(enum { ltr, rtl }, value) orelse return) == .rtl,
            .unicode_bidi => s.unicode_bidi = keyword(UnicodeBidi, value) orelse return,
            .font_synthesis => {
                var allowed: @TypeOf(s.synthesis) = .{};
                var it: parser.ValueIterator = .{ .text = value };
                while (it.next()) |part| {
                    if (std.ascii.eqlIgnoreCase(part, "weight")) allowed.weight = true;
                    if (std.ascii.eqlIgnoreCase(part, "style")) allowed.style = true;
                }
                s.synthesis = allowed;
            },
            .font_synthesis_weight => s.synthesis.weight = !std.ascii.eqlIgnoreCase(value, "none"),
            .font_synthesis_style => s.synthesis.style = !std.ascii.eqlIgnoreCase(value, "none"),
            .font_variant => if (!s.variant.setAll(value)) return,
            .font_variant_ligatures => if (!s.variant.setLigatures(value)) return,
            .font_variant_caps => if (!s.variant.setCaps(value)) return,
            .font_variant_numeric => if (!s.variant.setNumeric(value)) return,
            .font_variant_east_asian => if (!s.variant.setEastAsian(value)) return,
            .font_variant_position => if (!s.variant.setPosition(value)) return,
            .font_kerning => s.variant.kerning = keyword(font_features.Kerning, value) orelse return,
            .font_feature_settings => if (font_features.isValidSettings(value)) {
                s.feature_settings = if (std.ascii.eqlIgnoreCase(value, "normal")) "" else value;
            },
            .text_rendering => s.variant.fast = std.ascii.eqlIgnoreCase(value, "optimizespeed"),
            .language => s.language = value,
            .column_rule => s.column_rule = parseRule(value, a.units) orelse return,
            .column_rule_width => s.column_rule.width = parseBorderWidth(value, a.units) orelse return,
            .column_rule_style => s.column_rule.style = parseBorderStyle(value) orelse return,
            .column_rule_color => s.column_rule.color = if (std.ascii.eqlIgnoreCase(value, "currentcolor")) null else color_mod.parse(value) orelse return,
            .columns, .column_count, .column_width, .column_fill, .column_span, .break_before, .break_after, .break_inside, .orphans, .widows => multicol.apply(s, property, value, a.units),
            else => unreachable,
        }
    }
};

pub fn copy(dst: *Style, src: *const Style, property: Property) void {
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
        .direction => dst.is_rtl = src.is_rtl,
        .unicode_bidi => dst.unicode_bidi = src.unicode_bidi,
        .text_decoration_line => {
            dst.underline = src.underline;
            dst.overline = src.overline;
            dst.line_through = src.line_through;
            dst.line_color = src.line_color;
            dst.line_thickness = src.line_thickness;
        },
        .text_decoration_color => dst.line_color = src.line_color,
        .text_decoration_thickness => dst.line_thickness = src.line_thickness,
        .text_decoration_skip_ink => dst.skip_ink = src.skip_ink,
        .text_underline_offset => dst.underline_offset = src.underline_offset,
        .text_transform => dst.text_transform = src.text_transform,
        .text_indent => dst.text_indent = src.text_indent,
        .white_space => dst.white_space = src.white_space,
        .letter_spacing => dst.letter_spacing = src.letter_spacing,
        .vertical_align => {
            dst.vertical_align = src.vertical_align;
            dst.raise = src.raise;
        },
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
        .overflow_x, .overflow_y => {
            const i: usize = if (property == .overflow_x) 0 else 1;
            dst.overflow[i] = src.overflow[i];
            dst.clip = dst.overflow[0] != .visible or dst.overflow[1] != .visible;
        },
        .filter => dst.invert = src.invert,
        .row_gap => dst.gap[0] = src.gap[0],
        .column_gap => dst.gap[1] = src.gap[1],
        .grid_template_columns => dst.grid_columns = src.grid_columns,
        .grid_column_start => dst.grid_column[0] = src.grid_column[0],
        .grid_column_end => dst.grid_column[1] = src.grid_column[1],
        .fill_rule => dst.fill_evenodd = src.fill_evenodd,
        .shape_rendering => dst.crisp_edges = src.crisp_edges,
        inline .max_height, .background_image, .background_size, .background_repeat, .background_position, .float, .clear, .position, .object_fit, .content, .flex_direction, .flex_wrap, .flex_grow, .flex_shrink, .flex_basis, .justify_content, .align_items, .align_self, .justify_items, .justify_self, .line_clamp, .align_content, .fill, .fill_opacity, .stroke, .stroke_opacity, .stroke_width, .stop_color, .stop_opacity, .mask => |p| @field(dst, @tagName(p)) = @field(src, @tagName(p)),
        .outline_width => dst.outline.width = src.outline.width,
        .outline_style => dst.outline.style = src.outline.style,
        .outline_color => dst.outline.color = src.outline.color,
        .text_overflow => dst.ellipsis = src.ellipsis,
        .user_select => dst.selectable = src.selectable,
        .box_shadow => dst.shadows = src.shadows,
        .grid_template_rows => dst.grid_rows = src.grid_rows,
        .grid_row_start => dst.grid_row[0] = src.grid_row[0],
        .grid_row_end => dst.grid_row[1] = src.grid_row[1],
        .grid_template_areas => dst.grid_areas = src.grid_areas,
        .overflow_wrap => dst.break_words = src.break_words,
        .word_break => dst.break_all = src.break_all,
        .appearance => dst.appearance_none = src.appearance_none,
        .translate => dst.transform = src.transform,
        .table_layout => dst.table_fixed = src.table_fixed,
        .container_type => dst.is_container = src.is_container,
        .container_name => dst.container_name = src.container_name,
        .font_synthesis => dst.synthesis = src.synthesis,
        .font_synthesis_weight => dst.synthesis.weight = src.synthesis.weight,
        .font_synthesis_style => dst.synthesis.style = src.synthesis.style,
        .font_variant, .font_variant_ligatures, .font_variant_caps, .font_variant_numeric, .font_variant_east_asian, .font_variant_position => {
            const kept = dst.variant;
            dst.variant = src.variant;
            dst.variant.kerning = kept.kerning;
            dst.variant.fast = kept.fast;
        },
        .font_kerning => dst.variant.kerning = src.variant.kerning,
        .font_feature_settings => dst.feature_settings = src.feature_settings,
        .text_rendering => dst.variant.fast = src.variant.fast,
        .language => dst.language = src.language,
        inline .opacity, .z_index, .transform, .transform_origin, .cursor, .pointer_events, .order, .outline_offset, .grid_auto_flow, .grid_auto_rows, .border_collapse, .border_spacing, .aspect_ratio, .text_anchor, .dominant_baseline, .stroke_dasharray => |p| @field(dst, @tagName(p)) = @field(src, @tagName(p)),
        else => multicol.copy(dst, src, property),
    }
}

fn isSlanted(value: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(value, "italic")) return true;
    if (!std.ascii.startsWithIgnoreCase(value, "oblique")) return false;
    const angle = parser.trim(value["oblique".len..]);
    if (!std.ascii.endsWithIgnoreCase(angle, "deg")) return true;
    return (std.fmt.parseFloat(f32, angle[0 .. angle.len - 3]) catch return true) >= 20;
}

pub fn blockify(style: *Style, parent: *const Style) void {
    const in_flex = switch (parent.display) {
        .flex, .inline_flex, .grid, .inline_grid => true,
        else => false,
    };
    if (in_flex) style.float = .none;
    if (!in_flex and style.float == .none and style.position != .absolute and style.position != .fixed) return;
    style.was_inline = switch (style.display) {
        .@"inline", .inline_block, .inline_flex, .inline_grid, .inline_table => true,
        else => false,
    };
    style.display = switch (style.display) {
        .@"inline", .inline_block, .table_row, .table_cell, .table_row_group, .table_header_group, .table_footer_group, .table_caption => .block,
        .inline_flex => .flex,
        .inline_grid => .grid,
        .inline_table => .table,
        else => |d| d,
    };
}

fn typeOf(word: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(word, "type(") or word[word.len - 1] != ')') return null;
    return std.mem.trim(u8, word[5 .. word.len - 1], " \t\r\n\"'");
}

fn parseUrl(whole: []const u8) ?[]const u8 {
    var value = whole;
    if (std.ascii.startsWithIgnoreCase(value, "image-set(") or std.ascii.startsWithIgnoreCase(value, "-webkit-image-set(")) {
        const open = std.mem.findScalar(u8, value, '(').?;
        var best: ?[]const u8 = null;
        var has_plain = false;
        var pos = open + 1;
        while (pos < value.len) {
            const end = parser.scanTo(value, pos, ",)");
            var it: parser.ValueIterator = .{ .text = value[pos..end] };
            const candidate = it.next() orelse break;
            pos = end + 1;
            var density: []const u8 = "1x";
            var is_usable = true;
            while (it.next()) |word| if (typeOf(word)) |kind| {
                is_usable = Image.isSupported(kind);
            } else {
                density = word;
            };
            const is_plain = std.mem.eql(u8, density, "1x");
            if (!is_usable or (best != null and (has_plain or !is_plain))) continue;
            best = candidate;
            has_plain = is_plain;
        }
        value = best orelse return null;
        if (value.len > 2 and (value[0] == '"' or value[0] == '\'')) return value[1 .. value.len - 1];
    }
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

fn parseInvert(value: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(value, "invert(")) return false;
    const amount = parser.trim(std.mem.trimEnd(u8, value["invert(".len..], ")"));
    return amount.len == 0 or std.mem.eql(u8, amount, "1") or std.mem.eql(u8, amount, "100%");
}

fn parseContent(arena: Allocator, value: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it: parser.ValueIterator = .{ .text = value };
    var any = false;
    while (it.next()) |part| {
        if (part[0] == '/') break;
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
    if (parseReference(value)) |r| return .{ .server = .{ .id = r.id, .fallback = color_mod.parse(r.rest) } };
    return .{ .color = color_mod.parse(value) orelse return null };
}

fn parseReference(value: []const u8) ?struct { id: []const u8, rest: []const u8 } {
    if (!std.ascii.startsWithIgnoreCase(value, "url(")) return null;
    const end = std.mem.findScalar(u8, value, ')') orelse return null;
    const url = std.mem.trim(u8, value[4..end], " \t\r\n\"'");
    const start = std.mem.findScalar(u8, url, '#') orelse return null;
    return .{ .id = url[start + 1 ..], .rest = parser.trim(value[end + 1 ..]) };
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

pub const max_tracks = 100;

fn parseTracks(arena: Allocator, value: []const u8, units: values.Units) Allocator.Error!?[]const Track {
    var out: std.ArrayList(Track) = .empty;
    var it: parser.ValueIterator = .{ .text = value };
    while (it.next()) |part| {
        if (part[0] == '[') continue;
        if (std.ascii.startsWithIgnoreCase(part, "repeat(") and part[part.len - 1] == ')') {
            const inner = part["repeat(".len .. part.len - 1];
            const comma = std.mem.findScalar(u8, inner, ',') orelse return null;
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
        const comma = parser.scanTo(value, "minmax(".len, ",");
        if (comma >= value.len) return null;
        var track = parseTrack(parser.trim(value[comma + 1 .. value.len - 1]), units) orelse return null;
        const least = values.parseLength(parser.trim(value["minmax(".len..comma]), units);
        if (track == .fraction) track.fraction.least = least;
        if (track == .length) if (least) |v| {
            const most = track.length;
            return .{ .bounded = .{ .least = v, .most = most } };
        };
        return track;
    }
    const Keyword = enum { auto, min_content, max_content };
    if (keyword(Keyword, value) != null) return .auto;
    if (std.ascii.endsWithIgnoreCase(value, "fr")) return .{ .fraction = .{ .factor = parseFactor(value[0 .. value.len - 2]) orelse return null } };
    return .{ .length = values.parseLength(value, units) orelse return null };
}

fn keyword(comptime T: type, value: []const u8) ?T {
    var buf: [24]u8 = undefined;
    if (value.len > buf.len) return null;
    for (value, 0..) |c, i| buf[i] = if (c == '-') '_' else std.ascii.toLower(c);
    return std.meta.stringToEnum(T, buf[0..value.len]);
}

fn parseDisplay(value: []const u8) ?Display {
    if (std.ascii.eqlIgnoreCase(value, "-webkit-box")) return .block;
    return keyword(Display, value);
}

fn parseTransform(arena: Allocator, value: []const u8, units: values.Units) Allocator.Error!?[]const TransformOp {
    if (std.ascii.eqlIgnoreCase(value, "none")) return &.{};
    var out: std.ArrayList(TransformOp) = .empty;
    var rest = parser.trim(value);
    while (rest.len > 0) {
        const open = std.mem.findScalar(u8, rest, '(') orelse return null;
        const end_of = parser.scanTo(rest, open + 1, ")");
        if (end_of >= rest.len) return null;
        const part = rest[0 .. end_of + 1];
        rest = parser.trim(rest[end_of + 1 ..]);
        const Kind = enum { translate, translatex, translatey, translate3d, translatez, scale, scalex, scaley, scale3d, rotate, rotatez, skewx, skewy, skew, matrix };
        const kind = keyword(Kind, part[0..open]) orelse return null;
        const inside = part[open + 1 .. part.len - 1];
        var args: [6][]const u8 = undefined;
        var n: usize = 0;
        var pos: usize = 0;
        while (n < 6 and pos <= inside.len) : (n += 1) {
            const end = parser.scanTo(inside, pos, ",");
            args[n] = parser.trim(inside[pos..end]);
            pos = end + 1;
        }
        if (n == 0) return null;
        switch (kind) {
            .translate, .translate3d => try out.append(arena, .{ .translate = .{
                values.parseLength(args[0], units) orelse return null,
                if (n > 1) values.parseLength(args[1], units) orelse return null else .zero,
            } }),
            .translatex => try out.append(arena, .{ .translate = .{ values.parseLength(args[0], units) orelse return null, .zero } }),
            .translatey => try out.append(arena, .{ .translate = .{ .zero, values.parseLength(args[0], units) orelse return null } }),
            .translatez => {},
            .rotate, .rotatez => {
                const r = parseAngle(args[0]) orelse return null;
                try out.append(arena, .{ .matrix = .{ @cos(r), @sin(r), -@sin(r), @cos(r), 0, 0 } });
            },
            .skewx, .skew => try out.append(arena, .{ .matrix = .{ 1, 0, @tan(parseAngle(args[0]) orelse return null), 1, 0, 0 } }),
            .skewy => try out.append(arena, .{ .matrix = .{ 1, @tan(parseAngle(args[0]) orelse return null), 0, 1, 0, 0 } }),
            .scale, .scale3d, .scalex, .scaley, .matrix => {
                var v: [6]f32 = @splat(0);
                for (args[0..n], v[0..n]) |text, *x| x.* = std.fmt.parseFloat(f32, text) catch return null;
                try out.append(arena, .{ .matrix = switch (kind) {
                    .scale, .scale3d => .{ v[0], 0, 0, if (n > 1) v[1] else v[0], 0, 0 },
                    .scalex => .{ v[0], 0, 0, 1, 0, 0 },
                    .scaley => .{ 1, 0, 0, v[0], 0, 0 },
                    else => v,
                } });
            },
        }
    }
    return out.items;
}

pub fn parseAngle(text: []const u8) ?f32 {
    const units = [_]struct { []const u8, f32 }{ .{ "deg", std.math.pi / 180.0 }, .{ "grad", std.math.pi / 200.0 }, .{ "turn", 2 * std.math.pi }, .{ "rad", 1 } };
    for (units) |u| if (std.ascii.endsWithIgnoreCase(text, u[0])) {
        return (std.fmt.parseFloat(f32, text[0 .. text.len - u[0].len]) catch return null) * u[1];
    };
    const n = std.fmt.parseFloat(f32, text) catch return null;
    return if (n == 0) 0 else null;
}

fn parseShadows(arena: Allocator, value: []const u8, units: values.Units) Allocator.Error!?[]const Shadow {
    if (std.ascii.eqlIgnoreCase(value, "none")) return &.{};
    var out: std.ArrayList(Shadow) = .empty;
    var pos: usize = 0;
    while (pos < value.len) {
        const end = parser.scanTo(value, pos, ",");
        var it: parser.ValueIterator = .{ .text = parser.trim(value[pos..end]) };
        pos = end + 1;
        var shadow: Shadow = .{ .x = 0, .y = 0, .blur = 0, .spread = 0, .color = null, .inset = false };
        var numbers: [4]f32 = @splat(0);
        var n: usize = 0;
        while (it.next()) |part| {
            if (std.ascii.eqlIgnoreCase(part, "inset")) {
                shadow.inset = true;
            } else if (plainPx(part, units)) |v| {
                if (n == 4) return null;
                numbers[n] = v;
                n += 1;
            } else if (color_mod.parse(part)) |c| {
                shadow.color = c;
            } else if (!std.ascii.eqlIgnoreCase(part, "currentcolor")) return null;
        }
        if (n < 2) return null;
        shadow.x, shadow.y, shadow.blur, shadow.spread = numbers;
        try out.append(arena, shadow);
    }
    return out.items;
}

fn parseAreas(arena: Allocator, value: []const u8) Allocator.Error!?[]const Area {
    if (std.ascii.eqlIgnoreCase(value, "none")) return &.{};
    var out: std.ArrayList(Area) = .empty;
    var it: parser.ValueIterator = .{ .text = value };
    var row: u16 = 1;
    while (it.next()) |line| : (row += 1) {
        if (line.len < 2 or (line[0] != '"' and line[0] != '\'')) return null;
        var cells = std.mem.tokenizeAny(u8, line[1 .. line.len - 1], " \t\r\n");
        var column: u16 = 1;
        while (cells.next()) |name| : (column += 1) {
            if (name[0] == '.') continue;
            for (out.items) |*area| {
                if (!std.mem.eql(u8, area.name, name)) continue;
                area.row_end = row + 1;
                area.column_end = @max(area.column_end, column + 1);
                break;
            } else try out.append(arena, .{ .name = name, .row = row, .column = column, .row_end = row + 1, .column_end = column + 1 });
        }
    }
    return out.items;
}

fn parseListStyle(value: []const u8) ?ListStyle {
    if (std.ascii.eqlIgnoreCase(value, "lower-latin")) return .lower_alpha;
    if (std.ascii.eqlIgnoreCase(value, "upper-latin")) return .upper_alpha;
    return keyword(ListStyle, value);
}

fn parseTextAlign(value: []const u8) ?TextAlign {
    const Keyword = enum { left, right, center, start, end, justify, _webkit_center };
    return switch (keyword(Keyword, value) orelse return null) {
        .left => .left,
        .right => .right,
        .start, .justify => .start,
        .end => .end,
        .center, ._webkit_center => .center,
    };
}

pub fn parseRule(value: []const u8, units: values.Units) ?Border {
    var result: Border = .{};
    var seen: [3]bool = @splat(false);
    var it: parser.ValueIterator = .{ .text = value };
    while (it.next()) |part| {
        const at: usize = if (parseBorderWidth(part, units)) |w| blk: {
            result.width = w;
            break :blk 0;
        } else if (parseBorderStyle(part)) |s| blk: {
            result.style = s;
            break :blk 1;
        } else blk: {
            if (!std.ascii.eqlIgnoreCase(part, "currentcolor")) result.color = color_mod.parse(part) orelse return null;
            break :blk 2;
        };
        if (seen[at]) return null;
        seen[at] = true;
    }
    return if (seen[0] or seen[1] or seen[2]) result else null;
}

pub fn parseBorderStyle(value: []const u8) ?BorderStyle {
    const Keyword = enum { none, hidden, solid, dashed, dotted, double, groove, ridge, inset, outset };
    return switch (keyword(Keyword, value) orelse return null) {
        .none, .hidden => .none,
        .dashed => .dashed,
        .dotted => .dotted,
        .double => .double,
        .solid, .groove, .ridge => .solid,
        .inset, .outset => .outset,
    };
}

pub fn parseBorderWidth(value: []const u8, units: values.Units) ?f32 {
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
    const Keyword = enum { auto, none, content, fit_content, min_content, max_content, fill_available };
    if (keyword(Keyword, if (std.ascii.startsWithIgnoreCase(value, "-webkit-")) value["-webkit-".len..] else value)) |k| return switch (k) {
        .auto, .none, .content, .fill_available => .auto,
        .min_content => .{ .intrinsic = .min_content },
        .max_content => .{ .intrinsic = .max_content },
        .fit_content => .{ .intrinsic = .fit_content },
    };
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

pub fn presentationalHints(arena: Allocator, node: *const Node) Allocator.Error![]const parser.Declaration {
    const e = node.element().?;
    if (e.attributes.items.len == 0 and e.tag != .bdi) return &.{};
    var out: std.ArrayList(parser.Declaration) = .empty;
    if (directions.of(node)) |is_rtl| try out.append(arena, .{ .property = .direction, .value = if (is_rtl) "rtl" else "ltr" });
    for (e.attributes.items) |a| {
        if (svgProperty(e, a.name)) |property| {
            try out.append(arena, .{ .property = property, .value = parser.trim(a.value) });
            continue;
        }
        if (std.mem.eql(u8, a.name, "lang") or std.mem.eql(u8, a.name, "xml:lang")) {
            try out.append(arena, .{ .property = .language, .value = parser.trim(a.value) });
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
                .table, .td, .th, .hr, .img, .svg => .width,
                else => continue,
            },
            .size => if (e.tag == .font) .font_size else continue,
            .face => if (e.tag == .font) .font_family else continue,
            .nowrap => .white_space,
            .height => if (e.tag == .img or e.tag == .svg) .height else continue,
            .hspace => continue,
        };
        const raw = parser.trim(a.value);
        const value: []const u8 = switch (name) {
            .size => legacyFontSize(raw) orelse continue,
            .nowrap => "nowrap",
            .width, .height => if (std.mem.endsWith(u8, raw, "%")) raw else try std.fmt.allocPrint(arena, "{s}px", .{raw}),
            .bgcolor, .color, .text => if (color_mod.parse(raw) == null) try std.fmt.allocPrint(arena, "#{s}", .{raw}) else raw,
            else => raw,
        };
        if (value.len > 0) try out.append(arena, .{ .property = property, .value = value });
    }
    for (out.items) |*d| d.has_var = std.mem.find(u8, d.value, "var(") != null;
    return out.items;
}

fn svgProperty(e: *const dom.Element, name: []const u8) ?Property {
    if (e.tag != .unknown and e.tag != .svg) return null;
    const property = Property.fromName(name) orelse return null;
    return switch (property) {
        .fill, .fill_opacity, .fill_rule, .stroke, .stroke_opacity, .stroke_width, .shape_rendering, .stop_color, .stop_opacity, .mask, .opacity, .color, .display, .visibility => property,
        else => null,
    };
}

fn legacyFontSize(value: []const u8) ?[]const u8 {
    const sizes = [_][]const u8{ "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large" };
    const n = std.fmt.parseInt(i32, value, 10) catch return null;
    const relative = value[0] == '+' or value[0] == '-';
    return sizes[@intCast(std.math.clamp(if (relative) 3 + n else n, 1, 7) - 1)];
}

const TestPage = struct {
    arena: Arena,
    doc: *dom.Document,
    styles: StyleMap,

    fn init(html: []const u8, css: []const u8) !*TestPage {
        const page = try std.testing.allocator.create(TestPage);
        page.arena = .init(std.testing.allocator);
        const arena = page.arena.allocator();
        page.doc = try @import("../html/TreeBuilder.zig").parse(arena, html);
        const ua = try parser.parseStylesheet(arena, "div,p{display:block} a:link{color:blue;text-decoration:underline}");
        const author = try parser.parseStylesheet(arena, css);
        page.styles = try computeStyles(arena, page.doc, .{ .user_agent = &ua, .author = &.{author} }, .{ .width = 800, .height = 600 });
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
