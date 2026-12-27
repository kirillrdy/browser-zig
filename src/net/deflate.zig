const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const flate = std.compress.flate;

pub const Error = error{ OutOfMemory, InvalidData, TooLong };

pub const tail = "\x00\x00\xff\xff";
const last_block = "\x03\x00";
const history_len = flate.history_len;

pub const Inflater = struct {
    history: std.ArrayList(u8) = .empty,

    pub fn deinit(f: *Inflater, gpa: Allocator) void {
        f.history.deinit(gpa);
    }

    pub fn inflate(f: *Inflater, gpa: Allocator, packed_bytes: []const u8, max: usize, keeps_history: bool) Error![]u8 {
        const input = try std.mem.concat(gpa, u8, &.{ packed_bytes, tail, last_block });
        defer gpa.free(input);
        var in: Io.Reader = .fixed(input);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        out.writer.writeAll(f.history.items) catch return error.OutOfMemory;
        const start = f.history.items.len;
        var stream: flate.Decompress = .init(&in, .raw, &.{});
        while (true) {
            const len = out.written().len - start;
            _ = stream.reader.stream(&out.writer, .limited(max - len + 1)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => return error.InvalidData,
            };
            if (out.written().len - start > max) return error.TooLong;
        }
        const all = out.written();
        if (keeps_history) try f.remember(gpa, all[all.len -| history_len..]);
        return gpa.dupe(u8, all[start..]);
    }

    fn remember(f: *Inflater, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        f.history.clearRetainingCapacity();
        try f.history.appendSlice(gpa, bytes);
    }
};

const length_bases = [_]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
const distance_bases = [_]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
const end_of_block = 256;
const min_match = 4;
const max_match = 258;
const hash_bits = 13;
const nowhere = std.math.maxInt(u32);

const Bits = struct {
    gpa: Allocator,
    out: *std.ArrayList(u8),
    held: u32 = 0,
    count: u5 = 0,

    fn put(b: *Bits, value: u32, len: u5) Allocator.Error!void {
        b.held |= value << b.count;
        b.count += len;
        while (b.count >= 8) : (b.count -= 8) {
            try b.out.append(b.gpa, @truncate(b.held));
            b.held >>= 8;
        }
    }

    fn symbol(b: *Bits, s: u16) Allocator.Error!void {
        switch (s) {
            0...143 => try b.put(@bitReverse(@as(u8, @intCast(0x30 + s))), 8),
            144...255 => try b.put(@bitReverse(@as(u9, @intCast(0x190 + s - 144))), 9),
            256...279 => try b.put(@bitReverse(@as(u7, @intCast(s - 256))), 7),
            else => try b.put(@bitReverse(@as(u8, @intCast(0xC0 + s - 280))), 8),
        }
    }

    fn match(b: *Bits, len: u16, distance: u16) Allocator.Error!void {
        const l = indexIn(&length_bases, len);
        try b.symbol(@intCast(257 + l));
        const length_extra: u5 = if (l < 8 or l == 28) 0 else @intCast((l - 4) / 4);
        try b.put(len - length_bases[l], length_extra);
        const d = indexIn(&distance_bases, distance);
        try b.put(@bitReverse(@as(u5, @intCast(d))), 5);
        try b.put(distance - distance_bases[d], if (d < 4) 0 else @intCast((d - 2) / 2));
    }

    fn alignToByte(b: *Bits) Allocator.Error!void {
        if (b.count > 0) try b.put(0, 8 - b.count);
    }
};

fn indexIn(bases: []const u16, value: u16) usize {
    var i = bases.len - 1;
    while (bases[i] > value) i -= 1;
    return i;
}

fn hash(bytes: *const [min_match]u8) usize {
    return (std.mem.readInt(u32, bytes, .little) *% 0x9E3779B1) >> (32 - hash_bits);
}

pub fn deflate(gpa: Allocator, out: *std.ArrayList(u8), bytes: []const u8, window_bits: u4) Allocator.Error!void {
    var bits: Bits = .{ .gpa = gpa, .out = out };
    try bits.put(0b010, 3);
    const window = @as(usize, 1) << window_bits;
    var heads: [1 << hash_bits]u32 = @splat(nowhere);
    var i: usize = 0;
    while (i < bytes.len) {
        const len, const distance = findMatch(bytes, i, &heads, window);
        if (len == 0) {
            try bits.symbol(bytes[i]);
            i += 1;
            continue;
        }
        try bits.match(@intCast(len), @intCast(distance));
        const end = i + len;
        i += 1;
        while (i < end) : (i += 1) if (i + min_match <= bytes.len) {
            heads[hash(bytes[i..][0..min_match])] = @intCast(i);
        };
    }
    try bits.symbol(end_of_block);
    try bits.put(0, 3);
    try bits.alignToByte();
}

