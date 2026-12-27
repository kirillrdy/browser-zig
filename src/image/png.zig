const std = @import("std");
const Allocator = std.mem.Allocator;
const Animation = @import("Animation.zig");

pub const Bitmap = struct {
    width: u32,
    height: u32,
    pixels: []u32,

    pub fn levels(b: Bitmap, arena: Allocator) Allocator.Error![]const Bitmap {
        var out: std.ArrayList(Bitmap) = .empty;
        try out.append(arena, b);
        while (out.getLast().width > 1 or out.getLast().height > 1) try out.append(arena, try out.getLast().halved(arena));
        return out.items;
    }

    pub fn emptyLevels(b: Bitmap, arena: Allocator) Allocator.Error![]const Bitmap {
        var out: std.ArrayList(Bitmap) = .empty;
        try out.append(arena, .{ .width = b.width, .height = b.height, .pixels = try arena.alloc(u32, b.pixels.len) });
        while (out.getLast().width > 1 or out.getLast().height > 1) try out.append(arena, try out.getLast().half(arena));
        return out.items;
    }

    fn half(b: Bitmap, gpa: Allocator) Allocator.Error!Bitmap {
        const width = @max(1, b.width / 2);
        const height = @max(1, b.height / 2);
        return .{ .width = width, .height = height, .pixels = try gpa.alloc(u32, @as(usize, width) * height) };
    }

    pub fn halved(b: Bitmap, gpa: Allocator) Allocator.Error!Bitmap {
        const out = try b.half(gpa);
        b.halve(out);
        return out;
    }

    pub fn halve(b: Bitmap, out: Bitmap) void {
        switch (weights(b.width).len) {
            inline 1...3 => |across| switch (weights(b.height).len) {
                inline 1...3 => |down| b.halveInto(out, comptime weights(across), comptime weights(down)),
                else => unreachable,
            },
            else => unreachable,
        }
    }

    fn halveInto(b: Bitmap, out: Bitmap, comptime across: []const u16, comptime down: []const u16) void {
        const shift: @Vector(4, u4) = @splat(@ctz(comptime total(across) * total(down)));
        for (0..out.height) |y| for (out.pixels[y * out.width ..][0..out.width], 0..) |*p, x| {
            var sum: @Vector(4, u16) = @splat(0);
            inline for (down, 0..) |dw, dy| inline for (across, 0..) |aw, dx| {
                const pixel: @Vector(4, u8) = @bitCast(b.pixels[(y * 2 + dy) * b.width + x * 2 + dx]);
                sum += @as(@Vector(4, u16), pixel) * @as(@Vector(4, u16), @splat(aw * dw));
            };
            p.* = @bitCast(@as(@Vector(4, u8), @intCast(sum >> shift)));
        };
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

const Colors = struct {
    palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 }),
    transparent: ?[3]u16 = null,

    fn read(c: *Colors, tag: *const [4]u8, body: []const u8, h: Header) void {
        if (std.mem.eql(u8, tag, "PLTE")) {
            for (0..@min(256, body.len / 3)) |i| c.palette[i][0..3].* = body[i * 3 ..][0..3].*;
        } else if (std.mem.eql(u8, tag, "tRNS")) switch (h.color) {
            .palette => for (body[0..@min(256, body.len)], 0..) |a, i| {
                c.palette[i][3] = a;
            },
            .gray => if (body.len >= 2) {
                c.transparent = @splat(std.mem.readInt(u16, body[0..2], .big));
            },
            .rgb => if (body.len >= 6) {
                c.transparent = .{ std.mem.readInt(u16, body[0..2], .big), std.mem.readInt(u16, body[2..4], .big), std.mem.readInt(u16, body[4..6], .big) };
            },
            else => {},
        };
    }
};

const Chunks = struct {
    data: []const u8,
    at: usize = signature.len,

    const Chunk = struct { tag: *const [4]u8, body: []const u8 };

    fn next(c: *Chunks) ?Chunk {
        if (c.at + 12 > c.data.len) return null;
        const len = std.mem.readInt(u32, c.data[c.at..][0..4], .big);
        if (len > c.data.len - c.at - 12) return null;
        const chunk: Chunk = .{ .tag = c.data[c.at + 4 ..][0..4], .body = c.data[c.at + 8 ..][0..len] };
        c.at += 12 + len;
        return if (std.mem.eql(u8, chunk.tag, "IEND")) null else chunk;
    }
};

