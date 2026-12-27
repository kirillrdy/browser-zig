const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const css = @import("../css/style.zig");
const Style = css.Style;
const Computed = css.Computed;
const Image = @import("../Image.zig");
const svg = @import("../image/svg.zig");
const layout = @import("../layout.zig");
const Box = layout.Box;
const Inline = layout.Inline;
const Origin = layout.Origin;
const Marker = layout.Marker;
const Replaced = layout.Replaced;
const tables = @import("table.zig");
const sizes = @import("sizes.zig");
const multicol = @import("columns.zig");
const paragraphs = @import("paragraphs.zig");
const snap = sizes.snap;

const Builder = @This();

arena: Allocator,
images: *const Image.Store,
viewport: css.Viewport,
generation: u32,

const Contents = struct {
    style: *const Style,
    blocks: std.ArrayList(*Box) = .empty,
    run: std.ArrayList(Inline) = .empty,
    open: std.ArrayList(Origin) = .empty,
};

pub fn boxOf(node: *const Node, generation: u32) ?*Box {
    if (node.box_generation != generation) return null;
    return @ptrCast(@alignCast(node.box orelse return null));
}

fn setBox(b: *Builder, node: *Node, box: ?*Box) void {
    node.box = box;
    node.box_generation = b.generation;
}

fn computedOf(node: *const Node) ?*const Computed {
    return @ptrCast(@alignCast(node.computed orelse return null));
}

fn newBox(b: *Builder, node: ?*Node, style: *const Style) Allocator.Error!*Box {
    const box = try b.arena.create(Box);
    box.* = .{ .node = node, .style = style, .clip = style.clip };
    if (style.background_image) |url| box.background_image = try b.images.find(b.arena, url);
    return box;
}

fn adopt(box: *Box, child: *Box) void {
    child.parent = box;
    if (child.has_floats and !child.isIndependent()) box.has_floats = true;
    if (child.isOut() or child.has_positioned) box.has_positioned = true;
    if (child.isLayer() or child.has_layers) box.has_layers = true;
    if (multicol.containsBreak(child) and !child.isOut()) box.has_breaks = true;
    if (child.wants_height or usesHeight(child.style) or child.table != null) box.wants_height = true;
}

fn usesHeight(s: *const Style) bool {
    for ([_]css.Length{ s.height, s.min_height, s.max_height, s.inset[0], s.inset[2], s.flex_basis }) |v| if (v == .value and v.value.percent != 0) return true;
    return switch (s.display) {
        .grid, .inline_grid => true,
        else => false,
    };
}

fn finish(b: *Builder, box: *Box, contents: *Contents) Allocator.Error!void {
    if (contents.blocks.items.len > 0 or layout.isFlexible(box.style)) {
        try b.flushRun(contents);
        box.children = contents.blocks.items;
        for (box.children) |c| adopt(box, c);
        return;
    }
    const absolutes = try b.absolutesOf(contents.run.items);
    box.inlines = try b.finishRun(contents);
    if (box.inlines.len == 0) box.children = absolutes;
    for (box.children) |c| adopt(box, c);
    adoptInlines(box);
}

fn adoptInlines(box: *Box) void {
    for (box.inlines) |i| switch (i) {
        .float => |c| {
            box.has_floats = true;
            adopt(box, c);
        },
        .box, .absolute => |c| adopt(box, c),
        else => {},
    };
}

fn absolutesOf(b: *Builder, items: []const Inline) Allocator.Error![]const *Box {
    var out: std.ArrayList(*Box) = .empty;
    for (items) |i| if (i == .absolute) try out.append(b.arena, i.absolute);
    return out.items;
}

pub fn block(b: *Builder, node: *Node, style: *const Style) Allocator.Error!*Box {
    if (!node.dirty.layout) if (boxOf(node, b.generation)) |old| if ((old.own_style orelse old.style) == style) return old;
    node.dirty.layout = false;
    const box = try b.newBox(node, style);
    b.setBox(node, box);
    box.replaced = try b.replaced(node, style);
    if (box.replaced != null) return box;
    if (style.display == .table or style.display == .inline_table) {
        try b.table(box, node, style);
        return box;
    }
    var contents: Contents = .{ .style = style };
    if (!try b.standIn(&contents, node, style)) try b.children(&contents, node, style);
    try b.finish(box, &contents);
    return box;
}

