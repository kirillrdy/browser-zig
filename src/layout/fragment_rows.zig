const std = @import("std");
const Allocator = std.mem.Allocator;
const layouts = @import("../layout.zig");
const Layout = layouts.Layout;
const Box = layouts.Box;
const columns = @import("columns.zig");
const Strip = columns.Strip;
const table = @import("table.zig");

const slack = 1.0 / 128.0;

const Item = struct { box: *Box, top: f32, unit: usize = 0 };

const Unit = struct {
    first: usize,
    end: usize,
    top: f32,
    bottom: f32,
    shift: f32 = 0,
    growth: f32 = 0,

    fn holds(u: Unit, y: f32) bool {
        return y >= u.top - slack and y < u.bottom - slack;
    }
};

pub fn fragment(l: *Layout, strip: *Strip, box: *Box, bottom: f32, container_width: f32) Allocator.Error!f32 {
    const items = try itemsOf(l, box);
    if (items.len == 0) return bottom;
    const units = try unitsOf(l, items);
    var pager: Pager = .{ .l = l, .strip = strip, .items = items, .container_width = container_width, .is_table = box.table != null };
    for (units, 0..) |*u, i| {
        try pager.unit(u, if (i > 0) &units[i - 1] else null);
        if (strip.wants) return bottom;
    }
    if (box.table) |t| {
        moveRows(t, units);
    } else for (units) |u| for (items[u.first..u.end]) |item| {
        item.box.y += u.shift;
    };
    const last = units[units.len - 1];
    strip.current = try strip.column(strip.offset + last.bottom + last.shift + last.growth);
    return bottom + last.shift + last.growth;
}

fn itemsOf(l: *Layout, box: *Box) Allocator.Error![]Item {
    var out: std.ArrayList(Item) = .empty;
    if (box.table) |t| {
        const tops = try l.scratch.alloc(f32, t.rows.len);
        for (tops, t.rows) |*to, r| to.* = r.box.y + if (r.group) |g| g.y else 0;
        for (t.cells) |c| if (c.row < tops.len) try out.append(l.scratch, .{ .box = c.box, .top = tops[c.row] });
    } else for (box.children) |c| if (!c.isOut()) {
        const shift = columns.relativeShift(c)[1];
        try out.append(l.scratch, .{ .box = c, .top = c.y - shift });
    };
    std.mem.sort(Item, out.items, {}, struct {
        fn less(_: void, a: Item, b: Item) bool {
            return a.top < b.top;
        }
    }.less);
    return out.items;
}

fn unitsOf(l: *Layout, items: []const Item) Allocator.Error![]Unit {
    var out: std.ArrayList(Unit) = .empty;
    for (items, 0..) |item, i| {
        const bottom = item.top + item.box.height;
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (item.top < last.bottom - slack or item.top <= last.top + slack) {
                last.end = i + 1;
                last.bottom = @max(last.bottom, bottom);
                continue;
            }
        }
        try out.append(l.scratch, .{ .first = i, .end = i + 1, .top = item.top, .bottom = bottom });
    }
    return out.items;
}

