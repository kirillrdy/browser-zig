//! Outlines from the `CFF2` table: PostScript-style cubic curves that can vary
//! along the axes of a variable font.

const std = @import("std");
const Table = @import("TrueType.zig").Table;
const Path = @import("../Path.zig");
const fixed = @import("fixed.zig");
const Allocator = std.mem.Allocator;

const Cff2 = @This();

glyphs: Index,
global_subroutines: Index,
font_dicts: Index,
/// Maps glyphs to font dictionaries. Empty if there is only one.
selector: Table,
table: Table,
variations: Table,
/// Position on the variation axes, from -1 to 1 each.
coordinates: [max_axes]f32,

pub const max_axes = 8;
const max_stack = 513;
const max_regions = 64;
/// Bounds the work a malicious font can cause.
const max_operators = 100_000;

const Index = struct {
    table: Table = .{},

    fn count(i: Index) u32 {
        return i.table.u32At(0);
    }

    fn offset(i: Index, n: usize) usize {
        const size = i.table.u8At(4);
        var v: usize = 0;
        for (0..@min(size, 4)) |k| v = v << 8 | i.table.u8At(5 + n * size + k);
        return v;
    }

    fn get(i: Index, n: usize) Table {
        if (n >= i.count()) return .{};
        // Offsets count from the byte before the data.
        const base = 5 + (@as(usize, i.count()) + 1) * i.table.u8At(4) - 1;
        const start = base + i.offset(n);
        const end = base + i.offset(n + 1);
        if (end <= start or end > i.table.bytes.len) return .{};
        return .{ .bytes = i.table.bytes[start..end] };
    }
};

pub fn init(table: Table, coordinates: [max_axes]f32) ?Cff2 {
    if (table.u8At(0) != 2) return null;
    const header = table.u8At(2);
    const top_size = table.u16At(3);
    const top = table.from(header);
    if (top.bytes.len < top_size) return null;
    const dict: Table = .{ .bytes = top.bytes[0..top_size] };
    const at = struct {
        fn index(t: Table, d: Table, op: u16) Table {
            const v = (lookUp(d, op) orelse return .{})[1];
            return if (v > 0) t.from(@intFromFloat(v)) else .{};
        }
    }.index;
    const variations = at(table, dict, 24);
    return .{
        .table = table,
        .glyphs = .{ .table = at(table, dict, 17) },
        .global_subroutines = .{ .table = top.from(top_size) },
        .font_dicts = .{ .table = at(table, dict, 0x0C00 | 36) },
        .selector = at(table, dict, 0x0C00 | 37),
        .variations = variations.from(2),
        .coordinates = coordinates,
    };
}

/// The last two operands of an operator in a dictionary.
fn lookUp(dict: Table, wanted: u16) ?[2]f64 {
    const all = lastOperands(4, dict, wanted) orelse return null;
    return all[2..].*;
}

/// The last operands of an operator, filled up with zeros in front.
fn lastOperands(comptime n: usize, dict: Table, wanted: u16) ?[n]f64 {
    var operands: [n]f64 = @splat(0);
    var at: usize = 0;
    while (at < dict.bytes.len) {
        const b = dict.u8At(at);
        at += 1;
        const value: f64 = switch (b) {
            0...24 => {
                var op: u16 = b;
                if (b == 12) {
                    op = 0x0C00 | @as(u16, dict.u8At(at));
                    at += 1;
                }
                if (op == wanted) return operands;
                operands = @splat(0);
                continue;
            },
            28 => blk: {
                at += 2;
                break :blk @floatFromInt(dict.i16At(at - 2));
            },
            29 => blk: {
                at += 4;
                break :blk @floatFromInt(@as(i32, @bitCast(dict.u32At(at - 4))));
            },
            30 => { // Decimal number; none of the wanted operators use one.
                while (at < dict.bytes.len) {
                    const digits = dict.u8At(at);
                    at += 1;
                    if (digits & 0xF == 0xF) break;
                }
                continue;
            },
            32...246 => @floatFromInt(@as(i32, b) - 139),
            247...250 => blk: {
                at += 1;
                break :blk @floatFromInt((@as(i32, b) - 247) * 256 + dict.u8At(at - 1) + 108);
            },
            251...254 => blk: {
                at += 1;
                break :blk @floatFromInt(-(@as(i32, b) - 251) * 256 - @as(i32, dict.u8At(at - 1)) - 108);
            },
            else => continue,
        };
        operands = operands[1..].* ++ .{value};
    }
    return null;
}

