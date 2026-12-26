const std = @import("std");
const tables = @import("tables.zig");
const Transform = @import("Transform.zig");
const Resampler = @import("Resampler.zig");

const Decoder = @This();

pub const Error = error{InvalidAac};
pub const max_samples = Resampler.most;

const size = 1024;
const max_channels = 8;
const max_bands = 8 * 16;

const Config = struct {
    index: u4,
    rate: u32,
    channels: u8,

    fn read(data: []const u8) ?Config {
        var bits: Bits = .{ .data = data };
        var kind = readKind(&bits);
        var index, var rate = readRate(&bits);
        const channels: u8 = @intCast(bits.take(4));
        if (kind == 5 or kind == 29) {
            _ = readRate(&bits);
            kind = readKind(&bits);
        }
        if (kind != 2 or rate < 7000 or channels == 0 or channels > 7) return null;
        if (bits.take(1) != 0) return null;
        if (bits.overrun) return null;
        if (index == 12) {
            index = 11;
            rate = 7350;
        }
        return .{ .index = index, .rate = rate, .channels = channels };
    }

    fn readKind(bits: *Bits) u32 {
        const kind = bits.take(5);
        return if (kind == 31) 32 + bits.take(6) else kind;
    }

    const rates = [13]u32{ 96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350 };

    fn readRate(bits: *Bits) struct { u4, u32 } {
        const index = bits.take(4);
        if (index < rates.len) return .{ @intCast(index), rates[index] };
        if (index != 15) return .{ 0, 0 };
        const rate = @min(bits.take(24), 96000);
        const limits = [11]u32{ 92017, 75132, 55426, 46009, 37566, 27713, 23004, 18783, 13856, 11502, 9391 };
        const nearest: u4 = for (limits, 0..) |limit, i| {
            if (rate >= limit) break @intCast(i);
        } else 11;
        return .{ nearest, rate };
    }
};

pub fn isSupported(config: []const u8) bool {
    return Config.read(config) != null;
}

const Bits = struct {
    data: []const u8,
    at: usize = 0,
    overrun: bool = false,

    fn take(b: *Bits, n: usize) u32 {
        var v: u32 = 0;
        for (0..n) |_| v = v << 1 | b.bit();
        return v;
    }

    fn bit(b: *Bits) u1 {
        if (b.at >= b.data.len * 8) {
            b.overrun = true;
            return 0;
        }
        const v = b.data[b.at / 8] >> @intCast(7 - b.at % 8);
        b.at += 1;
        return @truncate(v);
    }

    fn skip(b: *Bits, n: usize) void {
        b.at += n;
        if (b.at > b.data.len * 8) b.overrun = true;
    }

    fn code(b: *Bits, nodes: []const [2]i16) usize {
        var at: usize = 0;
        while (!b.overrun) {
            const next = nodes[at][b.bit()];
            if (next <= 0) return @intCast(-next);
            at = @intCast(next);
        }
        return 0;
    }
};

fn tree(comptime from: tables.Code) [from.codes.len - 1][2]i16 {
    @setEvalBranchQuota(200000);
    var nodes: [from.codes.len - 1][2]i16 = @splat(.{ 0, 0 });
    var used: usize = 1;
    for (from.lengths, from.codes, 0..) |length, code, value| {
        var at: usize = 0;
        for (1..length) |i| {
            const side = code >> (length - i) & 1;
            if (nodes[at][side] == 0) {
                nodes[at][side] = used;
                used += 1;
            }
            at = nodes[at][side];
        }
        nodes[at][code & 1] = -@as(i16, value);
    }
    return nodes;
}

const factor_tree = tree(tables.factors);
const trees = blk: {
    var out: [11][]const [2]i16 = undefined;
    for (&out, tables.spectrum) |*o, book| {
        const nodes = tree(book);
        o.* = &nodes;
    }
    break :blk out;
};

const Sequence = enum(u2) { long, start, short, stop };

const Layout = struct {
    sequence: Sequence = .long,
    shape: u1 = 0,
    bands: u8 = 0,
    groups: u8 = 1,
    lengths: [8]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
    offsets: []const u16 = &.{},

    fn windows(l: *const Layout) usize {
        return if (l.sequence == .short) 8 else 1;
    }
};

const Filter = struct { length: u8 = 0, order: u8 = 0, down: bool = false, coefficients: [12]f32 = undefined };

const zero_book = 0;
const noise_book = 13;
const opposed_book = 14;
const shared_book = 15;