pub const Frames = struct {
    header: Header,
    colors: *const Colors,
    pieces: []const []const []const u8,

    pub fn decode(f: Frames, gpa: Allocator, index: usize, width: u32, height: u32) Error![]u32 {
        if (width == 0 or height == 0 or @as(u64, width) * height > max_pixels) return error.InvalidPng;
        var compressed: std.ArrayList(u8) = .empty;
        defer compressed.deinit(gpa);
        for (f.pieces[index]) |piece| try compressed.appendSlice(gpa, piece);
        var header = f.header;
        header.width = width;
        header.height = height;
        return (try inflate(gpa, header, f.colors, compressed.items)).pixels;
    }
};

pub fn animation(arena: Allocator, data: []const u8) Allocator.Error!?Animation {
    var chunks: Chunks = .{ .data = data };
    var header: ?Header = null;
    var plays: ?u32 = null;
    const colors = try arena.create(Colors);
    colors.* = .{};
    var frames: std.ArrayList(Animation.Frame) = .empty;
    var all: std.ArrayList([]const []const u8) = .empty;
    var pieces: std.ArrayList([]const u8) = .empty;
    while (chunks.next()) |c| {
        const h = header orelse {
            if (std.mem.eql(u8, c.tag, "IHDR")) header = parseHeader(c.body) catch return null;
            continue;
        };
        colors.read(c.tag, c.body, h);
        if (std.mem.eql(u8, c.tag, "acTL") and c.body.len >= 8) plays = std.mem.readInt(u32, c.body[4..8], .big);
        if (std.mem.eql(u8, c.tag, "IDAT")) {
            if (plays == null) return null;
            if (frames.items.len == 1) try pieces.append(arena, c.body);
        }
        if (std.mem.eql(u8, c.tag, "fdAT") and c.body.len > 4) try pieces.append(arena, c.body[4..]);
        if (!std.mem.eql(u8, c.tag, "fcTL")) continue;
        const frame = readFrame(c.body, h) orelse break;
        if (frames.items.len == Animation.max_frames) break;
        if (frames.items.len > 0) try all.append(arena, try pieces.toOwnedSlice(arena));
        pieces = .empty;
        try frames.append(arena, frame);
    }
    if (all.items.len < frames.items.len) try all.append(arena, pieces.items);
    const h = header orelse return null;
    const count = plays orelse return null;
    return .init(h.width, h.height, frames.items, .{ .png = .{ .header = h, .colors = colors, .pieces = all.items } }, if (count == 0) null else count);
}

fn readFrame(body: []const u8, h: Header) ?Animation.Frame {
    if (body.len < 26) return null;
    var values: [4]u32 = undefined;
    for (&values, 1..) |*v, i| v.* = std.mem.readInt(u32, body[i * 4 ..][0..4], .big);
    const width, const height, const left, const top = values;
    if (width == 0 or height == 0 or width > h.width or height > h.height or left > h.width - width or top > h.height - height) return null;
    const over: u32 = std.mem.readInt(u16, body[20..22], .big);
    const under: u32 = std.mem.readInt(u16, body[22..24], .big);
    return .{
        .left = left,
        .top = top,
        .width = width,
        .height = height,
        .delay = over * 1000 / if (under == 0) 100 else under,
        .disposal = switch (body[24]) {
            1 => .background,
            2 => .previous,
            else => .keep,
        },
        .blends = body[25] == 1,
    };
}

pub fn decode(gpa: Allocator, data: []const u8) Error!Bitmap {
    if (!std.mem.startsWith(u8, data, signature)) return error.InvalidPng;
    var chunks: Chunks = .{ .data = data };
    var header: ?Header = null;
    var colors: Colors = .{};
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(gpa);
    var is_moving = false;
    var shows_first = false;
    while (chunks.next()) |c| {
        if (std.mem.eql(u8, c.tag, "acTL")) is_moving = true;
        if (std.mem.eql(u8, c.tag, "fcTL") and compressed.items.len == 0) shows_first = true;
        if (std.mem.eql(u8, c.tag, "IHDR")) header = try parseHeader(c.body);
        if (header) |h| colors.read(c.tag, c.body, h) else if (std.mem.eql(u8, c.tag, "tRNS")) return error.InvalidPng;
        if (std.mem.eql(u8, c.tag, "IDAT")) try compressed.appendSlice(gpa, c.body);
    }
    if (is_moving and !shows_first) if (try firstFrame(gpa, data)) |bitmap| return bitmap;
    return inflate(gpa, header orelse return error.InvalidPng, &colors, compressed.items);
}

