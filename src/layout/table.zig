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
    edges: ?Edges = null,
};

pub const Edges = struct {
    horizontal: []css.Border,
    vertical: []css.Border,
    lines: [2][]f32,
};

fn beats(a: css.Border, b: css.Border) bool {
    if (b.style == .none) return a.style != .none;
    if (a.style == .none) return false;
    if (a.used() != b.used()) return a.used() > b.used();
    const rank: std.EnumArray(css.BorderStyle, u8) = .init(.{ .none = 0, .outset = 1, .dotted = 2, .dashed = 3, .solid = 4, .double = 5 });
    return rank.get(a.style) > rank.get(b.style);
}

fn strongest(borders: []const css.Border, colors: []const css.Color) css.Border {
    var best: css.Border = .{};
    for (borders, colors) |b, c| if (beats(b, best)) {
        best = b;
        best.color = b.color orelse c;
    };
    return best;
}

pub fn collapse(arena: Allocator, box: *Box, t: *Table) Allocator.Error!void {
    const rows = t.rows.len;
    const columns = t.columns;
    const horizontal = try arena.alloc(css.Border, (rows + 1) * columns);
    const vertical = try arena.alloc(css.Border, rows * (columns + 1));
    const owners = try arena.alloc(?usize, rows * columns);
    @memset(owners, null);
    for (t.cells, 0..) |c, i| for (c.row..@min(rows, c.row + c.rows)) |y| for (c.column..c.column + c.columns) |x| {
        owners[y * columns + x] = i;
    };
    const Candidates = struct {
        borders: [8]css.Border = undefined,
        colors: [8]css.Color = undefined,
        len: usize = 0,

        fn add(list: *@This(), b: *const Box, side: css.Side) void {
            const s = (b.own_style orelse b.style);
            list.borders[list.len] = s.border[@backingInt(side)];
            list.colors[list.len] = s.color;
            list.len += 1;
        }
    };
    for (0..rows + 1) |y| for (0..columns) |x| {
        const above = if (y > 0) owners[(y - 1) * columns + x] else null;
        const below = if (y < rows) owners[y * columns + x] else null;
        const out = &horizontal[y * columns + x];
        out.* = .{};
        if (above != null and above == below) continue;
        var list: Candidates = .{};
        if (above) |i| list.add(t.cells[i].box, .bottom);
        if (below) |i| list.add(t.cells[i].box, .top);
        if (y > 0) list.add(t.rows[y - 1].box, .bottom);
        if (y < rows) list.add(t.rows[y].box, .top);
        const group_above = if (y > 0) t.rows[y - 1].group else null;
        const group_below = if (y < rows) t.rows[y].group else null;
        if (group_above != group_below) {
            if (group_above) |g| list.add(g, .bottom);
            if (group_below) |g| list.add(g, .top);
        }
        if (y == 0) list.add(box, .top);
        if (y == rows) list.add(box, .bottom);
        out.* = strongest(list.borders[0..list.len], list.colors[0..list.len]);
    };
    for (0..rows) |y| for (0..columns + 1) |x| {
        const before = if (x > 0) owners[y * columns + x - 1] else null;
        const after = if (x < columns) owners[y * columns + x] else null;
        const out = &vertical[y * (columns + 1) + x];
        out.* = .{};
        if (before != null and before == after) continue;
        var list: Candidates = .{};
        const starts: css.Side, const ends: css.Side = if (box.style.is_rtl) .{ .right, .left } else .{ .left, .right };
        if (before) |i| list.add(t.cells[i].box, ends);
        if (after) |i| list.add(t.cells[i].box, starts);
        if (x == 0 or x == columns) {
            const side = if (x == 0) starts else ends;
            list.add(t.rows[y].box, side);
            if (t.rows[y].group) |g| list.add(g, side);
            list.add(box, side);
        }
        out.* = strongest(list.borders[0..list.len], list.colors[0..list.len]);
    };
    for (t.cells) |c| {
        var widths: [4]f32 = @splat(0);
        const end = @min(rows, c.row + c.rows);
        for (c.column..c.column + c.columns) |x| {
            widths[0] = @max(widths[0], horizontal[c.row * columns + x].used());
            widths[2] = @max(widths[2], horizontal[end * columns + x].used());
        }
        const start: usize, const finish: usize = if (box.style.is_rtl) .{ 1, 3 } else .{ 3, 1 };
        for (c.row..end) |y| {
            widths[start] = @max(widths[start], vertical[y * (columns + 1) + c.column].used());
            widths[finish] = @max(widths[finish], vertical[y * (columns + 1) + c.column + c.columns].used());
        }
        try halve(arena, c.box, widths);
    }
    var widths: [4]f32 = @splat(0);
    for (0..columns) |x| {
        widths[0] = @max(widths[0], horizontal[x].used());
        widths[2] = @max(widths[2], horizontal[rows * columns + x].used());
    }
    const start: usize, const finish: usize = if (box.style.is_rtl) .{ 1, 3 } else .{ 3, 1 };
    for (0..rows) |y| {
        widths[start] = @max(widths[start], vertical[y * (columns + 1)].used());
        widths[finish] = @max(widths[finish], vertical[y * (columns + 1) + columns].used());
    }
    try halve(arena, box, widths);
    const plain = @constCast(box.style);
    plain.padding = @splat(.zero);
    t.edges = .{ .horizontal = horizontal, .vertical = vertical, .lines = .{ try arena.alloc(f32, columns + 1), try arena.alloc(f32, rows + 1) } };
}

