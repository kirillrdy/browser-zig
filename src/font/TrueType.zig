const std = @import("std");
const Allocator = std.mem.Allocator;
const Outline = @import("Outline.zig");
const Cff = @import("Cff.zig");
const Gvar = @import("Gvar.zig");
const Variations = @import("Variations.zig");
const EmbeddedBitmaps = @import("EmbeddedBitmaps.zig");

const TrueType = @This();

data: []const u8,
directory: Table,
glyf: Table,
loca: Table,
cff: ?Cff,
gvar: ?Gvar,
advances: []const u16 = &.{},
hvar: Table,
coordinates: [Variations.max_axes]f32,
bitmaps: ?EmbeddedBitmaps,
hmtx: Table,
kern: Table,
cmap: Table,
is_symbol: bool,
long_loca: bool,
glyph_count: u32,
h_metric_count: u32,
units_per_em: f32,
ascent: f32,
descent: f32,
line_gap: f32,
average_width: f32,
box_width: f32,
x_height: f32,

pub const Table = struct {
    bytes: []const u8 = "",

    pub fn u8At(t: Table, at: usize) u8 {
        return if (at < t.bytes.len) t.bytes[at] else 0;
    }
    pub fn u16At(t: Table, at: usize) u16 {
        if (at + 2 > t.bytes.len) return 0;
        return std.mem.readInt(u16, t.bytes[at..][0..2], .big);
    }
    pub fn i16At(t: Table, at: usize) i16 {
        return @bitCast(t.u16At(at));
    }
    pub fn u32At(t: Table, at: usize) u32 {
        if (at + 4 > t.bytes.len) return 0;
        return std.mem.readInt(u32, t.bytes[at..][0..4], .big);
    }
    pub fn fractionAt(t: Table, at: usize) f32 {
        return @as(f32, @floatFromInt(t.i16At(at))) / 16384;
    }
    pub fn from(t: Table, at: usize) Table {
        return .{ .bytes = t.bytes[@min(at, t.bytes.len)..] };
    }
    pub fn between(t: Table, start: usize, end: usize) Table {
        if (end <= start or end > t.bytes.len) return .{};
        return .{ .bytes = t.bytes[start..end] };
    }
    /// The data of one glyph; short offsets are stored divided by two.
    pub fn partAt(t: Table, offsets: Table, i: usize, is_long: bool) Table {
        if (is_long) return t.between(offsets.u32At(i * 4), offsets.u32At(i * 4 + 4));
        return t.between(@as(usize, offsets.u16At(i * 2)) * 2, @as(usize, offsets.u16At(i * 2 + 2)) * 2);
    }
};

pub const Error = error{UnsupportedFont};

const most = 32767;

pub const Options = struct {
    member: u32 = 0,
    weight: f32 = 400,
};

pub fn init(data: []const u8, options: Options) Error!TrueType {
    const whole: Table = .{ .bytes = data };
    const directory = whole.from(directoryOffset(whole, options.member));
    switch (directory.u32At(0)) {
        0x00010000, 0x74727565, 0x4F54544F => {},
        else => return error.UnsupportedFont,
    }
    const file: Tables = .{ .file = whole, .directory = directory };
    const head = file.find("head") orelse return error.UnsupportedFont;
    const hhea = file.find("hhea") orelse return error.UnsupportedFont;
    const maxp = file.find("maxp") orelse return error.UnsupportedFont;
    const os2 = file.find("OS/2") orelse Table{};
    const coordinates = axisCoordinates(file, options.weight);
    const cff: ?Cff = if (file.find("CFF2") orelse file.find("CFF ")) |t| .init(t, coordinates) else null;
    const locations = file.find("CBLC");
    const cmap = file.find("cmap") orelse return error.UnsupportedFont;
    if (cff == null and locations == null and (file.find("glyf") == null or file.find("loca") == null)) return error.UnsupportedFont;
    const upem = head.u16At(18);
    if (upem < 16 or upem > 16384) return error.UnsupportedFont;
    return .{
        .data = data,
        .directory = directory,
        .glyf = file.find("glyf") orelse .{},
        .loca = file.find("loca") orelse .{},
        .cff = cff,
        .gvar = if (file.find("gvar")) |t| .init(t, coordinates) else null,
        .hvar = file.find("HVAR") orelse .{},
        .coordinates = coordinates,
        .bitmaps = if (locations) |t| .{ .locations = t, .data = file.find("CBDT") orelse .{} } else null,
        .hmtx = file.find("hmtx") orelse return error.UnsupportedFont,
        .kern = file.find("kern") orelse .{},
        .cmap = chooseCmap(cmap) orelse return error.UnsupportedFont,
        .is_symbol = hasSymbols(cmap),
        .long_loca = head.u16At(50) != 0,
        .glyph_count = maxp.u16At(4),
        .h_metric_count = @max(1, hhea.u16At(34)),
        .units_per_em = @floatFromInt(upem),
        .ascent = @floatFromInt(hhea.i16At(4)),
        .descent = -@as(f32, @floatFromInt(hhea.i16At(6))),
        .line_gap = @floatFromInt(@max(0, hhea.i16At(8))),
        .average_width = @floatFromInt(@max(0, os2.i16At(2))),
        .box_width = @as(f32, @floatFromInt(head.i16At(40))) - @as(f32, @floatFromInt(head.i16At(36))),
        .x_height = if (os2.i16At(86) > 0) @floatFromInt(os2.i16At(86)) else @as(f32, @floatFromInt(upem)) / 2,
    };
}