fn children(b: *Builder, out: *Contents, node: *Node, style: *const Style) Allocator.Error!void {
    const computed = computedOf(node) orelse return;
    if (computed.before) |s| try b.pseudoElement(out, node, s);
    var parts: ?TableBuilder = null;
    var ordinal: i32 = if (node.attr("start")) |s| std.fmt.parseInt(i32, s, 10) catch 1 else 1;
    var it = node.flatChildren();
    while (it.next()) |c| {
        if (isTablePart(c)) {
            if (parts == null) {
                const table_style = try b.arena.create(Style);
                table_style.* = .inherit(style);
                table_style.display = .table;
                parts = .{ .b = b, .style = table_style };
            }
            try parts.?.part(c, null);
            continue;
        }
        if (parts != null) {
            const is_space = c.data == .text and std.mem.findNone(u8, c.data.text.items, " \t\r\n\x0c") == null;
            if (is_space or c.data == .comment) continue;
            try b.endParts(out, &parts);
        }
        switch (c.data) {
            .text => |text| {
                c.dirty.layout = false;
                if (text.items.len > 0) try out.run.append(b.arena, .{ .text = .{
                    .text = text.items,
                    .origin = .{ .node = c, .style = style },
                } });
            },
            .element => |e| {
                const s = (computedOf(c) orelse continue).style;
                if (s.display == .none) continue;
                if (s.display == .contents) {
                    c.dirty.layout = false;
                    b.setBox(c, null);
                    try b.children(out, c, s);
                    continue;
                }
                if (e.tag == .br) {
                    c.dirty.layout = false;
                    b.setBox(c, null);
                    try out.run.append(b.arena, .{ .line_break = .{ .node = c, .style = s } });
                    continue;
                }
                if (s.position == .absolute or s.position == .fixed) {
                    const box = try b.block(c, s);
                    if (layout.isFlexible(out.style)) try out.blocks.append(b.arena, box) else try out.run.append(b.arena, .{ .absolute = box });
                    continue;
                }
                if (s.float != .none) {
                    try out.run.append(b.arena, .{ .float = try b.block(c, s) });
                    continue;
                }
                switch (s.display) {
                    .none, .contents => unreachable,
                    .@"inline" => if (try b.replaced(c, s) != null) {
                        try out.run.append(b.arena, .{ .box = try b.block(c, s) });
                    } else {
                        c.dirty.layout = false;
                        b.setBox(c, null);
                        try b.inlineElement(out, c, s);
                    },
                    .inline_block, .inline_flex, .inline_grid, .inline_table => try out.run.append(b.arena, .{ .box = try b.block(c, s) }),
                    else => {
                        try b.flushRun(out);
                        const box = try b.block(c, s);
                        if (s.display == .list_item) {
                            if (c.attr("value")) |v| ordinal = std.fmt.parseInt(i32, v, 10) catch ordinal;
                            box.marker = try listMarker(b.arena, s.list_style, ordinal);
                            ordinal +|= 1;
                        }
                        try out.blocks.append(b.arena, box);
                    },
                }
            },
            else => {},
        }
    }
    try b.endParts(out, &parts);
    if (computed.after) |s| try b.pseudoElement(out, node, s);
}

fn endParts(b: *Builder, out: *Contents, parts: *?TableBuilder) Allocator.Error!void {
    const t = if (parts.*) |*t| t else return;
    try b.flushRun(out);
    const box = try b.newBox(null, t.style);
    try t.finish(box);
    try out.blocks.append(b.arena, box);
    parts.* = null;
}

fn pseudoElement(b: *Builder, out: *Contents, node: *Node, style: *const Style) Allocator.Error!void {
    const text = [_]Inline{.{ .text = .{ .text = style.content.?, .origin = .{ .node = node, .style = style } } }};
    const is_out = style.position == .absolute or style.position == .fixed;
    if (style.display == .@"inline" and !is_out and style.float == .none) {
        const origin: Origin = .{ .node = node, .style = style };
        try b.edge(out, origin, true);
        try out.run.appendSlice(b.arena, &text);
        try b.edge(out, origin, false);
        return;
    }
    var contents: Contents = .{ .style = style };
    if (style.content.?.len > 0) try contents.run.appendSlice(b.arena, &text);
    const box = try b.newBox(node, style);
    box.is_pseudo = true;
    try b.finish(box, &contents);
    if (is_out) {
        if (layout.isFlexible(out.style)) try out.blocks.append(b.arena, box) else try out.run.append(b.arena, .{ .absolute = box });
        return;
    }
    if (style.float != .none) return out.run.append(b.arena, .{ .float = box });
    switch (style.display) {
        .inline_block, .inline_flex, .inline_grid, .inline_table => try out.run.append(b.arena, .{ .box = box }),
        else => {
            try b.flushRun(out);
            try out.blocks.append(b.arena, box);
        },
    }
}

