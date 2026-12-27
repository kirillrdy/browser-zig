const std = @import("std");
const Allocator = std.mem.Allocator;
const css = @import("../css/style.zig");
const Style = css.Style;
const layouts = @import("../layout.zig");
const Layout = layouts.Layout;
const Box = layouts.Box;
const Extent = layouts.Extent;
const sizes = @import("sizes.zig");
const Distribution = sizes.Distribution;
const snap = sizes.snap;
const usedMargins = sizes.usedMargins;

const Cell = struct {
    box: *Box,
    column: usize = 0,
    row: usize = 0,
    columns: usize = 1,
    rows: usize = 1,
};

const Placed = struct { cells: []Cell, columns: usize, rows: usize };

const Lines = struct { start: ?usize, span: usize };

fn linesOf(range: [2]css.GridLine, explicit: usize) Lines {
    var at: [2]?usize = .{ null, null };
    var span: usize = 1;
    for (&at, range) |*v, line| switch (line) {
        .auto => {},
        .span => |n| span = std.math.clamp(n, 1, css.max_tracks),
        .line => |n| v.* = @intCast(std.math.clamp(if (n > 0) @as(i32, n) - 1 else @as(i32, @intCast(explicit)) + 1 + n, 0, css.max_tracks - 1)),
    };
    if (at[0]) |start| {
        const end = at[1] orelse return .{ .start = start, .span = span };
        if (end > start) return .{ .start = start, .span = end - start };
        return if (end < start) .{ .start = end, .span = start - end } else .{ .start = start, .span = 1 };
    }
    const end = at[1] orelse return .{ .start = null, .span = span };
    span = @min(span, @max(1, end));
    return .{ .start = end -| span, .span = span };
}

fn place(l: *Layout, box: *Box) Allocator.Error!Placed {
    const s = box.style;
    var list: std.ArrayList(Cell) = .empty;
    var explicit_columns = @max(1, s.grid_columns.len);
    var explicit_rows = s.grid_rows.len;
    for (s.grid_areas) |a| {
        explicit_columns = @max(explicit_columns, a.column_end);
        explicit_rows = @max(explicit_rows, a.row_end);
    }
    const by_column = s.grid_auto_flow == .column;
    const Request = struct { column: Lines, row: Lines };
    var requests: std.ArrayList(Request) = .empty;
    var columns: usize = if (by_column and s.grid_columns.len == 0) 1 else explicit_columns;
    for (box.children) |c| {
        if (c.isOut()) continue;
        var r: Request = .{ .column = linesOf(c.style.grid_column, explicit_columns), .row = linesOf(c.style.grid_row, explicit_rows) };
        if (c.style.grid_area) |name| for (s.grid_areas) |a| if (std.mem.eql(u8, a.name, name)) {
            r = .{ .column = .{ .start = a.column, .span = a.column_end - a.column }, .row = .{ .start = a.row, .span = a.row_end - a.row } };
        };
        columns = @max(columns, (r.column.start orelse 0) + r.column.span);
        try list.append(l.scratch, .{ .box = c });
        try requests.append(l.scratch, r);
    }
    columns = @min(columns, css.max_tracks);
    const major_limit = if (by_column) @max(1, explicit_rows) else columns;
    var taken: std.AutoHashMapUnmanaged([2]usize, void) = .empty;
    var at: [2]usize = .{ 0, 0 };
    for (0..2) |pass| for (list.items, requests.items) |*cell, r| {
        const fixed = r.column.start != null and r.row.start != null;
        if (fixed != (pass == 0)) continue;
        cell.columns = @min(r.column.span, css.max_tracks);
        cell.rows = r.row.span;
        if (fixed) {
            cell.column = r.column.start.?;
            cell.row = r.row.start.?;
        } else {
            const minor_span = if (by_column) cell.rows else cell.columns;
            const minor_fixed = if (by_column) r.row.start else r.column.start;
            const major_fixed = if (by_column) r.column.start else r.row.start;
            var major: usize = if (major_fixed) |m| m else at[0];
            var minor: usize = if (minor_fixed) |m| m else if (major_fixed != null) 0 else at[1];
            if (minor_fixed != null and major_fixed == null and minor < at[1]) major += 1;
            while (major < 10000) {
                if (minor > 0 and minor + minor_span > major_limit and minor_fixed == null) {
                    if (major_fixed != null and minor > 1000) break;
                    if (major_fixed == null) {
                        minor = 0;
                        major += 1;
                    }
                }
                cell.column = if (by_column) major else minor;
                cell.row = if (by_column) minor else major;
                if (isFree(&taken, cell)) break;
                if (minor_fixed != null) major += 1 else minor += 1;
            }
            if (major_fixed == null) at = .{ major, minor + minor_span };
        }
        for (cell.row..cell.row + cell.rows) |row| for (cell.column..cell.column + cell.columns) |column| {
            try taken.put(l.scratch, .{ row, column }, {});
        };
    };
    var rows: usize = explicit_rows;
    for (list.items) |c| {
        columns = @max(columns, c.column + c.columns);
        rows = @max(rows, c.row + c.rows);
    }
    return .{ .cells = list.items, .columns = columns, .rows = rows };
}

