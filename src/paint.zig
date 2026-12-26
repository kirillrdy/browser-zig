const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("Canvas.zig");
const Image = @import("Image.zig");
const Library = @import("font/Library.zig");
const Path = @import("Path.zig");
const css = @import("css/style.zig");
const layout = @import("layout.zig");
const Box = layout.Box;
const Page = @import("Page.zig");
const canvas_element = @import("web/canvas.zig");
const media = @import("web/media.zig");
const picture = @import("media/picture.zig");
const dom = @import("dom.zig");
const elements = @import("web/elements.zig");
const forms = @import("web/forms.zig");
const geometry = @import("web/geometry.zig");
const input = @import("web/input.zig");
const svg = @import("image/svg.zig");
const Color = css.Color;

pub const Painter = struct {
    canvas: *Canvas,
    lib: *Library,
    scale: f32,
    x: f32 = 0,
    y: f32 = 0,
    invert: bool = false,
    scroll: [2]f32 = .{ 0, 0 },
    /// Grows to the area that videos cover.
    video_area: ?*Canvas.Rect = null,

    pub fn document(p: *Painter, tree: layout.Tree) Allocator.Error!void {
        p.canvas.tiles = .{ .top = Canvas.snap(p.y), .width = @intCast(p.canvas.width) };
        defer p.canvas.tiles = null;
        if (tree.root == null or p.color(backdropOf(tree.root.?).style.background).a != 255) p.canvas.fill(p.canvas.clip, .white);
        try p.contents(tree);
    }

    /// The box whose background covers the whole page.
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

    const Layer = struct { box: *const Box, x: f32, y: f32, clip: Canvas.Rect, z: i32, fixed: bool };

    const Situation = struct { backdrop: ?*const Box = null, fixed: bool = false };

    const Collector = struct {
        p: *Painter,
        list: std.ArrayList(Layer) = .empty,
        base: Canvas.Rect,

        fn walk(c: *Collector, b: *const Box, x: f32, y: f32, clip: Canvas.Rect, holder_clip: Canvas.Rect, fixed: bool) Allocator.Error!void {
            if (!b.has_layers) return;
            const inner = if (b.clip) clip.intersect(c.p.paddingRect(b, x, y)) else clip;
            const held = if (b.holds(.absolute)) inner else holder_clip;
            const s = b.scrollOf();
            for (b.children) |child| try c.visit(child, x - s[0], y - s[1], inner, held, fixed);
            for (b.fragments) |f| if (f.content == .box) try c.visit(f.content.box, x - s[0], y - s[1], inner, held, fixed);
        }

        fn visit(c: *Collector, b: *const Box, outer_x: f32, outer_y: f32, clip: Canvas.Rect, held: Canvas.Rect, outer_fixed: bool) Allocator.Error!void {
            var x = outer_x + b.x;
            var y = outer_y + b.y;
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
            try c.list.append(c.p.lib.gpa, .{ .box = b, .x = x, .y = y, .clip = used, .z = b.style.z_index orelse 0, .fixed = fixed });
            if (!isContext(b)) try c.walk(b, x, y, used, used, fixed);
        }
    };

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
        try p.decorations(b, x, y, how);
        if (!b.has_layers) return p.inside(b, x, y, how);
        var collector: Collector = .{ .p = p, .base = outer_clip };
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
        const b = l.box;
        const s = b.style;
        const how: Situation = .{ .fixed = l.fixed };
        if (!isContext(b)) {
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
            const e = layout.extentOf(b);
            const margin = 2;
            const scale = p.scale;
            const width: u32 = @intFromFloat(std.math.clamp(@ceil(e[0] * scale), 0, 4096) + margin * 2);
            const height: u32 = @intFromFloat(std.math.clamp(@ceil(e[1] * scale), 0, 4096) + margin * 2);
            const pixels = try gpa.alloc(u32, @as(usize, width) * height);
            defer gpa.free(pixels);
            const has_video = try p.offscreen(pixels, width, height, .{ margin, margin }, b, .{ 0, 0 }, how);
            const place: Path.Transform = .{ .a = scale, .d = scale, .e = x * scale + p.x, .f = y * scale + p.y };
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
            // The videos are somewhere in what the layer may cover.
            if (has_video) if (p.video_area) |total| {
                total.* = total.unite(outer.clip);
            };
            return;
        }
        const area = outer.clip;
        const width: u32 = @intCast(area.right - area.left);
        const height: u32 = @intCast(area.bottom - area.top);
        const pixels = try gpa.alloc(u32, @as(usize, width) * height);
        defer gpa.free(pixels);
        const has_video = try p.offscreen(pixels, width, height, .{ p.x - @as(f32, @floatFromInt(area.left)), p.y - @as(f32, @floatFromInt(area.top)) }, b, .{ x, y }, how);
        if (has_video) if (p.video_area) |total| {
            total.* = total.unite(area);
        };
        p.canvas.drawLayer(.{ .width = width, .height = height, .pixels = pixels }, .{ @floatFromInt(area.left), @floatFromInt(area.top), @floatFromInt(width), @floatFromInt(height) }, s.opacity);
    }

    /// Paints a box onto transparent pixels of its own. Returns whether there is a video in it.
    fn offscreen(p: *Painter, pixels: []u32, width: u32, height: u32, origin: [2]f32, b: *const Box, at: [2]f32, how: Situation) Allocator.Error!bool {
        @memset(pixels, 0);
        var target: Canvas = .init(pixels, width, height);
        var video_area: Canvas.Rect = .empty;
        var inner = p.*;
        inner.canvas = &target;
        inner.x, inner.y = origin;
        inner.video_area = &video_area;
        try inner.stack(b, at[0], at[1], how);
        return !video_area.isEmpty();
    }

    fn decorations(p: *Painter, b: *const Box, x: f32, y: f32, how: Situation) Allocator.Error!void {
        const s = b.style;
        if (!s.visible) return;
        for (s.shadows) |shadow| if (!shadow.inset) p.dropShadow(s, shadow, x, y, b.width, b.height);
        if (how.backdrop != b) try p.background(b, x, y);
        for (s.shadows) |shadow| if (shadow.inset) p.insetShadow(s, shadow, x, y, b.width, b.height);
        try p.borders(s, x, y, b.width, b.height, .{ true, true });
        if (b.marker) |m| try p.marker(b, m, x, y);
        if (b.replaced) |r| try p.replaced(b, r, x, y);
        const outline = s.outline.used();
        if (outline > 0) {
            var around = s.*;
            around.border = @splat(s.outline);
            const grow = outline + s.outline_offset;
            for (&around.radius) |*r| if (r.resolve(1) > 0) {
                r.* = .px(r.resolve(b.width) + grow);
            };
            try p.borders(&around, x - grow, y - grow, b.width + 2 * grow, b.height + 2 * grow, .{ true, true });
        }
    }

    fn paddingRect(p: *Painter, b: *const Box, x: f32, y: f32) Canvas.Rect {
        const e = b.borders();
        return p.deviceRect(x + e[3], y + e[0], b.width - e[1] - e[3], b.height - e[0] - e[2]);
    }

    fn inside(p: *Painter, b: *const Box, outer_x: f32, outer_y: f32, how: Situation) Allocator.Error!void {
        const outer_clip = p.canvas.clip;
        defer p.canvas.clip = outer_clip;
        if (b.clip) {
            p.canvas.clip = outer_clip.intersect(p.paddingRect(b, outer_x, outer_y));
            if (p.canvas.clip.isEmpty()) return;
        }
        const s = b.scrollOf();
        const x = outer_x - s[0];
        const y = outer_y - s[1];
        for (b.fragments) |*f| try p.fragment(b, f, x, y);
        for (b.children) |c| if (!c.isLayer()) try p.box(c, x + c.x, y + c.y, how);
    }

    fn box(p: *Painter, b: *const Box, x: f32, y: f32, how: Situation) Allocator.Error!void {
        const clip = p.canvas.clip;
        const top = y * p.scale + p.y;
        if (b.clip and (top > @as(f32, @floatFromInt(clip.bottom)) + 64 or top + b.height * p.scale < @as(f32, @floatFromInt(clip.top)) - 64)) return;
        const outer_invert = p.invert;
        defer p.invert = outer_invert;
        if (b.style.invert) p.invert = !p.invert;
        try p.decorations(b, x, y, how);
        try p.inside(b, x, y, how);
    }

    fn fragment(p: *Painter, b: *const Box, f: *const layout.Fragment, x: f32, y: f32) Allocator.Error!void {
        if (f.content == .box) {
            const c = f.content.box;
            return if (c.isLayer()) {} else p.box(c, x + c.x, y + c.y, .{});
        }
        const s = f.origin.style;
        const top = (y + f.top) * p.scale + p.y;
        const bottom = (y + f.top + f.height) * p.scale + p.y;
        const clip = p.canvas.clip;
        const slack = f.height * p.scale;
        if (!s.visible or bottom + slack < @as(f32, @floatFromInt(clip.top)) or top - slack > @as(f32, @floatFromInt(clip.bottom))) return;

        switch (f.content) {
            .box => unreachable,
            .element => |ends| {
                try p.fillRounded(s, x + f.x, y + f.top, f.width, f.height, s.background);
                try p.borders(s, x + f.x, y + f.top, f.width, f.height, ends);
            },
            .text => |string| {
                const left = x + f.x;
                const baseline = y + f.baseline;
                if (b.style.ellipsis and b.clip) {
                    const e = b.borders();
                    const right = b.width - e[1] - b.style.padding[1].resolve(b.width);
                    if (f.x + f.width > right + 0.5) return p.shortened(s, left, baseline, string, right - f.x);
                }
                try p.text(s, left, baseline, string);
                const thickness = @max(1 / p.scale, s.font_size / 16);
                if (s.underline) p.rect(left, baseline + s.font_size * 0.1, f.width, thickness, s.color);
                if (s.line_through) p.rect(left, baseline - s.font_size * 0.28, f.width, thickness, s.color);
            },
        }
    }

    fn shortened(p: *Painter, s: *const css.Style, x: f32, baseline: f32, string: []const u8, room: f32) Allocator.Error!void {
        const style = try layout.textStyle(p.lib, s);
        const dots = "\u{2026}";
        const space = room - try p.lib.textWidth(style, dots);
        var end: usize = 0;
        var width: f32 = 0;
        while (end < string.len) {
            var next = end;
            _ = Library.decode(string, &next);
            const w = try p.lib.textWidth(style, string[0..next]);
            if (w > space) break;
            width = w;
            end = next;
        }
        if (room <= 0) return;
        try p.text(s, x, baseline, string[0..end]);
        try p.text(s, x + width, baseline, dots);
    }

    fn dropShadow(p: *Painter, s: *const css.Style, shadow: css.Shadow, x: f32, y: f32, w: f32, h: f32) void {
        const ink = p.color(shadow.color orelse s.color);
        if (ink.a == 0) return;
        const hole = if (s.background.a == 255 or s.background.a == 0 and !s.anyRadius()) p.deviceRect(x, y, w, h) else Canvas.Rect{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        const left = x + shadow.x - shadow.spread;
        const top = y + shadow.y - shadow.spread;
        const area: [4]f32 = .{ left * p.scale + p.x, top * p.scale + p.y, (left + w + 2 * shadow.spread) * p.scale + p.x, (top + h + 2 * shadow.spread) * p.scale + p.y };
        p.canvas.fillShadow(area, hole, @max(0.01, shadow.blur * p.scale / 2), ink);
    }

    fn insetShadow(p: *Painter, s: *const css.Style, shadow: css.Shadow, x: f32, y: f32, w: f32, h: f32) void {
        const ink = p.color(shadow.color orelse s.color);
        if (ink.a == 0) return;
        const e = borderWidths(s);
        const outer = p.canvas.clip;
        defer p.canvas.clip = outer;
        const area = p.deviceRect(x + e[3], y + e[0], w - e[1] - e[3], h - e[0] - e[2]);
        p.canvas.clip = outer.intersect(area);
        if (p.canvas.clip.isEmpty()) return;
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

    fn color(p: *const Painter, c: Color) Color {
        return if (p.invert) c.inverted() else c;
    }

    fn text(p: *Painter, s: *const css.Style, x: f32, baseline: f32, string: []const u8) Allocator.Error!void {
        var style = try layout.textStyle(p.lib, s);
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
            return p.text(s, left - width - s.font_size * 0.5, baseline, m.text);
        }
        const offset = @floor(ascent * 2 / 3);
        const size = @floor((offset + 1) / 2);
        const x = left - offset - 8 + 1;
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
        p.canvas.clip = outer.intersect(p.deviceRect(box_x + left, box_y + top, b.width - left, b.height - top));
        if (p.canvas.clip.isEmpty()) return;
        switch (r.content) {
            .image => |i| try p.image(i, x, y, width, height),
            .svg => |v| try svg.draw(p.lib, p.canvas, v.root, .{ width, height }, @round(x * p.scale + p.x), @round(y * p.scale + p.y), width * p.scale, height * p.scale, p.invert),
            .canvas => |n| if (canvas_element.contextOf(n)) |c| {
                if (c.pixels.len == 0) return;
                const at = p.deviceRect(x, y, width, height);
                p.canvas.drawLayer(.{ .width = c.width, .height = c.height, .pixels = c.pixels }, .{ @floatFromInt(at.left), @floatFromInt(at.top), @floatFromInt(at.right - at.left), @floatFromInt(at.bottom - at.top) }, 1);
            },
            .video => |n| if (media.frameOf(n)) |frame| {
                const at = p.deviceRect(x, y, width, height);
                if (p.video_area) |total| total.* = total.unite(at.intersect(p.canvas.clip));
                picture.draw(p.lib.io, p.canvas, frame, at, p.invert);
            },
            .frame => |n| if (Page.childOf(n)) |page| {
                const at = p.deviceRect(x, y, width, height);
                var inner: Painter = .{ .canvas = p.canvas, .lib = p.lib, .scale = p.scale, .x = @as(f32, @floatFromInt(at.left)) - page.scroll[0] * p.scale, .y = @as(f32, @floatFromInt(at.top)) - page.scroll[1] * p.scale, .invert = p.invert, .scroll = page.scroll, .video_area = p.video_area };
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
        try i.draw(p.lib, p.canvas, .{ w, h }, @floatFromInt(r.left), @floatFromInt(r.top), @floatFromInt(r.right - r.left), @floatFromInt(r.bottom - r.top), p.invert);
    }

    fn background(p: *Painter, b: *const Box, left: f32, top: f32) Allocator.Error!void {
        try p.fillRounded(b.style, left, top, b.width, b.height, b.style.background);
        try p.backgroundImage(b, left, top);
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
        p.canvas.clip = outer.intersect(p.deviceRect(box_x, box_y, b.width, b.height));
        const clip = p.canvas.clip;
        if (clip.isEmpty()) return;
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
        if (widths[0] + widths[1] + widths[2] + widths[3] == 0) return;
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
        if (s.anyRadius() and s.border[0].style == .solid and std.mem.allEqual(f32, &widths, widths[0])) {
            var path: Path = .{ .gpa = p.lib.gpa };
            defer path.deinit();
            try p.addRounded(&path, s, outer, w, 0);
            try p.addRounded(&path, s, outer, w, widths[0] * p.scale);
            return path.fill(p.canvas, .evenodd, p.color(s.border[0].color orelse s.color), true);
        }
        for (s.border, 0..) |border, i| {
            const width = border.used();
            if (width <= 0) continue;
            const side: css.Side = @fromBackingInt(@as(u2, @intCast(i)));
            if ((side == .left and !ends[0]) or (side == .right and !ends[1])) continue;
            const thick: i32 = @max(1, Canvas.snap(width * p.scale));
            var r = outer;
            switch (side) {
                .top => r.bottom = r.top + thick,
                .bottom => r.top = r.bottom - thick,
                .left => r.right = r.left + thick,
                .right => r.left = r.right - thick,
            }
            const horizontal = side == .top or side == .bottom;
            p.borderLine(r, horizontal, thick, border.style, p.color(border.color orelse s.color));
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
