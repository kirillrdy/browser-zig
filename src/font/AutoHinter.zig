//! Fits glyph outlines to the pixel grid.
//!
//! This is a port of FreeType's auto-hinter (`src/autofit`) in "light" mode, the
//! mode desktop browsers use on Linux. Horizontal strokes are grouped into
//! edges, edges near common heights such as the x-height ("blue zones") snap to
//! whole pixels, and all other points follow. Integer arithmetic and rounding
//! are kept identical, because the aim is to produce identical glyphs. FreeType's
//! later special cases for accents are left out, as Chromium does not have them.
//!
//! Latin, Greek and Cyrillic are covered, and only fitted vertically. All other
//! glyphs are treated like CJK ones, whose strokes shift a little in both
//! directions and never change their thickness.
//!
//! Portions of this software are copyright (c) The FreeType Project
//! (www.freetype.org). All rights reserved. Used under the FreeType License.

const std = @import("std");
const fixed = @import("fixed.zig");
const Allocator = std.mem.Allocator;
const TrueType = @import("TrueType.zig");
const Outline = @import("Outline.zig");

const AutoHinter = @This();

/// Per glyph.
styles: []GlyphStyle,
metrics: [scripts.len]?Metrics,

const GlyphStyle = packed struct(u8) {
    script: enum(u2) { cyrillic, greek, latin, han } = .han,
    /// Marks and symbols that must not align to letter heights.
    nonbase: bool = false,
    _: u5 = 0,
};

const Range = struct { u21, u21 };

const Script = struct {
    /// Characters whose first available one supplies the standard stem width.
    standard: []const u8,
    blues: []const BlueString,
    ranges: []const Range,
    nonbase: []const Range,
    cjk: bool = false,
};

const BlueFlags = packed struct {
    top: bool = false,
    x_height: bool = false,
};

const BlueString = struct { text: []const u8, flags: BlueFlags };

/// In the order FreeType assigns glyphs that several scripts share.
const scripts = [_]Script{
    .{
        .standard = "оО",
        .blues = &.{
            .{ .text = "БВЕПЗОСЭ", .flags = .{ .top = true } },
            .{ .text = "БВЕШЗОСЭ", .flags = .{} },
            .{ .text = "хпншезос", .flags = .{ .top = true, .x_height = true } },
            .{ .text = "хпншезос", .flags = .{} },
            .{ .text = "руф", .flags = .{} },
        },
        .ranges = &.{ .{ 0x400, 0x52F }, .{ 0x1C80, 0x1C8F }, .{ 0x2DE0, 0x2DFF }, .{ 0xA640, 0xA69F } },
        .nonbase = &.{ .{ 0x483, 0x489 }, .{ 0x2DE0, 0x2DFF }, .{ 0xA66F, 0xA67F }, .{ 0xA69E, 0xA69F } },
    },
    .{
        .standard = "οΟ",
        .blues = &.{
            .{ .text = "ΓΒΕΖΘΟΩ", .flags = .{ .top = true } },
            .{ .text = "ΒΔΖΞΘΟ", .flags = .{} },
            .{ .text = "βθδζλξ", .flags = .{ .top = true } },
            .{ .text = "αειοπστω", .flags = .{ .top = true, .x_height = true } },
            .{ .text = "αειοπστω", .flags = .{} },
            .{ .text = "βγημρφχψ", .flags = .{} },
        },
        .ranges = &.{ .{ 0x370, 0x3FF }, .{ 0x1F00, 0x1FFF } },
        .nonbase = &.{
            .{ 0x37A, 0x37A },   .{ 0x384, 0x385 },   .{ 0x1FBD, 0x1FC1 }, .{ 0x1FCD, 0x1FCF },
            .{ 0x1FDD, 0x1FDF }, .{ 0x1FED, 0x1FEF }, .{ 0x1FFD, 0x1FFE },
        },
    },
    .{
        .standard = "oO0",
        .blues = &.{
            .{ .text = "THEZOCQS", .flags = .{ .top = true } },
            .{ .text = "HEZLOCUS", .flags = .{} },
            .{ .text = "fijkdbh", .flags = .{ .top = true } },
            .{ .text = "uvxzoesc", .flags = .{ .top = true, .x_height = true } },
            .{ .text = "nrxzoesc", .flags = .{} },
            .{ .text = "pqgjy", .flags = .{} },
        },
        .ranges = &.{
            .{ 0x20, 0x7F },     .{ 0xA0, 0xA9 },     .{ 0xAB, 0xB1 },       .{ 0xB4, 0xB8 },     .{ 0xBB, 0x2AF },
            .{ 0x2B9, 0x2DF },   .{ 0x2E5, 0x36F },   .{ 0x1AB0, 0x1ABE },   .{ 0x1D00, 0x1D2B }, .{ 0x1D6B, 0x1D77 },
            .{ 0x1D79, 0x1D9A }, .{ 0x1DC0, 0x1EFF }, .{ 0x2000, 0x206F },   .{ 0x20A0, 0x20B8 }, .{ 0x20BA, 0x20CF },
            .{ 0x2150, 0x218F }, .{ 0x2C60, 0x2C7B }, .{ 0x2C7E, 0x2C7F },   .{ 0x2E00, 0x2E7F }, .{ 0xA720, 0xA76F },
            .{ 0xA771, 0xA7F0 }, .{ 0xA7F2, 0xA7F7 }, .{ 0xA7FA, 0xA7FF },   .{ 0xAB30, 0xAB5B }, .{ 0xAB60, 0xAB68 },
            .{ 0xAB6A, 0xAB6F }, .{ 0xFB00, 0xFB06 }, .{ 0x1D400, 0x1D7FF },
        },
        .nonbase = &.{
            .{ 0x5E, 0x60 },     .{ 0x7E, 0x7E },     .{ 0xA8, 0xA9 },     .{ 0xAE, 0xB0 },     .{ 0xB4, 0xB4 },
            .{ 0xB8, 0xB8 },     .{ 0xBC, 0xBE },     .{ 0x2B9, 0x2DF },   .{ 0x2E5, 0x36F },   .{ 0x1AB0, 0x1AEB },
            .{ 0x1DC0, 0x1DFF }, .{ 0x2017, 0x2017 }, .{ 0x203E, 0x203E }, .{ 0xA788, 0xA788 }, .{ 0xA7F8, 0xA7FA },
        },
    },
    .{
        .standard = "田囗",
        // Characters that fill their square, and then those with flat ends.
        .blues = &.{
            .{ .text = "他们你來們到和地对對就席我时時會来為能舰說说这這齊|军同已愿既星是景民照现現理用置要軍那配里開雷露面顾", .flags = .{ .top = true } },
            .{ .text = "个为人他以们你來個們到和大对對就我时時有来為要說说|主些因它想意理生當看着置者自著裡过还进進過道還里面", .flags = .{} },
        },
        .ranges = &.{},
        .nonbase = &.{},
        .cjk = true,
    },
};

// --- Fixed-point arithmetic ---

fn round(v: i64) i64 {
    return (v + 32) & ~@as(i64, 63);
}

// --- Font-wide measurements, in font units ---