fn halve(arena: Allocator, box: *Box, widths: [4]f32) Allocator.Error!void {
    const own = box.own_style orelse box.style;
    var border = own.border;
    for (&border, widths) |*b, w| b.* = .{ .width = w / 2, .style = if (w > 0) .solid else .none, .color = b.color, .collapsed = true };
    if (box.own_style != null and std.meta.eql(box.style.border, border)) return;
    const style = try arena.create(css.Style);
    style.* = own.*;
    style.border = border;
    box.own_style = own;
    box.style = style;
    box.contents = null;
    box.measured = @splat(null);
    box.intrinsic = @splat(null);
}

pub const Group = struct { box: *Box, first: usize, end: usize };

pub const Row = struct { box: *Box, group: ?*Box };

pub const Cell = struct { box: *Box, row: usize, column: usize, columns: usize, rows: usize };

const Needs = struct { min: []f32, max: []f32, percent: []f32, fixed: []bool };

fn spacingOf(box: *const Box) [2]f32 {
    const s = box.style;
    return if (s.border_collapse) .{ 0, 0 } else s.border_spacing;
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
    const content = try l.intrinsicWidth(box, .min_content) + edges.horizontal();
    if (sizes.contentWidth(s, s.width, 0, edges)) |w| if (!sizes.isPercent(s.width)) return @max(content, w + edges.horizontal());
    return if (extent == .min_content) content else @max(content, try l.contribution(box, .max_content));
}

fn sum(values: []const f32) f32 {
    var total: f32 = 0;
    for (values) |v| total += v;
    return total;
}

pub fn intrinsicWidth(l: *Layout, box: *Box, extent: Extent) Allocator.Error!f32 {
    const t = box.table.?;
    if (isFixed(box) and extent == .min_content) return 0;
    var captions: f32 = 0;
    for (t.captions) |c| captions = @max(captions, try l.contribution(c, .min_content));
    if (t.columns == 0) return captions;
    const n = try needsOf(l, box);
    var width = sum(if (extent == .min_content) n.min else n.max);
    if (extent == .max_content) for (n.max, n.percent) |max, percent| if (percent > 0 and percent <= 100) {
        width = @max(width, max * 100 / percent);
    };
    return @max(captions, sizes.snapUp(width + gaps(spacingOf(box)[0], outerSpacing(box)[0], t.columns)));
}

fn isFixed(box: *const Box) bool {
    return box.style.table_fixed and box.style.width == .value;
}

fn fixedWidths(l: *Layout, box: *Box, width: f32) Allocator.Error![]f32 {
    const t = box.table.?;
    const room = width - gaps(spacingOf(box)[0], outerSpacing(box)[0], t.columns);
    const out = try l.scratch.alloc(f32, t.columns);
    @memset(out, -1);
    for (t.widths, 0..) |w, i| if (i < t.columns and w == .value) {
        out[i] = snap(w.resolve(room));
    };
    for (t.cells) |c| {
        if (c.row != 0 or c.box.style.width != .value) continue;
        const s = c.box.style;
        const edges: sizes.Edges = .init(s, 0);
        const w = if (sizes.isPercent(s.width)) snap(s.width.resolve(room)) else (sizes.contentWidth(s, s.width, 0, edges) orelse 0) + edges.horizontal();
        for (out[c.column..][0..c.columns]) |*v| if (v.* < 0) {
            v.* = w / @as(f32, @floatFromInt(c.columns));
        };
    }
    var used: f32 = 0;
    var autos: f32 = 0;
    for (out) |v| if (v < 0) {
        autos += 1;
    } else {
        used += v;
    };
    const free = @max(0, room - used);
    for (out) |*v| {
        if (v.* < 0) v.* = snap(free / autos) else if (autos == 0 and used > 0) v.* += snap(free * v.* / used);
    }
    return out;
}

fn columnWidths(l: *Layout, box: *Box, width: f32) Allocator.Error![]f32 {
    if (isFixed(box)) return fixedWidths(l, box, width);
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
    const total = snap(sum(out) + 1.0 / 128.0);
    for (out) |*w| w.* = snap(w.* + 1.0 / 1024.0);
    if (out.len > 0) out[out.len - 1] += total - sum(out);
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
        const before = spanOf(widths, 0, c.column, spacing[0]) + if (c.column > 0) spacing[0] else 0;
        try l.independent(c.box, if (box.style.is_rtl) inner_width - before - outside else before, 0, outside, content, if (needs_height) @max(0, full - edges.top - edges.bottom) else null);
        const free = full - c.box.height;
        c.box.height = full;
        c.box.moveContents(switch (c.box.style.vertical_align) {
            .middle => @max(0, snap(free / 2)),
            .bottom => @max(0, free),
            else => 0,
        });
    }
    if (t.edges) |e| {
        for (e.lines[0], 0..) |*v, i| v.* = x + if (box.style.is_rtl) inner_width - sum(widths[0..i]) else sum(widths[0..i]);
        @memcpy(e.lines[1], row_tops);
    }
    return row_tops[t.rows.len] - spacing[1] + outer[1];
}

fn spanOf(values: []const f32, first: usize, count: usize, spacing: f32) f32 {
    return sum(values[first..][0..count]) + spacing * @as(f32, @floatFromInt(count -| 1));
}