fn isFree(taken: *const std.AutoHashMapUnmanaged([2]usize, void), cell: *const Cell) bool {
    for (cell.row..cell.row + cell.rows) |row| for (cell.column..cell.column + cell.columns) |column| {
        if (taken.contains(.{ row, column })) return false;
    };
    return true;
}

fn isFixed(track: css.Track) bool {
    return track == .length and !sizes.isPercent(track.length);
}

fn trackAt(tracks: []const css.Track, i: usize, implicit: css.Track) css.Track {
    return if (i < tracks.len) tracks[i] else implicit;
}

fn gapsBetween(gap: f32, count: usize) f32 {
    return gap * @as(f32, @floatFromInt(count -| 1));
}

fn sum(values: []const f32) f32 {
    var total: f32 = 0;
    for (values) |v| total += v;
    return total;
}

fn sizeTracks(l: *Layout, tracks: []const css.Track, implicit: css.Track, out: []f32, natural: []const f32, floors: []const f32, whole: ?f32, gaps: f32, stretch: bool) Allocator.Error!void {
    const available = if (whole) |v| v - gaps else null;
    const base = whole orelse 0;
    var fractions: f32 = 0;
    var autos: f32 = 0;
    var used: f32 = 0;
    for (out, natural, 0..) |*w, n, i| {
        switch (trackAt(tracks, i, implicit)) {
            .fraction => |f| {
                fractions += f.factor;
                w.* = if (available == null) n else 0;
            },
            .length => |v| w.* = if (v == .value and v.value.percent != 0 and available == null) n else @max(0, snap(v.resolve(base))),
            .bounded => |v| w.* = if (available != null) @max(0, snap(v.least.resolve(base))) else n,
            .auto => {
                autos += 1;
                w.* = n;
            },
        }
        used += w.*;
    }
    const total = available orelse return;
    var remaining = total - used;
    for (out, 0..) |*w, i| {
        const track = trackAt(tracks, i, implicit);
        if (track != .bounded or remaining <= 0) continue;
        const grown = std.math.clamp(snap(track.bounded.most.resolve(base)) - w.*, 0, remaining);
        w.* += grown;
        remaining -= grown;
    }
    if (fractions > 0) {
        const frozen = try l.scratch.alloc(bool, out.len);
        @memset(frozen, false);
        var left = remaining;
        var changed = true;
        while (changed) {
            changed = false;
            const share = @max(0, left) / @max(1, fractions);
            for (out, floors, frozen, 0..) |*w, floor, *done, i| {
                const track = trackAt(tracks, i, implicit);
                if (track != .fraction or done.*) continue;
                const least = if (track.fraction.least) |v| v.resolve(base) else floor;
                w.* = snap(share * track.fraction.factor);
                if (least <= w.*) continue;
                w.* = least;
                done.* = true;
                left -= least;
                fractions -= track.fraction.factor;
                changed = true;
                break;
            }
        }
    } else if (autos > 0 and stretch and remaining > 0) {
        for (out, 0..) |*w, i| if (trackAt(tracks, i, implicit) == .auto) {
            w.* = @max(0, w.* + snap(remaining / autos));
        };
    }
}

fn columnNeeds(l: *Layout, s: *const Style, p: Placed, extent: Extent) Allocator.Error![]f32 {
    const needs = try l.scratch.alloc(f32, p.columns);
    @memset(needs, 0);
    for (0..2) |pass| for (p.cells) |c| {
        if ((c.columns == 1) != (pass == 0)) continue;
        if (c.columns == 1) {
            if (!isFixed(trackAt(s.grid_columns, c.column, .auto))) needs[c.column] = @max(needs[c.column], try l.contribution(c.box, extent));
            continue;
        }
        var autos: f32 = 0;
        var empty: f32 = 0;
        for (c.column..c.column + c.columns) |i| if (trackAt(s.grid_columns, i, .auto) == .auto) {
            autos += 1;
            if (needs[i] == 0) empty += 1;
        };
        if (autos == 0) continue;
        const missing = try l.contribution(c.box, extent) - sum(needs[c.column..][0..c.columns]);
        if (missing > 0) for (c.column..c.column + c.columns) |i| if (trackAt(s.grid_columns, i, .auto) == .auto and (empty == 0 or needs[i] == 0)) {
            needs[i] += snap(missing / if (empty > 0) empty else autos);
        };
    };
    return needs;
}

