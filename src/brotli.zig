const std = @import("std");
const Allocator = std.mem.Allocator;

const dictionary = @embedFile("brotli_dictionary.bin");
const word_bits = [25]u5{ 0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5 };

pub const Error = error{ InvalidBrotli, OutOfMemory };

const Extra = struct { u32, u5 };
const insert_lengths = [24]Extra{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 }, .{ 4, 0 }, .{ 5, 0 }, .{ 6, 1 }, .{ 8, 1 }, .{ 10, 2 }, .{ 14, 2 }, .{ 18, 3 }, .{ 26, 3 }, .{ 34, 4 }, .{ 50, 4 }, .{ 66, 5 }, .{ 98, 5 }, .{ 130, 6 }, .{ 194, 7 }, .{ 322, 8 }, .{ 578, 9 }, .{ 1090, 10 }, .{ 2114, 12 }, .{ 6210, 14 }, .{ 22594, 24 } };
const copy_lengths = [24]Extra{ .{ 2, 0 }, .{ 3, 0 }, .{ 4, 0 }, .{ 5, 0 }, .{ 6, 0 }, .{ 7, 0 }, .{ 8, 0 }, .{ 9, 0 }, .{ 10, 1 }, .{ 12, 1 }, .{ 14, 2 }, .{ 18, 2 }, .{ 22, 3 }, .{ 30, 3 }, .{ 38, 4 }, .{ 54, 4 }, .{ 70, 5 }, .{ 102, 5 }, .{ 134, 6 }, .{ 198, 7 }, .{ 326, 8 }, .{ 582, 9 }, .{ 1094, 10 }, .{ 2118, 24 } };
const block_lengths = [26]Extra{ .{ 1, 2 }, .{ 5, 2 }, .{ 9, 2 }, .{ 13, 2 }, .{ 17, 3 }, .{ 25, 3 }, .{ 33, 3 }, .{ 41, 3 }, .{ 49, 4 }, .{ 65, 4 }, .{ 81, 4 }, .{ 97, 4 }, .{ 113, 5 }, .{ 145, 5 }, .{ 177, 5 }, .{ 209, 5 }, .{ 241, 6 }, .{ 305, 6 }, .{ 369, 7 }, .{ 497, 8 }, .{ 753, 9 }, .{ 1265, 10 }, .{ 2289, 11 }, .{ 4337, 12 }, .{ 8433, 13 }, .{ 16625, 24 } };
const insert_bases = [11]u8{ 0, 0, 0, 0, 8, 8, 0, 16, 8, 16, 16 };
const copy_bases = [11]u8{ 0, 8, 0, 8, 0, 8, 16, 0, 16, 8, 16 };

const utf8_last: [256]u8 = blk: {
    const low = [128]u8{
        0,  0,  0,  0,  0,  0,  0,  0,  0,  4,  4,  0,  0,  4,  0,  0,
        0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,
        8,  12, 16, 12, 12, 20, 12, 16, 24, 28, 12, 12, 32, 12, 36, 12,
        44, 44, 44, 44, 44, 44, 44, 44, 44, 44, 32, 32, 24, 40, 28, 12,
        12, 48, 52, 52, 52, 48, 52, 52, 52, 48, 52, 52, 52, 52, 52, 48,
        52, 52, 52, 52, 52, 48, 52, 52, 52, 52, 52, 24, 12, 28, 12, 12,
        12, 56, 60, 60, 60, 56, 60, 60, 60, 56, 60, 60, 60, 60, 60, 56,
        60, 60, 60, 60, 60, 56, 60, 60, 60, 60, 60, 24, 12, 28, 12, 0,
    };
    var out: [256]u8 = undefined;
    for (&out, 0..) |*o, i| o.* = if (i < 128) low[i] else (i & 1) + if (i < 192) 0 else 2;
    break :blk out;
};

fn utf8Before(c: u8) u8 {
    return switch (c) {
        0...0x20, 0x7F...0xDF => 0,
        'a'...'z' => 3,
        '0'...'9', 'A'...'Z', 0xE0...0xFF => 2,
        else => 1,
    };
}