fn inlineElement(b: *Builder, out: *Contents, node: *Node, style: *const Style) Allocator.Error!void {
    const origin: Origin = .{ .node = node, .style = style };
    try b.edge(out, origin, true);
    try out.open.append(b.arena, origin);
    if (!try b.standIn(out, node, style)) try b.children(out, node, style);
    _ = out.open.pop();
    try b.edge(out, origin, false);
}

fn edge(b: *Builder, out: *Contents, origin: Origin, before: bool) Allocator.Error!void {
    const side: css.Side = if (before != origin.style.is_rtl) .left else .right;
    const edges: sizes.Edges = .init(origin.style, 0);
    try out.run.append(b.arena, .{ .edge = .{
        .margin = snap(origin.style.margin[@backingInt(side)].resolve(0)),
        .painted = if (side == .left) edges.left else edges.right,
        .before = before,
        .origin = origin,
    } });
}

fn replaced(b: *Builder, node: *Node, style: *const Style) Allocator.Error!?Replaced {
    const eql = std.ascii.eqlIgnoreCase;
    switch (node.tag() orelse .unknown) {
        .img => {
            const url = Image.sourceOf(node, b.viewport) orelse return if (node.attr("alt") == null) .{ .natural = .{ .width = 0, .height = 0 }, .content = .missing } else null;
            const image = try b.images.find(b.arena, url) orelse return if (node.attr("alt") == null or node.attr("width") != null) .{ .natural = .{ .width = 0, .height = 0 }, .content = .missing } else null;
            return .{ .natural = image.natural, .content = .{ .image = image } };
        },
        .svg => return .{ .natural = svg.naturalSize(node), .content = .{ .svg = .{ .root = node } } },
        .canvas => {
            const size = @import("../web/canvas.zig").sizeOf(node);
            const width: f32 = @floatFromInt(size[0]);
            const height: f32 = @floatFromInt(size[1]);
            return .{ .natural = .{ .width = width, .height = height, .ratio = if (height > 0) width / height else null }, .content = .{ .canvas = node } };
        },
        .video => return .{ .natural = @import("../web/media.zig").naturalSize(node), .content = .{ .video = node } },
        .iframe => return .{ .natural = .{ .width = attributeSize(node, "width") orelse 300, .height = attributeSize(node, "height") orelse 150 }, .content = .{ .frame = node } },
        .progress, .meter => {
            if (style.appearance_none) return null;
            const wide: f32 = if (node.isTag(.progress)) 10 else 5;
            return .{ .natural = .{ .width = wide * style.font_size, .height = style.font_size }, .content = .{ .gauge = node } };
        },
        .input => {
            if (style.appearance_none) return null;
            const kind = node.attr("type") orelse return null;
            if (eql(kind, "checkbox") or eql(kind, "radio")) return .{ .natural = .{ .width = 13, .height = 13 }, .content = .{ .check = node } };
            if (eql(kind, "range")) return .{ .natural = .{ .width = 129, .height = 16 }, .content = .{ .range = node } };
            return null;
        },
        else => return null,
    }
}

fn attributeSize(node: *const Node, name: []const u8) ?f32 {
    const text = std.mem.trim(u8, node.attr(name) orelse return null, " px");
    return std.fmt.parseFloat(f32, text) catch null;
}

