const std = @import("std");
const Allocator = std.mem.Allocator;
const Header = std.http.Header;

pub const Error = error{InvalidHeaderBlock} || Allocator.Error;

pub const max_table_size = 4096;
const max_list_size = 256 << 10;
const entry_overhead = 32;

const static_table = [_]Header{
    .{ .name = ":authority", .value = "" },
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":method", .value = "POST" },
    .{ .name = ":path", .value = "/" },
    .{ .name = ":path", .value = "/index.html" },
    .{ .name = ":scheme", .value = "http" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":status", .value = "200" },
    .{ .name = ":status", .value = "204" },
    .{ .name = ":status", .value = "206" },
    .{ .name = ":status", .value = "304" },
    .{ .name = ":status", .value = "400" },
    .{ .name = ":status", .value = "404" },
    .{ .name = ":status", .value = "500" },
    .{ .name = "accept-charset", .value = "" },
    .{ .name = "accept-encoding", .value = "gzip, deflate" },
    .{ .name = "accept-language", .value = "" },
    .{ .name = "accept-ranges", .value = "" },
    .{ .name = "accept", .value = "" },
    .{ .name = "access-control-allow-origin", .value = "" },
    .{ .name = "age", .value = "" },
    .{ .name = "allow", .value = "" },
    .{ .name = "authorization", .value = "" },
    .{ .name = "cache-control", .value = "" },
    .{ .name = "content-disposition", .value = "" },
    .{ .name = "content-encoding", .value = "" },
    .{ .name = "content-language", .value = "" },
    .{ .name = "content-length", .value = "" },
    .{ .name = "content-location", .value = "" },
    .{ .name = "content-range", .value = "" },
    .{ .name = "content-type", .value = "" },
    .{ .name = "cookie", .value = "" },
    .{ .name = "date", .value = "" },
    .{ .name = "etag", .value = "" },
    .{ .name = "expect", .value = "" },
    .{ .name = "expires", .value = "" },
    .{ .name = "from", .value = "" },
    .{ .name = "host", .value = "" },
    .{ .name = "if-match", .value = "" },
    .{ .name = "if-modified-since", .value = "" },
    .{ .name = "if-none-match", .value = "" },
    .{ .name = "if-range", .value = "" },
    .{ .name = "if-unmodified-since", .value = "" },
    .{ .name = "last-modified", .value = "" },
    .{ .name = "link", .value = "" },
    .{ .name = "location", .value = "" },
    .{ .name = "max-forwards", .value = "" },
    .{ .name = "proxy-authenticate", .value = "" },
    .{ .name = "proxy-authorization", .value = "" },
    .{ .name = "range", .value = "" },
    .{ .name = "referer", .value = "" },
    .{ .name = "refresh", .value = "" },
    .{ .name = "retry-after", .value = "" },
    .{ .name = "server", .value = "" },
    .{ .name = "set-cookie", .value = "" },
    .{ .name = "strict-transport-security", .value = "" },
    .{ .name = "transfer-encoding", .value = "" },
    .{ .name = "user-agent", .value = "" },
    .{ .name = "vary", .value = "" },
    .{ .name = "via", .value = "" },
    .{ .name = "www-authenticate", .value = "" },
};

const code_lengths = [257]u8{
    13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28,
    28, 28, 28, 28, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28,
    6,  10, 10, 12, 13, 6,  8,  11, 10, 10, 8,  11, 8,  6,  6,  6,
    5,  5,  5,  6,  6,  6,  6,  6,  6,  6,  7,  8,  15, 6,  12, 10,
    13, 6,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,
    7,  7,  7,  7,  7,  7,  7,  7,  8,  7,  8,  13, 19, 13, 14, 6,
    15, 5,  6,  5,  6,  5,  6,  6,  6,  5,  7,  7,  6,  6,  6,  5,
    6,  7,  6,  5,  5,  6,  7,  7,  7,  7,  7,  15, 11, 14, 13, 28,
    20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23, 23, 23, 24, 23,
    24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24,
    22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23,
    21, 21, 22, 21, 23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23,
    26, 26, 20, 19, 22, 23, 22, 25, 26, 26, 26, 27, 27, 26, 24, 25,
    19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26, 28, 27, 27, 27,
    20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23,
    26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26,
    30,
};

const Group = struct { first: u32 = 0, count: u32 = 0, offset: u32 = 0 };

const huffman: struct { groups: [31]Group, symbols: [257]u16 } = blk: {
    @setEvalBranchQuota(20000);
    var groups: [31]Group = @splat(.{});
    var symbols: [257]u16 = undefined;
    var code: u32 = 0;
    var n: u32 = 0;
    for (1..31) |length| {
        code <<= 1;
        groups[length] = .{ .first = code, .offset = n };
        for (code_lengths, 0..) |l, symbol| if (l == length) {
            symbols[n] = symbol;
            n += 1;
            code += 1;
        };
        groups[length].count = n - groups[length].offset;
    }
    if (code != 1 << 30) @compileError("the Huffman code is incomplete");
    break :blk .{ .groups = groups, .symbols = symbols };
};