const Channel = struct {
    layout: Layout = .{},
    books: [max_bands]u8 = undefined,
    factors: [max_bands]i32 = undefined,
    filters: [8][3]Filter = undefined,
    filter_counts: [8]u8 = @splat(0),
    spectrum: [size]f32 = undefined,
    overlap: [size]f32 = @splat(0),
    shape: u1 = 0,
    samples: [size]f32 = undefined,
};

config: ?Config = null,
channels: [max_channels]Channel = @splat(.{}),
transform: Transform = undefined,
resampler: Resampler = .{},
seed: u32 = 1,

pub fn restart(d: *Decoder) void {
    for (&d.channels) |*c| c.overlap = @splat(0);
    d.resampler.clear();
}

pub fn decode(d: *Decoder, config_data: []const u8, packet: []const u8, out: *[max_samples][2]f32) Error![]const [2]f32 {
    const config = Config.read(config_data) orelse return error.InvalidAac;
    if (d.config == null) d.transform.init();
    if (d.config == null or !std.meta.eql(d.config.?, config)) {
        d.config = config;
        d.restart();
        d.resampler.init(config.rate);
    }
    var bits: Bits = .{ .data = packet };
    var count: usize = 0;
    while (true) {
        switch (bits.take(3)) {
            0, 3 => {
                if (count + 1 > max_channels) return error.InvalidAac;
                bits.skip(4);
                const c = &d.channels[count];
                try d.readChannel(&bits, c, false);
                d.finishChannel(c);
                count += 1;
            },
            1 => {
                if (count + 2 > max_channels) return error.InvalidAac;
                bits.skip(4);
                try d.readPair(&bits, &d.channels[count], &d.channels[count + 1]);
                count += 2;
            },
            4 => {
                bits.skip(4);
                const is_aligned = bits.bit() != 0;
                var length = bits.take(8);
                if (length == 255) length += bits.take(8);
                if (is_aligned) bits.at = std.mem.alignForward(usize, bits.at, 8);
                bits.skip(8 * length);
            },
            6 => {
                var length = bits.take(4);
                if (length == 15) length += bits.take(8) -% 1;
                bits.skip(8 * @as(usize, length));
            },
            7 => break,
            else => return error.InvalidAac,
        }
        if (bits.overrun) return error.InvalidAac;
    }
    if (count == 0) return error.InvalidAac;
    var mixed: [size][2]f32 = undefined;
    d.mix(count, &mixed);
    return d.resampler.run(&mixed, out);
}

fn mix(d: *const Decoder, count: usize, out: *[size][2]f32) void {
    const c = &d.channels;
    if (count == 1) {
        for (out, c[0].samples) |*o, v| o.* = @splat(v);
        return;
    }
    if (count == 2) {
        for (out, c[0].samples, c[1].samples) |*o, l, r| o.* = .{ l, r };
        return;
    }
    const share = std.math.sqrt1_2;
    const pairs = (count - 1) / 2;
    const gain = 1 / (1 + share * @as(f32, @floatFromInt(pairs)));
    for (out, 0..) |*o, i| {
        const center = c[0].samples[i] * share;
        o.* = .{ c[1].samples[i] + center, c[2].samples[i] + center };
        for (1..pairs) |p| for (o, 0..) |*x, side| {
            x.* += c[1 + 2 * p + side].samples[i] * share;
        };
        for (o) |*x| x.* *= gain;
    }
}

fn readLayout(d: *const Decoder, bits: *Bits) Error!Layout {
    var l: Layout = .{};
    bits.skip(1);
    l.sequence = @fromBackingInt(@intCast(bits.take(2)));
    l.shape = bits.bit();
    if (l.sequence == .short) {
        l.offsets = tables.short_bands[d.config.?.index];
        l.bands = @intCast(bits.take(4));
        for (0..7) |_| {
            if (bits.bit() == 0) l.groups += 1;
            l.lengths[l.groups - 1] += 1;
        }
    } else {
        l.offsets = tables.long_bands[d.config.?.index];
        l.bands = @intCast(bits.take(6));
        if (bits.bit() != 0) return error.InvalidAac;
    }
    if (l.bands >= l.offsets.len) return error.InvalidAac;
    return l;
}

fn readPair(d: *Decoder, bits: *Bits, left: *Channel, right: *Channel) Error!void {
    const is_common = bits.bit() != 0;
    var together: [max_bands]bool = @splat(false);
    if (is_common) {
        left.layout = try d.readLayout(bits);
        right.layout = left.layout;
        const total = @as(usize, left.layout.groups) * left.layout.bands;
        switch (bits.take(2)) {
            0 => {},
            1 => for (together[0..total]) |*t| {
                t.* = bits.bit() != 0;
            },
            2 => @memset(together[0..total], true),
            else => return error.InvalidAac,
        }
    }
    try d.readChannel(bits, left, is_common);
    const seed = d.seed;
    try d.readChannel(bits, right, is_common);
    if (is_common) d.combine(left, right, &together, seed);
    d.finishChannel(left);
    d.finishChannel(right);
}