fn dictOf(f: *const Cff2, glyph: u16) usize {
    const s = f.selector;
    switch (s.bytes.len) {
        0 => return 0,
        else => {},
    }
    switch (s.u8At(0)) {
        0 => return s.u8At(1 + @as(usize, glyph)),
        3 => {
            var lo: usize = 0;
            var hi: usize = s.u16At(1);
            while (lo + 1 < hi) {
                const mid = (lo + hi) / 2;
                if (s.u16At(3 + mid * 3) <= glyph) lo = mid else hi = mid;
            }
            return s.u8At(3 + lo * 3 + 2);
        },
        else => return 0,
    }
}

/// Heights in font units become heights in 1/65536 pixels. Fonts made of CJK
/// characters get their em box aligned to pixels, like in FreeType. Hints for
/// single strokes are not supported.
const Heights = struct {
    scale: i64,
    em_box: ?struct { bottom: i64, top: i64, scale: i64 } = null,

    const one = 1 << 16;
    const bottom = -120 * one - 1;
    const top = 880 * one + 1;

    fn init(scale: i64, private: Table) Heights {
        const group = lookUp(private, 0x0C11) orelse return .{ .scale = scale };
        if (group[1] != 1) return .{ .scale = scale };
        // Blue zones are given as differences. Real ones take precedence.
        if (lastOperands(4, private, 6)) |d| {
            const low = d[0] + d[1];
            if (!(d[0] < -120 and low < -120 and low + d[2] > 880 and low + d[2] + d[3] > 880)) return .{ .scale = scale };
        }
        const low = whole(fixed.mul(bottom, scale)) - one / 2;
        const high = whole(fixed.mul(top, scale)) + one / 2;
        return .{ .scale = scale, .em_box = .{ .bottom = low, .top = high, .scale = fixed.div(high - low, top - bottom) } };
    }

    fn whole(v: i64) i64 {
        return (v + one / 2) & ~@as(i64, one - 1);
    }

    fn place(h: Heights, y: i64) i64 {
        const box = h.em_box orelse return fixed.mul(y, h.scale);
        if (y < bottom) return fixed.mul(y - bottom, h.scale) + box.bottom;
        if (y < top) return fixed.mul(y - bottom, box.scale) + box.bottom;
        return fixed.mul(y - top, h.scale) + box.top;
    }
};

/// Appends a glyph with y pointing down.
pub fn addTo(f: *const Cff2, path: *Path, glyph: u16, pixel_size: f32, units_per_em: f32, x: f32) Allocator.Error!void {
    const dict = f.font_dicts.get(f.dictOf(glyph));
    // In two steps, as the first one is rounded.
    const scale = (fixed.div(@as(i32, @intFromFloat(@min(pixel_size, 4096) * 64)), @as(i32, @intFromFloat(@max(units_per_em, 1)))) + 32) >> 6;
    var run: Run = .{ .font = f, .path = path, .heights = .{ .scale = scale }, .origin = x };
    if (lookUp(dict, 18)) |private| if (private[0] > 0 and private[1] > 0) {
        const offset: usize = @intFromFloat(private[1]);
        const area = f.table.from(offset);
        const size: usize = @intFromFloat(private[0]);
        const private_dict: Table = .{ .bytes = area.bytes[0..@min(size, area.bytes.len)] };
        run.heights = .init(scale, private_dict);
        if (lookUp(private_dict, 19)) |v| if (v[1] > 0) {
            run.subroutines = .{ .table = area.from(@intFromFloat(v[1])) };
        };
        if (lookUp(private_dict, 22)) |v| if (v[1] >= 0) {
            run.setVariation(@intFromFloat(@min(v[1], 0xFFFF)));
        };
    };
    if (run.region_count == null) run.setVariation(0);
    run.call(f.glyphs.get(glyph), 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => {}, // Draw what there is.
    };
    if (run.open) try path.close();
}

