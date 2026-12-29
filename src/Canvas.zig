const std = @import("std");
const Color = @import("css/color.zig").Color;
const Library = @import("font/Library.zig");
const contrast = @import("font/contrast.zig");
const Bitmap = @import("image/png.zig").Bitmap;
const Mask = @import("Rasterizer.zig").Mask;
const Transform = @import("Path.zig").Transform;

const Canvas = @This();

pixels: []u32,
width: u32,
height: u32,
clip: Rect,
tiles: ?Tiles = null,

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

    pub const empty: Rect = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };

    pub fn unite(a: Rect, b: Rect) Rect {
        if (a.isEmpty()) return b;
        if (b.isEmpty()) return a;
        return .{
            .left = @min(a.left, b.left),
            .top = @min(a.top, b.top),
            .right = @max(a.right, b.right),
            .bottom = @max(a.bottom, b.bottom),
        };
    }

    pub fn isEmpty(r: Rect) bool {
        return r.left >= r.right or r.top >= r.bottom;
    }

    pub fn moved(r: Rect, x: i32, y: i32) Rect {
        return .{ .left = r.left +| x, .top = r.top +| y, .right = r.right +| x, .bottom = r.bottom +| y };
    }
};

pub const Tiles = struct {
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

pub fn snap(v: f32) i32 {
    return @intFromFloat(std.math.clamp(@round(v), -1e9, 1e9));
}

pub fn fill(c: *Canvas, rect: Rect, color: Color) void {
    const r = rect.intersect(c.clip);
    if (r.isEmpty() or color.a == 0) return;
    const left: usize = @intCast(r.left);
    const right: usize = @intCast(r.right);
    const source = pack(color);
    if (color.a == 255) {
        const v8: @Vector(8, u32) = @splat(source);
        for (@intCast(r.top)..@intCast(r.bottom)) |y| {
            const row = c.pixels[y * c.width ..][left..right];
            var i: usize = 0;
            while (i + 8 <= row.len) : (i += 8) {
                @as(*align(1) @Vector(8, u32), @ptrCast(&row[i])).* = v8;
            }
            for (row[i..]) |*p| p.* = source;
        }
        return;
    }
    const factor: u32 = 256 - (source >> 24);
    const src_v: @Vector(4, u32) = @splat(source);
    const fac_v: @Vector(4, u32) = @splat(factor);
    const mask_rb: @Vector(4, u32) = @splat(0x00FF00FF);
    const mask_ag: @Vector(4, u32) = @splat(0xFF00FF00);
    for (@intCast(r.top)..@intCast(r.bottom)) |y| {
        const row = c.pixels[y * c.width ..][left..right];
        var i: usize = 0;
        while (i + 4 <= row.len) : (i += 4) {
            const ptr: *align(1) @Vector(4, u32) = @ptrCast(&row[i]);
            const under = ptr.*;
            const rb = ((under & mask_rb) * fac_v >> @splat(8)) & mask_rb;
            const ag = (((under >> @splat(8)) & mask_rb) * fac_v) & mask_ag;
            ptr.* = src_v + (rb | ag);
        }
        for (row[i..]) |*p| p.* = source + scale(p.*, factor);
    }
}

pub fn pack(color: Color) u32 {
    var out: u32 = @as(u32, color.a) << 24;
    inline for (.{ color.r, color.g, color.b }, .{ 16, 8, 0 }) |v, shift| {
        out |= (@as(u32, v) * color.a + 127) / 255 << shift;
    }
    return out;
}

pub fn put(c: *Canvas, x: i32, y: i32, pixel: u32, coverage: u8) void {
    const p = &c.pixels[@as(usize, @intCast(y)) * c.width + @as(usize, @intCast(x))];
    p.* = blend(p.*, pixel, coverage);
}

pub const Kept = struct {
    area: Rect,
    pixels: []const u32,

    pub fn restore(k: Kept, c: *Canvas, mask: Mask, inside: bool) void {
        if (k.pixels.len == 0) return;
        var i: usize = 0;
        for (@intCast(k.area.top)..@intCast(k.area.bottom)) |y| {
            for (c.pixels[y * c.width ..][@intCast(k.area.left)..@intCast(k.area.right)], @intCast(k.area.left)..) |*p, x| {
                const under = k.pixels[i];
                i += 1;
                if (p.* == under) continue;
                const covered_by = mask.at(@intCast(x), @intCast(y));
                const share: u32 = if (inside) covered_by else 255 - covered_by;
                p.* = scale(p.*, share + 1) + scale(under, 256 - (255 * (share + 1) >> 8));
            }
        }
    }
};

pub fn keep(c: *const Canvas, gpa: std.mem.Allocator, rect: Rect) std.mem.Allocator.Error!Kept {
    const r = rect.intersect(c.clip);
    if (r.isEmpty()) return .{ .area = .empty, .pixels = &.{} };
    const width: usize = @intCast(r.right - r.left);
    const pixels = try gpa.alloc(u32, width * @as(usize, @intCast(r.bottom - r.top)));
    for (@intCast(r.top)..@intCast(r.bottom), 0..) |y, row| {
        @memcpy(pixels[row * width ..][0..width], c.pixels[y * c.width ..][@intCast(r.left)..@intCast(r.right)]);
    }
    return .{ .area = r, .pixels = pixels };
}

fn blend(under: u32, color: u32, coverage: u8) u32 {
    const source = scale(color, @as(u32, coverage) + 1);
    return source + scale(under, 256 - (source >> 24));
}

fn interpolate(under: u32, color: u32, coverage: u8) u32 {
    const a = @as(u32, coverage) + (coverage >> 7);
    const b = 256 - a;
    const rb = ((color & 0x00FF00FF) * a + (under & 0x00FF00FF) * b) >> 8 & 0x00FF00FF;
    const ag = ((color >> 8 & 0x00FF00FF) * a + (under >> 8 & 0x00FF00FF) * b) & 0xFF00FF00;
    return rb | ag;
}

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
    const src_col: usize = @intCast(r.left - left);
    const dst_col: usize = @intCast(r.left);
    if (!interpolated and table == null and color.a == 255) {
        const v8: @Vector(8, u32) = @splat(packed_color);
        const mask_rb: @Vector(4, u32) = @splat(0x00FF00FF);
        const mask_ag: @Vector(4, u32) = @splat(0xFF00FF00);
        const src_rb_base: @Vector(4, u32) = @splat(packed_color & 0x00FF00FF);
        const src_ag_base: @Vector(4, u32) = @splat((packed_color >> 8) & 0x00FF00FF);
        const one4: @Vector(4, u32) = @splat(1);
        const c256: @Vector(4, u32) = @splat(256);
        const zero4: @Vector(4, u32) = @splat(0);
        const c255: @Vector(4, u32) = @splat(255);
        const full4: @Vector(4, u32) = @splat(packed_color);
        var row = r.top;
        while (row < r.bottom) : (row += 1) {
            const start = @as(usize, @intCast(row - top)) * mask.width + src_col;
            const source = mask.coverage[start..][0..len];
            const target = c.pixels[@as(usize, @intCast(row)) * c.width + dst_col ..][0..len];
            var i: usize = 0;
            while (i + 16 <= len) : (i += 16) {
                const v: @Vector(16, u8) = source[i..][0..16].*;
                if (@reduce(.Or, v) == 0) continue;
                if (@reduce(.And, v) == 255) {
                    @as(*align(1) @Vector(8, u32), @ptrCast(&target[i])).* = v8;
                    @as(*align(1) @Vector(8, u32), @ptrCast(&target[i + 8])).* = v8;
                    continue;
                }
                inline for (0..4) |chunk| {
                    const off = i + chunk * 4;
                    const cv8: @Vector(4, u8) = source[off..][0..4].*;
                    if (@reduce(.Or, cv8) != 0) {
                        const cov: @Vector(4, u32) = cv8;
                        const dst_ptr: *align(1) @Vector(4, u32) = @ptrCast(&target[off]);
                        if (@reduce(.And, cv8) == 255) {
                            dst_ptr.* = full4;
                        } else {
                            const cov1 = cov + one4;
                            const s_rb = ((src_rb_base * cov1) >> @splat(8)) & mask_rb;
                            const s_ag = (src_ag_base * cov1) & mask_ag;
                            const scaled_src = s_rb | s_ag;
                            const fac = c256 - (scaled_src >> @splat(24));
                            const under = dst_ptr.*;
                            const d_rb = ((under & mask_rb) * fac >> @splat(8)) & mask_rb;
                            const d_ag = (((under >> @splat(8)) & mask_rb) * fac) & mask_ag;
                            const blended = @select(u32, cov == c255, full4, scaled_src + (d_rb | d_ag));
                            dst_ptr.* = @select(u32, cov != zero4, blended, under);
                        }
                    }
                }
            }
            for (source[i..], target[i..]) |cov, *p| {
                if (cov == 0) continue;
                p.* = if (cov == 255) packed_color else blend(p.*, packed_color, cov);
            }
        }
        return;
    }
    if (!interpolated and table != null) {
        const tbl = table.?;
        const opaque_full = color.a == 255 and tbl[255] == 255;
        const mask_rb: @Vector(4, u32) = @splat(0x00FF00FF);
        const mask_ag: @Vector(4, u32) = @splat(0xFF00FF00);
        const src_rb_base: @Vector(4, u32) = @splat(packed_color & 0x00FF00FF);
        const src_ag_base: @Vector(4, u32) = @splat((packed_color >> 8) & 0x00FF00FF);
        const one4: @Vector(4, u32) = @splat(1);
        const c256: @Vector(4, u32) = @splat(256);
        const zero4: @Vector(4, u32) = @splat(0);
        var row = r.top;
        while (row < r.bottom) : (row += 1) {
            const start = @as(usize, @intCast(row - top)) * mask.width + src_col;
            const source = mask.coverage[start..][0..len];
            const target = c.pixels[@as(usize, @intCast(row)) * c.width + dst_col ..][0..len];
            var i: usize = 0;
            while (i + 4 <= len) : (i += 4) {
                const cv8: @Vector(4, u8) = source[i..][0..4].*;
                if (@reduce(.Or, cv8) == 0) continue;
                const mapped: @Vector(4, u32) = .{ tbl[source[i]], tbl[source[i + 1]], tbl[source[i + 2]], tbl[source[i + 3]] };
                const cov1 = mapped + one4;
                const s_rb = ((src_rb_base * cov1) >> @splat(8)) & mask_rb;
                const s_ag = (src_ag_base * cov1) & mask_ag;
                const scaled_src = s_rb | s_ag;
                const fac = c256 - (scaled_src >> @splat(24));
                const dst_ptr: *align(1) @Vector(4, u32) = @ptrCast(&target[i]);
                const under = dst_ptr.*;
                const d_rb = ((under & mask_rb) * fac >> @splat(8)) & mask_rb;
                const d_ag = (((under >> @splat(8)) & mask_rb) * fac) & mask_ag;
                const raw_nz: @Vector(4, u32) = cv8;
                dst_ptr.* = @select(u32, raw_nz != zero4, scaled_src + (d_rb | d_ag), under);
            }
            for (source[i..], target[i..]) |cov, *p| {
                if (cov == 0) continue;
                if (opaque_full and cov == 255) {
                    p.* = packed_color;
                } else {
                    p.* = blend(p.*, packed_color, tbl[cov]);
                }
            }
        }
        return;
    }
    if (!interpolated and table == null) {
        const factor: u32 = 256 - (packed_color >> 24);
        const src_v: @Vector(4, u32) = @splat(packed_color);
        const fac_v: @Vector(4, u32) = @splat(factor);
        const mask_rb: @Vector(4, u32) = @splat(0x00FF00FF);
        const mask_ag: @Vector(4, u32) = @splat(0xFF00FF00);
        var row = r.top;
        while (row < r.bottom) : (row += 1) {
            const start = @as(usize, @intCast(row - top)) * mask.width + src_col;
            const source = mask.coverage[start..][0..len];
            const target = c.pixels[@as(usize, @intCast(row)) * c.width + dst_col ..][0..len];
            var i: usize = 0;
            while (i + 16 <= len) : (i += 16) {
                const v: @Vector(16, u8) = source[i..][0..16].*;
                if (@reduce(.Or, v) == 0) continue;
                if (@reduce(.And, v) == 255) {
                    inline for (0..4) |chunk| {
                        const under: @Vector(4, u32) = target[i + chunk * 4 ..][0..4].*;
                        const rb = ((under & mask_rb) * fac_v >> @splat(8)) & mask_rb;
                        const ag = (((under >> @splat(8)) & mask_rb) * fac_v) & mask_ag;
                        target[i + chunk * 4 ..][0..4].* = src_v + (rb | ag);
                    }
                    continue;
                }
                for (source[i..][0..16], target[i..][0..16]) |cov, *p| {
                    if (cov == 0) continue;
                    p.* = if (cov == 255) packed_color + scale(p.*, factor) else blend(p.*, packed_color, cov);
                }
            }
            for (source[i..], target[i..]) |cov, *p| {
                if (cov == 0) continue;
                p.* = if (cov == 255) packed_color + scale(p.*, factor) else blend(p.*, packed_color, cov);
            }
        }
        return;
    }
    var row = r.top;
    while (row < r.bottom) : (row += 1) {
        const start = @as(usize, @intCast(row - top)) * mask.width + src_col;
        const source = mask.coverage[start..][0..len];
        const target = c.pixels[@as(usize, @intCast(row)) * c.width + dst_col ..][0..len];
        const paired = mask.paired[start..][0..len];
        for (source, target, paired) |coverage, *p, is_paired| {
            if (coverage == 0) continue;
            if (coverage == 255 and table == null) {
                p.* = packed_color;
                continue;
            }
            if (is_paired) {
                p.* = interpolate(p.*, packed_color, coverage);
                continue;
            }
            p.* = blend(p.*, packed_color, if (table) |t| t[coverage] else coverage);
        }
    }
}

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
    const area: [4]f32 = .{ @floatFromInt(rect.left), @floatFromInt(rect.top), @floatFromInt(rect.right - rect.left), @floatFromInt(rect.bottom - rect.top) };
    const level = chooseLevel(levels, @floatFromInt(width), @floatFromInt(height));
    if (level.width == width and level.height == height) return c.drawBitmap(level, area, invert);
    const pixels = try gpa.alloc(u32, @as(usize, width) * height);
    defer gpa.free(pixels);
    const reduced: Bitmap = .{ .width = width, .height = height, .pixels = pixels };
    reduce(level, reduced);
    c.drawBitmap(reduced, area, invert);
}