fn signedClass(c: u8) u8 {
    return switch (c) {
        0 => 0,
        1...15 => 1,
        16...63 => 2,
        64...127 => 3,
        128...191 => 4,
        192...239 => 5,
        240...254 => 6,
        255 => 7,
    };
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn peek(r: *const Reader) u32 {
        const at = r.pos >> 3;
        var word: u64 = 0;
        if (at + 8 <= r.bytes.len) {
            word = std.mem.readInt(u64, r.bytes[at..][0..8], .little);
        } else if (at < r.bytes.len) for (r.bytes[at..], 0..) |c, i| {
            word |= @as(u64, c) << @intCast(i * 8);
        };
        return @truncate(word >> @intCast(r.pos & 7));
    }

    fn skip(r: *Reader, n: usize) Error!void {
        r.pos += n;
        if (r.pos > r.bytes.len * 8) return error.InvalidBrotli;
    }

    fn bits(r: *Reader, n: u5) Error!u32 {
        const v = r.peek() & ((@as(u32, 1) << n) - 1);
        try r.skip(n);
        return v;
    }

    fn extra(r: *Reader, e: Extra) Error!u32 {
        return e[0] + try r.bits(e[1]);
    }

    fn take(r: *Reader, n: usize) Error![]const u8 {
        const at = (r.pos + 7) >> 3;
        if (at > r.bytes.len or n > r.bytes.len - at) return error.InvalidBrotli;
        r.pos = (at + n) * 8;
        return r.bytes[at..][0..n];
    }
};

