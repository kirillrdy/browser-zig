const std = @import("std");
const Allocator = std.mem.Allocator;
const forms = @import("web/forms.zig");
const dom = @import("dom.zig");
const Node = dom.Node;
const css = @import("css/style.zig");
const Style = css.Style;
const Image = @import("Image.zig");
const Library = @import("font/Library.zig");
const Path = @import("Path.zig");
const svg = @import("image/svg.zig");
const Builder = @import("layout/Builder.zig");
const LineBreaker = @import("layout/LineBreaker.zig");
const grid = @import("layout/grid.zig");
const table = @import("layout/table.zig");
const sizes = @import("layout/sizes.zig");
const columns = @import("layout/columns.zig");
const Edges = sizes.Edges;
const Distribution = sizes.Distribution;
const usedMargins = sizes.usedMargins;
const contentWidth = sizes.contentWidth;
const contentHeight = sizes.contentHeight;
const constrainHeight = sizes.constrainHeight;
const replacedSize = sizes.replacedSize;
const isPercent = sizes.isPercent;
pub const unbounded = sizes.unbounded;
pub const snap = sizes.snap;
pub const textStyle = sizes.textStyle;

pub const Box = struct {
    node: ?*Node,
    style: *const Style,
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    parent: ?*Box = null,
    children: []const *Box = &.{},
    inlines: []Inline = &.{},
    replaced: ?Replaced = null,
    fragments: []Fragment = &.{},
    marker: ?Marker = null,
    table: ?*table.Table = null,
    own_style: ?*const Style = null,
    background_image: ?*const Image = null,
    clip: bool = false,
    placed: bool = false,
    has_floats: bool = false,
    has_positioned: bool = false,
    wants_height: bool = false,
    has_layers: bool = false,
    is_pseudo: bool = false,
    level: u8 = 0,
    content_shift: f32 = 0,
    through: [2]f32 = .{ 0, 0 },
    flow: ?Flow = null,
    contents: ?Contents = null,
    measured: [2]?Contents = .{ null, null },
    intrinsic: [2]?f32 = .{ null, null },
    area: Area = .{},
    static: ?[2]f32 = null,
    columns: ?*columns.Columns = null,
    home: ?*Box = null,
    tallest: f32 = 0,
    spans: bool = false,
    has_breaks: bool = false,

    pub const Area = struct { x: ?[2]f32 = null, y: ?[2]f32 = null };

    const Flow = struct {
        width: f32,
        base: ?f32,
        is_rtl: bool,
        x: f32,
        y: f32,
        first: ?Cursor.First,
        end: f32,
        positive: f32,
        negative: f32,
    };

    const Contents = struct {
        container: f32,
        width: f32,
        height: ?f32,
        base: ?f32,
        result: f32,

        fn matches(c: Contents, container: f32, width: f32, height: ?f32, base: ?f32) bool {
            return c.container == container and c.width == width and c.height == height and c.base == base;
        }
    };

    pub fn isOut(box: *const Box) bool {
        return box.style.position == .absolute or box.style.position == .fixed;
    }

    pub fn isLayer(box: *const Box) bool {
        const s = box.style;
        return s.position != .static or s.opacity < 1 or s.transform.len > 0;
    }

    pub fn isIndependent(box: *const Box) bool {
        if (box.replaced != null or box.clip or box.table != null or box.isOut() or box.spans or columns.isMulticol(box)) return true;
        return switch (box.style.display) {
            .block, .list_item, .table_row_group, .table_header_group, .table_footer_group, .table_row, .table_caption => box.style.float != .none,
            else => true,
        };
    }

    pub fn isInRightToLeft(box: *const Box) bool {
        return if (box.parent) |p| p.style.is_rtl else box.style.is_rtl;
    }

    pub fn holds(box: *const Box, position: css.Position) bool {
        if (box.node == null) return false;
        return box.style.transform.len > 0 or (position == .absolute and box.style.position != .static);
    }

    pub fn moveContents(box: *Box, dy: f32) void {
        const change = dy - box.content_shift;
        if (change == 0) return;
        box.content_shift = dy;
        if (box.columns) |c| return c.moveBy(change);
        for (box.children) |c| c.y += change;
        for (box.fragments) |*f| {
            f.top += change;
            f.baseline += change;
            if (f.content == .box) f.content.box.y += change;
        }
    }

    pub fn scrollOf(box: *const Box) [2]f32 {
        if (!box.clip or box.is_pseudo) return .{ 0, 0 };
        const state = (box.node orelse return .{ 0, 0 }).state orelse return .{ 0, 0 };
        return state.scroll;
    }

    pub fn borders(box: *const Box) [4]f32 {
        var v: [4]f32 = undefined;
        for (&v, box.style.border) |*w, b| w.* = b.used();
        return v;
    }
};

pub const Marker = union(enum) { disc, circle, square, text: []const u8 };

pub const Replaced = struct {
    natural: svg.Size,
    content: union(enum) { image: *const Image, svg: Image.Vector, canvas: *Node, video: *Node, frame: *Node, gauge: *Node, check: *Node, range: *Node, missing },
};

pub const Inline = union(enum) {
    text: Text,
    edge: struct { margin: f32, painted: f32, before: bool, cut: bool = false, origin: Origin },
    line_break: Origin,
    box: *Box,
    float: *Box,
    absolute: *Box,
    direction: bool,

    pub const Text = struct { text: []const u8, origin: Origin, words: ?[]const Word = null, offset: u32 = 0, level: u8 = 0, around: [2]u21 = .{ 0, 0 } };
    pub const Word = struct { end: u32, can_break_after: bool, width: f32, lead: f32, above: f32, below: f32 };
};

pub const Origin = struct {
    node: *Node,
    style: *const Style,
};

pub const Fragment = struct {
    x: f32,
    baseline: f32,
    width: f32,
    top: f32,
    height: f32,
    offset: u32 = 0,
    level: u8 = 0,
    around: [2]u21 = .{ 0, 0 },
    content: union(enum) {
        text: []const u8,
        element: [2]bool,
        box: *Box,
    },
    origin: Origin,

    pub fn isRightToLeft(f: *const Fragment) bool {
        return f.level & 1 == 1;
    }

    pub fn textStyle(f: *const Fragment, lib: *Library) Allocator.Error!Library.TextStyle {
        var style = try sizes.textStyle(lib, f.origin.style);
        style.is_rtl = f.isRightToLeft();
        style.around = f.around;
        return style;
    }
};

