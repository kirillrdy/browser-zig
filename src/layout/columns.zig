const std = @import("std");
const Allocator = std.mem.Allocator;
const css = @import("../css/style.zig");
const Style = css.Style;
const layouts = @import("../layout.zig");
const Layout = layouts.Layout;
const Box = layouts.Box;
const Cursor = layouts.Cursor;
const Floats = layouts.Floats;
const sizes = @import("sizes.zig");
const Edges = sizes.Edges;
const contentHeight = sizes.contentHeight;
const usedMargins = sizes.usedMargins;
const snap = sizes.snap;
const rows = @import("fragment_rows.zig");

const infinity = std.math.inf(f32);
const far = 1e9;
const gap_unit = 1.0 / 32.0;

const Press = enum { none, gentle, hard };
const slack = 1.0 / 128.0;
const max_columns = 20_000;
const max_passes = 60;
const max_work = 2_000_000;
const max_depth = 32;

pub const Rect = [4]f32;

pub const Slice = struct {
    start: f32,
    end: f32,

    pub fn owns(s: Slice, y: f32) bool {
        return y >= s.start - slack and y < s.end - slack;
    }

    pub fn touches(s: Slice, top: f32, bottom: f32) bool {
        return if (bottom > top) top < s.end - slack and bottom > s.start + slack else s.owns(top);
    }

    pub fn moved(s: Slice, by: f32) Slice {
        return .{ .start = s.start + by, .end = s.end + by };
    }
};

const nothing: Rect = .{ infinity, infinity, -infinity, -infinity };

pub const Column = struct {
    start: f32,
    end: f32,
    x: f32 = 0,
    y: f32 = 0,
    row: u32 = 0,
    is_forced: bool = false,
    ink: Rect = nothing,

    pub fn move(c: Column) [2]f32 {
        return .{ c.x, c.y - c.start };
    }
};

pub const Row = struct { first: u32, count: u32, y: f32, height: f32 };

pub const Columns = struct {
    list: []Column,
    rows: []Row,
    shape: Shape,
    left: f32,
    outside: std.ArrayList(*Box) = .empty,
    spanners: usize = 0,
    is_measured: bool = false,

    pub fn at(c: *const Columns, y: f32) usize {
        return indexAt(c.list, y + slack);
    }

    pub fn reaches(c: *const Columns, index: usize, top: f32, bottom: f32) bool {
        const start = c.slice(index).start;
        if (start <= top or start < bottom - slack) return true;
        return index > 0 and start < bottom + slack and start > c.list[index - 1].end + slack;
    }

    pub fn slice(c: *const Columns, index: usize) Slice {
        const column = c.list[index];
        return .{
            .start = if (index == 0) -far else column.start,
            .end = if (index + 1 == c.list.len) far else column.end,
        };
    }

    pub fn moveBy(c: *Columns, dy: f32) void {
        for (c.list) |*column| column.y += dy;
        for (c.rows) |*row| row.y += dy;
        for (c.outside.items) |box| box.y += dy;
        c.is_measured = false;
    }

    pub fn point(c: *const Columns, p: [2]f32) [2]f32 {
        const by = c.list[c.at(p[1])].move();
        return .{ p[0] + by[0], p[1] + by[1] };
    }

    pub fn forget(c: *Columns) void {
        c.outside.shrinkRetainingCapacity(c.spanners);
        c.is_measured = false;
    }

    pub fn extents(c: *Columns, box: *const Box) []const Column {
        if (!c.is_measured) {
            c.is_measured = true;
            for (c.list) |*column| column.ink = nothing;
            var m: Measurer = .{ .columns = c };
            m.inside(box, 0, 0);
        }
        return c.list;
    }
};

pub const Shape = struct {
    count: u32,
    width: f32,
    step: f64,
    room: f32,
    is_rtl: bool,

    pub fn of(s: *const Style, room: f32) Shape {
        const gap: f64 = if (s.gap[1].resolveOrNull(room)) |g| @max(0, snap(g)) else snap(s.font_size);
        const full: f64 = room;
        const wanted: f64 = @max(1, s.column_width orelse 0);
        const most: u32 = @intFromFloat(std.math.clamp(@floor((full + gap) / (wanted + gap)), 1, 65535));
        const count = if (s.column_width == null) @max(1, s.column_count) else if (s.column_count == 0) most else @min(most, s.column_count);
        const n: f64 = @floatFromInt(count);
        const width: f32 = @floatCast(@max(0, @floor((full - (n - 1) * gap) / n * 64) / 64));
        const step = if (width > 0) (full + gap) / n else gap;
        return .{ .count = @min(count, max_columns), .width = width, .step = step, .room = room, .is_rtl = s.is_rtl };
    }

    pub fn offset(s: Shape, index: usize) f32 {
        const v: f32 = @floatCast(@round(s.step * @as(f64, @floatFromInt(index)) * 64) / 64);
        return if (s.is_rtl) s.room - s.width - v else v;
    }
};

pub fn isMulticol(box: *const Box) bool {
    const s = box.style;
    if (s.column_count == 0 and s.column_width == null) return false;
    if (box.replaced != null or box.table != null or box.node == null) return false;
    return switch (s.display) {
        .block, .inline_block, .list_item, .flow_root, .table_cell, .table_caption => true,
        else => false,
    };
}

pub fn intrinsicWidth(l: *Layout, box: *Box, extent: layouts.Extent) Allocator.Error!f32 {
    const s = box.style;
    var widest: f32 = 0;
    var spanning: f32 = 0;
    if (box.inlines.len > 0) {
        var floats: Floats = .{};
        widest = (try l.lines(box, 0, 0, if (extent == .max_content) layouts.unbounded else 0, &floats)).width;
    }
    for (box.children) |c| if (!c.isOut()) {
        const w = try l.contribution(c, extent);
        if (c.style.column_span_all) spanning = @max(spanning, w) else widest = @max(widest, w);
    };
    const gap = if (s.gap[1] == .auto) s.font_size else snap(s.gap[1].resolve(0));
    const n: f32 = @floatFromInt(@max(1, s.column_count));
    const whole_width = if (s.column_width) |w| switch (extent) {
        .min_content => @min(widest, w),
        .max_content => @max(widest, w) * n + gap * (n - 1),
    } else widest * n + gap * (n - 1);
    return @max(whole_width, spanning);
}

