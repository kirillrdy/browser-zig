const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const Node = dom.Node;
const css = @import("css/style.zig");
const Style = css.Style;
const Image = @import("Image.zig");
const Library = @import("font/Library.zig");
const svg = @import("image/svg.zig");

pub const Box = struct {
    node: ?*const Node,
    style: *const Style,
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    children: []const *Box = &.{},
    inlines: []const Inline = &.{},
    replaced: ?Replaced = null,
    fragments: []Fragment = &.{},
    marker: ?Marker = null,
    background_image: ?*const Image = null,
    clip: bool = false,
    placed: bool = false,
};

pub const Marker = union(enum) { disc, circle, square, text: []const u8 };

pub const Replaced = struct {
    natural: svg.Size,
    content: union(enum) { image: *const Image, svg: Image.Vector },
};

pub const Inline = union(enum) {
    text: Text,
    edge: struct { margin: f32, painted: f32, before: bool, cut: bool = false, origin: Origin },
    line_break: Origin,
    box: *Box,
    float: *Box,

    pub const Text = struct { text: []const u8, origin: Origin };
};

pub const Origin = struct {
    node: *const Node,
    style: *const Style,
};

pub const Fragment = struct {
    x: f32,
    baseline: f32,
    width: f32,
    top: f32,
    height: f32,
    content: union(enum) {
        text: []const u8,
        element: [2]bool,
        box: *Box,
    },
    origin: Origin,
};

pub const Tree = struct {
    root: ?*Box,
    height: f32,

    pub fn hit(tree: Tree, x: f32, y: f32) ?*const Node {
        return hitBox(tree.root orelse return null, x, y);
    }

    pub fn top(tree: Tree, node: *const Node) ?f32 {
        return topOf(tree.root orelse return null, node);
    }
};

fn hitBox(box: *const Box, x: f32, y: f32) ?*const Node {
    const inside = x >= box.x and x < box.x + box.width and y >= box.y and y < box.y + box.height;
    if (box.clip and !inside) return null;
    var f = box.fragments.len;
    while (f > 0) {
        f -= 1;
        const fragment = box.fragments[f];
        if (fragment.content == .box) {
            if (hitBox(fragment.content.box, x, y)) |n| return n;
        } else if (x >= fragment.x and x < fragment.x + fragment.width and y >= fragment.top and y < fragment.top + fragment.height) {
            return fragment.origin.node;
        }
    }
    var i = box.children.len;
    while (i > 0) {
        i -= 1;
        if (hitBox(box.children[i], x, y)) |n| return n;
    }
    return if (inside) box.node else null;
}

fn topOf(box: *const Box, node: *const Node) ?f32 {
    if (box.node == node) return box.y;
    for (box.fragments) |f| {
        if (f.content == .box) {
            if (topOf(f.content.box, node)) |y| return y;
        }
        var it: ?*const Node = f.origin.node;
        while (it) |n| : (it = n.parent) {
            if (n == node) return f.top;
            if (n == box.node) break;
        }
    }
    for (box.children) |c| if (topOf(c, node)) |y| return y;
    return null;
}

pub fn layoutDocument(
    arena: Allocator,
    lib: *Library,
    document: *const dom.Document,
    styles: *const css.StyleMap,
    images: *const Image.Store,
    viewport: css.Viewport,
) Allocator.Error!Tree {
    const html = document.find(.html) orelse return .{ .root = null, .height = 0 };
    const style = (styles.get(html) orelse return .{ .root = null, .height = 0 }).style;
    if (style.display == .none) return .{ .root = null, .height = 0 };
    var builder: Builder = .{ .arena = arena, .styles = styles, .images = images, .viewport = viewport };
    const root = try builder.block(html, style);
    root.clip = false;
    var l: Layout = .{ .arena = arena, .lib = lib };
    var cursor: Cursor = .{};
    var floats: Floats = .{};
    try l.block(root, 0, viewport.width, &cursor, &floats);
    cursor.flush();
    return .{ .root = root, .height = @max(cursor.y, floats.bottom(.both)) };
}