const Metrics = struct {
    units_per_em: i64,
    widths: [16]i64 = undefined,
    width_count: usize = 0,
    standard_width: i64,
    /// The same for vertical strokes. Only used for CJK.
    standard_width_sideways: i64,
    blues: [6]Blue = undefined,
    blue_count: usize = 0,

    const Blue = struct {
        ref: i64,
        shoot: i64,
        ascender: i64,
        descender: i64,
        flags: BlueFlags,

        fn bottom(b: Blue) i64 {
            return if (b.flags.top) b.ref else b.shoot;
        }
        fn upper(b: *Blue) *i64 {
            return if (b.flags.top) &b.shoot else &b.ref;
        }
    };
};

pub fn init(gpa: Allocator, font: *const TrueType) Allocator.Error!AutoHinter {
    const styles = try gpa.alloc(GlyphStyle, font.glyph_count);
    errdefer gpa.free(styles);
    @memset(styles, .{});
    for (scripts, 0..) |script, i| {
        for (script.ranges) |range| for (range[0]..range[1] + 1) |cp| {
            const glyph = font.glyphIndex(@intCast(cp));
            if (glyph == 0 or glyph >= styles.len) continue;
            if (styles[glyph].script == .han) styles[glyph].script = @fromBackingInt(@as(u2, @intCast(i)));
        };
        for (script.nonbase) |range| for (range[0]..range[1] + 1) |cp| {
            const glyph = font.glyphIndex(@intCast(cp));
            if (glyph == 0 or glyph >= styles.len) continue;
            if (@backingInt(styles[glyph].script) == i) styles[glyph].nonbase = true;
        };
    }
    var hinter: AutoHinter = .{ .styles = styles, .metrics = @splat(null) };
    for (scripts, &hinter.metrics) |script, *m| m.* = try measure(gpa, font, script);
    return hinter;
}

pub fn deinit(h: *AutoHinter, gpa: Allocator) void {
    gpa.free(h.styles);
}

/// Null when the font has no letters of this script.
fn measure(gpa: Allocator, font: *const TrueType, script: Script) Allocator.Error!?Metrics {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const upem: i64 = @intFromFloat(font.units_per_em);
    var m: Metrics = .{ .units_per_em = upem, .standard_width = @divTrunc(50 * upem, 2048), .standard_width_sideways = @divTrunc(50 * upem, 2048) };

    var it = std.unicode.Utf8View.initUnchecked(script.standard).iterator();
    while (it.nextCodepoint()) |cp| {
        const glyph = font.glyphIndex(cp);
        if (glyph == 0) continue;
        const outline = try font.load(arena, glyph);
        if (outline.points.len == 0) break;
        m.width_count = try measureWidths(arena, outline, upem, &m.widths);
        if (m.width_count > 0) m.standard_width = m.widths[0];
        if (script.cjk) {
            var widths: [m.widths.len]i64 = undefined;
            if (try measureWidths(arena, try turned(arena, outline), upem, &widths) > 0) m.standard_width_sideways = widths[0];
        }
        break;
    }

    for (script.blues) |blue| if (try if (script.cjk) measureSquare(arena, font, blue) else measureBlue(arena, font, blue, upem)) |b| {
        m.blues[m.blue_count] = b;
        m.blue_count += 1;
    };
    if (script.cjk) return m;
    if (m.blue_count == 0) return null;

    // Neighbouring zones must not overlap.
    var sorted: [6]*Metrics.Blue = undefined;
    for (m.blues[0..m.blue_count], 0..) |*b, i| {
        var j = i;
        while (j > 0 and b.bottom() < sorted[j - 1].bottom()) : (j -= 1) sorted[j] = sorted[j - 1];
        sorted[j] = b;
    }
    for (0..m.blue_count - 1) |i| {
        const a = sorted[i].upper();
        const b = sorted[i + 1].upper();
        if (a.* > b.*) a.* = b.*;
    }
    return m;
}

/// Collects how thick the horizontal strokes of a glyph are, thinnest first.
fn measureWidths(arena: Allocator, outline: Outline, upem: i64, widths: []i64) Allocator.Error!usize {
    var g: Glyph = try .init(arena, outline, 0x10000, 0x10000, upem);
    try g.computeSegments();
    g.linkSegments(&.{});
    var count: usize = 0;
    for (g.segments.items, 0..) |s, i| {
        const link = s.link orelse continue;
        if (link <= i or g.segments.items[link].link != i) continue;
        if (count < widths.len) {
            widths[count] = @intCast(@abs(s.pos - g.segments.items[link].pos));
            count += 1;
        }
    }
    return quantizeWidths(widths[0..count], @divTrunc(upem, 100));
}

/// Swaps x and y, to treat vertical strokes like horizontal ones.
fn turned(arena: Allocator, outline: Outline) Allocator.Error!Outline {
    const points = try arena.dupe(Outline.Point, outline.points);
    for (points) |*p| std.mem.swap(i32, &p.x, &p.y);
    return .{ .points = points, .ends = outline.ends };
}

/// Sorts, and replaces clusters of similar widths with their mean.
fn quantizeWidths(widths: []i64, threshold: i64) usize {
    if (widths.len <= 1) return widths.len;
    std.sort.insertion(i64, widths, {}, std.sort.asc(i64));
    var cluster: usize = 0;
    var value = widths[0];
    var i: usize = 1;
    while (i < widths.len) : (i += 1) {
        const last = i == widths.len - 1;
        const far = widths[i] - value > threshold;
        if (!far and !last) continue;
        if (!far) i += 1;
        var sum: i64 = 0;
        for (widths[cluster..i]) |*w| {
            sum += w.*;
            w.* = 0;
        }
        // Dividing by the end index, not the cluster size, is what FreeType does.
        widths[cluster] = @divTrunc(sum, @as(i64, @intCast(i)));
        if (i + 1 < widths.len) {
            cluster = i + 1;
            value = widths[cluster];
        }
    }
    var count: usize = 1;
    for (widths[1..]) |w| if (w != 0) {
        widths[count] = w;
        count += 1;
    };
    return count;
}