pub fn isMonolithic(box: *const Box) bool {
    if (box.replaced != null) return true;
    const s = box.style;
    if (box.clip and (s.overflow[0] != .clip or s.overflow[1] != .clip)) {
        for (s.overflow) |o| if (o != .clip and o != .visible) return true;
    }
    const n = box.node orelse return false;
    if (box.is_pseudo) return false;
    return n.isTag(.button) or n.isTag(.select) or n.isTag(.input) or n.isTag(.textarea);
}

pub fn isWhole(box: *const Box) bool {
    if (box.style.float != .none or box.isOut()) return isMonolithic(box);
    return switch (box.style.display) {
        .inline_block, .inline_flex, .inline_grid, .inline_table, .@"inline" => true,
        else => isMonolithic(box),
    };
}

pub fn relativeShift(box: *const Box) [2]f32 {
    const s = box.style;
    if (s.position != .relative) return .{ 0, 0 };
    const width = if (box.parent) |p| p.width else 0;
    return .{
        snap(s.inset[3].resolveOrNull(width) orelse -s.inset[1].resolve(width)),
        snap(s.inset[0].resolveOrNull(0) orelse -s.inset[2].resolve(0)),
    };
}

fn indexAt(list: []const Column, y: f32) usize {
    var low: usize = 0;
    var high = list.len;
    while (low < high) {
        const middle = (low + high) / 2;
        if (list[middle].start <= y) low = middle + 1 else high = middle;
    }
    return low -| 1;
}

const Measurer = struct {
    columns: *Columns,

    fn inside(m: *Measurer, box: *const Box, x: f32, y: f32) void {
        for (box.fragments) |f| if (f.content != .box) {
            m.add(m.columns.at(y + f.top + f.height / 2), .{ x + f.x, y + f.top, x + f.x + f.width, y + f.top + f.height });
        } else m.visit(f.content.box, x, y);
        for (box.children) |c| m.visit(c, x, y);
    }

    fn visit(m: *Measurer, box: *const Box, outer_x: f32, outer_y: f32) void {
        if (box.home != null or box.style.position == .fixed) return;
        const x = outer_x + box.x;
        const y = outer_y + box.y;
        const lift = relativeShift(box)[1];
        if (isWhole(box) or box.style.transform.len > 0) {
            const e = layouts.extentOf(box);
            var move: [2]f32 = .{ 0, 0 };
            if (box.style.transform.len > 0) {
                const t = layouts.matrixOf(box.style, box.width, box.height);
                move = .{ @floatCast(t.e), @floatCast(t.f) };
            }
            return m.add(m.columns.at(y - lift), .{ x + move[0], y + move[1], x + move[0] + e[0], y + move[1] + e[1] });
        }
        if (box.width > 0 or box.height > 0) m.addPieces(.{ x, y, x + box.width, y + box.height }, lift);
        if (box.columns) |c| {
            for (c.extents(box)) |column| {
                if (column.ink[0] > column.ink[2]) continue;
                m.add(m.columns.at(y + column.y), .{ x, y + column.y, x + c.left + column.x + c.shape.width, y + column.y });
                const by = column.move();
                m.add(m.columns.at(y + column.y), .{ x + column.ink[0] + by[0], y + column.ink[1] + by[1], x + column.ink[2] + by[0], y + column.ink[3] + by[1] });
            }
            for (c.outside.items) |o| m.addPieces(.{ x + o.x, y + o.y, x + o.x + o.width, y + o.y + o.height }, 0);
            return;
        }
        if (!box.clip) m.inside(box, x, y);
    }

    fn addPieces(m: *Measurer, r: Rect, lift: f32) void {
        const list = m.columns.list;
        var i = m.columns.at(r[1] - lift);
        while (i < list.len and (list[i].start + lift < r[3] - slack or r[1] == r[3])) : (i += 1) {
            m.add(i, .{ r[0], @max(r[1], list[i].start + lift), r[2], @min(r[3], list[i].end + lift) });
            if (r[1] == r[3]) return;
        }
    }

    fn add(m: *Measurer, index: usize, r: Rect) void {
        const ink = &m.columns.list[index].ink;
        ink.* = .{ @min(ink[0], r[0]), @min(ink[1], r[1]), @max(ink[2], r[2]), @max(ink[3], r[3]) };
    }
};