fn standIn(b: *Builder, out: *Contents, node: *Node, style: *const Style) Allocator.Error!bool {
    const forms = @import("../web/forms.zig");
    var used = style;
    const text: []const u8 = switch (node.tag() orelse .unknown) {
        .img => node.attr("alt") orelse "",
        .input, .textarea => blk: {
            const is_area = node.isTag(.textarea);
            const kind: forms.InputType = if (is_area) .text else forms.inputType(node);
            if (kind == .checkbox or kind == .radio) return true;
            const value = try forms.valueOf(b.arena, node);
            if (value.len > 0) break :blk if (kind == .password) try passwordText(b.arena, value) else value;
            if (kind == .submit) break :blk if (node.attr("value") == null) "Submit" else "";
            if (kind == .reset) break :blk if (node.attr("value") == null) "Reset" else "";
            if (kind == .file) break :blk "No file chosen";
            if (node.attr("placeholder")) |p| if (p.len > 0) {
                if (computedOf(node)) |c| used = c.placeholder orelse style;
                break :blk p;
            };
            break :blk "\u{200b}";
        },
        .select => blk: {
            var label: std.ArrayList(u8) = .empty;
            if (forms.selectedOption(node)) |n| try n.appendTextContent(b.arena, &label);
            const trimmed = std.mem.trim(u8, label.items, " \t\r\n");
            break :blk if (style.appearance_none) trimmed else try std.fmt.allocPrint(b.arena, "{s} \u{25be}", .{trimmed});
        },
        else => return false,
    };
    if (text.len > 0) try out.run.append(b.arena, .{ .text = .{ .text = text, .origin = .{ .node = node, .style = used } } });
    return true;
}

fn passwordText(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |c| if (c & 0xC0 != 0x80) try out.appendSlice(arena, "\u{2022}");
    return out.items;
}

fn flushRun(b: *Builder, out: *Contents) Allocator.Error!void {
    const absolutes = try b.absolutesOf(out.run.items);
    var i = out.open.items.len;
    while (i > 0) {
        i -= 1;
        try out.run.append(b.arena, .{ .edge = .{ .margin = 0, .painted = 0, .before = false, .cut = true, .origin = out.open.items[i] } });
    }
    const items = try b.finishRun(out);
    for (out.open.items) |origin| {
        try out.run.append(b.arena, .{ .edge = .{ .margin = 0, .painted = 0, .before = true, .cut = true, .origin = origin } });
    }
    if (items.len == 0) return out.blocks.appendSlice(b.arena, absolutes);
    const style = try b.arena.create(Style);
    style.* = .inherit(out.style);
    style.display = .block;
    const box = try b.arena.create(Box);
    box.* = .{ .node = null, .style = style, .inlines = items };
    adoptInlines(box);
    try out.blocks.append(b.arena, box);
}

fn finishRun(b: *Builder, out: *Contents) Allocator.Error![]Inline {
    const items = out.run.items;
    out.run = .empty;
    var after_space = true;
    var visible = false;
    for (items) |*item| switch (item.*) {
        .text => |*t| {
            const ws = t.origin.style.white_space;
            t.origin.node.dirty.lead = after_space;
            t.text = try processText(b.arena, t.text, t.origin.style, &after_space);
            if (t.text.len > 0 and (!ws.collapses() or std.mem.findNone(u8, t.text, " ") != null)) visible = true;
        },
        .line_break => {
            after_space = true;
            visible = true;
        },
        .box => {
            after_space = false;
            visible = true;
        },
        .float => visible = true,
        .absolute, .direction => {},
        .edge => |e| if (e.painted != 0) {
            visible = true;
        },
    };
    return if (visible) paragraphs.split(b.arena, items, out.style) else &.{};
}

pub fn processText(arena: Allocator, text: []const u8, style: *const Style, after_space: *bool) Allocator.Error![]const u8 {
    const ws = style.white_space;
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var column: usize = 0;
    var word_start = after_space.*;
    for (text) |c| {
        switch (c) {
            ' ', '\t', '\n', '\r', '\x0c' => {
                word_start = true;
                if (c == '\n' and ws.keepsNewlines()) {
                    if (ws.collapses() and out.items.len > 0 and out.getLast() == ' ') _ = out.pop();
                    try out.append(arena, '\n');
                    after_space.* = true;
                    column = 0;
                } else if (ws.collapses()) {
                    if (!after_space.*) try out.append(arena, ' ');
                    after_space.* = true;
                } else if (c == '\t') {
                    const n = 8 - column % 8;
                    try out.appendNTimes(arena, ' ', n);
                    column += n;
                } else if (c != '\r') {
                    try out.append(arena, ' ');
                    column += 1;
                }
            },
            else => {
                try out.append(arena, switch (style.text_transform) {
                    .none => c,
                    .uppercase => std.ascii.toUpper(c),
                    .lowercase => std.ascii.toLower(c),
                    .capitalize => if (word_start) std.ascii.toUpper(c) else c,
                });
                word_start = false;
                after_space.* = false;
                if (c & 0xC0 != 0x80) column += 1;
            },
        }
    }
    return out.items;
}