/// Finds a common height among letters: flat tops give the reference position,
/// round ones the overshoot.
fn measureBlue(arena: Allocator, font: *const TrueType, blue: BlueString, upem: i64) Allocator.Error!?Metrics.Blue {
    var flats: [16]i64 = undefined;
    var rounds: [16]i64 = undefined;
    var flat_count: usize = 0;
    var round_count: usize = 0;
    var ascender: i64 = 0;
    var descender: i64 = 0;
    var it = std.unicode.Utf8View.initUnchecked(blue.text).iterator();
    while (it.nextCodepoint()) |cp| {
        const glyph = font.glyphIndex(cp);
        if (glyph == 0) continue;
        const outline = try font.load(arena, glyph);
        const points = outline.points;
        if (points.len <= 2) continue;

        var best: ?usize = null;
        var best_y: i64 = 0;
        var first: usize = 0;
        var last: usize = 0;
        var start: usize = 0;
        for (outline.ends) |end| {
            defer start = end;
            if (end <= start + 1) continue; // Single points are never drawn.
            var here = false;
            for (points[start..end], start..) |p, i| {
                const better = best == null or if (blue.flags.top) p.y > best_y else p.y < best_y;
                if (better) {
                    best = i;
                    best_y = p.y;
                    here = true;
                }
                ascender = @max(ascender, p.y);
                descender = @min(descender, p.y);
            }
            if (here) {
                first = start;
                last = end - 1;
            }
        }
        const top = best orelse continue;

        // Extend to both sides while the outline stays nearly level.
        const best_x = points[top].x;
        var segment: [2]usize = .{ top, top };
        var on: [2]?usize = if (points[top].on) .{ top, top } else .{ null, null };
        for ([_]usize{ 0, 1 }) |side| {
            var i = top;
            while (true) {
                i = if (side == 0) (if (i > first) i - 1 else last) else if (i < last) i + 1 else first;
                const dist: i64 = @intCast(@abs(points[i].y - best_y));
                if (dist > 5 and @abs(points[i].x - best_x) <= 20 * dist) break;
                segment[side] = i;
                if (points[i].on) {
                    on[side] = i;
                    if (on[1 - side] == null) on[1 - side] = i;
                }
                if (i == top) break;
            }
        }
        const is_flat = on[0] != null and on[1] != null and
            @abs(points[on[1].?].x - points[on[0].?].x) > @divTrunc(upem, 14);
        if (is_flat or (points[segment[0]].on and points[segment[1]].on)) {
            flats[flat_count] = best_y;
            flat_count += 1;
        } else {
            rounds[round_count] = best_y;
            round_count += 1;
        }
    }
    if (flat_count + round_count == 0) return null;
    std.sort.insertion(i64, flats[0..flat_count], {}, std.sort.asc(i64));
    std.sort.insertion(i64, rounds[0..round_count], {}, std.sort.asc(i64));
    var ref = if (flat_count > 0) flats[flat_count / 2] else rounds[round_count / 2];
    var shoot = if (round_count > 0) rounds[round_count / 2] else ref;
    if (shoot != ref and blue.flags.top != (shoot > ref)) {
        ref = @divTrunc(shoot + ref, 2);
        shoot = ref;
    }
    return .{ .ref = ref, .shoot = shoot, .ascender = ascender, .descender = descender, .flags = blue.flags };
}

/// Finds how far CJK characters reach: the reference comes from those before the
/// bar in the text, and the overshoot from those after it.
fn measureSquare(arena: Allocator, font: *const TrueType, blue: BlueString) Allocator.Error!?Metrics.Blue {
    var medians: [2]?i64 = @splat(null);
    var parts = std.mem.splitScalar(u8, blue.text, '|');
    for (&medians) |*median| {
        var values: [32]i64 = undefined;
        var count: usize = 0;
        var it = std.unicode.Utf8View.initUnchecked(parts.next().?).iterator();
        while (it.nextCodepoint()) |cp| {
            const glyph = font.glyphIndex(cp);
            if (glyph == 0) continue;
            const points = (try font.load(arena, glyph)).points;
            if (points.len <= 2) continue;
            var best: i64 = points[0].y;
            for (points[1..]) |p| best = if (blue.flags.top) @max(best, p.y) else @min(best, p.y);
            values[count] = best;
            count += 1;
        }
        std.sort.insertion(i64, values[0..count], {}, std.sort.asc(i64));
        if (count > 0) median.* = values[count / 2];
    }
    var ref = medians[0] orelse medians[1] orelse return null;
    var shoot = medians[1] orelse ref;
    if (shoot != ref and blue.flags.top != (shoot < ref)) {
        ref = @divTrunc(shoot + ref, 2);
        shoot = ref;
    }
    return .{ .ref = ref, .shoot = shoot, .ascender = 0, .descender = 0, .flags = blue.flags };
}

// --- One size of a font ---

const ScaledBlue = struct {
    ref: i64,
    shoot: i64,
    ref_fit: i64,
    shoot_fit: i64,
    active: bool,
    flags: BlueFlags,
};

const Scaled = struct { scale: i64, blues: [6]ScaledBlue, count: usize };

fn scaleMetrics(m: *const Metrics, unscaled: i64, cjk: bool) Scaled {
    var scale = unscaled;
    // Adjust the scale so that the x-height covers whole pixels.
    for (m.blues[0..m.blue_count]) |b| {
        if (!b.flags.x_height) continue;
        const scaled = fixed.mul(b.shoot, scale);
        const fitted = (scaled + 40) & ~@as(i64, 63);
        if (scaled != fitted and scaled != 0) {
            const new_scale = fixed.mulDiv(scale, fitted, scaled);
            var max_height = m.units_per_em;
            for (m.blues[0..m.blue_count]) |o| max_height = @max(max_height, o.ascender, -o.descender);
            if (@abs(fixed.mul(max_height, new_scale - scale)) < 128) scale = new_scale;
        }
        break;
    }
    var out: Scaled = .{ .scale = scale, .blues = undefined, .count = m.blue_count };
    for (m.blues[0..m.blue_count], out.blues[0..m.blue_count]) |b, *s| {
        s.* = .{ .ref = b.ref, .shoot = b.shoot, .ref_fit = 0, .shoot_fit = 0, .active = false, .flags = b.flags };
        const dist = fixed.mul(b.ref - b.shoot, scale);
        if (@abs(dist) > 48) continue;
        s.ref_fit = round(fixed.mul(b.ref, scale));
        if (cjk) {
            const above = fixed.div(s.ref_fit, scale) - b.shoot;
            const delta = fixed.mul(@intCast(@abs(above)), scale);
            const fitted = if (delta < 32) 0 else round(delta);
            s.shoot_fit = s.ref_fit - if (above < 0) -fitted else fitted;
            s.active = true;
            continue;
        }
        const delta: i64 = if (@abs(dist) < 32) 0 else if (@abs(dist) < 48) 32 else 64;
        s.shoot_fit = s.ref_fit - if (dist < 0) -delta else delta;
        s.active = true;
    }
    return out;
}

/// Scales an outline from font units to 1/64 pixels, fitting it vertically, and
/// also horizontally if it is treated like CJK.
/// `size` is the font size in 1/64 pixels.
pub fn apply(h: *const AutoHinter, gpa: Allocator, glyph: u16, outline: Outline, units_per_em: f32, size: i32) Allocator.Error!void {
    if (outline.points.len == 0) return;
    const upem: i64 = @intFromFloat(units_per_em);
    const scale = fixed.div(size, upem);
    const style: GlyphStyle = if (glyph < h.styles.len) h.styles[glyph] else .{};
    const cjk = scripts[@backingInt(style.script)].cjk;
    const metrics = &h.metrics[@backingInt(style.script)];
    if (metrics.* == null) {
        for (outline.points) |*p| {
            p.x = clampCoordinate(fixed.mul(p.x, scale));
            p.y = clampCoordinate(fixed.mul(p.y, scale));
        }
        return;
    }
    const m = &metrics.*.?;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const scaled = scaleMetrics(m, scale, cjk);
    var g: Glyph = try .init(arena_state.allocator(), outline, scale, scaled.scale, upem);
    g.cjk = cjk;
    try g.fit(m, &scaled, style);
    if (cjk) {
        var side: Glyph = try .init(arena_state.allocator(), try turned(arena_state.allocator(), outline), scale, scale, upem);
        side.cjk = true;
        side.sideways = true;
        var side_metrics = m.*;
        side_metrics.standard_width = m.standard_width_sideways;
        try side.fit(&side_metrics, &.{ .scale = scale, .blues = undefined, .count = 0 }, style);
        for (g.points, side.points) |*p, s| p.x = s.y;
    }
    for (outline.points, g.points) |*out, p| {
        out.x = clampCoordinate(p.x);
        out.y = clampCoordinate(p.y);
    }
}

