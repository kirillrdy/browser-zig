const std = @import("std");
const Canvas = @import("Canvas.zig");
const Color = @import("css/color.zig").Color;
const Library = @import("font/Library.zig");
const graphemes = @import("font/graphemes.zig");

const Ui = @This();

canvas: *Canvas,
lib: *Library,
scale: f32,

pub fn rect(ui: Ui, x: f32, y: f32, w: f32, h: f32) Canvas.Rect {
    return .{
        .left = Canvas.snap(x * ui.scale),
        .top = Canvas.snap(y * ui.scale),
        .right = Canvas.snap((x + w) * ui.scale),
        .bottom = Canvas.snap((y + h) * ui.scale),
    };
}

pub fn fill(ui: Ui, x: f32, y: f32, w: f32, h: f32, color: Color) void {
    ui.canvas.fill(ui.rect(x, y, w, h), color);
}

/// A rectangle with a border that is one pixel wide.
pub fn box(ui: Ui, x: f32, y: f32, w: f32, h: f32, border: Color, inside: Color) void {
    ui.fill(x, y, w, h, border);
    ui.fill(x + 1, y + 1, w - 2, h - 2, inside);
}

pub fn style(ui: Ui, size: f32) !Library.TextStyle {
    const face = try ui.lib.select(.{ .families = "sans-serif", .weight = 400, .italic = false });
    return .{ .face = face, .size = size * ui.scale };
}

pub fn textWidth(ui: Ui, string: []const u8) !f32 {
    var arena: std.heap.ArenaAllocator = .init(ui.lib.gpa);
    defer arena.deinit();
    return Library.Text.widthOf(try Library.Text.line(ui.lib, arena.allocator(), try ui.style(14), string, null)) / ui.scale;
}

pub fn text(ui: Ui, x: f32, baseline: f32, string: []const u8, color: Color) !void {
    var arena: std.heap.ArenaAllocator = .init(ui.lib.gpa);
    defer arena.deinit();
    for (try Library.Text.line(ui.lib, arena.allocator(), try ui.style(14), string, null)) |p| {
        try ui.canvas.drawText(ui.lib, p.style, x * ui.scale + p.x, baseline * ui.scale, p.text, color);
    }
}

pub fn cut(ui: Ui, a: std.mem.Allocator, string: []const u8, width: f32) ![]const u8 {
    if (try ui.textWidth(string) <= width) return a.dupe(u8, string);
    var ends: std.ArrayList(usize) = .empty;
    var pos: usize = 0;
    while (pos < string.len) : (pos = graphemes.next(string, pos)) try ends.append(a, pos);
    var low: usize = 0;
    var high: usize = ends.items.len;
    while (low + 1 < high) {
        const middle = (low + high) / 2;
        if (try ui.textWidth(try shortened(a, string[0..ends.items[middle]])) <= width) low = middle else high = middle;
    }
    return shortened(a, string[0..ends.items[low]]);
}

fn shortened(a: std.mem.Allocator, string: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, string, " "), "\u{2026}" });
}
