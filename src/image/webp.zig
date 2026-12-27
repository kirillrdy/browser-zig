const std = @import("std");
const Allocator = std.mem.Allocator;
const Animation = @import("Animation.zig");
const Bitmap = @import("png.zig").Bitmap;
const colors = @import("webp/colors.zig");
const vp8 = @import("webp/vp8.zig");
const vp8l = @import("webp/vp8l.zig");

pub const Error = vp8.Error;

const max_pixels = 1 << 27;

pub fn isWebp(data: []const u8) bool {
    return data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP");
}

const Chunk = struct { tag: [4]u8, body: []const u8 };

const Chunks = struct {
    rest: []const u8,

    fn next(c: *Chunks) ?Chunk {
        if (c.rest.len < 8) return null;
        const len = std.mem.readInt(u32, c.rest[4..8], .little);
        const body = c.rest[8..][0..@min(len, c.rest.len - 8)];
        defer c.rest = c.rest[@min(c.rest.len, 8 + body.len + body.len % 2)..];
        return .{ .tag = c.rest[0..4].*, .body = body };
    }
};

pub const Source = struct {
    data: []const u8,
    alpha: ?[]const u8 = null,
    is_lossless: bool,

    fn read(chunks: *Chunks) ?Source {
        var alpha: ?[]const u8 = null;
        while (chunks.next()) |c| {
            if (std.mem.eql(u8, &c.tag, "ALPH")) alpha = c.body;
            if (std.mem.eql(u8, &c.tag, "VP8 ")) return .{ .data = c.body, .alpha = alpha, .is_lossless = false };
            if (std.mem.eql(u8, &c.tag, "VP8L")) return .{ .data = c.body, .is_lossless = true };
        }
        return null;
    }

    fn size(s: Source) ?[2]u32 {
        if (!s.is_lossless) return vp8.sizeOf(s.data);
        const info = vp8l.infoOf(s.data) orelse return null;
        return .{ info.width, info.height };
    }

    pub fn decode(s: Source, gpa: Allocator, width: usize, height: usize) Error![]u32 {
        const own = s.size() orelse return error.InvalidWebp;
        if (own[0] != width or own[1] != height or width * height > max_pixels) return error.InvalidWebp;
        if (s.is_lossless) {
            const pixels = try vp8l.decode(gpa, s.data[vp8l.header_len..], width, height);
            if (vp8l.infoOf(s.data).?.has_alpha) return pixels;
            for (pixels) |*p| p.* |= 0xFF000000;
            return pixels;
        }
        const planes = try vp8.decode(gpa, s.data);
        defer planes.deinit(gpa);
        const pixels = try gpa.alloc(u32, width * height);
        errdefer gpa.free(pixels);
        try colors.convert(gpa, planes, pixels);
        @memset(pixels[planes.rows * width ..], 0);
        if (s.alpha) |alpha| applyAlpha(gpa, alpha, pixels[0 .. planes.rows * width], width, height) catch |err| if (err == error.OutOfMemory) return err;
        return pixels;
    }

    pub fn decodeForPainting(s: Source, gpa: Allocator, width: usize, height: usize) Error![]u32 {
        const pixels = try s.decode(gpa, width, height);
        if (s.alpha != null or s.is_lossless) colors.premultiply(pixels);
        return pixels;
    }
};

fn applyAlpha(gpa: Allocator, data: []const u8, pixels: []u32, width: usize, height: usize) Error!void {
    if (data.len <= 1 or data[0] & 3 > 1 or data[0] >> 4 & 3 > 1 or data[0] >> 6 != 0) return error.InvalidWebp;
    const levels = try gpa.alloc(u8, width * height);
    defer gpa.free(levels);
    if (data[0] & 3 == 0) {
        if (data.len - 1 < levels.len) return error.InvalidWebp;
        @memcpy(levels, data[1..][0..levels.len]);
    } else {
        const image = try vp8l.decode(gpa, data[1..], width, height);
        defer gpa.free(image);
        for (levels, image) |*level, p| level.* = @truncate(p >> 8);
    }
    unfilter(@truncate(data[0] >> 2), levels, width);
    for (pixels, levels[0..pixels.len]) |*p, level| p.* = p.* & 0xFFFFFF | @as(u32, level) << 24;
}

fn unfilter(kind: u2, levels: []u8, width: usize) void {
    if (kind == 0) return;
    for (levels[1..width], levels[0 .. width - 1]) |*level, left| level.* +%= left;
    var start = width;
    while (start < levels.len) : (start += width) {
        const row = levels[start..][0..width];
        const above = levels[start - width ..][0..width];
        row[0] +%= above[0];
        switch (kind) {
            1 => for (row[1..], row[0 .. width - 1]) |*level, left| {
                level.* +%= left;
            },
            2 => for (row[1..], above[1..]) |*level, top| {
                level.* +%= top;
            },
            else => for (row[1..], row[0 .. width - 1], above[1..], above[0 .. width - 1]) |*level, left, top, corner| {
                level.* +%= @intCast(std.math.clamp(@as(i32, left) + top - corner, 0, 255));
            },
        }
    }
}

const Shape = struct { width: u32, height: u32, is_moving: bool };

fn shapeOf(body: []const u8) ?Shape {
    if (body.len < 10) return null;
    const shape: Shape = .{
        .width = @as(u32, std.mem.readInt(u24, body[4..7], .little)) + 1,
        .height = @as(u32, std.mem.readInt(u24, body[7..10], .little)) + 1,
        .is_moving = body[0] & 2 != 0,
    };
    return if (@as(u64, shape.width) * shape.height > max_pixels) null else shape;
}

