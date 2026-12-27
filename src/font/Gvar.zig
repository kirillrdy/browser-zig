const std = @import("std");
const Allocator = std.mem.Allocator;
const Table = @import("TrueType.zig").Table;
const max_axes = @import("Variations.zig").max_axes;

const Gvar = @This();

table: Table,
coordinates: [max_axes]f32,
axes: usize,

pub const Delta = [2]f32;

const max_work = 1 << 22;

pub fn init(table: Table, coordinates: [max_axes]f32) ?Gvar {
    const axes = table.u16At(4);
    if (axes == 0 or axes > max_axes) return null;
    for (coordinates) |c| {
        if (c != 0) return .{ .table = table, .coordinates = coordinates, .axes = axes };
    }
    return null;
}

fn dataOf(g: *const Gvar, glyph: u16) Table {
    if (glyph >= g.table.u16At(12)) return .{};
    const i: usize = glyph;
    const start, const end = if (g.table.u16At(14) & 1 != 0)
        .{ @as(usize, g.table.u32At(20 + i * 4)), @as(usize, g.table.u32At(24 + i * 4)) }
    else
        .{ @as(usize, g.table.u16At(20 + i * 2)) * 2, @as(usize, g.table.u16At(22 + i * 2)) * 2 };
    const all = g.table.from(g.table.u32At(16));
    if (end <= start or end > all.bytes.len) return .{};
    return .{ .bytes = all.bytes[start..end] };
}

fn number(t: Table, at: usize) f32 {
    return @as(f32, @floatFromInt(t.i16At(at))) / 16384;
}

fn weightOf(g: *const Gvar, header: Table, flags: u16) f32 {
    const size = g.axes * 2;
    const peak = if (flags & 0x8000 != 0) header.from(4) else g.table.from(g.table.u32At(8) + @as(usize, flags & 0xFFF) * size);
    const inner = header.from(4 + if (flags & 0x8000 != 0) size else 0);
    var out: f32 = 1;
    for (0..g.axes) |i| {
        const p = number(peak, i * 2);
        const v = g.coordinates[i];
        if (p == 0 or v == p) continue;
        if (flags & 0x4000 != 0) {
            const from = number(inner, i * 2);
            const to = number(inner, size + i * 2);
            if (v <= from or v >= to) return 0;
            out *= if (v < p) (v - from) / (p - from) else (to - v) / (to - p);
        } else {
            if (v == 0 or v < @min(0, p) or v > @max(0, p)) return 0;
            out *= v / p;
        }
    }
    return out;
}

fn readPoints(a: Allocator, t: Table, at: *usize) Allocator.Error!?[]const u16 {
    var count: usize = t.u8At(at.*);
    at.* += 1;
    if (count == 0) return null;
    if (count & 0x80 != 0) {
        count = (count & 0x7F) << 8 | t.u8At(at.*);
        at.* += 1;
    }
    const out = try a.alloc(u16, count);
    var last: u16 = 0;
    var i: usize = 0;
    while (i < count) {
        const control = t.u8At(at.*);
        at.* += 1;
        for (0..@min((control & 0x7F) + 1, count - i)) |_| {
            if (control & 0x80 != 0) {
                last +%= t.u16At(at.*);
                at.* += 2;
            } else {
                last +%= t.u8At(at.*);
                at.* += 1;
            }
            out[i] = last;
            i += 1;
        }
    }
    return out;
}

fn readDeltas(t: Table, at: *usize, out: []Delta, axis: u1) void {
    var i: usize = 0;
    while (i < out.len) {
        const control = t.u8At(at.*);
        at.* += 1;
        for (0..@min((control & 0x3F) + 1, out.len - i)) |_| {
            var v: i16 = 0;
            if (control & 0x80 == 0) {
                if (control & 0x40 != 0) {
                    v = t.i16At(at.*);
                    at.* += 2;
                } else {
                    v = @as(i8, @bitCast(t.u8At(at.*)));
                    at.* += 1;
                }
            }
            out[i][axis] = @floatFromInt(v);
            i += 1;
        }
    }
}

pub fn deltas(g: *const Gvar, a: Allocator, glyph: u16, count: usize, points: []const Delta, ends: []const u32) Allocator.Error!?[]Delta {
    const t = g.dataOf(glyph);
    const tuples = t.u16At(0) & 0xFFF;
    if (tuples == 0) return null;
    const total = try a.alloc(Delta, count);
    @memset(total, .{ 0, 0 });
    const moved = try a.alloc(Delta, count);
    const touched = try a.alloc(bool, count);
    var data: usize = t.u16At(2);
    const shared = if (t.u16At(0) & 0x8000 != 0) try readPoints(a, t, &data) else null;
    var header: usize = 4;
    var work: usize = 0;
    for (0..tuples) |_| {
        const h = t.from(header);
        const size = h.u16At(0);
        const flags = h.u16At(2);
        const start = data;
        data += size;
        header += 4 + g.axes * 2 * ((@as(usize, flags >> 15)) + 2 * @as(usize, flags >> 14 & 1));
        if (header > t.bytes.len) break;
        const weight = g.weightOf(h, flags);
        if (weight == 0) continue;
        work += count;
        if (work > max_work) break;
        const end = @min(data, t.bytes.len);
        const body: Table = .{ .bytes = t.bytes[@min(start, end)..end] };
        var at: usize = 0;
        const chosen = if (flags & 0x2000 != 0) try readPoints(a, body, &at) else shared;
        const list = chosen orelse {
            readDeltas(body, &at, moved, 0);
            readDeltas(body, &at, moved, 1);
            for (total, moved) |*sum, m| for (sum, m) |*s, v| {
                s.* += v * weight;
            };
            continue;
        };
        const sparse = try a.alloc(Delta, list.len);
        readDeltas(body, &at, sparse, 0);
        readDeltas(body, &at, sparse, 1);
        @memset(moved, .{ 0, 0 });
        @memset(touched, false);
        for (list, sparse) |i, d| if (i < count) {
            moved[i] = d;
            touched[i] = true;
        };
        var from: usize = 0;
        for (ends) |to| {
            fill(points[from..to], moved[from..to], touched[from..to]);
            from = to;
        }
        for (total, moved) |*sum, m| for (sum, m) |*s, v| {
            s.* += v * weight;
        };
    }
    return total;
}

fn fill(points: []const Delta, moved: []Delta, touched: []const bool) void {
    const first = std.mem.findScalar(bool, touched, true) orelse return;
    var left = first;
    while (true) {
        var right = left + 1;
        while (right < touched.len and !touched[right]) right += 1;
        const wraps = right == touched.len;
        const next = if (wraps) first else right;
        for (left + 1..right) |i| between(points, moved, i, left, next);
        if (wraps) {
            for (0..first) |i| between(points, moved, i, left, next);
            return;
        }
        left = right;
    }
}

fn between(points: []const Delta, moved: []Delta, i: usize, left: usize, right: usize) void {
    for (0..2) |axis| {
        const a = points[left][axis];
        const b = points[right][axis];
        const p = points[i][axis];
        const da = moved[left][axis];
        const db = moved[right][axis];
        moved[i][axis] = if (a == b)
            (if (da == db) da else 0)
        else if (p <= @min(a, b))
            (if (a < b) da else db)
        else if (p >= @max(a, b))
            (if (a > b) da else db)
        else
            da + (db - da) * (p - a) / (b - a);
    }
}