fn chooseLevel(levels: []const Bitmap, width: f32, height: f32) Bitmap {
    const x = width / @as(f32, @floatFromInt(levels[0].width));
    const y = height / @as(f32, @floatFromInt(levels[0].height));
    const level = @max(0, -@log2(@sqrt(x * y)) - 0.5);
    return levels[@min(levels.len - 1, @as(usize, @round(level)))];
}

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

fn drawBitmapPart(c: *Canvas, bitmap: Bitmap, area: [4]f32, r: Rect, origin: [2]i32, start: i32, invert: bool) void {
    const x, const y, const width, const height = area;
    if (width == @as(f32, @floatFromInt(bitmap.width)) and height == @as(f32, @floatFromInt(bitmap.height)) and x == @floor(x) and y == @floor(y)) {
        const ix: i32 = @intFromFloat(x);
        const iy: i32 = @intFromFloat(y);
        if (r.left >= ix and r.right <= ix + @as(i32, @intCast(bitmap.width)) and r.top >= iy and r.bottom <= iy + @as(i32, @intCast(bitmap.height))) {
            const len: usize = @intCast(r.right - r.left);
            const sx0: usize = @intCast(r.left - ix);
            for (@intCast(r.top)..@intCast(r.bottom)) |py| {
                const sy: usize = @intCast(@as(i32, @intCast(py)) - iy);
                const src = bitmap.pixels[sy * bitmap.width + sx0 ..][0..len];
                const dst = c.pixels[py * c.width + @as(usize, @intCast(r.left)) ..][0..len];
                if (!invert) {
                    var i: usize = 0;
                    const alpha_mask: @Vector(4, u32) = @splat(0xFF000000);
                    while (i + 4 <= len) : (i += 4) {
                        const sv = @as(*align(1) const @Vector(4, u32), @ptrCast(&src[i])).*;
                        if (@reduce(.And, sv & alpha_mask) == 0xFF000000) {
                            @as(*align(1) @Vector(4, u32), @ptrCast(&dst[i])).* = sv;
                            continue;
                        }
                        if (@reduce(.Or, sv) == 0) continue;
                        for (dst[i..][0..4], src[i..][0..4]) |*p, pixel| {
                            if (pixel >> 24 == 255) p.* = pixel else if (pixel != 0) p.* = over(p.*, pixel, false);
                        }
                    }
                    for (dst[i..], src[i..]) |*p, pixel| {
                        if (pixel >> 24 == 255) p.* = pixel else if (pixel != 0) p.* = over(p.*, pixel, false);
                    }
                } else {
                    for (dst, src) |*p, pixel| if (pixel != 0) {
                        p.* = over(p.*, pixel, true);
                    };
                }
            }
            return;
        }
    }
    const columns: Samples = .init(bitmap.width, x, width, origin[0], start, 127);
    const rows: Samples = .init(bitmap.height, y, height, origin[1], origin[1], 1);
    const Column = struct { first: u32, second: u32, weight: u16 };
    var buffer: [512]Column = undefined;
    var left = r.left;
    while (left < r.right) : (left += buffer.len) {
        const across = buffer[0..@intCast(@min(r.right - left, buffer.len))];
        for (across, 0..) |*column, i| {
            const u = columns.at(left + @as(i32, @intCast(i)));
            column.* = .{ .first = @intCast(u.first), .second = @intCast(u.second), .weight = u.sixteenths() };
        }
        for (@intCast(r.top)..@intCast(r.bottom)) |py| {
            const v = rows.at(@intCast(py));
            const upper = bitmap.pixels[v.first * bitmap.width ..][0..bitmap.width];
            const lower = bitmap.pixels[v.second * bitmap.width ..][0..bitmap.width];
            const wy_s = v.sixteenths();
            const wy: @Vector(4, u16) = @splat(wy_s);
            const all: @Vector(4, u16) = @splat(16);
            const wy_inv = all - wy;
            const dst_row = c.pixels[py * c.width + @as(usize, @intCast(left)) ..][0..across.len];
            if (!invert and wy_s == 0) {
                for (dst_row, across) |*p, u| {
                    const wx: @Vector(4, u16) = @splat(u.weight);
                    const sum = (channels(upper[u.first]) * (all - wx) + channels(upper[u.second]) * wx) >> @splat(4);
                    const pixel: u32 = @bitCast(@as(@Vector(4, u8), @intCast(sum)));
                    if (pixel >> 24 == 255) p.* = pixel else if (pixel != 0) p.* = over(p.*, pixel, false);
                }
            } else if (!invert) {
                for (dst_row, across) |*p, u| {
                    const wx: @Vector(4, u16) = @splat(u.weight);
                    const top = channels(upper[u.first]) * (all - wx) + channels(upper[u.second]) * wx;
                    const bottom = channels(lower[u.first]) * (all - wx) + channels(lower[u.second]) * wx;
                    const sum = (top * wy_inv + bottom * wy) >> @splat(8);
                    const pixel: u32 = @bitCast(@as(@Vector(4, u8), @intCast(sum)));
                    if (pixel >> 24 == 255) p.* = pixel else if (pixel != 0) p.* = over(p.*, pixel, false);
                }
            } else {
                for (dst_row, across) |*p, u| {
                    const wx: @Vector(4, u16) = @splat(u.weight);
                    const top = channels(upper[u.first]) * (all - wx) + channels(upper[u.second]) * wx;
                    const bottom = channels(lower[u.first]) * (all - wx) + channels(lower[u.second]) * wx;
                    const sum = (top * wy_inv + bottom * wy) >> @splat(8);
                    const pixel: u32 = @bitCast(@as(@Vector(4, u8), @intCast(sum)));
                    if (pixel != 0) p.* = over(p.*, pixel, true);
                }
            }
        }
    }
}