const Pager = struct {
    l: *Layout,
    strip: *Strip,
    items: []const Item,
    container_width: f32,
    is_table: bool,

    fn unit(p: *Pager, u: *Unit, before: ?*const Unit) Allocator.Error!void {
        const strip = p.strip;
        const items = p.items[u.first..u.end];
        p.l.column_work += items.len;
        var can_break = true;
        var has_breaks = false;
        var avoids = false;
        for (items) |item| {
            if (!columns.canBreak(p.l, item.box) or columns.avoidsInside(item.box)) can_break = false;
            if (p.is_table) if (item.box.parent) |row| if (columns.avoidsInside(row)) {
                can_break = false;
            };
            if (item.box.has_breaks) has_breaks = true;
        }
        var index = strip.current;
        var free = strip.free;
        if (before) |b| {
            u.shift = b.shift + b.growth;
            const end = strip.offset + b.bottom + u.shift;
            index = try strip.column(end);
            free = end > strip.list.items[index].start + slack;
            const between: columns.Between = .of(p.items[b.first].box, items[0].box);
            avoids = between.avoids;
            if (between.forces) {
                u.shift = try strip.force(end) - strip.offset - u.top;
                index = strip.current;
                free = false;
            }
        }
        const top = strip.offset + u.top + u.shift;
        const over = strip.offset + u.bottom + u.shift - strip.endOf(index);
        if (over <= slack and !(can_break and has_breaks)) return;
        if (over > slack) strip.miss(index, over);
        if (can_break and top < strip.endOf(index)) {
            const saved = strip.top;
            strip.current = index;
            strip.free = free;
            if (!free) strip.top = strip.list.items[index].start;
            if (try p.breakInside(u, items, index, free)) {
                if (strip.top == strip.list.items[index].start) strip.top = saved;
                return;
            }
            strip.top = saved;
        } else if (!free and top <= strip.list.items[index].start + slack) {
            u.growth = 0;
            return;
        }
        if (before == null and strip.free) {
            strip.wants = true;
            return;
        }
        if (avoids and before != null and strip.free) strip.violate(index);
        const start = try strip.advance(index);
        if (strip.current == index) return;
        u.shift = start - strip.offset - u.top;
        index = strip.current;
        const still = strip.offset + u.bottom + u.shift - strip.endOf(index);
        if (still > slack) strip.miss(index, still);
        if (can_break) _ = try p.breakInside(u, items, index, false);
    }

    fn breakInside(p: *Pager, u: *Unit, items: []const Item, index: usize, free: bool) Allocator.Error!bool {
        const l = p.l;
        const strip = p.strip;
        const tail = strip.tail;
        defer strip.tail = tail;
        strip.tail = 0;
        const entered = strip.top;
        var latest = entered;
        var growth: f32 = 0;
        const old = u.bottom - u.top;
        const heights = try l.scratch.alloc(f32, items.len);
        for (items, heights) |item, *height| height.* = item.box.height;
        for (items) |item| {
            const b = item.box;
            strip.current = index;
            strip.top = entered;
            strip.free = free;
            const x = b.x;
            const y = b.y;
            const container = if (p.is_table) b.width else p.container_width;
            const edges = l.edgesOf(b.style, container);
            try columns.enter(l, strip, b, x, item.top + u.shift, container, b.width - edges.horizontal(), null);
            b.x = x;
            b.y = y;
            if (strip.wants) {
                strip.wants = false;
                strip.free = free;
                for (items, heights) |other, h| other.box.height = h;
                return false;
            }
            latest = @max(latest, strip.top);
            growth = @max(growth, item.top - u.top + b.height - old);
        }
        u.growth = growth;
        for (items, heights) |item, height| {
            const b = item.box;
            const reaches = item.top + height >= u.bottom - slack;
            b.height = if (reaches and (p.is_table or b.style.height == .auto)) @max(b.height, height + growth) else @max(b.height, height);
        }
        strip.top = latest;
        strip.current = try strip.column(strip.offset + u.bottom + u.shift + growth);
        return true;
    }
};

fn moveRows(t: *table.Table, units: []const Unit) void {
    var u: usize = 0;
    for (t.rows, 0..) |r, i| {
        const group_y = if (r.group) |g| g.y else 0;
        const top = r.box.y + group_y;
        while (u + 1 < units.len and units[u + 1].top <= top + slack) u += 1;
        const at = units[u];
        const is_last = i + 1 == t.rows.len or !at.holds(rowTop(t, i + 1));
        const shift = if (at.holds(top) or top >= at.top) at.shift else 0;
        r.box.y = top + shift;
        if (is_last) r.box.height += at.growth;
        if (t.edges) |e| e.lines[1][i] += shift;
        if (i + 1 == t.rows.len) if (t.edges) |e| {
            e.lines[1][i + 1] += shift + at.growth;
        };
    }
    for (t.groups) |g| {
        if (g.end <= g.first) continue;
        const first = t.rows[g.first].box;
        const last = t.rows[g.end - 1].box;
        g.box.y = first.y;
        g.box.height = last.y + last.height - first.y;
    }
    for (t.rows) |r| if (r.group) |g| {
        r.box.y -= g.y;
    };
}

fn rowTop(t: *const table.Table, index: usize) f32 {
    const r = t.rows[index];
    return r.box.y + if (r.group) |g| g.y else 0;
}