pub fn directoryOffset(file: Table, member: u32) usize {
    if (file.u32At(0) != 0x74746366) return 0;
    return file.u32At(12 + @as(usize, member) * 4);
}

pub const Tables = struct {
    file: Table,
    directory: Table,

    pub fn find(t: Tables, tag: *const [4]u8) ?Table {
        for (0..t.directory.u16At(4)) |i| {
            const record = t.directory.from(12 + i * 16);
            if (record.bytes.len < 16) return null;
            if (!std.mem.eql(u8, record.bytes[0..4], tag)) continue;
            const rest = t.file.from(record.u32At(8));
            return .{ .bytes = rest.bytes[0..@min(record.u32At(12), rest.bytes.len)] };
        }
        return null;
    }
};

fn axisCoordinates(file: Tables, weight: f32) [Variations.max_axes]f32 {
    var out: [Variations.max_axes]f32 = @splat(0);
    const fvar = file.find("fvar") orelse return out;
    var mapping = (file.find("avar") orelse Table{}).from(8);
    for (0..@min(fvar.u16At(8), out.len)) |i| {
        const axis = fvar.from(@as(usize, fvar.u16At(4)) + i * fvar.u16At(10));
        const pairs = mapping.u16At(0);
        defer mapping = mapping.from(2 + @as(usize, pairs) * 4);
        if (axis.u32At(0) != 0x77676874) continue;
        const least = fixed(axis, 4);
        const default = fixed(axis, 8);
        const highest = fixed(axis, 12);
        var v: f32 = if (weight < default and least < default)
            (@max(weight, least) - default) / (default - least)
        else if (weight > default and highest > default)
            (@min(weight, highest) - default) / (highest - default)
        else
            0;
        for (1..@max(1, pairs)) |k| {
            const from = mapping.fractionAt(2 + (k - 1) * 4);
            const to = mapping.fractionAt(2 + k * 4);
            if (v < from or v > to or to <= from) continue;
            const a = mapping.fractionAt(4 + (k - 1) * 4);
            v = a + (mapping.fractionAt(4 + k * 4) - a) * (v - from) / (to - from);
            break;
        }
        out[i] = @round(v * 16384) / 16384;
    }
    return out;
}

fn fixed(t: Table, at: usize) f32 {
    return @as(f32, @floatFromInt(@as(i32, @bitCast(t.u32At(at))))) / 65536;
}

fn chooseCmap(cmap: Table) ?Table {
    var best: ?Table = null;
    for (0..cmap.u16At(2)) |i| {
        const record = cmap.from(4 + i * 8);
        const platform = record.u16At(0);
        const encoding = record.u16At(2);
        const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
        const is_symbol = platform == 3 and encoding == 0;
        if (!unicode and !(is_symbol and best == null)) continue;
        const sub = cmap.from(record.u32At(4));
        switch (sub.u16At(0)) {
            12, 13 => return sub,
            4 => best = sub,
            else => {},
        }
    }
    return best;
}