pub const Strip = struct {
    a: Allocator,
    shape: Shape,
    origin: [2]f32,
    limit: ?f32,
    is_filling: bool,
    outer: ?*Strip,
    owner: *Box,
    outer_offset: f32 = 0,
    offset: f32 = 0,
    top: f32 = 0,
    current: usize = 0,
    tail: f32 = 0,
    free: bool = false,
    wants: bool = false,
    keeps: bool = false,
    press: Press = .none,
    spans: bool = true,
    list: std.ArrayList(Column) = .empty,
    rows: std.ArrayList(State) = .empty,
    plans: std.ArrayList(Plan) = .empty,
    outside: std.ArrayList(*Box) = .empty,
    trailing: [2]f32 = .{ 0, 0 },

    const Plan = struct { height: f32 = infinity, is_balanced: bool = true };

    const State = struct {
        first: usize,
        y: f32,
        height: f32,
        limit: f32,
        shortage: f32 = infinity,
        unbreakable: f32 = 0,
        forced: usize = 0,
        is_violated: bool = false,
        is_spanned: bool = false,
        continues: bool = false,
        in_outer: bool = false,
    };

    fn reset(s: *Strip) Allocator.Error!void {
        s.list.clearRetainingCapacity();
        s.rows.clearRetainingCapacity();
        s.outside.clearRetainingCapacity();
        s.offset = 0;
        s.tail = 0;
        s.free = false;
        s.wants = false;
        s.keeps = false;
        s.press = .none;
        s.spans = true;
        s.trailing = .{ 0, 0 };
        try s.startRow(s.origin[1], s.origin[1]);
        s.top = s.origin[1];
        s.current = 0;
    }

    fn startRow(s: *Strip, y: f32, start: f32) Allocator.Error!void {
        const index = s.rows.items.len;
        const own = if (s.limit) |l| @max(1, l - (y - s.origin[1])) else infinity;
        var room = own;
        var in_outer = false;
        if (s.outer) |o| {
            const at = s.outer_offset + y;
            const left = o.endOf(try o.columnFrom(at)) - at;
            if (left < room) {
                room = @max(1, left);
                in_outer = true;
            }
        }
        if (index == s.plans.items.len) {
            const is_full = s.is_filling and room < infinity and !in_outer;
            try s.plans.append(s.a, .{ .height = if (is_full) room else infinity, .is_balanced = !s.is_filling });
        }
        const height = @min(room, s.plans.items[index].height);
        const measures = s.plans.items[index].height == infinity;
        try s.rows.append(s.a, .{ .first = s.list.items.len, .y = y, .height = if (measures) infinity else height, .limit = room, .in_outer = in_outer });
        try s.append(start);
    }

    fn append(s: *Strip, start: f32) Allocator.Error!void {
        const row: u32 = @intCast(s.rows.items.len - 1);
        const height = if (s.list.items.len + 1 >= max_columns) infinity else s.rows.items[row].height;
        try s.list.append(s.a, .{ .start = start, .end = start + height, .row = row });
    }

    pub fn next(s: *Strip, index: usize) Allocator.Error!usize {
        if (index + 1 < s.list.items.len) return index + 1;
        const last = s.list.items[index];
        if (last.end == infinity) return index;
        const row = &s.rows.items[last.row];
        if (row.in_outer and row.height >= row.limit - slack and index + 1 - row.first >= s.shape.count) if (s.outer) |o| {
            row.continues = true;
            const from = s.outer_offset + row.y;
            const following = try o.next(try o.columnFrom(from));
            try s.startRow(o.list.items[following].start - s.outer_offset, last.end);
            return index + 1;
        };
        try s.append(last.end);
        return index + 1;
    }

    fn settle(s: *Strip, y: f32) usize {
        return if (@abs(y - s.top) < slack) indexAt(s.list.items, y + slack) else indexAt(s.list.items, y - slack);
    }

    pub fn column(s: *Strip, y: f32) Allocator.Error!usize {
        while (y > s.list.getLast().end + slack) {
            const before = s.list.items.len;
            _ = try s.next(before - 1);
            if (s.list.items.len == before) break;
        }
        return s.settle(y);
    }

    fn columnFrom(s: *Strip, y: f32) Allocator.Error!usize {
        const index = try s.column(y);
        const below = indexAt(s.list.items, y + slack);
        return if (@abs(s.list.items[below].start - y) < slack) below else index;
    }

    pub fn extend(s: *Strip, index: usize, bottom: f32) void {
        if (index + 1 == s.list.items.len) s.list.items[index].end = @max(s.list.items[index].end, bottom);
    }

    pub fn endOf(s: *const Strip, index: usize) f32 {
        return s.list.items[index].end;
    }

    pub fn isTop(s: *const Strip, y: f32) bool {
        return @abs(y - s.top) < slack;
    }

    pub fn miss(s: *Strip, index: usize, amount: f32) void {
        const row = &s.rows.items[s.list.items[index].row];
        if (amount > slack) row.shortage = @min(row.shortage, amount);
    }

    pub fn violate(s: *Strip, index: usize) void {
        s.rows.items[s.list.items[index].row].is_violated = true;
    }

    pub fn advance(s: *Strip, index: usize) Allocator.Error!f32 {
        const n = try s.next(index);
        s.current = n;
        s.top = if (n == index) s.top else s.list.items[n].start;
        s.free = false;
        return s.top;
    }

    pub fn force(s: *Strip, y: f32) Allocator.Error!f32 {
        const index = try s.column(y);
        s.rows.items[s.list.items[index].row].forced += 1;
        s.list.items[index].is_forced = true;
        if (s.list.items[index].end == infinity) s.list.items[index].end = y;
        return s.advance(index);
    }

    fn pastMargins(s: *const Strip, cursor: *const Cursor) f32 {
        const end = s.list.items[@min(s.current, s.list.items.len - 1)].end - s.offset;
        return @max(cursor.y, @min(end, cursor.y + cursor.positive + cursor.negative));
    }

    pub fn trim(s: *const Strip, cursor: *Cursor) void {
        const end = s.list.items[@min(s.current, s.list.items.len - 1)].end;
        const y = s.offset + cursor.y;
        if (y <= end + slack and y + cursor.positive + cursor.negative > end) {
            cursor.y = end - s.offset;
            cursor.positive = 0;
            cursor.negative = 0;
        }
    }

    fn finishRow(s: *Strip, end: f32, is_spanned: bool) Allocator.Error!f32 {
        const index = try s.column(end);
        const last = &s.list.items[index];
        const row = &s.rows.items[last.row];
        if (is_spanned) {
            row.is_spanned = true;
            s.list.shrinkRetainingCapacity(index + 1);
        }
        if (last.end == infinity or is_spanned) last.end = @max(last.start, end);
        return row.y + if (row.height < infinity) row.height else end - last.start;
    }

    fn adjust(s: *Strip, l: *Layout, box: *const Box) bool {
        for (s.rows.items) |r| if (r.height == infinity) {
            const tallest: Tallest = .{ .strip = s };
            tallest.inside(box, 0);
            break;
        };
        var changed = false;
        for (s.rows.items, 0..) |row, i| {
            const plan = &s.plans.items[i];
            const measured = plan.height < infinity;
            if (measured and !plan.is_balanced and row.is_spanned) {
                plan.* = .{};
                s.plans.shrinkRetainingCapacity(i + 1);
                return true;
            }
            if (measured and l.column_work > max_work) continue;
            const wanted = s.wantedHeight(row, plan, i) orelse continue;
            const height = if (wanted == 0) 0 else @min(@max(1, wanted), row.limit);
            if (measured and height <= plan.height) continue;
            plan.height = height;
            changed = true;
            if (s.limit != null or s.outer != null) {
                s.plans.shrinkRetainingCapacity(i + 1);
                break;
            }
        }
        return changed;
    }

    fn columnsOf(s: *const Strip, index: usize) []const Column {
        const end = if (index + 1 < s.rows.items.len) s.rows.items[index + 1].first else s.list.items.len;
        return s.list.items[s.rows.items[index].first..end];
    }

    fn wantedHeight(s: *Strip, row: State, plan: *Plan, index: usize) ?f32 {
        const used = s.columnsOf(index);
        if (plan.height == infinity) {
            if (row.is_spanned) plan.is_balanced = true;
            return s.firstHeight(row, used, plan.is_balanced);
        }
        if (!plan.is_balanced) return null;
        if (used.len <= s.shape.count and !row.is_violated and !row.continues) return null;
        if (s.shape.count <= row.forced + 1) return if (row.in_outer) row.limit else null;
        return if (row.shortage < infinity) row.height + row.shortage else null;
    }

    fn firstHeight(s: *Strip, row: State, runs: []const Column, is_balanced: bool) f32 {
        var most: f32 = 0;
        for (runs) |r| most = @max(most, r.end - r.start);
        if (!is_balanced or most == 0) return most;
        const spare = s.shape.count -| runs.len;
        if (runs.len == 1) return @max(row.unbreakable, share(most, spare));
        const added = s.a.alloc(u32, runs.len) catch return most;
        @memset(added, 0);
        for (0..@min(spare, 1000)) |_| {
            var best: usize = 0;
            for (runs, added, 0..) |r, n, i| if (share(r.end - r.start, n) > share(runs[best].end - runs[best].start, added[best])) {
                best = i;
            };
            added[best] += 1;
        }
        most = 0;
        for (runs, added) |r, n| most = @max(most, share(r.end - r.start, n));
        return @max(row.unbreakable, most);
    }

    fn share(size: f32, breaks: usize) f32 {
        return sizes.snapUp(size / @as(f32, @floatFromInt(breaks + 1)));
    }
};