const Code = struct {
    const direct = 9;
    const Entry = struct { symbol: u16 = 0, len: u8 = 0 };

    table: [1 << direct]Entry = @splat(.{}),
    counts: [16]u16 = @splat(0),
    symbols: []const u16 = &.{},
    single: ?u16 = null,

    fn init(a: Allocator, lengths: []const u8) Error!Code {
        var c: Code = .{};
        for (lengths) |l| c.counts[l] += 1;
        c.counts[0] = 0;
        var offsets: [17]u16 = @splat(0);
        for (c.counts, 0..) |n, i| offsets[i + 1] = offsets[i] + n;
        const symbols = try a.alloc(u16, offsets[16]);
        for (lengths, 0..) |l, i| if (l != 0) {
            symbols[offsets[l]] = @intCast(i);
            offsets[l] += 1;
        };
        c.symbols = symbols;
        if (symbols.len == 1) {
            c.single = symbols[0];
            return c;
        }
        var code: u32 = 0;
        var at: usize = 0;
        for (1..direct + 1) |len| {
            code <<= 1;
            for (0..c.counts[len]) |_| {
                if (code >= @as(u32, 1) << @intCast(len)) return error.InvalidBrotli;
                var i: usize = @bitReverse(@as(u16, @intCast(code))) >> @intCast(16 - len);
                while (i < c.table.len) : (i += @as(usize, 1) << @intCast(len)) c.table[i] = .{ .symbol = symbols[at], .len = @intCast(len) };
                code += 1;
                at += 1;
            }
        }
        return c;
    }

    fn read(c: *const Code, r: *Reader) Error!u16 {
        if (c.single) |s| return s;
        const word = r.peek();
        const entry = c.table[word & (c.table.len - 1)];
        if (entry.len != 0) {
            try r.skip(entry.len);
            return entry.symbol;
        }
        var code: u32 = 0;
        var first: u32 = 0;
        var index: u32 = 0;
        for (1..16) |len| {
            code |= (word >> @intCast(len - 1)) & 1;
            const n = c.counts[len];
            if (code < first + n) {
                try r.skip(len);
                return c.symbols[index + code - first];
            }
            index += n;
            first = (first + n) << 1;
            code <<= 1;
        }
        return error.InvalidBrotli;
    }

    fn parse(a: Allocator, r: *Reader, size: u32) Error!Code {
        const lengths = try a.alloc(u8, size);
        @memset(lengths, 0);
        const skipped = try r.bits(2);
        if (skipped == 1) {
            const count = try r.bits(2) + 1;
            const width: u5 = @intCast(32 - @clz(size - 1));
            var symbols: [4]u32 = undefined;
            for (symbols[0..count], 0..) |*s, i| {
                s.* = try r.bits(width);
                if (s.* >= size or std.mem.findScalar(u32, symbols[0..i], s.*) != null) return error.InvalidBrotli;
            }
            const shape: [4]u8 = switch (count) {
                1 => .{ 1, 0, 0, 0 },
                2 => .{ 1, 1, 0, 0 },
                3 => .{ 1, 2, 2, 0 },
                else => if (try r.bits(1) == 0) .{ 2, 2, 2, 2 } else .{ 1, 2, 3, 3 },
            };
            for (symbols[0..count], shape[0..count]) |s, l| lengths[s] = l;
            return .init(a, lengths);
        }
        const order = [18]u8{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
        const widths = [16]u8{ 2, 2, 2, 3, 2, 2, 2, 4, 2, 2, 2, 3, 2, 2, 2, 4 };
        const values = [16]u8{ 0, 4, 3, 2, 0, 4, 3, 1, 0, 4, 3, 2, 0, 4, 3, 5 };
        var inner: [18]u8 = @splat(0);
        var space: i32 = 32;
        var used: u32 = 0;
        for (order[skipped..]) |o| {
            const p = r.peek() & 15;
            try r.skip(widths[p]);
            inner[o] = values[p];
            if (values[p] == 0) continue;
            used += 1;
            space -= @as(i32, 32) >> @intCast(values[p]);
            if (space <= 0) break;
        }
        if (space != 0 and used != 1) return error.InvalidBrotli;
        const code: Code = try .init(a, &inner);
        space = 32768;
        var at: u32 = 0;
        var previous: u8 = 8;
        var repeat: u32 = 0;
        var repeated: u8 = 0;
        while (at < size and space > 0) {
            const symbol = try code.read(r);
            if (symbol < 16) {
                repeat = 0;
                lengths[at] = @intCast(symbol);
                at += 1;
                if (symbol != 0) {
                    previous = @intCast(symbol);
                    space -= @as(i32, 32768) >> @intCast(symbol);
                }
                continue;
            }
            const width: u5 = @intCast(symbol - 14);
            const len = if (symbol == 16) previous else 0;
            if (repeated != len) repeat = 0;
            repeated = len;
            const before = repeat;
            if (repeat > 0) repeat = (repeat - 2) << width;
            repeat += try r.bits(width) + 3;
            const n = repeat - before;
            if (n > size - at) return error.InvalidBrotli;
            @memset(lengths[at..][0..n], len);
            at += n;
            if (len != 0) space -= @intCast(n << @intCast(15 - len));
        }
        if (space != 0) return error.InvalidBrotli;
        return .init(a, lengths);
    }
};

fn readCount(r: *Reader) Error!u32 {
    if (try r.bits(1) == 0) return 1;
    const n: u5 = @intCast(try r.bits(3));
    return (@as(u32, 1) << n) + 1 + try r.bits(n);
}

const Blocks = struct {
    types: u32,
    type_code: Code = .{},
    length_code: Code = .{},
    current: u32 = 0,
    previous: u32 = 1,
    left: u32 = 1 << 28,

    fn init(a: Allocator, r: *Reader) Error!Blocks {
        var b: Blocks = .{ .types = try readCount(r) };
        if (b.types < 2) return b;
        b.type_code = try .parse(a, r, b.types + 2);
        b.length_code = try .parse(a, r, 26);
        b.left = try r.extra(block_lengths[try b.length_code.read(r)]);
        return b;
    }

    fn step(b: *Blocks, r: *Reader) Error!void {
        if (b.left == 0) {
            if (b.types < 2) return error.InvalidBrotli;
            const symbol = try b.type_code.read(r);
            var next = switch (symbol) {
                0 => b.previous,
                1 => b.current + 1,
                else => symbol - 2,
            };
            if (next >= b.types) next -= b.types;
            b.previous = b.current;
            b.current = next;
            b.left = try r.extra(block_lengths[try b.length_code.read(r)]);
        }
        b.left -= 1;
    }
};

const ContextMap = struct {
    trees: u32,
    map: []u8,

    fn init(a: Allocator, r: *Reader, size: u32) Error!ContextMap {
        const m: ContextMap = .{ .trees = try readCount(r), .map = try a.alloc(u8, size) };
        @memset(m.map, 0);
        if (m.trees < 2) return m;
        const longest = if (try r.bits(1) == 0) 0 else try r.bits(4) + 1;
        const code: Code = try .parse(a, r, m.trees + longest);
        var at: u32 = 0;
        while (at < size) {
            const symbol = try code.read(r);
            if (symbol == 0 or symbol > longest) {
                m.map[at] = if (symbol == 0) 0 else @intCast(symbol - longest);
                at += 1;
                continue;
            }
            const n = (@as(u32, 1) << @intCast(symbol)) + try r.bits(@intCast(symbol));
            if (n > size - at) return error.InvalidBrotli;
            at += n;
        }
        if (try r.bits(1) == 1) {
            var recent: [256]u8 = undefined;
            for (&recent, 0..) |*x, i| x.* = @intCast(i);
            for (m.map) |*v| {
                const i = v.*;
                v.* = recent[i];
                std.mem.copyBackwards(u8, recent[1 .. @as(usize, i) + 1], recent[0..i]);
                recent[0] = v.*;
            }
        }
        return m;
    }
};

pub fn decode(gpa: Allocator, input: []const u8, limit: usize) Error![]u8 {
    var r: Reader = .{ .bytes = input };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const window_bits: u5 = blk: {
        if (try r.bits(1) == 0) break :blk 16;
        const n = try r.bits(3);
        if (n != 0) break :blk @intCast(17 + n);
        const m = try r.bits(3);
        if (m == 1) return error.InvalidBrotli;
        break :blk if (m == 0) 17 else @intCast(8 + m);
    };
    const window = (@as(usize, 1) << window_bits) - 16;
    var recent = [4]usize{ 4, 11, 15, 16 };
    while (true) {
        const is_last = try r.bits(1) == 1;
        if (is_last and try r.bits(1) == 1) break;
        const nibbles = try r.bits(2);
        if (nibbles == 3) {
            if (try r.bits(1) != 0) return error.InvalidBrotli;
            const width: u5 = @intCast(try r.bits(2) * 8);
            const n = if (width == 0) 0 else try r.bits(width) + 1;
            _ = try r.take(n);
            if (is_last) break;
            continue;
        }
        const len = try r.bits(@intCast(16 + nibbles * 4)) + 1;
        if (len > limit - out.items.len) return error.InvalidBrotli;
        const is_plain = !is_last and try r.bits(1) == 1;
        if (is_plain) {
            try out.appendSlice(gpa, try r.take(len));
            continue;
        }
        _ = arena.reset(.retain_capacity);
        try block(arena.allocator(), gpa, &r, &out, out.items.len + len, window, &recent);
        if (is_last) break;
    }
    return out.toOwnedSlice(gpa);
}

fn block(a: Allocator, gpa: Allocator, r: *Reader, out: *std.ArrayList(u8), end: usize, window: usize, recent: *[4]usize) Error!void {
    var literal: Blocks = try .init(a, r);
    var command: Blocks = try .init(a, r);
    var distance: Blocks = try .init(a, r);
    const postfix: u5 = @intCast(try r.bits(2));
    const plain = try r.bits(4) << postfix;
    const modes = try a.alloc(u2, literal.types);
    for (modes) |*m| m.* = @intCast(try r.bits(2));
    const literal_map: ContextMap = try .init(a, r, literal.types * 64);
    const distance_map: ContextMap = try .init(a, r, distance.types * 4);
    const literal_codes = try a.alloc(Code, literal_map.trees);
    for (literal_codes) |*c| c.* = try .parse(a, r, 256);
    const command_codes = try a.alloc(Code, command.types);
    for (command_codes) |*c| c.* = try .parse(a, r, 704);
    const distance_codes = try a.alloc(Code, distance_map.trees);
    for (distance_codes) |*c| c.* = try .parse(a, r, 16 + plain + (@as(u32, 48) << postfix));

    while (out.items.len < end) {
        try command.step(r);
        const symbol = try command_codes[command.current].read(r);
        const insert = try r.extra(insert_lengths[insert_bases[symbol >> 6] + ((symbol >> 3) & 7)]);
        const copy = try r.extra(copy_lengths[copy_bases[symbol >> 6] + (symbol & 7)]);
        if (insert > end - out.items.len) return error.InvalidBrotli;
        try out.ensureUnusedCapacity(gpa, insert);
        for (0..insert) |_| {
            try literal.step(r);
            const n = out.items.len;
            const last = if (n > 0) out.items[n - 1] else 0;
            const before = if (n > 1) out.items[n - 2] else 0;
            const context = switch (modes[literal.current]) {
                0 => last & 63,
                1 => last >> 2,
                2 => utf8_last[last] | utf8Before(before),
                3 => signedClass(last) << 3 | signedClass(before),
            };
            const c = try literal_codes[literal_map.map[literal.current * 64 + context]].read(r);
            out.appendAssumeCapacity(@intCast(c));
        }
        if (out.items.len == end) break;

        var from: usize = recent[0];
        var is_new = false;
        if (symbol >= 128) {
            try distance.step(r);
            const code = try distance_codes[distance_map.map[distance.current * 4 + @min(copy, 5) - 2]].read(r);
            if (code < 16) {
                is_new = code != 0;
                const near = [16]struct { u8, i8 }{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 }, .{ 0, -1 }, .{ 0, 1 }, .{ 0, -2 }, .{ 0, 2 }, .{ 0, -3 }, .{ 0, 3 }, .{ 1, -1 }, .{ 1, 1 }, .{ 1, -2 }, .{ 1, 2 }, .{ 1, -3 }, .{ 1, 3 } };
                const value = @as(i64, @intCast(recent[near[code][0]])) + near[code][1];
                if (value <= 0) return error.InvalidBrotli;
                from = @intCast(value);
            } else {
                is_new = true;
                const x = code - 16;
                if (x < plain) from = x + 1 else {
                    const y = x - plain;
                    const width: u5 = @intCast(1 + (y >> (postfix + 1)));
                    const high = y >> postfix;
                    const low = y & ((@as(u32, 1) << postfix) - 1);
                    const offset = (@as(usize, 2 + (high & 1)) << width) - 4;
                    from = ((offset + try r.bits(width)) << postfix) + low + plain + 1;
                }
            }
        }
        const reach = @min(window, out.items.len);
        if (from > reach) {
            try appendWord(gpa, out, from - reach - 1, copy, end);
            continue;
        }
        if (is_new) {
            std.mem.copyBackwards(usize, recent[1..], recent[0..3]);
            recent[0] = from;
        }
        if (copy > end - out.items.len) return error.InvalidBrotli;
        try out.ensureUnusedCapacity(gpa, copy);
        for (0..copy) |_| out.appendAssumeCapacity(out.items[out.items.len - from]);
    }
}