fn hasSymbols(cmap: Table) bool {
    var found = false;
    for (0..cmap.u16At(2)) |i| switch (cmap.u32At(4 + i * 8)) {
        0x3_0000 => found = true,
        0x3_0001, 0x3_000A, 0...0xFFFF => return false,
        else => {},
    };
    return found;
}

pub fn glyphIndex(f: *const TrueType, cp: u21) u16 {
    const glyph = f.mapped(cp);
    return if (glyph == 0 and f.is_symbol and cp <= 0xFF) f.mapped(0xF000 + cp) else glyph;
}

fn mapped(f: *const TrueType, cp: u21) u16 {
    const t = f.cmap;
    if (t.u16At(0) >= 12) {
        var lo: usize = 0;
        var hi: usize = @min(t.u32At(12), t.bytes.len / 12);
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const group = t.from(16 + mid * 12);
            if (cp < group.u32At(0)) {
                hi = mid;
            } else if (cp > group.u32At(4)) {
                lo = mid + 1;
            } else {
                const offset = if (t.u16At(0) == 12) cp - group.u32At(0) else 0;
                return std.math.cast(u16, group.u32At(8) +% offset) orelse 0;
            }
        }
        return 0;
    }
    if (cp > 0xFFFF) return 0;
    const seg_x2: usize = t.u16At(6) & ~@as(u16, 1);
    var lo: usize = 0;
    var hi: usize = seg_x2 / 2;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (t.u16At(14 + mid * 2) < cp) lo = mid + 1 else hi = mid;
    }
    if (lo >= seg_x2 / 2) return 0;
    const start = t.u16At(16 + seg_x2 + lo * 2);
    if (cp < start) return 0;
    const delta = t.u16At(16 + seg_x2 * 2 + lo * 2);
    const range_at = 16 + seg_x2 * 3 + lo * 2;
    const range = t.u16At(range_at);
    if (range == 0) return @as(u16, @intCast(cp)) +% delta;
    const glyph = t.u16At(range_at + range + (cp - start) * 2);
    return if (glyph == 0) 0 else glyph +% delta;
}

pub fn prepareAdvances(f: *TrueType, gpa: Allocator) Allocator.Error!void {
    const widths: Variations = .{ .store = f.hvar.from(f.hvar.u32At(4)), .coordinates = f.coordinates };
    if (f.hvar.bytes.len > 0 and widths.isMoved()) {
        const map = if (f.hvar.u32At(8) == 0) Table{} else f.hvar.from(f.hvar.u32At(8));
        const out = try gpa.alloc(u16, @min(f.glyph_count, 0xFFFF));
        for (out, 0..) |*o, i| {
            const place = Variations.mapped(map, i);
            o.* = @round(std.math.clamp(f.advance(@intCast(i)) + widths.delta(place[0], place[1]), 0, 0xFFFF));
        }
        f.advances = out;
        return;
    }
    const g = if (f.gvar) |*g| g else return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const out = try gpa.alloc(u16, @min(f.glyph_count, 0xFFFF));
    for (out, 0..) |*o, i| {
        _ = arena.reset(.retain_capacity);
        const own = f.advance(@intCast(i));
        const moved = try g.deltas(arena.allocator(), @intCast(i), f.pointCount(@intCast(i)) + 4, &.{}, &.{});
        const change = if (moved) |m| m[m.len - 3][0] - m[m.len - 4][0] else 0;
        o.* = @round(std.math.clamp(own + change, 0, 0xFFFF));
    }
    f.advances = out;
}

fn pointCount(f: *const TrueType, glyph: u16) usize {
    const t = f.glyphData(glyph);
    if (t.bytes.len < 10) return 0;
    const contours = t.i16At(0);
    if (contours == 0) return 0;
    if (contours > 0) return @as(usize, t.u16At(10 + (@as(usize, @intCast(contours)) - 1) * 2)) + 1;
    var at: usize = 10;
    var n: usize = 0;
    while (at < t.bytes.len) {
        const flags = t.u16At(at);
        at += componentSize(flags);
        n += 1;
        if (flags & 0x20 == 0) break;
    }
    return n;
}

pub fn componentSize(flags: u16) usize {
    const place: usize = if (flags & 1 != 0) 8 else 6;
    return place + @as(usize, if (flags & 0x8 != 0) 2 else if (flags & 0x40 != 0) 4 else if (flags & 0x80 != 0) 8 else 0);
}

