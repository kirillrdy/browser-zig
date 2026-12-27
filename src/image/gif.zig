const std = @import("std");
const Allocator = std.mem.Allocator;
const Animation = @import("Animation.zig");
const Bitmap = @import("png.zig").Bitmap;

pub const Error = error{InvalidGif} || Allocator.Error;

pub const signature = "GIF8";
const max_pixels = 1 << 27;
const max_codes = 1 << 12;

const Reader = struct {
    data: []const u8,
    at: usize = 0,

    fn take(r: *Reader, len: usize) error{InvalidGif}![]const u8 {
        if (r.data.len - r.at < len) return error.InvalidGif;
        defer r.at += len;
        return r.data[r.at..][0..len];
    }

    fn palette(r: *Reader, flags: u8) error{InvalidGif}!?[]const u8 {
        if (flags & 0x80 == 0) return null;
        return try r.take(@as(usize, 3) << @intCast((flags & 7) + 1));
    }

    fn block(r: *Reader) ?[]const u8 {
        const len = (r.take(1) catch return null)[0];
        if (len == 0 or r.at == r.data.len) return null;
        return r.take(@min(len, r.data.len - r.at)) catch unreachable;
    }
};

const Codes = struct {
    reader: *Reader,
    block: []const u8 = &.{},
    bits: u32 = 0,
    count: u5 = 0,

    fn next(c: *Codes, width: u4) ?u16 {
        while (c.count < width) {
            if (c.block.len == 0) c.block = c.reader.block() orelse return null;
            c.bits |= @as(u32, c.block[0]) << c.count;
            c.count += 8;
            c.block = c.block[1..];
        }
        defer {
            c.bits >>= width;
            c.count -= width;
        }
        return @intCast(c.bits & (@as(u32, 1) << width) - 1);
    }
};

pub const Source = struct {
    colors: []const u8,
    transparent: ?u8,
    interlaced: bool,
    data: []const u8,

    pub fn decode(s: Source, gpa: Allocator, width: usize, height: usize) Error![]u32 {
        if (width == 0 or height == 0 or width * height > max_pixels) return error.InvalidGif;
        var palette: [256]u32 = @splat(0xFF000000);
        for (palette[0 .. s.colors.len / 3], 0..) |*p, i| p.* |= std.mem.readInt(u24, s.colors[i * 3 ..][0..3], .big);
        if (s.transparent) |i| palette[i] = 0;

        const pixels = try gpa.alloc(u32, width * height);
        errdefer gpa.free(pixels);
        @memset(pixels, 0);
        const indices = try gpa.alloc(u8, width * height);
        defer gpa.free(indices);
        var r: Reader = .{ .data = s.data };
        const len = try unpack(&r, indices);
        var rows: Rows = .{ .height = height, .step = if (s.interlaced) 8 else 1, .interlaced = s.interlaced };
        var row = std.mem.window(u8, indices[0..len], width, width);
        while (row.next()) |line| {
            for (pixels[rows.next() * width ..][0..line.len], line) |*p, i| p.* = palette[i];
        }
        return pixels;
    }
};