fn appendWord(gpa: Allocator, out: *std.ArrayList(u8), id: usize, len: u32, end: usize) Error!void {
    if (len < 4 or len > 24) return error.InvalidBrotli;
    var start: usize = 0;
    for (4..len) |l| start += l << word_bits[l];
    const index = id & ((@as(usize, 1) << word_bits[len]) - 1);
    const which = id >> word_bits[len];
    if (which >= transforms.len) return error.InvalidBrotli;
    const t = transforms[which];
    var text = dictionary[start + index * len ..][0..len];
    if (t[1] >= 1 and t[1] <= 9) text = text[0 .. text.len - @min(t[1], text.len)];
    if (t[1] >= 12) text = text[@min(t[1] - 11, text.len)..];
    const total = affixes[t[0]].len + text.len + affixes[t[2]].len;
    if (total > end - out.items.len) return error.InvalidBrotli;
    try out.appendSlice(gpa, affixes[t[0]]);
    const at = out.items.len;
    try out.appendSlice(gpa, text);
    const placed = out.items[at..];
    if (t[1] == 10) _ = raise(placed) else if (t[1] == 11) {
        var i: usize = 0;
        while (i < placed.len) i += raise(placed[i..]);
    }
    try out.appendSlice(gpa, affixes[t[2]]);
}