const Run = struct {
    font: *const Cff2,
    path: *Path,
    heights: Heights,
    origin: f32,
    subroutines: Index = .{},
    stack: [max_stack]f32 = undefined,
    len: usize = 0,
    point: Path.Point = .{ 0, 0 },
    open: bool = false,
    stems: usize = 0,
    region_count: ?usize = null,
    /// How much each region of the variation space contributes.
    scalars: [max_regions]f32 = undefined,
    budget: usize = max_operators,

    const Error = error{Malformed} || Allocator.Error;

    fn setVariation(r: *Run, which: u16) void {
        const store = r.font.variations;
        r.region_count = 0;
        if (which >= store.u16At(6)) return;
        const data = store.from(store.u32At(8 + @as(usize, which) * 4));
        const regions = store.from(store.u32At(2));
        const axes = regions.u16At(0);
        const count: usize = @min(data.u16At(4), max_regions);
        r.region_count = count;
        for (r.scalars[0..count], 0..) |*scalar, i| {
            const region = regions.from(4 + @as(usize, data.u16At(6 + i * 2)) * axes * 6);
            scalar.* = 1;
            for (0..axes) |axis| {
                const start = f2dot14(region, axis * 6);
                const peak = f2dot14(region, axis * 6 + 2);
                const end = f2dot14(region, axis * 6 + 4);
                const v = if (axis < max_axes) r.font.coordinates[axis] else 0;
                if (peak == 0 or start > peak or peak > end or (start < 0 and end > 0) or v == peak) continue;
                scalar.* *= if (v <= start or v >= end) 0 else if (v < peak) (v - start) / (peak - start) else (end - v) / (end - peak);
            }
        }
    }

    fn call(r: *Run, code: Table, depth: usize) Error!void {
        if (depth > 10) return error.Malformed;
        var at: usize = 0;
        while (at < code.bytes.len) {
            const b = code.u8At(at);
            at += 1;
            switch (b) {
                28 => {
                    try r.push(@floatFromInt(code.i16At(at)));
                    at += 2;
                    continue;
                },
                32...246 => {
                    try r.push(@floatFromInt(@as(i32, b) - 139));
                    continue;
                },
                247...250 => {
                    try r.push(@floatFromInt((@as(i32, b) - 247) * 256 + code.u8At(at) + 108));
                    at += 1;
                    continue;
                },
                251...254 => {
                    try r.push(@floatFromInt(-(@as(i32, b) - 251) * 256 - @as(i32, code.u8At(at)) - 108));
                    at += 1;
                    continue;
                },
                255 => {
                    try r.push(@as(f32, @floatFromInt(@as(i32, @bitCast(code.u32At(at))))) / 65536);
                    at += 4;
                    continue;
                },
                else => {},
            }
            if (r.budget == 0) return error.Malformed;
            r.budget -= 1;
            const s = r.stack[0..r.len];
            switch (b) {
                10, 29 => { // callsubr, callgsubr
                    const index = if (b == 10) r.subroutines else r.font.global_subroutines;
                    const bias: f32 = if (index.count() < 1240) 107 else if (index.count() < 33900) 1131 else 32768;
                    const n = (try r.pop()) + bias;
                    if (!(n >= 0 and n < 65536)) return error.Malformed;
                    try r.call(index.get(@intFromFloat(n)), depth + 1);
                    continue;
                },
                15 => { // vsindex
                    const n = try r.pop();
                    r.setVariation(if (n >= 0 and n < 65536) @intFromFloat(n) else return error.Malformed);
                },
                16 => { // blend
                    try r.blend();
                    continue;
                },
                1, 3, 18, 23 => r.stems += s.len / 2,
                19, 20 => {
                    r.stems += s.len / 2;
                    at += (r.stems + 7) / 8;
                },
                21 => if (s.len >= 2) try r.move(s[s.len - 2], s[s.len - 1]),
                22 => if (s.len >= 1) try r.move(s[s.len - 1], 0),
                4 => if (s.len >= 1) try r.move(0, s[s.len - 1]),
                5 => {
                    var i: usize = 0;
                    while (i + 2 <= s.len) : (i += 2) try r.line(s[i], s[i + 1]);
                },
                6, 7 => for (s, 0..) |v, i| {
                    if ((b == 6) == (i % 2 == 0)) try r.line(v, 0) else try r.line(0, v);
                },
                8, 24 => {
                    var i: usize = 0;
                    while (i + 6 <= s.len) : (i += 6) try r.curve(s[i], s[i + 1], s[i + 2], s[i + 3], s[i + 4], s[i + 5]);
                    if (b == 24 and i + 2 <= s.len) try r.line(s[i], s[i + 1]);
                },
                25 => {
                    var i: usize = 0;
                    while (i + 8 <= s.len) : (i += 2) try r.line(s[i], s[i + 1]);
                    if (i + 6 <= s.len) try r.curve(s[i], s[i + 1], s[i + 2], s[i + 3], s[i + 4], s[i + 5]);
                },
                26, 27 => {
                    var i: usize = s.len % 4;
                    var extra: f32 = if (i != 0) s[0] else 0;
                    if (i > 1) return error.Malformed;
                    while (i + 4 <= s.len) : (i += 4) {
                        if (b == 26) {
                            try r.curve(extra, s[i], s[i + 1], s[i + 2], 0, s[i + 3]);
                        } else {
                            try r.curve(s[i], extra, s[i + 1], s[i + 2], s[i + 3], 0);
                        }
                        extra = 0;
                    }
                },
                30, 31 => {
                    var horizontal = b == 31;
                    var i: usize = 0;
                    while (i + 4 <= s.len) : (i += 4) {
                        const last = if (s.len - i == 5) s[i + 4] else 0;
                        if (horizontal) {
                            try r.curve(s[i], 0, s[i + 1], s[i + 2], last, s[i + 3]);
                        } else {
                            try r.curve(0, s[i], s[i + 1], s[i + 2], s[i + 3], last);
                        }
                        horizontal = !horizontal;
                    }
                },
                12 => {
                    const op = code.u8At(at);
                    at += 1;
                    try r.flex(op, s);
                },
                else => return error.Malformed,
            }
            r.len = 0;
        }
    }

    fn flex(r: *Run, op: u8, s: []const f32) Error!void {
        const needed: usize = switch (op) {
            34 => 7,
            35 => 12,
            36 => 9,
            37 => 11,
            else => return error.Malformed,
        };
        if (s.len < needed) return error.Malformed;
        switch (op) {
            34 => {
                try r.curve(s[0], 0, s[1], s[2], s[3], 0);
                try r.curve(s[4], 0, s[5], -s[2], s[6], 0);
            },
            35 => {
                try r.curve(s[0], s[1], s[2], s[3], s[4], s[5]);
                try r.curve(s[6], s[7], s[8], s[9], s[10], s[11]);
            },
            36 => {
                try r.curve(s[0], s[1], s[2], s[3], s[4], 0);
                try r.curve(s[5], 0, s[6], s[7], s[8], -(s[1] + s[3] + s[7]));
            },
            else => {
                const dx = s[0] + s[2] + s[4] + s[6] + s[8];
                const dy = s[1] + s[3] + s[5] + s[7] + s[9];
                try r.curve(s[0], s[1], s[2], s[3], s[4], s[5]);
                if (@abs(dx) > @abs(dy)) {
                    try r.curve(s[6], s[7], s[8], s[9], s[10], -dy);
                } else {
                    try r.curve(s[6], s[7], s[8], s[9], -dx, s[10]);
                }
            },
        }
    }

    /// Replaces default values and their deltas with the varied values.
    fn blend(r: *Run) Error!void {
        const wanted = try r.pop();
        const regions = r.region_count orelse 0;
        if (!(wanted >= 0 and wanted <= max_stack)) return error.Malformed;
        const count: usize = @intFromFloat(wanted);
        const total = count * (regions + 1);
        if (total > r.len) return error.Malformed;
        const base = r.len - total;
        for (0..count) |i| {
            const deltas = r.stack[base + count + i * regions ..][0..regions];
            for (deltas, r.scalars[0..regions]) |delta, scalar| r.stack[base + i] += delta * scalar;
        }
        r.len = base + count;
    }

    fn push(r: *Run, v: f32) Error!void {
        if (r.len == max_stack) return error.Malformed;
        r.stack[r.len] = v;
        r.len += 1;
    }

    fn pop(r: *Run) Error!f32 {
        if (r.len == 0) return error.Malformed;
        r.len -= 1;
        return r.stack[r.len];
    }

    fn advance(r: *Run, dx: f32, dy: f32) Path.Point {
        r.point = .{ r.point[0] + dx, r.point[1] + dy };
        const limit = 1 << 15;
        const x: i64 = @round(std.math.clamp(r.point[0], -limit, limit) * 65536);
        const y: i64 = @round(std.math.clamp(r.point[1], -limit, limit) * 65536);
        return .{ toPixels(fixed.mul(x, r.heights.scale)) + r.origin, -toPixels(r.heights.place(y)) };
    }

    /// Drops everything below 1/64 pixels.
    fn toPixels(v: i64) f32 {
        return @as(f32, @floatFromInt(v >> 10)) / 64;
    }

    fn move(r: *Run, dx: f32, dy: f32) Error!void {
        if (r.open) try r.path.close();
        r.open = true;
        try r.path.moveTo(r.advance(dx, dy));
    }

    fn line(r: *Run, dx: f32, dy: f32) Error!void {
        if (!r.open) return error.Malformed;
        try r.path.lineTo(r.advance(dx, dy));
    }

    fn curve(r: *Run, dx1: f32, dy1: f32, dx2: f32, dy2: f32, dx3: f32, dy3: f32) Error!void {
        if (!r.open) return error.Malformed;
        const a = r.advance(dx1, dy1);
        const b = r.advance(dx2, dy2);
        try r.path.cubicTo(a, b, r.advance(dx3, dy3));
    }
};