const Builder = struct {
    arena: Allocator,
    styles: *const css.StyleMap,
    images: *const Image.Store,
    viewport: css.Viewport,

    const Contents = struct {
        style: *const Style,
        blocks: std.ArrayList(*Box) = .empty,
        run: std.ArrayList(Inline) = .empty,
        open: std.ArrayList(Origin) = .empty,
    };

    fn block(b: *Builder, node: *const Node, style: *const Style) Allocator.Error!*Box {
        const box = try b.arena.create(Box);
        box.* = .{ .node = node, .style = style, .clip = style.clip, .replaced = try b.replaced(node) };
        if (style.background_image) |url| box.background_image = try b.images.find(b.arena, url);
        if (box.replaced != null) return box;
        var contents: Contents = .{ .style = style };
        if (!try b.standIn(&contents, node, style)) try b.children(&contents, node, style);
        const is_flex = isFlexible(style);
        if (contents.blocks.items.len > 0 or is_flex) {
            try b.flushRun(&contents);
            box.children = contents.blocks.items;
        } else {
            box.inlines = try b.finishRun(&contents);
        }
        return box;
    }

    fn children(b: *Builder, out: *Contents, node: *const Node, style: *const Style) Allocator.Error!void {
        const computed = b.styles.get(node) orelse return;
        if (computed.before) |s| try b.pseudoElement(out, node, s);
        var ordinal: i32 = if (node.attr("start")) |s| std.fmt.parseInt(i32, s, 10) catch 1 else 1;
        var child = node.first_child;
        while (child) |c| : (child = c.next) switch (c.data) {
            .text => |text| try out.run.append(b.arena, .{ .text = .{
                .text = text.items,
                .origin = .{ .node = c, .style = style },
            } }),
            .element => |e| {
                const s = (b.styles.get(c) orelse continue).style;
                if (s.display == .none) continue;
                if (e.tag == .br) {
                    try out.run.append(b.arena, .{ .line_break = .{ .node = c, .style = s } });
                    continue;
                }
                if (s.float != .none) {
                    try out.run.append(b.arena, .{ .float = try b.block(c, s) });
                    continue;
                }
                switch (s.display) {
                    .none => unreachable,
                    .@"inline" => if (try b.replaced(c) != null) {
                        try out.run.append(b.arena, .{ .box = try b.block(c, s) });
                    } else try b.inlineElement(out, c, s),
                    .inline_block, .inline_flex, .inline_grid => try out.run.append(b.arena, .{ .box = try b.block(c, s) }),
                    .block, .list_item, .flex, .grid => {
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
        };
        if (computed.after) |s| try b.pseudoElement(out, node, s);
    }

    fn pseudoElement(b: *Builder, out: *Contents, node: *const Node, style: *const Style) Allocator.Error!void {
        const text = [_]Inline{.{ .text = .{ .text = style.content.?, .origin = .{ .node = node, .style = style } } }};
        if (style.display == .@"inline") {
            const origin: Origin = .{ .node = node, .style = style };
            try b.edge(out, origin, .left);
            try out.run.appendSlice(b.arena, &text);
            try b.edge(out, origin, .right);
            return;
        }
        var contents: Contents = .{ .style = style };
        try contents.run.appendSlice(b.arena, &text);
        const box = try b.arena.create(Box);
        box.* = .{ .node = node, .style = style, .clip = style.clip };
        if (style.background_image) |url| box.background_image = try b.images.find(b.arena, url);
        if (isFlexible(style)) {
            try b.flushRun(&contents);
            box.children = contents.blocks.items;
        } else box.inlines = try b.finishRun(&contents);
        if (style.float != .none) return out.run.append(b.arena, .{ .float = box });
        switch (style.display) {
            .inline_block, .inline_flex, .inline_grid => try out.run.append(b.arena, .{ .box = box }),
            else => {
                try b.flushRun(out);
                try out.blocks.append(b.arena, box);
            },
        }
    }

    fn inlineElement(b: *Builder, out: *Contents, node: *const Node, style: *const Style) Allocator.Error!void {
        const origin: Origin = .{ .node = node, .style = style };
        try b.edge(out, origin, .left);
        try out.open.append(b.arena, origin);
        if (!try b.standIn(out, node, style)) try b.children(out, node, style);
        _ = out.open.pop();
        try b.edge(out, origin, .right);
    }

    fn edge(b: *Builder, out: *Contents, origin: Origin, side: css.Side) Allocator.Error!void {
        const edges: Edges = .init(origin.style, 0);
        try out.run.append(b.arena, .{ .edge = .{
            .margin = snap(origin.style.margin[@backingInt(side)].resolve(0)),
            .painted = if (side == .left) edges.left else edges.right,
            .before = side == .left,
            .origin = origin,
        } });
    }

    fn replaced(b: *Builder, node: *const Node) Allocator.Error!?Replaced {
        switch (node.tag() orelse .unknown) {
            .img => {
                const url = Image.sourceOf(node, b.viewport) orelse return null;
                const image = try b.images.find(b.arena, url) orelse return null;
                return .{ .natural = image.natural, .content = .{ .image = image } };
            },
            .svg => return .{ .natural = svg.naturalSize(node), .content = .{ .svg = .{ .root = node, .styles = b.styles } } },
            else => return null,
        }
    }

    fn standIn(b: *Builder, out: *Contents, node: *const Node, style: *const Style) Allocator.Error!bool {
        const text: []const u8 = switch (node.tag() orelse .unknown) {
            .img => node.attr("alt") orelse "",
            .input => blk: {
                const kind = node.attr("type") orelse "text";
                const eql = std.ascii.eqlIgnoreCase;
                const checked = node.attr("checked") != null;
                if (eql(kind, "checkbox")) break :blk if (checked) "\u{2611}" else "\u{2610}";
                if (eql(kind, "radio")) break :blk if (checked) "\u{25c9}" else "\u{25cb}";
                if (node.attr("value")) |v| break :blk v;
                if (eql(kind, "submit")) break :blk "Submit";
                if (eql(kind, "reset")) break :blk "Reset";
                break :blk node.attr("placeholder") orelse " ";
            },
            .select => blk: {
                var chosen: ?*Node = null;
                var it = node.first_child;
                while (it) |n| : (it = n.following(node)) {
                    if (!n.isTag(.option)) continue;
                    if (chosen == null) chosen = n;
                    if (n.attr("selected") != null) {
                        chosen = n;
                        break;
                    }
                }
                var label: std.ArrayList(u8) = .empty;
                if (chosen) |n| try n.appendTextContent(b.arena, &label);
                const trimmed = std.mem.trim(u8, label.items, " \t\r\n");
                break :blk try std.fmt.allocPrint(b.arena, "{s} \u{25be}", .{trimmed});
            },
            else => return false,
        };
        if (text.len > 0) try out.run.append(b.arena, .{ .text = .{ .text = text, .origin = .{ .node = node, .style = style } } });
        return true;
    }

    fn flushRun(b: *Builder, out: *Contents) Allocator.Error!void {
        var i = out.open.items.len;
        while (i > 0) {
            i -= 1;
            try out.run.append(b.arena, .{ .edge = .{ .margin = 0, .painted = 0, .before = false, .cut = true, .origin = out.open.items[i] } });
        }
        const items = try b.finishRun(out);
        for (out.open.items) |origin| {
            try out.run.append(b.arena, .{ .edge = .{ .margin = 0, .painted = 0, .before = true, .cut = true, .origin = origin } });
        }
        if (items.len == 0) return;
        const style = try b.arena.create(Style);
        style.* = .inherit(out.style);
        style.display = .block;
        const box = try b.arena.create(Box);
        box.* = .{ .node = null, .style = style, .inlines = items };
        try out.blocks.append(b.arena, box);
    }

    fn finishRun(b: *Builder, out: *Contents) Allocator.Error![]const Inline {
        const items = out.run.items;
        out.run = .empty;
        var after_space = true;
        var visible = false;
        for (items) |*item| switch (item.*) {
            .text => |*t| {
                const ws = t.origin.style.white_space;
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
            .edge => |e| if (e.painted != 0) {
                visible = true;
            },
        };
        return if (visible) items else &.{};
    }
};

fn isFlexible(s: *const Style) bool {
    return switch (s.display) {
        .flex, .inline_flex, .grid, .inline_grid => true,
        else => false,
    };
}

fn processText(arena: Allocator, text: []const u8, style: *const Style, after_space: *bool) Allocator.Error![]const u8 {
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

pub fn snap(v: f32) f32 {
    return @trunc(v * 64) / 64;
}

fn snapUp(v: f32) f32 {
    return @ceil(v * 64) / 64;
}

const Cursor = struct {
    y: f32 = 0,
    positive: f32 = 0,
    negative: f32 = 0,
    waiting: ?*Waiting = null,

    const Waiting = struct { box: *Box, next: ?*Waiting };

    fn addMargin(c: *Cursor, margin: f32) void {
        c.positive = @max(c.positive, margin);
        c.negative = @min(c.negative, margin);
    }

    fn flush(c: *Cursor) void {
        c.y += c.positive + c.negative;
        c.positive = 0;
        c.negative = 0;
        while (c.waiting) |w| : (c.waiting = w.next) {
            w.box.y = c.y;
            w.box.placed = true;
        }
    }
};

const Floats = struct {
    items: std.ArrayList(Item) = .empty,

    const Item = struct { side: css.Float, left: f32, right: f32, top: f32, bottom: f32 };

    fn bottom(f: *const Floats, clear: css.Clear) f32 {
        var y: f32 = -std.math.inf(f32);
        for (f.items.items) |i| {
            if (clear == .both or (clear == .left and i.side == .left) or (clear == .right and i.side == .right)) y = @max(y, i.bottom);
        }
        return y;
    }

    fn available(f: *const Floats, y: f32, left: f32, right: f32) [2]f32 {
        var range: [2]f32 = .{ left, right };
        for (f.items.items) |i| {
            if (y < i.top or y >= i.bottom) continue;
            if (i.side == .left) range[0] = @max(range[0], i.right) else range[1] = @min(range[1], i.left);
        }
        return .{ range[0], @max(range[0], range[1]) };
    }

    fn next(f: *const Floats, y: f32) ?f32 {
        var result: ?f32 = null;
        for (f.items.items) |i| {
            if (y >= i.top and y < i.bottom) result = @min(result orelse i.bottom, i.bottom);
        }
        return result;
    }
};

const Extent = enum { min_content, max_content };

const unbounded: f32 = 1e8;

const Layout = struct {
    arena: Allocator,
    lib: *Library,

    fn block(l: *Layout, box: *Box, container_x: f32, container_width: f32, cursor: *Cursor, floats: *Floats) Allocator.Error!void {
        const s = box.style;
        const edges: Edges = .init(s, container_width);
        const margins = usedMargins(s, container_width);
        const content = if (box.replaced) |r|
            replacedSize(s, r.natural, container_width)[0]
        else
            constrainWidth(s, contentWidth(s, s.width, container_width, edges) orelse
                container_width - margins[3] - margins[1] - edges.horizontal(), container_width, edges);

        const left_auto = s.margin[3] == .auto;
        const right_auto = s.margin[1] == .auto;
        var margin_left = margins[3];
        const free = container_width - content - edges.horizontal() - margins[3] - margins[1];
        if (left_auto and free > 0) margin_left = if (right_auto) snap(free / 2) else free;
        const x = container_x + margin_left;

        if (s.clear != .none) {
            const bottom = floats.bottom(s.clear);
            if (cursor.y + cursor.positive + cursor.negative < bottom) {
                cursor.flush();
                cursor.y = bottom - margins[0];
            }
        }
        cursor.addMargin(margins[0]);
        if (box.replaced != null or box.clip or isFlexible(s)) {
            cursor.flush();
            try l.independent(box, x, cursor.y, container_width, content, null);
            cursor.y += box.height;
            cursor.addMargin(margins[2]);
            l.shift(box, container_width);
            return;
        }

        box.x = x;
        box.width = content + edges.horizontal();
        box.placed = false;
        var waiting: Cursor.Waiting = .{ .box = box, .next = cursor.waiting };
        cursor.waiting = &waiting;
        if (edges.top > 0) {
            cursor.flush();
            cursor.y += edges.top;
        }
        try l.flow(box, x + edges.left, content, cursor, floats);

        const height = contentHeight(s, s.height, edges);
        const min_height = contentHeight(s, s.min_height, edges) orelse 0;
        const max_height = contentHeight(s, s.max_height, edges);
        if (edges.bottom > 0 or height != null or min_height > 0 or (max_height != null and box.placed)) {
            cursor.flush();
            const content_top = box.y + edges.top;
            var h = height orelse cursor.y - content_top;
            if (max_height) |max| h = @min(h, max);
            cursor.y = content_top + @max(h, min_height) + edges.bottom;
        }
        if (box.placed) {
            box.height = cursor.y - box.y;
        } else {
            std.debug.assert(cursor.waiting == &waiting);
            cursor.waiting = waiting.next;
            box.y = cursor.y + cursor.positive + cursor.negative;
            box.height = 0;
            box.placed = true;
        }
        cursor.addMargin(margins[2]);
        l.shift(box, container_width);
    }

    fn flow(l: *Layout, box: *Box, x: f32, width: f32, cursor: *Cursor, floats: *Floats) Allocator.Error!void {
        if (box.inlines.len > 0) {
            const only_floats = for (box.inlines) |i| {
                if (i != .float and !(i == .text and std.mem.findNone(u8, i.text.text, " ") == null)) break false;
            } else true;
            if (!only_floats) cursor.flush();
            const y = cursor.y + cursor.positive + cursor.negative;
            const bottom = (try l.lines(box, x, y, width, floats)).bottom;
            if (!only_floats) cursor.y = bottom;
        } else if (box.marker != null and box.children.len == 0) {
            cursor.flush();
            const m = try l.fontMetrics(box.style);
            cursor.y += m.above + m.below;
        }
        for (box.children) |child| try l.block(child, x, width, cursor, floats);
    }

    fn shift(_: *Layout, box: *Box, container_width: f32) void {
        const s = box.style;
        if (s.position != .relative) return;
        const dx = s.inset[3].resolveOrNull(container_width) orelse -s.inset[1].resolve(container_width);
        const dy = contentHeight(&.{}, s.inset[0], .{}) orelse -(contentHeight(&.{}, s.inset[2], .{}) orelse 0);
        if (dx != 0 or dy != 0) translate(box, snap(dx), snap(dy));
    }

    fn independent(l: *Layout, box: *Box, x: f32, y: f32, container_width: f32, width: f32, height: ?f32) Allocator.Error!void {
        const s = box.style;
        const edges: Edges = .init(s, container_width);
        box.x = x;
        box.y = y;
        box.width = width + edges.horizontal();
        box.placed = true;
        const definite = height orelse if (contentHeight(s, s.height, edges)) |h| constrainHeight(s, h, edges) else null;
        const content_x = x + edges.left;
        const content_y = y + edges.top;
        const used = definite orelse if (box.replaced) |r| blk: {
            const size = replacedSize(s, r.natural, container_width);
            if (width == size[0] or width == 0) break :blk size[1];
            break :blk constrainHeight(s, if (r.natural.ratio) |ratio| snap(width / ratio) else size[1], edges);
        } else constrainHeight(s, switch (s.display) {
            .flex, .inline_flex => try l.flex(box, content_x, content_y, width, null),
            .grid, .inline_grid => try l.grid(box, content_x, content_y, width),
            else => try l.root(box, content_x, content_y, width),
        } - content_y, edges);
        box.height = used + edges.top + edges.bottom;
        if (box.replaced != null) return;
        if (definite != null) switch (s.display) {
            .flex, .inline_flex => _ = try l.flex(box, content_x, content_y, width, used),
            .grid, .inline_grid => _ = try l.grid(box, content_x, content_y, width),
            else => _ = try l.root(box, content_x, content_y, width),
        };
    }

    fn root(l: *Layout, box: *Box, x: f32, y: f32, width: f32) Allocator.Error!f32 {
        var cursor: Cursor = .{ .y = y };
        var floats: Floats = .{};
        try l.flow(box, x, width, &cursor, &floats);
        cursor.flush();
        return @max(cursor.y, floats.bottom(.both));
    }

    fn contribution(l: *Layout, box: *Box, extent: Extent) Allocator.Error!f32 {
        const s = box.style;
        const edges: Edges = .init(s, 0);
        const margins = usedMargins(s, 0);
        const outside = edges.horizontal() + margins[1] + margins[3];
        if (box.replaced) |r| {
            if (extent == .min_content and (isPercent(s.max_width) or isPercent(s.width))) return outside;
            return replacedSize(s, r.natural, null)[0] + outside;
        }
        var content = if (isPercent(s.width)) null else contentWidth(s, s.width, 0, edges);
        if (content == null) content = try l.intrinsicWidth(box, extent);
        if (!isPercent(s.max_width)) if (contentWidth(s, s.max_width, 0, edges)) |max| {
            content = @min(content.?, max);
        };
        if (!isPercent(s.min_width)) if (contentWidth(s, s.min_width, 0, edges)) |min| {
            content = @max(content.?, min);
        };
        return content.? + outside;
    }

    fn intrinsicWidth(l: *Layout, box: *Box, extent: Extent) Allocator.Error!f32 {
        const s = box.style;
        if (box.inlines.len > 0) {
            var floats: Floats = .{};
            return (try l.lines(box, 0, 0, if (extent == .max_content) unbounded else 0, &floats)).width;
        }
        const in_row = switch (s.display) {
            .flex, .inline_flex => s.flex_direction.isRow() and !(extent == .min_content and s.flex_wrap != .nowrap),
            .grid, .inline_grid => s.grid_columns.len > 1,
            else => false,
        };
        var total: f32 = 0;
        for (box.children) |c| {
            const w = try l.contribution(c, extent);
            total = if (in_row) total + w else @max(total, w);
        }
        if (in_row and box.children.len > 0) total += snap(s.gap[1].resolve(0)) * @as(f32, @floatFromInt(box.children.len - 1));
        return total;
    }

    fn fitWidth(l: *Layout, box: *Box, container_width: f32) Allocator.Error!f32 {
        const s = box.style;
        if (box.replaced) |r| return replacedSize(s, r.natural, container_width)[0];
        const edges: Edges = .init(s, container_width);
        const margins = usedMargins(s, container_width);
        const content = contentWidth(s, s.width, container_width, edges) orelse blk: {
            const space = @max(0, container_width - margins[1] - margins[3] - edges.horizontal());
            const max = try l.intrinsicWidth(box, .max_content);
            break :blk if (max <= space) max else @min(max, @max(space, try l.intrinsicWidth(box, .min_content)));
        };
        return constrainWidth(s, content, container_width, edges);
    }

    const Item = struct {
        box: *Box,
        edges: Edges,
        margins: [4]f32,
        base: f32,
        min: f32,
        max: f32,
        main: f32 = 0,
        main_extra: f32,
        cross_extra: f32,
        frozen: bool = false,

        fn outer(i: *const Item) f32 {
            return i.main + i.main_extra;
        }
    };

    fn flex(l: *Layout, box: *Box, x: f32, y: f32, width: f32, height: ?f32) Allocator.Error!f32 {
        const s = box.style;
        const row = s.flex_direction.isRow();
        const main_size: ?f32 = if (row) width else height;
        const cross_size: ?f32 = if (row) height else width;
        const main_gap = snap(s.gap[if (row) 1 else 0].resolve(main_size orelse 0));
        const cross_gap = snap(s.gap[if (row) 0 else 1].resolve(cross_size orelse 0));

        const items = try l.arena.alloc(Item, box.children.len);
        for (items, box.children) |*item, child| {
            const c = child.style;
            const edges: Edges = .init(c, width);
            const margins = usedMargins(c, width);
            const horizontal = edges.horizontal() + margins[1] + margins[3];
            const vertical = edges.top + edges.bottom + margins[0] + margins[2];
            item.* = .{
                .box = child,
                .edges = edges,
                .margins = margins,
                .base = 0,
                .min = 0,
                .max = unbounded,
                .main_extra = if (row) horizontal else vertical,
                .cross_extra = if (row) vertical else horizontal,
            };
            if (row) {
                item.max = contentWidth(c, c.max_width, width, edges) orelse unbounded;
                const specified = contentWidth(c, c.width, width, edges);
                item.base = contentWidth(c, c.flex_basis, width, edges) orelse specified orelse if (child.replaced) |r|
                    replacedSize(c, r.natural, width)[0]
                else
                    try l.intrinsicWidth(child, .max_content);
                item.min = contentWidth(c, c.min_width, width, edges) orelse if (child.clip) 0 else blk: {
                    var min = if (child.replaced) |r| replacedSize(c, r.natural, width)[0] else try l.intrinsicWidth(child, .min_content);
                    if (specified) |w| min = @min(min, w);
                    break :blk @min(min, item.max);
                };
            } else {
                item.max = contentHeight(c, c.max_height, edges) orelse unbounded;
                const natural = blk: {
                    if (contentHeight(c, c.flex_basis, edges)) |h| break :blk h;
                    try l.independent(child, 0, 0, width, try l.itemWidth(s, item, width), null);
                    break :blk child.height - edges.top - edges.bottom;
                };
                item.base = natural;
                item.min = contentHeight(c, c.min_height, edges) orelse if (child.clip) 0 else @min(natural, item.max);
            }
            item.main = @max(item.min, @min(item.base, item.max));
        }

        var line_start: usize = 0;
        var lines_list: std.ArrayList(Line) = .empty;
        while (line_start < items.len) {
            var end = line_start + 1;
            var used = items[line_start].outer();
            while (end < items.len) : (end += 1) {
                const next = used + main_gap + items[end].outer();
                if (s.flex_wrap != .nowrap) if (main_size) |size| if (next > size) break;
                used = next;
            }
            const members = items[line_start..end];
            const gaps = main_gap * @as(f32, @floatFromInt(members.len - 1));
            if (main_size) |size| resolveFlexible(members, size - gaps);
            var cross: f32 = 0;
            for (members) |*item| {
                const c = item.box.style;
                if (row) {
                    const stretched = if (s.flex_wrap == .nowrap and stretches(s, item, row)) cross_size else null;
                    try l.independent(item.box, 0, 0, width, item.main, if (stretched) |h| constrainHeight(c, h - item.cross_extra, item.edges) else null);
                    cross = @max(cross, item.box.height + item.margins[0] + item.margins[2]);
                } else {
                    try l.independent(item.box, 0, 0, width, try l.itemWidth(s, item, width), item.main);
                    cross = @max(cross, item.box.width + item.margins[1] + item.margins[3]);
                }
            }
            if (s.flex_wrap == .nowrap) cross = cross_size orelse cross;
            try lines_list.append(l.arena, .{ .items = members, .cross = cross });
            line_start = end;
        }

        const lines_found = lines_list.items;
        var total: f32 = cross_gap * @as(f32, @floatFromInt(lines_found.len -| 1));
        for (lines_found) |line| total += line.cross;
        var lines_at: Distribution = .none;
        if (cross_size) |size| if (s.flex_wrap != .nowrap and lines_found.len > 0) {
            const free = size - total;
            if (s.align_content == .normal or s.align_content == .stretch) {
                for (lines_found) |*line| line.cross += snap(@max(0, free) / @as(f32, @floatFromInt(lines_found.len)));
            } else lines_at = .init(s.align_content, free, lines_found.len);
        };
        var main_end: f32 = 0;
        var cross_at = lines_at.start;
        for (lines_found) |line| {
            var used = main_gap * @as(f32, @floatFromInt(line.items.len - 1));
            var auto_margins: f32 = 0;
            for (line.items) |item| {
                used += item.outer();
                for (mainMargins(row)) |side| if (item.box.style.margin[side] == .auto) {
                    auto_margins += 1;
                };
            }
            const size = main_size orelse used;
            const free = size - used;
            const share = if (auto_margins > 0 and free > 0) snap(free / auto_margins) else 0;
            const spread: Distribution = if (share > 0) .none else .init(s.justify_content, free, line.items.len);
            var at = spread.start;
            for (line.items) |*item| {
                const c = item.box.style;
                const sides = mainMargins(row);
                if (c.margin[sides[0]] == .auto) at += share;
                if (stretches(s, item, row) and row) {
                    const h = constrainHeight(c, line.cross - item.cross_extra, item.edges) + item.edges.top + item.edges.bottom;
                    if (h != item.box.height) {
                        if (isFlexible(c)) {
                            try l.independent(item.box, 0, 0, width, item.main, h - item.edges.top - item.edges.bottom);
                        } else item.box.height = h;
                    }
                }
                const b = item.box;
                const main_outer = item.outer();
                const main_at = at + item.margins[sides[0]];
                const reversed = s.flex_direction == .row_reverse or s.flex_direction == .column_reverse;
                const main_box = main_outer - item.margins[sides[0]] - item.margins[sides[1]];
                const main_position = if (reversed) size - main_at - main_box else main_at;
                const cross_position = cross_at + alignItem(s, item, row, line.cross);
                if (row) translate(b, x + main_position - b.x, y + cross_position - b.y) else translate(b, x + cross_position - b.x, y + main_position - b.y);
                l.shift(b, width);
                at += main_outer + main_gap + spread.between;
                if (c.margin[sides[1]] == .auto) at += share;
            }
            main_end = @max(main_end, used);
            cross_at += line.cross + cross_gap + lines_at.between;
        }
        return y + if (row) total else main_end;
    }

    const Line = struct { items: []Item, cross: f32 };

    fn mainMargins(row: bool) [2]usize {
        return if (row) .{ 3, 1 } else .{ 0, 2 };
    }

    fn itemAlignment(container: *const Style, item: *const Style) css.Align {
        return if (item.align_self != .auto) item.align_self else if (container.align_items == .auto) .normal else container.align_items;
    }

    fn stretches(container: *const Style, item: *const Item, row: bool) bool {
        const c = item.box.style;
        const alignment = itemAlignment(container, c);
        if (alignment != .normal and alignment != .stretch) return false;
        const cross = mainMargins(!row);
        if (c.margin[cross[0]] == .auto or c.margin[cross[1]] == .auto) return false;
        return if (row) c.height == .auto else c.width == .auto and item.box.replaced == null;
    }

    fn itemWidth(l: *Layout, container: *const Style, item: *const Item, width: f32) Allocator.Error!f32 {
        if (!stretches(container, item, false)) return l.fitWidth(item.box, width);
        return constrainWidth(item.box.style, width - item.cross_extra, width, item.edges);
    }

    fn alignItem(container: *const Style, item: *const Item, row: bool, line: f32) f32 {
        const c = item.box.style;
        const sides = mainMargins(!row);
        const size = if (row) item.box.height else item.box.width;
        const start = item.margins[sides[0]];
        const free = line - size - start - item.margins[sides[1]];
        const start_auto = c.margin[sides[0]] == .auto;
        const end_auto = c.margin[sides[1]] == .auto;
        if (start_auto or end_auto) {
            if (free <= 0 or !start_auto) return start;
            return if (end_auto) snap(free / 2) else free;
        }
        return start + switch (itemAlignment(container, c)) {
            .center => snap(free / 2),
            .end => free,
            else => 0,
        };
    }

    fn resolveFlexible(items: []Item, size: f32) void {
        var used: f32 = 0;
        for (items) |i| used += i.outer();
        const grow = used < size;
        for (items) |*i| {
            const factor = if (grow) i.box.style.flex_grow else i.box.style.flex_shrink;
            i.frozen = factor == 0 or (if (grow) i.base > i.main else i.base < i.main);
        }
        for (0..items.len + 1) |_| {
            var free = size;
            var factors: f32 = 0;
            var weights: f32 = 0;
            for (items) |i| {
                free -= i.main_extra + if (i.frozen) i.main else i.base;
                if (i.frozen) continue;
                const factor = if (grow) i.box.style.flex_grow else i.box.style.flex_shrink;
                factors += factor;
                weights += if (grow) factor else factor * i.base;
            }
            if (factors == 0) return;
            if (factors < 1) free *= factors;
            if ((free < 0) == grow and free != 0) free = 0;
            var violation: f32 = 0;
            for (items) |*i| {
                if (i.frozen) continue;
                const weight = if (grow) i.box.style.flex_grow else i.box.style.flex_shrink * i.base;
                const target = @max(0, i.base + if (weights > 0) snap(free * (weight / weights)) else 0);
                i.main = @max(i.min, @min(target, i.max));
                violation += i.main - target;
            }
            for (items) |*i| {
                if (i.frozen) continue;
                const at_limit = if (violation > 0) i.main == i.min else if (violation < 0) i.main == i.max else true;
                i.frozen = at_limit;
            }
        }
    }

    const Cell = struct { row: usize, column: usize, span: usize };

    fn grid(l: *Layout, box: *Box, x: f32, y: f32, width: f32) Allocator.Error!f32 {
        const s = box.style;
        const items = box.children;
        if (items.len == 0) return y;
        const cells = try l.arena.alloc(Cell, items.len);
        var occupied: std.ArrayList([css.max_tracks]bool) = .empty;
        var columns: usize = @max(1, s.grid_columns.len);
        for (items) |item| if (definiteCell(item.style, s.grid_columns.len)) |c| {
            columns = @max(columns, c[0] + c[1]);
        };
        columns = @min(columns, css.max_tracks);
        var at: [2]usize = .{ 0, 0 };
        for (items, cells) |item, *cell| {
            const definite = definiteCell(item.style, s.grid_columns.len);
            const span = @min(if (definite) |d| d[1] else autoSpan(item.style), columns);
            var column = if (definite) |d| @min(d[0], columns - span) else at[1];
            var row = at[0];
            if (definite != null and column < at[1]) row += 1;
            search: while (true) : (column += 1) {
                if (column + span > columns) {
                    column = 0;
                    row += 1;
                }
                while (occupied.items.len <= row) try occupied.append(l.arena, @splat(false));
                while (true) {
                    const free = for (occupied.items[row][column..][0..span]) |o| {
                        if (o) break false;
                    } else true;
                    if (free) break :search;
                    if (definite == null) break;
                    row += 1;
                    if (occupied.items.len <= row) try occupied.append(l.arena, @splat(false));
                }
            }
            @memset(occupied.items[row][column..][0..span], true);
            cell.* = .{ .row = row, .column = column, .span = span };
            at = .{ row, column + span };
        }

        const column_gap = snap(s.gap[1].resolve(width));
        const row_gap = snap(s.gap[0].resolve(0));
        const widths = try l.arena.alloc(f32, columns);
        try l.sizeColumns(s, items, cells, widths, width - column_gap * @as(f32, @floatFromInt(columns - 1)));
        var used = column_gap * @as(f32, @floatFromInt(columns - 1));
        for (widths) |w| used += w;
        const spread: Distribution = .init(s.justify_content, width - used, columns);

        const heights = try l.arena.alloc(f32, occupied.items.len);
        @memset(heights, 0);
        for (items, cells) |item, cell| {
            const c = item.style;
            var area = column_gap * @as(f32, @floatFromInt(cell.span - 1));
            for (widths[cell.column..][0..cell.span]) |w| area += w;
            const edges: Edges = .init(c, area);
            const margins = usedMargins(c, area);
            const fits = c.width != .auto or c.margin[1] == .auto or c.margin[3] == .auto or item.replaced != null;
            const content = if (fits) try l.fitWidth(item, area) else constrainWidth(c, area - margins[1] - margins[3] - edges.horizontal(), area, edges);
            try l.independent(item, 0, 0, area, content, null);
            heights[cell.row] = @max(heights[cell.row], item.height + margins[0] + margins[2]);
        }
        for (items, cells) |item, cell| {
            const c = item.style;
            var left = x + spread.start + (column_gap + spread.between) * @as(f32, @floatFromInt(cell.column));
            for (widths[0..cell.column]) |w| left += w;
            var top = y + row_gap * @as(f32, @floatFromInt(cell.row));
            for (heights[0..cell.row]) |h| top += h;
            var area = column_gap * @as(f32, @floatFromInt(cell.span - 1));
            for (widths[cell.column..][0..cell.span]) |w| area += w;
            const edges: Edges = .init(c, area);
            const margins = usedMargins(c, area);
            var as_item: Item = .{ .box = item, .edges = edges, .margins = margins, .base = 0, .min = 0, .max = 0, .main_extra = 0, .cross_extra = 0 };
            if (stretches(s, &as_item, true) and item.replaced == null) {
                const h = constrainHeight(c, heights[cell.row] - margins[0] - margins[2] - edges.top - edges.bottom, edges);
                if (isFlexible(c) and h + edges.top + edges.bottom != item.height) {
                    try l.independent(item, 0, 0, area, item.width - edges.horizontal(), h);
                } else item.height = h + edges.top + edges.bottom;
            }
            left += alignItem(&.{ .align_items = .start }, &as_item, false, area);
            top += alignItem(s, &as_item, true, heights[cell.row]);
            translate(item, left - item.x, top - item.y);
            l.shift(item, area);
        }
        var bottom = y + row_gap * @as(f32, @floatFromInt(heights.len - 1));
        for (heights) |h| bottom += h;
        return bottom;
    }

    fn autoSpan(s: *const Style) usize {
        for (s.grid_column) |line| if (line == .span) return line.span;
        return 1;
    }

    fn definiteCell(s: *const Style, explicit: usize) ?[2]usize {
        var lines_at: [2]?usize = .{ null, null };
        for (&lines_at, s.grid_column) |*at, line| if (line == .line) {
            const n: i32 = line.line;
            at.* = @intCast(std.math.clamp(if (n > 0) n - 1 else @as(i32, @intCast(explicit)) + 1 + n, 0, css.max_tracks - 1));
        };
        if (lines_at[0]) |start| {
            const end = lines_at[1] orelse return .{ start, autoSpan(s) };
            if (end > start) return .{ start, end - start };
            return if (end < start) .{ end, start - end } else .{ start, 1 };
        }
        const end = lines_at[1] orelse return null;
        const span = @min(autoSpan(s), @max(1, end));
        return .{ end -| span, span };
    }

    fn sizeColumns(l: *Layout, s: *const Style, items: []const *Box, cells: []const Cell, widths: []f32, available: f32) Allocator.Error!void {
        var fractions: f32 = 0;
        var remaining = available;
        var autos: f32 = 0;
        for (widths, 0..) |*w, i| {
            const track: css.Track = if (i < s.grid_columns.len) s.grid_columns[i] else .auto;
            w.* = 0;
            switch (track) {
                .fraction => |f| fractions += f,
                .length => |v| w.* = @max(0, snap(v.resolve(available))),
                .auto => {
                    autos += 1;
                    for (items, cells) |item, cell| {
                        if (cell.column == i and cell.span == 1) w.* = @max(w.*, try l.contribution(item, .max_content));
                    }
                },
            }
            remaining -= w.*;
        }
        if (fractions == 0 and autos == 0) return;
        if (fractions == 0 and remaining > 0 and s.justify_content != .normal and s.justify_content != .stretch) return;
        for (widths, 0..) |*w, i| {
            const track: css.Track = if (i < s.grid_columns.len) s.grid_columns[i] else .auto;
            switch (track) {
                .fraction => |f| w.* = @max(0, snap(remaining * f / @max(1, fractions))),
                .auto => if (fractions == 0) {
                    w.* = @max(0, w.* + snap(remaining / autos));
                },
                .length => {},
            }
        }
    }

    const FontMetrics = struct {
        ascent: f32,
        descent: f32,
        above: f32,
        below: f32,
        text: Library.TextStyle,
    };

    fn fontMetrics(l: *Layout, s: *const Style) Allocator.Error!FontMetrics {
        const text = try textStyle(l.lib, s);
        return faceMetrics(text, text.face, s);
    }

    fn faceMetrics(text: Library.TextStyle, face: *Library.Face, s: *const Style) FontMetrics {
        const font = face.font();
        const scale = face.scale(s.font_size);
        const ascent = @round(font.ascent * scale);
        const descent = @round(font.descent * scale);
        const line_height = snap(switch (s.line_height) {
            .normal => ascent + descent + @round(font.line_gap * scale),
            .number => |n| n * s.font_size,
            .px => |v| v,
        });
        const above = ascent + @floor((line_height - ascent - descent) / 2);
        return .{ .ascent = ascent, .descent = descent, .above = above, .below = line_height - above, .text = text };
    }

    const LinesResult = struct { bottom: f32, width: f32 };

    fn lines(l: *Layout, box: *Box, x: f32, y: f32, width: f32, floats: *Floats) Allocator.Error!LinesResult {
        var breaker: LineBreaker = .{
            .l = l,
            .block = box.style,
            .strut = try l.fontMetrics(box.style),
            .floats = floats,
            .x = x,
            .y = y,
            .width = width,
            .indent = snap(box.style.text_indent.resolve(if (width == unbounded) 0 else width)),
        };
        breaker.startLine();
        for (box.inlines) |*item| try breaker.add(item);
        try breaker.finishLine(breaker.line.items.len, true);
        box.fragments = breaker.done.items;
        return .{ .bottom = breaker.y, .width = breaker.widest + breaker.float_width };
    }
};

const Distribution = struct {
    start: f32,
    between: f32,

    const none: Distribution = .{ .start = 0, .between = 0 };

    fn init(how: css.Align, free: f32, count: usize) Distribution {
        const n: f32 = @floatFromInt(count);
        return switch (how) {
            .center => .{ .start = snap(free / 2), .between = 0 },
            .end => .{ .start = free, .between = 0 },
            .space_between => if (count > 1 and free > 0) .{ .start = 0, .between = snap(free / (n - 1)) } else .none,
            .space_around => if (free > 0) .{ .start = snap(free / n / 2), .between = snap(free / n) } else .none,
            .space_evenly => if (free > 0) .{ .start = snap(free / (n + 1)), .between = snap(free / (n + 1)) } else .none,
            else => .none,
        };
    }
};

const LineBreaker = struct {
    l: *Layout,
    block: *const Style,
    strut: Layout.FontMetrics,
    floats: *Floats,
    x: f32,
    y: f32,
    width: f32,
    line_x: f32 = 0,
    line_width: f32 = 0,
    indent: f32,
    pen: f32 = 0,
    line: std.ArrayList(Piece) = .empty,
    break_at: ?usize = null,
    has_content: bool = false,
    delayed: std.ArrayList(*Box) = .empty,
    open: std.ArrayList(Origin) = .empty,
    done: std.ArrayList(Fragment) = .empty,
    widest: f32 = 0,
    float_width: f32 = 0,

    const Piece = struct {
        content: union(enum) { text: []const u8, open: bool, close: bool, line_break, box: *Box },
        origin: Origin,
        x: f32 = 0,
        width: f32,
        margin: [2]f32 = .{ 0, 0 },
        space: bool = false,
        ascent: f32 = 0,
        descent: f32 = 0,
        extent: ?[2]f32,
        shift: f32 = 0,
        skip: bool = false,
    };

    fn startLine(b: *LineBreaker) void {
        const free = b.floats.available(b.y, b.x, b.x + b.width);
        b.line_x = free[0];
        b.line_width = if (b.width == unbounded) unbounded else free[1] - free[0];
        if (b.line.items.len == 0) b.pen = b.indent;
    }

    fn isMeasuring(b: *LineBreaker) ?Extent {
        return if (b.width == unbounded) .max_content else if (b.width == 0) .min_content else null;
    }

    fn add(b: *LineBreaker, item: *const Inline) Allocator.Error!void {
        const arena = b.l.arena;
        switch (item.*) {
            .text => |t| try b.text(t),
            .line_break => |origin| {
                try b.breakPiece(origin);
                try b.finishLine(b.line.items.len, false);
            },
            .edge => |e| {
                const m = try b.l.fontMetrics(e.origin.style);
                const total = e.painted + e.margin;
                if (e.painted != 0) try b.wrapFor(total);
                if (!e.before) if (b.break_at) |at| if (at == b.line.items.len) {
                    b.break_at = at + 1;
                };
                const shift = b.shiftOf(e.origin.style);
                try b.line.append(arena, .{
                    .content = if (e.before) .{ .open = e.cut } else .{ .close = e.cut },
                    .origin = e.origin,
                    .width = e.painted,
                    .margin = if (e.before) .{ e.margin, 0 } else .{ 0, e.margin },
                    .ascent = m.ascent,
                    .descent = m.descent,
                    .extent = if (total != 0) .{ m.above - shift, m.below + shift } else null,
                    .shift = shift,
                });
                b.pen += total;
                if (e.painted != 0) b.has_content = true;
            },
            .box => |box| {
                const s = box.style;
                const margins = usedMargins(s, b.width);
                const total = if (b.isMeasuring()) |extent| try b.l.contribution(box, extent) else blk: {
                    try b.l.independent(box, 0, 0, b.width, try b.l.fitWidth(box, b.width), null);
                    break :blk margins[3] + box.width + margins[1];
                };
                if (b.line.items.len > 0 and s.white_space.wraps()) b.break_at = b.line.items.len;
                try b.wrapFor(total);
                const above = margins[0] + ((if (box.clip) null else lastBaseline(box)) orelse box.height + margins[2]);
                const height = margins[0] + box.height + margins[2];
                const middle = @round(height / 2 + b.strut.text.face.font().x_height * b.strut.text.face.scale(b.block.font_size) / 2);
                const shift = if (s.vertical_align == .middle) above - middle else b.shiftOf(s);
                try b.line.append(arena, .{
                    .content = .{ .box = box },
                    .origin = .{ .node = box.node.?, .style = s },
                    .width = total,
                    .ascent = above,
                    .descent = height - above,
                    .extent = .{ above - shift, height - above + shift },
                    .shift = shift,
                });
                b.pen += total;
                b.has_content = true;
                b.break_at = b.line.items.len;
            },
            .float => |box| {
                if (b.isMeasuring()) |extent| {
                    const w = try b.l.contribution(box, extent);
                    if (extent == .max_content) b.float_width += w else b.widest = @max(b.widest, w);
                    return;
                }
                const margins = usedMargins(box.style, b.width);
                try b.l.independent(box, 0, 0, b.width, try b.l.fitWidth(box, b.width), null);
                if (b.has_content and b.pen + box.width + margins[1] + margins[3] > b.line_width) return b.delayed.append(arena, box);
                try b.placeFloat(box);
            },
        }
    }

    fn placeFloat(b: *LineBreaker, box: *Box) Allocator.Error!void {
        const s = box.style;
        const margins = usedMargins(s, b.width);
        const width = box.width + margins[1] + margins[3];
        var y = b.y;
        if (s.clear != .none) y = @max(y, b.floats.bottom(s.clear));
        for (b.floats.items.items) |i| y = @max(y, i.top);
        var free = b.floats.available(y, b.x, b.x + b.width);
        while (free[1] - free[0] < width) {
            y = b.floats.next(y) orelse break;
            free = b.floats.available(y, b.x, b.x + b.width);
        }
        const left = if (s.float == .left) free[0] else free[1] - width;
        translate(box, left + margins[3] - box.x, y + margins[0] - box.y);
        try b.floats.items.append(b.l.arena, .{
            .side = s.float,
            .left = left,
            .right = left + width,
            .top = y,
            .bottom = y + box.height + margins[0] + margins[2],
        });
        try b.done.append(b.l.arena, .{
            .x = box.x,
            .baseline = box.y,
            .width = box.width,
            .top = box.y,
            .height = box.height,
            .content = .{ .box = box },
            .origin = .{ .node = box.node.?, .style = s },
        });
        b.startLine();
    }

    fn shiftOf(b: *LineBreaker, s: *const Style) f32 {
        return switch (s.vertical_align) {
            .sub => @round(b.block.font_size * 0.2),
            .super => @round(b.block.font_size * -0.34),
            else => 0,
        };
    }

    fn breakPiece(b: *LineBreaker, origin: Origin) Allocator.Error!void {
        const m = try b.l.fontMetrics(origin.style);
        const shift = b.shiftOf(origin.style);
        try b.line.append(b.l.arena, .{ .content = .line_break, .origin = origin, .width = 0, .extent = .{ m.above - shift, m.below + shift } });
        b.has_content = true;
    }

    fn text(b: *LineBreaker, t: Inline.Text) Allocator.Error!void {
        const ws = t.origin.style.white_space;
        const m = try b.l.fontMetrics(t.origin.style);
        const shift = b.shiftOf(t.origin.style);
        var glyphs: Library.GlyphIterator = .{ .lib = b.l.lib, .style = m.text, .text = t.text };
        var pos: usize = 0;
        while (pos < t.text.len) {
            if (t.text[pos] == '\n') {
                try b.breakPiece(t.origin);
                try b.finishLine(b.line.items.len, false);
                pos += 1;
                continue;
            }
            const start = pos;
            const is_space = t.text[pos] == ' ';
            var can_break_after = false;
            if (is_space) {
                while (pos < t.text.len and t.text[pos] == ' ') pos += 1;
            } else {
                pos = wordEnd(t.text, pos, &can_break_after);
            }
            const before = glyphs.x;
            var above = m.above;
            var below = m.below;
            while (glyphs.pos < pos) {
                const glyph = try glyphs.next() orelse break;
                if (glyph.face == m.text.face or t.origin.style.line_height != .normal) continue;
                const other = Layout.faceMetrics(m.text, glyph.face, t.origin.style);
                above = @max(above, other.above);
                below = @max(below, other.below);
            }
            const collapsible = is_space and ws.collapses();
            if (collapsible and !b.has_content) continue;
            const width = glyphs.x - before;
            if (!is_space and ws.wraps()) try b.wrapFor(width);
            try b.line.append(b.l.arena, .{
                .content = .{ .text = t.text[start..pos] },
                .origin = t.origin,
                .width = width,
                .space = collapsible,
                .ascent = m.ascent,
                .descent = m.descent,
                .extent = .{ above - shift, below + shift },
                .shift = shift,
            });
            b.pen += width;
            if (!collapsible) b.has_content = true;
            if (ws.wraps() and (is_space or can_break_after)) b.break_at = b.line.items.len;
        }
        b.pen = snapUp(b.pen);
    }

    fn wrapFor(b: *LineBreaker, width: f32) Allocator.Error!void {
        const tolerance = 1.0 / 32.0;
        while (b.pen + width > b.line_width + tolerance) {
            if (!b.has_content) {
                if (b.isMeasuring() != null or b.line_width >= b.width) return;
                b.y = b.floats.next(b.y) orelse return;
                b.startLine();
                continue;
            }
            const at = b.break_at orelse return;
            if (at == 0) return;
            try b.finishLine(at, false);
        }
    }

    fn finishLine(b: *LineBreaker, count: usize, last: bool) Allocator.Error!void {
        const pieces = b.line.items;
        var i = count;
        while (i > 0) {
            i -= 1;
            const p = &pieces[i];
            if (p.space) p.skip = true else if (p.content == .text or p.content == .box) break;
        }
        const is_empty = for (pieces[0..count]) |p| {
            if (!p.skip and p.extent != null) break false;
        } else true;
        if (last and is_empty) {
            for (b.delayed.items) |box| try b.placeFloat(box);
            return;
        }

        var pen = b.indent;
        var above = b.strut.above;
        var below = b.strut.below;
        var tallest: f32 = 0;
        for (pieces[0..count], 0..) |*p, at| {
            if (p.skip) continue;
            p.x = pen;
            if (p.content == .text) {
                const string = &p.content.text;
                for (pieces[at + 1 .. count]) |*q| {
                    if (q.skip or q.content != .text or q.origin.node != p.origin.node or q.content.text.ptr != string.ptr + string.len) break;
                    string.len += q.content.text.len;
                    q.skip = true;
                }
                p.width = snapUp(try b.l.lib.textWidth(try textStyle(b.l.lib, p.origin.style), string.*));
            }
            pen += p.width + p.margin[0] + p.margin[1];
            const extent = p.extent orelse continue;
            switch (p.origin.style.vertical_align) {
                .top, .bottom => tallest = @max(tallest, extent[0] + extent[1]),
                else => {
                    above = @max(above, extent[0]);
                    below = @max(below, extent[1]);
                },
            }
        }
        below = @max(below, tallest - above);
        b.widest = @max(b.widest, pen);
        if (b.isMeasuring() == null) {
            const free = @max(0, b.line_width - pen);
            const left = b.line_x + switch (b.block.text_align) {
                .left => 0,
                .center => snap(free / 2),
                .right => free,
            };
            try b.emit(pieces[0..count], left, left + pen, b.y + above, .{ above, below });
        }
        b.y += above + below;
        b.indent = 0;

        const rest = pieces.len - count;
        b.has_content = false;
        b.pen = 0;
        for (0..rest) |n| {
            pieces[n] = pieces[count + n];
            const p = pieces[n];
            b.pen += p.width + p.margin[0] + p.margin[1];
            if (!p.space and (p.width != 0 or p.content == .text)) b.has_content = true;
        }
        b.line.shrinkRetainingCapacity(rest);
        b.break_at = null;
        const delayed = b.delayed.items;
        b.delayed = .empty;
        for (delayed) |box| try b.placeFloat(box);
        b.startLine();
    }

    fn emit(b: *LineBreaker, pieces: []const Piece, left: f32, right: f32, baseline: f32, line: [2]f32) Allocator.Error!void {
        const arena = b.l.arena;
        var pending: std.ArrayList(?usize) = .empty;
        for (b.open.items) |origin| {
            const m = try b.l.fontMetrics(origin.style);
            try pending.append(arena, try b.elementFragment(origin, left, baseline + b.shiftOf(origin.style), m.ascent, m.descent, false));
        }
        for (pieces) |p| {
            if (p.skip) continue;
            const x = left + p.x + p.margin[0];
            const at = baseline + p.shift;
            switch (p.content) {
                .line_break => {},
                .open => |cut| {
                    try b.open.append(arena, p.origin);
                    try pending.append(arena, try b.elementFragment(p.origin, x, at, p.ascent, p.descent, !cut));
                },
                .close => |cut| {
                    _ = b.open.pop();
                    if (pending.pop().?) |index| {
                        const f = &b.done.items[index];
                        f.width = x + p.width - f.x;
                        f.content.element[1] = !cut;
                    }
                },
                .text => |string| if (string.len > 0) try b.done.append(arena, .{
                    .x = x,
                    .baseline = at,
                    .width = p.width,
                    .top = at - p.ascent,
                    .height = p.ascent + p.descent,
                    .content = .{ .text = string },
                    .origin = p.origin,
                }),
                .box => |box| {
                    const margins = usedMargins(box.style, b.width);
                    const top = switch (box.style.vertical_align) {
                        .top => baseline - line[0],
                        .bottom => baseline + line[1] - p.ascent - p.descent,
                        else => at - p.ascent,
                    };
                    translate(box, x + margins[3] - box.x, top + margins[0] - box.y);
                    b.l.shift(box, b.width);
                    try b.done.append(arena, .{
                        .x = box.x,
                        .baseline = at,
                        .width = box.width,
                        .top = box.y,
                        .height = box.height,
                        .content = .{ .box = box },
                        .origin = p.origin,
                    });
                },
            }
        }
        for (pending.items) |index| if (index) |n| {
            const f = &b.done.items[n];
            f.width = right - f.x;
        };
    }

    fn elementFragment(b: *LineBreaker, origin: Origin, x: f32, baseline: f32, ascent: f32, descent: f32, first: bool) Allocator.Error!?usize {
        const s = origin.style;
        const edges: Edges = .init(s, 0);
        if (s.background.a == 0 and edges.top == 0 and edges.bottom == 0 and edges.horizontal() == 0) return null;
        try b.done.append(b.l.arena, .{
            .x = x,
            .baseline = baseline,
            .width = 0,
            .top = baseline - ascent - edges.top,
            .height = ascent + descent + edges.top + edges.bottom,
            .content = .{ .element = .{ first, false } },
            .origin = origin,
        });
        return b.done.items.len - 1;
    }
};

fn wordEnd(text: []const u8, start: usize, can_break_after: *bool) usize {
    var pos = start;
    while (pos < text.len and text[pos] != ' ' and text[pos] != '\n') {
        const before = pos;
        const cp = Library.decode(text, &pos);
        const at_end = pos >= text.len or text[pos] == ' ' or text[pos] == '\n';
        if (cp == '-' and before > start and !at_end and std.ascii.isAlphabetic(text[pos])) {
            can_break_after.* = true;
            return pos;
        }
        const ideograph = switch (cp) {
            0x2E80...0x2FFF, 0x3040...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x3FFFF => true,
            else => false,
        };
        if (ideograph or cp == 0x200B) {
            can_break_after.* = true;
            return pos;
        }
    }
    return pos;
}

fn translate(box: *Box, dx: f32, dy: f32) void {
    box.x += dx;
    box.y += dy;
    for (box.fragments) |*f| {
        f.x += dx;
        f.top += dy;
        f.baseline += dy;
        if (f.content == .box) translate(f.content.box, dx, dy);
    }
    for (box.children) |c| translate(c, dx, dy);
}

fn lastBaseline(box: *const Box) ?f32 {
    if (box.fragments.len > 0) return box.fragments[box.fragments.len - 1].baseline - box.y;
    var i = box.children.len;
    while (i > 0) {
        i -= 1;
        const child = box.children[i];
        if (lastBaseline(child)) |b| return b + child.y - box.y;
    }
    return null;
}

const Edges = struct {
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,

    fn init(s: *const Style, container_width: f32) Edges {
        var v: [4]f32 = undefined;
        for (&v, s.border, s.padding) |*e, border, padding| e.* = border.used() + @max(0, snap(padding.resolve(container_width)));
        return .{ .top = v[0], .right = v[1], .bottom = v[2], .left = v[3] };
    }

    fn horizontal(e: Edges) f32 {
        return e.left + e.right;
    }
};

fn usedMargins(s: *const Style, container_width: f32) [4]f32 {
    var v: [4]f32 = undefined;
    for (&v, s.margin) |*m, margin| m.* = snap(margin.resolve(container_width));
    return v;
}

fn isPercent(l: css.Length) bool {
    return l == .value and l.value.percent != 0;
}

fn contentWidth(s: *const Style, value: css.Length, container_width: f32, edges: Edges) ?f32 {
    const w = snap(value.resolveOrNull(container_width) orelse return null);
    return @max(0, if (s.border_box) w - edges.horizontal() else w);
}

fn constrainWidth(s: *const Style, width: f32, container_width: f32, edges: Edges) f32 {
    var w = width;
    if (contentWidth(s, s.max_width, container_width, edges)) |max| w = @min(w, max);
    if (contentWidth(s, s.min_width, container_width, edges)) |min| w = @max(w, min);
    return @max(0, w);
}

fn contentHeight(s: *const Style, value: css.Length, edges: Edges) ?f32 {
    if (value == .auto or value.value.percent != 0) return null;
    const h = snap(value.value.px);
    return if (s.border_box) @max(0, h - edges.top - edges.bottom) else h;
}

fn constrainHeight(s: *const Style, height: f32, edges: Edges) f32 {
    var h = height;
    if (contentHeight(s, s.max_height, edges)) |max| h = @min(h, max);
    if (contentHeight(s, s.min_height, edges)) |min| h = @max(h, min);
    return @max(0, h);
}

fn replacedSize(s: *const Style, natural: svg.Size, container_width: ?f32) [2]f32 {
    const base = container_width orelse 0;
    const edges: Edges = .init(s, base);
    const known = struct {
        fn known(l: css.Length, container: ?f32) css.Length {
            return if (container == null and isPercent(l)) .auto else l;
        }
    }.known;
    const min_w = contentWidth(s, known(s.min_width, container_width), base, edges) orelse 0;
    const max_w = @max(min_w, contentWidth(s, known(s.max_width, container_width), base, edges) orelse unbounded);
    const min_h = contentHeight(s, s.min_height, edges) orelse 0;
    const max_h = @max(min_h, contentHeight(s, s.max_height, edges) orelse unbounded);
    const specified_w = contentWidth(s, known(s.width, container_width), base, edges);
    const specified_h = contentHeight(s, s.height, edges);
    const ratio = if (natural.ratio) |r| (if (r > 0 and std.math.isFinite(r)) r else null) else null;

    if (specified_w) |w| {
        const width = std.math.clamp(w, min_w, max_w);
        const h = specified_h orelse if (ratio) |r| width / r else natural.height orelse 150;
        return .{ width, std.math.clamp(snap(h), min_h, max_h) };
    }
    if (specified_h) |h| {
        const height = std.math.clamp(h, min_h, max_h);
        const w = if (ratio) |r| height * r else natural.width orelse 300;
        return .{ std.math.clamp(snap(w), min_w, max_w), height };
    }
    var w = natural.width orelse if (natural.height != null and ratio != null)
        natural.height.? * ratio.?
    else if (ratio != null)
        @max(0, base - usedMargins(s, base)[1] - usedMargins(s, base)[3] - edges.horizontal())
    else
        300;
    var h = natural.height orelse if (ratio) |r| w / r else 150;
    if (ratio) |r| {
        if (w > max_w) {
            w = max_w;
            h = w / r;
        }
        if (h > max_h) {
            h = max_h;
            w = h * r;
        }
        if (w < min_w) {
            w = min_w;
            h = w / r;
        }
        if (h < min_h) {
            h = min_h;
            w = h * r;
        }
    }
    if (ratio != null and natural.width == null and natural.height == null) w = snap(h) * ratio.?;
    return .{ std.math.clamp(snap(w), min_w, max_w), std.math.clamp(snap(h), min_h, max_h) };
}

pub fn textStyle(lib: *Library, s: *const Style) Allocator.Error!Library.TextStyle {
    return .{
        .face = try lib.select(.{ .families = s.font_family, .weight = s.font_weight, .italic = s.italic }),
        .size = s.font_size,
        .letter_spacing = s.letter_spacing,
    };
}

const TestLayout = struct {
    arena: std.heap.ArenaAllocator,
    lib: *Library,
    document: dom.Document,
    tree: Tree,

    fn init(html: []const u8) !*TestLayout {
        const gpa = std.testing.allocator;
        var environ: std.process.Environ.Map = .init(gpa);
        defer environ.deinit();
        const lib = Library.init(gpa, std.testing.io, &environ) catch return error.SkipZigTest;
        errdefer lib.deinit();
        const t = try gpa.create(TestLayout);
        errdefer gpa.destroy(t);
        t.* = .{ .arena = .init(gpa), .lib = lib, .document = undefined, .tree = undefined };
        errdefer t.arena.deinit();
        const arena = t.arena.allocator();
        const parser = @import("css/parser.zig");
        t.document = try @import("html/TreeBuilder.zig").parse(arena, html);
        const ua = try parser.parseStylesheet(arena, @embedFile("css/ua.css") ++ "body { margin: 0; line-height: 20px }");
        const viewport: css.Viewport = .{ .width = 400, .height = 300 };
        const styles = try css.computeStyles(arena, &t.document, .{ .user_agent = &ua, .author = &.{} }, viewport);
        t.tree = try layoutDocument(arena, lib, &t.document, &styles, &.{}, viewport);
        return t;
    }

    fn deinit(t: *TestLayout) void {
        t.lib.deinit();
        t.arena.deinit();
        std.testing.allocator.destroy(t);
    }

    fn box(t: *TestLayout, id: []const u8) *const Box {
        return find(t.tree.root.?, t.document.findFragment(id).?).?;
    }

    fn find(b: *const Box, node: *const Node) ?*const Box {
        if (b.node == node) return b;
        for (b.children) |c| if (find(c, node)) |r| return r;
        for (b.fragments) |f| if (f.content == .box) if (find(f.content.box, node)) |r| return r;
        return null;
    }

    fn expectRect(t: *TestLayout, id: []const u8, x: f32, y: f32, w: f32, h: f32) !void {
        const b = t.box(id);
        std.testing.expectEqual([4]f32{ x, y, w, h }, [4]f32{ b.x, b.y, b.width, b.height }) catch |err| {
            std.debug.print("box: #{s}\n", .{id});
            return err;
        };
    }
};

test "margins collapse between siblings, through parents and through empty boxes" {
    const t = try TestLayout.init(
        \\<!doctype html><div id=a style="margin:10px 0"><div id=b style="margin:30px 0 5px;height:10px"></div></div>
        \\<div id=e style="margin:25px 0"></div>
        \\<div id=c style="margin-top:-5px;height:10px"></div>
        \\<div id=d style="margin-top:10px;border-top:1px solid;padding-bottom:1px"><div id=f style="margin:7px;height:3px"></div></div>
    );
    defer t.deinit();
    try t.expectRect("a", 0, 30, 400, 10);
    try t.expectRect("b", 0, 30, 400, 10);
    try t.expectRect("c", 0, 60, 400, 10);
    try t.expectRect("d", 0, 80, 400, 19);
    try t.expectRect("f", 7, 88, 386, 3);
    try std.testing.expectEqual(99, t.tree.height);
}

test "widths, box sizing and auto margins" {
    const t = try TestLayout.init(
        \\<!doctype html><div id=a style="width:50%;padding:5px;margin:0 auto;height:1px"></div>
        \\<div id=b style="width:100px;box-sizing:border-box;padding:10px;border:1px solid;margin-left:auto;height:40px"></div>
        \\<div id=c style="max-width:150px;margin:0 auto;height:1px"><div id=d style="width:10px;min-width:20%;height:1px"></div></div>
    );
    defer t.deinit();
    try t.expectRect("a", 95, 0, 210, 11);
    try t.expectRect("b", 300, 11, 100, 40);
    try t.expectRect("c", 125, 51, 150, 1);
    try t.expectRect("d", 125, 51, 30, 1);
}

test "inline content wraps, collapses space and mixes with blocks" {
    const t = try TestLayout.init(
        \\<!doctype html><div id=a>one<div id=b>two</div> three <span id=s> four</span></div>
        \\<div id=w style="width:1px">aa bb<b>cc</b> dd-ee</div>
        \\<pre id=p>x
        \\  y</pre>
        \\<div id=n>
        \\</div><div id=r>a<br><br>b<br></div>
    );
    defer t.deinit();
    try t.expectRect("b", 0, 20, 400, 20);
    try std.testing.expectEqual(60, t.box("a").height);
    const last = t.box("a").children[2].fragments;
    try std.testing.expectEqualStrings("three ", last[0].content.text);
    try std.testing.expectEqualStrings("four", last[1].content.text);
    try std.testing.expectEqual(80, t.box("w").height);
    try std.testing.expectEqual(5, t.box("w").fragments.len);
    try std.testing.expectEqualStrings("  y", t.box("p").fragments[1].content.text);
    try std.testing.expectEqual(0, t.box("n").height);
    try std.testing.expectEqual(60, t.box("r").height);
}

test "inline-blocks shrink to fit and hit testing finds them" {
    const t = try TestLayout.init(
        \\<!doctype html><div style="text-align:right"><span id=a style="display:inline-block;padding:3px"><i id=i>word</i></span></div>
        \\<a id=l href=x>link</a>
    );
    defer t.deinit();
    const a = t.box("a");
    try std.testing.expectEqual(26, a.height);
    try std.testing.expect(a.width > 20 and a.width < 60);
    try std.testing.expectApproxEqAbs(400, a.x + a.width, 0.01);
    const word = t.tree.hit(a.x + 10, a.y + 12).?;
    try std.testing.expectEqualStrings("word", word.data.text.items);
    const l = t.document.findFragment("l").?;
    const top = t.tree.top(l).?;
    try std.testing.expectEqual(l, t.tree.hit(2, top + 5).?.parent.?);
}

test "random documents survive styling, layout and painting" {
    const gpa = std.testing.allocator;
    const Canvas = @import("Canvas.zig");
    const Painter = @import("paint.zig").Painter;
    const parser = @import("css/parser.zig");
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    const lib = Library.init(gpa, std.testing.io, &environ) catch return error.SkipZigTest;
    defer lib.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pixels: [100 * 80]u32 = undefined;

    const tags = [_][]const u8{ "div", "p", "span", "b", "ul", "li", "table", "td", "pre", "a", "input", "img alt=x", "br", "hr", "select", "h1", "/div", "/p", "/span", "/b", "/ul", "/li", "/table", "/pre" };
    const texts = [_][]const u8{ "word ", "a-b", "\u{4e2d}\u{6587}", "\xff\xc3", "\n", "  ", "&nbsp;", "\u{200b}", "\t" };
    const properties = [_][]const u8{ "margin", "padding", "border", "width", "height", "min-width", "max-width", "min-height", "display", "font-size", "line-height", "font", "text-indent", "text-align", "white-space", "letter-spacing", "vertical-align", "background", "box-sizing", "list-style", "color", "float", "clear", "flex", "gap", "flex-wrap", "grid-template-columns", "position", "border-radius", "overflow", "max-height" };
    const vals = [_][]const u8{
        "0",            "-1e30px",          "1e30px",       "-50%",           "1000%",       "3px",           "auto",     "calc(100% - 5px)", "calc(1px / 0)", "inherit",  "initial", "1px solid red",
        "9e9px dotted", "3px dashed #1234", "inline-block", "block",          "inline",      "list-item",     "pre",      "nowrap",           "pre-wrap",      "0.0001px", "super",   "1e9",
        "right",        "center",           "border-box",   "10px/2 mono",    "lower-roman", "var(--x, 4px)", "-2em",     "thick double",     "flex",          "grid",     "left",    "right",
        "both",         "wrap",             "1fr 2fr",      "repeat(3, 1fr)", "hidden",      "50%",           "relative", "inline-flex",
    };
    var prng: std.Random.DefaultPrng = .init(42);
    const r = prng.random();
    for (0..400) |_| {
        _ = arena_state.reset(.retain_capacity);
        var html: std.ArrayList(u8) = .empty;
        for (0..r.uintLessThan(usize, 40)) |_| {
            const tag = tags[r.uintLessThan(usize, tags.len)];
            try html.print(arena, "<{s}", .{tag});
            if (tag[0] != '/') {
                try html.appendSlice(arena, " style='");
                for (0..r.uintLessThan(usize, 4)) |_| try html.print(arena, "{s}:{s};", .{ properties[r.uintLessThan(usize, properties.len)], vals[r.uintLessThan(usize, vals.len)] });
                try html.append(arena, '\'');
            }
            try html.print(arena, ">{s}", .{texts[r.uintLessThan(usize, texts.len)]});
        }
        errdefer std.debug.print("input: {s}\n", .{html.items});
        const doc = try @import("html/TreeBuilder.zig").parse(arena, html.items);
        const ua = try parser.parseStylesheet(arena, @embedFile("css/ua.css"));
        const width: f32 = @floatFromInt(r.uintLessThan(u32, 300) + 1);
        const viewport: css.Viewport = .{ .width = width, .height = 80 };
        const styles = try css.computeStyles(arena, &doc, .{ .user_agent = &ua, .author = &.{} }, viewport);
        const tree = try layoutDocument(arena, lib, &doc, &styles, &.{}, viewport);
        try std.testing.expect(!std.math.isNan(tree.height));
        _ = tree.hit(r.float(f32) * width, r.float(f32) * 80);
        var canvas: Canvas = .init(&pixels, 100, 80);
        var painter: Painter = .{ .canvas = &canvas, .lib = lib, .scale = 0.5 + r.float(f32) * 2, .y = -r.float(f32) * 100 };
        try painter.document(tree);
    }
}