const Movie = struct {
    r: Reader,
    width: u32,
    height: u32,
    shared: ?[]const u8,
    plays: ?u32 = 1,

    fn init(data: []const u8) error{InvalidGif}!Movie {
        if (!std.mem.startsWith(u8, data, signature)) return error.InvalidGif;
        var r: Reader = .{ .data = data };
        const screen = try r.take(13);
        return .{
            .width = std.mem.readInt(u16, screen[6..8], .little),
            .height = std.mem.readInt(u16, screen[8..10], .little),
            .shared = try r.palette(screen[10]),
            .r = r,
        };
    }

    fn next(m: *Movie) error{InvalidGif}!struct { Animation.Frame, Source } {
        const r = &m.r;
        var control: [4]u8 = @splat(0);
        while (true) switch ((try r.take(1))[0]) {
            0x21 => {
                const label = (try r.take(1))[0];
                var has_loops = false;
                while (r.block()) |body| {
                    if (label == 0xf9 and body.len >= 4) control = body[0..4].*;
                    if (label != 0xff) continue;
                    if (has_loops and body.len >= 3 and body[0] == 1) m.repeat(std.mem.readInt(u16, body[1..3], .little));
                    if (std.mem.eql(u8, body, "NETSCAPE2.0") or std.mem.eql(u8, body, "ANIMEXTS1.0")) has_loops = true;
                }
            },
            0x2c => break,
            else => return error.InvalidGif,
        };
        const place = try r.take(9);
        const frame: Animation.Frame = .{
            .left = std.mem.readInt(u16, place[0..2], .little),
            .top = std.mem.readInt(u16, place[2..4], .little),
            .width = std.mem.readInt(u16, place[4..6], .little),
            .height = std.mem.readInt(u16, place[6..8], .little),
            .delay = @as(u32, std.mem.readInt(u16, control[1..3], .little)) * 10,
            .disposal = switch (control[0] >> 2 & 7) {
                2 => .background,
                3 => .previous,
                else => .keep,
            },
            .blends = control[0] & 1 != 0,
        };
        const colors = try r.palette(place[8]) orelse m.shared orelse &.{};
        const source: Source = .{
            .colors = colors,
            .transparent = if (control[0] & 1 != 0) control[3] else null,
            .interlaced = place[8] & 0x40 != 0,
            .data = r.data[r.at..],
        };
        return .{ frame, source };
    }

    fn repeat(m: *Movie, count: u16) void {
        m.plays = if (count == 0) null else @as(u32, count) + 1;
    }

    fn skipImage(m: *Movie) error{InvalidGif}!void {
        _ = try m.r.take(1);
        while (m.r.block()) |_| {}
    }

    fn widen(m: *Movie, first: Animation.Frame) error{InvalidGif}!void {
        m.width = @max(m.width, first.left + first.width);
        m.height = @max(m.height, first.top + first.height);
        if (first.width == 0 or first.height == 0 or @as(u64, m.width) * m.height > max_pixels) return error.InvalidGif;
    }
};

pub fn decode(gpa: Allocator, data: []const u8) Error!Bitmap {
    var m: Movie = try .init(data);
    const frame, const source = try m.next();
    try m.widen(frame);
    const pixels = try source.decode(gpa, frame.width, frame.height);
    if (frame.width == m.width and frame.height == m.height) return .{ .width = m.width, .height = m.height, .pixels = pixels };
    defer gpa.free(pixels);
    const all = try gpa.alloc(u32, @as(usize, m.width) * m.height);
    @memset(all, 0);
    const bitmap: Bitmap = .{ .width = m.width, .height = m.height, .pixels = all };
    frame.place(bitmap, pixels);
    return bitmap;
}

pub fn animation(arena: Allocator, data: []const u8) Allocator.Error!?Animation {
    var m = Movie.init(data) catch return null;
    var frames: std.ArrayList(Animation.Frame) = .empty;
    var sources: std.ArrayList(Source) = .empty;
    while (frames.items.len < Animation.max_frames) {
        const frame, const source = m.next() catch break;
        if (frames.items.len == 0) m.widen(frame) catch return null;
        try frames.append(arena, frame);
        try sources.append(arena, source);
        m.skipImage() catch break;
    }
    return .init(m.width, m.height, frames.items, .{ .gif = sources.items }, m.plays);
}

const Rows = struct {
    height: usize,
    step: usize,
    interlaced: bool,
    at: usize = 0,

    fn next(r: *Rows) usize {
        defer r.at += r.step;
        while (r.interlaced and r.at >= r.height) {
            if (r.at % 8 == 0) {
                r.at = 4;
            } else {
                r.step /= 2;
                r.at = r.step / 2;
            }
        }
        return r.at;
    }
};