pub const Tree = struct {
    root: ?*Box = null,
    width: f32 = 0,
    height: f32 = 0,
};

pub const Options = struct {
    arena: Allocator,
    scratch: Allocator,
    lib: *Library,
    images: *const Image.Store,
    viewport: css.Viewport,
    generation: u32 = 1,
};

pub fn layoutDocument(document: *const dom.Document, o: Options) Allocator.Error!Tree {
    const html = document.find(.html) orelse return .{};
    const computed: *const css.Computed = @ptrCast(@alignCast(html.computed orelse return .{}));
    if (computed.style.display == .none) return .{};
    var builder: Builder = .{ .arena = o.arena, .images = o.images, .viewport = o.viewport, .generation = o.generation };
    const root = try builder.block(html, computed.style);
    root.clip = false;
    root.parent = null;
    var l: Layout = .{ .arena = o.arena, .scratch = o.scratch, .lib = o.lib, .base = o.viewport.height };
    var cursor: Cursor = .{};
    var floats: Floats = .{};
    try l.block(root, 0, o.viewport.width, &cursor, &floats);
    cursor.flush();
    const bottom = @max(cursor.y, floats.bottom(.both));
    try l.positioned(root, o.viewport);
    const extent = extentOf(root);
    return .{ .root = root, .width = @max(o.viewport.width, root.x + extent[0]), .height = @max(bottom, root.y + extent[1]) };
}

pub fn extentOf(box: *const Box) [2]f32 {
    var e: [2]f32 = .{ box.width, box.height };
    enlarge(&e, box, 0, 0);
    return e;
}

pub fn scrollExtent(box: *const Box) [2]f32 {
    const b = box.borders();
    var e: [2]f32 = .{ box.width - b[1], box.height - b[2] };
    enlarge(&e, box, 0, 0);
    return .{ e[0] - b[3], e[1] - b[0] };
}

fn enlarge(e: *[2]f32, box: *const Box, x: f32, y: f32) void {
    if (box.columns) |c| {
        for (c.extents(box)) |column| {
            const by = column.move();
            if (column.ink[0] > column.ink[2]) continue;
            e[0] = @max(e[0], x + c.left + column.x + c.shape.width);
            e[0] = @max(e[0], x + column.ink[2] + by[0]);
            e[1] = @max(e[1], y + column.ink[3] + by[1]);
        }
        for (c.outside.items) |o| include(e, o, x, y);
        return;
    }
    for (box.fragments) |f| if (f.content != .box) {
        e[0] = @max(e[0], x + f.x + f.width);
        e[1] = @max(e[1], y + f.top + f.height);
    } else if (f.content.box.home == null) include(e, f.content.box, x, y);
    for (box.children) |c| if (c.home == null) include(e, c, x, y);
}

fn include(e: *[2]f32, box: *const Box, x: f32, y: f32) void {
    if (box.style.position == .fixed) return;
    var left = x + box.x;
    var top = y + box.y;
    if (box.style.transform.len > 0) {
        const t = matrixOf(box.style, box.width, box.height);
        left += @floatCast(t.e);
        top += @floatCast(t.f);
    }
    if (box.width > 0 or box.height > 0) {
        e[0] = @max(e[0], left + box.width);
        e[1] = @max(e[1], top + box.height);
    }
    if (!box.clip) enlarge(e, box, left, top);
}

pub fn matrixOf(s: *const Style, width: f32, height: f32) Path.Transform {
    const ox = s.transform_origin[0].resolve(width);
    const oy = s.transform_origin[1].resolve(height);
    var t: Path.Transform = .{ .e = ox, .f = oy };
    for (s.transform) |op| t = t.compose(switch (op) {
        .translate => |v| .{ .e = v[0].resolve(width), .f = v[1].resolve(height) },
        .matrix => |m| .{ .a = m[0], .b = m[1], .c = m[2], .d = m[3], .e = m[4], .f = m[5] },
    });
    return t.compose(.{ .e = -ox, .f = -oy });
}

pub fn isFlexible(s: *const Style) bool {
    return switch (s.display) {
        .flex, .inline_flex, .grid, .inline_grid => true,
        else => false,
    };
}

pub const Cursor = struct {
    y: f32 = 0,
    positive: f32 = 0,
    negative: f32 = 0,
    waiting: ?*Waiting = null,
    first: ?First = null,
    dropping: bool = false,

    const First = struct { y: f32, positive: f32, negative: f32 };
    const Waiting = struct { box: *Box, next: ?*Waiting };

    pub fn addMargin(c: *Cursor, margin: f32) void {
        if (c.dropping) return;
        c.positive = @max(c.positive, margin);
        c.negative = @min(c.negative, margin);
    }

    pub fn flush(c: *Cursor) void {
        c.y += c.positive + c.negative;
        if (c.first == null) c.first = .{ .y = c.y, .positive = c.positive, .negative = c.negative };
        c.positive = 0;
        c.negative = 0;
        c.dropping = false;
        while (c.waiting) |w| : (c.waiting = w.next) {
            w.box.y = c.y;
            w.box.placed = true;
        }
    }
};

pub const Floats = struct {
    items: std.ArrayList(Item) = .empty,

    const Item = struct { side: css.Float, left: f32, right: f32, top: f32, bottom: f32 };

    pub fn bottom(f: *const Floats, clear: css.Clear) f32 {
        var y: f32 = -std.math.inf(f32);
        for (f.items.items) |i| {
            if (clear == .both or (clear == .left and i.side == .left) or (clear == .right and i.side == .right)) y = @max(y, i.bottom);
        }
        return y;
    }

    pub fn available(f: *const Floats, y: f32, left: f32, right: f32) [2]f32 {
        var range: [2]f32 = .{ left, right };
        for (f.items.items) |i| {
            if (y < i.top or y >= i.bottom) continue;
            if (i.side == .left) range[0] = @max(range[0], i.right) else range[1] = @min(range[1], i.left);
        }
        return .{ range[0], @max(range[0], range[1]) };
    }

    pub fn next(f: *const Floats, y: f32) ?f32 {
        var result: ?f32 = null;
        for (f.items.items) |i| {
            if (y >= i.top and y < i.bottom) result = @min(result orelse i.bottom, i.bottom);
        }
        return result;
    }
};