fn f2dot14(t: Table, at: usize) f32 {
    return @as(f32, @floatFromInt(t.i16At(at))) / 16384;
}

test "damaged tables" {
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    var path: Path = .{ .gpa = std.testing.allocator };
    defer path.deinit();
    for (0..2000) |_| {
        var data: [400]u8 = undefined;
        random.bytes(&data);
        // Enough structure to reach the glyph programs.
        data[0..5].* = .{ 2, 0, 5, 0, 7 };
        data[5..12].* = .{ 28, 0, 40, 17, 28, 0, 100 };
        data[12] = 24;
        data[40..52].* = .{ 0, 0, 0, 1, 2, 0, 1, 1, 0, 139, 139, 21 };
        const font = init(.{ .bytes = &data }, @splat(0.5)) orelse continue;
        path.clear();
        try font.addTo(&path, 0, 10, 1000, 0);
    }
}

test "em box alignment" {
    // Language group 1, and no blue zones.
    const h: Heights = .init(1049, .{ .bytes = &.{ 140, 12, 17 } });
    try std.testing.expectEqual(-5 * 65536 / 2, h.place(Heights.bottom));
    try std.testing.expectEqual(29 * 65536 / 2, h.place(Heights.top));
    const plain: Heights = .init(1049, .{});
    try std.testing.expectEqual(1049 * 100, plain.place(100 * 65536));
}
