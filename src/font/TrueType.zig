//! TrueType font parsing: character mapping, metrics, kerning and outlines.
//!
//! Fonts are untrusted input. Reads outside the file yield zero instead of
//! failing, so a corrupt font renders wrongly but cannot crash.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rasterizer = @import("Rasterizer.zig");

const TrueType = @This();

data: []const u8,
glyf: Table,
loca: Table,
hmtx: Table,
kern: Table,
/// The chosen cmap subtable, starting at its format field.
cmap: Table,
long_loca: bool,
glyph_count: u32,
h_metric_count: u32,
units_per_em: f32,
/// Positive distances from the baseline, in font units.
ascent: f32,
descent: f32,
line_gap: f32,
x_height: f32,

pub const Table = struct {
    bytes: []const u8 = "",

    fn u8At(t: Table, at: usize) u8 {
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
    pub fn from(t: Table, at: usize) Table {
        return .{ .bytes = t.bytes[@min(at, t.bytes.len)..] };
    }
};

pub const Error = error{UnsupportedFont};

pub fn init(data: []const u8) Error!TrueType {
    const file: Table = .{ .bytes = data };
    switch (file.u32At(0)) {
        0x00010000, 0x74727565 => {}, // 1.0 or "true"
        else => return error.UnsupportedFont,
    }
    const head = findTable(file, "head") orelse return error.UnsupportedFont;
    const hhea = findTable(file, "hhea") orelse return error.UnsupportedFont;
    const maxp = findTable(file, "maxp") orelse return error.UnsupportedFont;
    const os2 = findTable(file, "OS/2") orelse Table{};
    const upem = head.u16At(18);
    if (upem == 0) return error.UnsupportedFont;
    return .{
        .data = data,
        .glyf = findTable(file, "glyf") orelse return error.UnsupportedFont,
        .loca = findTable(file, "loca") orelse return error.UnsupportedFont,
        .hmtx = findTable(file, "hmtx") orelse return error.UnsupportedFont,
        .kern = findTable(file, "kern") orelse .{},
        .cmap = chooseCmap(findTable(file, "cmap") orelse return error.UnsupportedFont) orelse return error.UnsupportedFont,
        .long_loca = head.u16At(50) != 0,
        .glyph_count = maxp.u16At(4),
        .h_metric_count = @max(1, hhea.u16At(34)),
        .units_per_em = @floatFromInt(upem),
        .ascent = @floatFromInt(hhea.i16At(4)),
        .descent = -@as(f32, @floatFromInt(hhea.i16At(6))),
        .line_gap = @floatFromInt(@max(0, hhea.i16At(8))),
        .x_height = if (os2.i16At(86) > 0) @floatFromInt(os2.i16At(86)) else @as(f32, @floatFromInt(upem)) / 2,
    };
}

pub fn findTable(file: Table, tag: *const [4]u8) ?Table {
    const count = file.u16At(4);
    for (0..count) |i| {
        const record = file.from(12 + i * 16);
        if (record.bytes.len < 16) return null;
        if (!std.mem.eql(u8, record.bytes[0..4], tag)) continue;
        const rest = file.from(record.u32At(8));
        return .{ .bytes = rest.bytes[0..@min(record.u32At(12), rest.bytes.len)] };
    }
    return null;
}

fn chooseCmap(cmap: Table) ?Table {
    var best: ?Table = null;
    for (0..cmap.u16At(2)) |i| {
        const record = cmap.from(4 + i * 8);
        const platform = record.u16At(0);
        const encoding = record.u16At(2);
        const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
        if (!unicode) continue;
        const sub = cmap.from(record.u32At(4));
        switch (sub.u16At(0)) {
            12 => return sub, // Covers everything format 4 does, and more.
            4 => best = sub,
            else => {},
        }
    }
    return best;
}

/// Glyph index for a codepoint, or 0 when the font lacks it.
pub fn glyphIndex(f: *const TrueType, cp: u21) u16 {
    const t = f.cmap;
    if (t.u16At(0) == 12) {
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
                return std.math.cast(u16, group.u32At(8) +% (cp - group.u32At(0))) orelse 0;
            }
        }
        return 0;
    }
    if (cp > 0xFFFF) return 0;
    const seg_x2: usize = t.u16At(6) & ~@as(u16, 1);
    var lo: usize = 0;
    var hi: usize = seg_x2 / 2;
    while (lo < hi) { // First segment whose end is >= cp.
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

/// Advance width in font units.
pub fn advance(f: *const TrueType, glyph: u16) f32 {
    const i = @min(glyph, f.h_metric_count - 1);
    return @floatFromInt(f.hmtx.u16At(@as(usize, i) * 4));
}

/// Kerning adjustment in font units, from the legacy `kern` table.
pub fn kerning(f: *const TrueType, left: u16, right: u16) f32 {
    const t = f.kern;
    if (t.bytes.len < 18 or t.u16At(0) != 0) return 0;
    // Only the first subtable, when horizontal and in format 0.
    if (t.u16At(8) & 0xFF07 != 1) return 0;
    const key = @as(u32, left) << 16 | right;
    var lo: usize = 0;
    var hi: usize = t.u16At(10);
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const pair = t.from(18 + mid * 6);
        const k = pair.u32At(0);
        if (k == key) return @floatFromInt(pair.i16At(4));
        if (k < key) lo = mid + 1 else hi = mid;
    }
    return 0;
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

    /// The transform that applies `inner` first, then `t`.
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

/// Adds the glyph's outline, scaled to pixels with y pointing down.
pub fn outline(f: *const TrueType, gpa: Allocator, glyph: u16, scale: f32, dx: f32, out: *Rasterizer) Allocator.Error!void {
    var budget: usize = 64; // Bounds total components, not only recursion depth.
    try f.addGlyph(gpa, glyph, .{ .a = scale, .d = -scale, .x = dx }, out, &budget);
}

fn glyphData(f: *const TrueType, glyph: u16) Table {
    const i: usize = glyph;
    if (i >= f.glyph_count) return .{};
    const start, const end = if (f.long_loca)
        .{ @as(usize, f.loca.u32At(i * 4)), @as(usize, f.loca.u32At(i * 4 + 4)) }
    else
        .{ @as(usize, f.loca.u16At(i * 2)) * 2, @as(usize, f.loca.u16At(i * 2 + 2)) * 2 };
    if (end <= start or end > f.glyf.bytes.len) return .{};
    return .{ .bytes = f.glyf.bytes[start..end] };
}

fn addGlyph(f: *const TrueType, gpa: Allocator, glyph: u16, transform: Transform, out: *Rasterizer, budget: *usize) Allocator.Error!void {
    if (budget.* == 0) return;
    budget.* -= 1;
    const t = f.glyphData(glyph);
    if (t.bytes.len < 10) return;
    const contours = t.i16At(0);
    if (contours < 0) return f.addCompound(gpa, t, transform, out, budget);
    try addSimple(gpa, t, @intCast(contours), transform, out);
}

fn addCompound(f: *const TrueType, gpa: Allocator, t: Table, transform: Transform, out: *Rasterizer, budget: *usize) Allocator.Error!void {
    var at: usize = 10;
    while (at < t.bytes.len) {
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
        if (flags & 0x2 == 0) { // Point matching is unused in practice.
            inner.x = 0;
            inner.y = 0;
        }
        if (flags & 0x8 != 0) {
            inner.a = f2dot14(t, at);
            inner.d = inner.a;
            at += 2;
        } else if (flags & 0x40 != 0) {
            inner.a = f2dot14(t, at);
            inner.d = f2dot14(t, at + 2);
            at += 4;
        } else if (flags & 0x80 != 0) {
            inner.a = f2dot14(t, at);
            inner.b = f2dot14(t, at + 2);
            inner.c = f2dot14(t, at + 4);
            inner.d = f2dot14(t, at + 6);
            at += 8;
        }
        try f.addGlyph(gpa, component, transform.compose(inner), out, budget);
        if (flags & 0x20 == 0) return;
    }
}

fn f2dot14(t: Table, at: usize) f32 {
    return @as(f32, @floatFromInt(t.i16At(at))) / 16384;
}

const Point = struct { x: f32, y: f32, on: bool };

fn addSimple(gpa: Allocator, t: Table, contours: usize, transform: Transform, out: *Rasterizer) Allocator.Error!void {
    if (contours == 0) return;
    const count = @as(usize, t.u16At(10 + (contours - 1) * 2)) + 1;
    var at = 10 + contours * 2;
    at += 2 + @as(usize, t.u16At(at)); // Skip hinting instructions.
    if (at >= t.bytes.len) return;

    const points = try gpa.alloc(Point, count);
    defer gpa.free(points);
    const flags = try gpa.alloc(u8, count);
    defer gpa.free(flags);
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
        x += readDelta(t, &at, flag & 0x2 != 0, flag & 0x10 != 0);
        p.x = @floatFromInt(x);
        p.on = flag & 1 != 0;
    }
    var y: i32 = 0;
    for (points, flags) |*p, flag| {
        y += readDelta(t, &at, flag & 0x4 != 0, flag & 0x20 != 0);
        p.y = @floatFromInt(y);
    }
    for (points) |*p| p.x, p.y = transform.apply(p.x, p.y);

    var start: usize = 0;
    for (0..contours) |c| {
        const end = @min(@as(usize, t.u16At(10 + c * 2)) + 1, count);
        if (end <= start) continue;
        try addContour(gpa, points[start..end], out);
        start = end;
    }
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

/// Consecutive off-curve points imply an on-curve point halfway between them.
fn addContour(gpa: Allocator, points: []const Point, out: *Rasterizer) Allocator.Error!void {
    const n = points.len;
    const last = points[n - 1];
    const start: [2]f32 = if (points[0].on)
        .{ points[0].x, points[0].y }
    else if (last.on)
        .{ last.x, last.y }
    else
        .{ (points[0].x + last.x) / 2, (points[0].y + last.y) / 2 };
    var from = start;
    var control: ?[2]f32 = null;
    for (points) |p| {
        const to: [2]f32 = .{ p.x, p.y };
        if (p.on) {
            if (control) |c| try out.quad(gpa, from, c, to) else try out.line(gpa, from, to);
            from = to;
            control = null;
        } else {
            if (control) |c| {
                const mid: [2]f32 = .{ (c[0] + p.x) / 2, (c[1] + p.y) / 2 };
                try out.quad(gpa, from, c, mid);
                from = mid;
            }
            control = to;
        }
    }
    if (control) |c| try out.quad(gpa, from, c, start) else try out.line(gpa, from, start);
}