const Tallest = struct {
    strip: *Strip,

    fn inside(t: Tallest, box: *const Box, y: f32) void {
        if (box.fragments.len > 0 and box.inlines.len > 0) {
            const from = t.rowAt(y + box.fragments[0].top);
            const to = t.rowAt(y + box.fragments[box.fragments.len - 1].top);
            for (t.strip.rows.items[from .. @max(from, to) + 1]) |*row| row.unbreakable = @max(row.unbreakable, box.tallest);
        }
        for (box.fragments) |f| if (f.content == .box and f.content.box.style.float != .none) t.visit(f.content.box, y);
        for (box.children) |c| t.visit(c, y);
    }

    fn visit(t: Tallest, box: *const Box, outer_y: f32) void {
        if (box.isOut() or box.spans) return;
        const y = outer_y + box.y;
        const avoids = box.style.break_inside == .avoid or box.style.break_inside == .avoid_column;
        if (avoids and !box.has_breaks or isMonolithic(box)) return t.add(y, box.height);
        if (box.columns == null) t.inside(box, y);
    }

    fn rowAt(t: Tallest, y: f32) usize {
        return t.strip.list.items[indexAt(t.strip.list.items, y)].row;
    }

    fn add(t: Tallest, y: f32, height: f32) void {
        const row = &t.strip.rows.items[t.rowAt(y)];
        row.unbreakable = @max(row.unbreakable, height);
    }
};

pub fn layout(l: *Layout, box: *Box, x: f32, y: f32, width: f32, height: ?f32) Allocator.Error!f32 {
    const outer = l.strip;
    defer l.strip = outer;
    const s = box.style;
    const edges = l.edgesOf(s, width);
    var strip: Strip = .{
        .a = l.scratch,
        .shape = .of(s, width),
        .origin = .{ x, y },
        .limit = height orelse contentHeight(s, s.max_height, edges),
        .is_filling = s.column_fill_auto,
        .outer = outer,
        .owner = box,
        .outer_offset = if (outer) |o| o.offset else 0,
    };
    var bottom: f32 = y;
    var pass: usize = 0;
    while (true) : (pass += 1) {
        try strip.reset();
        l.strip = &strip;
        var cursor: Cursor = .{ .y = y };
        var floats: Floats = .{};
        try flowIn(l, &strip, box, x, @max(1.0 / 64.0, strip.shape.width), &cursor, &floats, 0);
        strip.trim(&cursor);
        cursor.flush();
        bottom = try strip.finishRow(@max(cursor.y, floats.bottom(.both)), false);
        if (pass >= max_passes or !strip.adjust(l, box)) break;
    }
    if (outer) |o| for (strip.rows.items, 0..) |row, i| if (row.in_outer and row.height >= row.limit - slack) {
        const index = try o.columnFrom(strip.outer_offset + row.y);
        if (row.shortage < infinity) o.miss(index, row.shortage);
        if (i == 0 and row.is_violated and o.free) o.wants = true;
        if (i > 0 and !o.wants) o.top = o.list.items[index].start;
    };
    box.columns = try result(l, &strip);
    return bottom;
}

fn result(l: *Layout, strip: *Strip) Allocator.Error!*Columns {
    const list = try l.arena.dupe(Column, strip.list.items);
    const out = try l.arena.alloc(Row, strip.rows.items.len);
    for (out, strip.rows.items, 0..) |*to, row, i| {
        const used = strip.columnsOf(i);
        to.* = .{ .first = @intCast(row.first), .count = @intCast(used.len), .y = row.y, .height = @min(row.height, 1e8) };
        for (list[row.first..][0..used.len], 0..) |*c, n| {
            c.x = strip.shape.offset(n);
            c.y = row.y;
            c.end = @min(c.end, 1e8);
        }
    }
    const columns = try l.arena.create(Columns);
    columns.* = .{ .list = list, .rows = out, .shape = strip.shape, .left = strip.origin[0] };
    try columns.outside.appendSlice(l.arena, strip.outside.items);
    columns.spanners = strip.outside.items.len;
    return columns;
}

fn firstChild(box: *const Box) ?*Box {
    for (box.children) |c| if (!c.isOut()) return c;
    return null;
}

