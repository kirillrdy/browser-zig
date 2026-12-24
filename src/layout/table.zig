const std = @import("std");
const Allocator = std.mem.Allocator;
const css = @import("../css/style.zig");
const layouts = @import("../layout.zig");
const Layout = layouts.Layout;
const Box = layouts.Box;
const Extent = layouts.Extent;
const sizes = @import("sizes.zig");
const snap = sizes.snap;

pub const Table = struct {
    captions: []const *Box = &.{},
    groups: []const Group = &.{},
    rows: []const Row = &.{},
    cells: []const Cell = &.{},
    columns: usize = 0,
    widths: []const css.Length = &.{},
};

pub const Group = struct { box: *Box, first: usize, end: usize };

pub const Row = struct { box: *Box, group: ?*Box };

pub const Cell = struct { box: *Box, row: usize, column: usize, columns: usize, rows: usize };

const Needs = struct { min: []f32, max: []f32, percent: []f32, fixed: []bool };

fn spacingOf(box: *const Box) [2]f32 {
    const s = box.style;
    if (!s.border_collapse) return s.border_spacing;
    const cells = box.table.?.cells;
    if (cells.len == 0) return .{ 0, 0 };
    const b = cells[cells.len - 1].box.borders();
    return .{ -@min(b[1], b[3]), -@min(b[0], b[2]) };
}

fn outerSpacing(box: *const Box) [2]f32 {
    return if (box.style.border_collapse) .{ 0, 0 } else box.style.border_spacing;
}

fn gaps(spacing: f32, outer: f32, count: usize) f32 {
    return 2 * outer + spacing * @as(f32, @floatFromInt(count -| 1));
}

fn needsOf(l: *Layout, box: *Box) Allocator.Error!Needs {
    const t = box.table.?;
    const spacing = spacingOf(box)[0];
    const n: Needs = .{
        .min = try l.scratch.alloc(f32, t.columns),
        .max = try l.scratch.alloc(f32, t.columns),
        .percent = try l.scratch.alloc(f32, t.columns),
        .fixed = try l.scratch.alloc(bool, t.columns),
    };
    @memset(n.min, 0);
    @memset(n.max, 0);
    @memset(n.percent, 0);
    @memset(n.fixed, false);
    for (t.widths, 0..) |w, i| if (i < t.columns and w == .value) {
        if (w.value.percent != 0) n.percent[i] = w.value.percent else {
            n.min[i] = w.value.px;
            n.max[i] = w.value.px;
            n.fixed[i] = true;
        }
    };
    for (0..2) |pass| for (t.cells) |c| {
        if ((c.columns == 1) != (pass == 0)) continue;
        const s = c.box.style;
        const min_content = try cellNeed(l, c.box, .min_content);
        const is_fixed = s.width == .value and s.width.value.percent == 0;
        const max_content = @max(min_content, try cellNeed(l, c.box, .max_content));
        if (c.columns == 1) {
            n.min[c.column] = @max(n.min[c.column], min_content);
            n.max[c.column] = @max(n.max[c.column], max_content);
            if (is_fixed) n.fixed[c.column] = true;
            if (s.width == .value) n.percent[c.column] = @max(n.percent[c.column], s.width.value.percent);
            continue;
        }
        const inner = spacing * @as(f32, @floatFromInt(c.columns - 1));
        for ([_]struct { []f32, f32 }{ .{ n.min, min_content }, .{ n.max, max_content } }) |pair| {
            var total: f32 = inner;
            for (pair[0][c.column..][0..c.columns]) |v| total += v;
            const missing = pair[1] - total;
            if (missing > 0) for (pair[0][c.column..][0..c.columns]) |*v| {
                v.* += missing / @as(f32, @floatFromInt(c.columns));
            };
        }
    };
    for (n.min, n.max) |min, *max| max.* = @max(max.*, min);
    return n;
}

fn cellNeed(l: *Layout, box: *Box, extent: Extent) Allocator.Error!f32 {
    const s = box.style;
    const edges: sizes.Edges = .init(s, 0);
    const content = @ceil(try l.intrinsicWidth(box, .min_content) + edges.horizontal());
    if (sizes.contentWidth(s, s.width, 0, edges)) |w| if (!sizes.isPercent(s.width)) return @max(content, w + edges.horizontal());
    return if (extent == .min_content) content else @max(content, @ceil(try l.contribution(box, .max_content)));
}

fn sum(values: []const f32) f32 {
    var total: f32 = 0;
    for (values) |v| total += v;
    return total;
}

pub fn intrinsicWidth(l: *Layout, box: *Box, extent: Extent) Allocator.Error!f32 {
    const t = box.table.?;
    var captions: f32 = 0;
    for (t.captions) |c| captions = @max(captions, try l.contribution(c, .min_content));
    if (t.columns == 0) return captions;
    const n = try needsOf(l, box);
    var width = sum(if (extent == .min_content) n.min else n.max);
    if (extent == .max_content) for (n.max, n.percent) |max, percent| if (percent > 0 and percent <= 100) {
        width = @max(width, max * 100 / percent);
    };
    return @max(captions, @ceil(width + gaps(spacingOf(box)[0], outerSpacing(box)[0], t.columns)));
}