pub fn advance(f: *const TrueType, glyph: u16) f32 {
    if (glyph < f.advances.len) return @floatFromInt(f.advances[glyph]);
    const i = @min(glyph, f.h_metric_count - 1);
    return @floatFromInt(f.hmtx.u16At(@as(usize, i) * 4));
}

pub fn bitmap(f: *const TrueType, glyph: u16) ?EmbeddedBitmaps.Glyph {
    return if (f.bitmaps) |b| b.find(glyph) else null;
}

const Transform = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    x: f32 = 0,
    y: f32 = 0,

    fn apply(t: Transform, x: f32, y: f32) [2]f32 {
        return .{ t.a * x + t.c * y + t.x, t.b * x + t.d * y + t.y };
    }

    fn compose(t: Transform, inner: Transform) Transform {
        const origin = t.apply(inner.x, inner.y);
        return .{
            .a = t.a * inner.a + t.c * inner.b,
            .b = t.b * inner.a + t.d * inner.b,
            .c = t.a * inner.c + t.c * inner.d,
            .d = t.b * inner.c + t.d * inner.d,
            .x = origin[0],
            .y = origin[1],
        };
    }
};

pub fn load(f: *const TrueType, arena: Allocator, glyph: u16) Allocator.Error!Outline {
    var builder: Builder = .{ .arena = arena };
    try f.addGlyph(&builder, glyph, .{}, 64);
    const t = f.glyphData(glyph);
    const shift = @as(i32, f.leftBearing(glyph)) - t.i16At(2) - builder.origin;
    if (t.bytes.len > 0 and shift != 0) for (builder.points.items) |*p| {
        p.x = std.math.clamp(p.x + shift, -most, most);
    };
    return .{ .points = builder.points.items, .ends = builder.ends.items };
}

fn leftBearing(f: *const TrueType, glyph: u16) i16 {
    const metrics = f.h_metric_count;
    if (glyph < metrics) return f.hmtx.i16At(@as(usize, glyph) * 4 + 2);
    return f.hmtx.i16At(metrics * 4 + (@as(usize, glyph) - metrics) * 2);
}

const Builder = struct {
    arena: Allocator,
    points: std.ArrayList(Outline.Point) = .empty,
    ends: std.ArrayList(u32) = .empty,
    budget: usize = 64,
    origin: i32 = 0,
};

fn glyphData(f: *const TrueType, glyph: u16) Table {
    if (glyph >= f.glyph_count) return .{};
    return f.glyf.partAt(f.loca, glyph, f.long_loca);
}

fn addGlyph(f: *const TrueType, out: *Builder, glyph: u16, transform: Transform, depth: usize) Allocator.Error!void {
    if (out.budget == 0 or depth == 0) return;
    out.budget -= 1;
    const t = f.glyphData(glyph);
    if (t.bytes.len < 10) return;
    const contours = t.i16At(0);
    if (contours < 0) return f.addCompound(out, t, glyph, transform, depth);
    try f.addSimple(out, t, glyph, @intCast(contours), transform, depth);
}

fn varied(f: *const TrueType, out: *Builder, glyph: u16, points: []const Gvar.Delta, count: usize, ends: []const u32, depth: usize) Allocator.Error!?[]Gvar.Delta {
    const g = if (f.gvar) |*g| g else return null;
    const all = try g.deltas(out.arena, glyph, count + 4, points, ends) orelse return null;
    if (depth == 64) out.origin = @round(std.math.clamp(all[count][0], -most, most));
    return all;
}

