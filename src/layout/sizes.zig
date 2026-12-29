const std = @import("std");
const Allocator = std.mem.Allocator;
const css = @import("../css/style.zig");
const Style = css.Style;
const Library = @import("../font/Library.zig");
const FeatureList = @import("../css/font_features.zig").List;
const svg = @import("../image/svg.zig");

pub const unbounded: f32 = 1e8;

pub fn snap(v: f32) f32 {
    return @trunc(v * 64) / 64;
}

pub fn snapUp(v: f32) f32 {
    return @ceil(v * 64) / 64;
}

pub fn sum(values: []const f32) f32 {
    var total: f32 = 0;
    for (values) |v| total += v;
    return total;
}

pub fn gapsBetween(gap: f32, count: usize) f32 {
    return gap * @as(f32, @floatFromInt(count -| 1));
}

/// How much the tracks from `first` take, with the gaps between them.
pub fn spanOf(tracks: []const f32, first: usize, count: usize, gap: f32) f32 {
    return sum(tracks[first..][0..count]) + gapsBetween(gap, count);
}

pub const Distribution = struct {
    start: f32,
    between: f32,

    pub const none: Distribution = .{ .start = 0, .between = 0 };

    pub fn init(how: css.Align, free: f32, count: usize) Distribution {
        const n: f32 = @floatFromInt(count);
        return switch (how) {
            .center => .{ .start = snap(free / 2), .between = 0 },
            .end => .{ .start = free, .between = 0 },
            .space_between => if (count > 1 and free > 0) .{ .start = 0, .between = snap(free / (n - 1)) } else .none,
            .space_around => if (free > 0) .{ .start = snap(free / n / 2), .between = snap(free / n) } else .none,
            .space_evenly => if (free > 0) .{ .start = snap(free / (n + 1)), .between = snap(free / (n + 1)) } else .none,
            else => .none,
        };
    }
};

pub const Edges = struct {
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,
    base: ?f32 = null,

    pub fn init(s: *const Style, container_width: f32) Edges {
        var v: [4]f32 = undefined;
        for (&v, s.border, s.padding) |*e, border, padding| e.* = border.used() + @max(0, snap(padding.resolve(container_width)));
        return .{ .top = v[0], .right = v[1], .bottom = v[2], .left = v[3] };
    }

    pub fn horizontal(e: Edges) f32 {
        return e.left + e.right;
    }
};

pub fn borderWidths(s: *const Style) [4]f32 {
    var v: [4]f32 = undefined;
    for (&v, s.border) |*w, b| w.* = b.used();
    return v;
}

pub fn usedMargins(s: *const Style, container_width: f32) [4]f32 {
    var v: [4]f32 = undefined;
    for (&v, s.margin) |*m, margin| m.* = snap(margin.resolve(container_width));
    return v;
}

pub fn isPercent(l: css.Length) bool {
    return l == .value and l.value.percent != 0;
}

pub fn contentWidth(s: *const Style, value: css.Length, container_width: f32, edges: Edges) ?f32 {
    const w = snap(value.resolveOrNull(container_width) orelse return null);
    return @max(0, if (s.border_box) w - edges.horizontal() else w);
}

/// The width that is the same in every container, if there is one.
pub fn definiteWidth(s: *const Style, value: css.Length, edges: Edges) ?f32 {
    return if (isPercent(value)) null else contentWidth(s, value, 0, edges);
}

pub fn contentHeight(s: *const Style, value: css.Length, edges: Edges) ?f32 {
    if (value != .value or (value.value.percent != 0 and edges.base == null)) return null;
    const h = @max(0, snap(value.resolve(edges.base orelse 0)));
    return if (s.border_box) @max(0, h - edges.top - edges.bottom) else h;
}

pub fn constrainHeight(s: *const Style, height: f32, edges: Edges) f32 {
    var h = height;
    if (contentHeight(s, s.max_height, edges)) |max| h = @min(h, max);
    if (contentHeight(s, s.min_height, edges)) |min| h = @max(h, min);
    return @max(0, h);
}

pub fn replacedSize(s: *const Style, natural: svg.Size, container_width: ?f32, height_base: ?f32) [2]f32 {
    const base = container_width orelse 0;
    var edges: Edges = .init(s, base);
    edges.base = height_base;
    const known = struct {
        fn known(l: css.Length, container: ?f32) css.Length {
            return if (container == null and isPercent(l)) .auto else l;
        }
    }.known;
    const min_w = contentWidth(s, known(s.min_width, container_width), base, edges) orelse 0;
    const max_w = @max(min_w, contentWidth(s, known(s.max_width, container_width), base, edges) orelse unbounded);
    const min_h = contentHeight(s, s.min_height, edges) orelse 0;
    const max_h = @max(min_h, contentHeight(s, s.max_height, edges) orelse unbounded);
    const specified_w = contentWidth(s, known(s.width, container_width), base, edges);
    const specified_h = contentHeight(s, s.height, edges);
    const ratio = if (natural.ratio) |r| (if (r > 0 and std.math.isFinite(r)) r else null) else null;

    if (specified_w) |w| {
        const width = std.math.clamp(w, min_w, max_w);
        const h = specified_h orelse if (ratio) |r| width / r else natural.height orelse 150;
        return .{ width, std.math.clamp(snap(h), min_h, max_h) };
    }
    if (specified_h) |h| {
        const height = std.math.clamp(h, min_h, max_h);
        const w = if (ratio) |r| height * r else natural.width orelse 300;
        return .{ std.math.clamp(snap(w), min_w, max_w), height };
    }
    var w = natural.width orelse if (natural.height != null and ratio != null)
        natural.height.? * ratio.?
    else if (ratio != null)
        @max(0, base - usedMargins(s, base)[1] - usedMargins(s, base)[3] - edges.horizontal())
    else
        300;
    var h = natural.height orelse if (ratio) |r| w / r else 150;
    if (ratio) |r| {
        if (w > max_w) {
            w = max_w;
            h = w / r;
        }
        if (h > max_h) {
            h = max_h;
            w = h * r;
        }
        if (w < min_w) {
            w = min_w;
            h = w / r;
        }
        if (h < min_h) {
            h = min_h;
            w = h * r;
        }
    }
    if (ratio != null and natural.width == null and natural.height == null) w = snap(h) * ratio.?;
    return .{ std.math.clamp(snap(w), min_w, max_w), std.math.clamp(snap(h), min_h, max_h) };
}

pub fn textStyle(lib: *Library, s: *const Style) Allocator.Error!Library.TextStyle {
    const request: Library.Request = .{ .families = s.font_family, .weight = s.font_weight, .italic = s.italic, .allowed = s.synthesis };
    const choice: @import("../font/WebFonts.zig").Choice = if (s.fonts) |f| try f.select(request) else .{ .face = try lib.select(request), .web = null };
    return .{
        .face = choice.face,
        .web = choice.web,
        .size = s.font_size,
        .letter_spacing = s.letter_spacing,
        .features = try featuresOf(lib, s),
    };
}

fn featuresOf(lib: *Library, s: *const Style) Allocator.Error!*const Library.Text.Features {
    if (s.variant == @TypeOf(s.variant){} and s.feature_settings.len == 0 and s.letter_spacing == 0 and s.language.len == 0) return &Library.Text.Features.default;
    const list: FeatureList = .of(s.variant, s.feature_settings, s.letter_spacing != 0);
    return lib.text.intern(.{ .items = list.slice(), .language = if (s.language.len <= 64) s.language else "" });
}