fn decodeHuffman(arena: Allocator, data: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, data.len * 8 / 5);
    var code: u32 = 0;
    var length: usize = 0;
    for (data) |byte| for (0..8) |i| {
        code = code << 1 | (byte >> @intCast(7 - i) & 1);
        length += 1;
        if (length > 30) return error.InvalidHeaderBlock;
        const group = huffman.groups[length];
        const index = code -% group.first;
        if (index >= group.count) continue;
        const symbol = huffman.symbols[group.offset + index];
        if (symbol == 256) return error.InvalidHeaderBlock;
        out.appendAssumeCapacity(@intCast(symbol));
        code = 0;
        length = 0;
    };
    if (length > 7 or code != (@as(u32, 1) << @intCast(length)) - 1) return error.InvalidHeaderBlock;
    return out.items;
}

pub const Decoder = struct {
    gpa: Allocator,
    entries: std.ArrayList(Header) = .empty,
    size: usize = 0,
    capacity: usize = max_table_size,

    pub fn deinit(d: *Decoder) void {
        for (d.entries.items) |e| d.free(e);
        d.entries.deinit(d.gpa);
    }

    pub fn decode(d: *Decoder, arena: Allocator, block: []const u8) Error![]const Header {
        var out: std.ArrayList(Header) = .empty;
        var total: usize = 0;
        var c: Cursor = .{ .data = block };
        while (c.data.len > 0) {
            const byte = c.data[0];
            const header: Header = if (byte & 0x80 != 0)
                try d.copy(arena, try c.int(7))
            else if (byte & 0xE0 == 0x20) {
                const size = try c.int(5);
                if (size > max_table_size or out.items.len > 0) return error.InvalidHeaderBlock;
                d.capacity = size;
                d.evict(0);
                continue;
            } else literal: {
                const is_indexed = byte & 0x40 != 0;
                const index = try c.int(if (is_indexed) 6 else 4);
                const name = if (index == 0) try c.string(arena) else (try d.copy(arena, index)).name;
                const header: Header = .{ .name = name, .value = try c.string(arena) };
                if (is_indexed) try d.insert(header);
                break :literal header;
            };
            total += header.name.len + header.value.len + entry_overhead;
            if (total > max_list_size) return error.InvalidHeaderBlock;
            try out.append(arena, header);
        }
        return out.items;
    }

    fn copy(d: *const Decoder, arena: Allocator, index: usize) Error!Header {
        if (index == 0) return error.InvalidHeaderBlock;
        if (index <= static_table.len) return static_table[index - 1];
        const back = index - static_table.len;
        if (back > d.entries.items.len) return error.InvalidHeaderBlock;
        const e = d.entries.items[d.entries.items.len - back];
        return .{ .name = try arena.dupe(u8, e.name), .value = try arena.dupe(u8, e.value) };
    }

    fn insert(d: *Decoder, header: Header) Allocator.Error!void {
        const size = header.name.len + header.value.len + entry_overhead;
        d.evict(size);
        if (size > d.capacity) return;
        const name = try d.gpa.dupe(u8, header.name);
        errdefer d.gpa.free(name);
        const value = try d.gpa.dupe(u8, header.value);
        errdefer d.gpa.free(value);
        try d.entries.append(d.gpa, .{ .name = name, .value = value });
        d.size += size;
    }

    fn evict(d: *Decoder, wanted: usize) void {
        var n: usize = 0;
        while (n < d.entries.items.len and d.size + wanted > d.capacity) : (n += 1) {
            const e = d.entries.items[n];
            d.size -= e.name.len + e.value.len + entry_overhead;
            d.free(e);
        }
        d.entries.replaceRangeAssumeCapacity(0, n, &.{});
    }

    fn free(d: *Decoder, e: Header) void {
        d.gpa.free(e.name);
        d.gpa.free(e.value);
    }
};

const Cursor = struct {
    data: []const u8,

    fn byte(c: *Cursor) Error!u8 {
        if (c.data.len == 0) return error.InvalidHeaderBlock;
        defer c.data = c.data[1..];
        return c.data[0];
    }

    fn int(c: *Cursor, bits: u3) Error!usize {
        const mask = (@as(u8, 1) << bits) - 1;
        var value: usize = try c.byte() & mask;
        if (value < mask) return value;
        var shift: u6 = 0;
        while (shift <= 21) : (shift += 7) {
            const b = try c.byte();
            value += @as(usize, b & 0x7F) << shift;
            if (b & 0x80 == 0) return value;
        }
        return error.InvalidHeaderBlock;
    }

    fn string(c: *Cursor, arena: Allocator) Error![]const u8 {
        const is_huffman = c.data.len > 0 and c.data[0] & 0x80 != 0;
        const len = try c.int(7);
        if (len > c.data.len) return error.InvalidHeaderBlock;
        defer c.data = c.data[len..];
        return if (is_huffman) decodeHuffman(arena, c.data[0..len]) else arena.dupe(u8, c.data[0..len]);
    }
};