fn readChannel(d: *Decoder, bits: *Bits, c: *Channel, has_layout: bool) Error!void {
    const gain: i32 = @intCast(bits.take(8));
    if (!has_layout) c.layout = try d.readLayout(bits);
    const l = &c.layout;
    try readBooks(bits, c);
    try readFactors(bits, c, gain);
    var pulses: [4][2]u32 = undefined;
    var pulse_count: usize = 0;
    var pulse_start: usize = 0;
    if (bits.bit() != 0) {
        if (l.sequence == .short) return error.InvalidAac;
        pulse_count = bits.take(2) + 1;
        const band = bits.take(6);
        if (band >= l.offsets.len) return error.InvalidAac;
        pulse_start = l.offsets[band];
        for (pulses[0..pulse_count]) |*p| p.* = .{ bits.take(5), bits.take(4) };
    }
    c.filter_counts = @splat(0);
    if (bits.bit() != 0) try readFilters(bits, c);
    if (bits.bit() != 0) return error.InvalidAac;
    var values: [size]i32 = @splat(0);
    try readValues(bits, c, &values);
    if (bits.overrun) return error.InvalidAac;
    var at = pulse_start;
    for (pulses[0..pulse_count]) |p| {
        at += p[0];
        if (at >= size) return error.InvalidAac;
        const by: i32 = @intCast(p[1]);
        values[at] += if (values[at] > 0) by else -by;
    }
    d.scale(c, &values);
}

fn readBooks(bits: *Bits, c: *Channel) Error!void {
    const l = &c.layout;
    const width: usize = if (l.sequence == .short) 3 else 5;
    const escape = (@as(u32, 1) << @intCast(width)) - 1;
    for (0..l.groups) |group| {
        var band: usize = 0;
        while (band < l.bands) {
            const book: u8 = @intCast(bits.take(4));
            if (book == 12) return error.InvalidAac;
            var length: usize = 0;
            while (true) {
                const more = bits.take(width);
                length += more;
                if (more != escape) break;
            }
            if (bits.overrun or length == 0 or band + length > l.bands) return error.InvalidAac;
            @memset(c.books[group * l.bands + band ..][0..length], book);
            band += length;
        }
    }
}

fn readFactors(bits: *Bits, c: *Channel, gain: i32) Error!void {
    var level = gain;
    var position: i32 = 0;
    var noise = gain - 90;
    var is_first = true;
    const total = @as(usize, c.layout.groups) * c.layout.bands;
    for (c.books[0..total], c.factors[0..total]) |book, *factor| switch (book) {
        zero_book => factor.* = 0,
        opposed_book, shared_book => {
            position += readChange(bits);
            factor.* = std.math.clamp(position, -200, 200);
        },
        noise_book => {
            if (is_first) noise += @as(i32, @intCast(bits.take(9))) - 256 else noise += readChange(bits);
            is_first = false;
            factor.* = std.math.clamp(noise, -200, 300);
        },
        else => {
            level += readChange(bits);
            if (level < 0 or level > 255) return error.InvalidAac;
            factor.* = level;
        },
    };
}

fn readChange(bits: *Bits) i32 {
    return @as(i32, @intCast(bits.code(&factor_tree))) - 60;
}

fn readFilters(bits: *Bits, c: *Channel) Error!void {
    const is_short = c.layout.sequence == .short;
    for (0..c.layout.windows()) |w| {
        const count = bits.take(if (is_short) 1 else 2);
        c.filter_counts[w] = @intCast(count);
        if (count == 0) continue;
        const resolution = bits.take(1) + 3;
        for (c.filters[w][0..count]) |*f| {
            f.length = @intCast(bits.take(if (is_short) 4 else 6));
            const order = bits.take(if (is_short) 3 else 5);
            if (order > 12) return error.InvalidAac;
            f.order = @intCast(order);
            if (order == 0) continue;
            f.down = bits.bit() != 0;
            const width = resolution - bits.take(1);
            var reflections: [12]f32 = undefined;
            const half: f32 = @floatFromInt(@as(u32, 1) << @intCast(resolution - 1));
            for (reflections[0..order]) |*r| {
                const raw: i32 = @intCast(bits.take(width));
                const value = if (raw >= @as(i32, 1) << @intCast(width - 1)) raw - (@as(i32, 1) << @intCast(width)) else raw;
                const v: f32 = @floatFromInt(value);
                r.* = @sin(v * std.math.pi / 2.0 / (if (value >= 0) half - 0.5 else half + 0.5));
            }
            for (0..order) |m| {
                var next = f.coefficients;
                for (0..m) |i| next[i] = f.coefficients[i] + reflections[m] * f.coefficients[m - 1 - i];
                next[m] = reflections[m];
                f.coefficients = next;
            }
        }
    }
}

