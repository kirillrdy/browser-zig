const std = @import("std");
const Allocator = std.mem.Allocator;
const png = @import("png.zig");

pub const signature = "\x00\x00\x01\x00";

const Error = error{InvalidIco} || Allocator.Error;
const wanted_side = 32;
const max_side = 256;

const Entry = struct { side: u32, depth: u16, data: []const u8 };

pub fn decode(gpa: Allocator, data: []const u8) Error!png.Bitmap {
    if (data.len < 6 or !std.mem.startsWith(u8, data, signature)) return error.InvalidIco;
    const count = @min(std.mem.readInt(u16, data[4..6], .little), 64);
    var best: ?Entry = null;
    for (0..count) |i| {
        const at = 6 + i * 16;
        if (at + 16 > data.len) break;
        const e = entryAt(data, data[at..][0..16]) orelse continue;
        if (best == null or isBetter(e, best.?)) best = e;
    }
    const chosen = best orelse return error.InvalidIco;
    if (!std.mem.startsWith(u8, chosen.data, png.signature)) return decodeDib(gpa, chosen.data);
    return png.decode(gpa, chosen.data) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidIco;
}

fn entryAt(data: []const u8, head: *const [16]u8) ?Entry {
    const size = std.mem.readInt(u32, head[8..12], .little);
    const start = std.mem.readInt(u32, head[12..16], .little);
    if (start >= data.len or size < 40 or size > data.len - start) return null;
    return .{ .side = if (head[0] == 0) 256 else head[0], .depth = std.mem.readInt(u16, head[6..8], .little), .data = data[start..][0..size] };
}

fn isBetter(a: Entry, b: Entry) bool {
    if (a.side == b.side) return a.depth > b.depth;
    if (a.side >= wanted_side and b.side >= wanted_side) return a.side < b.side;
    return a.side > b.side;
}

fn decodeDib(gpa: Allocator, data: []const u8) Error!png.Bitmap {
    const header = std.mem.readInt(u32, data[0..4], .little);
    const width = std.mem.readInt(u32, data[4..8], .little);
    const height = std.mem.readInt(u32, data[8..12], .little) / 2;
    const depth = std.mem.readInt(u16, data[14..16], .little);
    const compression = std.mem.readInt(u32, data[16..20], .little);
    if (header < 40 or header > data.len or compression != 0) return error.InvalidIco;
    if (width == 0 or height == 0 or width > max_side or height > max_side) return error.InvalidIco;
    const colors: usize = switch (depth) {
        1, 4, 8 => blk: {
            const used = std.mem.readInt(u32, data[32..36], .little);
            const all = @as(usize, 1) << @intCast(depth);
            break :blk if (used == 0) all else @min(used, all);
        },
        24, 32 => 0,
        else => return error.InvalidIco,
    };
    const palette_end = header + colors * 4;
    const stride = strideOf(width, depth);
    const mask_at = palette_end + stride * height;
    if (mask_at > data.len) return error.InvalidIco;
    const palette = data[header..palette_end];
    const mask = data[mask_at..];
    const mask_stride = strideOf(width, 1);
    const has_mask = mask.len >= mask_stride * height;
    const has_alpha = depth == 32 and hasAlpha(data[palette_end..mask_at]);

    const pixels = try gpa.alloc(u32, width * height);
    for (0..height) |y| {
        const from = height - 1 - y;
        const row = data[palette_end + from * stride ..][0..stride];
        for (pixels[y * width ..][0..width], 0..) |*p, x| {
            const c = colorAt(row, palette, depth, x);
            const alpha: u8 = if (has_alpha) c[3] else if (has_mask and bitsAt(mask[from * mask_stride ..], 1, x) == 1) 0 else 255;
            p.* = png.premultiply(.{ c[2], c[1], c[0], alpha });
        }
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

fn strideOf(width: usize, depth: usize) usize {
    return (width * depth + 31) / 32 * 4;
}

fn hasAlpha(data: []const u8) bool {
    var i: usize = 3;
    while (i < data.len) : (i += 4) if (data[i] != 0) return true;
    return false;
}

fn bitsAt(row: []const u8, depth: u4, x: usize) u8 {
    const bit = x * depth;
    const shift: u3 = @intCast(8 - depth - bit % 8);
    return row[bit / 8] >> shift & @as(u8, @intCast((@as(u16, 1) << depth) - 1));
}

fn colorAt(row: []const u8, palette: []const u8, depth: u16, x: usize) [4]u8 {
    switch (depth) {
        24 => return row[x * 3 ..][0..3].* ++ .{0},
        32 => return row[x * 4 ..][0..4].*,
        else => {
            const i = @as(usize, bitsAt(row, @intCast(depth), x)) * 4;
            return if (i + 4 <= palette.len) palette[i..][0..4].* else .{ 0, 0, 0, 0 };
        },
    }
}

fn testIcon(comptime depth: u16, comptime palette: []const u8, comptime rows: []const u8) []const u8 {
    const body = "\x28\x00\x00\x00\x02\x00\x00\x00\x04\x00\x00\x00\x01\x00" ++ std.mem.toBytes(depth) ++ std.mem.zeroes([24]u8) ++ palette ++ rows;
    return signature ++ "\x01\x00\x02\x02\x00\x00\x01\x00" ++ std.mem.toBytes(depth) ++ std.mem.toBytes(@as(u32, body.len)) ++ "\x16\x00\x00\x00" ++ body;
}

const mask_rows = "\x40\x00\x00\x00\x00\x00\x00\x00";
const samples = [_][]const u8{
    testIcon(32, "", "\x01\x02\x03\xff\x04\x05\x06\xff\x07\x08\x09\xff\x00\x00\xff\x80" ++ mask_rows),
    testIcon(24, "", "\x01\x02\x03\x04\x05\x06\x00\x00\x07\x08\x09\x0a\x0b\x0c\x00\x00" ++ mask_rows),
    testIcon(1, "\x01\x02\x03\x00\x04\x05\x06\x00", "\x40\x00\x00\x00\x80\x00\x00\x00" ++ mask_rows),
};

test "icons with a palette, a mask and an alpha channel" {
    const gpa = std.testing.allocator;
    const wanted = [_][4]u32{
        .{ 0xFF090807, 0x80800000, 0xFF030201, 0xFF060504 },
        .{ 0xFF090807, 0xFF0C0B0A, 0xFF030201, 0 },
        .{ 0xFF060504, 0xFF030201, 0xFF030201, 0 },
    };
    for (samples, wanted) |data, pixels| {
        const b = try decode(gpa, data);
        defer gpa.free(b.pixels);
        try std.testing.expectEqualSlices(u32, &pixels, b.pixels);
    }
}

test "damaged icons never crash the decoder" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    var decoded: usize = 0;
    for (0..60_000) |i| {
        const data = try gpa.dupe(u8, samples[i % samples.len]);
        defer gpa.free(data);
        for (0..random.intRangeAtMost(usize, 1, 5)) |_| data[random.uintLessThan(usize, data.len)] = if (random.boolean()) random.int(u8) else random.uintLessThan(u8, 9);
        const length = if (i % 4 == 0) random.uintAtMost(usize, data.len) else data.len;
        const b = decode(gpa, data[0..length]) catch |err| if (err == error.OutOfMemory) return err else continue;
        decoded += 1;
        gpa.free(b.pixels);
    }
    try std.testing.expect(decoded > 1000);
}