fn lastChild(box: *const Box) ?*Box {
    var i = box.children.len;
    while (i > 0) {
        i -= 1;
        if (!box.children[i].isOut()) return box.children[i];
    }
    return null;
}

pub const Between = struct {
    forces: bool = false,
    avoids: bool = false,

    fn add(b: *Between, v: @TypeOf(@as(Style, .{}).break_before)) void {
        if (v.forces()) b.forces = true;
        if (v.avoids()) b.avoids = true;
    }

    pub fn of(before: *const Box, after: *const Box) Between {
        var b: Between = .{};
        var it: ?*const Box = before;
        for (0..max_depth) |_| {
            const box = it orelse break;
            b.add(box.style.break_after);
            it = if (isMonolithic(box) or box.table != null) null else lastChild(box);
        }
        it = after;
        for (0..max_depth) |_| {
            const box = it orelse break;
            b.add(box.style.break_before);
            it = if (isMonolithic(box) or box.table != null) null else firstChild(box);
        }
        return b;
    }
};

pub fn containsBreak(box: *const Box) bool {
    const s = box.style;
    return box.has_breaks or s.break_before.forces() or s.break_after.forces() or s.column_span_all;
}

fn innerTail(l: *Layout, strip: *const Strip, box: *const Box, width: f32) f32 {
    if (box.node == null) return strip.tail;
    const edges = l.edgesOf(box.style, width);
    if (contentHeight(box.style, box.style.height, edges) != null) return 0;
    const margin = if (strip.tail > 0) @max(0, usedMargins(box.style, width)[2]) else 0;
    return edges.bottom + margin + strip.tail;
}

pub fn flow(l: *Layout, box: *Box, x: f32, width: f32, cursor: *Cursor, floats: *Floats) Allocator.Error!void {
    const strip = l.strip.?;
    return flowIn(l, strip, box, x, width, cursor, floats, innerTail(l, strip, box, width));
}

fn contentEnd(l: *Layout, strip: *const Strip, box: *const Box, width: f32, cursor: *const Cursor, floats: *const Floats) f32 {
    const keeps_margins = !box.placed or box.isIndependent() or l.edgesOf(box.style, width).bottom > 0;
    return @max(if (keeps_margins) strip.pastMargins(cursor) else cursor.y, floats.bottom(.both));
}

pub fn avoidsInside(box: *const Box) bool {
    return box.style.break_inside.avoids();
}

const Point = struct { index: usize, cursor: Cursor, floats: usize, top: f32, column: usize, forced: usize, previous: ?*Box };

fn flowIn(l: *Layout, strip: *Strip, box: *Box, x: f32, width: f32, cursor: *Cursor, floats: *Floats, tail: f32) Allocator.Error!void {
    const outer_tail = strip.tail;
    defer strip.tail = outer_tail;
    var free = strip.free;
    const entered = strip.top;
    defer strip.free = free and strip.top == entered;
    strip.tail = tail;
    l.column_work += 1 + box.children.len;
    if (box.inlines.len > 0) {
        try lines(l, strip, box, x, width, cursor, floats);
        if (strip.wants) return;
    } else if (box.marker != null and box.children.len == 0) {
        const m = try l.fontMetrics(box.style);
        try land(strip, cursor, 0);
        if (strip.wants) return;
        try fit(strip, cursor, m.above + m.below);
        if (strip.wants) return;
    }
    const last = lastChild(box);
    var best: ?Point = null;
    var previous: ?*Box = null;
    var before: ?Point = null;
    const keeps = strip.keeps;
    defer strip.keeps = keeps;
    const press = strip.press;
    defer strip.press = press;
    var kept: ?usize = null;
    var pressed: ?usize = null;
    var tried: Press = .none;
    var troubled: struct { index: usize, top: f32 } = .{ .index = 0, .top = -infinity };
    var breaks = false;
    var i: usize = 0;
    while (i < box.children.len) {
        const child = box.children[i];
        if (child.isOut()) {
            child.static = null;
            child.home = null;
            child.x = if (box.style.is_rtl) x + width else x;
            child.y = cursor.y + cursor.positive + cursor.negative;
            i += 1;
            continue;
        }
        child.spans = child.style.column_span_all and strip.spans;
        if (child.spans) {
            try span(l, strip, child, cursor, floats, contentEnd(l, strip, box, width, cursor, floats));
            free = false;
            best = null;
            previous = null;
            before = null;
            breaks = false;
            i += 1;
            continue;
        }
        var here: Point = .{
            .index = i,
            .cursor = cursor.*,
            .floats = floats.items.items.len,
            .top = strip.top,
            .column = strip.current,
            .forced = strip.rows.getLast().forced,
            .previous = previous,
        };
        var is_kept = false;
        const at_top = strip.isTop(strip.offset + cursor.y);
        const is_after = breaks;
        if (breaks) {
            breaks = false;
            strip.free = false;
        } else if (previous) |p| {
            const between: Between = .of(p, child);
            if (between.forces and !at_top) {
                const y = try strip.force(strip.offset + contentEnd(l, strip, box, width, cursor, floats));
                restart(strip, cursor, y);
                cursor.dropping = false;
                here.cursor = cursor.*;
                here.top = strip.top;
                here.column = strip.current;
                here.forced = strip.rows.getLast().forced;
                best = null;
                strip.free = false;
            } else {
                strip.free = !at_top;
                is_kept = between.avoids;
                if (!between.avoids and !at_top) best = here;
            }
        } else strip.free = free and strip.top == entered;
        strip.current = try strip.column(strip.offset + cursor.y);
        strip.keeps = if (previous == null and !is_after) keeps else kept == i;
        strip.tail = if (child == last) tail else 0;
        strip.press = if (pressed == i) tried else if (child == last) press else .none;
        pressed = null;
        try l.block(child, x, width, cursor, floats);
        if (!strip.wants) {
            before = here;
            previous = child;
            i += 1;
            continue;
        }
        if (i > troubled.index or here.top != troubled.top) {
            troubled = .{ .index = i, .top = here.top };
            tried = .none;
            kept = null;
        }
        const is_new = i == troubled.index;
        const next_press: Press = if (!is_new) .none else if (tried == .none) .gentle else if (kept == i and tried == .gentle) .hard else .none;
        if (is_kept and next_press != .none) if (before) |b| if (b.top == here.top) {
            tried = next_press;
            pressed = b.index;
            strip.wants = false;
            rewind(cursor, floats, b);
            strip.top = b.top;
            strip.current = b.column;
            strip.rows.items[strip.rows.items.len - 1].forced = b.forced;
            if (strip.rows.getLast().first <= b.column) strip.list.shrinkRetainingCapacity(b.column + 1);
            i = b.index;
            previous = b.previous;
            continue;
        };
        if (best) |b| if (b.top != here.top) {
            best = null;
        };
        if (is_kept and best == null and is_new and kept != i) {
            kept = i;
            strip.wants = false;
            rewind(cursor, floats, here);
            continue;
        }
        if (best == null and previous == null) return;
        if (best == null and free and here.top == entered) return;
        const to = best orelse here;
        if (best == null) strip.violate(strip.current);
        strip.wants = false;
        rewind(cursor, floats, to);
        restart(strip, cursor, try strip.advance(try strip.column(strip.offset + cursor.y)));
        i = to.index;
        previous = to.previous;
        best = null;
        breaks = true;
    }
}