fn fractionFloors(l: *Layout, s: *const Style, p: Placed) Allocator.Error![]f32 {
    const floors = try l.scratch.alloc(f32, p.columns);
    @memset(floors, 0);
    for (p.cells) |c| {
        if (c.columns != 1 or trackAt(s.grid_columns, c.column, .auto) != .fraction) continue;
        if (c.box.clip and c.box.style.min_width == .auto) continue;
        floors[c.column] = @max(floors[c.column], try l.contribution(c.box, .min_content));
    }
    return floors;
}

pub fn intrinsicWidth(l: *Layout, box: *Box, extent: Extent) Allocator.Error!f32 {
    const s = box.style;
    const p = try place(l, box);
    const needs = try columnNeeds(l, s, p, extent);
    if (extent == .max_content) {
        var share: f32 = 0;
        for (needs, 0..) |n, i| switch (trackAt(s.grid_columns, i, .auto)) {
            .fraction => |f| share = @max(share, n / @max(1, f.factor)),
            else => {},
        };
        for (needs, 0..) |*n, i| switch (trackAt(s.grid_columns, i, .auto)) {
            .fraction => |f| n.* = @max(n.*, share * f.factor),
            else => {},
        };
    }
    for (needs, 0..) |*n, i| switch (trackAt(s.grid_columns, i, .auto)) {
        .length => |v| if (!sizes.isPercent(v)) {
            n.* = v.resolve(0);
        },
        else => {},
    };
    return sum(needs) + gapsBetween(snap(s.gap[1].resolve(0)), p.columns);
}

fn justifyOf(container: *const css.Style, item: *const css.Style) css.Align {
    return if (item.justify_self == .auto) container.justify_items else item.justify_self;
}

fn justifyStretches(container: *const css.Style, item: *const css.Style) bool {
    return switch (justifyOf(container, item)) {
        .auto, .normal, .stretch => true,
        else => false,
    };
}