pub fn decode(gpa: Allocator, data: []const u8) Error!Bitmap {
    if (!isWebp(data)) return error.InvalidWebp;
    var chunks: Chunks = .{ .rest = data[12..] };
    var outer: ?[2]u32 = null;
    if (chunks.rest.len >= 8 and std.mem.startsWith(u8, chunks.rest, "VP8X")) {
        const shape = shapeOf(chunks.next().?.body) orelse return error.InvalidWebp;
        if (shape.is_moving) return firstFrame(gpa, &chunks, shape);
        outer = .{ shape.width, shape.height };
    }
    const source = Source.read(&chunks) orelse return error.InvalidWebp;
    const size = source.size() orelse return error.InvalidWebp;
    if (outer) |o| if (!std.meta.eql(o, size)) return error.InvalidWebp;
    return .{ .width = size[0], .height = size[1], .pixels = try source.decodeForPainting(gpa, size[0], size[1]) };
}

fn firstFrame(gpa: Allocator, chunks: *Chunks, shape: Shape) Error!Bitmap {
    while (chunks.next()) |c| {
        if (!std.mem.eql(u8, &c.tag, "ANMF")) continue;
        const frame, const source = readFrame(c.body, shape) orelse return error.InvalidWebp;
        const pixels = try source.decodeForPainting(gpa, frame.width, frame.height);
        if (frame.width == shape.width and frame.height == shape.height) return .{ .width = shape.width, .height = shape.height, .pixels = pixels };
        defer gpa.free(pixels);
        const all = try gpa.alloc(u32, @as(usize, shape.width) * shape.height);
        @memset(all, 0);
        const bitmap: Bitmap = .{ .width = shape.width, .height = shape.height, .pixels = all };
        frame.place(bitmap, pixels);
        return bitmap;
    }
    return error.InvalidWebp;
}

fn readFrame(body: []const u8, shape: Shape) ?struct { Animation.Frame, Source } {
    if (body.len < 16) return null;
    var values: [5]u32 = undefined;
    for (&values, 0..) |*v, i| v.* = std.mem.readInt(u24, body[i * 3 ..][0..3], .little);
    const frame: Animation.Frame = .{
        .left = values[0] * 2,
        .top = values[1] * 2,
        .width = values[2] + 1,
        .height = values[3] + 1,
        .delay = values[4],
        .disposal = if (body[15] & 1 != 0) .background else .keep,
        .blends = body[15] & 2 == 0,
    };
    if (frame.left + frame.width > shape.width or frame.top + frame.height > shape.height) return null;
    var inner: Chunks = .{ .rest = body[16..] };
    return .{ frame, Source.read(&inner) orelse return null };
}

pub fn animation(arena: Allocator, data: []const u8) Allocator.Error!?Animation {
    var chunks: Chunks = .{ .rest = data[12..] };
    const first = chunks.next() orelse return null;
    if (!std.mem.eql(u8, &first.tag, "VP8X")) return null;
    const shape = shapeOf(first.body) orelse return null;
    if (!shape.is_moving) return null;
    var plays: u32 = 0;
    var frames: std.ArrayList(Animation.Frame) = .empty;
    var sources: std.ArrayList(Source) = .empty;
    while (chunks.next()) |c| {
        if (std.mem.eql(u8, &c.tag, "ANIM") and c.body.len >= 6) plays = std.mem.readInt(u16, c.body[4..6], .little);
        if (!std.mem.eql(u8, &c.tag, "ANMF")) continue;
        const frame, const source = readFrame(c.body, shape) orelse break;
        if (frames.items.len == Animation.max_frames) break;
        try frames.append(arena, frame);
        try sources.append(arena, source);
    }
    return .init(shape.width, shape.height, frames.items, .{ .webp = sources.items }, if (plays == 0) null else plays);
}

fn expectPixels(name: []const u8, wanted: u32) !void {
    const gpa = std.testing.allocator;
    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, name, gpa, .unlimited);
    defer gpa.free(data);
    const b = try decode(gpa, data);
    defer gpa.free(b.pixels);
    try std.testing.expectEqual([2]u32{ 45, 35 }, [2]u32{ b.width, b.height });
    try std.testing.expectEqual(wanted, std.hash.Crc32.hash(std.mem.sliceAsBytes(b.pixels)));
    for (0..data.len) |len| {
        const cut = decode(gpa, data[0..len]) catch |err| if (err == error.OutOfMemory) return err else continue;
        gpa.free(cut.pixels);
    }
    var prng: std.Random.DefaultPrng = .init(9);
    const random = prng.random();
    for (0..1000) |_| {
        const copy = try gpa.dupe(u8, data);
        defer gpa.free(copy);
        for (0..4) |_| copy[random.uintLessThan(usize, if (random.boolean()) 60 else copy.len)] = random.int(u8);
        const damaged = decode(gpa, copy) catch |err| if (err == error.OutOfMemory) return err else continue;
        gpa.free(damaged.pixels);
    }
}

test "every kind of still image has the pixels libwebp gives, and damaged ones do no harm" {
    try expectPixels("testdata/images/lossy.webp", 3925662248);
    try expectPixels("testdata/images/simple.webp", 353020055);
    try expectPixels("testdata/images/lossless.webp", 2711959452);
    try expectPixels("testdata/images/palette.webp", 2776263892);
}