fn readValues(bits: *Bits, c: *Channel, values: *[size]i32) Error!void {
    const l = &c.layout;
    var window: usize = 0;
    for (0..l.groups) |group| {
        defer window += l.lengths[group];
        for (0..l.bands) |band| {
            const book = c.books[group * l.bands + band];
            if (book == zero_book or book >= noise_book) continue;
            const nodes = trees[book - 1];
            for (0..l.lengths[group]) |w| {
                const start = (window + w) * 128;
                var i: usize = l.offsets[band];
                while (i < l.offsets[band + 1]) {
                    const index: i32 = @intCast(bits.code(nodes));
                    var v: [4]i32 = undefined;
                    const n: usize = if (book < 5) 4 else 2;
                    switch (book) {
                        1, 2 => v = .{ @divTrunc(index, 27) - 1, @mod(@divTrunc(index, 9), 3) - 1, @mod(@divTrunc(index, 3), 3) - 1, @mod(index, 3) - 1 },
                        3, 4 => v = .{ @divTrunc(index, 27), @mod(@divTrunc(index, 9), 3), @mod(@divTrunc(index, 3), 3), @mod(index, 3) },
                        5, 6 => v[0..2].* = .{ @divTrunc(index, 9) - 4, @mod(index, 9) - 4 },
                        7, 8 => v[0..2].* = .{ @divTrunc(index, 8), @mod(index, 8) },
                        9, 10 => v[0..2].* = .{ @divTrunc(index, 13), @mod(index, 13) },
                        else => v[0..2].* = .{ @divTrunc(index, 17), @mod(index, 17) },
                    }
                    if (book != 1 and book != 2 and book != 5 and book != 6) for (v[0..n]) |*x| {
                        if (x.* != 0 and bits.bit() != 0) x.* = -x.*;
                    };
                    if (book == 11) for (v[0..2]) |*x| if (@abs(x.*) == 16) {
                        var width: u5 = 4;
                        while (bits.bit() != 0) {
                            width += 1;
                            if (width > 12) return error.InvalidAac;
                        }
                        const big = (@as(i32, 1) << width) + @as(i32, @intCast(bits.take(width)));
                        x.* = if (x.* < 0) -big else big;
                    };
                    @memcpy(values[start + i ..][0..n], v[0..n]);
                    i += n;
                }
                if (bits.overrun) return error.InvalidAac;
            }
        }
    }
}

fn power(quarters: i32) f32 {
    return @exp2(@as(f32, @floatFromInt(quarters)) / 4);
}

fn noiseInto(seed: *u32, out: []f32, factor: i32) void {
    var energy: f32 = 0;
    for (out) |*o| {
        seed.* = seed.* *% 1664525 +% 1013904223;
        o.* = @floatFromInt(@as(i32, @bitCast(seed.*)) >> 16);
        energy += o.* * o.*;
    }
    const by = power(factor) / @sqrt(@max(1, energy));
    for (out) |*o| o.* *= by;
}

fn scale(d: *Decoder, c: *Channel, values: *const [size]i32) void {
    const l = &c.layout;
    c.spectrum = @splat(0);
    var window: usize = 0;
    for (0..l.groups) |group| {
        defer window += l.lengths[group];
        for (0..l.bands) |band| {
            const i = group * l.bands + band;
            const book = c.books[i];
            if (book == zero_book or book >= opposed_book) continue;
            const by = power(c.factors[i] - 100);
            for (window..window + l.lengths[group]) |w| {
                const start = w * 128 + l.offsets[band];
                const end = w * 128 + l.offsets[band + 1];
                if (book == noise_book) {
                    noiseInto(&d.seed, c.spectrum[start..end], c.factors[i]);
                    continue;
                }
                for (values[start..end], c.spectrum[start..end]) |v, *o| {
                    if (v == 0) continue;
                    const x: f32 = @floatFromInt(@abs(v));
                    const large = x * std.math.cbrt(x) * by;
                    o.* = if (v < 0) -large else large;
                }
            }
        }
    }
}