fn clampCoordinate(v: i64) i32 {
    return @intCast(std.math.clamp(v, -(1 << 26), 1 << 26));
}

// --- One glyph ---

const Direction = enum(i8) {
    none = 4,
    right = 1,
    left = -1,
    up = 2,
    down = -2,

    fn of(dx: i64, dy: i64) Direction {
        const dir: Direction, const long, const short = if (dy >= dx)
            (if (dy >= -dx) .{ .up, dy, dx } else .{ .left, -dx, dy })
        else if (dy >= -dx) .{ .right, dx, dy } else .{ .down, -dy, dx };
        return if (long <= 14 * @as(i64, @intCast(@abs(short)))) .none else dir;
    }

    fn horizontal(d: Direction) bool {
        return d == .left or d == .right;
    }

    fn opposite(a: Direction, b: Direction) bool {
        return @backingInt(a) + @backingInt(b) == 0;
    }
};

const Point = struct {
    /// Font units.
    fx: i64,
    fy: i64,
    /// Scaled, before and after fitting.
    oy: i64,
    x: i64,
    y: i64,
    u: i64 = 0,
    v: i64 = 0,
    next: usize,
    prev: usize,
    in: Direction = .none,
    out: Direction = .none,
    on: bool,
    weak: bool = false,
    touched: bool = false,
};

const Segment = struct {
    first: usize,
    last: usize,
    dir: Direction,
    pos: i64 = 0,
    delta: i64 = 0,
    min: i64 = 0,
    max: i64 = 0,
    height: i64 = 0,
    round: bool = false,
    score: i64 = 32000,
    /// How far it runs along the linked one. Only for CJK.
    len: i64 = 0,
    link: ?usize = null,
    serif: ?usize = null,
    edge: ?usize = null,
    /// Next segment on the same edge.
    next: usize = 0,
};

const Edge = struct {
    first: usize,
    last: usize,
    dir: Direction,
    fpos: i64,
    opos: i64,
    pos: i64,
    scale: i64 = 0,
    round: bool = false,
    done: bool = false,
    link: ?usize = null,
    serif: ?usize = null,
    blue: ?i64 = null,
};