fn listMarker(arena: Allocator, kind: css.ListStyle, n: i32) Allocator.Error!?Marker {
    switch (kind) {
        .none => return null,
        .disc => return .disc,
        .circle => return .circle,
        .square => return .square,
        .lower_alpha, .upper_alpha => if (n > 0) {
            var buf: [8]u8 = undefined;
            var i = buf.len;
            var v: u32 = @intCast(n);
            while (v > 0) : (v = (v - 1) / 26) {
                i -= 1;
                buf[i] = @as(u8, if (kind == .lower_alpha) 'a' else 'A') + @as(u8, @intCast((v - 1) % 26));
            }
            return .{ .text = try std.fmt.allocPrint(arena, "{s}.", .{buf[i..]}) };
        },
        .lower_roman, .upper_roman => if (n > 0 and n < 4000) {
            const Numeral = struct { u32, []const u8 };
            const numerals = [_]Numeral{
                .{ 1000, "m" }, .{ 900, "cm" }, .{ 500, "d" }, .{ 400, "cd" }, .{ 100, "c" }, .{ 90, "xc" }, .{ 50, "l" },
                .{ 40, "xl" },  .{ 10, "x" },   .{ 9, "ix" },  .{ 5, "v" },    .{ 4, "iv" },  .{ 1, "i" },
            };
            var out: std.ArrayList(u8) = .empty;
            var v: u32 = @intCast(n);
            for (numerals) |entry| while (v >= entry[0]) : (v -= entry[0]) try out.appendSlice(arena, entry[1]);
            if (kind == .upper_roman) for (out.items) |*c| {
                c.* = std.ascii.toUpper(c.*);
            };
            try out.append(arena, '.');
            return .{ .text = out.items };
        },
        .decimal => {},
    }
    return .{ .text = try std.fmt.allocPrint(arena, "{d}.", .{n}) };
}

const TableBuilder = struct {
    b: *Builder,
    captions: std.ArrayList(*Box) = .empty,
    groups: std.ArrayList(tables.Group) = .empty,
    rows: std.ArrayList(tables.Row) = .empty,
    cells: std.ArrayList(tables.Cell) = .empty,
    widths: std.ArrayList(css.Length) = .empty,
    taken: std.AutoHashMapUnmanaged([2]usize, void) = .empty,
    columns: usize = 0,
    style: *const Style,
    loose: ?*Box = null,
    loose_cells: std.ArrayList(*Box) = .empty,

    fn section(t: *TableBuilder, node: *Node, group: ?*Box) Allocator.Error!void {
        var it = node.flatChildren();
        while (it.next()) |c| try t.part(c, group);
    }

    fn part(t: *TableBuilder, c: *Node, group: ?*Box) Allocator.Error!void {
        c.dirty.layout = false;
        if (c.data != .element) return;
        const s = (computedOf(c) orelse return).style;
        switch (s.display) {
            .none => c.dirty.layout = true,
            .contents => try t.section(c, group),
            .table_caption => {
                c.dirty.layout = true;
                try t.captions.append(t.b.arena, try t.b.block(c, s));
            },
            .table_column, .table_column_group => try t.column(c, s),
            .table_row_group, .table_header_group, .table_footer_group => {
                t.endLoose();
                const box = try t.b.newBox(c, s);
                t.b.setBox(c, box);
                const first = t.rows.items.len;
                try t.section(c, box);
                t.endLoose();
                var list: std.ArrayList(*Box) = .empty;
                for (t.rows.items[first..]) |r| if (r.group == box) try list.append(t.b.arena, r.box);
                box.children = list.items;
                for (box.children) |r| adopt(box, r);
                try t.groups.append(t.b.arena, .{ .box = box, .first = first, .end = t.rows.items.len });
            },
            .table_row => {
                t.endLoose();
                const box = try t.b.newBox(c, s);
                t.b.setBox(c, box);
                try t.rows.append(t.b.arena, .{ .box = box, .group = group });
                var list: std.ArrayList(*Box) = .empty;
                try t.row(c, &list);
                box.children = list.items;
                for (box.children) |x| adopt(box, x);
            },
            else => {
                c.dirty.layout = true;
                if (t.loose == null) {
                    const style = try t.b.arena.create(Style);
                    style.* = .inherit(t.style);
                    style.display = .table_row;
                    const box = try t.b.newBox(null, style);
                    try t.rows.append(t.b.arena, .{ .box = box, .group = group });
                    t.loose = box;
                    t.loose_cells = .empty;
                }
                try t.cell(c, s, &t.loose_cells);
            },
        }
    }

    const finish = finishTable;

    fn endLoose(t: *TableBuilder) void {
        const box = t.loose orelse return;
        box.children = t.loose_cells.items;
        for (box.children) |c| adopt(box, c);
        t.loose = null;
    }

    fn row(t: *TableBuilder, node: *Node, list: *std.ArrayList(*Box)) Allocator.Error!void {
        var it = node.flatChildren();
        while (it.next()) |c| {
            if (c.data != .element) {
                c.dirty.layout = false;
                continue;
            }
            const s = (computedOf(c) orelse continue).style;
            if (s.display == .none) continue;
            if (s.display == .contents) {
                c.dirty.layout = false;
                try t.row(c, list);
            } else try t.cell(c, s, list);
        }
    }

    fn cell(t: *TableBuilder, node: *Node, style: *const Style, list: *std.ArrayList(*Box)) Allocator.Error!void {
        const box = try t.b.block(node, style);
        try list.append(t.b.arena, box);
        const index = t.rows.items.len - 1;
        const columns = spanOf(node, "colspan");
        const rows = spanOf(node, "rowspan");
        var at: usize = 0;
        while (t.taken.contains(.{ index, at })) at += 1;
        for (index..index + rows) |y| for (at..at + columns) |x| try t.taken.put(t.b.arena, .{ y, x }, {});
        try t.cells.append(t.b.arena, .{ .box = box, .row = index, .column = at, .columns = columns, .rows = rows });
        t.columns = @max(t.columns, at + columns);
    }

    fn column(t: *TableBuilder, node: *Node, style: *const Style) Allocator.Error!void {
        if (style.display == .table_column_group and node.first_child != null) {
            var it = node.flatChildren();
            while (it.next()) |c| if (c.data == .element) if (computedOf(c)) |s| if (s.style.display == .table_column) try t.column(c, s.style);
            return;
        }
        for (0..spanOf(node, "span")) |_| try t.widths.append(t.b.arena, style.width);
    }
};