fn combine(d: *Decoder, left: *Channel, right: *Channel, together: *const [max_bands]bool, first_seed: u32) void {
    _ = d;
    const l = &left.layout;
    var seed = first_seed;
    var window: usize = 0;
    for (0..l.groups) |group| {
        defer window += l.lengths[group];
        for (0..l.bands) |band| {
            const i = group * l.bands + band;
            for (window..window + l.lengths[group]) |w| {
                const start = w * 128 + l.offsets[band];
                const end = w * 128 + l.offsets[band + 1];
                const a = left.spectrum[start..end];
                const b = right.spectrum[start..end];
                if (right.books[i] == opposed_book or right.books[i] == shared_book) {
                    const is_opposed = (right.books[i] == opposed_book) != together[i];
                    const by = power(-right.factors[i]) * @as(f32, if (is_opposed) -1 else 1);
                    for (a, b) |x, *y| y.* = x * by;
                } else if (!together[i]) {
                    continue;
                } else if (left.books[i] == noise_book and right.books[i] == noise_book) {
                    var other = seed;
                    noiseInto(&seed, a, left.factors[i]);
                    noiseInto(&other, b, right.factors[i]);
                } else if (left.books[i] < noise_book and right.books[i] < noise_book) for (a, b) |*x, *y| {
                    const sum = x.* + y.*;
                    y.* = x.* - y.*;
                    x.* = sum;
                };
            }
        }
    }
}

const long_reach = [12]u8{ 31, 31, 34, 40, 42, 51, 46, 46, 42, 42, 42, 39 };
const short_reach = [12]u8{ 9, 9, 10, 14, 14, 14, 14, 14, 14, 14, 14, 14 };

fn finishChannel(d: *Decoder, c: *Channel) void {
    const l = &c.layout;
    const is_short = l.sequence == .short;
    const reach = (if (is_short) short_reach else long_reach)[d.config.?.index];
    for (0..l.windows()) |w| {
        var top = l.offsets.len - 1;
        for (c.filters[w][0..c.filter_counts[w]]) |*f| {
            const bottom = top -| f.length;
            defer top = bottom;
            if (f.order == 0) continue;
            const start = l.offsets[@min(bottom, reach, l.bands)];
            const end = l.offsets[@min(top, reach, l.bands)];
            const x = c.spectrum[w * 128 ..];
            for (0..end - start) |n| {
                const at = if (f.down) end - 1 - n else start + n;
                for (0..@min(n, f.order)) |i| x[at] -= f.coefficients[i] * x[if (f.down) at + i + 1 else at - i - 1];
            }
        }
    }
    d.transform.run(&c.spectrum, &c.overlap, &c.samples, l.sequence, .{ c.shape, l.shape });
    c.shape = l.shape;
}

test "configurations" {
    try std.testing.expect(isSupported(&.{ 0x11, 0x90 }));
    try std.testing.expect(isSupported(&.{ 0x12, 0x10 }));
    try std.testing.expect(!isSupported(&.{ 0x09, 0x90 }));
    try std.testing.expect(!isSupported(&.{0x11}));
}

test "a tone comes out as a tone" {
    const Mp4 = @import("../Mp4.zig");
    const gpa = std.testing.allocator;
    const d = try gpa.create(Decoder);
    defer gpa.destroy(d);
    d.* = .{};
    const out = try gpa.create([max_samples][2]f32);
    defer gpa.destroy(out);
    var m: Mp4 = .{ .complete = true };
    defer m.deinit(gpa);
    try m.push(gpa, @embedFile("../test.mp4"));
    var track: Mp4.Track = .{};
    var count: usize = 0;
    var parts: [2]f64 = .{ 0, 0 };
    var energy: f64 = 0;
    while (try m.next(gpa)) |event| switch (event) {
        .info => |info| for (info.all()) |t| if (t.codec == .aac) {
            track = t;
        },
        .packet => |p| if (p.track == track.number) for (try d.decode(track.config, p.data, out)) |s| {
            defer count += 1;
            if (count < 4800 or count >= 43200) continue;
            const a = 2 * std.math.pi * 440.0 * @as(f64, @floatFromInt(count)) / 48000;
            parts[0] += s[0] * @cos(a);
            parts[1] += s[0] * @sin(a);
            energy += s[0] * s[0];
        },
    };
    const tone = 2 * (parts[0] * parts[0] + parts[1] * parts[1]) / 38400;
    try std.testing.expect(count >= 48000 and energy > 1);
    try std.testing.expect(tone > 0.88 * energy);
}