const Glyph = struct {
    arena: Allocator,
    points: []Point,
    contours: []Contour,
    segments: std.ArrayList(Segment) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    major: Direction,
    upem: i64,
    y_scale: i64,
    cjk: bool = false,
    /// Whether x and y are swapped.
    sideways: bool = false,

    const Contour = struct { start: usize, end: usize };

    fn init(arena: Allocator, outline: Outline, x_scale: i64, y_scale: i64, upem: i64) Allocator.Error!Glyph {
        const points = try arena.alloc(Point, outline.points.len);
        var contours: std.ArrayList(Contour) = .empty;
        var area: i64 = 0;
        var start: usize = 0;
        for (outline.ends) |end| {
            if (end <= start) continue;
            try contours.append(arena, .{ .start = start, .end = end });
            var previous = outline.points[end - 1];
            for (outline.points[start..end], start..) |p, i| {
                points[i] = .{
                    .fx = p.x,
                    .fy = p.y,
                    .x = fixed.mul(p.x, x_scale),
                    .y = fixed.mul(p.y, y_scale),
                    .oy = fixed.mul(p.y, y_scale),
                    .on = p.on,
                    .next = if (i + 1 == end) start else i + 1,
                    .prev = if (i == start) end - 1 else i - 1,
                };
                area += (@as(i64, p.y) - previous.y) * (@as(i64, p.x) + previous.x);
                previous = p;
            }
            start = end;
        }
        var g: Glyph = .{
            .arena = arena,
            .points = points[0..start],
            .contours = contours.items,
            .major = if (area > 0) .right else .left,
            .upem = upem,
            .y_scale = y_scale,
        };
        try g.computeDirections();
        return g;
    }

    /// Finds the direction in which the outline enters and leaves each point, and
    /// marks points that do not shape the glyph as weak.
    fn computeDirections(g: *Glyph) Allocator.Error!void {
        const points = g.points;
        const near = @divTrunc(20 * g.upem, 2048);
        // Neighbours after skipping points too close together.
        const far_next = try g.arena.alloc(usize, points.len);
        const far_prev = try g.arena.alloc(usize, points.len);
        for (far_next, far_prev, 0..) |*n, *p, i| {
            n.* = i;
            p.* = i;
        }
        for (g.contours) |c| {
            var first = c.start;
            var previous = points[first].prev;
            while (previous != c.start) {
                const p = points[first];
                const q = points[previous];
                if (@abs(p.fx - q.fx) + @abs(p.fy - q.fy) >= 2 * near - 1) break;
                first = previous;
                previous = points[previous].prev;
            }
            var current = first;
            far_next[current] = first;
            far_prev[first] = current;
            var next = first;
            var dx: i64 = 0;
            var dy: i64 = 0;
            while (true) {
                const at = next;
                next = points[at].next;
                dx += points[next].fx - points[at].fx;
                dy += points[next].fy - points[at].fy;
                if (@abs(dx) + @abs(dy) < near) {
                    points[next].weak = true;
                } else {
                    far_next[current] = next;
                    far_prev[next] = current;
                    const dir: Direction = .of(dx, dy);
                    points[current].out = dir;
                    current = points[current].next;
                    while (current != next) : (current = points[current].next) {
                        points[current].in = dir;
                        points[current].out = dir;
                    }
                    points[next].in = dir;
                    far_next[current] = first;
                    far_prev[first] = current;
                    dx = 0;
                    dy = 0;
                }
                if (next == first) break;
            }
        }
        // Runs of slanted vectors in one quadrant act as a single long one.
        for (points, 0..) |*p, i| {
            if (p.weak or p.in != .none or p.out != .none) continue;
            const n = far_next[i];
            const q = far_prev[i];
            if ((p.fx - points[q].fx) ^ (points[n].fx - p.fx) >= 0 and (p.fy - points[q].fy) ^ (points[n].fy - p.fy) >= 0) {
                p.weak = true;
                far_next[q] = n;
                far_prev[n] = q;
            }
        }
        for (points, 0..) |*p, i| {
            if (p.weak) continue;
            if (!p.on) {
                p.weak = true;
            } else if (p.out == p.in) {
                if (p.out != .none) {
                    p.weak = true;
                    continue;
                }
                const n = far_next[i];
                const q = far_prev[i];
                if (cornerIsFlat(p.fx - points[q].fx, p.fy - points[q].fy, points[n].fx - p.fx, points[n].fy - p.fy)) {
                    far_next[q] = n;
                    far_prev[n] = q;
                    p.weak = true;
                }
            } else if (p.in.opposite(p.out)) {
                p.weak = true;
            }
        }
    }

    /// Collects runs of points that move horizontally.
    fn computeSegments(g: *Glyph) Allocator.Error!void {
        const points = g.points;
        for (points) |*p| {
            p.u = p.fy;
            p.v = p.fx;
        }
        const Extent = struct {
            min_pos: i64 = 32000,
            max_pos: i64 = -32000,
            min: i64 = 32000,
            max: i64 = -32000,
            min_control: bool = false,
            max_control: bool = false,
            min_on: i64 = 32000,
            max_on: i64 = -32000,

            fn store(e: @This(), s: *Segment, flat_threshold: i64) void {
                s.pos = (e.min_pos + e.max_pos) >> 1;
                s.delta = (e.max_pos - e.min_pos) >> 1;
                s.round = (e.min_control or e.max_control) and e.max_on - e.min_on < flat_threshold;
                s.min = e.min;
                s.max = e.max;
                s.height = e.max - e.min;
            }
        };
        const flat_threshold = @divTrunc(g.upem, 14);
        const segments = &g.segments;
        for (g.contours) |c| {
            var at = c.start;
            var current: ?Extent = null;
            var previous: ?Extent = null;
            if (points[points[at].prev].out.horizontal() and points[at].out.horizontal()) {
                // Already inside a segment: go back to where it starts.
                const stop = at;
                while (true) {
                    at = points[at].prev;
                    if (!points[at].out.horizontal()) {
                        at = points[at].next;
                        break;
                    }
                    if (at == stop) break;
                }
            }
            const last = at;
            var passed = false;
            while (true) : (at = points[at].next) {
                const p = &points[at];
                if (current) |*e| {
                    e.min_pos = @min(e.min_pos, p.u);
                    e.max_pos = @max(e.max_pos, p.u);
                    if (p.v < e.min) {
                        e.min = p.v;
                        e.min_control = !p.on;
                    }
                    if (p.v > e.max) {
                        e.max = p.v;
                        e.max_control = !p.on;
                    }
                    if (p.on) {
                        e.min_on = @min(e.min_on, p.v);
                        e.max_on = @max(e.max_on, p.v);
                    }
                    const n = segments.items.len;
                    const s = &segments.items[n - 1];
                    if (p.out != s.dir or at == last) {
                        if (previous == null or s.first != segments.items[n - 2].last) {
                            s.last = at;
                            e.store(s, flat_threshold);
                            previous = e.*;
                        } else {
                            // It starts where the previous one ended: merge them.
                            const before = &segments.items[n - 2];
                            const old = &previous.?;
                            if (points[before.last].in == p.in) {
                                e.min_pos = @min(e.min_pos, old.min_pos);
                                e.max_pos = @max(e.max_pos, old.max_pos);
                                if (old.min < e.min) {
                                    e.min = old.min;
                                    e.min_control = old.min_control;
                                }
                                if (old.max > e.max) {
                                    e.max = old.max;
                                    e.max_control = old.max_control;
                                }
                                e.min_on = @min(e.min_on, old.min_on);
                                e.max_on = @max(e.max_on, old.max_on);
                                before.last = at;
                                e.store(before, flat_threshold);
                            } else if (@abs(old.max - old.min) > @abs(e.max - e.min)) {
                                old.min_pos = @min(old.min_pos, e.min_pos);
                                old.max_pos = @max(old.max_pos, e.max_pos);
                                before.last = at;
                                before.pos = (old.min_pos + old.max_pos) >> 1;
                                before.delta = (old.max_pos - old.min_pos) >> 1;
                            } else {
                                e.min_pos = @min(e.min_pos, old.min_pos);
                                e.max_pos = @max(e.max_pos, old.max_pos);
                                s.last = at;
                                e.store(s, flat_threshold);
                                before.* = s.*;
                                previous = e.*;
                            }
                            segments.items.len -= 1;
                        }
                        current = null;
                    }
                }
                if (at == last) {
                    if (passed) break;
                    passed = true;
                }
                if (current == null and (p.out.horizontal() or p.prev == at)) {
                    if (segments.items.len > 1000) {
                        segments.items.len = 0;
                        return;
                    }
                    try segments.append(g.arena, .{ .first = at, .last = at, .dir = p.out });
                    if (p.prev == at) {
                        const s = &segments.items[segments.items.len - 1];
                        s.pos = p.u;
                        s.round = !p.on;
                        s.min = p.v;
                        s.max = p.v;
                    } else current = .{
                        .min_pos = p.u,
                        .max_pos = p.u,
                        .min = p.v,
                        .max = p.v,
                        .min_control = !p.on,
                        .max_control = !p.on,
                        .min_on = if (p.on) p.v else 32000,
                        .max_on = if (p.on) p.v else -32000,
                    };
                }
            }
        }
        // Lengthen segments whose neighbours continue outwards, to tell serifs.
        for (segments.items) |*s| {
            const first = points[s.first].v;
            const last = points[s.last].v;
            const before = points[points[s.first].prev].v;
            const after = points[points[s.last].next].v;
            if (first < last) {
                if (before < first) s.height += (first - before) >> 1;
                if (after > last) s.height += (after - last) >> 1;
            } else {
                if (before > first) s.height += (before - first) >> 1;
                if (after < last) s.height += (last - after) >> 1;
            }
        }
    }

    /// Pairs facing segments into strokes.
    fn linkSegments(g: *Glyph, widths: []const i64) void {
        const segments = g.segments.items;
        const max_width = if (widths.len > 0) widths[widths.len - 1] else 0;
        const len_threshold = @max(1, @divTrunc(8 * g.upem, 2048));
        const len_score = @divTrunc(6000 * g.upem, 2048);
        for (segments, 0..) |*a, i| {
            if (a.dir != g.major) continue;
            for (segments, 0..) |*b, j| {
                if (!a.dir.opposite(b.dir) or b.pos <= a.pos) continue;
                const len = @min(a.max, b.max) - @max(a.min, b.min);
                if (len < len_threshold) continue;
                const dist = b.pos - a.pos;
                const demerit = if (max_width != 0) blk: {
                    const delta = @divTrunc(dist << 10, max_width) - (1 << 10);
                    break :blk if (delta > 10000) 32000 else if (delta > 0) @divTrunc(delta * delta, 3000) else 0;
                } else dist;
                const score = demerit + @divTrunc(len_score, len);
                if (score < a.score) {
                    a.score = score;
                    a.link = j;
                }
                if (score < b.score) {
                    b.score = score;
                    b.link = i;
                }
            }
        }
        for (segments, 0..) |*a, i| {
            const b = a.link orelse continue;
            if (segments[b].link != i) {
                a.link = null;
                a.serif = segments[b].link;
            }
        }
    }

    /// Pairs facing segments, taking strokes that cross others into account.
    fn linkSegmentsCjk(g: *Glyph) void {
        const segments = g.segments.items;
        const len_threshold = @divTrunc(8 * g.upem, 2048);
        const dist_threshold = fixed.div(64 * 3, g.y_scale);
        for (segments, 0..) |*a, i| {
            if (a.dir != g.major) continue;
            for (segments, 0..) |*b, j| {
                if (!a.dir.opposite(b.dir) or b.pos < a.pos) continue;
                const dist = b.pos - a.pos;
                const len = @min(a.max, b.max) - @max(a.min, b.min);
                if (len < len_threshold) continue;
                for ([_]*Segment{ a, b }, [_]usize{ j, i }) |s, other| {
                    if (dist * 8 < s.score * 9 and (dist * 8 < s.score * 7 or s.len < len)) {
                        s.score = dist;
                        s.len = len;
                        s.link = other;
                    }
                }
            }
        }
        // A thin stroke inside of a thicker pair wins, or both lose.
        for (segments, 0..) |*a, i| {
            if (a.score >= dist_threshold) continue;
            const a_link = a.link orelse continue;
            const a_other = &segments[a_link];
            if (a_other.link != i or a_other.pos <= a.pos) continue;
            for (segments, 0..) |*b, j| {
                if (b.pos > a.pos or i == j) continue;
                const b_link = b.link orelse continue;
                const b_other = &segments[b_link];
                if (b_other.link != j or b_other.pos < a_other.pos) continue;
                if (a.pos == b.pos and a_other.pos == b_other.pos) continue;
                if (b.score <= a.score or a.score * 4 <= b.score) continue;
                if (a.len < b.len * 3) {
                    a.link = null;
                    a_other.link = null;
                    break;
                }
                for (segments) |*s| {
                    if (s.link == j) {
                        s.link = null;
                        s.serif = a_link;
                    } else if (s.link == b_link) {
                        s.link = null;
                        s.serif = i;
                    }
                }
            }
        }
        for (segments, 0..) |*a, i| {
            const b = segments[a.link orelse continue];
            if (b.link == i) continue;
            a.link = null;
            if (b.score < dist_threshold or a.score < b.score * 4) a.serif = b.link;
        }
    }

    /// Finds the nearest edge a segment fits on, for CJK. The other sides of the
    /// strokes must be near each other as well.
    fn matchingEdge(g: *Glyph, s: *const Segment, threshold: i64) ?*Edge {
        const segments = g.segments.items;
        var best: ?*Edge = null;
        var best_dist: i64 = std.math.maxInt(i64);
        edges: for (g.edges.items) |*e| {
            const dist: i64 = @intCast(@abs(s.pos - e.fpos));
            if (dist >= threshold or e.dir != s.dir or dist >= best_dist) continue;
            if (s.link) |link| {
                var at = e.first;
                while (true) {
                    if (segments[at].link) |other| {
                        if (@abs(segments[link].pos - segments[other].pos) >= threshold) continue :edges;
                    }
                    at = segments[at].next;
                    if (at == e.first) break;
                }
            }
            best_dist = dist;
            best = e;
        }
        return best;
    }

    /// Groups segments at the same height into edges, ordered bottom to top.
    fn computeEdges(g: *Glyph, m: *const Metrics) Allocator.Error!void {
        const segments = g.segments.items;
        const scale = g.y_scale;
        const width_threshold = fixed.div(32, scale);
        const nearness = @divTrunc(m.standard_width, 5);
        const distance_threshold = if (g.cjk and fixed.mul(nearness, scale) <= 16) nearness else fixed.div(@min(16, fixed.mul(nearness, scale)), scale);
        const edges = &g.edges;
        // Points without a direction only join edges that exist by then.
        for ([_]bool{ false, true }) |directionless| for (segments, 0..) |*s, i| {
            if ((s.dir == .none and !g.cjk) != directionless) continue;
            if (!directionless and !g.cjk and s.delta > width_threshold) continue;
            const found = if (g.cjk) g.matchingEdge(s, distance_threshold) else for (edges.items) |*e| {
                if (@abs(s.pos - e.fpos) < distance_threshold and (directionless or e.dir == s.dir)) break e;
            } else null;
            if (found) |e| {
                s.next = e.first;
                segments[e.last].next = i;
                e.last = i;
            } else if (!directionless) {
                var at = edges.items.len;
                while (at > 0) : (at -= 1) {
                    const below = edges.items[at - 1].fpos;
                    if (below < s.pos or (below == s.pos and s.dir == g.major)) break;
                }
                const opos = fixed.mul(s.pos, scale);
                try edges.insert(g.arena, at, .{ .first = i, .last = i, .dir = s.dir, .fpos = s.pos, .opos = opos, .pos = opos });
                s.next = i;
            }
        };
        for (edges.items, 0..) |e, i| {
            var s = e.first;
            while (true) {
                segments[s].edge = i;
                s = segments[s].next;
                if (s == e.first) break;
            }
        }
        for (edges.items, 0..) |*e, i| {
            var round_count: usize = 0;
            var straight_count: usize = 0;
            var at = e.first;
            while (true) {
                const s = &segments[at];
                if (s.round) round_count += 1 else straight_count += 1;
                const serif_edge = if (s.serif) |x| segments[x].edge else null;
                const is_serif = serif_edge != null and serif_edge.? != i;
                const linked = if (s.link) |l| segments[l].edge != null else false;
                if (linked or is_serif) {
                    const other = &segments[if (is_serif) s.serif.? else s.link.?];
                    var target = if (is_serif) e.serif else e.link;
                    if (target == null or @abs(s.pos - other.pos) < @abs(e.fpos - edges.items[target.?].fpos)) target = other.edge;
                    if (is_serif) e.serif = target else e.link = target;
                }
                at = s.next;
                if (at == e.first) break;
            }
            e.round = round_count > 0 and round_count >= straight_count;
            if (e.serif != null and e.link != null) e.serif = null;
        }
    }

    /// Finds the closest blue zone for every edge.
    fn computeBlueEdges(g: *Glyph, scaled: *const Scaled) void {
        for (g.edges.items) |*e| {
            var best = @min(32, fixed.mul(@divTrunc(g.upem, 40), scaled.scale));
            for (scaled.blues[0..scaled.count]) |b| {
                if (!b.active) continue;
                // Tops are drawn against the major direction, bottoms along it.
                if (b.flags.top == (e.dir == g.major)) continue;
                if (g.cjk) {
                    const over = @abs(e.fpos - b.ref) > @abs(e.fpos - b.shoot);
                    const dist = fixed.mul(@intCast(@abs(e.fpos - if (over) b.shoot else b.ref)), scaled.scale);
                    if (dist < best) {
                        best = dist;
                        e.blue = if (over) b.shoot_fit else b.ref_fit;
                    }
                    continue;
                }
                const dist = fixed.mul(@intCast(@abs(e.fpos - b.ref)), scaled.scale);
                if (dist < best) {
                    best = dist;
                    e.blue = b.ref_fit;
                }
                if (e.round and dist != 0 and b.flags.top != (e.fpos < b.ref)) {
                    const overshoot = fixed.mul(@intCast(@abs(e.fpos - b.shoot)), scaled.scale);
                    if (overshoot < best) {
                        best = overshoot;
                        e.blue = b.shoot_fit;
                    }
                }
            }
        }
    }

    fn fit(g: *Glyph, m: *const Metrics, scaled: *const Scaled, style: GlyphStyle) Allocator.Error!void {
        try g.computeSegments();
        if (g.cjk) g.linkSegmentsCjk() else g.linkSegments(m.widths[0..m.width_count]);
        try g.computeEdges(m);

        if (g.cjk or !style.nonbase) g.computeBlueEdges(scaled);

        g.fitEdges();
        for (g.segments.items) |s| {
            const e = s.edge orelse continue;
            var at = s.first;
            while (true) : (at = g.points[at].next) {
                const edge = g.edges.items[e];
                if (g.cjk) g.points[at].y += edge.pos - edge.opos else g.points[at].y = edge.pos;
                g.points[at].touched = true;
                if (at == s.last) break;
            }
        }
        g.alignStrongPoints();
        g.alignWeakPoints();
    }

    /// The main step: decides where every edge goes.
    fn fitEdges(g: *Glyph) void {
        const edges = g.edges.items;
        var anchor: ?usize = null;
        for (edges, 0..) |*e, i| {
            if (e.done) continue;
            var base = i;
            var other = e.link;
            if (e.blue == null) {
                const l = e.link orelse continue;
                if (edges[l].blue == null) continue;
                base = l;
                other = i;
            }
            edges[base].pos = edges[base].blue.?;
            edges[base].done = true;
            if (other) |o| if (edges[o].blue == null) {
                edges[o].pos = edges[base].pos + (edges[o].opos - edges[base].opos);
                edges[o].done = true;
            };
            if (anchor == null) anchor = i;
        }
        if (g.cjk) return g.fitStrokesCjk(anchor != null);

        var leftovers = false;
        for (edges, 0..) |*e, i| {
            if (e.done) continue;
            const l = e.link orelse {
                leftovers = true;
                continue;
            };
            const other = &edges[l];
            if (other.blue != null) {
                e.pos = other.pos + (e.opos - other.opos);
                e.done = true;
                continue;
            }
            const len = other.opos - e.opos;
            const origin = if (anchor) |a| edges[a].pos + (e.opos - edges[a].opos) else e.opos;
            if (anchor != null and other.done) {
                e.pos = other.pos - len;
            } else if (len < 96) {
                // Center thin strokes on, or between, pixel rows.
                const center = origin + (len >> 1);
                var at = round(center);
                const up: i64, const down: i64 = if (len <= 64) .{ 32, 32 } else .{ 38, 26 };
                if (@abs(center - (at - up)) < @abs(center - (at + down))) at -= up else at += down;
                e.pos = at - @divTrunc(len, 2);
                other.pos = if (anchor == null) e.pos + len else at + @divTrunc(len, 2);
            } else if (anchor == null) {
                e.pos = round(e.opos);
                other.pos = e.pos + len;
            } else {
                const center = origin + (len >> 1);
                const low = round(origin);
                const high = round(origin + len) - len;
                e.pos = if (@abs(low + (len >> 1) - center) < @abs(high + (len >> 1) - center)) low else high;
                other.pos = e.pos + len;
            }
            if (anchor == null) {
                anchor = i;
                e.done = true;
                // The linked edge is visited again, and then keeps its distance.
                continue;
            }
            e.done = true;
            other.done = true;
            g.keepOrder(i);
        }

        if (!leftovers and anchor != null) return;
        for (edges, 0..) |*e, i| {
            if (e.done) continue;
            var delta: i64 = 1000;
            if (e.serif) |s| {
                delta = @intCast(@abs(edges[s].opos - e.opos));
                if (delta < 64 + 32 and g.separated(@min(i, s), @max(i, s))) continue;
            }
            if (delta < 64 + 16) {
                const s = &edges[e.serif.?];
                e.pos = s.pos + (e.opos - s.opos);
            } else if (anchor == null) {
                e.pos = round(e.opos);
                anchor = i;
            } else {
                var before: ?usize = null;
                var after: ?usize = null;
                for (edges[0..i], 0..) |b, j| {
                    if (b.done) before = j;
                }
                for (edges[i + 1 ..], i + 1..) |a, j| if (a.done) {
                    after = j;
                    break;
                };
                if (before != null and after != null) {
                    const b = edges[before.?];
                    const a = edges[after.?];
                    e.pos = if (a.opos == b.opos) b.pos else b.pos + fixed.mulDiv(e.opos - b.opos, a.pos - b.pos, a.opos - b.opos);
                } else {
                    const a = edges[anchor.?];
                    e.pos = a.pos + ((e.opos - a.opos + 16) & ~@as(i64, 31));
                }
            }
            e.done = true;
            g.keepOrder(i);
            if (i + 1 < edges.len and edges[i + 1].done and e.pos > edges[i + 1].pos) if (e.link) |l| {
                if (i > 0 and @abs(edges[l].pos - edges[i - 1].pos) > 16) e.pos = edges[i + 1].pos;
            };
        }
    }

    /// Moves strokes that are not on blue zones, and whatever hangs on to them.
    fn fitStrokesCjk(g: *Glyph, anchored: bool) void {
        const edges = g.edges.items;
        var leftovers: usize = 0;
        var any = anchored;
        var last_stroke: ?i64 = null;
        // Sideways, later strokes move along with the first one.
        var carried: i64 = 0;
        for (edges, 0..) |*e, i| {
            if (e.done) continue;
            const l = e.link orelse {
                leftovers += 1;
                continue;
            };
            const other = &edges[l];
            if (last_stroke) |last| if (e.pos < last + 64 or other.pos < last + 64) {
                leftovers += 1;
                continue;
            };
            e.done = true;
            if (other.blue != null) {
                e.pos = other.pos + (e.opos - other.opos);
            } else if (l < i) {
                last_stroke = e.pos;
                e.pos = other.pos + (e.opos - other.opos);
            } else {
                const len = other.opos - e.opos;
                const start = @divTrunc(e.opos + other.opos, 2) + carried - @divTrunc(len, 2);
                const gap: i64 = if (g.sideways) 15 else 9;
                const shift = strokeShift(start, len, if (e.round and other.round) gap else @divTrunc(gap, 3));
                if (g.sideways and !any) carried = shift;
                e.pos = start + shift;
                other.pos = e.pos + len;
                other.done = true;
                last_stroke = other.pos;
                any = true;
            }
        }
        if (g.sideways) evenOut(edges);
        if (leftovers == 0 and any) return;
        for (edges) |*e| {
            if (e.done) continue;
            const s = e.serif orelse continue;
            e.done = true;
            e.pos = edges[s].pos + (e.opos - edges[s].opos);
            leftovers -|= 1;
        }
        if (leftovers == 0) return;
        for (edges, 0..) |*e, i| {
            if (e.done) continue;
            const before = for (0..i) |k| {
                if (edges[i - 1 - k].done) break &edges[i - 1 - k];
            } else null;
            const after = for (edges[i + 1 ..]) |*a| {
                if (a.done) break a;
            } else null;
            if (before != null and after != null) {
                const b = before.?;
                const a = after.?;
                e.pos = if (a.fpos == b.fpos) b.pos else b.pos + fixed.mulDiv(e.fpos - b.fpos, a.pos - b.pos, a.fpos - b.fpos);
            } else if (before orelse after) |near| {
                e.pos = near.pos + (e.opos - near.opos);
            }
        }
    }

    /// Keeps the third stroke of shapes like the letter m as far from the second as
    /// that is from the first.
    fn evenOut(edges: []Edge) void {
        const at: [3]usize = switch (edges.len) {
            6 => .{ 0, 2, 4 },
            12 => .{ 1, 5, 9 },
            else => return,
        };
        for (at) |i| if (edges[i].link != i + 1) return;
        const a, const b, const c = .{ edges[at[0]], edges[at[1]], edges[at[2]] };
        if (@abs((b.opos - a.opos) - (c.opos - b.opos)) >= 8) return;
        const delta = c.pos - (2 * b.pos - a.pos);
        for ([_]usize{ at[2], at[2] + 1 }) |i| {
            edges[i].pos -= delta;
            edges[i].done = true;
        }
        if (edges.len == 12) {
            edges[8].pos -= delta;
            edges[11].pos -= delta;
        }
    }

    /// How far to move a stroke so that one of its sides meets a pixel border, as
    /// far as that improves it.
    fn strokeShift(bottom: i64, len: i64, gap: i64) i64 {
        const threshold: i64 = 64 - gap;
        const below1 = bottom & 63;
        const below2 = bottom + len & 63;
        if (below1 == 0 or below2 == 0) return 0;
        const above1 = 64 - below1;
        const above2 = 64 - below2;
        var shift: i64 = 0;
        if (len <= threshold) {
            if (below2 < len) shift = if (above1 <= below2) above1 else -below2;
        } else {
            if (@max(below1, above1, below2, above2) >= threshold) return 0;
            var rest = len & 63;
            if (rest < 32) {
                if (above1 <= rest or below2 <= rest) return 0;
            } else rest = 64 - threshold;
            const down1 = threshold - above1;
            const up1 = above1 - rest;
            const up2 = threshold - below2;
            const down2 = below2 - rest;
            const first = if (down1 <= up1) -down1 else up1;
            const second = if (down2 <= up2) -down2 else up2;
            shift = if (@abs(first) <= @abs(second)) first else second;
        }
        return std.math.clamp(shift, -14, 14);
    }

    /// Stops an edge from passing the one below, unless its stroke would vanish.
    fn keepOrder(g: *Glyph, i: usize) void {
        const edges = g.edges.items;
        if (i == 0 or edges[i].pos >= edges[i - 1].pos) return;
        const l = edges[i].link orelse return;
        if (@abs(edges[l].pos - edges[i - 1].pos) > 16) edges[i].pos = edges[i - 1].pos;
    }

    /// Whether another edge lies between a supposed serif and its base.
    fn separated(g: *Glyph, bottom: usize, top: usize) bool {
        const range = g.edgeRange(bottom);
        const other = g.edgeRange(top);
        const min = @min(range[0], other[0]);
        const max = @max(range[1], other[1]);
        for (bottom + 1..top) |i| {
            const r = g.edgeRange(i);
            if (!(r[1] < min or r[0] > max)) return true;
        }
        return false;
    }

    fn edgeRange(g: *Glyph, i: usize) [2]i64 {
        const e = g.edges.items[i];
        const a = g.segments.items[e.first];
        const b = g.segments.items[e.last];
        const v = [4]i64{ g.points[a.first].v, g.points[a.last].v, g.points[b.first].v, g.points[b.last].v };
        return .{ std.mem.min(i64, &v), std.mem.max(i64, &v) };
    }

    /// Places remaining significant points in proportion between edges.
    fn alignStrongPoints(g: *Glyph) void {
        const edges = g.edges.items;
        if (edges.len == 0) return;
        for (g.points) |*p| {
            if (p.touched or p.weak) continue;
            const first = edges[0];
            const last = edges[edges.len - 1];
            if (p.fy <= first.fpos) {
                p.y = first.pos - (first.opos - p.oy);
            } else if (p.fy >= last.fpos) {
                p.y = last.pos + (p.oy - last.opos);
            } else {
                var i: usize = 0;
                while (edges[i].fpos < p.fy) i += 1;
                if (edges[i].fpos == p.fy) {
                    p.y = edges[i].pos;
                } else {
                    const before = &edges[i - 1];
                    if (before.scale == 0) before.scale = fixed.div(edges[i].pos - before.pos, edges[i].fpos - before.fpos);
                    p.y = before.pos + fixed.mul(p.fy - before.fpos, before.scale);
                }
            }
            p.touched = true;
        }
    }

    /// Moves all other points along with their neighbours on the contour.
    fn alignWeakPoints(g: *Glyph) void {
        for (g.contours) |c| {
            const points = g.points[c.start..c.end];
            const first = for (points, 0..) |p, i| {
                if (p.touched) break i;
            } else continue;
            var last = first;
            for (points[first + 1 ..], first + 1..) |p, i| if (p.touched) {
                interpolate(points[last + 1 .. i], points[last], points[i]);
                last = i;
            };
            if (last == first) {
                const delta = points[first].y - points[first].oy;
                for (points, 0..) |*p, i| if (i != first) {
                    p.y = p.oy + delta;
                };
            } else {
                interpolate(points[last + 1 ..], points[last], points[first]);
                interpolate(points[0..first], points[last], points[first]);
            }
        }
    }

    fn interpolate(points: []Point, ref1: Point, ref2: Point) void {
        const a, const b = if (ref1.oy > ref2.oy) .{ ref2, ref1 } else .{ ref1, ref2 };
        const flat = a.y == b.y or a.oy == b.oy;
        const scale = if (flat) 0 else fixed.div(b.y - a.y, b.oy - a.oy);
        for (points) |*p| {
            p.y = if (p.oy <= a.oy)
                p.oy + a.y - a.oy
            else if (p.oy >= b.oy)
                p.oy + b.y - b.oy
            else if (flat) a.y else a.y + fixed.mul(p.oy - a.oy, scale);
        }
    }
};

fn cornerIsFlat(in_x: i64, in_y: i64, out_x: i64, out_y: i64) bool {
    const whole = hypot(in_x + out_x, in_y + out_y);
    return hypot(in_x, in_y) + hypot(out_x, out_y) - whole < whole >> 4;
}

fn hypot(x: i64, y: i64) i64 {
    const a: i64 = @intCast(@abs(x));
    const b: i64 = @intCast(@abs(y));
    return if (a > b) a + (3 * b >> 3) else b + (3 * a >> 3);
}

test "fixed-point rounding" {
    try std.testing.expectEqual(-1, fixed.mul(-1, 0x8000));
    try std.testing.expectEqual(1, fixed.mul(1, 0x8000));
    try std.testing.expectEqual(-3, fixed.mulDiv(5, -1, 2));
    try std.testing.expectEqual(32768, fixed.div(1024, 2048));
}

test "directions" {
    try std.testing.expectEqual(Direction.right, Direction.of(100, 5));
    try std.testing.expectEqual(Direction.left, Direction.of(-100, 5));
    try std.testing.expectEqual(Direction.none, Direction.of(100, 10));
    try std.testing.expectEqual(Direction.down, Direction.of(0, -3));
}
