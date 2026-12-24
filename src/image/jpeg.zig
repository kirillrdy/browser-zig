const std = @import("std");
const Allocator = std.mem.Allocator;
const Bitmap = @import("png.zig").Bitmap;

pub const Error = error{InvalidJpeg} || Allocator.Error;

pub const signature = "\xff\xd8\xff";
const max_pixels = 1 << 27;

const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,  12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const fast_bits = 9;

const Huffman = struct {
    fast: [1 << fast_bits]u16 = @splat(0),
    max_code: [18]i32 = @splat(-1),
    offset: [17]i32 = @splat(0),
    symbols: [256]u8 = @splat(0),

    fn init(counts: *const [16]u8, symbols: []const u8) Error!Huffman {
        var h: Huffman = .{};
        @memcpy(h.symbols[0..symbols.len], symbols);
        var code: i32 = 0;
        var k: i32 = 0;
        for (counts, 1..) |count, length| {
            h.offset[length] = k - code;
            for (0..count) |_| {
                if (code >= @as(i32, 1) << @intCast(length)) return error.InvalidJpeg;
                if (length <= fast_bits) {
                    const shift: u4 = @intCast(fast_bits - length);
                    const first: usize = @as(usize, @intCast(code)) << shift;
                    for (h.fast[first..][0 .. @as(usize, 1) << shift]) |*f| f.* = @as(u16, @intCast(length)) << 8 | h.symbols[@intCast(k)];
                }
                code += 1;
                k += 1;
            }
            h.max_code[length] = if (count > 0) code - 1 else -1;
            code <<= 1;
        }
        return h;
    }
};

const Component = struct {
    id: u8,
    h: usize,
    v: usize,
    quant: usize,
    dc: usize = 0,
    ac: usize = 0,
    prediction: i32 = 0,
    columns: usize = 0,
    rows: usize = 0,
    stride: usize = 0,
    coefficients: [][64]i16 = &.{},
    samples: []u8 = &.{},
};

const Bits = struct {
    data: []const u8,
    pos: usize,
    buffer: u32 = 0,
    count: u5 = 0,

    fn take(b: *Bits, n: u5) u32 {
        if (n == 0) return 0;
        if (b.count < n) b.refill();
        const v = b.buffer >> @intCast(32 - @as(u6, n));
        b.buffer <<= n;
        b.count -= n;
        return v;
    }

    fn refill(b: *Bits) void {
        while (b.count <= 23) {
            var byte: u32 = 0;
            if (b.pos < b.data.len) {
                const c = b.data[b.pos];
                if (c != 0xFF) {
                    byte = c;
                    b.pos += 1;
                } else if (b.pos + 1 < b.data.len and b.data[b.pos + 1] == 0) {
                    byte = 0xFF;
                    b.pos += 2;
                }
            }
            b.buffer |= byte << (24 - b.count);
            b.count += 8;
        }
    }

    fn symbol(b: *Bits, h: *const Huffman) Error!u8 {
        if (b.count < 16) b.refill();
        const quick = h.fast[b.buffer >> (32 - fast_bits)];
        if (quick != 0) {
            const length: u5 = @intCast(quick >> 8);
            b.buffer <<= length;
            b.count -= length;
            return @truncate(quick);
        }
        for (fast_bits + 1..17) |length| {
            const code: i32 = @intCast(b.buffer >> @intCast(32 - length));
            if (h.max_code[length] >= 0 and code <= h.max_code[length]) {
                b.buffer <<= @intCast(length);
                b.count -= @intCast(length);
                const i = h.offset[length] + code;
                if (i < 0 or i > 255) return error.InvalidJpeg;
                return h.symbols[@intCast(i)];
            }
        }
        return error.InvalidJpeg;
    }

    fn signed(b: *Bits, n: u5) i32 {
        if (n == 0) return 0;
        const v: i32 = @intCast(b.take(n));
        return if (v < @as(i32, 1) << (n - 1)) v - (@as(i32, 1) << n) + 1 else v;
    }

    fn restart(b: *Bits) void {
        b.buffer = 0;
        b.count = 0;
        while (b.pos + 1 < b.data.len) : (b.pos += 1) {
            if (b.data[b.pos] != 0xFF) continue;
            const m = b.data[b.pos + 1];
            if (m >= 0xD0 and m <= 0xD7) {
                b.pos += 2;
                return;
            }
            if (m != 0 and m != 0xFF) return;
        }
    }
};