fn firstFrame(gpa: Allocator, data: []const u8) Error!?Bitmap {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = try animation(arena.allocator(), data) orelse return null;
    const pixels = try a.source.png.decode(gpa, 0, a.frames[0].width, a.frames[0].height);
    defer gpa.free(pixels);
    const all = try gpa.alloc(u32, @as(usize, a.width) * a.height);
    @memset(all, 0);
    const bitmap: Bitmap = .{ .width = a.width, .height = a.height, .pixels = all };
    a.frames[0].place(bitmap, pixels);
    return bitmap;
}

fn inflate(gpa: Allocator, h: Header, colors: *const Colors, compressed: []const u8) Error!Bitmap {
    const transparent = colors.transparent;
    var input: std.Io.Reader = .fixed(compressed);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var stream: std.compress.flate.Decompress = .init(&input, .zlib, window);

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
            const filter = stream.reader.takeByte() catch return .{ .width = h.width, .height = h.height, .pixels = pixels };
            stream.reader.readSliceAll(row) catch return .{ .width = h.width, .height = h.height, .pixels = pixels };
            switch (@max(1, h.channels() * h.depth / 8)) {
                inline 1, 2, 3, 4, 6, 8 => |step| try unfilter(filter, row, above, step),
                else => unreachable,
            }
            const out = pixels[y * h.width ..][0..h.width];
            if (h.depth == 8 and !h.interlaced and transparent == null) switch (h.color) {
                .rgb => for (out, 0..) |*p, i| {
                    p.* = 0xFF000000 | @as(u32, row[i * 3]) << 16 | @as(u32, row[i * 3 + 1]) << 8 | row[i * 3 + 2];
                },
                .rgba => for (out, 0..) |*p, i| {
                    p.* = premultiply(row[i * 4 ..][0..4].*);
                },
                else => for (out, 0..) |*p, i| {
                    p.* = convert(h, row, i, &colors.palette, null);
                },
            } else for (0..width) |i| out[pass.x + i * pass.dx] = convert(h, row, i, &colors.palette, transparent);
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

fn unfilter(filter: u8, row: []u8, above: []const u8, comptime step: usize) Error!void {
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

pub fn premultiply(c: [4]u8) u32 {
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

test "whole rows convert like single samples" {
    const gpa = std.testing.allocator;
    const palette: [256][4]u8 = @splat(@splat(0));
    const row = [_]u8{ 0, 10, 200, 255, 90, 128, 7, 0, 255, 254, 253, 1 };
    for ([_]Header{
        .{ .width = 4, .height = 1, .depth = 8, .color = .rgb, .interlaced = false },
        .{ .width = 3, .height = 1, .depth = 8, .color = .rgba, .interlaced = false },
    }) |h| {
        var idat: std.Io.Writer.Allocating = try .initCapacity(gpa, 64);
        defer idat.deinit();
        const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(window);
        var compress: std.compress.flate.Compress = try .init(&idat.writer, window, .zlib, .fastest);
        try compress.writer.writeByte(0);
        try compress.writer.writeAll(&row);
        try compress.finish();

        var file: std.Io.Writer.Allocating = .init(gpa);
        defer file.deinit();
        const w = &file.writer;
        try w.writeAll(signature);
        try w.writeInt(u32, 13, .big);
        try w.writeAll("IHDR");
        try w.writeInt(u32, h.width, .big);
        try w.writeInt(u32, h.height, .big);
        try w.writeAll(&.{ h.depth, @backingInt(h.color), 0, 0, 0, 0, 0, 0, 0 });
        try w.writeInt(u32, @intCast(idat.written().len), .big);
        try w.writeAll("IDAT");
        try w.writeAll(idat.written());
        try w.writeInt(u32, 0, .big);
        const image = try decode(gpa, file.written());
        defer gpa.free(image.pixels);
        for (image.pixels, 0..) |p, i| try std.testing.expectEqual(convert(h, &row, i, &palette, null), p);
    }
}
