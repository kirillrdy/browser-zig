//! PNG decoder covering every color type, bit depth and interlacing.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Bitmap = struct {
    width: u32,
    height: u32,
    /// Premultiplied, as 0xAARRGGBB.
    pixels: []u32,

    /// The bitmap, followed by versions each half the size of the one before,
    /// down to a single pixel.
    pub fn levels(b: Bitmap, arena: Allocator) Allocator.Error![]const Bitmap {
        var out: std.ArrayList(Bitmap) = .empty;
        try out.append(arena, b);
        while (out.getLast().width > 1 or out.getLast().height > 1) try out.append(arena, try out.getLast().halved(arena));
        return out.items;
    }

    /// Averages pixels to get half the size, rounded down. Odd sizes use three
    /// source pixels with weights 1, 2, 1, as Skia does.
    pub fn halved(b: Bitmap, gpa: Allocator) Allocator.Error!Bitmap {
        const width = @max(1, b.width / 2);
        const height = @max(1, b.height / 2);
        const pixels = try gpa.alloc(u32, @as(usize, width) * height);
        const across = weights(b.width);
        const down = weights(b.height);
        const shift: @Vector(4, u4) = @splat(@intCast(@ctz(total(across) * total(down))));
        for (0..height) |y| for (pixels[y * width ..][0..width], 0..) |*out, x| {
            var sum: @Vector(4, u16) = @splat(0);
            for (down, 0..) |dw, dy| for (across, 0..) |aw, dx| {
                const pixel: @Vector(4, u8) = @bitCast(b.pixels[(y * 2 + dy) * b.width + x * 2 + dx]);
                sum += @as(@Vector(4, u16), pixel) * @as(@Vector(4, u16), @splat(aw * dw));
            };
            out.* = @bitCast(@as(@Vector(4, u8), @intCast(sum >> shift)));
        };
        return .{ .width = width, .height = height, .pixels = pixels };
    }

    fn weights(size: u32) []const u16 {
        if (size == 1) return &.{1};
        return if (size % 2 == 0) &.{ 1, 1 } else &.{ 1, 2, 1 };
    }

    fn total(w: []const u16) u16 {
        var sum: u16 = 0;
        for (w) |v| sum += v;
        return sum;
    }
};

pub const Error = error{InvalidPng} || Allocator.Error;

pub const signature = "\x89PNG\r\n\x1a\n";
const max_pixels = 1 << 27;