fn findMatch(bytes: []const u8, at: usize, heads: *[1 << hash_bits]u32, window: usize) struct { usize, usize } {
    if (at + min_match > bytes.len) return .{ 0, 0 };
    const head = &heads[hash(bytes[at..][0..min_match])];
    const from = head.*;
    head.* = @intCast(at);
    if (from == nowhere or at - from > window) return .{ 0, 0 };
    const limit = @min(max_match, bytes.len - at);
    var len: usize = 0;
    while (len < limit and bytes[from + len] == bytes[at + len]) len += 1;
    return if (len < min_match) .{ 0, 0 } else .{ len, at - from };
}

const testing = std.testing;

fn roundTrip(f: *Inflater, bytes: []const u8, window_bits: u4) !usize {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try deflate(testing.allocator, &out, bytes, window_bits);
    const back = try f.inflate(testing.allocator, out.items, bytes.len, true);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, bytes, back);
    return out.items.len;
}

test "messages survive being packed" {
    var f: Inflater = .{};
    defer f.deinit(testing.allocator);
    const text = std.mem.asBytes(&@as([40][30]u8, @splat("{\"type\":\"cursor\",\"x\":1,\"y\":2},".*)));
    _ = try roundTrip(&f, "", 15);
    _ = try roundTrip(&f, "a", 15);
    try testing.expect(try roundTrip(&f, text, 15) < text.len / 10);
    try testing.expect(try roundTrip(&f, text, 8) < text.len / 10);
    try testing.expect(try roundTrip(&f, &@as([100_000]u8, @splat(7)), 9) < 1000);
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var bytes: [70_000]u8 = undefined;
    for (0..60) |round| {
        const n = random.uintLessThan(usize, bytes.len);
        const range = random.intRangeAtMost(u8, 1, 255);
        for (bytes[0..n]) |*b| b.* = random.uintLessThan(u8, range);
        _ = try roundTrip(&f, bytes[0..n], @intCast(8 + round % 8));
    }
}

test "the examples of RFC 7692 unpack" {
    var f: Inflater = .{};
    defer f.deinit(testing.allocator);
    for ([_][]const u8{
        "\xf2\x48\xcd\xc9\xc9\x07\x00",
        "\xf2\x00\x11\x00\x00",
        "\x00\x05\x00\xfa\xff\x48\x65\x6c\x6c\x6f\x00",
        "\xf3\x48\xcd\xc9\xc9\x07\x00\x00",
        "\xf2\x48\x05\x00\x00\x00\xff\xff\xca\xc9\xc9\x07\x00",
    }) |bytes| {
        const back = try f.inflate(testing.allocator, bytes, 5, true);
        defer testing.allocator.free(back);
        try testing.expectEqualStrings("Hello", back);
    }
    try testing.expectError(error.TooLong, f.inflate(testing.allocator, "\xf2\x48\xcd\xc9\xc9\x07\x00", 4, true));
    try testing.expectError(error.InvalidData, f.inflate(testing.allocator, "\xff\xff", 100, true));
    var fresh: Inflater = .{};
    try testing.expectError(error.InvalidData, fresh.inflate(testing.allocator, "\xf2\x00\x11\x00\x00", 5, true));
}

test "damaged messages are refused or unpack to something short" {
    var prng: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const random = prng.random();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try deflate(testing.allocator, &out, std.mem.asBytes(&@as([4][52]u8, @splat("to be or not to be, that is the question; to be sure".*))), 15);
    var f: Inflater = .{};
    defer f.deinit(testing.allocator);
    for (0..20_000) |_| {
        const bytes = try testing.allocator.dupe(u8, out.items[0..random.intRangeAtMost(usize, 0, out.items.len)]);
        defer testing.allocator.free(bytes);
        for (0..random.uintLessThan(usize, 4)) |_| if (bytes.len > 0) {
            bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8);
        };
        const back = f.inflate(testing.allocator, bytes, 1000, random.boolean()) catch continue;
        defer testing.allocator.free(back);
        try testing.expect(back.len <= 1000);
    }
}