fn rewind(cursor: *Cursor, floats: *Floats, to: Point) void {
    cursor.* = to.cursor;
    floats.items.shrinkRetainingCapacity(@min(floats.items.items.len, to.floats));
    var waiting = cursor.waiting;
    while (waiting) |w| : (waiting = w.next) w.box.placed = false;
}

fn restart(strip: *Strip, cursor: *Cursor, y: f32) void {
    cursor.y = y - strip.offset;
    cursor.positive = 0;
    cursor.negative = 0;
    cursor.dropping = true;
}

pub fn land(strip: *Strip, cursor: *Cursor, height: f32) Allocator.Error!void {
    const pushed = cursor.positive + cursor.negative;
    const y = strip.offset + cursor.y + pushed;
    if (pushed > 0 and !cursor.dropping and y > strip.endOf(strip.current) - slack) {
        if (height > 0) strip.miss(strip.current, y + height - strip.endOf(strip.current));
        if (strip.free) {
            strip.wants = true;
            return;
        }
        strip.violate(strip.current);
        restart(strip, cursor, try strip.advance(strip.current));
    }
    cursor.flush();
}

fn fit(strip: *Strip, cursor: *Cursor, height: f32) Allocator.Error!void {
    const y = strip.offset + cursor.y;
    const index = strip.current;
    const over = y + height - strip.endOf(index);
    if (over > slack) {
        strip.miss(index, over);
        if (strip.free) {
            strip.wants = true;
            return;
        }
        if (!strip.isTop(y)) {
            strip.violate(index);
            cursor.y = try strip.advance(index) - strip.offset;
        }
    }
    advanceBy(strip, cursor, height);
}

fn advanceBy(strip: *Strip, cursor: *Cursor, height: f32) void {
    strip.extend(strip.current, strip.offset + cursor.y + height);
    cursor.y = @min(cursor.y + height, @max(cursor.y, strip.endOf(strip.current) - strip.offset));
}

pub fn block(l: *Layout, box: *Box, container_x: f32, container_width: f32, cursor: *Cursor, floats: *Floats) Allocator.Error!void {
    const strip = l.strip.?;
    l.column_work += 1;
    box.home = null;
    if (avoidsInside(box)) strip.press = .none;
    if (strip.press == .none and floats.items.items.len == 0 and !box.has_floats and !box.has_breaks and !box.isIndependent()) {
        if (try whole(l, strip, box, container_x, container_width, cursor, floats)) return;
        if (strip.wants) return;
    }
    box.flow = null;
    const top = strip.top;
    const free = strip.free;
    const index = strip.current;
    try l.blockIn(box, container_x, container_width, cursor, floats);
    box.flow = null;
    if (strip.wants or !avoidsInside(box) or strip.top == top) return;
    if (strip.list.items[index].is_forced) {
        for (strip.list.items[index..@max(index, strip.current)], index..) |column, i| if (!column.is_forced) strip.violate(i);
        return;
    }
    if (free) strip.wants = true else strip.violate(index);
}

fn whole(l: *Layout, strip: *Strip, box: *Box, x: f32, width: f32, cursor: *Cursor, floats: *Floats) Allocator.Error!bool {
    l.strip = null;
    defer l.strip = strip;
    var probe: Cursor = .{};
    try l.block(box, x, width, &probe, floats);
    const f = box.flow.?;
    if (f.first) |first| {
        var c = cursor.*;
        c.addMargin(first.positive);
        c.addMargin(first.negative);
        const y = strip.offset + c.y + c.positive + c.negative;
        const bottom = y + f.end - first.y;
        const tail = if (strip.tail > 0) strip.tail + f.positive + f.negative else 0;
        const end = strip.endOf(strip.current);
        if (bottom + tail > end + slack or y > end - slack and y > strip.offset + cursor.y + slack) {
            const is_past = y > end - slack;
            if (is_past) strip.miss(strip.current, bottom - end);
            if (avoidsInside(box) and strip.free) {
                strip.miss(strip.current, bottom - end);
                strip.wants = true;
            }
            return false;
        }
    }
    try l.block(box, x, width, cursor, floats);
    return true;
}

pub fn enter(l: *Layout, strip: *Strip, box: *Box, x: f32, y: f32, container_width: f32, width: f32, height: ?f32) Allocator.Error!void {
    const offset = strip.offset;
    const spans = strip.spans;
    const tail = strip.tail;
    const press = strip.press;
    strip.press = .none;
    const outer = l.strip;
    const marks = l.marks;
    const jumps = l.jumps;
    l.marks = .empty;
    l.jumps = &.{};
    defer {
        l.marks = marks;
        l.jumps = jumps;
        strip.offset = offset;
        strip.spans = spans;
        strip.tail = tail;
        strip.press = press;
        l.strip = outer;
    }
    strip.offset += y;
    strip.spans = false;
    const kept = box.measured;
    box.contents = null;
    l.entering = strip;
    try l.independent(box, x, y, container_width, width, height);
    box.contents = null;
    box.measured = kept;
}