fn unpack(r: *Reader, out: []u8) Error!usize {
    const size = (try r.take(1))[0];
    if (size < 1 or size > 8) return error.InvalidGif;
    const clear = @as(u16, 1) << @intCast(size);
    var prefix: [max_codes]u16 = undefined;
    var suffix: [max_codes]u8 = undefined;
    var lengths: [max_codes]u16 = undefined;
    for (0..clear) |i| {
        suffix[i] = @intCast(i);
        lengths[i] = 1;
    }
    var codes: Codes = .{ .reader = r };
    var width: u4 = @intCast(size + 1);
    var used = clear + 2;
    var previous: ?u16 = null;
    var at: usize = 0;
    while (at < out.len) {
        const code = codes.next(width) orelse break;
        if (code == clear) {
            width = @intCast(size + 1);
            used = clear + 2;
            previous = null;
            continue;
        }
        if (code == clear + 1) break;
        const last = previous orelse {
            if (code > clear) break;
            out[at] = @intCast(code);
            at += 1;
            previous = code;
            continue;
        };
        if (code > used or (code == used and used == max_codes)) break;
        const is_new = code == used;
        const source = if (is_new) last else code;
        const len = lengths[source];
        var walk = source;
        var i: usize = len;
        while (i > 0) {
            i -= 1;
            if (at + i < out.len) out[at + i] = suffix[walk];
            if (i > 0) walk = prefix[walk];
        }
        const first = suffix[walk];
        at += len;
        if (is_new) {
            if (at < out.len) out[at] = first;
            at += 1;
        }
        if (used < max_codes) {
            prefix[used] = last;
            suffix[used] = first;
            lengths[used] = lengths[last] + 1;
            used += 1;
            if (used < max_codes and used == @as(u16, 1) << width) width += 1;
        }
        previous = code;
    }
    return @min(at, out.len);
}

const sample = "GIF89a\x0a\x00\x0a\x00\x91\x00\x00\xff\xff\xff\xff\x00\x00\x00\x00\xff\x00\x00\x00\x21\xf9\x04\x00\x00\x00\x00\x00" ++
    "\x2c\x00\x00\x00\x00\x0a\x00\x0a\x00\x00\x02\x16\x8c\x2d\x99\x87\x2a\x1c\xdc\x33\xa0\x02\x75\xec\x95\xfa\xa8\xde\x60\x8c\x04\x91\x4c\x01\x00\x3b";

fn expectRows(data: []const u8, rows: []const *const [10]u8) !void {
    const gpa = std.testing.allocator;
    const b = try decode(gpa, data);
    defer gpa.free(b.pixels);
    try std.testing.expectEqual(rows.len, b.height);
    for (rows, 0..) |row, y| for (row, 0..) |c, x| {
        const want: u32 = switch (c) {
            'w' => 0xFFFFFFFF,
            'r' => 0xFFFF0000,
            'b' => 0xFF0000FF,
            else => 0,
        };
        try std.testing.expectEqual(want, b.pixels[y * b.width + x]);
    };
}

test "plain, transparent, interlaced and cut short" {
    const a = "rrrrrbbbbb";
    const b = "rrrwwwwbbb";
    const c = "bbbwwwwrrr";
    const d = "bbbbbrrrrr";
    try expectRows(sample, &.{ a, a, a, b, b, c, c, d, d, d });

    var changed = sample.*;
    changed[28] = 1;
    try expectRows(&changed, &.{ a, a, a, "rrr....bbb", "rrr....bbb", "bbb....rrr", "bbb....rrr", d, d, d });

    changed = sample.*;
    changed[42] = 0x40;
    try expectRows(&changed, &.{ a, c, b, c, a, d, b, d, a, d });

    const gpa = std.testing.allocator;
    const cut = try decode(gpa, sample[0 .. sample.len - 14]);
    defer gpa.free(cut.pixels);
    try std.testing.expectEqual(0xFFFF0000, cut.pixels[0]);
    try std.testing.expectEqual(0, cut.pixels[99]);
}

test "random data never crashes the decoder" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    for (0..2000) |_| {
        var data: [44 + 600]u8 = undefined;
        @memcpy(data[0..44], sample[0..44]);
        random.bytes(data[44..]);
        data[43] = random.intRangeAtMost(u8, 0, 9);
        data[37] = random.int(u8);
        data[42] = random.int(u8);
        for (0..random.uintLessThan(usize, 3)) |_| data[10 + random.uintLessThan(usize, 28)] = random.int(u8);
        const b = decode(gpa, data[0..random.uintAtMost(usize, data.len)]) catch |err| if (err == error.OutOfMemory) return err else continue;
        gpa.free(b.pixels);
    }
}
