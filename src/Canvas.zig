//! A software drawing surface of XRGB8888 pixels.

const std = @import("std");
const Color = @import("css/color.zig").Color;
const Library = @import("font/Library.zig");
const Mask = @import("font/Rasterizer.zig").Mask;

const Canvas = @This();

pixels: []u32,
width: u32,
height: u32,
clip: Rect,

/// Device pixels; `right` and `bottom` are exclusive.
pub const Rect = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    pub fn intersect(a: Rect, b: Rect) Rect {
        return .{
            .left = @max(a.left, b.left),
            .top = @max(a.top, b.top),
            .right = @min(a.right, b.right),
            .bottom = @min(a.bottom, b.bottom),
        };
    }

    pub fn isEmpty(r: Rect) bool {
        return r.left >= r.right or r.top >= r.bottom;
    }
};

pub fn init(pixels: []u32, width: u32, height: u32) Canvas {
    std.debug.assert(pixels.len >= @as(usize, width) * height);
    return .{
        .pixels = pixels,
        .width = width,
        .height = height,
        .clip = .{ .left = 0, .top = 0, .right = @intCast(width), .bottom = @intCast(height) },
    };
}

/// Rounds to the nearest pixel, saturating values far outside any surface.
pub fn snap(v: f32) i32 {
    return @intFromFloat(std.math.clamp(@round(v), -1e9, 1e9));
}

pub fn fill(c: *Canvas, rect: Rect, color: Color) void {
    const r = rect.intersect(c.clip);
    if (r.isEmpty() or color.a == 0) return;
    const left: usize = @intCast(r.left);
    const right: usize = @intCast(r.right);
    for (@intCast(r.top)..@intCast(r.bottom)) |y| {
        const row = c.pixels[y * c.width ..][left..right];
        if (color.a == 255) @memset(row, pack(color)) else for (row) |*p| p.* = blend(p.*, color, color.a);
    }
}

fn pack(color: Color) u32 {
    return 0xFF000000 | @as(u32, color.r) << 16 | @as(u32, color.g) << 8 | color.b;
}

fn blend(under: u32, color: Color, alpha: u32) u32 {
    const inverse = 255 - alpha;
    const r = (color.r * alpha + (under >> 16 & 0xFF) * inverse + 127) / 255;
    const g = (color.g * alpha + (under >> 8 & 0xFF) * inverse + 127) / 255;
    const b = (color.b * alpha + (under & 0xFF) * inverse + 127) / 255;
    return 0xFF000000 | r << 16 | g << 8 | b;
}

pub fn drawMask(c: *Canvas, mask: Mask, x: i32, y: i32, color: Color) void {
    const left = x +| mask.left;
    const top = y +| mask.top;
    const r = (Rect{
        .left = left,
        .top = top,
        .right = left +| @as(i32, @intCast(mask.width)),
        .bottom = top +| @as(i32, @intCast(mask.height)),
    }).intersect(c.clip);
    if (r.isEmpty()) return;
    const len: usize = @intCast(r.right - r.left);
    var row = r.top;
    while (row < r.bottom) : (row += 1) {
        const source = mask.coverage[@as(usize, @intCast(row - top)) * mask.width + @as(usize, @intCast(r.left - left)) ..][0..len];
        const target = c.pixels[@as(usize, @intCast(row)) * c.width + @as(usize, @intCast(r.left)) ..][0..len];
        for (source, target) |coverage, *p| {
            if (coverage == 0) continue;
            p.* = blend(p.*, color, @as(u32, coverage) * color.a / 255);
        }
    }
}

/// Draws text with its baseline starting at (x, y), in device pixels.
pub fn drawText(c: *Canvas, lib: *Library, style: Library.TextStyle, x: f32, y: f32, text: []const u8, color: Color) std.mem.Allocator.Error!void {
    const baseline = snap(y);
    var it: Library.GlyphIterator = .{ .lib = lib, .style = style, .text = text };
    while (try it.next()) |glyph| {
        const steps = @round(std.math.clamp(x + glyph.x, -1e6, 1e6) * Library.subpixel_steps);
        const whole = @floor(steps / Library.subpixel_steps);
        if (whole > @as(f32, @floatFromInt(c.clip.right))) return;
        const subpixel: u8 = @intFromFloat(steps - whole * Library.subpixel_steps);
        c.drawMask(try lib.mask(glyph.face, glyph.index, style.size, subpixel), @intFromFloat(whole), baseline, color);
    }
}

/// Encodes the surface as a PNG.
pub fn writePng(c: *const Canvas, gpa: std.mem.Allocator, w: *std.Io.Writer) !void {
    const flate = std.compress.flate;
    var idat: std.Io.Writer.Allocating = try .initCapacity(gpa, 64 * 1024);
    defer idat.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var compress: flate.Compress = try .init(&idat.writer, window, .zlib, .fastest);
    for (0..c.height) |y| {
        try compress.writer.writeByte(0); // No filter.
        for (c.pixels[y * c.width ..][0..c.width]) |p| {
            try compress.writer.writeAll(&.{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p) });
        }
    }
    try compress.finish();

    try w.writeAll("\x89PNG\r\n\x1a\n");
    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], c.width, .big);
    std.mem.writeInt(u32, header[4..8], c.height, .big);
    header[8..13].* = .{ 8, 2, 0, 0, 0 }; // 8-bit RGB
    try pngChunk(w, "IHDR", &header);
    try pngChunk(w, "IDAT", idat.written());
    try pngChunk(w, "IEND", "");
}

fn pngChunk(w: *std.Io.Writer, tag: *const [4]u8, data: []const u8) !void {
    var crc: std.hash.Crc32 = .init();
    crc.update(tag);
    crc.update(data);
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(tag);
    try w.writeAll(data);
    try w.writeInt(u32, crc.final(), .big);
}

test "fill clips and blends" {
    var pixels: [16]u32 = @splat(0xFFFFFFFF);
    var c: Canvas = .init(&pixels, 4, 4);
    c.fill(.{ .left = -5, .top = 3, .right = 2, .bottom = 99 }, .black);
    try std.testing.expectEqual(0xFF000000, pixels[12]);
    try std.testing.expectEqual(0xFFFFFFFF, pixels[14]);
    try std.testing.expectEqual(0xFFFFFFFF, pixels[8]);
    c.fill(.{ .left = 0, .top = 0, .right = 1, .bottom = 1 }, .{ .r = 255, .g = 0, .b = 0, .a = 51 });
    try std.testing.expectEqual(0xFFFFCCCC, pixels[0]);
}