fn raise(text: []u8) usize {
    if (text.len == 0) return 1;
    if (text[0] < 0xC0) {
        if (std.ascii.isLower(text[0])) text[0] ^= 32;
        return 1;
    }
    if (text[0] < 0xE0) {
        if (text.len > 1) text[1] ^= 32;
        return 2;
    }
    if (text.len > 2) text[2] ^= 5;
    return 3;
}

const affixes = [_][]const u8{ " ", ", ", " of the ", " of ", "s ", ".", " and ", " in ", "\x22", " to ", "\x22>", "\x0A", ". ", "]", " for ", " a ", " that ", "'", " with ", " from ", " by ", "(", ". The ", " on ", " as ", " is ", "ing ", "\x0A\x09", ":", "ed ", "=\x22", " at ", "ly ", ",", "='", ".com/", ". This ", " not ", "er ", "al ", "ful ", "ive ", "less ", "est ", "ize ", "\xC2\xA0", "ous ", " the ", "e ", "" };

const transforms = [121][3]u8{
    .{ 49, 0, 49 },
    .{ 49, 0, 0 },
    .{ 0, 0, 0 },
    .{ 49, 12, 49 },
    .{ 49, 10, 0 },
    .{ 49, 0, 47 },
    .{ 0, 0, 49 },
    .{ 4, 0, 0 },
    .{ 49, 0, 3 },
    .{ 49, 10, 49 },
    .{ 49, 0, 6 },
    .{ 49, 13, 49 },
    .{ 49, 1, 49 },
    .{ 1, 0, 0 },
    .{ 49, 0, 1 },
    .{ 0, 10, 0 },
    .{ 49, 0, 7 },
    .{ 49, 0, 9 },
    .{ 48, 0, 0 },
    .{ 49, 0, 8 },
    .{ 49, 0, 5 },
    .{ 49, 0, 10 },
    .{ 49, 0, 11 },
    .{ 49, 3, 49 },
    .{ 49, 0, 13 },
    .{ 49, 0, 14 },
    .{ 49, 14, 49 },
    .{ 49, 2, 49 },
    .{ 49, 0, 15 },
    .{ 49, 0, 16 },
    .{ 0, 10, 49 },
    .{ 49, 0, 12 },
    .{ 5, 0, 49 },
    .{ 0, 0, 1 },
    .{ 49, 15, 49 },
    .{ 49, 0, 18 },
    .{ 49, 0, 17 },
    .{ 49, 0, 19 },
    .{ 49, 0, 20 },
    .{ 49, 16, 49 },
    .{ 49, 17, 49 },
    .{ 47, 0, 49 },
    .{ 49, 4, 49 },
    .{ 49, 0, 22 },
    .{ 49, 11, 49 },
    .{ 49, 0, 23 },
    .{ 49, 0, 24 },
    .{ 49, 0, 25 },
    .{ 49, 7, 49 },
    .{ 49, 1, 26 },
    .{ 49, 0, 27 },
    .{ 49, 0, 28 },
    .{ 0, 0, 12 },
    .{ 49, 0, 29 },
    .{ 49, 20, 49 },
    .{ 49, 18, 49 },
    .{ 49, 6, 49 },
    .{ 49, 0, 21 },
    .{ 49, 10, 1 },
    .{ 49, 8, 49 },
    .{ 49, 0, 31 },
    .{ 49, 0, 32 },
    .{ 47, 0, 3 },
    .{ 49, 5, 49 },
    .{ 49, 9, 49 },
    .{ 0, 10, 1 },
    .{ 49, 10, 8 },
    .{ 5, 0, 21 },
    .{ 49, 11, 0 },
    .{ 49, 10, 10 },
    .{ 49, 0, 30 },
    .{ 0, 0, 5 },
    .{ 35, 0, 49 },
    .{ 47, 0, 2 },
    .{ 49, 10, 17 },
    .{ 49, 0, 36 },
    .{ 49, 0, 33 },
    .{ 5, 0, 0 },
    .{ 49, 10, 21 },
    .{ 49, 10, 5 },
    .{ 49, 0, 37 },
    .{ 0, 0, 30 },
    .{ 49, 0, 38 },
    .{ 0, 11, 0 },
    .{ 49, 0, 39 },
    .{ 0, 11, 49 },
    .{ 49, 0, 34 },
    .{ 49, 11, 8 },
    .{ 49, 10, 12 },
    .{ 0, 0, 21 },
    .{ 49, 0, 40 },
    .{ 0, 10, 12 },
    .{ 49, 0, 41 },
    .{ 49, 0, 42 },
    .{ 49, 11, 17 },
    .{ 49, 0, 43 },
    .{ 0, 10, 5 },
    .{ 49, 11, 10 },
    .{ 0, 0, 34 },
    .{ 49, 10, 33 },
    .{ 49, 0, 44 },
    .{ 49, 11, 5 },
    .{ 45, 0, 49 },
    .{ 0, 0, 33 },
    .{ 49, 10, 30 },
    .{ 49, 11, 30 },
    .{ 49, 0, 46 },
    .{ 49, 11, 1 },
    .{ 49, 10, 34 },
    .{ 0, 10, 33 },
    .{ 0, 11, 30 },
    .{ 0, 11, 1 },
    .{ 49, 11, 33 },
    .{ 49, 11, 21 },
    .{ 49, 11, 12 },
    .{ 0, 11, 5 },
    .{ 49, 11, 34 },
    .{ 0, 11, 12 },
    .{ 0, 10, 30 },
    .{ 0, 11, 34 },
    .{ 0, 10, 34 },
};

test "decodes text packed with dictionary words, and refuses damage" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const input = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fonts/text.br", gpa, .unlimited);
    defer gpa.free(input);
    const wanted = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fonts/text", gpa, .unlimited);
    defer gpa.free(wanted);
    const out = try decode(gpa, input, 1 << 20);
    defer gpa.free(out);
    try std.testing.expectEqualStrings(wanted, out);
    try std.testing.expectError(error.InvalidBrotli, decode(gpa, input, 100));
    for (0..input.len) |i| if (decode(gpa, input[0..i], 1 << 20)) |x| gpa.free(x) else |_| {};
}