const Header = struct {
    width: u32,
    height: u32,
    depth: u8,
    color: enum(u8) { gray = 0, rgb = 2, palette = 3, gray_alpha = 4, rgba = 6 },
    interlaced: bool,

    fn channels(h: Header) usize {
        return switch (h.color) {
            .gray, .palette => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }

    fn rowBytes(h: Header, width: usize) usize {
        return (width * h.channels() * h.depth + 7) / 8;
    }
};

const Pass = struct { x: usize, y: usize, dx: usize, dy: usize };
const adam7 = [_]Pass{
    .{ .x = 0, .y = 0, .dx = 8, .dy = 8 }, .{ .x = 4, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 0, .y = 4, .dx = 4, .dy = 8 }, .{ .x = 2, .y = 0, .dx = 4, .dy = 4 },
    .{ .x = 0, .y = 2, .dx = 2, .dy = 4 }, .{ .x = 1, .y = 0, .dx = 2, .dy = 2 },
    .{ .x = 0, .y = 1, .dx = 1, .dy = 2 },
};

pub fn decode(gpa: Allocator, data: []const u8) Error!Bitmap {
    if (!std.mem.startsWith(u8, data, signature)) return error.InvalidPng;
    var pos: usize = signature.len;
    var header: ?Header = null;
    var palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    // Color that a tRNS chunk makes transparent, for types without alpha.
    var transparent: ?[3]u16 = null;
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(gpa);
    while (pos + 12 <= data.len) {
        const len = std.mem.readInt(u32, data[pos..][0..4], .big);
        if (len > data.len - pos - 12) break; // Truncated: show what there is.
        const tag = data[pos + 4 ..][0..4];
        const body = data[pos + 8 ..][0..len];
        pos += 12 + len;
        if (std.mem.eql(u8, tag, "IHDR")) {
            header = try parseHeader(body);
        } else if (std.mem.eql(u8, tag, "PLTE")) {
            for (0..@min(256, len / 3)) |i| palette[i][0..3].* = body[i * 3 ..][0..3].*;
        } else if (std.mem.eql(u8, tag, "tRNS")) {
            const h = header orelse return error.InvalidPng;
            switch (h.color) {
                .palette => for (body[0..@min(256, len)], 0..) |a, i| {
                    palette[i][3] = a;
                },
                .gray => if (len >= 2) {
                    transparent = @splat(std.mem.readInt(u16, body[0..2], .big));
                },
                .rgb => if (len >= 6) {
                    transparent = .{ std.mem.readInt(u16, body[0..2], .big), std.mem.readInt(u16, body[2..4], .big), std.mem.readInt(u16, body[4..6], .big) };
                },
                else => {},
            }
        } else if (std.mem.eql(u8, tag, "IDAT")) {
            try compressed.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, tag, "IEND")) break;
    }
    const h = header orelse return error.InvalidPng;

    var input: std.Io.Reader = .fixed(compressed.items);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, window);

    const pixels = try gpa.alloc(u32, @as(usize, h.width) * h.height);
    errdefer gpa.free(pixels);
    @memset(pixels, 0);
    const full = h.rowBytes(h.width);
    const rows = try gpa.alloc(u8, full * 2);
    defer gpa.free(rows);
    const passes: []const Pass = if (h.interlaced) &adam7 else &.{.{ .x = 0, .y = 0, .dx = 1, .dy = 1 }};
    for (passes) |pass| {
        if (pass.x >= h.width or pass.y >= h.height) continue;
        const width = (h.width - pass.x + pass.dx - 1) / pass.dx;
        const bytes = h.rowBytes(width);
        var row = rows[0..bytes];
        var above = rows[full..][0..bytes];
        @memset(above, 0);
        var y = pass.y;
        while (y < h.height) : (y += pass.dy) {
            // Keep the rows decoded so far if the data is cut short or damaged.
            const filter = inflate.reader.takeByte() catch return .{ .width = h.width, .height = h.height, .pixels = pixels };
            inflate.reader.readSliceAll(row) catch return .{ .width = h.width, .height = h.height, .pixels = pixels };
            try unfilter(filter, row, above, @max(1, h.channels() * h.depth / 8));
            for (0..width) |i| pixels[y * h.width + pass.x + i * pass.dx] = convert(h, row, i, &palette, transparent);
            std.mem.swap([]u8, &row, &above);
        }
    }
    return .{ .width = h.width, .height = h.height, .pixels = pixels };
}

fn parseHeader(body: []const u8) Error!Header {
    if (body.len < 13) return error.InvalidPng;
    const h: Header = .{
        .width = std.mem.readInt(u32, body[0..4], .big),
        .height = std.mem.readInt(u32, body[4..8], .big),
        .depth = body[8],
        .color = switch (body[9]) {
            0 => .gray,
            2 => .rgb,
            3 => .palette,
            4 => .gray_alpha,
            6 => .rgba,
            else => return error.InvalidPng,
        },
        .interlaced = body[12] != 0,
    };
    const valid_depth = switch (h.depth) {
        8 => true,
        16 => h.color != .palette,
        1, 2, 4 => h.color == .gray or h.color == .palette,
        else => false,
    };
    if (!valid_depth or h.width == 0 or h.height == 0 or @as(u64, h.width) * h.height > max_pixels) return error.InvalidPng;
    return h;
}

fn unfilter(filter: u8, row: []u8, above: []const u8, step: usize) Error!void {
    switch (filter) {
        0 => {},
        1 => for (row[@min(step, row.len)..], 0..) |*b, i| {
            b.* +%= row[i];
        },
        2 => for (row, above) |*b, up| {
            b.* +%= up;
        },
        3 => for (row, above, 0..) |*b, up, i| {
            const left: u16 = if (i >= step) row[i - step] else 0;
            b.* +%= @intCast((left + up) / 2);
        },
        4 => for (row, above, 0..) |*b, up, i| {
            const left: i32 = if (i >= step) row[i - step] else 0;
            const corner: i32 = if (i >= step) above[i - step] else 0;
            const estimate = left + up - corner;
            const dl = @abs(estimate - left);
            const du = @abs(estimate - up);
            const dc = @abs(estimate - corner);
            b.* +%= @intCast(if (dl <= du and dl <= dc) left else if (du <= dc) up else corner);
        },
        else => return error.InvalidPng,
    }
}

