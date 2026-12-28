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
const Animation = @import("image/Animation.zig");
const avif = @import("image/avif.zig");
const gif = @import("image/gif.zig");
const ico = @import("image/ico.zig");
const jpeg = @import("image/jpeg.zig");
const png = @import("image/png.zig");
const svg = @import("image/svg.zig");
const webp = @import("image/webp.zig");
const TreeBuilder = @import("html/TreeBuilder.zig");

const Image = @This();

content: union(enum) {
    bitmap: []const png.Bitmap,
    vector: Vector,
},
natural: svg.Size,
animation: ?*Animation = null,

pub const Vector = struct { root: *Node };

const Format = enum { png, gif, jpeg, webp, avif, ico };

fn formatOf(data: []const u8) ?Format {
    if (std.mem.startsWith(u8, data, png.signature)) return .png;
    if (std.mem.startsWith(u8, data, gif.signature)) return .gif;
    if (std.mem.startsWith(u8, data, jpeg.signature)) return .jpeg;
    if (avif.isAvif(data)) return .avif;
    if (std.mem.startsWith(u8, data, ico.signature)) return .ico;
    return if (webp.isWebp(data)) .webp else null;
}

fn decodeBitmap(gpa: Allocator, arena: Allocator, io: std.Io, data: []const u8, format: Format) Allocator.Error!?Image {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const own = scratch.allocator();
    const decoded = (switch (format) {
        .png => png.decode(own, data),
        .gif => gif.decode(own, data),
        .jpeg => jpeg.decode(own, data),
        .webp => webp.decode(own, data),
        .ico => ico.decode(own, data),
        .avif => avif.decode(std.heap.smp_allocator, own, io, data),
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const bitmap: png.Bitmap = .{ .width = decoded.width, .height = decoded.height, .pixels = try arena.dupe(u32, decoded.pixels) };
    const width: f32 = @floatFromInt(bitmap.width);
    const height: f32 = @floatFromInt(bitmap.height);
    const levels = try bitmap.levels(arena);
    const moving = switch (format) {
        .png => try png.animation(arena, data),
        .gif => try gif.animation(arena, data),
        .webp => try webp.animation(arena, data),
        .jpeg, .avif, .ico => null,
    };
    var image: Image = .{ .content = .{ .bitmap = levels }, .natural = .{ .width = width, .height = height, .ratio = width / height } };
    if (moving) |found| {
        const kept = try arena.create(Animation);
        kept.* = found;
        kept.arena = arena;
        kept.still = levels;
        image.animation = kept;
    }
    return image;
}

pub fn decode(gpa: Allocator, arena: Allocator, io: std.Io, data: []const u8) Allocator.Error!?Image {
    if (formatOf(data)) |format| return decodeBitmap(gpa, arena, io, data, format);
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
    recent: ?*Recent = null,

    /// Remembers what references stand for, since those with data in them are long.
    pub const Recent = struct {
        arena: Allocator,
        items: [32]struct { base: []const u8 = "", reference: []const u8 = "", url: []const u8 = "" } = @splat(.{}),

        fn at(r: *Recent, reference: []const u8) *@TypeOf(r.items[0]) {
            const n = reference.len;
            return &r.items[if (n == 0) 0 else (n *% 31 +% reference[n / 2] +% @as(usize, reference[n * 3 / 4]) * 7) % r.items.len];
        }

        fn find(r: *Recent, base: []const u8, reference: []const u8) ?[]const u8 {
            const x = r.at(reference);
            return if (x.url.len > 0 and std.mem.eql(u8, x.reference, reference) and std.mem.eql(u8, x.base, base)) x.url else null;
        }

        fn add(r: *Recent, base: []const u8, reference: []const u8, url: []const u8) Allocator.Error!void {
            const x = r.at(reference);
            if (x.url.len > 0) return;
            x.* = .{ .base = try r.arena.dupe(u8, base), .reference = try r.arena.dupe(u8, reference), .url = url };
        }
    };

    pub const Source = struct { context: *anyopaque, request: *const fn (*anyopaque, []const u8) Allocator.Error!void };

    pub fn find(s: *const Store, arena: Allocator, reference: []const u8) Allocator.Error!?*const Image {
        if (s.map.count() == 0 and s.source == null) return null;
        if (s.recent) |r| if (r.find(s.base_url, reference)) |url| if (s.map.get(url)) |known| return known;
        const url = net.resolve(arena, s.base_url, reference) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (s.map.getEntry(url)) |known| {
            if (s.recent) |r| try r.add(s.base_url, reference, known.key_ptr.*);
            return known.value_ptr.*;
        }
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

pub fn isSupported(mime_type: []const u8) bool {
    const essence = std.mem.trim(u8, mime_type[0 .. std.mem.findScalar(u8, mime_type, ';') orelse mime_type.len], " \t\r\n");
    for ([_][]const u8{ "image/png", "image/jpeg", "image/gif", "image/svg+xml", "image/webp", "image/apng", "image/avif" }) |known| if (std.ascii.eqlIgnoreCase(essence, known)) return true;
    return false;
}

pub fn drawFrame(image: *const Image, stage: *Animation.Stage, lib: *Library, canvas: *Canvas, rect: Canvas.Rect, invert: bool) Allocator.Error!void {
    const a = image.animation.?;
    try stage.show(a);
    const levels = try a.picture(lib.gpa, @intCast(rect.right - rect.left), @intCast(rect.bottom - rect.top));
    try canvas.drawPicture(lib.gpa, levels, rect, invert);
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

test "decoding leaves nothing behind but what it returns" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "photo.jpg", "lossy.webp", "lossless.webp", "moving.webp", "moving.gif", "moving.png" }) |name| {
        var path: [64]u8 = undefined;
        const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.bufPrint(&path, "testdata/images/{s}", .{name}), gpa, .unlimited);
        defer gpa.free(data);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try std.testing.expect((try decode(gpa, arena.allocator(), std.testing.io, data)) != null);
    }
}
