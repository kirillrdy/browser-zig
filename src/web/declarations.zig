const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("../Page.zig");
const loading = @import("loading.zig");
const geometry = @import("geometry.zig");
const css = @import("../css/style.zig");
const multicol = @import("../css/multicol.zig");
const parser = @import("../css/parser.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const tree = @import("tree.zig");
const nodes = @import("nodes.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;
const HostClass = js.object.HostClass;

const Item = struct { name: []const u8, value: []const u8, important: bool };

const Declarations = struct {
    node: *Node,
    pseudo: enum { none, before, after },
    computed: bool,
    text: ?[]const u8 = null,
    items: std.ArrayList(Item) = .empty,

    fn load(d: *Declarations) Allocator.Error!void {
        const text = d.node.attr("style") orelse "";
        if (d.text) |t| if (t.ptr == text.ptr and t.len == text.len) return;
        const a = b.pageOfNode(d.node).arena.allocator();
        d.items = .empty;
        d.text = text;
        var pos: usize = 0;
        while (pos < text.len) {
            const end = parser.scanTo(text, pos, ";");
            const part = text[pos..end];
            pos = end + 1;
            const colon = std.mem.findScalar(u8, part, ':') orelse continue;
            const name = parser.trim(part[0..colon]);
            var value = parser.trim(part[colon + 1 ..]);
            if (name.len == 0 or value.len == 0) continue;
            const important = std.ascii.endsWithIgnoreCase(value, "!important");
            if (important) value = parser.trim(value[0 .. value.len - "!important".len]);
            try d.put(a, if (std.mem.startsWith(u8, name, "--")) name else try std.ascii.allocLowerString(a, name), value, important);
        }
    }

    fn put(d: *Declarations, a: Allocator, name: []const u8, value: []const u8, important: bool) Allocator.Error!void {
        for (d.items.items) |*i| if (std.mem.eql(u8, i.name, name)) {
            i.value = value;
            i.important = important;
            return;
        };
        try d.items.append(a, .{ .name = name, .value = value, .important = important });
    }

    fn store(d: *Declarations) Error!void {
        const page = b.pageOfNode(d.node);
        var out: std.ArrayList(u8) = .empty;
        const a = b.scratch(page.engine.vm);
        for (d.items.items, 0..) |i, n| {
            if (n > 0) try out.append(a, ' ');
            try out.print(a, "{s}: {s}{s};", .{ i.name, i.value, if (i.important) " !important" else "" });
        }
        try tree.setAttribute(d.node, "style", out.items);
        d.text = d.node.attr("style");
    }

    fn find(d: *Declarations, name: []const u8) ?Item {
        for (d.items.items) |i| if (std.mem.eql(u8, i.name, name)) return i;
        return null;
    }

    fn read(d: *Declarations, vm: *Vm, wanted: []const u8) Error![]const u8 {
        const name = multicol.plainName(wanted);
        if (d.computed) return computedValue(vm, d.node, d.pseudo == .before, d.pseudo == .after, name);
        try d.load();
        if (d.find(name)) |i| return i.value;
        for ([_][]const u8{ "columns", "column-rule" }) |whole| if (std.mem.startsWith(u8, name, "column-")) if (d.find(whole)) |i| {
            if (try multicol.longhand(b.scratch(vm), whole, i.value, name)) |v| return v;
        };
        const sides = [_][]const u8{ "top", "right", "bottom", "left" };
        for ([_][]const u8{ "margin", "padding" }) |box| {
            if (!std.mem.startsWith(u8, name, box) or name.len <= box.len + 1) continue;
            for (sides, 0..) |side, n| if (std.mem.eql(u8, name[box.len + 1 ..], side)) {
                const whole = d.find(box) orelse return "";
                var parts: [4][]const u8 = undefined;
                var it: parser.ValueIterator = .{ .text = whole.value };
                var count: usize = 0;
                while (it.next()) |p| if (count < 4) {
                    parts[count] = p;
                    count += 1;
                };
                if (count == 0) return "";
                return switch (n) {
                    0 => parts[0],
                    1 => parts[if (count > 1) 1 else 0],
                    2 => parts[if (count > 2) 2 else 0],
                    else => parts[if (count > 3) 3 else if (count > 1) 1 else 0],
                };
            };
        }
        return "";
    }

    fn write(d: *Declarations, vm: *Vm, wanted: []const u8, value: []const u8, important: bool) Error!void {
        const name = multicol.plainName(wanted);
        if (d.computed) return b.throwDom(vm, "NoModificationAllowedError", "These styles are computed, and therefore the '{s}' property is read-only.", .{name});
        try d.load();
        const trimmed = parser.trim(value);
        if (trimmed.len == 0) {
            for (d.items.items, 0..) |i, n| if (std.mem.eql(u8, i.name, name)) {
                _ = d.items.orderedRemove(n);
                return d.store();
            };
            return;
        }
        if (!std.mem.startsWith(u8, name, "--")) {
            if (css.Property.fromName(name) != null) {
                if (!@import("../css/values.zig").isWideKeyword(trimmed) and !parser.supportsDeclaration(name, trimmed)) return;
            } else if (!isOther(name)) return;
        }
        if (d.find(name)) |i| if (std.mem.eql(u8, i.value, trimmed) and i.important == important) return;
        const page = b.pageOfNode(d.node);
        try d.put(page.arena.allocator(), try page.keep(name), try page.keep(trimmed), important);
        try d.store();
    }

    fn trace(o: *Object, h: *js.Heap) void {
        const d: *Declarations = @ptrCast(@alignCast(o.data.host.ptr.?));
        if (b.pageOfNode(d.node).window) |w| h.markCell(w);
    }

    fn finalize(o: *Object, gpa: Allocator) void {
        gpa.destroy(@as(*Declarations, @ptrCast(@alignCast(o.data.host.ptr.?))));
    }
};

const other_names = [_][]const u8{
    "transition",            "transition-property",   "transition-duration", "transition-delay",    "transition-timing-function", "animation",             "animation-name",
    "animation-duration",    "animation-delay",       "animation-fill-mode", "will-change",         "background-attachment",      "background-clip",       "background-origin",
    "clip",                  "clip-path",             "contain",             "container-type",      "content-visibility",         "font-stretch",          "hyphens",
    "isolation",             "line-break",            "mask",                "mix-blend-mode",      "overflow-anchor",            "perspective",           "quotes",
    "resize",                "scroll-behavior",       "scroll-snap-type",    "stroke-linecap",      "stroke-linejoin",            "stroke-miterlimit",     "stroke-dashoffset",
    "tab-size",              "table-layout",          "text-shadow",         "touch-action",        "word-spacing",               "writing-mode",          "zoom",
    "backface-visibility",   "backdrop-filter",       "caret-color",         "color-scheme",        "contain-intrinsic-size",     "rotate",                "scale",
    "offset",                "paint-order",           "stop-color",          "stop-opacity",        "vector-effect",              "grid",                  "grid-template",
    "grid-auto-columns",     "justify-items",         "justify-self",        "list-style-position", "list-style-image",           "text-decoration-style", "text-align-last",
    "background-position-x", "background-position-y", "object-position",     "overscroll-behavior", "text-size-adjust",           "tap-highlight-color",   "font-smoothing",
    "scrollbar-width",
};

fn isOther(name: []const u8) bool {
    const plain = if (std.mem.startsWith(u8, name, "-webkit-")) name[8..] else if (std.mem.startsWith(u8, name, "-moz-")) name[5..] else name;
    for (other_names) |n| if (std.mem.eql(u8, n, plain)) return true;
    return false;
}

fn propertyName(vm: *Vm, key: Value) Error!?[]const u8 {
    if (!key.isString()) return null;
    const engine = b.engineOf(vm);
    const entry = try engine.property_names.getOrPut(vm.gpa, key);
    if (entry.found_existing) return entry.value_ptr.*;
    entry.value_ptr.* = null;
    const raw = try b.string(vm, key);
    _ = try vm.root(key);
    if (std.mem.eql(u8, raw, "cssFloat")) {
        entry.value_ptr.* = "float";
        return "float";
    }
    var out: std.ArrayList(u8) = .empty;
    const a = engine.permanent.allocator();
    for (raw, 0..) |c, i| {
        if (std.ascii.isUpper(c)) {
            if (i == 0 and !std.mem.startsWith(u8, raw, "Webkit") and !std.mem.startsWith(u8, raw, "Moz")) return null;
            try out.append(a, '-');
            try out.append(a, std.ascii.toLower(c));
        } else {
            if (i == 0 and std.mem.startsWith(u8, raw, "webkit") and raw.len > 6 and std.ascii.isUpper(raw[6])) try out.append(a, '-');
            try out.append(a, c);
        }
    }
    if (css.Property.fromName(out.items) == null and !isOther(out.items)) return null;
    const result = (try engine.property_names.getOrPut(vm.gpa, key)).value_ptr;
    result.* = out.items;
    return out.items;
}

fn get(vm: *Vm, o: *Object, key: Value) Error!?Value {
    const d: *Declarations = @ptrCast(@alignCast(o.data.host.ptr.?));
    if (key.isInt()) {
        if (d.computed) return null;
        try d.load();
        const i: usize = @intCast(key.asInt());
        return if (i < d.items.items.len) try b.text(vm, d.items.items[i].name) else null;
    }
    const name = (try propertyName(vm, key)) orelse return null;
    return try b.text(vm, try d.read(vm, name));
}

fn set(vm: *Vm, o: *Object, key: Value, v: Value) Error!bool {
    const d: *Declarations = @ptrCast(@alignCast(o.data.host.ptr.?));
    const name = (try propertyName(vm, key)) orelse return false;
    try d.write(vm, name, if (v == .null) "" else try b.string(vm, v), false);
    return true;
}

const class: HostClass = .{ .name = "CSSStyleDeclaration", .get = get, .set = set, .trace = Declarations.trace, .finalize = Declarations.finalize };

fn make(vm: *Vm, page: *Page, value: Declarations) Error!Value {
    const d = try vm.gpa.create(Declarations);
    d.* = value;
    const o = try vm.newObjectWith(page.prototype(.CSSStyleDeclaration), .host);
    o.data = .{ .host = .{ .class = &class, .ptr = d } };
    return .object(o);
}

pub fn getStyle(vm: *Vm, c: *const Call) Error!Value {
    const node = try b.thisElement(vm, c);
    const page = b.pageOfNode(node);
    const wrapper = c.this.asObject();
    const key: Value = .symbol(page.engine.private[5]);
    if (wrapper.shape.find(key)) |e| return wrapper.slot(e.slot).*;
    const v = try make(vm, page, .{ .node = node, .pseudo = .none, .computed = false });
    try vm.define(wrapper, key, v, .method);
    return v;
}

pub fn setStyle(vm: *Vm, c: *const Call) Error!Value {
    try tree.setAttribute(try b.thisElement(vm, c), "style", try b.string(vm, c.arg(0)));
    return .undefined;
}

pub fn getComputedStyle(vm: *Vm, c: *const Call) Error!Value {
    const node = try b.argNode(vm, c, 0);
    if (node.data != .element) return vm.throwType("parameter 1 is not of type 'Element'.", .{});
    const pseudo = if (c.arg(1).isNullish()) "" else try b.string(vm, c.arg(1));
    return make(vm, b.pageOf(vm), .{ .node = node, .computed = true, .pseudo = if (std.mem.endsWith(u8, pseudo, "before")) .before else if (std.mem.endsWith(u8, pseudo, "after")) .after else .none });
}

fn this(vm: *Vm, c: *const Call) Error!*Declarations {
    return @ptrCast(@alignCast(b.hostPointer(c.this, &class) orelse return vm.throwType("Illegal invocation", .{})));
}

fn lowered(vm: *Vm, v: Value) Error![]const u8 {
    const name = try b.string(vm, v);
    return if (std.mem.startsWith(u8, name, "--")) name else std.ascii.allocLowerString(b.scratch(vm), name);
}

fn getPropertyValue(vm: *Vm, c: *const Call) Error!Value {
    return b.text(vm, try (try this(vm, c)).read(vm, try lowered(vm, c.arg(0))));
}

fn getPropertyPriority(vm: *Vm, c: *const Call) Error!Value {
    const d = try this(vm, c);
    if (d.computed) return vm.name(.empty);
    try d.load();
    const i = d.find(try lowered(vm, c.arg(0))) orelse return vm.name(.empty);
    return b.atom(vm, if (i.important) "important" else "");
}

fn setProperty(vm: *Vm, c: *const Call) Error!Value {
    const d = try this(vm, c);
    const priority = if (c.arg(2).isNullish()) "" else try b.string(vm, c.arg(2));
    try d.write(vm, try lowered(vm, c.arg(0)), if (c.arg(1) == .null) "" else try b.string(vm, c.arg(1)), std.ascii.eqlIgnoreCase(priority, "important"));
    return .undefined;
}

fn removeProperty(vm: *Vm, c: *const Call) Error!Value {
    const d = try this(vm, c);
    const name = try lowered(vm, c.arg(0));
    const old = try b.text(vm, try d.read(vm, name));
    try d.write(vm, name, "", false);
    return old;
}

fn getCssText(vm: *Vm, c: *const Call) Error!Value {
    const d = try this(vm, c);
    return if (d.computed) vm.name(.empty) else b.text(vm, d.node.attr("style") orelse "");
}

fn setCssText(vm: *Vm, c: *const Call) Error!Value {
    const d = try this(vm, c);
    if (!d.computed) try tree.setAttribute(d.node, "style", try b.string(vm, c.arg(0)));
    return .undefined;
}

fn getLength(vm: *Vm, c: *const Call) Error!Value {
    const d = try this(vm, c);
    if (d.computed) return .int(0);
    try d.load();
    return .int(@intCast(d.items.items.len));
}

fn getItem(vm: *Vm, c: *const Call) Error!Value {
    return (try get(vm, c.this.asObject(), .int(@intCast(@min(try vm.toUint32(c.arg(0)), std.math.maxInt(i32)))))) orelse vm.name(.empty);
}

fn keyword(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const out = try a.dupe(u8, name);
    std.mem.replaceScalar(u8, out, '_', '-');
    return out;
}

fn colorText(a: Allocator, c: css.Color) Allocator.Error![]const u8 {
    if (c.a == 255) return std.fmt.allocPrint(a, "rgb({d}, {d}, {d})", .{ c.r, c.g, c.b });
    const alpha = @round(@as(f64, @floatFromInt(c.a)) / 255 * 1000) / 1000;
    return std.fmt.allocPrint(a, "rgba({d}, {d}, {d}, {d})", .{ c.r, c.g, c.b, alpha });
}

fn px(a: Allocator, v: f32) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{d}px", .{@round(v * 1000) / 1000});
}

fn lengthText(a: Allocator, l: css.Length, auto: []const u8) Allocator.Error![]const u8 {
    return switch (l) {
        .intrinsic => |k| switch (k) {
            .min_content => "min-content",
            .max_content => "max-content",
            .fit_content => "fit-content",
        },
        .auto => auto,
        .value => |v| if (v.percent == 0) px(a, v.px) else if (v.px == 0) std.fmt.allocPrint(a, "{d}%", .{v.percent}) else std.fmt.allocPrint(a, "calc({d}% + {d}px)", .{ v.percent, v.px }),
    };
}

fn four(a: Allocator, parts: [4][]const u8) Allocator.Error![]const u8 {
    const eql = std.mem.eql;
    if (!eql(u8, parts[1], parts[3])) return std.fmt.allocPrint(a, "{s} {s} {s} {s}", .{ parts[0], parts[1], parts[2], parts[3] });
    if (!eql(u8, parts[0], parts[2])) return std.fmt.allocPrint(a, "{s} {s} {s}", .{ parts[0], parts[1], parts[2] });
    if (!eql(u8, parts[0], parts[1])) return std.fmt.allocPrint(a, "{s} {s}", .{ parts[0], parts[1] });
    return parts[0];
}

fn computedValue(vm: *Vm, node: *Node, before: bool, after: bool, name: []const u8) Error![]const u8 {
    const page = b.pageOfNode(node);
    const a = b.scratch(vm);
    const all = (try page.computedStyle(node)) orelse return "";
    const s = if (before) all.before orelse return "" else if (after) all.after orelse return "" else all.style;
    if (std.mem.startsWith(u8, name, "--")) return css.CustomProperties.get(s.custom, name) orelse "";
    const logical = css.Property.fromName(name) orelse {
        const defaults = [_][2][]const u8{ .{ "transition-duration", "0s" }, .{ "transition-delay", "0s" }, .{ "transition-property", "all" }, .{ "animation-name", "none" }, .{ "animation-duration", "0s" }, .{ "animation-delay", "0s" }, .{ "will-change", "auto" }, .{ "contain", "none" }, .{ "perspective", "none" }, .{ "clip-path", "none" }, .{ "word-spacing", "0px" }, .{ "tab-size", "8" }, .{ "writing-mode", "horizontal-tb" }, .{ "zoom", "1" }, .{ "container-type", "normal" }, .{ "backdrop-filter", "none" } };
        for (defaults) |d| if (std.mem.eql(u8, d[0], name)) return d[1];
        return "";
    };
    const property = logical.physical(s.is_rtl);
    const needs_box = switch (property) {
        .width, .height, .margin_top, .margin_right, .margin_bottom, .margin_left, .padding_top, .padding_right, .padding_bottom, .padding_left, .top, .left, .right, .bottom, .margin, .padding, .transform, .line_height => true,
        else => false,
    };
    const box = if (needs_box and !before and !after) try geometry.boxOf(page, node) else null;
    const reference = if (box) |x| x.width else 0;
    return switch (property) {
        .display => keyword(a, @tagName(s.display)),
        .color => colorText(a, s.color),
        .background_color, .background => colorText(a, s.background),
        .font_size => px(a, s.font_size),
        .font_weight => std.fmt.allocPrint(a, "{d}", .{s.font_weight}),
        .font_style => if (s.italic) "italic" else "normal",
        .font_family => s.font_family,
        .font => std.fmt.allocPrint(a, "{s}{d} {d}px {s}", .{ if (s.italic) "italic " else "", s.font_weight, s.font_size, s.font_family }),
        .line_height => switch (s.line_height) {
            .normal => "normal",
            .number => |n| px(a, n * s.font_size),
            .px => |v| px(a, v),
        },
        .text_align => @tagName(s.text_align),
        .text_decoration, .text_decoration_line => if (s.underline) "underline" else if (s.line_through) "line-through" else if (s.overline) "overline" else "none",
        .text_transform => @tagName(s.text_transform),
        .text_indent => lengthText(a, s.text_indent, "0px"),
        .white_space => keyword(a, @tagName(s.white_space)),
        .text_decoration_color => colorText(a, s.line_color orelse s.color),
        .text_decoration_thickness => if (s.line_thickness) |w| px(a, w) else "auto",
        .text_decoration_skip_ink => if (s.skip_ink) "auto" else "none",
        .text_underline_offset => if (s.underline_offset) |w| px(a, w) else "auto",
        .letter_spacing => if (s.letter_spacing == 0) "normal" else px(a, s.letter_spacing),
        .vertical_align => keyword(a, @tagName(s.vertical_align)),
        .visibility => if (s.visible) "visible" else "hidden",
        .list_style_type, .list_style => keyword(a, @tagName(s.list_style)),
        .box_sizing => if (s.border_box) "border-box" else "content-box",
        .width, .height => blk: {
            const x = box orelse break :blk lengthText(a, if (property == .width) s.width else s.height, "auto");
            if (s.display == .@"inline" and x.replaced == null) break :blk "auto";
            if (s.border_box) break :blk px(a, if (property == .width) x.width else x.height);
            const e = edgesOf(s, reference);
            break :blk px(a, if (property == .width) x.width - e[1] - e[3] else x.height - e[0] - e[2]);
        },
        .min_width => lengthText(a, s.min_width, "auto"),
        .min_height => lengthText(a, s.min_height, "auto"),
        .max_width => lengthText(a, s.max_width, "none"),
        .max_height => lengthText(a, s.max_height, "none"),
        .margin_top, .margin_right, .margin_bottom, .margin_left => px(a, s.margin[@backingInt(property) - @backingInt(css.Property.margin_top)].resolve(reference)),
        .padding_top, .padding_right, .padding_bottom, .padding_left => px(a, s.padding[@backingInt(property) - @backingInt(css.Property.padding_top)].resolve(reference)),
        .margin, .padding => blk: {
            const from = if (property == .margin) s.margin else s.padding;
            var parts: [4][]const u8 = undefined;
            for (&parts, from) |*p, l| p.* = try px(a, l.resolve(reference));
            break :blk four(a, parts);
        },
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width => px(a, s.border[@backingInt(property) - @backingInt(css.Property.border_top_width)].used()),
        .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => @tagName(s.border[@backingInt(property) - @backingInt(css.Property.border_top_style)].style),
        .border_top_color, .border_right_color, .border_bottom_color, .border_left_color => colorText(a, s.border[@backingInt(property) - @backingInt(css.Property.border_top_color)].color orelse s.color),
        .border_width => px(a, s.border[0].used()),
        .border_style => @tagName(s.border[0].style),
        .border_color => colorText(a, s.border[0].color orelse s.color),
        .border, .border_top => std.fmt.allocPrint(a, "{d}px {s} {s}", .{ s.border[0].used(), @tagName(s.border[0].style), try colorText(a, s.border[0].color orelse s.color) }),
        .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => lengthText(a, s.radius[@backingInt(property) - @backingInt(css.Property.border_top_left_radius)], "0px"),
        .border_radius => lengthText(a, s.radius[0], "0px"),
        .background_image => if (s.background_image) |u| std.fmt.allocPrint(a, "url(\"{s}\")", .{u}) else "none",
        .overflow_x => @tagName(s.overflow[0]),
        .overflow_y => @tagName(s.overflow[1]),
        .overflow => if (s.overflow[0] == s.overflow[1]) @tagName(s.overflow[0]) else std.fmt.allocPrint(a, "{s} {s}", .{ @tagName(s.overflow[0]), @tagName(s.overflow[1]) }),
        .float => @tagName(s.float),
        .clear => @tagName(s.clear),
        .position => @tagName(s.position),
        .top, .right, .bottom, .left => lengthText(a, s.inset[@backingInt(property) - @backingInt(css.Property.top)], "auto"),
        .flex_direction => keyword(a, @tagName(s.flex_direction)),
        .flex_wrap => keyword(a, @tagName(s.flex_wrap)),
        .flex_grow => std.fmt.allocPrint(a, "{d}", .{s.flex_grow}),
        .flex_shrink => std.fmt.allocPrint(a, "{d}", .{s.flex_shrink}),
        .flex_basis => lengthText(a, s.flex_basis, "auto"),
        .justify_content => keyword(a, @tagName(s.justify_content)),
        .align_items => keyword(a, @tagName(s.align_items)),
        .align_self => keyword(a, @tagName(s.align_self)),
        .justify_items => keyword(a, @tagName(s.justify_items)),
        .justify_self => keyword(a, @tagName(s.justify_self)),
        .align_content => keyword(a, @tagName(s.align_content)),
        .row_gap => lengthText(a, s.gap[0], "normal"),
        .column_gap => lengthText(a, s.gap[1], "normal"),
        .columns, .column_count, .column_width => multicolText(a, s, property),
        .column_fill => if (s.column_fill_auto) "auto" else "balance",
        .column_span => if (s.column_span_all) "all" else "none",
        .column_rule_width => px(a, if (s.column_rule.width > 0) @max(1, @floor(s.column_rule.width)) else 0),
        .column_rule_style => @tagName(s.column_rule.style),
        .column_rule_color => colorText(a, s.column_rule.color orelse s.color),
        .column_rule => std.fmt.allocPrint(a, "{d}px {s} {s}", .{ s.column_rule.used(), @tagName(s.column_rule.style), try colorText(a, s.column_rule.color orelse s.color) }),
        .break_before, .page_break_before, .column_break_before => breakText(a, property, s.break_before),
        .break_after, .page_break_after, .column_break_after => breakText(a, property, s.break_after),
        .break_inside, .page_break_inside, .column_break_inside => breakText(a, property, s.break_inside),
        .orphans => std.fmt.allocPrint(a, "{d}", .{s.orphans}),
        .widows => std.fmt.allocPrint(a, "{d}", .{s.widows}),
        .opacity => std.fmt.allocPrint(a, "{d}", .{s.opacity}),
        .z_index => if (s.z_index) |z| std.fmt.allocPrint(a, "{d}", .{z}) else "auto",
        .transform => blk: {
            if (s.transform.len == 0) break :blk "none";
            const t = @import("../layout.zig").matrixOf(s, reference, if (box) |x| x.height else 0);
            break :blk std.fmt.allocPrint(a, "matrix({d}, {d}, {d}, {d}, {d}, {d})", .{ t.a, t.b, t.c, t.d, t.e, t.f });
        },
        .cursor => keyword(a, @tagName(s.cursor)),
        .pointer_events => if (s.pointer_events) "auto" else "none",
        .order => std.fmt.allocPrint(a, "{d}", .{s.order}),
        .direction => if (s.is_rtl) "rtl" else "ltr",
        .unicode_bidi => keyword(a, @tagName(s.unicode_bidi)),
        .font_synthesis => if (s.synthesis.weight and s.synthesis.style) "weight style small-caps" else if (s.synthesis.weight) "weight small-caps" else if (s.synthesis.style) "style small-caps" else "small-caps",
        .font_synthesis_weight => if (s.synthesis.weight) "auto" else "none",
        .font_synthesis_style => if (s.synthesis.style) "auto" else "none",
        .font_variant => s.variant.wholeText(a),
        .font_variant_ligatures => s.variant.text(a, .ligatures),
        .font_variant_caps => s.variant.text(a, .caps),
        .font_variant_numeric => s.variant.text(a, .numeric),
        .font_variant_east_asian => s.variant.text(a, .east_asian),
        .font_variant_position => s.variant.text(a, .position),
        .font_kerning => @tagName(s.variant.kerning),
        .font_feature_settings => if (s.feature_settings.len == 0) "normal" else s.feature_settings,
        .text_rendering => if (s.variant.fast) "optimizespeed" else "auto",
        .user_select => if (s.selectable) "auto" else "none",
        .text_anchor => @tagName(s.text_anchor),
        .fill, .stroke => switch (if (property == .fill) s.fill else s.stroke) {
            .none => "none",
            .current => colorText(a, s.color),
            .color => |c| colorText(a, c),
            .server => |r| std.fmt.allocPrint(a, "url(\"#{s}\")", .{r.id}),
        },
        .stroke_width => px(a, s.stroke_width),
        .fill_opacity => std.fmt.allocPrint(a, "{d}", .{s.fill_opacity}),
        .content => "normal",
        .box_shadow => "none",
        .filter => "none",
        else => "",
    };
}

fn multicolText(a: Allocator, s: *const css.Style, property: css.Property) Allocator.Error![]const u8 {
    const count = if (s.column_count == 0) "auto" else try std.fmt.allocPrint(a, "{d}", .{s.column_count});
    const width = if (s.column_width) |w| try px(a, w) else "auto";
    if (property == .column_count or (property == .columns and s.column_width == null)) return count;
    if (property == .column_width or s.column_count == 0) return width;
    return std.fmt.allocPrint(a, "{s} {s}", .{ width, count });
}

fn breakText(a: Allocator, property: css.Property, v: multicol.Break) Allocator.Error![]const u8 {
    return switch (property) {
        .page_break_before, .page_break_after, .page_break_inside => switch (v) {
            .page => "always",
            .auto, .avoid, .left, .right => @tagName(v),
            else => "",
        },
        .column_break_before, .column_break_after, .column_break_inside => switch (v) {
            .column => "always",
            .auto => "auto",
            .avoid, .avoid_column => "avoid",
            else => "",
        },
        else => keyword(a, @tagName(v)),
    };
}

fn edgesOf(s: *const css.Style, width: f32) [4]f32 {
    var v: [4]f32 = undefined;
    for (&v, s.border, s.padding) |*e, border, padding| e.* = border.used() + padding.resolve(width);
    return v;
}

pub const Sheet = struct {
    text: []const u8 = "",
    parsed: ?*const parser.Stylesheet = null,
    rules: std.ArrayList([]const u8) = .empty,
    split: bool = false,
    disabled: bool = false,
    unused: bool = false,
    page: *Page,
    owner: ?*Node = null,
    object: ?*Object = null,
    media: []const u8 = "",
    base_url: ?[]const u8 = null,
    imported: std.ArrayList(*Sheet) = .empty,
    resource: ?*@import("Engine.zig").Resource = null,

    fn changed(s: *Sheet) void {
        if (!s.unused) s.page.sheetsChanged();
    }

    pub fn setText(s: *Sheet, text: []const u8) void {
        s.text = text;
        s.parsed = null;
        s.split = false;
        s.resource = null;
        s.imported = .empty;
    }

    pub fn ensure(s: *Sheet) Allocator.Error!*const parser.Stylesheet {
        if (s.parsed) |p| return p;
        if (s.resource) |r| if (s.media.len == 0) {
            const p = r.sheet orelse blk: {
                const ra = r.arena.allocator();
                const p = try ra.create(parser.Stylesheet);
                p.* = try parser.parseStylesheet(ra, try loading.absoluteUrls(ra, s.text, r.url()));
                r.sheet = p;
                break :blk p;
            };
            s.parsed = p;
            try loading.loadImports(s, p);
            return p;
        };
        const a = s.page.arena.allocator();
        const p = try a.create(parser.Stylesheet);
        const text = if (s.base_url) |base| try loading.absoluteUrls(a, s.text, base) else s.text;
        p.* = try parser.parseWithMedia(a, text, s.media);
        s.parsed = p;
        try loading.loadImports(s, p);
        return p;
    }

    fn ensureRules(s: *Sheet) Allocator.Error!void {
        if (s.split) return;
        s.split = true;
        s.rules = .empty;
        const a = s.page.arena.allocator();
        const text = try parser.stripComments(a, s.text);
        var pos: usize = 0;
        while (true) {
            while (pos < text.len and (std.ascii.isWhitespace(text[pos]) or text[pos] == '}' or text[pos] == ';')) pos += 1;
            if (pos >= text.len) return;
            const start = pos;
            const open = parser.scanTo(text, pos, if (text[pos] == '@') "{;" else "{");
            if (open >= text.len) return;
            pos = if (text[open] == ';') open + 1 else @min(parser.scanTo(text, open + 1, "}") + 1, text.len);
            try s.rules.append(a, text[start..pos]);
        }
    }

    fn joinRules(s: *Sheet) Allocator.Error!void {
        s.text = try std.mem.join(s.page.arena.allocator(), "\n", s.rules.items);
        s.parsed = null;
        s.changed();
    }
};

const sheet_class: HostClass = .{ .name = "CSSStyleSheet", .trace = traceSheet };

fn traceSheet(o: *Object, h: *js.Heap) void {
    const s: *Sheet = @ptrCast(@alignCast(o.data.host.ptr.?));
    if (s.page.window) |w| h.markCell(w);
}

pub fn sheetObject(vm: *Vm, s: *Sheet) Error!Value {
    if (s.object) |o| return .object(o);
    const o = try vm.newObjectWith(s.page.prototype(.CSSStyleSheet), .platform);
    o.data = .{ .host = .{ .class = &sheet_class, .ptr = s } };
    s.object = o;
    try s.page.wrappers.append(s.page.arena.allocator(), o);
    return .object(o);
}

pub fn sheetFrom(v: Value) ?*Sheet {
    return @ptrCast(@alignCast(b.hostPointer(v, &sheet_class) orelse return null));
}

pub fn constructSheet(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return vm.throwType("Illegal constructor", .{});
    const page = b.pageOf(vm);
    const s = try page.arena.allocator().create(Sheet);
    s.* = .{ .page = page, .unused = true };
    return sheetObject(vm, s);
}

fn thisSheet(vm: *Vm, c: *const Call) Error!*Sheet {
    return sheetFrom(c.this) orelse vm.throwType("Illegal invocation", .{});
}

fn cssRules(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisSheet(vm, c);
    try s.ensureRules();
    const list = try vm.newArray(&.{});
    for (s.rules.items) |text| {
        const is_style = text[0] != '@';
        const o = try vm.newObjectWith(s.page.prototype(if (is_style) .CSSStyleRule else .CSSRule), .object);
        try vm.putNamed(o, "cssText", try b.text(vm, text));
        try vm.putNamed(o, "type", .int(if (is_style) 1 else 4));
        if (is_style) try vm.putNamed(o, "selectorText", try b.text(vm, parser.trim(text[0 .. std.mem.findScalar(u8, text, '{') orelse text.len])));
        try vm.putNamed(o, "parentStyleSheet", c.this);
        try list.push(&vm.heap, .object(o));
    }
    try vm.define(list, try vm.keyFrom("item"), .object(try vm.newNative(try vm.keyFrom("item"), listItem, .{ .length = 1 })), .method);
    return .object(list);
}

fn listItem(vm: *Vm, c: *const Call) Error!Value {
    const v = try vm.get(c.this, try vm.toKey(c.arg(0)));
    return if (v == .undefined) .null else v;
}

fn insertRule(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisSheet(vm, c);
    const text = try s.page.arena.allocator().dupe(u8, try b.argString(vm, c, 0));
    const append = c.native().magic == 1;
    if (s.split or !append) {
        try s.ensureRules();
        const at: usize = if (append) s.rules.items.len else try vm.toUint32(c.arg(1));
        if (at > s.rules.items.len) return b.throwDom(vm, "IndexSizeError", "The index provided is larger than the maximum index.", .{});
        try s.rules.insert(s.page.arena.allocator(), at, text);
        try s.joinRules();
        return .int(@intCast(at));
    }
    s.setText(try std.mem.concat(s.page.arena.allocator(), u8, &.{ s.text, "\n", text }));
    s.changed();
    return .int(0);
}

fn deleteRule(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisSheet(vm, c);
    try s.ensureRules();
    const at = try vm.toUint32(c.arg(0));
    if (at >= s.rules.items.len) return b.throwDom(vm, "IndexSizeError", "The index provided is larger than the maximum index.", .{});
    _ = s.rules.orderedRemove(at);
    try s.joinRules();
    return .undefined;
}

fn replaceSync(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisSheet(vm, c);
    s.setText(try s.page.arena.allocator().dupe(u8, try b.argString(vm, c, 0)));
    s.changed();
    if (c.native().magic == 0) return .undefined;
    const p = try js.promise.new(vm);
    try js.promise.resolve(vm, p, c.this);
    return .object(p);
}

fn getDisabled(vm: *Vm, c: *const Call) Error!Value {
    return .boolean((try thisSheet(vm, c)).disabled);
}

fn setDisabled(vm: *Vm, c: *const Call) Error!Value {
    const s = try thisSheet(vm, c);
    s.disabled = c.arg(0).truthy();
    s.changed();
    return .undefined;
}

fn getOwner(vm: *Vm, c: *const Call) Error!Value {
    return b.wrapOptional((try thisSheet(vm, c)).owner);
}

fn getAdopted(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const wrapper = c.this.asObject();
    const key: Value = .symbol(b.pageOfNode(n).engine.private[6]);
    if (wrapper.shape.find(key)) |e| return wrapper.slot(e.slot).*;
    const list = try vm.newArray(&.{});
    try vm.define(wrapper, key, .object(list), .method);
    return .object(list);
}

fn setAdopted(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const page = b.pageOfNode(n);
    const a = page.arena.allocator();
    const list = try vm.toObject(c.arg(0));
    const count = try vm.lengthOf(list);
    const sheets = try a.create(std.ArrayList(*Sheet));
    sheets.* = .empty;
    const copy = try vm.newArray(&.{});
    for (0..count) |i| {
        const v = try vm.get(c.arg(0), .int(@intCast(i)));
        const sheet = sheetFrom(v) orelse return vm.throwType("Failed to convert value to 'CSSStyleSheet'.", .{});
        sheet.unused = false;
        try sheets.append(a, sheet);
        try copy.push(&vm.heap, v);
    }
    (try n.ensureState()).adopted = sheets;
    try vm.define(c.this.asObject(), .symbol(page.engine.private[6]), .object(copy), .method);
    page.sheetsChangedAt(n);
    return .undefined;
}

fn styleSheets(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const page = b.pageOfNode(n);
    const list = try vm.newArray(&.{});
    var it: ?*Node = n;
    while (it) |x| : (it = x.following(n)) if (try loading.sheetOf(page, x)) |s| try list.push(&vm.heap, try sheetObject(vm, s));
    return .object(list);
}

pub fn elementSheet(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    if (!n.isConnected()) return .null;
    return sheetObject(vm, (try loading.sheetOf(b.pageOfNode(n), n)) orelse return .null);
}

pub fn install(vm: *Vm, page: *Page) Error!void {
    try nodes.method(vm, page, .CSSStyleDeclaration, "getPropertyValue", getPropertyValue, 1, 0);
    try nodes.method(vm, page, .CSSStyleDeclaration, "getPropertyPriority", getPropertyPriority, 1, 0);
    try nodes.method(vm, page, .CSSStyleDeclaration, "setProperty", setProperty, 2, 0);
    try nodes.method(vm, page, .CSSStyleDeclaration, "removeProperty", removeProperty, 1, 0);
    try nodes.method(vm, page, .CSSStyleDeclaration, "item", getItem, 1, 0);
    try nodes.accessor(vm, page, .CSSStyleDeclaration, "cssText", getCssText, setCssText, 0);
    try nodes.accessor(vm, page, .CSSStyleDeclaration, "length", getLength, null, 0);
    try nodes.accessor(vm, page, .CSSStyleSheet, "cssRules", cssRules, null, 0);
    try nodes.accessor(vm, page, .CSSStyleSheet, "rules", cssRules, null, 0);
    try nodes.accessor(vm, page, .CSSStyleSheet, "disabled", getDisabled, setDisabled, 0);
    try nodes.accessor(vm, page, .CSSStyleSheet, "ownerNode", getOwner, null, 0);
    try nodes.method(vm, page, .CSSStyleSheet, "insertRule", insertRule, 1, 0);
    try nodes.method(vm, page, .CSSStyleSheet, "addRule", insertRule, 1, 1);
    try nodes.method(vm, page, .CSSStyleSheet, "deleteRule", deleteRule, 1, 0);
    try nodes.method(vm, page, .CSSStyleSheet, "replaceSync", replaceSync, 1, 0);
    try nodes.method(vm, page, .CSSStyleSheet, "replace", replaceSync, 1, 1);
    for ([_]@import("interfaces.zig").Interface{ .Document, .ShadowRoot }) |i| {
        try nodes.accessor(vm, page, i, "adoptedStyleSheets", getAdopted, setAdopted, 0);
        try nodes.accessor(vm, page, i, "styleSheets", styleSheets, null, 0);
    }
}
