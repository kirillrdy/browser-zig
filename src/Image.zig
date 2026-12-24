//! Pictures: bitmaps and SVG documents.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("Canvas.zig");
const dom = @import("dom.zig");
const Node = dom.Node;
const css = @import("css/style.zig");
const css_parser = @import("css/parser.zig");
const media = @import("css/media.zig");
const net = @import("net.zig");
const png = @import("image/png.zig");
const svg = @import("image/svg.zig");
const TreeBuilder = @import("html/TreeBuilder.zig");

const Image = @This();

content: union(enum) {
    /// Each half the size of the one before, down to one pixel.
    bitmap: []const png.Bitmap,
    vector: Vector,
},
natural: svg.Size,

pub const Vector = struct { root: *const Node, styles: *const css.StyleMap };

/// Returns null for data in an unknown or unsupported format.
pub fn decode(arena: Allocator, data: []const u8) Allocator.Error!?Image {
    if (std.mem.startsWith(u8, data, png.signature)) {
        const bitmap = png.decode(arena, data) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidPng => return null,
        };
        const width: f32 = @floatFromInt(bitmap.width);
        const height: f32 = @floatFromInt(bitmap.height);
        return .{ .content = .{ .bitmap = try bitmap.levels(arena) }, .natural = .{ .width = width, .height = height, .ratio = width / height } };
    }
    if (std.mem.find(u8, data, "<svg") == null) return null;
    const document = try arena.create(dom.Document);
    document.* = try TreeBuilder.parse(arena, data);
    const root = document.find(.svg) orelse return null;
    var sheets: std.ArrayList(css_parser.Stylesheet) = .empty;
    var it: ?*Node = root;
    while (it) |node| : (it = node.following(root)) {
        if (!node.isTag(.style)) continue;
        var text: std.ArrayList(u8) = .empty;
        try node.appendTextContent(arena, &text);
        try sheets.append(arena, try css_parser.parseStylesheet(arena, text.items));
    }
    const defaults: css_parser.Stylesheet = .{ .rules = &.{}, .media = &.{} };
    const styles = try arena.create(css.StyleMap);
    styles.* = try css.computeStyles(arena, document, .{ .user_agent = &defaults, .author = sheets.items }, .{ .width = 300, .height = 150 });
    return .{ .content = .{ .vector = .{ .root = root, .styles = styles } }, .natural = svg.naturalSize(root) };
}

/// The images of one page, by absolute address.
pub const Store = struct {
    base_url: []const u8 = "",
    map: std.StringHashMapUnmanaged(*const Image) = .empty,

    pub fn find(s: *const Store, arena: Allocator, reference: []const u8) Allocator.Error!?*const Image {
        if (s.map.count() == 0) return null;
        const url = net.resolve(arena, s.base_url, reference) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return s.map.get(url);
    }
};

/// The address an `<img>` should load, taking `<picture>` into account.
pub fn sourceOf(img: *const Node, viewport: css.Viewport) ?[]const u8 {
    if (img.parent) |parent| if (parent.element()) |e| if (std.mem.eql(u8, e.name, "picture")) {
        var child = parent.first_child;
        while (child) |c| : (child = c.next) {
            if (c == img) break;
            if (!c.isTag(.source)) continue;
            if (c.attr("type")) |kind| if (!isSupported(kind)) continue;
            if (c.attr("media")) |query| if (!media.matches(query, viewport)) continue;
            // Only the first candidate; choosing by density is not supported.
            var words = std.mem.tokenizeAny(u8, c.attr("srcset") orelse continue, " \t\r\n");
            return std.mem.trimEnd(u8, words.next() orelse continue, ",");
        }
    };
    const src = std.mem.trim(u8, img.attr("src") orelse return null, " \t\r\n");
    return if (src.len > 0) src else null;
}

fn isSupported(mime_type: []const u8) bool {
    return std.ascii.eqlIgnoreCase(mime_type, "image/png") or std.ascii.eqlIgnoreCase(mime_type, "image/svg+xml");
}

/// Draws the image over a rectangle in device pixels. `size` is what it was laid
/// out for, before rounding to whole pixels.
pub fn draw(image: *const Image, gpa: Allocator, canvas: *Canvas, size: [2]f32, x: f32, y: f32, width: f32, height: f32, invert: bool) Allocator.Error!void {
    switch (image.content) {
        .bitmap => |levels| {
            const rect: Canvas.Rect = .{ .left = Canvas.snap(x), .top = Canvas.snap(y), .right = Canvas.snap(x + width), .bottom = Canvas.snap(y + height) };
            try canvas.drawPicture(gpa, levels, rect, invert);
        },
        .vector => |v| try svg.draw(gpa, canvas, v.root, v.styles, size, x, y, width, height, invert),
    }
}
