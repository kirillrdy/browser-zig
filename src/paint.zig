//! Draws a laid out document onto a canvas.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("Canvas.zig");
const Image = @import("Image.zig");
const Library = @import("font/Library.zig");
const Path = @import("Path.zig");
const css = @import("css/style.zig");
const layout = @import("layout.zig");
const svg = @import("image/svg.zig");
const Color = css.Color;

pub const Painter = struct {
    canvas: *Canvas,
    lib: *Library,
    /// Device pixels per CSS pixel.
    scale: f32,
    /// Device position of the document origin.
    x: f32 = 0,
    y: f32 = 0,
    /// Set while inside an element with `filter: invert()`.
    invert: bool = false,

    /// Paints the page, filling the canvas's clip area with its background.
    pub fn document(p: *Painter, tree: layout.Tree) Allocator.Error!void {
        p.canvas.tiles = .{ .top = Canvas.snap(p.y), .width = @intCast(p.canvas.width) };
        defer p.canvas.tiles = null;
        p.canvas.fill(p.canvas.clip, .white);
        const root = tree.root orelse return;
        // The root's background, or else the body's, covers the whole viewport.
        var backdrop = root.style.background;
        if (backdrop.a == 0) for (root.children) |c| {
            if (c.node) |n| if (n.isTag(.body)) {
                backdrop = c.style.background;
            };
        };
        p.canvas.fill(p.canvas.clip, backdrop);
        try p.box(root, backdrop.a == 255);
    }

    /// `backdrop_done` skips the backgrounds already used for the viewport.
    fn box(p: *Painter, b: *const layout.Box, backdrop_done: bool) Allocator.Error!void {
        const s = b.style;
        const outer_invert = p.invert;
        defer p.invert = outer_invert;
        if (s.invert) p.invert = !p.invert;
        const is_backdrop = if (b.node) |n| n.isTag(.html) or n.isTag(.body) else false;
        if (s.visible) {
            if (!(backdrop_done and is_backdrop)) try p.background(b);
            try p.borders(s, b.x, b.y, b.width, b.height, .{ true, true });
            if (b.marker) |m| try p.marker(b, m);
            if (b.replaced) |r| try p.replaced(b, r);
        }
        const outer_clip = p.canvas.clip;
        defer p.canvas.clip = outer_clip;
        if (b.clip) {
            const e = borderWidths(s);
            p.canvas.clip = outer_clip.intersect(p.deviceRect(b.x + e[3], b.y + e[0], b.width - e[1] - e[3], b.height - e[0] - e[2]));
            if (p.canvas.clip.isEmpty()) return;
        }
        for (b.fragments) |*f| try p.fragment(f);
        for (b.children) |c| try p.box(c, backdrop_done);
    }

    fn fragment(p: *Painter, f: *const layout.Fragment) Allocator.Error!void {
        if (f.content == .box) return p.box(f.content.box, false);
        const s = f.origin.style;
        const top = f.top * p.scale + p.y;
        const bottom = (f.top + f.height) * p.scale + p.y;
        const clip = p.canvas.clip;
        const slack = f.height * p.scale;
        if (!s.visible or bottom + slack < @as(f32, @floatFromInt(clip.top)) or top - slack > @as(f32, @floatFromInt(clip.bottom))) return;

        switch (f.content) {
            .box => unreachable,
            .element => |ends| {
                try p.fillRounded(s, f.x, f.top, f.width, f.height, s.background);
                try p.borders(s, f.x, f.top, f.width, f.height, ends);
            },
            .text => |string| {
                try p.text(s, f.x, f.baseline, string);
                const thickness = @max(1 / p.scale, s.font_size / 16);
                if (s.underline) p.rect(f.x, f.baseline + s.font_size * 0.1, f.width, thickness, s.color);
                if (s.line_through) p.rect(f.x, f.baseline - s.font_size * 0.28, f.width, thickness, s.color);
            },
        }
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

    fn marker(p: *Painter, b: *const layout.Box, m: layout.Marker) Allocator.Error!void {
        const s = b.style;
        const style = try layout.textStyle(p.lib, s);
        const ascent = @round(style.face.font().ascent * style.face.scale(style.size));
        const baseline = firstBaseline(b) orelse b.y + ascent;
        if (m == .text) {
            const width = try p.lib.textWidth(style, m.text);
            return p.text(s, b.x - width - s.font_size * 0.5, baseline, m.text);
        }
        // Bullets are drawn as shapes, sized in whole pixels.
        const offset = @floor(ascent * 2 / 3);
        const size = @floor((offset + 1) / 2);
        const x = b.x - offset - 8 + 1;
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
        for (b.children) |c| if (firstBaseline(c)) |y| return y;
        return null;
    }

    // --- Images ---

    fn replaced(p: *Painter, b: *const layout.Box, r: layout.Replaced) Allocator.Error!void {
        const s = b.style;
        const e = borderWidths(s);
        const left = e[3] + s.padding[3].resolve(b.width);
        const top = e[0] + s.padding[0].resolve(b.width);
        var width = b.width - left - e[1] - s.padding[1].resolve(b.width);
        var height = b.height - top - e[2] - s.padding[2].resolve(b.width);
        var x = b.x + left;
        var y = b.y + top;
        if (r.content == .image and s.object_fit != .fill) if (r.natural.ratio) |ratio| {
            // Limited by the width or by the height, in layout units.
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
        p.canvas.clip = outer.intersect(p.deviceRect(b.x + left, b.y + top, b.width - left, b.height - top));
        switch (r.content) {
            .image => |i| try p.image(i, x, y, width, height),
            // The origin moves to a whole pixel, but the size stays.
            .svg => |v| try svg.draw(p.lib.gpa, p.canvas, v.root, v.styles, .{ width, height }, @round(x * p.scale + p.x), @round(y * p.scale + p.y), width * p.scale, height * p.scale, p.invert),
        }
    }

    fn image(p: *Painter, i: *const Image, x: f32, y: f32, w: f32, h: f32) Allocator.Error!void {
        // Images cover whole pixels.
        const r = p.deviceRect(x, y, w, h);
        if (r.intersect(p.canvas.clip).isEmpty()) return;
        try i.draw(p.lib.gpa, p.canvas, .{ w, h }, @floatFromInt(r.left), @floatFromInt(r.top), @floatFromInt(r.right - r.left), @floatFromInt(r.bottom - r.top), p.invert);
    }

    fn background(p: *Painter, b: *const layout.Box) Allocator.Error!void {
        const s = b.style;
        try p.fillRounded(s, b.x, b.y, b.width, b.height, s.background);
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
        // Layout works in steps of 1/64 pixel.
        w = @trunc(w * 64) / 64;
        h = @trunc(h * 64) / 64;
        if (!(w > 0 and h > 0)) return;
        const outer = p.canvas.clip;
        defer p.canvas.clip = outer;
        p.canvas.clip = outer.intersect(p.deviceRect(b.x, b.y, b.width, b.height));
        const clip = p.canvas.clip;
        if (clip.isEmpty()) return;
        var x = b.x + e[3] + s.background_position[0].resolve(area_w - w);
        var y = b.y + e[0] + s.background_position[1].resolve(area_h - h);
        // Where the visible area starts and ends, in the document.
        const left = (@as(f32, @floatFromInt(clip.left)) - p.x) / p.scale;
        const top = (@as(f32, @floatFromInt(clip.top)) - p.y) / p.scale;
        const right = (@as(f32, @floatFromInt(clip.right)) - p.x) / p.scale;
        const bottom = (@as(f32, @floatFromInt(clip.bottom)) - p.y) / p.scale;
        if (s.background_repeat[0]) x += @floor((left - x) / w) * w;
        if (s.background_repeat[1]) y += @floor((top - y) / h) * h;
        const limit = 200; // Tiles of a pixel or so are not worth the time.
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

    // --- Rectangles ---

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
        // Thin lines must not vanish when their edges round together.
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

    /// `ends` tells whether to draw the left and right sides.
    fn borders(p: *Painter, s: *const css.Style, x: f32, y: f32, w: f32, h: f32, ends: [2]bool) Allocator.Error!void {
        const widths = borderWidths(s);
        if (widths[0] + widths[1] + widths[2] + widths[3] == 0) return;
        const outer = p.deviceRect(x, y, w, h);
        if (outer.intersect(p.canvas.clip).isEmpty()) return;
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
            .solid => p.canvas.fill(r, c),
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
                // Start near the visible area; a border can be very long.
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