pub fn canBreak(l: *const Layout, box: *const Box) bool {
    if (isMonolithic(box)) return false;
    return box.columns == null or l.column_work <= max_work;
}

pub fn place(l: *Layout, box: *Box, x: f32, cursor: *Cursor, container_width: f32, width: f32) Allocator.Error!void {
    const strip = l.strip.?;
    const landing = strip.offset + cursor.y + cursor.positive + cursor.negative;
    const end = strip.endOf(strip.current);
    if (landing > end - slack and !cursor.dropping and landing > strip.offset + cursor.y) {
        l.strip = null;
        defer l.strip = strip;
        try l.independent(box, x, cursor.y, container_width, width, null);
        strip.miss(strip.current, landing + box.height - end);
    }
    try land(strip, cursor, 0);
    if (strip.wants) return;
    l.strip = null;
    defer l.strip = strip;
    try l.independent(box, x, cursor.y, container_width, width, null);
    var index = strip.current;
    var y = strip.offset + cursor.y;
    const can_break = canBreak(l, box);
    const over = y + box.height + strip.tail - strip.endOf(index);
    if (over <= slack and !(can_break and box.has_breaks)) {
        cursor.y += box.height;
        return;
    }
    if (over > slack and (!can_break or avoidsInside(box))) {
        strip.miss(index, over);
        if (strip.free) {
            strip.wants = true;
            return;
        }
        if (!strip.isTop(y) and over > strip.tail + slack) {
            strip.violate(index);
            y = try strip.advance(index);
            index = strip.current;
            cursor.y = y - strip.offset;
            box.y = cursor.y;
        }
        if (!can_break or y + box.height <= strip.endOf(index) + slack) {
            return advanceBy(strip, cursor, box.height);
        }
        strip.violate(index);
    }
    try enter(l, strip, box, x, cursor.y, container_width, width, null);
    if (strip.wants) return;
    cursor.y += box.height;
    const bottom = strip.offset + cursor.y;
    if (box.style.height == .value or box.style.min_height == .value) strip.miss(index, bottom - strip.endOf(index));
    strip.current = try strip.column(bottom);
}

pub fn open(strip: *Strip, content_top: f32) void {
    const over = strip.offset + content_top - strip.endOf(strip.current);
    if (over <= slack) return;
    strip.miss(strip.current, over);
    if (strip.free) strip.wants = true else strip.violate(strip.current);
}

pub fn close(l: *Layout, cursor: *Cursor, flow_end: f32, edge: f32) Allocator.Error!void {
    const strip = l.strip.?;
    if (strip.wants) return;
    const bottom = strip.offset + cursor.y;
    const content = bottom - edge;
    const start = try strip.column(strip.offset + flow_end);
    if (content > strip.endOf(start) + slack) strip.miss(start, content - strip.endOf(start));
    const index = try strip.column(content);
    strip.current = index;
    const end = strip.endOf(index);
    const needed = bottom + strip.tail;
    if (needed <= end + slack) return;
    strip.miss(index, needed - end);
    if (strip.free) {
        strip.wants = true;
        return;
    }
    if (bottom <= end + slack) return;
    strip.miss(index, bottom - end);
    strip.violate(index);
    if (content > strip.list.items[index].start + slack) {
        const start_next = try strip.advance(index);
        if (strip.current != index) {
            strip.list.items[index].end = content;
            cursor.y = start_next + edge - strip.offset;
        }
    }
    strip.extend(strip.current, strip.offset + cursor.y);
    strip.current = try strip.column(strip.offset + cursor.y);
}

fn onlyFloats(box: *const Box) bool {
    for (box.inlines) |i| {
        if (i != .float and i != .absolute and !(i == .text and std.mem.findNone(u8, i.text.text, " ") == null)) return false;
    }
    return true;
}

fn lines(l: *Layout, strip: *Strip, box: *Box, x: f32, width: f32, cursor: *Cursor, floats: *Floats) Allocator.Error!void {
    if (onlyFloats(box)) {
        _ = try l.lines(box, x, cursor.y + cursor.positive + cursor.negative, width, floats);
        return;
    }
    try land(strip, cursor, 0);
    if (strip.wants) return;
    const first_float = floats.items.items.len;
    const has_floats = first_float > 0 or box.has_floats;
    var shortage = strip.rows.getLast().shortage;
    const row = strip.rows.items.len;
    const columns = strip.list.items.len;
    const max_reruns = 40;
    var y = cursor.y;
    var free = strip.free;
    var start = strip.current;
    var top = strip.top;
    var jumps: std.ArrayList(Layout.Jump) = .empty;
    while (true) {
        l.marks.clearRetainingCapacity();
        l.jumps = jumps.items;
        const bottom = (try l.lines(box, x, y, width, floats)).bottom;
        l.jumps = &.{};
        l.column_work += 1 + l.marks.items.len;
        strip.free = free;
        strip.top = top;
        strip.current = start;
        var p: Paginator = .{ .strip = strip, .box = box, .marks = l.marks.items, .index = start };
        const jump = try p.run(jumps.items, has_floats and jumps.items.len < max_reruns);
        if (strip.wants) return;
        if (jump) |j| {
            if (strip.rows.items.len == row) {
                strip.list.shrinkRetainingCapacity(@max(columns, p.index + 1));
                shortage = @min(shortage, p.shortage);
                strip.rows.items[row - 1].shortage = shortage;
            }
            floats.items.shrinkRetainingCapacity(first_float);
            if (j.line > 0) {
                try jumps.append(l.scratch, j);
                continue;
            }
            y = j.y;
            free = false;
            start = p.index;
            top = strip.top;
            continue;
        }
        p.settle(box.fragments.len);
        strip.current = p.index;
        cursor.y = @min(bottom + p.shift, @max(y, strip.endOf(p.index) - strip.offset));
        return;
    }
}