fn convert(h: Header, row: []const u8, i: usize, palette: *const [256][4]u8, transparent: ?[3]u16) u32 {
    var sample: [4]u16 = undefined;
    const n = h.channels();
    for (sample[0..n], 0..) |*s, c| {
        const index = i * n + c;
        s.* = switch (h.depth) {
            8 => row[index],
            16 => std.mem.readInt(u16, row[index * 2 ..][0..2], .big),
            else => blk: {
                const shift: u3 = @intCast(8 - h.depth - (index * h.depth) % 8);
                break :blk (row[index * h.depth / 8] >> shift) & ((@as(u8, 1) << @intCast(h.depth)) - 1);
            },
        };
    }
    if (h.color == .palette) return premultiply(palette[sample[0]]);
    var alpha: u8 = 255;
    if (transparent) |t| {
        const same = if (n == 1) sample[0] == t[0] else n == 3 and std.mem.eql(u16, sample[0..3], &t);
        if (same) alpha = 0;
    }
    var out: [4]u8 = undefined;
    for (sample[0..n], out[0..n]) |s, *o| o.* = switch (h.depth) {
        16 => @intCast(s >> 8),
        8 => @intCast(s),
        else => @intCast(@as(u32, s) * 255 / ((@as(u32, 1) << @intCast(h.depth)) - 1)),
    };
    return premultiply(switch (h.color) {
        .gray => .{ out[0], out[0], out[0], alpha },
        .gray_alpha => .{ out[0], out[0], out[0], out[1] },
        .rgb => .{ out[0], out[1], out[2], alpha },
        .rgba => out,
        .palette => unreachable,
    });
}

fn premultiply(c: [4]u8) u32 {
    const a: u32 = c[3];
    var out = a << 24;
    for ([_]u5{ 16, 8, 0 }, c[0..3]) |shift, v| out |= (v * a + 127) / 255 << shift;
    return out;
}

test "round trip through our own encoder, and damaged input" {
    const Canvas = @import("../Canvas.zig");
    const gpa = std.testing.allocator;
    var source: [35]u32 = undefined;
    for (&source, 0..) |*p, i| p.* = 0xFF000000 | @as(u32, @intCast(i * 123457 % 0xFFFFFF));
    const canvas: Canvas = .init(&source, 7, 5);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try canvas.writePng(gpa, &out.writer);
    const image = try decode(gpa, out.written());
    defer gpa.free(image.pixels);
    try std.testing.expectEqualSlices(u32, &source, image.pixels);

    var prng: std.Random.DefaultPrng = .init(3);
    for (0..300) |_| {
        const copy = try gpa.dupe(u8, out.written());
        defer gpa.free(copy);
        // Leave the dimensions alone, to keep allocations small.
        for (0..3) |_| copy[prng.random().intRangeLessThan(usize, 24, copy.len)] = prng.random().int(u8);
        const end = prng.random().uintAtMost(usize, copy.len);
        if (decode(gpa, copy[0..end])) |b| gpa.free(b.pixels) else |_| {}
    }
}

test "filters and packed samples" {
    var row = [_]u8{ 1, 2, 3, 4 };
    try unfilter(4, &row, &.{ 10, 20, 30, 40 }, 1);
    try std.testing.expectEqualSlices(u8, &.{ 11, 22, 33, 44 }, &row);
    const h: Header = .{ .width = 4, .height = 1, .depth = 2, .color = .gray, .interlaced = false };
    const palette: [256][4]u8 = @splat(@splat(0));
    try std.testing.expectEqual(0xFF555555, convert(h, &.{0b00_01_10_11}, 1, &palette, null));
    try std.testing.expectEqual(0, convert(h, &.{0b00_01_10_11}, 3, &palette, @splat(3)));
}

test "halving" {
    const gpa = std.testing.allocator;
    var pixels = [_]u32{ 0, 4, 8, 16, 20, 24 };
    const odd: Bitmap = .{ .width = 3, .height = 2, .pixels = &pixels };
    const a = try odd.halved(gpa);
    defer gpa.free(a.pixels);
    try std.testing.expectEqualSlices(u32, &.{(0 + 2 * 4 + 8 + 16 + 2 * 20 + 24) / 8}, a.pixels);
    const column: Bitmap = .{ .width = 1, .height = 4, .pixels = pixels[0..4] };
    const b = try column.halved(gpa);
    defer gpa.free(b.pixels);
    try std.testing.expectEqualSlices(u32, &.{ 2, 12 }, b.pixels);
}
