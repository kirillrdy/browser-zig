const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("Canvas.zig");
const dom = @import("dom.zig");
const Node = dom.Node;
const css = @import("css/style.zig");
const Library = @import("font/Library.zig");
const css_parser = @import("css/parser.zig");
const media = @import("css/media.zig");
const net = @import("net.zig");
const gif = @import("image/gif.zig");
const jpeg = @import("image/jpeg.zig");
const png = @import("image/png.zig");
const svg = @import("image/svg.zig");
const TreeBuilder = @import("html/TreeBuilder.zig");

const Image = @This();

content: union(enum) {
    bitmap: []const png.Bitmap,
    vector: Vector,
},
natural: svg.Size,

pub const Vector = struct { root: *Node };

pub fn decode(arena: Allocator, data: []const u8) Allocator.Error!?Image {
    const is_png = std.mem.startsWith(u8, data, png.signature);
    const is_gif = std.mem.startsWith(u8, data, gif.signature);
    if (is_png or is_gif or std.mem.startsWith(u8, data, jpeg.signature)) {
        const bitmap = (if (is_png) png.decode(arena, data) else if (is_gif) gif.decode(arena, data) else jpeg.decode(arena, data)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        };
        const width: f32 = @floatFromInt(bitmap.width);
        const height: f32 = @floatFromInt(bitmap.height);
        return .{ .content = .{ .bitmap = try bitmap.levels(arena) }, .natural = .{ .width = width, .height = height, .ratio = width / height } };
    }
    if (std.mem.find(u8, data, "<svg") == null) return null;
    const document = try TreeBuilder.parse(arena, data);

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
    _ = try css.computeStyles(arena, document, .{ .user_agent = &defaults, .author = sheets.items }, .{ .width = 300, .height = 150 });
    return .{ .content = .{ .vector = .{ .root = root } }, .natural = svg.naturalSize(root) };
}

pub const Store = struct {
    base_url: []const u8 = "",
    map: std.StringHashMapUnmanaged(?*const Image) = .empty,
    source: ?Source = null,

    pub const Source = struct { context: *anyopaque, request: *const fn (*anyopaque, []const u8) Allocator.Error!void };

    pub fn find(s: *const Store, arena: Allocator, reference: []const u8) Allocator.Error!?*const Image {
        if (s.map.count() == 0 and s.source == null) return null;
        const url = net.resolve(arena, s.base_url, reference) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (s.map.get(url)) |known| return known;
        if (s.source) |source| {
            try source.request(source.context, url);
            return s.map.get(url) orelse null;
        }
        return null;
    }
};

pub fn sourceOf(img: *const Node, viewport: css.Viewport) ?[]const u8 {
    if (img.parent) |parent| if (parent.element()) |e| if (std.mem.eql(u8, e.name, "picture")) {
        var child = parent.first_child;
        while (child) |c| : (child = c.next) {
            if (c == img) break;
            if (!c.isTag(.source)) continue;
            if (c.attr("type")) |kind| if (!isSupported(kind)) continue;
            if (c.attr("media")) |query| if (!media.matches(query, viewport)) continue;
            var words = std.mem.tokenizeAny(u8, c.attr("srcset") orelse continue, " \t\r\n");
            return std.mem.trimEnd(u8, words.next() orelse continue, ",");
        }
    };
    const src = std.mem.trim(u8, img.attr("src") orelse return null, " \t\r\n");
    return if (src.len > 0) src else null;
}

fn isSupported(mime_type: []const u8) bool {
    return std.ascii.eqlIgnoreCase(mime_type, "image/png") or std.ascii.eqlIgnoreCase(mime_type, "image/jpeg") or std.ascii.eqlIgnoreCase(mime_type, "image/gif") or std.ascii.eqlIgnoreCase(mime_type, "image/svg+xml");
}

pub fn draw(image: *const Image, lib: *Library, canvas: *Canvas, size: [2]f32, x: f32, y: f32, width: f32, height: f32, invert: bool) Allocator.Error!void {
    switch (image.content) {
        .bitmap => |levels| {
            const rect: Canvas.Rect = .{ .left = Canvas.snap(x), .top = Canvas.snap(y), .right = Canvas.snap(x + width), .bottom = Canvas.snap(y + height) };
            try canvas.drawPicture(lib.gpa, levels, rect, invert);
        },
        .vector => |v| try svg.draw(lib, canvas, v.root, size, x, y, width, height, invert),
    }
}