pub fn edgesOf(box: *const Box) Edges {
    return .init(box.style, if (box.parent) |p| p.width else box.width);
}

pub const Extent = enum { min_content, max_content };

pub const Layout = struct {
    arena: Allocator,
    scratch: Allocator,
    lib: *Library,
    base: ?f32,
    strip: ?*columns.Strip = null,
    entering: ?*columns.Strip = null,
    marks: std.ArrayList(Mark) = .empty,
    jumps: []const Jump = &.{},
    column_work: usize = 0,

    pub const Mark = struct { top: f32, bottom: f32, end: usize };
    pub const Jump = struct { line: u32, y: f32 };

    pub fn edgesOf(l: *const Layout, s: *const Style, container_width: f32) Edges {
        var e: Edges = .init(s, container_width);
        e.base = l.base;
        return e;
    }

    pub fn block(l: *Layout, box: *Box, container_x: f32, container_width: f32, cursor: *Cursor, floats: *Floats) Allocator.Error!void {
        if (l.strip != null) return columns.block(l, box, container_x, container_width, cursor, floats);
        box.home = null;
        box.spans = false;
        if (floats.items.items.len > 0 or box.has_floats or box.isIndependent()) return l.blockIn(box, container_x, container_width, cursor, floats);
        const known = if (box.flow) |f| f.width == container_width and f.base == l.base and f.is_rtl == box.isInRightToLeft() else false;
        if (!known) {
            var inner: Cursor = .{};
            try l.blockIn(box, 0, container_width, &inner, floats);
            box.flow = .{
                .width = container_width,
                .base = l.base,
                .is_rtl = box.isInRightToLeft(),
                .x = box.x,
                .y = box.y,
                .first = inner.first,
                .end = inner.y,
                .positive = inner.positive,
                .negative = inner.negative,
            };
        }
        const f = box.flow.?;
        box.x = container_x + f.x;
        if (f.first) |first| {
            cursor.addMargin(first.positive);
            cursor.addMargin(first.negative);
            cursor.flush();
            box.y = cursor.y + f.y - first.y;
            cursor.y += f.end - first.y;
        } else {
            box.y = cursor.y + @max(cursor.positive, box.through[0]) + @min(cursor.negative, box.through[1]) + f.y - box.through[0] - box.through[1];
        }
        cursor.addMargin(f.positive);
        cursor.addMargin(f.negative);
    }

    pub fn blockIn(l: *Layout, box: *Box, outer_x: f32, outer_width: f32, cursor: *Cursor, floats: *Floats) Allocator.Error!void {
        const s = box.style;
        var container_x = outer_x;
        var container_width = outer_width;
        if (s.clear != .none) {
            const bottom = floats.bottom(s.clear);
            if (cursor.y + cursor.positive + cursor.negative < bottom) {
                cursor.flush();
                cursor.y = bottom - usedMargins(s, container_width)[0];
            }
        }
        const alone = box.isIndependent();
        if (alone and floats.items.items.len > 0 and box.replaced == null) {
            const free = floats.available(cursor.y + cursor.positive + cursor.negative, container_x, container_x + container_width);
            if (s.width == .auto or free[1] - free[0] >= s.width.resolve(container_width)) {
                container_x = free[0];
                container_width = free[1] - free[0];
            }
        }
        const edges = l.edgesOf(s, container_width);
        const margins = usedMargins(s, container_width);
        const content = if (box.replaced) |r|
            replacedSize(s, r.natural, container_width, l.base)[0]
        else if (box.table != null)
            try l.fitWidth(box, container_width)
        else
            try l.withinLimits(box, try l.specifiedWidth(box, s.width, container_width, container_width, edges) orelse
                container_width - margins[3] - margins[1] - edges.horizontal(), container_width, edges);

        const left_auto = s.margin[3] == .auto;
        const right_auto = s.margin[1] == .auto;
        var margin_left = margins[3];
        const free = container_width - content - edges.horizontal() - margins[3] - margins[1];
        if (left_auto and free > 0) margin_left = if (right_auto) snap(free / 2) else free;
        if (box.isInRightToLeft() and (free <= 0 or !(left_auto or right_auto))) margin_left += free;
        const x = container_x + margin_left;

        cursor.addMargin(margins[0]);
        if (alone) {
            if (l.strip != null) {
                try columns.place(l, box, x, cursor, container_width, content);
            } else {
                cursor.flush();
                try l.independent(box, x, cursor.y, container_width, content, null);
                cursor.y += box.height;
            }
            cursor.addMargin(margins[2]);
            l.shift(box, container_width);
            return;
        }

        box.x = x;
        box.width = content + edges.horizontal();
        box.placed = false;
        box.content_shift = 0;
        var waiting: Cursor.Waiting = .{ .box = box, .next = cursor.waiting };
        cursor.waiting = &waiting;
        if (edges.top > 0) {
            if (l.strip) |strip| {
                try columns.land(strip, cursor, edges.top);
                if (strip.wants) return;
            } else cursor.flush();
            cursor.y += edges.top;
            if (l.strip) |strip| {
                columns.open(strip, cursor.y);
                if (strip.wants) return;
            }
        }
        const height = contentHeight(s, s.height, edges);
        const base = l.base;
        if (box.node != null) l.base = if (height) |h| constrainHeight(s, h, edges) else null;
        try l.flow(box, x + edges.left, content, cursor, floats);
        l.base = base;
        if (l.strip) |strip| if (strip.wants) return;

        const min_height = contentHeight(s, s.min_height, edges) orelse 0;
        const max_height = contentHeight(s, s.max_height, edges);
        const is_short = min_height > 0 and (!box.placed or cursor.y - box.y - edges.top < min_height);
        if (edges.bottom > 0 or height != null or is_short or (max_height != null and box.placed)) {
            if (l.strip) |strip| if (!box.placed) {
                try columns.land(strip, cursor, @max(height orelse 0, min_height));
                if (strip.wants) return;
            };
            cursor.flush();
            const flow_end = cursor.y;
            const content_top = box.y + edges.top;
            var h = height orelse cursor.y - content_top;
            if (max_height) |max| h = @min(h, max);
            cursor.y = content_top + @max(h, min_height) + edges.bottom;
            if (l.strip != null) try columns.close(l, cursor, flow_end, edges.bottom);
        }
        if (box.placed) {
            box.height = cursor.y - box.y;
        } else {
            std.debug.assert(cursor.waiting == &waiting);
            cursor.waiting = waiting.next;
            box.through = .{ cursor.positive, cursor.negative };
            box.y = cursor.y + cursor.positive + cursor.negative;
            box.height = 0;
            box.placed = true;
        }
        cursor.addMargin(margins[2]);
        for (box.children) |c| {
            if (c.home != null) continue;
            c.x -= box.x;
            c.y -= box.y;
        }
        for (box.fragments) |*f| {
            f.x -= box.x;
            f.top -= box.y;
            f.baseline -= box.y;
            if (f.content == .box) {
                f.content.box.x -= box.x;
                f.content.box.y -= box.y;
            }
        }
        l.shift(box, container_width);
    }

    pub fn flow(l: *Layout, box: *Box, x: f32, width: f32, cursor: *Cursor, floats: *Floats) Allocator.Error!void {
        if (l.strip != null) return columns.flow(l, box, x, width, cursor, floats);
        if (box.inlines.len > 0) {
            const only_floats = for (box.inlines) |i| {
                if (i != .float and i != .absolute and !(i == .text and std.mem.findNone(u8, i.text.text, " ") == null)) break false;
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
        for (box.children) |child| {
            if (child.isOut()) {
                child.static = null;
                child.home = null;
                child.x = if (box.style.is_rtl) x + width else x;
                child.y = cursor.y + cursor.positive + cursor.negative;
                continue;
            }
            try l.block(child, x, width, cursor, floats);
        }
    }

    pub fn shift(l: *Layout, box: *Box, container_width: f32) void {
        const s = box.style;
        if (s.position != .relative) return;
        const down = l.base orelse 0;
        const dx = s.inset[3].resolveOrNull(container_width) orelse -s.inset[1].resolve(container_width);
        const dy = s.inset[0].resolveOrNull(down) orelse -s.inset[2].resolve(down);
        box.x += snap(dx);
        box.y += snap(dy);
    }

    pub fn independent(l: *Layout, box: *Box, x: f32, y: f32, container_width: f32, width: f32, height: ?f32) Allocator.Error!void {
        const s = box.style;
        const edges = l.edgesOf(s, container_width);
        box.x = x;
        box.y = y;
        box.placed = true;
        box.width = width + edges.horizontal();
        if (box.contents) |c| if (c.matches(container_width, width, height, l.base)) {
            box.height = c.result;
            return;
        };
        if (height) |h| if (box.contents) |c| if (c.matches(container_width, width, null, l.base) and
            !box.wants_height and box.replaced == null and box.table == null and isPlain(s) and
            @abs(c.result - h - edges.top - edges.bottom) < 0.001)
        {
            box.height = h + edges.top + edges.bottom;
            box.contents = .{ .container = container_width, .width = width, .height = height, .base = l.base, .result = box.height };
            return;
        };
        const strip = l.strip;
        l.strip = l.entering;
        l.entering = null;
        defer l.strip = strip;
        const definite = height orelse if (contentHeight(s, s.height, edges)) |h| constrainHeight(s, h, edges) else null;
        const base = l.base;
        const used = definite orelse if (box.replaced) |r| blk: {
            const size = replacedSize(s, r.natural, container_width, l.base);
            if (width == size[0] or width == 0) break :blk size[1];
            break :blk constrainHeight(s, if (r.natural.ratio) |ratio| snap(width / ratio) else size[1], edges);
        } else blk: {
            l.base = null;
            defer l.base = base;
            const natural = try l.fill(box, edges, width, null) - edges.top;
            const constrained = constrainHeight(s, natural, edges);
            if (constrained > natural and isFlexible(s)) {
                l.base = constrained;
                _ = try l.fill(box, edges, width, constrained);
            }
            break :blk constrained;
        };
        if (box.replaced == null and definite != null) {
            l.base = used;
            defer l.base = base;
            const bottom = try l.fill(box, edges, width, used);
            if (box.table != null and bottom - edges.top > used) {
                box.height = bottom + edges.bottom;
            } else box.height = used + edges.top + edges.bottom;
            if (centersContent(box)) box.moveContents(@max(0, snap((used - (bottom - edges.top)) / 2)));
        } else box.height = used + edges.top + edges.bottom;
        const result: Box.Contents = .{ .container = container_width, .width = width, .height = height, .base = base, .result = box.height };
        box.contents = result;
        if (height == null) {
            box.measured[1] = box.measured[0];
            box.measured[0] = result;
        }
    }

    fn isPlain(s: *const Style) bool {
        return s.height == .auto and s.display != .grid and s.display != .inline_grid;
    }

    fn centersContent(box: *const Box) bool {
        const n = box.node orelse return false;
        return !box.is_pseudo and !isFlexible(box.style) and (n.isTag(.input) or n.isTag(.button) or n.isTag(.select));
    }

    fn fill(l: *Layout, box: *Box, edges: Edges, width: f32, height: ?f32) Allocator.Error!f32 {
        box.content_shift = 0;
        const bottom = if (box.table != null) try table.layout(l, box, edges.left, edges.top, width, height) else switch (box.style.display) {
            .flex, .inline_flex => try l.flex(box, edges.left, edges.top, width, height),
            .grid, .inline_grid => try grid.layout(l, box, edges.left, edges.top, width, height),
            else => return if (columns.isMulticol(box)) columns.layout(l, box, edges.left, edges.top, width, height) else l.root(box, edges.left, edges.top, width),
        };
        return if (l.strip) |strip| columns.fragmentRows(l, strip, box, bottom, width) else bottom;
    }

    pub fn naturalHeight(l: *Layout, box: *Box, container_width: f32, width: f32) Allocator.Error!f32 {
        for (box.measured) |m| if (m) |c| if (c.matches(container_width, width, null, l.base)) return c.result;
        try l.independent(box, 0, 0, container_width, width, null);
        return box.height;
    }

    fn root(l: *Layout, box: *Box, x: f32, y: f32, width: f32) Allocator.Error!f32 {
        var cursor: Cursor = .{ .y = y };
        var floats: Floats = .{};
        try l.flow(box, x, width, &cursor, &floats);
        if (l.strip) |strip| strip.trim(&cursor);
        cursor.flush();
        return @max(cursor.y, floats.bottom(.both));
    }

    fn positioned(l: *Layout, box: *Box, viewport: css.Viewport) Allocator.Error!void {
        if (!box.has_positioned) return;
        if (box.columns) |c| c.forget();
        for (box.children) |c| {
            if (c.isOut()) try l.place(c, viewport);
            try l.positioned(c, viewport);
        }
        for (box.fragments) |f| if (f.content == .box) {
            const c = f.content.box;
            if (c.isOut()) try l.place(c, viewport);
            try l.positioned(c, viewport);
        };
    }

    fn place(l: *Layout, box: *Box, viewport: css.Viewport) Allocator.Error!void {
        const s = box.style;
        var off: [2]f32 = .{ 0, 0 };
        const origin = box.static orelse [2]f32{ box.x, box.y };
        var spot = origin;
        var home: ?*Box = null;
        var is_plain = false;
        var holder = box.parent;
        while (holder) |h| : (holder = h.home orelse h.parent) {
            if (h.columns) |c| if (!is_plain) {
                spot = c.point(spot);
                home = h;
                off = .{ 0, 0 };
            };
            if (h.holds(s.position)) break;
            off[0] += h.x;
            off[1] += h.y;
            spot[0] += h.x;
            spot[1] += h.y;
            is_plain = h.home != null;
        }
        box.home = home;
        if (home) |h| try h.columns.?.outside.append(l.arena, box);
        const area: [4]f32 = if (holder) |h| blk: {
            const b = h.borders();
            var out: [4]f32 = .{ b[3], b[0], h.width - b[1] - b[3], h.height - b[0] - b[2] };
            if (h == box.parent) {
                if (box.area.x) |a| out[0], out[2] = a;
                if (box.area.y) |a| out[1], out[3] = a;
            }
            break :blk out;
        } else .{ 0, 0, viewport.width, viewport.height };
        const width = area[2];
        const height = area[3];
        l.base = height;
        const edges = l.edgesOf(s, width);
        const margins = usedMargins(s, width);
        const static: [2]f32 = .{ spot[0] - area[0], spot[1] - area[1] };
        const left = s.inset[3].resolveOrNull(width);
        const right = s.inset[1].resolveOrNull(width);
        const top = s.inset[0].resolveOrNull(height);
        const bottom = s.inset[2].resolveOrNull(height);

        const is_rtl = box.isInRightToLeft() and !isFlexible((box.parent orelse box).style);
        const unset = left == null and right == null;
        const room = if (unset and is_rtl) static[0] else width - (left orelse if (unset) static[0] else 0) - (right orelse 0);
        const content = if (box.replaced) |r|
            replacedSize(s, r.natural, width, height)[0]
        else if (try l.specifiedWidth(box, s.width, width, room, edges)) |w|
            try l.withinLimits(box, w, width, edges)
        else if (left != null and right != null and box.table == null)
            try l.withinLimits(box, room - margins[1] - margins[3] - edges.horizontal(), width, edges)
        else
            try l.fitIn(box, width, room);
        var definite: ?f32 = null;
        if (s.height == .auto and top != null and bottom != null and box.replaced == null) {
            definite = constrainHeight(s, height - top.? - bottom.? - margins[0] - margins[2] - edges.top - edges.bottom, edges);
        }
        const kept: [2]f32 = .{ box.x, box.y };
        try l.independent(box, kept[0], kept[1], width, content, definite);

        const free_x = width - (left orelse 0) - (right orelse 0) - box.width - margins[1] - margins[3];
        const auto_left = s.margin[3] == .auto and left != null and right != null;
        const auto_right = s.margin[1] == .auto and left != null and right != null;
        const add_x = if (auto_left and free_x > 0) (if (auto_right) snap(free_x / 2) else free_x) else 0;
        const free_y = height - (top orelse 0) - (bottom orelse 0) - box.height - margins[0] - margins[2];
        const auto_top = s.margin[0] == .auto and top != null and bottom != null;
        const auto_bottom = s.margin[2] == .auto and top != null and bottom != null;
        const add_y = if (auto_top and free_y > 0) (if (auto_bottom) snap(free_y / 2) else free_y) else 0;

        const aligned = staticAlignment(box, margins);
        const holder_is_rtl = if (holder) |h| h.style.is_rtl else is_rtl;
        const prefers_right = holder_is_rtl and right != null and !auto_left and !auto_right;
        const x = if (unset and is_rtl) static[0] - margins[1] - box.width else if (left != null and !prefers_right) left.? + margins[3] + add_x else if (right) |v| width - v - margins[1] - box.width else static[0] + aligned[0] + margins[3];
        const y = if (top) |v| v + margins[0] + add_y else if (bottom) |v| height - v - margins[2] - box.height else static[1] + aligned[1] + margins[0];
        box.x = snap(x) + area[0] - off[0];
        box.y = snap(y) + area[1] - off[1];
        box.flow = null;
        box.static = origin;
    }

    fn staticAlignment(box: *const Box, margins: [4]f32) [2]f32 {
        const parent = box.parent orelse return .{ 0, 0 };
        const p = parent.style;
        if (!isFlexible(p) or box.area.x != null or box.area.y != null) return .{ 0, 0 };
        const edges: Edges = .init(p, parent.width);
        const free: [2]f32 = .{
            parent.width - edges.horizontal() - box.width - margins[1] - margins[3],
            parent.height - edges.top - edges.bottom - box.height - margins[0] - margins[2],
        };
        const across = itemAlignment(p, box.style);
        if (p.display == .grid or p.display == .inline_grid) {
            const along = if (box.style.justify_self == .auto) p.justify_items else box.style.justify_self;
            const start = alignedStart(along, free[0]);
            return .{ if (p.is_rtl) free[0] - start else start, alignedStart(across, free[1]) };
        }
        const row = p.flex_direction.isRow();
        const reversed = isReversed(p);
        const main_free = free[if (row) 0 else 1];
        const along = alignedStart(p.justify_content, main_free);
        const main = if (reversed) main_free - along else along;
        const cross = alignedStart(across, free[if (row) 1 else 0]);
        return if (row) .{ main, cross } else .{ if (p.is_rtl) free[0] - cross else cross, main };
    }

    fn isReversed(s: *const Style) bool {
        return switch (s.flex_direction) {
            .row => s.is_rtl,
            .row_reverse => !s.is_rtl,
            .column => false,
            .column_reverse => true,
        };
    }

    fn alignedStart(how: css.Align, free: f32) f32 {
        return switch (how) {
            .center, .space_around, .space_evenly => snap(free / 2),
            .end => free,
            else => 0,
        };
    }

    pub fn contribution(l: *Layout, box: *Box, extent: Extent) Allocator.Error!f32 {
        if (box.isOut()) return 0;
        const s = box.style;
        const edges: Edges = .init(s, 0);
        const margins = usedMargins(s, 0);
        const outside = edges.horizontal() + margins[1] + margins[3];
        if (box.replaced) |r| {
            if (extent == .min_content and (isPercent(s.max_width) or isPercent(s.width))) return outside;
            return replacedSize(s, r.natural, null, l.base)[0] + outside;
        }
        if (extent == .min_content and isPercent(s.width)) if (box.node) |n| if (!box.is_pseudo and forms.isTextField(n)) {
            return outside + (if (isPercent(s.min_width)) 0 else contentWidth(s, s.min_width, 0, edges) orelse 0);
        };
        var content = if (isPercent(s.width)) null else contentWidth(s, s.width, 0, edges);
        if (content == null) content = try l.intrinsicWidth(box, extentOfWidth(s.width) orelse extent);
        if (!isPercent(s.max_width)) if (contentWidth(s, s.max_width, 0, edges)) |max| {
            content = @min(content.?, max);
        };
        if (!isPercent(s.min_width)) if (contentWidth(s, s.min_width, 0, edges)) |min| {
            content = @max(content.?, min);
        };
        if (extentOfWidth(s.max_width)) |e| content = @min(content.?, try l.intrinsicWidth(box, e));
        if (extentOfWidth(s.min_width)) |e| content = @max(content.?, try l.intrinsicWidth(box, e));
        return content.? + outside;
    }

    fn extentOfWidth(value: css.Length) ?Extent {
        if (value != .intrinsic) return null;
        return switch (value.intrinsic) {
            .min_content => .min_content,
            .max_content => .max_content,
            .fit_content => null,
        };
    }

    fn specifiedWidth(l: *Layout, box: *Box, value: css.Length, container_width: f32, room: f32, edges: Edges) Allocator.Error!?f32 {
        if (value != .intrinsic) return contentWidth(box.style, value, container_width, edges);
        if (box.replaced) |r| return replacedSize(box.style, r.natural, container_width, l.base)[0];
        if (extentOfWidth(value)) |e| return try l.intrinsicWidth(box, e);
        const margins = usedMargins(box.style, container_width);
        const space = @max(0, room - margins[1] - margins[3] - edges.horizontal());
        const max = try l.intrinsicWidth(box, .max_content);
        return if (max <= space) max else @min(max, @max(space, try l.intrinsicWidth(box, .min_content)));
    }

    pub fn withinLimits(l: *Layout, box: *Box, width: f32, container_width: f32, edges: Edges) Allocator.Error!f32 {
        const s = box.style;
        var w = width;
        if (try l.specifiedWidth(box, s.max_width, container_width, container_width, edges)) |max| w = @min(w, max);
        if (try l.specifiedWidth(box, s.min_width, container_width, container_width, edges)) |min| w = @max(w, min);
        return @max(0, w);
    }

    pub fn intrinsicWidth(l: *Layout, box: *Box, extent: Extent) Allocator.Error!f32 {
        const slot = &box.intrinsic[@backingInt(extent)];
        if (slot.*) |w| return w;
        const w = try l.measure(box, extent);
        slot.* = w;
        return w;
    }

    fn measure(l: *Layout, box: *Box, extent: Extent) Allocator.Error!f32 {
        const s = box.style;
        if (s.is_container) return 0;
        if (box.table != null) return table.intrinsicWidth(l, box, extent);
        if (box.node) |n| if (!box.is_pseudo) switch (n.tag() orelse .unknown) {
            .select => return l.selectWidth(n, s),
            .input, .textarea => if (try l.fieldWidth(n, s)) |w| return w,
            else => {},
        };
        if (columns.isMulticol(box)) return columns.intrinsicWidth(l, box, extent);
        if (box.inlines.len > 0) {
            var floats: Floats = .{};
            return (try l.lines(box, 0, 0, if (extent == .max_content) unbounded else 0, &floats)).width;
        }
        if (s.display == .grid or s.display == .inline_grid) return grid.intrinsicWidth(l, box, extent);
        const in_row = switch (s.display) {
            .flex, .inline_flex => s.flex_direction.isRow() and !(extent == .min_content and s.flex_wrap != .nowrap),
            else => false,
        };
        var total: f32 = 0;
        var count: usize = 0;
        for (box.children) |c| {
            if (c.isOut()) continue;
            const w = try l.contribution(c, extent);
            total = if (in_row) total + w else @max(total, w);
            count += 1;
        }
        if (in_row and count > 0) total += snap(s.gap[1].resolve(0)) * @as(f32, @floatFromInt(count - 1));
        return total;
    }

    fn fieldWidth(l: *Layout, node: *dom.Node, s: *const Style) Allocator.Error!?f32 {
        const is_area = node.isTag(.textarea);
        if (!is_area) switch (forms.inputType(node)) {
            .submit, .reset, .button, .checkbox, .radio, .image, .hidden, .range, .color => return null,
            .file => return 245,
            else => {},
        };
        const text_style = try sizes.textStyle(l.lib, s);
        const face = text_style.face;
        const font = face.font();
        const scale = face.scale(s.font_size);
        const average = if (font.average_width > 0) font.average_width * scale else try l.lib.textWidth(text_style, "0");
        const attribute = std.fmt.parseInt(u16, std.mem.trim(u8, node.attr(if (is_area) "cols" else "size") orelse "", " "), 10) catch 0;
        const count: f32 = @floatFromInt(if (attribute > 0) attribute else 20);
        if (is_area) return @ceil(average * count) + 15;
        const widest = @round(font.box_width * scale);
        return @round(average) * count + @max(0, widest - @round(average));
    }

    fn selectWidth(l: *Layout, select: *dom.Node, s: *const Style) Allocator.Error!f32 {
        const text_style = try sizes.textStyle(l.lib, s);
        var width: f32 = 0;
        var it: ?*dom.Node = select.following(select);
        while (it) |n| : (it = n.following(select)) if (n.isTag(.option)) {
            var label: std.ArrayList(u8) = .empty;
            try n.appendTextContent(l.scratch, &label);
            width = @max(width, try l.lib.textWidth(text_style, std.mem.trim(u8, label.items, " \t\r\n")));
        };
        return sizes.snapUp(width) + @as(f32, if (s.appearance_none) 0 else 17);
    }

    pub fn fitWidth(l: *Layout, box: *Box, container_width: f32) Allocator.Error!f32 {
        return l.fitIn(box, container_width, container_width);
    }

    fn fitIn(l: *Layout, box: *Box, container_width: f32, room: f32) Allocator.Error!f32 {
        const s = box.style;
        if (box.replaced) |r| return replacedSize(s, r.natural, container_width, l.base)[0];
        const edges = l.edgesOf(s, container_width);
        const margins = usedMargins(s, container_width);
        const content = try l.specifiedWidth(box, s.width, container_width, room, edges) orelse blk: {
            if (s.aspect_ratio) |ratio| if (contentHeight(s, s.height, edges)) |h| break :blk snap(h * ratio);
            const space = @max(0, room - margins[1] - margins[3] - edges.horizontal());
            const max = try l.intrinsicWidth(box, .max_content);
            break :blk if (max <= space) max else @min(max, @max(space, try l.intrinsicWidth(box, .min_content)));
        };
        const fitted = try l.withinLimits(box, content, container_width, edges);
        return if (box.table != null) @max(fitted, try l.intrinsicWidth(box, .min_content)) else fitted;
    }

    pub const Item = struct {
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
        ignore_self: bool = false,

        fn outer(i: *const Item) f32 {
            return i.main + i.main_extra;
        }
    };

    pub fn flex(l: *Layout, box: *Box, x: f32, y: f32, width: f32, height: ?f32) Allocator.Error!f32 {
        const s = box.style;
        const row = s.flex_direction.isRow();
        const base = l.base;
        l.base = height;
        defer l.base = base;
        const main_size: ?f32 = if (row) width else height;
        const cross_size: ?f32 = if (row) height else width;
        const main_gap = snap(s.gap[if (row) 1 else 0].resolve(main_size orelse 0));
        const cross_gap = snap(s.gap[if (row) 0 else 1].resolve(cross_size orelse 0));

        var list: std.ArrayList(Item) = try .initCapacity(l.scratch, box.children.len);
        for (box.children) |child| {
            if (child.isOut()) {
                child.static = null;
                child.home = null;
                child.x = x;
                child.y = y;
                continue;
            }
            const item = list.addOneAssumeCapacity();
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
                item.max = try l.specifiedWidth(child, c.max_width, width, width, edges) orelse unbounded;
                const specified = try l.specifiedWidth(child, c.width, width, width, edges);
                item.base = try l.specifiedWidth(child, c.flex_basis, width, width, edges) orelse specified orelse if (child.replaced) |r|
                    replacedSize(c, r.natural, width, edges.base)[0]
                else
                    try l.intrinsicWidth(child, .max_content);
                item.min = try l.specifiedWidth(child, c.min_width, width, width, edges) orelse if (child.clip) 0 else blk: {
                    var min = if (child.replaced) |r| replacedSize(c, r.natural, width, edges.base)[0] else try l.intrinsicWidth(child, .min_content);
                    if (specified) |w| min = @min(min, w);
                    break :blk @min(min, item.max);
                };
            } else {
                item.max = contentHeight(c, c.max_height, edges) orelse unbounded;
                const basis = contentHeight(c, c.flex_basis, edges);
                const minimum = contentHeight(c, c.min_height, edges) orelse if (child.clip) @as(f32, 0) else null;
                const natural = if (basis != null and minimum != null) 0 else try l.naturalHeight(child, width, try l.itemWidth(s, item, width)) - edges.top - edges.bottom;
                item.base = basis orelse natural;
                item.min = minimum orelse @min(natural, item.max);
            }
            item.main = @max(item.min, @min(item.base, item.max));
        }
        const items = list.items;
        const ordered = for (items) |i| {
            if (i.box.style.order != 0) break true;
        } else false;
        if (ordered) std.mem.sort(Item, items, {}, struct {
            fn less(_: void, a: Item, c: Item) bool {
                return a.box.style.order < c.box.style.order;
            }
        }.less);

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
                    if (stretched) |h| {
                        try l.independent(item.box, 0, 0, width, item.main, constrainHeight(c, h - item.cross_extra, item.edges));
                    } else {
                        const natural = try l.naturalHeight(item.box, width, item.main);
                        item.box.height = natural;
                        item.box.width = item.main + item.edges.horizontal();
                    }
                    cross = @max(cross, item.box.height + item.margins[0] + item.margins[2]);
                } else {
                    try l.independent(item.box, 0, 0, width, try l.itemWidth(s, item, width), item.main);
                    cross = @max(cross, item.box.width + item.margins[1] + item.margins[3]);
                }
            }
            if (s.flex_wrap == .nowrap) cross = cross_size orelse cross;
            try lines_list.append(l.scratch, .{ .items = members, .cross = cross });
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
        const reversed = isReversed(s);
        const sides = mainMargins(row, reversed);
        var main_end: f32 = 0;
        var cross_at = lines_at.start;
        for (lines_found) |line| {
            var used = main_gap * @as(f32, @floatFromInt(line.items.len - 1));
            var auto_margins: f32 = 0;
            for (line.items) |item| {
                used += item.outer();
                for (sides) |side| if (item.box.style.margin[side] == .auto) {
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
                if (c.margin[sides[0]] == .auto) at += share;
                if (stretches(s, item, row) and row) {
                    const h = constrainHeight(c, line.cross - item.cross_extra, item.edges) + item.edges.top + item.edges.bottom;
                    try l.independent(item.box, 0, 0, width, item.main, h - item.edges.top - item.edges.bottom);
                } else if (row) try l.independent(item.box, 0, 0, width, item.main, null);
                const b = item.box;
                const main_outer = item.outer();
                const main_at = at + item.margins[sides[0]];
                const main_box = main_outer - item.margins[sides[0]] - item.margins[sides[1]];
                const main_position = if (reversed) size - main_at - main_box else main_at;
                const line_at = if (!row and s.is_rtl) width - cross_at - line.cross else cross_at;
                const cross_position = line_at + alignItem(s, item, row, line.cross);
                b.x = x + if (row) main_position else cross_position;
                b.y = y + if (row) cross_position else main_position;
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

    fn mainMargins(row: bool, reversed: bool) [2]usize {
        const sides: [2]usize = if (row) .{ 3, 1 } else .{ 0, 2 };
        return if (reversed) .{ sides[1], sides[0] } else sides;
    }

    fn itemAlignment(container: *const Style, item: *const Style) css.Align {
        return if (item.align_self != .auto) item.align_self else if (container.align_items == .auto) .normal else container.align_items;
    }

    pub fn stretches(container: *const Style, item: *const Item, row: bool) bool {
        const c = item.box.style;
        const alignment = itemAlignment(container, c);
        if (alignment != .normal and alignment != .stretch) return false;
        const cross = mainMargins(!row, false);
        if (c.margin[cross[0]] == .auto or c.margin[cross[1]] == .auto) return false;
        return if (row) c.height == .auto else c.width == .auto and item.box.replaced == null;
    }

    fn itemWidth(l: *Layout, container: *const Style, item: *const Item, width: f32) Allocator.Error!f32 {
        if (!stretches(container, item, false)) return l.fitWidth(item.box, width);
        return l.withinLimits(item.box, width - item.cross_extra, width, item.edges);
    }

    pub fn alignItem(container: *const Style, item: *const Item, row: bool, line: f32) f32 {
        const is_mirrored = !row and container.is_rtl;
        const at = alignFromStart(container, item, row, line, mainMargins(!row, is_mirrored));
        return if (is_mirrored) line - at - item.box.width else at;
    }

    fn alignFromStart(container: *const Style, item: *const Item, row: bool, line: f32, sides: [2]usize) f32 {
        const c = item.box.style;
        const size = if (row) item.box.height else item.box.width;
        const start = item.margins[sides[0]];
        const free = line - size - start - item.margins[sides[1]];
        const start_auto = c.margin[sides[0]] == .auto;
        const end_auto = c.margin[sides[1]] == .auto;
        if (start_auto or end_auto) {
            if (free <= 0 or !start_auto) return start;
            return if (end_auto) snap(free / 2) else free;
        }
        return start + switch (if (item.ignore_self) container.align_items else itemAlignment(container, c)) {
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

    pub const FontMetrics = struct {
        ascent: f32,
        descent: f32,
        above: f32,
        below: f32,
        text: Library.TextStyle,
    };

    pub fn fontMetrics(l: *Layout, s: *const Style) Allocator.Error!FontMetrics {
        const text = try textStyle(l.lib, s);
        return faceMetrics(text, text.face, s);
    }

    pub fn faceMetrics(text: Library.TextStyle, face: *Library.Face, s: *const Style) FontMetrics {
        const font = face.font();
        const scale = face.scale(s.font_size);
        const ascent = @round(font.ascent * scale);
        const descent = @round(font.descent * scale);
        const line_height = snap(switch (s.line_height) {
            .normal => ascent + descent + @round(font.line_gap * scale),
            .number => |n| n * @round(s.font_size * 64) / 64,
            .px => |v| @round(v * 64) / 64,
        });
        const above = ascent + @floor((line_height - ascent - descent) / 2);
        return .{ .ascent = ascent, .descent = descent, .above = above, .below = line_height - above, .text = text };
    }

    const LinesResult = struct { bottom: f32, width: f32 };

    pub fn lines(l: *Layout, box: *Box, x: f32, y: f32, width: f32, floats: *Floats) Allocator.Error!LinesResult {
        var breaker: LineBreaker = .{
            .l = l,
            .block = box.style,
            .strut = try l.fontMetrics(box.style),
            .floats = floats,
            .x = x,
            .y = y,
            .width = width,
            .is_rtl = box.style.is_rtl,
            .indent = snap(box.style.text_indent.resolve(if (width == unbounded) 0 else width)),
        };
        breaker.startLine();
        for (box.inlines) |*item| try breaker.add(item);
        try breaker.finishLine(breaker.line.items.len, true);
        if (breaker.isMeasuring() == null) {
            box.tallest = breaker.tallest;
            if (l.strip != null and box.fragments.len == breaker.done.items.len) {
                @memcpy(box.fragments, breaker.done.items);
            } else box.fragments = try l.arena.dupe(Fragment, breaker.done.items);
        }
        if (box.node) |n| if (n.isTag(.textarea) and !box.is_pseudo) {
            const rows = std.fmt.parseInt(u16, std.mem.trim(u8, n.attr("rows") orelse "", " "), 10) catch 0;
            breaker.clamped = y + (breaker.strut.above + breaker.strut.below) * @as(f32, @floatFromInt(if (rows > 0) rows else 2));
        };
        return .{ .bottom = breaker.clamped orelse breaker.y, .width = breaker.widest + breaker.float_width };
    }
};