const Decoder = struct {
    a: Allocator,
    data: []const u8,
    width: usize = 0,
    height: usize = 0,
    progressive: bool = false,
    components: []Component = &.{},
    max_h: usize = 1,
    max_v: usize = 1,
    quant: [4][64]u16 = @splat(@splat(1)),
    dc: [4]?Huffman = @splat(null),
    ac: [4]?Huffman = @splat(null),
    restart_interval: usize = 0,
    end_run: u32 = 0,
    transform: ?u8 = null,

    const Scan = struct { first: usize, last: usize, high: u4, low: u4 };

    fn frame(d: *Decoder, s: []const u8) Error!void {
        if (d.components.len > 0 or s.len < 6 or s[0] != 8) return error.InvalidJpeg;
        d.height = std.mem.readInt(u16, s[1..3], .big);
        d.width = std.mem.readInt(u16, s[3..5], .big);
        const n: usize = s[5];
        if (d.width == 0 or d.height == 0 or d.width * d.height > max_pixels or s.len < 6 + 3 * n) return error.InvalidJpeg;
        if (n != 1 and n != 3 and n != 4) return error.InvalidJpeg;
        d.components = try d.a.alloc(Component, n);
        for (d.components, 0..) |*c, i| {
            const p = s[6 + 3 * i ..][0..3];
            c.* = .{ .id = p[0], .h = p[1] >> 4, .v = p[1] & 15, .quant = p[2] };
            if (c.h == 0 or c.h > 4 or c.v == 0 or c.v > 4 or c.quant > 3) return error.InvalidJpeg;
            d.max_h = @max(d.max_h, c.h);
            d.max_v = @max(d.max_v, c.v);
        }
        const across = std.math.divCeil(usize, d.width, 8 * d.max_h) catch unreachable;
        const down = std.math.divCeil(usize, d.height, 8 * d.max_v) catch unreachable;
        for (d.components) |*c| {
            c.columns = std.math.divCeil(usize, d.width * c.h, 8 * d.max_h) catch unreachable;
            c.rows = std.math.divCeil(usize, d.height * c.v, 8 * d.max_v) catch unreachable;
            c.stride = across * c.h;
            c.coefficients = try d.a.alloc([64]i16, c.stride * down * c.v);
            @memset(c.coefficients, @splat(0));
        }
    }

    fn scan(d: *Decoder, s: []const u8, start: usize) Error!usize {
        if (s.len < 1 or d.components.len == 0) return error.InvalidJpeg;
        const n: usize = s[0];
        if (n == 0 or n > 4 or s.len < 4 + 2 * n) return error.InvalidJpeg;
        var chosen: [4]*Component = undefined;
        for (chosen[0..n], 0..) |*slot, i| {
            const id = s[1 + 2 * i];
            const tables = s[2 + 2 * i];
            slot.* = for (d.components) |*c| {
                if (c.id == id) break c;
            } else return error.InvalidJpeg;
            slot.*.dc = tables >> 4 & 3;
            slot.*.ac = tables & 3;
        }
        const tail = s[1 + 2 * n ..];
        const p: Scan = if (d.progressive) .{ .first = tail[0], .last = tail[1], .high = @intCast(tail[2] >> 4), .low = @intCast(tail[2] & 15) } else .{ .first = 0, .last = 63, .high = 0, .low = 0 };
        if (p.first > p.last or p.last > 63 or p.low > 13) return error.InvalidJpeg;
        if (d.progressive and p.first > 0 and n != 1) return error.InvalidJpeg;
        for (chosen[0..n]) |c| {
            if (p.first == 0 and p.high == 0 and d.dc[c.dc] == null) return error.InvalidJpeg;
            if (p.last > 0 and d.ac[c.ac] == null) return error.InvalidJpeg;
            c.prediction = 0;
        }
        d.end_run = 0;
        var bits: Bits = .{ .data = d.data, .pos = start };
        const single = n == 1;
        const across = if (single) chosen[0].columns else std.math.divCeil(usize, d.width, 8 * d.max_h) catch unreachable;
        const down = if (single) chosen[0].rows else std.math.divCeil(usize, d.height, 8 * d.max_v) catch unreachable;
        var left = d.restart_interval;
        for (0..down) |y| for (0..across) |x| {
            if (d.restart_interval > 0) {
                if (left == 0) {
                    bits.restart();
                    d.end_run = 0;
                    for (chosen[0..n]) |c| c.prediction = 0;
                    left = d.restart_interval;
                }
                left -= 1;
            }
            if (single) {
                try d.block(&bits, chosen[0], &chosen[0].coefficients[y * chosen[0].stride + x], p);
            } else for (chosen[0..n]) |c| for (0..c.v) |by| for (0..c.h) |bx| {
                try d.block(&bits, c, &c.coefficients[(y * c.v + by) * c.stride + x * c.h + bx], p);
            };
        };
        return bits.pos;
    }

    fn block(d: *Decoder, bits: *Bits, c: *Component, out: *[64]i16, p: Scan) Error!void {
        if (!d.progressive) return d.sequential(bits, c, out);
        if (p.first == 0) {
            if (p.high == 0) {
                const size = try bits.symbol(&d.dc[c.dc].?);
                if (size > 15) return error.InvalidJpeg;
                c.prediction += bits.signed(@intCast(size));
                out[0] = @truncate(c.prediction << p.low);
            } else if (bits.take(1) == 1) out[0] |= @as(i16, 1) << p.low;
            return;
        }
        const table = &d.ac[c.ac].?;
        if (p.high == 0) return d.firstPass(bits, table, out, p);
        return d.refine(bits, table, out, p);
    }

    fn sequential(d: *Decoder, bits: *Bits, c: *Component, out: *[64]i16) Error!void {
        const size = try bits.symbol(&d.dc[c.dc].?);
        if (size > 15) return error.InvalidJpeg;
        c.prediction += bits.signed(@intCast(size));
        out[0] = @truncate(c.prediction);
        const table = &d.ac[c.ac].?;
        var k: usize = 1;
        while (k < 64) {
            const s = try bits.symbol(table);
            const n: u5 = @intCast(s & 15);
            if (n == 0) {
                if (s != 0xF0) break;
                k += 16;
                continue;
            }
            k += s >> 4;
            if (k > 63) return error.InvalidJpeg;
            out[zigzag[k]] = @truncate(bits.signed(n));
            k += 1;
        }
    }

    fn firstPass(d: *Decoder, bits: *Bits, table: *const Huffman, out: *[64]i16, p: Scan) Error!void {
        if (d.end_run > 0) {
            d.end_run -= 1;
            return;
        }
        var k = p.first;
        while (k <= p.last) {
            const s = try bits.symbol(table);
            const n: u5 = @intCast(s & 15);
            const run = s >> 4;
            if (n == 0) {
                if (run < 15) {
                    d.end_run = (@as(u32, 1) << @intCast(run)) - 1 + bits.take(@intCast(run));
                    return;
                }
                k += 16;
                continue;
            }
            k += run;
            if (k > 63) return error.InvalidJpeg;
            out[zigzag[k]] = @truncate(bits.signed(n) << p.low);
            k += 1;
        }
    }

    fn refine(d: *Decoder, bits: *Bits, table: *const Huffman, out: *[64]i16, p: Scan) Error!void {
        const step = @as(i16, 1) << p.low;
        var k = p.first;
        if (d.end_run == 0) {
            while (k <= p.last) {
                const s = try bits.symbol(table);
                var run: u32 = s >> 4;
                var value: i16 = 0;
                if (s & 15 == 0) {
                    if (run < 15) {
                        d.end_run = (@as(u32, 1) << @intCast(run)) + bits.take(@intCast(run));
                        break;
                    }
                } else value = if (bits.take(1) == 1) step else -step;
                while (k <= p.last) : (k += 1) {
                    const v = &out[zigzag[k]];
                    if (v.* != 0) {
                        correct(bits, v, step);
                    } else {
                        if (run == 0) {
                            v.* = value;
                            k += 1;
                            break;
                        }
                        run -= 1;
                    }
                }
            }
        }
        if (d.end_run > 0) {
            while (k <= p.last) : (k += 1) {
                const v = &out[zigzag[k]];
                if (v.* != 0) correct(bits, v, step);
            }
            d.end_run -= 1;
        }
    }

    fn correct(bits: *Bits, v: *i16, step: i16) void {
        if (bits.take(1) == 1 and v.* & step == 0) v.* += if (v.* > 0) step else -step;
    }

    fn render(d: *Decoder) Error!Bitmap {
        for (d.components) |*c| {
            const q = &d.quant[c.quant];
            const wide = c.stride * 8;
            c.samples = try d.a.alloc(u8, wide * (c.coefficients.len / c.stride) * 8);
            for (c.coefficients, 0..) |*block_values, i| {
                inverse(block_values, q, c.samples[(i / c.stride) * 8 * wide + (i % c.stride) * 8 ..], wide);
            }
        }
        const pixels = try d.a.alloc(u32, d.width * d.height);
        const lines = try d.a.alloc([]u8, d.components.len);
        for (lines) |*l| l.* = try d.a.alloc(u8, d.width);
        const convert = if (d.transform) |t| t != 0 else d.components.len == 3 and !(d.components[0].id == 'R' and d.components[1].id == 'G');
        for (0..d.height) |y| {
            for (d.components, lines) |*c, line| d.expand(c, y, line);
            const row = pixels[y * d.width ..][0..d.width];
            switch (d.components.len) {
                1 => for (row, lines[0]) |*out, v| {
                    out.* = 0xFF000000 | @as(u32, v) * 0x010101;
                },
                3 => for (row, lines[0], lines[1], lines[2]) |*out, a, b, c| {
                    const rgb = if (convert) toRgb(a, b, c) else [3]u8{ a, b, c };
                    out.* = 0xFF000000 | @as(u32, rgb[0]) << 16 | @as(u32, rgb[1]) << 8 | rgb[2];
                },
                else => for (row, lines[0], lines[1], lines[2], lines[3]) |*out, a, b, c, k| {
                    const cmy = if (convert) toRgb(a, b, c) else [3]u8{ a, b, c };
                    out.* = 0xFF000000 | scaled(cmy[0], k) << 16 | scaled(cmy[1], k) << 8 | scaled(cmy[2], k);
                },
            }
        }
        return .{ .width = @intCast(d.width), .height = @intCast(d.height), .pixels = pixels };
    }

    fn scaled(v: u8, k: u8) u32 {
        return (@as(u32, v) * k + 127) / 255;
    }

    fn expand(d: *const Decoder, c: *const Component, y: usize, line: []u8) void {
        const wide = c.stride * 8;
        const high = c.samples.len / wide;
        const width = @min(wide, std.math.divCeil(usize, d.width * c.h, d.max_h) catch unreachable);
        const height = @min(high, std.math.divCeil(usize, d.height * c.v, d.max_v) catch unreachable);
        const near = @min(height - 1, y * c.v / d.max_v);
        const row = c.samples[near * wide ..][0..width];
        if (c.h == d.max_h and c.v == d.max_v) return @memcpy(line, row[0..line.len]);
        var other = row;
        if (c.v * 2 == d.max_v) {
            const beside = if (y % 2 == 0) near -| 1 else @min(height - 1, near + 1);
            other = c.samples[beside * wide ..][0..width];
        }
        if (c.h * 2 == d.max_h) {
            for (line, 0..) |*out, x| {
                const i = x / 2;
                const j = if (x % 2 == 0) i -| 1 else @min(width - 1, i + 1);
                const here = 3 * @as(u32, row[i]) + other[i];
                const side = 3 * @as(u32, row[j]) + other[j];
                out.* = @intCast((3 * here + side + 8) >> 4);
            }
        } else for (line, 0..) |*out, x| {
            const i = @min(width - 1, x * c.h / d.max_h);
            out.* = @intCast((3 * @as(u32, row[i]) + other[i] + 2) >> 2);
        }
    }
};