fn addCompound(f: *const TrueType, out: *Builder, t: Table, glyph: u16, transform: Transform, depth: usize) Allocator.Error!void {
    var at: usize = 10;
    const moved = if (f.gvar != null) try f.varied(out, glyph, &.{}, f.pointCount(glyph), &.{}, depth) else null;
    var which: usize = 0;
    while (at < t.bytes.len) : (which += 1) {
        const flags = t.u16At(at);
        const component = t.u16At(at + 2);
        at += 4;
        var inner: Transform = .{};
        if (flags & 0x1 != 0) {
            inner.x = @floatFromInt(t.i16At(at));
            inner.y = @floatFromInt(t.i16At(at + 2));
            at += 4;
        } else {
            inner.x = @floatFromInt(@as(i8, @bitCast(t.u8At(at))));
            inner.y = @floatFromInt(@as(i8, @bitCast(t.u8At(at + 1))));
            at += 2;
        }
        if (flags & 0x2 == 0) {
            inner.x = 0;
            inner.y = 0;
        } else if (moved) |m| {
            inner.x += m[which][0];
            inner.y += m[which][1];
        }
        if (flags & 0x8 != 0) {
            inner.a = t.fractionAt(at);
            inner.d = inner.a;
            at += 2;
        } else if (flags & 0x40 != 0) {
            inner.a = t.fractionAt(at);
            inner.d = t.fractionAt(at + 2);
            at += 4;
        } else if (flags & 0x80 != 0) {
            inner.a = t.fractionAt(at);
            inner.b = t.fractionAt(at + 2);
            inner.c = t.fractionAt(at + 4);
            inner.d = t.fractionAt(at + 6);
            at += 8;
        }
        try f.addGlyph(out, component, transform.compose(inner), depth - 1);
        if (flags & 0x20 == 0) return;
    }
}

fn addSimple(f: *const TrueType, out: *Builder, t: Table, glyph: u16, contours: usize, transform: Transform, depth: usize) Allocator.Error!void {
    if (contours == 0) return;
    const count = @as(usize, t.u16At(10 + (contours - 1) * 2)) + 1;
    var at = 10 + contours * 2;
    at += 2 + @as(usize, t.u16At(at));
    if (at >= t.bytes.len) return;

    const base: u32 = @intCast(out.points.items.len);
    const points = try out.points.addManyAsSlice(out.arena, count);
    const flags = try out.arena.alloc(u8, count);
    var i: usize = 0;
    while (i < count) {
        const flag = t.u8At(at);
        at += 1;
        var repeat: usize = 1;
        if (flag & 0x8 != 0) {
            repeat += t.u8At(at);
            at += 1;
        }
        const end = @min(i + repeat, count);
        @memset(flags[i..end], flag);
        i = end;
    }
    var x: i32 = 0;
    for (points, flags) |*p, flag| {
        x = std.math.clamp(x + readDelta(t, &at, flag & 0x2 != 0, flag & 0x10 != 0), -most, most);
        p.x = x;
        p.on = flag & 1 != 0;
    }
    var y: i32 = 0;
    for (points, flags) |*p, flag| {
        y = std.math.clamp(y + readDelta(t, &at, flag & 0x4 != 0, flag & 0x20 != 0), -most, most);
        p.y = y;
    }
    if (f.gvar != null) {
        const places = try out.arena.alloc(Gvar.Delta, count);
        for (places, points) |*to, p| to.* = .{ @floatFromInt(p.x), @floatFromInt(p.y) };
        var ends: std.ArrayList(u32) = .empty;
        var last: u32 = 0;
        for (0..contours) |c| {
            const end: u32 = @intCast(@min(@as(usize, t.u16At(10 + c * 2)) + 1, count));
            if (end <= last) continue;
            try ends.append(out.arena, end);
            last = end;
        }
        if (try f.varied(out, glyph, places, count, ends.items, depth)) |moved| for (points, places, moved[0..count]) |*p, from, d| {
            p.x = @round(std.math.clamp(from[0] + d[0], -most, most));
            p.y = @round(std.math.clamp(from[1] + d[1], -most, most));
        };
    }
    if (!std.meta.eql(transform, Transform{})) for (points) |*p| {
        const x_out, const y_out = transform.apply(@floatFromInt(p.x), @floatFromInt(p.y));
        p.x = @round(std.math.clamp(x_out, -most, most));
        p.y = @round(std.math.clamp(y_out, -most, most));
    };

    var start: u32 = 0;
    for (0..contours) |c| {
        const end: u32 = @intCast(@min(@as(usize, t.u16At(10 + c * 2)) + 1, count));
        if (end <= start) continue;
        try out.ends.append(out.arena, base + end);
        start = end;
    }
    out.points.shrinkRetainingCapacity(base + start);
}

fn readDelta(t: Table, at: *usize, short: bool, same_or_positive: bool) i32 {
    if (short) {
        const v: i32 = t.u8At(at.*);
        at.* += 1;
        return if (same_or_positive) v else -v;
    }
    if (same_or_positive) return 0;
    at.* += 2;
    return t.i16At(at.* - 2);
}
