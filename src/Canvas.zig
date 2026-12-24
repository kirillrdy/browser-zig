//! A software drawing surface of XRGB8888 pixels.

const std = @import("std");
const Color = @import("css/color.zig").Color;
const Library = @import("font/Library.zig");
const contrast = @import("font/contrast.zig");
const Bitmap = @import("image/png.zig").Bitmap;
const Mask = @import("Rasterizer.zig").Mask;

const Canvas = @This();

pixels: []u32,
width: u32,
height: u32,
clip: Rect,
/// Set while drawing a page.
tiles: ?Tiles = null,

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

    pub fn moved(r: Rect, x: i32, y: i32) Rect {
        return .{ .left = r.left +| x, .top = r.top +| y, .right = r.right +| x, .bottom = r.bottom +| y };
    }
};

/// Chromium draws pages in overlapping tiles and cuts shapes at their borders,
/// which changes some pixels next to the borders and along the shapes.
pub const Tiles = struct {
    /// Where the page starts on the canvas.
    top: i32,
    width: i32,

    const size = 256;
    const step = size - 2;

    pub const Tile = struct { drawn: Rect, shown: Rect };

    const Iterator = struct {
        tiles: Tiles,
        area: Rect,
        column: i32,
        row: i32,

        pub fn next(it: *Iterator) ?Tile {
            while (true) {
                const tile = it.tiles.at(it.column, it.row);
                if (tile.shown.top >= it.area.bottom) return null;
                if (tile.shown.left >= it.area.right) {
                    it.column = it.tiles.columnOf(it.area.left);
                    it.row += 1;
                    continue;
                }
                it.column += 1;
                return tile;
            }
        }
    };

    fn at(t: Tiles, column: i32, row: i32) Tile {
        const left = column * step;
        const top = t.top + row * step;
        // The last column takes whatever is left.
        const last = column == t.columnOf(t.width);
        const right = if (last) @max(t.width, left + 1) else left + size;
        return .{
            .drawn = .{ .left = left, .top = top, .right = right, .bottom = top + size },
            .shown = .{
                .left = if (column == 0) -1_000_000 else left + 1,
                .top = if (row == 0) -1_000_000 else top + 1,
                .right = if (last) 1_000_000 else left + size - 1,
                .bottom = top + size - 1,
            },
        };
    }

    fn columnOf(t: Tiles, x: i32) i32 {
        const last = @max(0, @divFloor(t.width - 3, step));
        return std.math.clamp(@divFloor(x - 1, step), 0, last);
    }

    fn rowOf(t: Tiles, y: i32) i32 {
        return @max(0, @divFloor(y -| t.top -| 1, step));
    }

    /// The tile that contains all of `r`, if there is one.
    pub fn around(t: Tiles, r: Rect) ?Tile {
        const tile = t.at(t.columnOf(r.left), t.rowOf(r.top));
        return if (std.meta.eql(r.intersect(tile.drawn), r) and std.meta.eql(r.intersect(tile.shown), r)) tile else null;
    }

    pub fn iterate(t: Tiles, area: Rect) Iterator {
        return .{ .tiles = t, .area = area, .column = t.columnOf(area.left), .row = t.rowOf(area.top) };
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
    const source = pack(color);
    for (@intCast(r.top)..@intCast(r.bottom)) |y| {
        const row = c.pixels[y * c.width ..][left..right];
        if (color.a == 255) @memset(row, source) else for (row) |*p| p.* = blend(p.*, source, 255);
    }
}

/// The premultiplied form of a color, as 0xAARRGGBB.
fn pack(color: Color) u32 {
    var out: u32 = @as(u32, color.a) << 24;
    inline for (.{ color.r, color.g, color.b }, .{ 16, 8, 0 }) |v, shift| {
        out |= (@as(u32, v) * color.a + 127) / 255 << shift;
    }
    return out;
}

/// Composites a premultiplied color over an opaque pixel, with the same
/// approximation to division by 255 that Skia uses.
fn blend(under: u32, color: u32, coverage: u8) u32 {
    const source = scale(color, @as(u32, coverage) + 1);
    return source + scale(under, 256 - (source >> 24));
}

/// The same with a single rounding step, for opaque colors.
fn interpolate(under: u32, color: u32, coverage: u8) u32 {
    const a = @as(u32, coverage) + (coverage >> 7);
    const b = 256 - a;
    const rb = ((color & 0x00FF00FF) * a + (under & 0x00FF00FF) * b) >> 8 & 0x00FF00FF;
    const ag = ((color >> 8 & 0x00FF00FF) * a + (under >> 8 & 0x00FF00FF) * b) & 0xFF00FF00;
    return rb | ag;
}

/// Multiplies all four channels by `factor` / 256.
fn scale(pixel: u32, factor: u32) u32 {
    const rb = (pixel & 0x00FF00FF) * factor >> 8 & 0x00FF00FF;
    const ag = (pixel >> 8 & 0x00FF00FF) * factor & 0xFF00FF00;
    return rb | ag;
}

pub fn drawMask(c: *Canvas, mask: Mask, x: i32, y: i32, color: Color, table: ?*const [256]u8) void {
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
    const packed_color = pack(color);
    const interpolated = mask.paired.len > 0 and color.a == 255 and packed_color != 0xFF000000;
    var row = r.top;
    while (row < r.bottom) : (row += 1) {
        const start = @as(usize, @intCast(row - top)) * mask.width + @as(usize, @intCast(r.left - left));
        const source = mask.coverage[start..][0..len];
        const target = c.pixels[@as(usize, @intCast(row)) * c.width + @as(usize, @intCast(r.left)) ..][0..len];
        for (source, target, start..) |coverage, *p, i| {
            if (coverage == 0) continue;
            if (interpolated and mask.paired[i]) {
                p.* = interpolate(p.*, packed_color, coverage);
                continue;
            }
            p.* = blend(p.*, packed_color, if (table) |t| t[coverage] else coverage);
        }
    }
}

/// Draws a picture over a rectangle of whole device pixels. `levels` are bitmaps
/// that each have half the size of the one before.
///
/// Follows Chromium in scaling down twice: first to the picture's size divided by
/// a power of two, rounded up, and from there to the final size.
pub fn drawPicture(c: *Canvas, gpa: std.mem.Allocator, levels: []const Bitmap, rect: Rect, invert: bool) std.mem.Allocator.Error!void {
    if (rect.isEmpty() or rect.intersect(c.clip).isEmpty()) return;
    const full = levels[0];
    var width = full.width;
    var height = full.height;
    for (1..levels.len) |i| {
        const w = std.math.divCeil(u32, full.width, @as(u32, 1) << @intCast(i)) catch unreachable;
        const h = std.math.divCeil(u32, full.height, @as(u32, 1) << @intCast(i)) catch unreachable;
        if (w < rect.right - rect.left or h < rect.bottom - rect.top) break;
        width = w;
        height = h;
    }
    const pixels = try gpa.alloc(u32, @as(usize, width) * height);
    defer gpa.free(pixels);
    const reduced: Bitmap = .{ .width = width, .height = height, .pixels = pixels };
    reduce(chooseLevel(levels, @floatFromInt(width), @floatFromInt(height)), reduced);
    c.drawBitmap(reduced, .{ @floatFromInt(rect.left), @floatFromInt(rect.top), @floatFromInt(rect.right - rect.left), @floatFromInt(rect.bottom - rect.top) }, invert);
}

/// The level whose size is nearest, leaning towards the larger ones.
fn chooseLevel(levels: []const Bitmap, width: f32, height: f32) Bitmap {
    const x = width / @as(f32, @floatFromInt(levels[0].width));
    const y = height / @as(f32, @floatFromInt(levels[0].height));
    const level = @max(0, -@log2(@sqrt(x * y)) - 0.5);
    return levels[@min(levels.len - 1, @as(usize, @round(level)))];
}

/// Interpolates between neighbouring pixels with precise weights.
fn reduce(from: Bitmap, to: Bitmap) void {
    const columns: Samples = .scale(from.width, to.width);
    const rows: Samples = .scale(from.height, to.height);
    for (0..to.height) |y| {
        const v = rows.at(@intCast(y));
        const upper = from.pixels[v.first * from.width ..][0..from.width];
        const lower = from.pixels[v.second * from.width ..][0..from.width];
        for (to.pixels[y * to.width ..][0..to.width], 0..) |*p, x| {
            const u = columns.at(@intCast(x));
            const top = mix(@floatFromInt(channels(upper[u.first])), @floatFromInt(channels(upper[u.second])), u.fraction);
            const bottom = mix(@floatFromInt(channels(lower[u.first])), @floatFromInt(channels(lower[u.second])), u.fraction);
            const rounded = mix(top, bottom, v.fraction) + @as(Precise, @splat(0.5));
            p.* = @bitCast(@as(@Vector(4, u8), @trunc(rounded)));
        }
    }
}

const Precise = @Vector(4, f32);

fn mix(a: Precise, b: Precise, t: f32) Precise {
    return a + (b - a) * @as(Precise, @splat(t));
}

/// Interpolates between neighbouring pixels with weights in sixteenths, like Skia.
fn drawBitmap(c: *Canvas, bitmap: Bitmap, area: [4]f32, invert: bool) void {
    const x, const y, const width, const height = area;
    const r = (Rect{ .left = snap(x), .top = snap(y), .right = snap(x + width), .bottom = snap(y + height) }).intersect(c.clip);
    if (r.isEmpty()) return;
    const tiles = c.tiles orelse return c.drawBitmapPart(bitmap, area, r, .{ r.left, r.top }, r.left, invert);
    var it = tiles.iterate(r);
    while (it.next()) |tile| {
        const shown = r.intersect(tile.shown);
        if (shown.isEmpty()) continue;
        c.drawBitmapPart(bitmap, area, shown, .{ tile.drawn.left, tile.drawn.top }, @max(snap(x), tile.drawn.left), invert);
    }
}

/// Draws the part inside `r`. Coordinates are rounded relative to `origin`, and
/// rows are computed from `start` on.
fn drawBitmapPart(c: *Canvas, bitmap: Bitmap, area: [4]f32, r: Rect, origin: [2]i32, start: i32, invert: bool) void {
    const x, const y, const width, const height = area;
    const columns: Samples = .init(bitmap.width, x, width, origin[0], start, 127);
    const rows: Samples = .init(bitmap.height, y, height, origin[1], origin[1], 1);
    for (@intCast(r.top)..@intCast(r.bottom)) |py| {
        const v = rows.at(@intCast(py));
        const upper = bitmap.pixels[v.first * bitmap.width ..][0..bitmap.width];
        const lower = bitmap.pixels[v.second * bitmap.width ..][0..bitmap.width];
        for (c.pixels[py * c.width ..][@intCast(r.left)..@intCast(r.right)], @intCast(r.left)..) |*p, px| {
            const u = columns.at(@intCast(px));
            const wx: @Vector(4, u16) = @splat(u.sixteenths());
            const wy: @Vector(4, u16) = @splat(v.sixteenths());
            const all: @Vector(4, u16) = @splat(16);
            const top = channels(upper[u.first]) * (all - wx) + channels(upper[u.second]) * wx;
            const bottom = channels(lower[u.first]) * (all - wx) + channels(lower[u.second]) * wx;
            const sum = (top * (all - wy) + bottom * wy) >> @splat(8);
            const pixel: u32 = @bitCast(@as(@Vector(4, u8), @intCast(sum)));
            p.* = over(p.*, pixel, invert);
        }
    }
}

fn channels(pixel: u32) @Vector(4, u16) {
    return @as(@Vector(4, u8), @bitCast(pixel));
}

/// Maps device pixels in one dimension to pairs of bitmap pixels. Which way the
/// weights round depends on all the details here.
const Samples = struct {
    ratio: f32,
    offset: f32,
    origin: i32,
    /// Positions are computed anew every `run` pixels from `start`, and by adding
    /// up fixed-point steps between.
    start: i32,
    run: i32,
    last: i64,

    const Sample = struct {
        first: usize,
        second: usize,
        fraction: f32,

        fn sixteenths(s: Sample) u16 {
            return @trunc(s.fraction * 16);
        }
    };

    fn init(size: u32, from: f32, length: f32, origin: i32, start: i32, run: i32) Samples {
        const ratio = 1 / (length / @as(f32, @floatFromInt(size)));
        const offset = -(from - @as(f32, @floatFromInt(origin))) * ratio;
        return .{ .ratio = ratio, .offset = offset, .origin = origin, .start = start, .run = run, .last = size - 1 };
    }

    /// Between whole bitmaps.
    fn scale(from: u32, to: u32) Samples {
        const ratio = @as(f32, @floatFromInt(from)) / @as(f32, @floatFromInt(to));
        return .{ .ratio = ratio, .offset = 0, .origin = 0, .start = 0, .run = std.math.maxInt(i32), .last = from - 1 };
    }

    fn fixed(v: f32) i64 {
        return @intFromFloat(@as(f64, v) * (1 << 32));
    }

    fn at(s: Samples, device: i32) Sample {
        const steps = @mod(device - s.start, s.run);
        const base: f32 = @floatFromInt(device - steps - s.origin);
        const position = fixed((base + 0.5) * s.ratio + s.offset) - (1 << 31) + fixed(s.ratio) * steps;
        const whole = position >> 32;
        return .{
            .first = @intCast(std.math.clamp(whole, 0, s.last)),
            .second = @intCast(std.math.clamp(whole + 1, 0, s.last)),
            .fraction = @as(f32, @floatFromInt(position >> 16 & 0xFFFF)) / (1 << 16),
        };
    }
};

/// Composites a premultiplied pixel.
fn over(under: u32, pixel: u32, invert: bool) u32 {
    const alpha = pixel >> 24;
    var out: u32 = 0xFF000000;
    inline for (.{ 16, 8, 0 }) |shift| {
        var v = pixel >> shift & 0xFF;
        if (invert) v = alpha -| v;
        v += (under >> shift & 0xFF) * (256 - alpha) >> 8;
        out |= @as(u32, @min(v, 255)) << shift;
    }
    return out;
}

/// Draws text with its baseline starting at (x, y), in device pixels.
pub fn drawText(c: *Canvas, lib: *Library, style: Library.TextStyle, x: f32, y: f32, text: []const u8, color: Color) std.mem.Allocator.Error!void {
    const baseline = snap(y);
    const table = &lib.contrast_tables[contrast.level(color)];
    var it: Library.GlyphIterator = .{ .lib = lib, .style = style, .text = text };
    while (try it.next()) |glyph| {
        const steps = @floor(std.math.clamp(x + glyph.x, -1e6, 1e6) * Library.subpixel_steps + 0.5);
        const whole = @floor(steps / Library.subpixel_steps);
        if (whole > @as(f32, @floatFromInt(c.clip.right))) return;
        const subpixel: u8 = @intFromFloat(steps - whole * Library.subpixel_steps);
        if (try lib.picture(glyph.face, glyph.index)) |p| {
            // Pictures ignore the text color.
            const factor = style.size / p.ppem;
            const width: f32 = @floatFromInt(p.levels[0].width);
            const height: f32 = @floatFromInt(p.levels[0].height);
            const level = chooseLevel(p.levels, width * factor, height * factor);
            const left = steps / Library.subpixel_steps + p.left * factor;
            const top = @as(f32, @floatFromInt(baseline)) - p.top * factor;
            c.drawBitmap(level, .{ left, top, width * factor, height * factor }, false);
            continue;
        }
        c.drawMask(try lib.mask(glyph.face, glyph.index, style.size, subpixel), @intFromFloat(whole), baseline, color, table);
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