const Paginator = struct {
    strip: *Strip,
    box: *Box,
    marks: []const Layout.Mark,
    index: usize,
    shift: f32 = 0,
    settled: usize = 0,
    shortage: f32 = infinity,

    fn miss(p: *Paginator, amount: f32) void {
        if (amount > slack) p.shortage = @min(p.shortage, amount);
        p.strip.miss(p.index, amount);
    }

    fn run(p: *Paginator, jumps: []const Layout.Jump, reruns: bool) Allocator.Error!?Layout.Jump {
        const strip = p.strip;
        const s = p.box.style;
        const n = p.marks.len;
        var piece: usize = 0;
        var is_first = true;
        var known: usize = 0;
        var i: usize = 0;
        while (i < n) {
            const line = p.marks[i];
            if (known < jumps.len and jumps[known].line == i) {
                known += 1;
                _ = try strip.advance(p.index);
                p.index = strip.current;
                piece = i;
                is_first = false;
            }
            const top = strip.offset + line.top + p.shift;
            const bottom = strip.offset + line.bottom + p.shift;
            const end = strip.endOf(p.index);
            const tail = if (i + 1 == n) strip.tail else 0;
            const is_pressed = strip.press != .none and is_first and i + 1 == n and i > 0 and bottom <= end + slack;
            if (bottom + tail <= end + slack and !is_pressed) {
                i += 1;
                continue;
            }
            const is_tail = bottom <= end + slack;
            if (is_pressed and strip.press == .gentle and @min(i, n -| s.widows) < s.orphans) {
                i += 1;
                continue;
            }
            p.miss(if (is_tail) bottom + tail - end else bottom - end);
            var at = i;
            if (i == piece) {
                if (is_first and strip.free) {
                    strip.wants = true;
                    return null;
                }
                if (is_tail or strip.isTop(top)) {
                    if (!is_tail) strip.extend(p.index, bottom);
                    i += 1;
                    continue;
                }
                if (is_first) strip.violate(p.index);
            } else {
                const least = @max(1, if (is_first) s.orphans else @max(s.orphans, s.widows));
                const count = i - piece;
                if (count < least) {
                    if (is_first and strip.free and !strip.keeps) {
                        strip.wants = true;
                        return null;
                    }
                    if (!is_tail) strip.violate(p.index);
                } else at = @min(i, @max(piece + least, n -| s.widows));
                if (is_first and strip.free and is_tail and n - at < s.widows) {
                    strip.wants = true;
                    return null;
                }
            }
            const start = try strip.advance(p.index);
            if (strip.current == p.index) return null;
            p.index = strip.current;
            const y = start - strip.offset;
            if (reruns) return .{ .line = @intCast(at), .y = y };
            p.move(at, y - (p.marks[at].top + p.shift));
            piece = at;
            is_first = false;
            i = at;
        }
        return null;
    }

    fn move(p: *Paginator, line: usize, by: f32) void {
        p.settle(if (line == 0) 0 else p.marks[line - 1].end);
        p.shift += by;
    }

    fn settle(p: *Paginator, end: usize) void {
        if (p.shift != 0) for (p.box.fragments[p.settled..end]) |*f| {
            f.top += p.shift;
            f.baseline += p.shift;
            if (f.content == .box) f.content.box.y += p.shift;
        };
        p.settled = end;
    }
};

pub fn float(l: *Layout, box: *Box, y: f32, margins: [4]f32, container_width: f32) Allocator.Error!?f32 {
    const strip = l.strip.?;
    const top = strip.offset + y;
    _ = try strip.column(top);
    const index = indexAt(strip.list.items, top + slack);
    const start = strip.list.items[index].start;
    const end = strip.endOf(index);
    const over = top + margins[0] + box.height - end;
    const can_break = canBreak(l, box);
    if (over <= slack and !(can_break and box.has_breaks)) return null;
    const is_top = top <= start + slack;
    strip.miss(index, over);
    if (!is_top and (!can_break or avoidsInside(box))) return strip.list.items[try strip.next(index)].start - strip.offset;
    if (!can_break) return null;
    const saved = strip.*;
    strip.top = start;
    strip.current = index;
    strip.free = !is_top;
    strip.tail = 0;
    const edges = l.edgesOf(box.style, container_width);
    try enter(l, strip, box, 0, y + margins[0], container_width, box.width - edges.horizontal(), null);
    const wants = strip.wants;
    strip.wants = false;
    strip.top = saved.top;
    strip.current = saved.current;
    strip.free = saved.free;
    strip.tail = saved.tail;
    if (wants) return strip.list.items[try strip.next(index)].start - strip.offset;
    _ = try strip.column(top + margins[0] + box.height);
    return null;
}

fn span(l: *Layout, strip: *Strip, box: *Box, cursor: *Cursor, floats: *Floats, end: f32) Allocator.Error!void {
    const last = strip.list.getLast();
    const is_adjacent = strip.outside.items.len > 0 and @abs(cursor.y - last.start) < slack and cursor.positive + cursor.negative == 0 and strip.rows.getLast().first + 1 == strip.list.items.len and floats.items.items.len == 0;
    strip.trim(cursor);
    cursor.flush();
    var after: Cursor = .{};
    if (is_adjacent) {
        after.y = strip.rows.getLast().y - strip.trailing[0] - strip.trailing[1];
        after.positive, after.negative = strip.trailing;
        _ = strip.rows.pop();
        _ = strip.list.pop();
    } else after.y = try strip.finishRow(end, true);
    l.strip = null;
    defer l.strip = strip;
    var none: Floats = .{};
    try l.blockIn(box, strip.origin[0], strip.shape.room, &after, &none);
    box.flow = null;
    box.home = strip.owner;
    if (strip.outer) |o| {
        const bottom = strip.outer_offset + after.y;
        const top = bottom - box.height;
        const index = try o.column(top);
        if (bottom > o.endOf(index) + slack and top > o.list.items[index].start + slack) {
            const to = o.list.items[try o.next(index)].start - strip.outer_offset;
            after.y += to - box.y;
            box.y = to;
        }
    }
    try strip.outside.append(strip.a, box);
    strip.trailing = .{ after.positive, after.negative };
    const start = if (is_adjacent) end else end + gap_unit;
    try strip.startRow(after.y + after.positive + after.negative, start);
    strip.top = start;
    strip.current = strip.list.items.len - 1;
    strip.free = false;
    floats.items.clearRetainingCapacity();
    cursor.y = start;
}

pub const fragmentRows = rows.fragment;