pub fn layout(l: *Layout, box: *Box, x: f32, y: f32, width: f32, height: ?f32) Allocator.Error!f32 {
    const s = box.style;
    const base = l.base;
    l.base = null;
    defer l.base = base;
    for (box.children) |c| if (c.isOut()) {
        c.static = null;
        c.x = x;
        c.y = y;
    };
    const p = try place(l, box);
    const column_gap = snap(s.gap[1].resolve(width));
    const row_gap = snap(s.gap[0].resolve(height orelse 0));
    const widths = try l.scratch.alloc(f32, p.columns);
    const stretch_columns = s.justify_content == .normal or s.justify_content == .stretch;
    const room = width - gapsBetween(column_gap, p.columns);
    const wanted = try columnNeeds(l, s, p, .max_content);
    var autos: usize = 0;
    var fixed: f32 = 0;
    for (wanted, 0..) |w, i| switch (trackAt(s.grid_columns, i, .auto)) {
        .auto => {
            autos += 1;
            fixed += w;
        },
        .length => |v| fixed += @max(0, snap(v.resolve(width))),
        .fraction, .bounded => {},
    };
    if (autos > 0 and fixed > room) {
        const least = try columnNeeds(l, s, p, .min_content);
        var free = room - fixed;
        for (wanted, least, 0..) |w, *min, i| if (trackAt(s.grid_columns, i, .auto) == .auto) {
            min.* = @min(min.*, w);
            free += w - min.*;
        };
        while (free > 0.01) {
            var growing: f32 = 0;
            for (wanted, least, 0..) |w, min, i| if (trackAt(s.grid_columns, i, .auto) == .auto and min < w) {
                growing += 1;
            };
            if (growing == 0) break;
            const share = free / growing;
            for (wanted, least, 0..) |w, *min, i| if (trackAt(s.grid_columns, i, .auto) == .auto and min.* < w) {
                const step = @min(share, w - min.*);
                min.* += step;
                free -= step;
            };
        }
        for (wanted, least, 0..) |*w, min, i| if (trackAt(s.grid_columns, i, .auto) == .auto) {
            w.* = snap(min);
        };
    }
    try sizeTracks(l, s.grid_columns, .auto, widths, wanted, try fractionFloors(l, s, p), width, gapsBetween(column_gap, p.columns), stretch_columns);
    const across: Distribution = .init(s.justify_content, width - sum(widths) - gapsBetween(column_gap, p.columns), p.columns);

    const natural = try l.scratch.alloc(f32, p.rows);
    @memset(natural, 0);
    const contents = try l.scratch.alloc(f32, p.cells.len);
    for (0..2) |pass| for (p.cells, contents) |c, *content| {
        if ((c.rows == 1) != (pass == 0)) continue;
        const item = c.box.style;
        const area = sum(widths[c.column..][0..c.columns]) + gapsBetween(column_gap, c.columns);
        const edges = l.edgesOf(item, area);
        const margins = usedMargins(item, area);
        const fits = !justifyStretches(s, item) or item.width != .auto or item.margin[1] == .auto or item.margin[3] == .auto or c.box.replaced != null or c.box.table != null;
        content.* = if (fits) try l.fitWidth(c.box, area) else try l.withinLimits(c.box, area - margins[1] - margins[3] - edges.horizontal(), area, edges);
        const need = try l.naturalHeight(c.box, area, content.*) + margins[0] + margins[2];
        if (c.rows == 1) natural[c.row] = @max(natural[c.row], need) else {
            const missing = need - sum(natural[c.row..][0..c.rows]) - gapsBetween(row_gap, c.rows);
            if (missing > 0) natural[c.row + c.rows - 1] += missing;
        }
    };
    const heights = try l.scratch.alloc(f32, p.rows);
    const stretch_rows = s.align_content == .normal or s.align_content == .stretch;
    try sizeTracks(l, s.grid_rows, s.grid_auto_rows, heights, natural, natural, height, gapsBetween(row_gap, p.rows), stretch_rows);
    if (height != null) for (heights, natural, 0..) |*h, n, i| {
        if (trackAt(s.grid_rows, i, s.grid_auto_rows) == .auto) h.* = @max(h.*, n);
    };
    const total = sum(heights) + gapsBetween(row_gap, p.rows);
    const down: Distribution = if (height) |h| .init(s.align_content, h - total, p.rows) else .none;

    for (p.cells, contents) |c, content| {
        const item = c.box;
        const area_width = sum(widths[c.column..][0..c.columns]) + gapsBetween(column_gap, c.columns);
        const area_height = sum(heights[c.row..][0..c.rows]) + gapsBetween(row_gap, c.rows);
        l.base = area_height;
        const edges = l.edgesOf(item.style, area_width);
        const margins = usedMargins(item.style, area_width);
        var as_item: Layout.Item = .{ .box = item, .edges = edges, .margins = margins, .base = 0, .min = 0, .max = 0, .main_extra = 0, .cross_extra = 0 };
        if (Layout.stretches(s, &as_item, true) and item.replaced == null) {
            const h = sizes.constrainHeight(item.style, area_height - margins[0] - margins[2] - edges.top - edges.bottom, edges);
            try l.independent(item, 0, 0, area_width, content, h);
        } else try l.independent(item, 0, 0, area_width, content, null);
        const left = across.start + (column_gap + across.between) * @as(f32, @floatFromInt(c.column)) + sum(widths[0..c.column]);
        const top = down.start + (row_gap + down.between) * @as(f32, @floatFromInt(c.row)) + sum(heights[0..c.row]);
        const across_at = if (s.is_rtl) width - left - area_width else left;
        item.x = x + across_at + Layout.alignItem(&.{ .align_items = justifyOf(s, item.style), .is_rtl = s.is_rtl }, &.{ .box = item, .edges = edges, .margins = margins, .base = 0, .min = 0, .max = 0, .main_extra = 0, .cross_extra = 0, .ignore_self = true }, false, area_width);
        item.y = y + top + Layout.alignItem(s, &as_item, true, area_height);
        l.shift(item, area_width);
        l.base = null;
    }
    for (box.children) |c| if (c.isOut()) {
        const columns = linesOf(c.style.grid_column, @max(1, s.grid_columns.len));
        const rows = linesOf(c.style.grid_row, s.grid_rows.len);
        if (columns.start == null and rows.start == null) continue;
        var area: Box.Area = .{};
        if (columns.start) |start| if (start < p.columns) {
            const end = @min(start + columns.span, p.columns);
            const left = across.start + (column_gap + across.between) * @as(f32, @floatFromInt(start)) + sum(widths[0..start]);
            const wide = sum(widths[start..end]) + gapsBetween(column_gap, end - start);
            c.x = x + if (s.is_rtl) width - left - wide else left;
            area.x = .{ c.x, wide };
        };
        if (rows.start) |start| if (start < p.rows) {
            const end = @min(start + rows.span, p.rows);
            c.y = y + down.start + (row_gap + down.between) * @as(f32, @floatFromInt(start)) + sum(heights[0..start]);
            area.y = .{ c.y, sum(heights[start..end]) + gapsBetween(row_gap, end - start) };
        };
        c.area = area;
    };
    return y + total;
}