fn columnWidths(l: *Layout, box: *Box, width: f32) Allocator.Error![]f32 {
    const t = box.table.?;
    const n = try needsOf(l, box);
    const room = width - gaps(spacingOf(box)[0], outerSpacing(box)[0], t.columns);
    const out = try l.scratch.dupe(f32, n.min);
    var free = room - sum(out);
    if (free <= 0) return out;
    for (out, n.percent) |*w, p| if (p > 0) {
        const add = @min(free, @max(0, p / 100 * room - w.*));
        w.* += add;
        free -= add;
    };
    var wanted: f32 = 0;
    for (out, n.max, n.percent) |w, max, p| if (p == 0) {
        wanted += @max(0, max - w);
    };
    if (wanted > 0) {
        const ratio = @min(1, free / wanted);
        for (out, n.max, n.percent) |*w, max, p| if (p == 0) {
            const add = @max(0, max - w.*) * ratio;
            w.* += add;
            free -= add;
        };
    }
    if (free > 0.01) {
        for (0..3) |pass| {
            var weight: f32 = 0;
            for (n.max, n.fixed, n.percent) |max, fixed, p| if (takesPart(pass, fixed, p)) {
                weight += @max(1, max);
            };
            if (weight == 0) continue;
            for (out, n.max, n.fixed, n.percent) |*w, max, fixed, p| if (takesPart(pass, fixed, p)) {
                w.* += free * @max(1, max) / weight;
            };
            break;
        }
    }
    var at: f32 = 0;
    var before: f32 = 0;
    for (out) |*w| {
        at += w.*;
        w.* = @round(at) - before;
        before += w.*;
    }
    return out;
}

fn takesPart(pass: usize, fixed: bool, percent: f32) bool {
    return switch (pass) {
        0 => !fixed and percent == 0,
        1 => fixed and percent == 0,
        else => true,
    };
}

pub fn layout(l: *Layout, box: *Box, x: f32, y: f32, width: f32, height: ?f32) Allocator.Error!f32 {
    const t = box.table.?;
    const base = l.base;
    l.base = null;
    defer l.base = base;
    var top = y;
    for (t.captions) |c| {
        const margins = sizes.usedMargins(c.style, width);
        const edges = l.edgesOf(c.style, width);
        try l.independent(c, x + margins[3], top + margins[0], width, @max(0, width - margins[1] - margins[3] - edges.horizontal()), null);
        top = c.y + c.height + margins[2];
    }
    if (t.columns == 0) return top;
    const widths = try columnWidths(l, box, width);
    const spacing = spacingOf(box);
    const outer = outerSpacing(box);
    const heights = try l.scratch.alloc(f32, t.rows.len);
    for (heights, t.rows) |*h, r| h.* = if (r.box.style.height == .value) r.box.style.height.value.px else 0;
    for (0..2) |pass| for (t.cells) |c| {
        if ((c.rows == 1) != (pass == 0)) continue;
        const outside = spanOf(widths, c.column, c.columns, spacing[0]);
        const edges = l.edgesOf(c.box.style, outside);
        const need = try l.naturalHeight(c.box, outside, @max(0, outside - edges.horizontal()));
        if (c.rows == 1) heights[c.row] = @max(heights[c.row], need) else {
            const missing = need - spanOf(heights, c.row, c.rows, spacing[1]);
            if (missing > 0) heights[c.row + c.rows - 1] += missing;
        }
    };
    if (height) |h| {
        const free = h - (top - y) - sum(heights) - gaps(spacing[1], outer[1], t.rows.len);
        if (free > 0 and t.rows.len > 0) for (heights) |*v| {
            v.* += free / @as(f32, @floatFromInt(t.rows.len));
        };
    }
    const row_tops = try l.scratch.alloc(f32, t.rows.len + 1);
    row_tops[0] = top + outer[1];
    for (heights, 0..) |h, i| row_tops[i + 1] = row_tops[i] + h + spacing[1];
    const inner_width = spanOf(widths, 0, widths.len, spacing[0]);
    for (t.groups) |g| {
        g.box.x = x + outer[0];
        g.box.y = row_tops[@min(g.first, t.rows.len)];
        g.box.width = inner_width;
        g.box.height = if (g.end > g.first) row_tops[g.end - 1] + heights[g.end - 1] - g.box.y else 0;
    }
    for (t.rows, 0..) |r, i| {
        r.box.x = if (r.group != null) 0 else x + outer[0];
        r.box.y = row_tops[i] - if (r.group) |g| g.y else 0;
        r.box.width = inner_width;
        r.box.height = heights[i];
    }
    for (t.cells) |c| {
        const outside = spanOf(widths, c.column, c.columns, spacing[0]);
        const full = spanOf(heights, c.row, c.rows, spacing[1]);
        const edges = l.edgesOf(c.box.style, outside);
        const content = @max(0, outside - edges.horizontal());
        const needs_height = for (c.box.children) |child| {
            if (sizes.isPercent(child.style.height)) break true;
        } else false;
        try l.independent(c.box, spanOf(widths, 0, c.column, spacing[0]) + if (c.column > 0) spacing[0] else 0, 0, outside, content, if (needs_height) @max(0, full - edges.top - edges.bottom) else null);
        const free = full - c.box.height;
        c.box.height = full;
        c.box.moveContents(switch (c.box.style.vertical_align) {
            .middle => @max(0, snap(free / 2)),
            .bottom => @max(0, free),
            else => 0,
        });
    }
    return row_tops[t.rows.len] - spacing[1] + outer[1];
}

fn spanOf(values: []const f32, first: usize, count: usize, spacing: f32) f32 {
    return sum(values[first..][0..count]) + spacing * @as(f32, @floatFromInt(count -| 1));
}