fn channels(pixel: u32) @Vector(4, u16) {
    return @as(@Vector(4, u8), @bitCast(pixel));
}

const Samples = struct {
    ratio: f32,
    offset: f32,
    origin: i32,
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

fn over(under: u32, pixel: u32, invert: bool) u32 {
    const alpha = pixel >> 24;
    const behind = under >> 24;
    var out: u32 = if (behind == 255) 0xFF000000 else @as(u32, @min(255, alpha + (behind * (256 - alpha) >> 8))) << 24;
    inline for (.{ 16, 8, 0 }) |shift| {
        var v = pixel >> shift & 0xFF;
        if (invert) v = alpha -| v;
        v += (under >> shift & 0xFF) * (256 - alpha) >> 8;
        out |= @as(u32, @min(v, 255)) << shift;
    }
    return out;
}

pub fn drawLayer(c: *Canvas, layer: Bitmap, area: [4]f32, alpha: f32) void {
    const x, const y, const width, const height = area;
    if (width <= 0 or height <= 0 or layer.width == 0 or layer.height == 0) return;
    const coverage: u8 = @intFromFloat(@round(std.math.clamp(alpha, 0, 1) * 255));
    const r = (Rect{ .left = snap(x), .top = snap(y), .right = snap(x + width), .bottom = snap(y + height) }).intersect(c.clip);
    if (r.isEmpty()) return;
    const same = snap(width) == layer.width and snap(height) == layer.height;
    const columns: Samples = .init(layer.width, x, width, 0, 0, 1);
    const rows: Samples = .init(layer.height, y, height, 0, 0, 1);
    for (@intCast(r.top)..@intCast(r.bottom)) |py| {
        const target = c.pixels[py * c.width ..][@intCast(r.left)..@intCast(r.right)];
        if (same) {
            const row: usize = @intCast(@as(i32, @intCast(py)) - snap(y));
            const start: usize = @intCast(r.left - snap(x));
            const src = layer.pixels[row * layer.width + start ..][0..target.len];
            const cov1: @Vector(4, u32) = @splat(@as(u32, coverage) + 1);
            const mask_rb: @Vector(4, u32) = @splat(0x00FF00FF);
            const mask_ag: @Vector(4, u32) = @splat(0xFF00FF00);
            const c256: @Vector(4, u32) = @splat(256);
            const zero4: @Vector(4, u32) = @splat(0);
            var i: usize = 0;
            while (i + 4 <= target.len) : (i += 4) {
                const sv = @as(*align(1) const @Vector(4, u32), @ptrCast(&src[i])).*;
                const sa = sv >> @splat(24);
                if (@reduce(.Or, sa) == 0) continue;
                const s_rb = ((sv & mask_rb) * cov1 >> @splat(8)) & mask_rb;
                const s_ag = (((sv >> @splat(8)) & mask_rb) * cov1) & mask_ag;
                const scaled_src = s_rb | s_ag;
                const fac = c256 - (scaled_src >> @splat(24));
                const dst_ptr: *align(1) @Vector(4, u32) = @ptrCast(&target[i]);
                const under = dst_ptr.*;
                const d_rb = ((under & mask_rb) * fac >> @splat(8)) & mask_rb;
                const d_ag = (((under >> @splat(8)) & mask_rb) * fac) & mask_ag;
                dst_ptr.* = @select(u32, sa != zero4, scaled_src + (d_rb | d_ag), under);
            }
            for (target[i..], src[i..]) |*p, source| if (source >> 24 != 0) {
                p.* = blend(p.*, source, coverage);
            };
            continue;
        }
        const v = rows.at(@intCast(py));
        for (target, @intCast(r.left)..) |*p, px| {
            const u = columns.at(@intCast(px));
            p.* = blend(p.*, sample(layer, u, v), coverage);
        }
    }
}

fn sample(layer: Bitmap, u: Samples.Sample, v: Samples.Sample) u32 {
    const upper = layer.pixels[v.first * layer.width ..];
    const lower = layer.pixels[v.second * layer.width ..];
    const top = mix(@floatFromInt(channels(upper[u.first])), @floatFromInt(channels(upper[u.second])), u.fraction);
    const bottom = mix(@floatFromInt(channels(lower[u.first])), @floatFromInt(channels(lower[u.second])), u.fraction);
    return @bitCast(@as(@Vector(4, u8), @trunc(mix(top, bottom, v.fraction) + @as(Precise, @splat(0.5)))));
}

pub fn drawTransformed(c: *Canvas, layer: Bitmap, inverse: Transform, bounds: Rect, alpha: f32) void {
    const coverage: u8 = @intFromFloat(@round(std.math.clamp(alpha, 0, 1) * 255));
    const r = bounds.intersect(c.clip);
    if (r.isEmpty()) return;
    const width: i64 = layer.width;
    const height: i64 = layer.height;
    for (@intCast(r.top)..@intCast(r.bottom)) |py| {
        for (c.pixels[py * c.width ..][@intCast(r.left)..@intCast(r.right)], @intCast(r.left)..) |*p, px| {
            const at = inverse.apply(.{ @as(f32, @floatFromInt(px)) + 0.5, @as(f32, @floatFromInt(py)) + 0.5 });
            const sx = at[0] - 0.5;
            const sy = at[1] - 0.5;
            if (!(sx > -1 and sy > -1 and sx < @as(f32, @floatFromInt(width)) and sy < @as(f32, @floatFromInt(height)))) continue;
            const x0: i64 = @intFromFloat(@floor(sx));
            const y0: i64 = @intFromFloat(@floor(sy));
            const get = struct {
                fn get(l: Bitmap, x: i64, y: i64) Precise {
                    if (x < 0 or y < 0 or x >= l.width or y >= l.height) return @splat(0);
                    return @floatFromInt(channels(l.pixels[@as(usize, @intCast(y)) * l.width + @as(usize, @intCast(x))]));
                }
            }.get;
            const fx = sx - @floor(sx);
            const top = mix(get(layer, x0, y0), get(layer, x0 + 1, y0), fx);
            const bottom = mix(get(layer, x0, y0 + 1), get(layer, x0 + 1, y0 + 1), fx);
            const pixel: u32 = @bitCast(@as(@Vector(4, u8), @trunc(mix(top, bottom, sy - @floor(sy)) + @as(Precise, @splat(0.5)))));
            if (pixel >> 24 != 0) p.* = blend(p.*, pixel, coverage);
        }
    }
}

pub fn roundShadow(c: *Canvas, area: [4]f32, hole: Rect, radius: f32, deviation: f32, color: Color) void {
    const reach = deviation * 3;
    const r = (Rect{ .left = snap(area[0] - reach), .top = snap(area[1] - reach), .right = snap(area[2] + reach), .bottom = snap(area[3] + reach) }).intersect(c.clip);
    if (r.isEmpty()) return;
    const source = pack(color);
    const inv_dev = 1.0 / deviation;
    const near = radius + reach;
    const step = @max(1, @floor(deviation / 4));
    const steps: i32 = @intFromFloat(@ceil(reach / step));
    var weights: [64]f32 = undefined;
    var total: f32 = 0;
    const count: usize = @intCast(2 * steps + 1);
    std.debug.assert(count <= weights.len);
    for (weights[0..count], 0..) |*w, i| {
        const away = (@as(f32, @floatFromInt(i)) - @as(f32, @floatFromInt(steps))) * step;
        w.* = @exp(-away * away / (2 * deviation * deviation));
        total += w.*;
    }
    const inv_total = 1.0 / total;
    var across: [2048]f32 = undefined;
    const known = across[0..@intCast(@min(across.len, r.right - r.left))];
    for (known, 0..) |*v, i| v.* = coveredInv(@as(f32, @floatFromInt(r.left + @as(i32, @intCast(i)))) + 0.5, area[0], area[2], inv_dev);
    const left_mid = area[0] + near;
    const right_mid = area[2] - near;
    const radius_sq = radius * radius;
    const has_hole = !hole.isEmpty();
    var row_w: [64]f32 = undefined;
    var row_l: [64]f32 = undefined;
    var row_r: [64]f32 = undefined;
    for (@intCast(r.top)..@intCast(r.bottom)) |py| {
        const iy: i32 = @intCast(py);
        const y = @as(f32, @floatFromInt(py)) + 0.5;
        const is_end = y < area[1] + near or y > area[3] - near;
        const down = coveredInv(y, area[1], area[3], inv_dev);
        const row = c.pixels[py * c.width ..][@intCast(r.left)..@intCast(r.right)];
        const cut: [2]usize = if (has_hole and iy >= hole.top and iy < hole.bottom and hole.left < r.right and hole.right > r.left)
            .{ @intCast(@max(hole.left, r.left) - r.left), @intCast(@min(hole.right, r.right) - r.left) }
        else
            .{ row.len, row.len };
        if (!is_end) {
            const down255 = down * 255;
            if (down255 < 0.5) continue;
            for ([2][2]usize{ .{ 0, cut[0] }, .{ cut[1], row.len } }) |seg| {
                const a0 = seg[0];
                const b0 = seg[1];
                if (a0 >= b0) continue;
                const k_end = @min(b0, known.len);
                if (a0 < k_end) blendShadowSpan(row[a0..k_end], known[a0..k_end], source, down255);
                const tail_start = @max(a0, k_end);
                if (tail_start < b0) for (tail_start..b0) |col| {
                    const v = down255 * coveredInv(@as(f32, @floatFromInt(r.left + @as(i32, @intCast(col)))) + 0.5, area[0], area[2], inv_dev);
                    if (v >= 0.5) blendShadow(&row[col], source, v);
                };
            }
            continue;
        }
        var active: usize = 0;
        for (weights[0..count], 0..) |weight, i| {
            const away = (@as(f32, @floatFromInt(i)) - @as(f32, @floatFromInt(steps))) * step;
            const at = y + away;
            if (at <= area[1] or at >= area[3]) continue;
            const into = @max(0, @max(area[1] + radius - at, at - area[3] + radius));
            const cut_x = radius - @sqrt(@max(0, radius_sq - into * into));
            row_w[active] = weight * inv_total;
            row_l[active] = area[0] + cut_x;
            row_r[active] = area[2] - cut_x;
            active += 1;
        }
        if (active == 0) continue;
        const down255 = down * 255;
        const mid_l: usize = @intCast(std.math.clamp(@as(i32, @intFromFloat(@ceil(left_mid - 0.5))) - r.left, 0, r.right - r.left));
        const mid_r: usize = @intCast(std.math.clamp(@as(i32, @intFromFloat(@floor(right_mid - 0.5))) - r.left + 1, 0, r.right - r.left));
        const wide_enough = (area[2] - area[0]) >= 2.0 * near + 6.0 * deviation;
        for ([2][2]usize{ .{ 0, cut[0] }, .{ cut[1], row.len } }) |seg| {
            const s0 = seg[0];
            const s1 = seg[1];
            if (s0 >= s1) continue;
            // Left corner: [s0, min(s1, mid_l))
            const l_end = @min(s1, mid_l);
            if (s0 < l_end) for (s0..l_end) |col| {
                const x = @as(f32, @floatFromInt(r.left + @as(i32, @intCast(col)))) + 0.5;
                var sum: f32 = 0;
                if (wide_enough) {
                    for (0..active) |k| sum += row_w[k] * normal((x - row_l[k]) * inv_dev);
                } else {
                    for (0..active) |k| sum += row_w[k] * coveredInv(x, row_l[k], row_r[k], inv_dev);
                }
                const amount = sum * 255;
                if (amount >= 0.5) blendShadow(&row[col], source, amount);
            };
            // Middle band: [max(s0, mid_l), min(s1, mid_r))
            const m_start = @max(s0, mid_l);
            const m_end = @min(s1, mid_r);
            if (m_start < m_end and down255 >= 0.5) {
                const k_end = @min(m_end, known.len);
                if (m_start < k_end) blendShadowSpan(row[m_start..k_end], known[m_start..k_end], source, down255);
                const tail_start = @max(m_start, k_end);
                if (tail_start < m_end) for (tail_start..m_end) |col| {
                    const v = down255 * coveredInv(@as(f32, @floatFromInt(r.left + @as(i32, @intCast(col)))) + 0.5, area[0], area[2], inv_dev);
                    if (v >= 0.5) blendShadow(&row[col], source, v);
                };
            }
            // Right corner: [max(s0, mid_r), s1)
            const r_start = @max(s0, @max(mid_l, mid_r));
            if (r_start < s1) for (r_start..s1) |col| {
                const x = @as(f32, @floatFromInt(r.left + @as(i32, @intCast(col)))) + 0.5;
                var sum: f32 = 0;
                if (wide_enough) {
                    for (0..active) |k| sum += row_w[k] * (1.0 - normal((x - row_r[k]) * inv_dev));
                } else {
                    for (0..active) |k| sum += row_w[k] * coveredInv(x, row_l[k], row_r[k], inv_dev);
                }
                const amount = sum * 255;
                if (amount >= 0.5) blendShadow(&row[col], source, amount);
            };
        }
    }
}

pub fn fillShadow(c: *Canvas, area: [4]f32, hole: Rect, deviation: f32, color: Color) void {
    const reach = deviation * 3;
    const r = (Rect{ .left = snap(area[0] - reach), .top = snap(area[1] - reach), .right = snap(area[2] + reach), .bottom = snap(area[3] + reach) }).intersect(c.clip);
    if (r.isEmpty()) return;
    const source = pack(color);
    const inv_dev = 1.0 / deviation;
    var left = r.left;
    while (left < r.right) {
        var across: [512]f32 = undefined;
        const right = @min(r.right, left + @as(i32, across.len));
        const columns = across[0..@intCast(right - left)];
        for (columns, 0..) |*v, i| v.* = coveredInv(@as(f32, @floatFromInt(left + @as(i32, @intCast(i)))) + 0.5, area[0], area[2], inv_dev);
        for (@intCast(r.top)..@intCast(r.bottom)) |py| {
            const y: i32 = @intCast(py);
            const down = coveredInv(@as(f32, @floatFromInt(y)) + 0.5, area[1], area[3], inv_dev) * 255;
            if (down < 0.5) continue;
            const row = c.pixels[py * c.width ..][@intCast(left)..@intCast(right)];
            const cut: [2]usize = if (y >= hole.top and y < hole.bottom and hole.left < right and hole.right > left)
                .{ @intCast(@max(hole.left, left) - left), @intCast(@min(hole.right, right) - left) }
            else
                .{ row.len, row.len };
            blendShadowSpan(row[0..cut[0]], columns[0..cut[0]], source, down);
            blendShadowSpan(row[cut[1]..], columns[cut[1]..], source, down);
        }
        left = right;
    }
}

fn blendShadowSpan(row: []u32, columns: []const f32, source: u32, down: f32) void {
    const down_v: @Vector(4, f32) = @splat(down);
    const half_v: @Vector(4, f32) = @splat(0.5);
    const mask_rb: @Vector(4, u32) = @splat(0x00FF00FF);
    const mask_ag: @Vector(4, u32) = @splat(0xFF00FF00);
    const src_rb_base: @Vector(4, u32) = @splat(source & 0x00FF00FF);
    const src_ag_base: @Vector(4, u32) = @splat((source >> 8) & 0x00FF00FF);
    const one_v: @Vector(4, u32) = @splat(1);
    const c256_v: @Vector(4, u32) = @splat(256);
    const zero_v: @Vector(4, u32) = @splat(0);
    var i: usize = 0;
    while (i + 4 <= row.len) : (i += 4) {
        const amounts = down_v * columns[i..][0..4].*;
        if (!@reduce(.Or, amounts >= half_v)) continue;
        const cov: @Vector(4, u32) = @intFromFloat(@round(amounts));
        const cov1 = cov + one_v;
        const s_rb = ((src_rb_base * cov1) >> @splat(8)) & mask_rb;
        const s_ag = (src_ag_base * cov1) & mask_ag;
        const scaled_src = s_rb | s_ag;
        const fac = c256_v - (scaled_src >> @splat(24));
        const under = @as(*align(1) const @Vector(4, u32), @ptrCast(&row[i])).*;
        const d_rb = ((under & mask_rb) * fac >> @splat(8)) & mask_rb;
        const d_ag = (((under >> @splat(8)) & mask_rb) * fac) & mask_ag;
        @as(*align(1) @Vector(4, u32), @ptrCast(&row[i])).* = @select(u32, cov != zero_v, scaled_src + (d_rb | d_ag), under);
    }
    for (row[i..], columns[i..]) |*p, v| {
        const amount = down * v;
        if (amount >= 0.5) blendShadow(p, source, amount);
    }
}

fn blendShadow(p: *u32, source: u32, amount: f32) void {
    p.* = blend(p.*, source, @intFromFloat(@round(amount)));
}

fn coveredInv(at: f32, from: f32, to: f32, inv_dev: f32) f32 {
    return std.math.clamp(normal((at - from) * inv_dev) - normal((at - to) * inv_dev), 0, 1);
}

const normal_lut_steps = 512;
const normal_lut_scale: f32 = @as(f32, normal_lut_steps) / 6.0;
const normal_lut: [normal_lut_steps + 2]f32 = blk: {
    @setEvalBranchQuota(20000);
    var lut: [normal_lut_steps + 2]f32 = undefined;
    for (0..normal_lut_steps + 2) |i| {
        const z: f64 = @as(f64, @floatFromInt(i)) * (6.0 / @as(f64, normal_lut_steps));
        const t = 1.0 / (1.0 + 0.2316419 * z);
        const tail = 0.3989423 * @exp(-z * z / 2.0) * t * (0.3193815 + t * (-0.3565638 + t * (1.781478 + t * (-1.821256 + t * 1.330274))));
        lut[i] = @floatCast(tail);
    }
    break :blk lut;
};

inline fn normal(x: f32) f32 {
    const z = @abs(x);
    if (z >= 6.0) return if (x > 0) 1 else 0;
    const f = z * normal_lut_scale;
    const i: usize = @intFromFloat(f);
    const frac = f - @as(f32, @floatFromInt(i));
    const tail = normal_lut[i] + (normal_lut[i + 1] - normal_lut[i]) * frac;
    return if (x > 0) 1 - tail else tail;
}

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
            const factor = style.size / p.ppem;
            const width: f32 = @floatFromInt(p.levels[0].width);
            const height: f32 = @floatFromInt(p.levels[0].height);
            const level = chooseLevel(p.levels, width * factor, height * factor);
            const left = steps / Library.subpixel_steps + p.left * factor;
            const top = @as(f32, @floatFromInt(baseline)) + glyph.y - p.top * factor;
            c.drawBitmap(level, .{ left, top, width * factor, height * factor }, false);
            continue;
        }
        c.drawMask(try lib.mask(glyph.face, glyph.index, style.size, subpixel), @intFromFloat(whole), baseline + snap(glyph.y), color, table);
    }
}

pub fn writePng(c: *const Canvas, gpa: std.mem.Allocator, w: *std.Io.Writer) !void {
    const flate = std.compress.flate;
    var idat: std.Io.Writer.Allocating = try .initCapacity(gpa, 64 * 1024);
    defer idat.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var compress: flate.Compress = try .init(&idat.writer, window, .zlib, .fastest);
    const line = try gpa.alloc(u8, 1 + @as(usize, c.width) * 3);
    defer gpa.free(line);
    line[0] = 0;
    for (0..c.height) |y| {
        for (c.pixels[y * c.width ..][0..c.width], 0..) |p, x| {
            line[1 + x * 3 ..][0..3].* = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p) };
        }
        try compress.writer.writeAll(line);
    }
    try compress.finish();

    try w.writeAll("\x89PNG\r\n\x1a\n");
    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], c.width, .big);
    std.mem.writeInt(u32, header[4..8], c.height, .big);
    header[8..13].* = .{ 8, 2, 0, 0, 0 };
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
