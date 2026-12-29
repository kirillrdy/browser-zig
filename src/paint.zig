const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = @import("Arena.zig");
const Canvas = @import("Canvas.zig");
const Image = @import("Image.zig");
const Animation = @import("image/Animation.zig");
const Hairline = @import("Hairline.zig");
const Library = @import("font/Library.zig");
const Path = @import("Path.zig");
const css = @import("css/style.zig");
const layout = @import("layout.zig");
const columns = @import("layout/columns.zig");
const Slice = columns.Slice;
const Box = layout.Box;
const Page = @import("Page.zig");
const canvas_element = @import("web/canvas.zig");
const controls = @import("media/controls.zig");
const media = @import("web/media.zig");
const picture = @import("media/picture.zig");
const dom = @import("dom.zig");
const elements = @import("web/elements.zig");
const forms = @import("web/forms.zig");
const geometry = @import("web/geometry.zig");
const input = @import("web/input.zig");
const svg = @import("image/svg.zig");
const Color = css.Color;

pub const FrameRecord = struct {
    page: *Page,
    clip: Canvas.Rect,
    origin: [2]f32,
    has_radius: bool,
    after_overlap: bool = false,
    under_color: Color = .white,
};

pub const Painter = struct {
    canvas: *Canvas,
    lib: *Library,
    scale: f32,
    x: f32 = 0,
    y: f32 = 0,
    invert: bool = false,
    scroll: [2]f32 = .{ 0, 0 },
    video_area: ?*Canvas.Rect = null,
    frame_record: ?*?FrameRecord = null,
    stage: ?*Animation.Stage = null,
    slice: ?Slice = null,

    pub fn backdropColor(tree: layout.Tree) Color {
        const root = tree.root orelse return .white;
        return backdropOf(root).style.background;
    }

    pub fn document(p: *Painter, tree: layout.Tree) Allocator.Error!void {
        p.canvas.tiles = .{ .top = Canvas.snap(p.y), .width = @intCast(p.canvas.width) };
        defer p.canvas.tiles = null;
        if (tree.root == null or p.color(backdropOf(tree.root.?).style.background).a != 255) p.canvas.fill(p.canvas.clip, .white);
        try p.contents(tree);
    }

    fn backdropOf(root: *const Box) *const Box {
        if (root.style.background.a != 0 or root.background_image != null) return root;
        var source = root;
        for (root.children) |c| {
            if (c.node) |n| if (n.isTag(.body)) {
                source = c;
            };
        }
        return source;
    }

    pub fn contents(p: *Painter, tree: layout.Tree) Allocator.Error!void {
        const root = tree.root orelse return;
        const source = backdropOf(root);
        p.canvas.fill(p.canvas.clip, p.color(source.style.background));
        if (source.background_image != null) {
            const area = root.*;
            var whole = source.*;
            whole.x = 0;
            whole.y = 0;
            whole.width = area.width;
            whole.height = @max(area.height, tree.height);
            try p.backgroundImage(&whole, 0, 0);
        }
        try p.stack(root, root.x, root.y, .{ .backdrop = source });
    }

    pub fn selection(p: *Painter, page: *Page) Allocator.Error!void {
        const a = page.scratch.allocator();
        const highlight: Color = .{ .r = 0x33, .g = 0x90, .b = 0xff, .a = 0x55 };
        if (page.document.focused) |n| if (forms.isTextField(n)) {
            const value = try forms.valueOf(a, n);
            const s = if (n.state) |s| s.selection else [2]u32{ 0, 0 };
            const width: usize = if (input.isPassword(n)) 3 else 0;
            const from = if (width > 0) s[0] * width else forms.byteOffset(value, s[0]);
            const to = if (width > 0) s[1] * width else forms.byteOffset(value, s[1]);
            if (from != to) {
                for (try geometry.fieldRects(page, a, n, from, to)) |r| p.mark(page, r, highlight);
            } else if (try geometry.fieldCaret(page, n, to)) |r| p.caret(page, r, n);
            return;
        };
        const r = page.selection orelse return;
        if (!r.start.node.isConnected()) return;
        if (!r.isCollapsed()) {
            for (try geometry.rectsOfRange(page, a, r)) |x| p.mark(page, x, highlight);
        } else if (page.document.focused != null and Page.editingHost(r.start.node) != null) {
            if (try geometry.caretRect(page, r.start)) |x| p.caret(page, x, r.start.node);
        }
    }

    fn mark(p: *Painter, page: *const Page, r: Page.Rect, c: Color) void {
        const area = p.deviceRect(r.x + page.scroll[0], r.y + page.scroll[1], r.width, r.height).intersect(p.canvas.clip);
        if (!area.isEmpty()) p.canvas.fill(area, c);
    }

    fn caret(p: *Painter, page: *Page, r: Page.Rect, node: *dom.Node) void {
        var it: ?*dom.Node = node;
        while (it) |n| : (it = n.flatParent()) if (n.data == .element) break;
        const color_of: Color = if (it) |n| (if (@import("web/geometry.zig").currentStyle(page, n)) |s| s.color else .black) else .black;
        p.mark(page, .{ .x = r.x, .y = r.y, .width = 1, .height = r.height }, color_of);
    }

    const Layer = struct { box: *const Box, x: f32, y: f32, clip: Canvas.Rect, z: i32, fixed: bool, slice: ?Slice };

    const Situation = struct { backdrop: ?*const Box = null, fixed: bool = false };

    const Collector = struct {
        p: *Painter,
        list: std.ArrayList(Layer) = .empty,
        base: Canvas.Rect,
        slice: ?Slice,

        fn walk(c: *Collector, b: *const Box, x: f32, y: f32, clip: Canvas.Rect, holder_clip: Canvas.Rect, fixed: bool) Allocator.Error!void {
            if (!b.has_layers) return;
            const inner = if (b.clip) clip.intersect(c.p.paddingRect(b, x, y)) else clip;
            const held = if (b.holds(.absolute)) inner else holder_clip;
            const s = b.scrollOf();
            const list = b.columns orelse return c.walkIn(b, x - s[0], y - s[1], inner, held, fixed);
            const outer = c.slice;
            defer c.slice = outer;
            var it: Pieces = .init(c.p, b, x - s[0], y - s[1], inner, outer);
            while (it.next()) |piece| {
                c.slice = piece.slice;
                try c.walkIn(b, piece.x, piece.y, inner, held, fixed);
            }
            c.slice = outer;
            for (list.outside.items) |o| try c.visit(o, x - s[0], y - s[1], inner, held, fixed);
        }

        fn walkIn(c: *Collector, b: *const Box, x: f32, y: f32, clip: Canvas.Rect, held: Canvas.Rect, fixed: bool) Allocator.Error!void {
            for (b.children) |child| if (child.home == null) try c.visit(child, x, y, clip, held, fixed);
            for (b.fragments) |f| if (f.content == .box and f.content.box.home == null) try c.visit(f.content.box, x, y, clip, held, fixed);
        }

        fn visit(c: *Collector, b: *const Box, outer_x: f32, outer_y: f32, clip: Canvas.Rect, held: Canvas.Rect, outer_fixed: bool) Allocator.Error!void {
            var x = outer_x + b.x;
            var y = outer_y + b.y;
            const slice = c.slice;
            defer c.slice = slice;
            if (slice) |outer| c.slice = sliceOf(b, y, outer) orelse return;
            if (!b.isLayer()) return c.walk(b, x, y, clip, held, outer_fixed);
            var fixed = outer_fixed;
            if (b.style.position == .fixed and !fixed) {
                x += c.p.scroll[0];
                y += c.p.scroll[1];
                fixed = true;
            }
            const used = switch (b.style.position) {
                .absolute => held,
                .fixed => c.base,
                else => clip,
            };
            const is_seen = if (c.slice) |v| v.touches(y, y + if (isContext(b)) layout.extentOf(b)[1] else b.height) else true;
            if (is_seen) try c.list.append(c.p.lib.gpa, .{ .box = b, .x = x, .y = y, .clip = used, .z = b.style.z_index orelse 0, .fixed = fixed, .slice = c.slice });
            if (!isContext(b)) try c.walk(b, x, y, used, used, fixed);
        }
    };

    const Piece = struct { x: f32, y: f32, slice: Slice };

    const Pieces = struct {
        list: *const columns.Columns,
        inks: []const columns.Column,
        x: f32,
        y: f32,
        view: [4]f32,
        outer: ?Slice,
        index: usize = 0,

        fn init(p: *const Painter, b: *const Box, x: f32, y: f32, clip: Canvas.Rect, outer: ?Slice) Pieces {
            const list = b.columns.?;
            const margin = 300;
            return .{ .list = list, .inks = list.extents(b), .x = x, .y = y, .outer = outer, .view = .{
                (@as(f32, @floatFromInt(clip.left)) - p.x) / p.scale - margin,
                (@as(f32, @floatFromInt(clip.top)) - p.y) / p.scale - margin,
                (@as(f32, @floatFromInt(clip.right)) - p.x) / p.scale + margin,
                (@as(f32, @floatFromInt(clip.bottom)) - p.y) / p.scale + margin,
            } };
        }

        fn next(it: *Pieces) ?Piece {
            while (it.index < it.inks.len) {
                const i = it.index;
                it.index += 1;
                const by = it.inks[i].move();
                const x = it.x + by[0];
                const y = it.y + by[1];
                const ink = it.inks[i].ink;
                if (x + ink[2] < it.view[0] or x + ink[0] > it.view[2] or y + ink[3] < it.view[1] or y + ink[1] > it.view[3]) continue;
                if (it.outer) |o| if (!o.owns(it.y + it.inks[i].y)) continue;
                return .{ .x = x, .y = y, .slice = it.list.slice(i).moved(y) };
            }
            return null;
        }
    };

    fn sliceOf(b: *const Box, y: f32, outer: Slice) ?(?Slice) {
        const lift = columns.relativeShift(b)[1];
        if (!columns.isWhole(b) and b.style.transform.len == 0) return outer.moved(lift);
        return if (outer.owns(y - lift)) @as(?Slice, null) else null;
    }

    fn isContext(b: *const Box) bool {
        const s = b.style;
        return s.z_index != null or s.opacity < 1 or s.transform.len > 0 or s.position == .fixed;
    }

    fn stack(p: *Painter, b: *const Box, x: f32, y: f32, how: Situation) Allocator.Error!void {
        const outer_invert = p.invert;
        defer p.invert = outer_invert;
        if (b.style.invert) p.invert = !p.invert;
        const outer_clip = p.canvas.clip;
        defer p.canvas.clip = outer_clip;
        if (p.frame_record) |slot| if (slot.*) |*rec| {
            const box_rect = p.deviceRect(x, y, b.width, b.height);
            if (!box_rect.intersect(rec.clip).isEmpty()) rec.after_overlap = true;
        };
        try p.decorations(b, x, y, how);
        if (!b.has_layers) return p.inside(b, x, y, how);
        var collector: Collector = .{ .p = p, .base = outer_clip, .slice = p.slice };
        defer collector.list.deinit(p.lib.gpa);
        try collector.walk(b, x, y, outer_clip, outer_clip, how.fixed);
        const list = collector.list.items;
        std.mem.sort(Layer, list, {}, struct {
            fn less(_: void, one: Layer, two: Layer) bool {
                return one.z < two.z;
            }
        }.less);
        var i: usize = 0;
        while (i < list.len and list[i].z < 0) : (i += 1) try p.layer(list[i]);
        p.canvas.clip = outer_clip;
        try p.inside(b, x, y, how);
        while (i < list.len) : (i += 1) try p.layer(list[i]);
    }

    fn layer(p: *Painter, l: Layer) Allocator.Error!void {
        p.canvas.clip = l.clip;
        if (l.clip.isEmpty()) return;
        const outer_slice = p.slice;
        defer p.slice = outer_slice;
        p.slice = l.slice;
        const b = l.box;
        const s = b.style;
        const how: Situation = .{ .fixed = l.fixed };
        if (!isContext(b)) {
            if (p.frame_record) |slot| if (slot.*) |*rec| {
                const box_rect = p.deviceRect(l.x, l.y, b.width, b.height);
                if (!box_rect.intersect(rec.clip).isEmpty()) rec.after_overlap = true;
            };
            const outer_invert = p.invert;
            defer p.invert = outer_invert;
            if (s.invert) p.invert = !p.invert;
            try p.decorations(b, l.x, l.y, how);
            return p.inside(b, l.x, l.y, how);
        }
        if (s.opacity <= 0) return;
        var x = l.x;
        var y = l.y;
        var turned: ?Path.Transform = null;
        if (s.transform.len > 0) {
            const t = layout.matrixOf(s, b.width, b.height);
            if (t.a == 1 and t.b == 0 and t.c == 0 and t.d == 1) {
                x += @floatCast(t.e);
                y += @floatCast(t.f);
            } else turned = t;
        }
        if (turned == null and s.opacity >= 1) return p.stack(b, x, y, how);
        const gpa = p.lib.gpa;
        const outer = p.canvas.*;
        if (turned) |t| {
            if (p.frame_record) |slot| if (slot.*) |*rec| {
                if (!l.clip.intersect(rec.clip).isEmpty()) rec.after_overlap = true;
            };
            const e = layout.extentOf(b);
            const margin = 2;
            const scale = p.scale;
            const width: u32 = @intFromFloat(std.math.clamp(@ceil(e[0] * scale), 0, 4096) + margin * 2);
            const height: u32 = @intFromFloat(std.math.clamp(@ceil(e[1] * scale), 0, 4096) + margin * 2);
            const pixels = try gpa.alloc(u32, @as(usize, width) * height);
            defer gpa.free(pixels);
            const has_video = try p.offscreen(pixels, width, height, .{ margin, margin }, b, .{ 0, 0 }, how);
            const place: Path.Transform = .{ .a = scale, .d = scale, .e = @round(x * scale + p.x), .f = @round(y * scale + p.y) };
            const back: Path.Transform = .{ .a = 1 / scale, .d = 1 / scale, .e = -margin / scale, .f = -margin / scale };
            const full = place.compose(t).compose(back);
            const inverse = canvas_element.invert(full) orelse return;
            var corners: Path = .{ .gpa = gpa, .transform = full };
            defer corners.deinit();
            const w: f32 = @floatFromInt(width);
            const h: f32 = @floatFromInt(height);
            try corners.moveTo(.{ 0, 0 });
            for ([_]Path.Point{ .{ w, 0 }, .{ w, h }, .{ 0, h } }) |c| try corners.lineTo(c);
            p.canvas.drawTransformed(.{ .width = width, .height = height, .pixels = pixels }, inverse, corners.bounds(), s.opacity);
            if (has_video) if (p.video_area) |total| {
                total.* = total.unite(outer.clip);
            };
            return;
        }
        const area = blk: {
            var bounds: [4]f32 = .{ x, y, x + b.width, y + b.height };
            if (!layerBounds(b, x, y, &bounds)) break :blk outer.clip;
            const r = p.deviceRect(bounds[0], bounds[1], bounds[2] - bounds[0], bounds[3] - bounds[1]);
            break :blk outer.clip.intersect(.{ .left = r.left - 2, .top = r.top - 2, .right = r.right + 2, .bottom = r.bottom + 2 });
        };
        if (area.isEmpty()) return;
        if (p.frame_record) |slot| if (slot.*) |*rec| {
            if (!area.intersect(rec.clip).isEmpty()) rec.after_overlap = true;
        };
        const width: u32 = @intCast(area.right - area.left);
        const height: u32 = @intCast(area.bottom - area.top);
        const count = @as(usize, width) * height;
        var stack_buf: [4096]u32 = undefined;
        const pixels = if (count <= stack_buf.len) stack_buf[0..count] else try gpa.alloc(u32, count);
        defer if (count > stack_buf.len) gpa.free(pixels);
        const has_video = try p.offscreen(pixels, width, height, .{ p.x - @as(f32, @floatFromInt(area.left)), p.y - @as(f32, @floatFromInt(area.top)) }, b, .{ x, y }, how);
        if (has_video) if (p.video_area) |total| {
            total.* = total.unite(area);
        };
        p.canvas.drawLayer(.{ .width = width, .height = height, .pixels = pixels }, .{ @floatFromInt(area.left), @floatFromInt(area.top), @floatFromInt(width), @floatFromInt(height) }, s.opacity);
    }

    fn layerBounds(b: *const Box, x: f32, y: f32, bounds: *[4]f32) bool {
        if (b.style.transform.len > 0 or b.columns != null) return false;
        var margin: f32 = b.style.outline.used() + @max(0, b.style.outline_offset);
        for (b.style.shadows) |sh| if (!sh.inset) {
            margin = @max(margin, @max(@abs(sh.x), @abs(sh.y)) + @max(0, sh.spread) + sh.blur * 1.5);
        };
        bounds[0] = @min(bounds[0], x - margin);
        bounds[1] = @min(bounds[1], y - margin);
        bounds[2] = @max(bounds[2], x + b.width + margin);
        bounds[3] = @max(bounds[3], y + b.height + margin);
        if (b.clip) return true;
        const s = b.scrollOf();
        const ox = x - s[0];
        const oy = y - s[1];
        for (b.fragments) |f| {
            if (f.content == .box) {
                const c = f.content.box;
                if (c.home == null) {
                    if (c.style.position == .fixed) return false;
                    if (!layerBounds(c, ox + c.x, oy + c.y, bounds)) return false;
                }
            } else {
                bounds[0] = @min(bounds[0], ox + f.x);
                bounds[1] = @min(bounds[1], oy + f.top);
                bounds[2] = @max(bounds[2], ox + f.x + f.width);
                bounds[3] = @max(bounds[3], oy + f.top + f.height);
            }
        }
        for (b.children) |c| if (c.home == null) {
            if (c.style.position == .fixed) return false;
            if (!layerBounds(c, ox + c.x, oy + c.y, bounds)) return false;
        };
        return true;
    }

    fn offscreen(p: *Painter, pixels: []u32, width: u32, height: u32, origin: [2]f32, b: *const Box, at: [2]f32, how: Situation) Allocator.Error!bool {
        @memset(pixels, 0);
        var target: Canvas = .init(pixels, width, height);
        var video_area: Canvas.Rect = .empty;
        var inner = p.*;
        inner.canvas = &target;
        inner.x, inner.y = origin;
        inner.video_area = &video_area;
        inner.frame_record = null;
        try inner.stack(b, at[0], at[1], how);
        return !video_area.isEmpty();
    }

    fn decorations(p: *Painter, b: *const Box, x: f32, y: f32, how: Situation) Allocator.Error!void {
        if (!b.style.visible) return;
        const slice = p.slice orelse return p.wholeDecorations(b, x, y, how);
        if (b.marker) |m| if (slice.owns(y + (firstBaseline(b) orelse 0))) try p.marker(b, m, x, y);
        if (!slice.touches(y, y + b.height)) return;
        const outer = p.canvas.clip;
        defer p.canvas.clip = outer;
        p.clipTo(slice, y, y + b.height);
        if (!p.canvas.clip.isEmpty()) try p.wholeDecorations(b, x, y, how);
        p.canvas.clip = outer;
        const top = @max(y, slice.start);
        try p.outlineOf(b, x, top, @min(y + b.height, slice.end) - top);
    }

    fn clipTo(p: *Painter, slice: Slice, top: f32, bottom: f32) void {
        const clip = &p.canvas.clip;
        if (top < slice.start) clip.top = @max(clip.top, Canvas.snap(slice.start * p.scale + p.y));
        if (bottom > slice.end) clip.bottom = @min(clip.bottom, Canvas.snap(slice.end * p.scale + p.y));
        clip.bottom = @max(clip.bottom, clip.top);
    }

    fn wholeDecorations(p: *Painter, b: *const Box, x: f32, y: f32, how: Situation) Allocator.Error!void {
        const s = b.style;
        for (s.shadows) |shadow| if (!shadow.inset) try p.dropShadow(s, shadow, x, y, b.width, b.height);
        if (how.backdrop != b) try p.background(b, x, y);
        for (s.shadows) |shadow| if (shadow.inset) try p.insetShadow(s, shadow, x, y, b.width, b.height);
        try p.borders(s, x, y, b.width, b.height, .{ true, true });
        if (p.slice == null) if (b.marker) |m| try p.marker(b, m, x, y);
        if (b.replaced) |r| try p.replaced(b, r, x, y);
        if (p.slice == null) try p.outlineOf(b, x, y, b.height);
    }

    fn outlineOf(p: *Painter, b: *const Box, x: f32, y: f32, height: f32) Allocator.Error!void {
        const s = b.style;
        const outline = s.outline.used();
        if (outline <= 0) return;
        var around = s.*;
        around.border = @splat(s.outline);
        const grow = outline + s.outline_offset;
        for (&around.radius) |*r| if (r.resolve(1) > 0) {
            r.* = .px(r.resolve(b.width) + grow);
        };
        try p.borders(&around, x - grow, y - grow, b.width + 2 * grow, height + 2 * grow, .{ true, true });
    }

    fn hidesEdge(b: *const Box) bool {
        const s = b.style;
        if (!s.anyRadius() or s.background.a == 0) return false;
        for (s.border) |border| {
            if (border.used() <= 0 or border.style != .solid or border.collapsed or (border.color orelse s.color).a < 255) return false;
        }
        return true;
    }

    fn paddingRect(p: *Painter, b: *const Box, x: f32, y: f32) Canvas.Rect {
        const e = b.borders();
        return p.deviceRect(x + e[3], y + e[0], b.width - e[1] - e[3], b.height - e[0] - e[2]);
    }

    fn inside(p: *Painter, b: *const Box, outer_x: f32, outer_y: f32, how: Situation) Allocator.Error!void {
        const outer_clip = p.canvas.clip;
        defer p.canvas.clip = outer_clip;
        var corners: Corners = .{};
        defer corners.finish(p);
        if (b.clip) {
            const area = p.paddingRect(b, outer_x, outer_y);
            p.canvas.clip = outer_clip.intersect(area);
            if (p.canvas.clip.isEmpty()) return;
            if (b.style.anyRadius()) try corners.start(p, area, p.innerRadii(b.style, b.width, b.height, borderWidths(b.style)));
        }
        const s = b.scrollOf();
        const x = outer_x - s[0];
        const y = outer_y - s[1];
        if (b.columns != null) return p.columnsIn(b, x, y, how);
        try p.contentsOf(b, x, y, how);
        if (b.table) |t| if (t.edges) |e| {
            if (p.slice) |slice| p.clipTo(slice, y, y + b.height);
            if (!p.canvas.clip.isEmpty()) p.collapsedBorders(t.columns, e, x, y);
        };
    }

    fn contentsOf(p: *Painter, b: *const Box, x: f32, y: f32, how: Situation) Allocator.Error!void {
        for (b.fragments) |*f| try p.fragment(b, f, x, y);
        for (b.children) |c| if (!c.isLayer() and c.home == null) try p.box(c, x + c.x, y + c.y, how);
    }

    fn columnsIn(p: *Painter, b: *const Box, x: f32, y: f32, how: Situation) Allocator.Error!void {
        const outer = p.slice;
        defer p.slice = outer;
        const list = b.columns.?;
        if (b.style.visible and b.style.column_rule.used() > 0) p.columnRules(b, x, y);
        var it: Pieces = .init(p, b, x, y, p.canvas.clip, outer);
        while (it.next()) |piece| {
            p.slice = piece.slice;
            try p.contentsOf(b, piece.x, piece.y, how);
        }
        p.slice = outer;
        for (list.outside.items) |o| if (!o.isLayer()) try p.box(o, x + o.x, y + o.y, how);
    }

    fn columnRules(p: *Painter, b: *const Box, x: f32, y: f32) void {
        const rule = b.style.column_rule;
        const list = b.columns.?;
        const width = rule.used();
        const ink = p.color(rule.color orelse b.style.color);
        for (list.rows) |row| {
            if (p.slice) |s| if (!s.owns(y + row.y)) continue;
            for (list.list[row.first..][0..row.count -| 1], list.list[row.first + 1 ..][0..row.count -| 1]) |one, two| {
                const middle = x + list.left + (@min(one.x, two.x) + list.shape.width + @max(one.x, two.x)) / 2;
                const r = p.deviceRect(middle - width / 2, y + row.y, width, row.height);
                if (r.intersect(p.canvas.clip).isEmpty()) continue;
                if (rule.style == .dashed) p.dashes(r, ink) else p.borderLine(r, false, r.right - r.left, rule.style, ink);
            }
        }
    }

    fn dashes(p: *Painter, r: Canvas.Rect, ink: Color) void {
        const length: f32 = @floatFromInt(r.bottom - r.top);
        const thick: f32 = @floatFromInt(r.right - r.left);
        if (thick <= 0 or length <= 0) return;
        const dash: f32 = if (thick >= 3) thick * 2 else thick * 3;
        const wanted: f32 = if (thick >= 3) thick else thick * 2;
        const fewest = @floor((length + wanted) / (dash + wanted));
        const wide = if (fewest > 1) (length - fewest * dash) / (fewest - 1) else length;
        const narrow = if (fewest > 0) (length - (fewest + 1) * dash) / fewest else length;
        const gap = if (narrow <= 0 or @abs(wide - wanted) < @abs(narrow - wanted)) wide else narrow;
        var at: f32 = @max(0, @floor(@as(f32, @floatFromInt(p.canvas.clip.top - r.top)) / (dash + gap)) * (dash + gap));
        while (at < length) : (at += dash + gap) {
            const top = r.top + Canvas.snap(at);
            if (top >= p.canvas.clip.bottom) break;
            p.canvas.fill(.{ .left = r.left, .right = r.right, .top = top, .bottom = @min(r.bottom, r.top + Canvas.snap(at + dash)) }, ink);
        }
    }

    fn collapsedBorders(p: *Painter, across_count: usize, e: @import("layout/table.zig").Edges, x: f32, y: f32) void {
        const across, const down = e.lines;
        for (e.vertical, 0..) |b, i| {
            const w = b.used() / 2;
            if (w == 0) continue;
            const row = i / (across_count + 1);
            const at = x + across[i % (across_count + 1)];
            const r = p.deviceRect(at - w, y + down[row], w * 2, down[row + 1] - down[row]);
            p.borderLine(r, false, r.right - r.left, b.style, p.color(b.color.?));
        }
        for (e.horizontal, 0..) |b, i| {
            const w = b.used() / 2;
            if (w == 0) continue;
            const column = i % across_count;
            const row = i / across_count;
            const rows = down.len - 1;
            const near = @min(row, rows - 1);
            const before = e.vertical[near * (across_count + 1) + column].used() / 2;
            const after = e.vertical[near * (across_count + 1) + column + 1].used() / 2;
            const left = x + if (across[column] <= across[column + 1]) across[column] - before else across[column + 1] - after;
            const r = p.deviceRect(left, y + down[row] - w, @abs(across[column + 1] - across[column]) + before + after, w * 2);
            p.borderLine(r, true, r.bottom - r.top, b.style, p.color(b.color.?));
        }
    }

    const Corners = struct {
        path: ?Path = null,
        kept: [4]Canvas.Kept = @splat(.{ .area = .empty, .pixels = &.{} }),

        fn start(c: *Corners, p: *Painter, r: Canvas.Rect, radii: [4]Path.Point) Allocator.Error!void {
            const left: f32 = @floatFromInt(r.left);
            const top: f32 = @floatFromInt(r.top);
            const right: f32 = @floatFromInt(r.right);
            const bottom: f32 = @floatFromInt(r.bottom);
            c.path = .{ .gpa = p.lib.gpa };
            try c.path.?.ellipticRect(left, top, right, bottom, radii);
            const middle_x = r.left + @divTrunc(r.right - r.left + 1, 2);
            const middle_y = r.top + @divTrunc(r.bottom - r.top + 1, 2);
            for (&c.kept, radii, 0..) |*kept, radius, i| {
                if (radius[0] <= 0 or radius[1] <= 0) continue;
                const w: i32 = @intFromFloat(@min(1e6, @ceil(radius[0])));
                const h: i32 = @intFromFloat(@min(1e6, @ceil(radius[1])));
                const is_left = i == 0 or i == 3;
                const is_top = i < 2;
                kept.* = try p.canvas.keep(p.lib.gpa, .{
                    .left = if (is_left) r.left else @max(middle_x, r.right - w),
                    .right = if (is_left) @min(middle_x, r.left + w) else r.right,
                    .top = if (is_top) r.top else @max(middle_y, r.bottom - h),
                    .bottom = if (is_top) @min(middle_y, r.top + h) else r.bottom,
                });
            }
        }

        fn finish(c: *Corners, p: *Painter) void {
            const gpa = p.lib.gpa;
            if (c.path) |*path| {
                defer path.deinit();
                for (c.kept) |kept| {
                    defer gpa.free(kept.pixels);
                    if (kept.pixels.len == 0) continue;
                    const mask = path.maskIn(.nonzero, kept.area) catch continue;
                    defer mask.deinit(gpa);
                    kept.restore(p.canvas, mask, true);
                }
            }
        }
    };

    fn outerRadii(p: *const Painter, s: *const css.Style, w: f32, h: f32) [4]f32 {
        var radii: [4]f32 = undefined;
        for (&radii, s.radius) |*radius, l| radius.* = @max(0, l.resolve(w) * p.scale);
        var shrink: f32 = 1;
        for ([4][2]f32{ .{ radii[0] + radii[1], w }, .{ radii[2] + radii[3], w }, .{ radii[0] + radii[3], h }, .{ radii[1] + radii[2], h } }) |side| {
            if (side[0] > side[1] * p.scale) shrink = @min(shrink, side[1] * p.scale / side[0]);
        }
        for (&radii) |*radius| radius.* *= shrink;
        return radii;
    }

    fn innerRadii(p: *const Painter, s: *const css.Style, w: f32, h: f32, edges: [4]f32) [4]Path.Point {
        var radii: [4]Path.Point = undefined;
        for (&radii, p.outerRadii(s, w, h), 0..) |*to, r, i| to.* = .{
            @max(0, r - edges[if (i == 0 or i == 3) 3 else 1] * p.scale),
            @max(0, r - edges[if (i < 2) 0 else 2] * p.scale),
        };
        return radii;
    }

    fn box(p: *Painter, b: *const Box, x: f32, y: f32, how: Situation) Allocator.Error!void {
        const outer_slice = p.slice;
        defer p.slice = outer_slice;
        if (outer_slice) |outer| p.slice = sliceOf(b, y, outer) orelse return;
        const clip = p.canvas.clip;
        const top = y * p.scale + p.y;
        if (b.clip and (top > @as(f32, @floatFromInt(clip.bottom)) + 64 or top + b.height * p.scale < @as(f32, @floatFromInt(clip.top)) - 64)) return;
        const outer_invert = p.invert;
        defer p.invert = outer_invert;
        if (b.style.invert) p.invert = !p.invert;
        if (p.frame_record) |slot| if (slot.*) |*rec| {
            const box_rect = p.deviceRect(x, y, b.width, b.height);
            if (!box_rect.intersect(rec.clip).isEmpty()) rec.after_overlap = true;
        };
        try p.decorations(b, x, y, how);
        try p.inside(b, x, y, how);
    }

    fn fragment(p: *Painter, b: *const Box, f: *const layout.Fragment, x: f32, y: f32) Allocator.Error!void {
        if (f.content == .box) {
            const c = f.content.box;
            return if (c.isLayer() or c.home != null) {} else p.box(c, x + c.x, y + c.y, .{});
        }
        if (p.slice) |slice| if (!slice.owns(y + f.top + f.height / 2)) return;
        const s = f.origin.style;
        const top = (y + f.top) * p.scale + p.y;
        const bottom = (y + f.top + f.height) * p.scale + p.y;
        const clip = p.canvas.clip;
        const slack = f.height * p.scale;
        if (!s.visible or bottom + slack < @as(f32, @floatFromInt(clip.top)) or top - slack > @as(f32, @floatFromInt(clip.bottom))) return;

        switch (f.content) {
            .box => unreachable,
            .element => |ends| {
                if (ends[0] and ends[1] or !s.anyRadius()) {
                    try p.fillRounded(s, x + f.x, y + f.top, f.width, f.height, s.background);
                    return p.borders(s, x + f.x, y + f.top, f.width, f.height, ends);
                }
                var cut = s.*;
                if (!ends[0]) {
                    cut.radius[0] = .zero;
                    cut.radius[3] = .zero;
                }
                if (!ends[1]) {
                    cut.radius[1] = .zero;
                    cut.radius[2] = .zero;
                }
                try p.fillRounded(&cut, x + f.x, y + f.top, f.width, f.height, s.background);
                try p.borders(&cut, x + f.x, y + f.top, f.width, f.height, ends);
            },
            .text => |string| {
                const left = x + f.x;
                const baseline = y + f.baseline;
                if (b.style.ellipsis and b.clip) {
                    const e = b.borders();
                    const right = b.width - e[1] - b.style.padding[1].resolve(b.width);
                    const start = e[3] + b.style.padding[3].resolve(b.width);
                    if (b.style.is_rtl) {
                        if (f.x < start - 0.5) return p.shortened(f, b.style, x, baseline, f.x + f.width - start);
                    } else if (f.x + f.width > right + 0.5) return p.shortened(f, b.style, x, baseline, right - f.x);
                }
                try p.run(f, left, baseline, string);
                if (s.underline or s.line_through or s.overline) try p.decorate(f, left, baseline, f.width, string);
            },
        }
    }

    fn decorate(p: *Painter, f: *const layout.Fragment, x: f32, baseline: f32, width: f32, string: []const u8) Allocator.Error!void {
        const s = f.origin.style;
        const ink = s.line_color orelse s.color;
        const thickness = @max(1 / p.scale, s.line_thickness orelse s.font_size / 10);
        const height: i32 = @max(1, @as(i32, @intFromFloat(@floor(@min(1e6, thickness * p.scale)))));
        if (s.line_through or s.overline) {
            const style = try layout.textStyle(p.lib, s);
            const ascent = @round(style.face.font().ascent * style.face.scale(style.size));
            if (s.overline) try p.strokeLine(x, x + width, Canvas.snap((baseline - ascent - @floor(thickness)) * p.scale + p.y), height, ink);
            if (s.line_through) try p.strokeLine(x, x + width, Canvas.snap((baseline - ascent + @round(ascent * 2 / 3 - thickness / 2)) * p.scale + p.y), height, ink);
        }
        if (!s.underline) return;
        const below = if (s.underline_offset) |o| @round(o) else @max(1, @ceil(thickness / 2));
        const top = Canvas.snap((baseline + below) * p.scale + p.y);
        var from = x;
        if (s.skip_ink) {
            var arena_state: Arena = .init(p.lib.gpa);
            defer arena_state.deinit();
            const style = try f.textStyle(p.lib);
            var it: Library.GlyphIterator = .{ .lib = p.lib, .style = style, .text = string };
            while (try it.next()) |glyph| {
                const mask = try p.lib.mask(glyph.face, glyph.index, style.size, 0);
                if (mask.width == 0 or @as(f32, @floatFromInt(mask.top + @as(i32, @intCast(mask.height)))) + glyph.y < below) continue;
                const path = try p.lib.outline(arena_state.allocator(), glyph.face, glyph.index, style.size) orelse continue;
                if (path.asRect() != null and mask.width > mask.height) continue;
                const span = try path.spanBetween(below - glyph.y, below - glyph.y + @floor(thickness)) orelse continue;
                const start = (@round((x + glyph.x + span[0] - thickness) * p.scale + p.x) - p.x) / p.scale;
                const end = (@round((x + glyph.x + span[1] + thickness) * p.scale + p.x) - p.x) / p.scale;
                if (start > from) try p.strokeLine(from, @min(start, x + width), top, height, ink);
                from = @max(from, end);
            }
        }
        if (from < x + width) try p.strokeLine(from, x + width, top, height, ink);
    }

    fn strokeLine(p: *Painter, from: f32, to: f32, top: i32, height: i32, c: Color) Allocator.Error!void {
        var path: Path = .{ .gpa = p.lib.gpa };
        defer path.deinit();
        try path.roundedRect(from * p.scale + p.x, @floatFromInt(top), to * p.scale + p.x, @floatFromInt(top + height), @splat(0));
        try path.fill(p.canvas, .nonzero, p.color(c), true);
    }

    fn shortened(p: *Painter, f: *const layout.Fragment, holder: *const css.Style, x: f32, baseline: f32, room: f32) Allocator.Error!void {
        const style = try f.textStyle(p.lib);
        const s = f.origin.style;
        const string = f.content.text;
        const dots = "\u{2026}";
        const dots_width = try p.lib.textWidth(try layout.textStyle(p.lib, holder), dots);
        if (room <= 0) return;
        var arena: Arena = .init(p.lib.gpa);
        defer arena.deinit();
        const clusters = try Library.Text.clusters(p.lib, arena.allocator(), style, string);
        const from_end = f.isRightToLeft() != holder.is_rtl;
        var kept: [2]usize = if (from_end) .{ string.len, string.len } else .{ 0, 0 };
        var width: f32 = 0;
        for (0..clusters.len) |i| {
            const c = clusters[if (from_end) clusters.len - 1 - i else i];
            if (width + c.width > room - dots_width) break;
            width += c.width;
            if (from_end) kept[0] = c.start else kept[1] = c.end;
        }
        const shown = string[kept[0]..kept[1]];
        const right = x + f.x + f.width;
        const left = if (holder.is_rtl) right - width else x + f.x;
        try p.run(f, left, baseline, shown);
        if ((s.underline or s.line_through or s.overline) and shown.len > 0) try p.decorate(f, left, baseline, width, shown);
        try p.text(holder, if (holder.is_rtl) left - dots_width else left + width, baseline, dots);
    }

    fn dropShadow(p: *Painter, s: *const css.Style, shadow: css.Shadow, x: f32, y: f32, w: f32, h: f32) Allocator.Error!void {
        const ink = p.color(shadow.color orelse s.color);
        if (ink.a == 0) return;
        const hole = p.deviceRect(x, y, w, h);
        const left = @as(f32, @floatFromInt(hole.left)) + (shadow.x - shadow.spread) * p.scale;
        const top = @as(f32, @floatFromInt(hole.top)) + (shadow.y - shadow.spread) * p.scale;
        const area: [4]f32 = .{
            left,
            top,
            left + @as(f32, @floatFromInt(hole.right - hole.left)) + 2 * shadow.spread * p.scale,
            top + @as(f32, @floatFromInt(hole.bottom - hole.top)) + 2 * shadow.spread * p.scale,
        };
        const deviation = shadow.blur * p.scale / 2;
        if (!s.anyRadius()) return p.canvas.fillShadow(area, hole, @max(0.01, deviation), ink);
        if (area[2] <= area[0] or area[3] <= area[1]) return;
        const reach = deviation * 3 + 1;
        const touched: Canvas.Rect = .{ .left = Canvas.snap(area[0] - reach), .top = Canvas.snap(area[1] - reach), .right = Canvas.snap(area[2] + reach), .bottom = Canvas.snap(area[3] + reach) };
        if (touched.intersect(p.canvas.clip).isEmpty()) return;
        const gpa = p.lib.gpa;
        const kept = try p.canvas.keep(gpa, hole);
        defer gpa.free(kept.pixels);
        var radii = p.outerRadii(s, w, h);
        var outline: Path = .{ .gpa = gpa };
        defer outline.deinit();
        const inset: f32 = if (s.background.a == 255) 1 else 0;
        var inner: [4]f32 = undefined;
        for (&inner, radii) |*to, r| to.* = @max(0, r - inset);
        try outline.roundedRect(
            @as(f32, @floatFromInt(hole.left)) + inset,
            @as(f32, @floatFromInt(hole.top)) + inset,
            @as(f32, @floatFromInt(hole.right)) - inset,
            @as(f32, @floatFromInt(hole.bottom)) - inset,
            inner,
        );
        const spread = shadow.spread * p.scale;
        for (&radii) |*r| if (r.* > 0) {
            const share = if (spread > 0 and r.* < spread) 1 - std.math.pow(f32, 1 - r.* / spread, 3) else 1;
            r.* = @max(0, r.* + spread * share);
        };
        if (deviation == 0) {
            var shape: Path = .{ .gpa = gpa };
            defer shape.deinit();
            try shape.roundedRect(area[0], area[1], area[2], area[3], radii);
            try shape.fill(p.canvas, .nonzero, ink, true);
        } else {
            const max_r: i32 = @intFromFloat(@ceil(@max(inner[0], inner[1], inner[2], inner[3]) + inset));
            const inner_hole: Canvas.Rect = .{
                .left = hole.left + max_r,
                .top = hole.top + max_r,
                .right = hole.right - max_r,
                .bottom = hole.bottom - max_r,
            };
            p.canvas.roundShadow(area, inner_hole, @min(@max(radii[0], radii[1], radii[2], radii[3]), @min(area[2] - area[0], area[3] - area[1]) / 2), deviation, ink);
        }
        if (kept.pixels.len == 0) return;
        const mask = try outline.maskIn(.nonzero, kept.area);
        defer mask.deinit(gpa);
        kept.restore(p.canvas, mask, false);
    }

    fn insetShadow(p: *Painter, s: *const css.Style, shadow: css.Shadow, x: f32, y: f32, w: f32, h: f32) Allocator.Error!void {
        const ink = p.color(shadow.color orelse s.color);
        if (ink.a == 0) return;
        const e = borderWidths(s);
        const outer = p.canvas.clip;
        defer p.canvas.clip = outer;
        const area = p.deviceRect(x + e[3], y + e[0], w - e[1] - e[3], h - e[0] - e[2]);
        p.canvas.clip = outer.intersect(area);
        if (p.canvas.clip.isEmpty()) return;
        var corners: Corners = .{};
        defer corners.finish(p);
        if (s.anyRadius()) {
            const radii = p.innerRadii(s, w, h, e);
            try corners.start(p, area, radii);
            if (shadow.blur == 0) {
                var path: Path = .{ .gpa = p.lib.gpa };
                defer path.deinit();
                const left: f32 = @floatFromInt(area.left);
                const top: f32 = @floatFromInt(area.top);
                const right: f32 = @floatFromInt(area.right);
                const bottom: f32 = @floatFromInt(area.bottom);
                const margin = 2 + (@abs(shadow.x) + @abs(shadow.y) + @abs(shadow.spread)) * p.scale;
                try path.roundedRect(left - margin, top - margin, right + margin, bottom + margin, @splat(0));
                const grow = shadow.spread * p.scale;
                var inner = radii;
                for (&inner) |*r| r.* = .{ @max(0, r[0] - grow), @max(0, r[1] - grow) };
                const across = shadow.x * p.scale;
                const down = shadow.y * p.scale;
                try path.ellipticRect(left + grow + across, top + grow + down, right - grow + across, bottom - grow + down, inner);
                return path.fill(p.canvas, .evenodd, ink, true);
            }
        }
        const deviation = @max(0.01, shadow.blur * p.scale / 2);
        const far = 1000 + shadow.blur * p.scale * 2;
        const hole: [4]f32 = .{
            @as(f32, @floatFromInt(area.left)) + (shadow.x + shadow.spread) * p.scale,
            @as(f32, @floatFromInt(area.top)) + (shadow.y + shadow.spread) * p.scale,
            @as(f32, @floatFromInt(area.right)) + (shadow.x - shadow.spread) * p.scale,
            @as(f32, @floatFromInt(area.bottom)) + (shadow.y - shadow.spread) * p.scale,
        };
        const none: Canvas.Rect = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        p.canvas.fillShadow(.{ hole[0] - far, hole[1] - far, hole[2] + far, hole[1] }, none, deviation, ink);
        p.canvas.fillShadow(.{ hole[0] - far, hole[3], hole[2] + far, hole[3] + far }, none, deviation, ink);
        p.canvas.fillShadow(.{ hole[0] - far, hole[1], hole[0], hole[3] }, none, deviation, ink);
        p.canvas.fillShadow(.{ hole[2], hole[1], hole[2] + far, hole[3] }, none, deviation, ink);
    }

    pub fn color(p: *const Painter, c: Color) Color {
        return if (p.invert) c.inverted() else c;
    }

    pub fn text(p: *Painter, s: *const css.Style, x: f32, baseline: f32, string: []const u8) Allocator.Error!void {
        return p.styled(try layout.textStyle(p.lib, s), s, x, baseline, string);
    }

    fn run(p: *Painter, f: *const layout.Fragment, x: f32, baseline: f32, string: []const u8) Allocator.Error!void {
        return p.styled(try f.textStyle(p.lib), f.origin.style, x, baseline, string);
    }

    fn styled(p: *Painter, plain: Library.TextStyle, s: *const css.Style, x: f32, baseline: f32, string: []const u8) Allocator.Error!void {
        var style = plain;
        style.size *= p.scale;
        style.letter_spacing *= p.scale;
        try p.canvas.drawText(p.lib, style, x * p.scale + p.x, baseline * p.scale + p.y, string, p.color(s.color));
    }

    fn marker(p: *Painter, b: *const Box, m: layout.Marker, left: f32, top: f32) Allocator.Error!void {
        const s = b.style;
        const style = try layout.textStyle(p.lib, s);
        const ascent = @round(style.face.font().ascent * style.face.scale(style.size));
        const baseline = top + (firstBaseline(b) orelse ascent);
        if (m == .text) {
            const width = try p.lib.textWidth(style, m.text);
            const gap = try p.lib.textWidth(style, " ");
            if (!s.is_rtl) return p.text(s, left - width - gap, baseline, m.text);
            const digits = m.text[0 .. m.text.len - 1];
            const right = left + b.width + gap;
            try p.text(s, right, baseline, ".");
            return p.text(s, right + width - try p.lib.textWidth(style, digits), baseline, digits);
        }
        const offset = @floor(ascent * 2 / 3);
        const size = @floor((offset + 1) / 2);
        const x = if (s.is_rtl) left + b.width + 8 + offset - 1 - size else left - offset - 8 + 1;
        const y = baseline - ascent + @floor(3 * (ascent - offset) / 2);
        if (m == .square) return p.rect(x, y, size, size, s.color);
        const r = p.deviceRect(x, y, size, size);
        const rx = @as(f32, @floatFromInt(r.right - r.left)) / 2;
        const ry = @as(f32, @floatFromInt(r.bottom - r.top)) / 2;
        const center: Path.Point = .{ @as(f32, @floatFromInt(r.left)) + rx, @as(f32, @floatFromInt(r.top)) + ry };
        var path: Path = .{ .gpa = p.lib.gpa };
        defer path.deinit();
        try path.ellipse(center, rx, ry);
        if (m == .circle) try path.ellipse(center, rx - p.scale, ry - p.scale);
        try path.fill(p.canvas, .evenodd, p.color(s.color), true);
    }

    fn firstBaseline(b: *const layout.Box) ?f32 {
        if (b.fragments.len > 0) return b.fragments[0].baseline;
        for (b.children) |c| if (!c.isOut()) if (firstBaseline(c)) |y| return c.y + y;
        return null;
    }

    fn replaced(p: *Painter, b: *const Box, r: layout.Replaced, box_x: f32, box_y: f32) Allocator.Error!void {
        const s = b.style;
        const e = borderWidths(s);
        const left = e[3] + s.padding[3].resolve(b.width);
        const top = e[0] + s.padding[0].resolve(b.width);
        var width = b.width - left - e[1] - s.padding[1].resolve(b.width);
        var height = b.height - top - e[2] - s.padding[2].resolve(b.width);
        var x = box_x + left;
        var y = box_y + top;
        if (width <= 0 or height <= 0) return;
        if ((r.content == .image or r.content == .video) and s.object_fit != .fill) if (r.natural.ratio) |ratio| {
            const by_width: [2]f32 = .{ width, layout.snap(width / ratio) };
            const by_height: [2]f32 = .{ layout.snap(height * ratio), height };
            const contained = if (by_width[1] <= height) by_width else by_height;
            const natural: [2]f32 = if (r.natural.width) |w| .{ w, layout.snap(w / ratio) } else contained;
            const size = switch (s.object_fit) {
                .fill => unreachable,
                .contain => contained,
                .cover => if (by_width[1] >= height) by_width else by_height,
                .none => natural,
                .scale_down => if (natural[0] < contained[0]) natural else contained,
            };
            x += (width - size[0]) / 2;
            y += (height - size[1]) / 2;
            width, height = size;
        };
        const outer = p.canvas.clip;
        defer p.canvas.clip = outer;
        const content = p.deviceRect(box_x + left, box_y + top, b.width - left - e[1] - s.padding[1].resolve(b.width), b.height - top - e[2] - s.padding[2].resolve(b.width));
        p.canvas.clip = outer.intersect(content);
        if (p.canvas.clip.isEmpty()) return;
        var corners: Corners = .{};
        defer corners.finish(p);
        switch (r.content) {
            .image, .svg, .canvas, .video, .frame => if (s.anyRadius()) {
                var edges = e;
                for (&edges, s.padding) |*to, padding| to.* += padding.resolve(b.width);
                try corners.start(p, content, p.innerRadii(s, b.width, b.height, edges));
            },
            else => {},
        }
        switch (r.content) {
            .image => |i| try p.image(i, x, y, width, height),
            .svg => |v| try svg.draw(p.lib, p.canvas, v.root, .{ width, height }, @round(x * p.scale + p.x), @round(y * p.scale + p.y), width * p.scale, height * p.scale, p.invert),
            .canvas => |n| if (canvas_element.contextOf(n)) |c| {
                if (c.pixels.len == 0) return;
                try c.settle();
                const at = p.deviceRect(x, y, width, height);
                p.canvas.drawLayer(.{ .width = c.width, .height = c.height, .pixels = c.pixels }, .{ @floatFromInt(at.left), @floatFromInt(at.top), @floatFromInt(at.right - at.left), @floatFromInt(at.bottom - at.top) }, 1);
            },
            .video => |n| {
                if (media.frameOf(n)) |frame| {
                    const at = p.layerRect(x, y, width, height);
                    if (p.video_area) |total| total.* = total.unite(at.intersect(p.canvas.clip));
                    picture.draw(p.lib.io, p.canvas, frame, at, p.invert);
                }
                if (media.of(n)) |m| {
                    if (p.video_area) |total| if (m.player.shown != null) {
                        total.* = total.unite(p.canvas.clip);
                    };
                    try controls.draw(p, m, p.layerRect(box_x + left, box_y + top, b.width - left - e[1] - s.padding[1].resolve(b.width), b.height - top - e[2] - s.padding[2].resolve(b.width)));
                }
            },
            .frame => |n| if (Page.childOf(n)) |page| {
                const at = p.deviceRect(x, y, width, height);
                if (p.frame_record) |slot| slot.* = .{
                    .page = page,
                    .clip = p.canvas.clip,
                    .origin = .{ @floatFromInt(at.left), @floatFromInt(at.top) },
                    .has_radius = s.anyRadius(),
                    .after_overlap = false,
                    .under_color = if (s.background.a == 255) s.background else .white,
                };
                var inner: Painter = .{ .canvas = p.canvas, .lib = p.lib, .scale = p.scale, .x = @as(f32, @floatFromInt(at.left)) - page.scroll[0] * p.scale, .y = @as(f32, @floatFromInt(at.top)) - page.scroll[1] * p.scale, .invert = p.invert, .scroll = page.scroll, .video_area = p.video_area, .stage = p.stage };
                try inner.contents(page.tree);
                try inner.selection(page);
            },
            .gauge => |n| {
                const share: f32 = @floatCast(elements.gaugeShare(n));
                const bar_height = if (n.isTag(.progress)) @round(height / 2) else height;
                const bar_y = y + @round((height - bar_height) / 2);
                var rounded: css.Style = .{ .radius = @splat(.px(bar_height / 2)) };
                rounded.border = @splat(.{ .width = 1, .style = .solid, .color = .rgb(0xb2b2b2) });
                try p.fillRounded(&rounded, x, bar_y, width, bar_height, .rgb(0xefefef));
                if (share > 0) try p.fillRounded(&rounded, x, bar_y, width * share, bar_height, .rgb(if (n.isTag(.progress)) 0x0075ff else 0x107c10));
                try p.borders(&rounded, x, bar_y, width, bar_height, .{ true, true });
            },
            .range => |n| {
                const share: f32 = @floatCast(elements.gaugeShare(n));
                const middle = y + @round(height / 2);
                const track: css.Style = .{ .radius = @splat(.px(4)) };
                try p.fillRounded(&track, x, middle - 4, width, 8, .rgb(0xefefef));
                try p.fillRounded(&track, x, middle - 4, width * share, 8, .rgb(0x0075ff));
                const knob: css.Style = .{ .radius = @splat(.px(8)) };
                try p.fillRounded(&knob, x + (width - 16) * share, middle - 8, 16, 16, .rgb(0x0075ff));
            },
            .check => |n| {
                const on = n.isChecked();
                const is_radio = std.ascii.eqlIgnoreCase(n.attr("type") orelse "", "radio");
                var shape: css.Style = .{ .radius = @splat(.px(if (is_radio) width / 2 else 2.5)) };
                shape.border = @splat(.{ .width = 1, .style = .solid, .color = .rgb(if (on) 0x0075ff else 0x767676) });
                try p.fillRounded(&shape, x, y, width, height, if (on and !is_radio) .rgb(0x0075ff) else .white);
                try p.borders(&shape, x, y, width, height, .{ true, true });
                if (!on) return;
                if (is_radio) {
                    const dot: css.Style = .{ .radius = @splat(.px(width)) };
                    return p.fillRounded(&dot, x + width * 0.23, y + height * 0.23, width * 0.54, height * 0.54, .rgb(0x0075ff));
                }
                var path: Path = .{ .gpa = p.lib.gpa, .transform = .{ .a = width * p.scale / 13, .d = height * p.scale / 13, .e = x * p.scale + p.x, .f = y * p.scale + p.y } };
                defer path.deinit();
                try path.moveTo(.{ 2.6, 6.8 });
                for ([_]Path.Point{ .{ 3.9, 5.5 }, .{ 5.4, 7.0 }, .{ 9.2, 3.2 }, .{ 10.5, 4.5 }, .{ 5.4, 9.6 } }) |to| try path.lineTo(to);
                try path.close();
                try path.fill(p.canvas, .nonzero, p.color(.white), true);
            },
            .missing => {},
        }
    }

    fn image(p: *Painter, i: *const Image, x: f32, y: f32, w: f32, h: f32) Allocator.Error!void {
        const r = p.deviceRect(x, y, w, h);
        if (r.intersect(p.canvas.clip).isEmpty()) return;
        if (i.animation != null) if (p.stage) |stage| {
            if (p.video_area) |total| total.* = total.unite(r.intersect(p.canvas.clip));
            return i.drawFrame(stage, p.lib, p.canvas, r, p.invert);
        };
        try i.draw(p.lib, p.canvas, .{ w, h }, @floatFromInt(r.left), @floatFromInt(r.top), @floatFromInt(r.right - r.left), @floatFromInt(r.bottom - r.top), p.invert);
    }

    fn background(p: *Painter, b: *const Box, left: f32, top: f32) Allocator.Error!void {
        if (hidesEdge(b)) try p.shrunkBackground(b, left, top) else try p.fillRounded(b.style, left, top, b.width, b.height, b.style.background);
        try p.backgroundImage(b, left, top);
    }

    fn shrunkBackground(p: *Painter, b: *const Box, x: f32, y: f32) Allocator.Error!void {
        const r = p.deviceRect(x, y, b.width, b.height);
        if (r.intersect(p.canvas.clip).isEmpty()) return;
        var insets = borderWidths(b.style);
        for (&insets) |*inset| inset.* /= 2;
        var path: Path = .{ .gpa = p.lib.gpa };
        defer path.deinit();
        try path.ellipticRect(
            @as(f32, @floatFromInt(r.left)) + insets[3] * p.scale,
            @as(f32, @floatFromInt(r.top)) + insets[0] * p.scale,
            @as(f32, @floatFromInt(r.right)) - insets[1] * p.scale,
            @as(f32, @floatFromInt(r.bottom)) - insets[2] * p.scale,
            p.innerRadii(b.style, b.width, b.height, insets),
        );
        try path.fill(p.canvas, .nonzero, p.color(b.style.background), true);
    }

    fn backgroundImage(p: *Painter, b: *const Box, box_x: f32, box_y: f32) Allocator.Error!void {
        const s = b.style;
        const i = b.background_image orelse return;
        const e = borderWidths(s);
        const area_w = b.width - e[1] - e[3];
        const area_h = b.height - e[0] - e[2];
        if (area_w <= 0 or area_h <= 0) return;
        const ratio = i.natural.ratio orelse area_w / area_h;
        const contained = @min(area_w, area_h * ratio);
        var w = i.natural.width orelse if (i.natural.height) |h| h * ratio else contained;
        var h = i.natural.height orelse w / ratio;
        switch (s.background_size) {
            .contain => {
                w = contained;
                h = w / ratio;
            },
            .cover => {
                w = @max(area_w, area_h * ratio);
                h = w / ratio;
            },
            .size => |size| {
                const sw = size[0].resolveOrNull(area_w);
                const sh = size[1].resolveOrNull(area_h);
                if (sw != null or sh != null) {
                    w = sw orelse sh.? * ratio;
                    h = sh orelse w / ratio;
                }
            },
        }
        w = @trunc(w * 64) / 64;
        h = @trunc(h * 64) / 64;
        if (!(w > 0 and h > 0)) return;
        const outer = p.canvas.clip;
        defer p.canvas.clip = outer;
        const whole = p.deviceRect(box_x, box_y, b.width, b.height);
        p.canvas.clip = outer.intersect(whole);
        const clip = p.canvas.clip;
        if (clip.isEmpty()) return;
        var corners: Corners = .{};
        defer corners.finish(p);
        if (s.anyRadius()) try corners.start(p, whole, p.innerRadii(s, b.width, b.height, @splat(0)));
        var x = box_x + e[3] + s.background_position[0].resolve(area_w - w);
        var y = box_y + e[0] + s.background_position[1].resolve(area_h - h);
        const left = (@as(f32, @floatFromInt(clip.left)) - p.x) / p.scale;
        const top = (@as(f32, @floatFromInt(clip.top)) - p.y) / p.scale;
        const right = (@as(f32, @floatFromInt(clip.right)) - p.x) / p.scale;
        const bottom = (@as(f32, @floatFromInt(clip.bottom)) - p.y) / p.scale;
        if (s.background_repeat[0]) x += @floor((left - x) / w) * w;
        if (s.background_repeat[1]) y += @floor((top - y) / h) * h;
        const limit = 200;
        for (0..limit) |row| {
            const tile_y = y + @as(f32, @floatFromInt(row)) * h;
            if (tile_y >= bottom) break;
            for (0..limit) |column| {
                const tile_x = x + @as(f32, @floatFromInt(column)) * w;
                if (tile_x >= right) break;
                try p.image(i, tile_x, tile_y, w, h);
                if (!s.background_repeat[0]) break;
            }
            if (!s.background_repeat[1]) break;
        }
    }

    fn deviceRect(p: *Painter, x: f32, y: f32, w: f32, h: f32) Canvas.Rect {
        return .{
            .left = Canvas.snap(x * p.scale + p.x),
            .top = Canvas.snap(y * p.scale + p.y),
            .right = Canvas.snap((x + w) * p.scale + p.x),
            .bottom = Canvas.snap((y + h) * p.scale + p.y),
        };
    }

    fn layerRect(p: *Painter, x: f32, y: f32, w: f32, h: f32) Canvas.Rect {
        const at = p.deviceRect(x, y, w, h);
        return .{ .left = at.left, .top = at.top, .right = at.left + Canvas.snap(w * p.scale), .bottom = at.top + Canvas.snap(h * p.scale) };
    }

    fn rect(p: *Painter, x: f32, y: f32, w: f32, h: f32, c: Color) void {
        if (c.a == 0 or w <= 0 or h <= 0) return;
        var r = p.deviceRect(x, y, w, h);
        if (r.bottom == r.top) r.bottom += 1;
        if (r.right == r.left) r.right += 1;
        p.canvas.fill(r, p.color(c));
    }

    fn fillRounded(p: *Painter, s: *const css.Style, x: f32, y: f32, w: f32, h: f32, c: Color) Allocator.Error!void {
        if (c.a == 0 or w <= 0 or h <= 0) return;
        const r = p.deviceRect(x, y, w, h);
        if (!s.anyRadius()) return p.canvas.fill(r, p.color(c));
        if (r.intersect(p.canvas.clip).isEmpty()) return;
        var path: Path = .{ .gpa = p.lib.gpa };
        defer path.deinit();
        try p.addRounded(&path, s, r, w, 0);
        try path.fill(p.canvas, .nonzero, p.color(c), true);
    }

    fn addRounded(p: *Painter, path: *Path, s: *const css.Style, r: Canvas.Rect, w: f32, inset: f32) Allocator.Error!void {
        var radii: [4]f32 = undefined;
        for (&radii, s.radius) |*radius, l| radius.* = @max(0, l.resolve(w) * p.scale - inset);
        try path.roundedRect(
            @as(f32, @floatFromInt(r.left)) + inset,
            @as(f32, @floatFromInt(r.top)) + inset,
            @as(f32, @floatFromInt(r.right)) - inset,
            @as(f32, @floatFromInt(r.bottom)) - inset,
            radii,
        );
    }

    fn borderWidths(s: *const css.Style) [4]f32 {
        var v: [4]f32 = undefined;
        for (&v, s.border) |*w, b| w.* = b.used();
        return v;
    }

    fn borders(p: *Painter, s: *const css.Style, x: f32, y: f32, w: f32, h: f32, ends: [2]bool) Allocator.Error!void {
        const widths = borderWidths(s);
        if (widths[0] + widths[1] + widths[2] + widths[3] == 0 or s.border[0].collapsed) return;
        const outer = p.deviceRect(x, y, w, h);
        if (outer.intersect(p.canvas.clip).isEmpty()) return;
        if (s.border[0].style == .outset and std.mem.allEqual(f32, &widths, widths[0])) {
            const c = s.border[0].color orelse s.color;
            if (c.a == 0) return;
            var path: Path = .{ .gpa = p.lib.gpa };
            defer path.deinit();
            var rounded: css.Style = s.*;
            if (!s.anyRadius()) rounded.radius = @splat(.px(2.5));
            try p.addRounded(&path, &rounded, outer, w, 0);
            try p.addRounded(&path, &rounded, outer, w, @max(1, @round(p.scale)));
            return path.fill(p.canvas, .evenodd, p.color(c), true);
        }
        var thick: [4]i32 = undefined;
        var is_solid = true;
        for (&thick, widths, s.border, 0..) |*t, width, border, i| {
            const is_cut = (i == 3 and !ends[0]) or (i == 1 and !ends[1]);
            t.* = if (width <= 0 or is_cut) 0 else @max(1, Canvas.snap(width * p.scale));
            if (t.* > 0 and border.style != .solid and border.style != .outset) is_solid = false;
        }
        var is_mitred = false;
        var ink: ?Color = null;
        var is_plain = true;
        for (thick, s.border, 0..) |t, border, i| {
            if (t == 0) continue;
            const c = border.color orelse s.color;
            if (ink) |other| {
                if (!std.meta.eql(other, c)) is_plain = false;
            } else ink = c;
            const next = (i + 1) % 4;
            if (thick[next] > 0 and !std.meta.eql(s.border[next].color orelse s.color, c)) is_mitred = true;
        }
        if (is_solid and ink != null and (s.anyRadius() or is_mitred)) {
            var ring: Path = .{ .gpa = p.lib.gpa };
            defer ring.deinit();
            const left: f32 = @floatFromInt(outer.left);
            const top: f32 = @floatFromInt(outer.top);
            const right: f32 = @floatFromInt(outer.right);
            const bottom: f32 = @floatFromInt(outer.bottom);
            if (is_plain and std.mem.allEqual(i32, &thick, 1) and right - left > 2 and bottom - top > 2) {
                var radii = p.outerRadii(s, w, h);
                for (&radii) |*r| r.* = @max(0, r.* - 0.5);
                try ring.roundedRect(left + 0.5, top + 0.5, right - 0.5, bottom - 0.5, radii);
                return Hairline.draw(p.canvas, &ring, Canvas.pack(p.color(ink.?)));
            }
            var e: [4]f32 = undefined;
            for (&e, thick) |*to, t| to.* = @floatFromInt(t);
            try ring.roundedRect(left, top, right, bottom, p.outerRadii(s, w, h));
            var unscaled = e;
            for (&unscaled) |*to| to.* /= p.scale;
            if (left + e[3] < right - e[1] and top + e[0] < bottom - e[2]) {
                try ring.ellipticRect(left + e[3], top + e[0], right - e[1], bottom - e[2], p.innerRadii(s, w, h, unscaled));
            }
            if (is_plain) return ring.fill(p.canvas, .evenodd, p.color(ink.?), true);
            const corners: [4]Path.Point = .{ .{ left, top }, .{ right, top }, .{ right, bottom }, .{ left, bottom } };
            const inward: [4]Path.Point = .{ .{ e[3], e[0] }, .{ -e[1], e[0] }, .{ -e[1], -e[2] }, .{ e[3], -e[2] } };
            const reach: f32 = if (s.anyRadius()) @max(right - left, bottom - top) else 1;
            for (s.border, thick, 0..) |border, t, i| {
                const c = p.color(border.color orelse s.color);
                if (t == 0 or c.a == 0) continue;
                const a = i;
                const z = (i + 1) % 4;
                const axis = i % 2;
                const closing = @abs(inward[a][axis]) + @abs(inward[z][axis]);
                const length = if (axis == 0) right - left else bottom - top;
                const far = @max(1, @min(reach, if (closing > 0) length / closing else reach));
                var side: Path = .{ .gpa = p.lib.gpa };
                defer side.deinit();
                try side.moveTo(corners[a]);
                try side.lineTo(corners[z]);
                try side.lineTo(.{ corners[z][0] + inward[z][0] * far, corners[z][1] + inward[z][1] * far });
                try side.lineTo(.{ corners[a][0] + inward[a][0] * far, corners[a][1] + inward[a][1] * far });
                try side.close();
                const area = outer.intersect(p.canvas.clip).intersect(side.bounds());
                if (area.isEmpty()) continue;
                const whole = try ring.maskIn(.evenodd, area);
                defer whole.deinit(p.lib.gpa);
                const part = try side.maskIn(.nonzero, area);
                defer part.deinit(p.lib.gpa);
                const source = Canvas.pack(c);
                var py = area.top;
                while (py < area.bottom) : (py += 1) {
                    var px = area.left;
                    while (px < area.right) : (px += 1) {
                        const share = @as(u32, whole.at(px, py)) * part.at(px, py);
                        if (share > 0) p.canvas.put(px, py, source, @intCast((share + 127) / 255));
                    }
                }
            }
            return;
        }
        for (s.border, 0..) |border, i| {
            const width = border.used();
            if (width <= 0) continue;
            const side: css.Side = @fromBackingInt(@as(u2, @intCast(i)));
            if ((side == .left and !ends[0]) or (side == .right and !ends[1])) continue;
            var r = outer;
            switch (side) {
                .top => r.bottom = r.top + thick[i],
                .bottom => r.top = r.bottom - thick[i],
                .left => r.right = r.left + thick[i],
                .right => r.left = r.right - thick[i],
            }
            const horizontal = side == .top or side == .bottom;
            p.borderLine(r, horizontal, thick[i], border.style, p.color(border.color orelse s.color));
        }
    }

    fn borderLine(p: *Painter, r: Canvas.Rect, horizontal: bool, thick: i32, style: css.BorderStyle, c: Color) void {
        switch (style) {
            .none => {},
            .solid, .outset => p.canvas.fill(r, c),
            .double => {
                const third = @divTrunc(thick + 1, 3);
                if (third == 0 or thick < 3) return p.canvas.fill(r, c);
                var first = r;
                var second = r;
                if (horizontal) {
                    first.bottom = r.top + third;
                    second.top = r.bottom - third;
                } else {
                    first.right = r.left + third;
                    second.left = r.right - third;
                }
                p.canvas.fill(first, c);
                p.canvas.fill(second, c);
            },
            .dashed, .dotted => {
                const dash = if (style == .dotted) thick else thick * 3;
                const start = if (horizontal) r.left else r.top;
                const end = if (horizontal) @min(r.right, p.canvas.clip.right) else @min(r.bottom, p.canvas.clip.bottom);
                const hidden = @max(0, (if (horizontal) p.canvas.clip.left else p.canvas.clip.top) -| start);
                var at = start + @divTrunc(hidden, dash * 2) * dash * 2;
                while (at < end) : (at += dash * 2) {
                    var segment = r;
                    if (horizontal) {
                        segment.left = at;
                        segment.right = @min(at + dash, r.right);
                    } else {
                        segment.top = at;
                        segment.bottom = @min(at + dash, r.bottom);
                    }
                    p.canvas.fill(segment, c);
                }
            },
        }
    }
};