fn spanOf(node: *const Node, name: []const u8) usize {
    const n = std.fmt.parseInt(usize, node.attr(name) orelse return 1, 10) catch return 1;
    return std.math.clamp(n, 1, 1000);
}

fn table(b: *Builder, box: *Box, node: *Node, style: *const Style) Allocator.Error!void {
    var t: TableBuilder = .{ .b = b, .style = style };
    try t.section(node, null);
    try t.finish(box);
}

fn isTablePart(node: *const Node) bool {
    if (node.data != .element) return false;
    const s = (computedOf(node) orelse return false).style;
    if (s.float != .none or s.position == .absolute or s.position == .fixed) return false;
    return switch (s.display) {
        .table_row, .table_cell, .table_row_group, .table_header_group, .table_footer_group, .table_caption, .table_column, .table_column_group => true,
        else => false,
    };
}

fn dropBorders(arena: Allocator, box: *Box) Allocator.Error!void {
    for (box.borders()) |w| {
        if (w > 0) break;
    } else return;
    const style = try arena.create(Style);
    style.* = box.style.*;
    style.border = @splat(.{});
    box.style = style;
}

fn finishTable(t: *TableBuilder, box: *Box) Allocator.Error!void {
    const b = t.b;
    t.endLoose();
    var list: std.ArrayList(*Box) = .empty;
    try list.appendSlice(b.arena, t.captions.items);
    for (t.groups.items) |g| try list.append(b.arena, g.box);
    for (t.rows.items) |r| if (r.group == null) try list.append(b.arena, r.box);
    for (t.cells.items) |*c| c.rows = @min(c.rows, t.rows.items.len - c.row);
    const result = try b.arena.create(tables.Table);
    result.* = .{
        .captions = t.captions.items,
        .groups = t.groups.items,
        .rows = t.rows.items,
        .cells = t.cells.items,
        .columns = t.columns,
        .widths = t.widths.items,
    };
    if (t.style.border_collapse) try tables.collapse(b.arena, box, result);
    for (t.groups.items) |g| try dropBorders(b.arena, g.box);
    for (t.rows.items) |r| try dropBorders(b.arena, r.box);
    box.table = result;
    box.children = list.items;
    for (box.children) |c| adopt(box, c);
}