pub fn encodeTableSize(out: *std.ArrayList(u8), arena: Allocator, size: usize) Allocator.Error!void {
    try encodeInt(out, arena, 0x20, 5, size);
}

pub fn encode(out: *std.ArrayList(u8), arena: Allocator, header: Header) Allocator.Error!void {
    var name_index: usize = 0;
    for (static_table, 1..) |entry, i| if (std.mem.eql(u8, entry.name, header.name)) {
        if (std.mem.eql(u8, entry.value, header.value)) return encodeInt(out, arena, 0x80, 7, i);
        if (name_index == 0) name_index = i;
    };
    const is_secret = std.mem.eql(u8, header.name, "cookie") or std.mem.eql(u8, header.name, "authorization");
    try encodeInt(out, arena, if (is_secret) 0x10 else 0, 4, name_index);
    if (name_index == 0) try encodeString(out, arena, header.name);
    try encodeString(out, arena, header.value);
}

fn encodeString(out: *std.ArrayList(u8), arena: Allocator, text: []const u8) Allocator.Error!void {
    try encodeInt(out, arena, 0, 7, text.len);
    try out.appendSlice(arena, text);
}

fn encodeInt(out: *std.ArrayList(u8), arena: Allocator, flags: u8, bits: u3, value: usize) Allocator.Error!void {
    const mask = (@as(u8, 1) << bits) - 1;
    if (value < mask) return out.append(arena, flags | @as(u8, @intCast(value)));
    try out.append(arena, flags | mask);
    var rest = value - mask;
    while (rest >= 0x80) : (rest >>= 7) try out.append(arena, @as(u8, @truncate(rest)) | 0x80);
    try out.append(arena, @intCast(rest));
}

fn expectBlock(d: *Decoder, hex: []const u8, wanted: []const Header, size: usize) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [256]u8 = undefined;
    const got = try d.decode(arena.allocator(), try std.fmt.hexToBytes(&buffer, hex));
    try std.testing.expectEqual(wanted.len, got.len);
    for (wanted, got) |w, g| {
        try std.testing.expectEqualStrings(w.name, g.name);
        try std.testing.expectEqualStrings(w.value, g.value);
    }
    try std.testing.expectEqual(size, d.size);
}

test "responses from RFC 7541 C.6, with Huffman coding and eviction" {
    var d: Decoder = .{ .gpa = std.testing.allocator, .capacity = 256 };
    defer d.deinit();
    const date: Header = .{ .name = "date", .value = "Mon, 21 Oct 2013 20:13:21 GMT" };
    const location: Header = .{ .name = "location", .value = "https://www.example.com" };
    const private: Header = .{ .name = "cache-control", .value = "private" };
    try expectBlock(&d, "488264025885aec3771a4b6196d07abe941054d444a8200595040b8166e082a62d1bff6e919d29ad171863c78f0b97c8e9ae82ae43d3", &.{ .{ .name = ":status", .value = "302" }, private, date, location }, 222);
    try expectBlock(&d, "4883640effc1c0bf", &.{ .{ .name = ":status", .value = "307" }, private, date, location }, 222);
    try expectBlock(&d, "88c16196d07abe941054d444a8200595040b8166e084a62d1bffc05a839bd9ab77ad94e7821dd7f2e6c7b335dfdfcd5b3960d5af27087f3672c1ab270fb5291f9587316065c003ed4ee5b1063d5007", &.{
        .{ .name = ":status", .value = "200" },
        private,
        .{ .name = "date", .value = "Mon, 21 Oct 2013 20:13:22 GMT" },
        location,
        .{ .name = "content-encoding", .value = "gzip" },
        .{ .name = "set-cookie", .value = "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1" },
    }, 215);
}

test "what is encoded decodes to the same, and damaged blocks do not crash" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const headers = [_]Header{
        .{ .name = ":method", .value = "GET" },
        .{ .name = ":path", .value = "/x?y" },
        .{ .name = "cookie", .value = "a=1" },
        .{ .name = "x-long", .value = &@as([5000]u8, @splat('v')) },
        .{ .name = "x-empty", .value = "" },
    };
    var block: std.ArrayList(u8) = .empty;
    try encodeTableSize(&block, a, 0);
    for (headers) |h| try encode(&block, a, h);
    var d: Decoder = .{ .gpa = std.testing.allocator };
    defer d.deinit();
    const got = try d.decode(a, block.items);
    try std.testing.expectEqual(headers.len, got.len);
    for (headers, got) |w, g| {
        try std.testing.expectEqualStrings(w.name, g.name);
        try std.testing.expectEqualStrings(w.value, g.value);
    }

    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for (0..3000) |_| {
        var noise: [40]u8 = undefined;
        r.bytes(&noise);
        _ = d.decode(a, noise[0..r.uintAtMost(usize, noise.len)]) catch {};
        try std.testing.expect(d.size <= max_table_size);
    }
}