fn toRgb(y: u8, cb: u8, cr: u8) [3]u8 {
    const base = (@as(i32, y) << 16) + (1 << 15);
    const b = @as(i32, cb) - 128;
    const r = @as(i32, cr) - 128;
    return .{ clamp((base + 91881 * r) >> 16), clamp((base - 22554 * b - 46802 * r) >> 16), clamp((base + 116130 * b) >> 16) };
}

fn clamp(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

fn fixed(comptime v: f64) i32 {
    return @intFromFloat(@round(v * 4096));
}

fn transform1d(s: [8]i32, comptime bias: i32) [8]i32 {
    const p1 = (s[2] + s[6]) *% fixed(0.5411961);
    const t2 = p1 +% s[6] *% fixed(-1.847759065);
    const t3 = p1 +% s[2] *% fixed(0.765366865);
    const t0 = (s[0] +% s[4]) *% 4096;
    const t1 = (s[0] -% s[4]) *% 4096;
    const x0 = t0 +% t3 +% bias;
    const x3 = t0 -% t3 +% bias;
    const x1 = t1 +% t2 +% bias;
    const x2 = t1 -% t2 +% bias;
    const p3 = s[7] +% s[3];
    const p4 = s[5] +% s[1];
    const p5 = (p3 +% p4) *% fixed(1.175875602);
    const q1 = p5 +% (s[7] +% s[1]) *% fixed(-0.899976223);
    const q2 = p5 +% (s[5] +% s[3]) *% fixed(-2.562915447);
    const q3 = p3 *% fixed(-1.961570560);
    const q4 = p4 *% fixed(-0.390180644);
    const o3 = s[1] *% fixed(1.501321110) +% q1 +% q4;
    const o2 = s[3] *% fixed(3.072711026) +% q2 +% q3;
    const o1 = s[5] *% fixed(2.053119869) +% q2 +% q4;
    const o0 = s[7] *% fixed(0.298631336) +% q1 +% q3;
    return .{ x0 +% o3, x1 +% o2, x2 +% o1, x3 +% o0, x3 -% o0, x2 -% o1, x1 -% o2, x0 -% o3 };
}

fn inverse(values: *const [64]i16, quant: *const [64]u16, out: []u8, stride: usize) void {
    var work: [64]i32 = undefined;
    for (0..8) |x| {
        var column: [8]i32 = undefined;
        var any: i32 = 0;
        for (&column, 0..) |*v, y| {
            v.* = @as(i32, values[y * 8 + x]) *% quant[y * 8 + x];
            if (y > 0) any |= v.*;
        }
        const r = if (any == 0) @as([8]i32, @splat(column[0] *% 4)) else blk: {
            var t = transform1d(column, 512);
            for (&t) |*v| v.* >>= 10;
            break :blk t;
        };
        for (r, 0..) |v, y| work[y * 8 + x] = v;
    }
    for (0..8) |y| {
        const r = transform1d(work[y * 8 ..][0..8].*, 65536 + (128 << 17));
        for (r, out[y * stride ..][0..8]) |v, *o| o.* = clamp(v >> 17);
    }
}

pub fn decode(arena: Allocator, data: []const u8) Error!Bitmap {
    var d: Decoder = .{ .a = arena, .data = data };
    var pos: usize = 2;
    var seen_scan = false;
    while (pos + 4 <= data.len) {
        if (data[pos] != 0xFF) {
            pos += 1;
            continue;
        }
        const marker = data[pos + 1];
        if (marker == 0xFF) {
            pos += 1;
            continue;
        }
        pos += 2;
        if (marker == 0xD9) break;
        if (marker == 0 or marker == 1 or (marker >= 0xD0 and marker <= 0xD8)) continue;
        const length = std.mem.readInt(u16, data[pos..][0..2], .big);
        if (length < 2 or pos + length > data.len) break;
        var s = data[pos + 2 .. pos + length];
        pos += length;
        switch (marker) {
            0xC0, 0xC1, 0xC2 => {
                d.progressive = marker == 0xC2;
                try d.frame(s);
            },
            0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => return error.InvalidJpeg,
            0xC4 => while (s.len >= 17) {
                var count: usize = 0;
                for (s[1..17]) |n| count += n;
                if (count > 256 or s.len < 17 + count) return error.InvalidJpeg;
                const table: Huffman = try .init(s[1..17], s[17..][0..count]);
                if (s[0] >> 4 == 0) d.dc[s[0] & 3] = table else d.ac[s[0] & 3] = table;
                s = s[17 + count ..];
            },
            0xDB => while (s.len >= 65) {
                const wide = s[0] >> 4 != 0;
                const size: usize = if (wide) 129 else 65;
                if (s.len < size) return error.InvalidJpeg;
                const q = &d.quant[s[0] & 3];
                for (zigzag, 0..) |z, i| q[z] = if (wide) std.mem.readInt(u16, s[1 + 2 * i ..][0..2], .big) else s[1 + i];
                s = s[size..];
            },
            0xDD => if (s.len >= 2) {
                d.restart_interval = std.mem.readInt(u16, s[0..2], .big);
            },
            0xEE => if (s.len >= 12 and std.mem.startsWith(u8, s, "Adobe")) {
                d.transform = s[11];
            },
            0xDA => {
                pos = d.scan(s, pos) catch |err| {
                    if (err == error.InvalidJpeg and seen_scan) break;
                    return err;
                };
                seen_scan = true;
            },
            else => {},
        }
    }
    if (!seen_scan) return error.InvalidJpeg;
    return d.render();
}

test "random data never crashes the decoder" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    const head = signature ++ "\xc0\x00\x11\x08\x00\x10\x00\x10\x03\x01\x22\x00\x02\x11\x00\x03\x11\x00" ++
        "\xff\xc4\x00\x15\x00\x01\x02\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x03\x04" ++
        "\xff\xc4\x00\x15\x10\x01\x02\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x03\x04" ++
        "\xff\xda\x00\x0c\x03\x01\x00\x02\x00\x03\x00\x00\x3f\x00";
    for (0..500) |_| {
        _ = arena.reset(.retain_capacity);
        var data: [head.len + 200]u8 = undefined;
        @memcpy(data[0..head.len], head);
        random.bytes(data[head.len..]);
        for (0..random.uintLessThan(usize, 4)) |_| data[2 + random.uintLessThan(usize, data.len - 2)] = random.int(u8);
        _ = decode(arena.allocator(), &data) catch |err| if (err == error.OutOfMemory) return err;
    }
}
