//! Draws a laid out document onto a canvas.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("Canvas.zig");
const Library = @import("font/Library.zig");
const css = @import("css/style.zig");
const layout = @import("layout.zig");
const Color = css.Color;

pub const Painter = struct {
    canvas: *Canvas,
    lib: *Library,
    /// Device pixels per CSS pixel.
    scale: f32,
    /// Device position of the document origin.
    x: f32 = 0,
    y: f32 = 0,

    /// Paints the page, filling the canvas's clip area with its background.
    pub fn document(p: *Painter, tree: layout.Tree) Allocator.Error!void {
        p.canvas.fill(p.canvas.clip, .white);
        const root = tree.root orelse return;
        // The root's background, or else the body's, covers the whole viewport.
        var background = root.style.background;
        if (background.a == 0) for (root.children) |c| {
            if (c.node) |n| if (n.isTag(.body)) {
                background = c.style.background;
            };
        };
        p.canvas.fill(p.canvas.clip, background);
        try p.box(root, background.a == 255);
    }

    /// `backdrop_done` skips the backgrounds already used for the viewport.
    fn box(p: *Painter, b: *const layout.Box, backdrop_done: bool) Allocator.Error!void {
        const s = b.style;
        const is_backdrop = if (b.node) |n| n.isTag(.html) or n.isTag(.body) else false;
        if (s.visible) {
            if (!(backdrop_done and is_backdrop)) p.rect(b.x, b.y, b.width, b.height, s.background);
            p.borders(b);
            if (b.marker) |m| try p.marker(b, m);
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

        if (f.origin.background) |bg| {
            const above = bg.padding[0].resolve(0);
            p.rect(f.x, f.top - above, f.width, f.height + above + bg.padding[2].resolve(0), bg.background);
        }
        if (f.content == .edge) return;
        try p.text(s, f.x, f.baseline, f.content.text);
        const thickness = @max(1 / p.scale, s.font_size / 16);
        if (s.underline) p.rect(f.x, f.baseline + s.font_size * 0.1, f.width, thickness, s.color);
        if (s.line_through) p.rect(f.x, f.baseline - s.font_size * 0.28, f.width, thickness, s.color);
    }

    fn text(p: *Painter, s: *const css.Style, x: f32, baseline: f32, string: []const u8) Allocator.Error!void {
        var style = try layout.textStyle(p.lib, s);
        style.size *= p.scale;
        style.letter_spacing *= p.scale;
        try p.canvas.drawText(p.lib, style, x * p.scale + p.x, baseline * p.scale + p.y, string, s.color);
    }

    fn marker(p: *Painter, b: *const layout.Box, string: []const u8) Allocator.Error!void {
        const style = try layout.textStyle(p.lib, b.style);
        const baseline = firstBaseline(b) orelse b.y + style.face.font().ascent * style.face.scale(style.size);
        const width = try p.lib.textWidth(style, string);
        try p.text(b.style, b.x - width - b.style.font_size * 0.5, baseline, string);
    }

    fn firstBaseline(b: *const layout.Box) ?f32 {
        if (b.fragments.len > 0) return b.fragments[0].baseline;
        for (b.children) |c| if (firstBaseline(c)) |y| return y;
        return null;
    }

    fn deviceRect(p: *Painter, x: f32, y: f32, w: f32, h: f32) Canvas.Rect {
        var r: Canvas.Rect = .{
            .left = Canvas.snap(x * p.scale + p.x),
            .top = Canvas.snap(y * p.scale + p.y),
            .right = Canvas.snap((x + w) * p.scale + p.x),
            .bottom = Canvas.snap((y + h) * p.scale + p.y),
        };
        // Thin lines must not vanish when their edges round together.
        if (h > 0 and r.bottom == r.top) r.bottom += 1;
        if (w > 0 and r.right == r.left) r.right += 1;
        return r;
    }

    fn rect(p: *Painter, x: f32, y: f32, w: f32, h: f32, color: Color) void {
        if (color.a == 0 or w <= 0 or h <= 0) return;
        p.canvas.fill(p.deviceRect(x, y, w, h), color);
    }

    fn borders(p: *Painter, b: *const layout.Box) void {
        const outer = p.deviceRect(b.x, b.y, b.width, b.height);
        for (b.style.border, 0..) |border, i| {
            const width = border.used();
            if (width <= 0) continue;
            const side: css.Side = @fromBackingInt(@as(u2, @intCast(i)));
            const thick: i32 = @max(1, Canvas.snap(width * p.scale));
            var r = outer;
            switch (side) {
                .top => r.bottom = r.top + thick,
                .bottom => r.top = r.bottom - thick,
                .left => r.right = r.left + thick,
                .right => r.left = r.right - thick,
            }
            const horizontal = side == .top or side == .bottom;
            p.borderLine(r, horizontal, thick, border.style, border.color orelse b.style.color);
        }
    }

    fn borderLine(p: *Painter, r: Canvas.Rect, horizontal: bool, thick: i32, style: css.BorderStyle, color: Color) void {
        switch (style) {
            .none => {},
            .solid => p.canvas.fill(r, color),
            .double => {
                const third = @divTrunc(thick + 1, 3);
                if (third == 0 or thick < 3) return p.canvas.fill(r, color);
                var first = r;
                var second = r;
                if (horizontal) {
                    first.bottom = r.top + third;
                    second.top = r.bottom - third;
                } else {
                    first.right = r.left + third;
                    second.left = r.right - third;
                }
                p.canvas.fill(first, color);
                p.canvas.fill(second, color);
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
                    p.canvas.fill(segment, color);
                }
            },
        }
    }
};
