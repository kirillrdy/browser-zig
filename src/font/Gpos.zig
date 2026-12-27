const std = @import("std");
const Table = @import("TrueType.zig").Table;

const Gpos = @This();

table: Table,
lookups: [max_lookups]u16 = undefined,
count: usize = 0,

const max_lookups = 32;

pub fn init(table: Table) ?Gpos {
    if (table.u16At(0) != 1) return null;
    var g: Gpos = .{ .table = table };
    const language = languageOf(table.from(table.u16At(4))) orelse return null;
    const features = table.from(table.u16At(6));
    for (0..@min(language.u16At(4), 256)) |i| {
        const record = features.from(2 + @as(usize, language.u16At(6 + i * 2)) * 6);
        if (record.u32At(0) != 0x6B65726E) continue;
        const feature = features.from(record.u16At(4));
        for (0..@min(feature.u16At(2), 256)) |k| {
            const index = feature.u16At(4 + k * 2);
            if (g.count < max_lookups and std.mem.findScalar(u16, g.lookups[0..g.count], index) == null) {
                g.lookups[g.count] = index;
                g.count += 1;
            }
        }
    }
    if (g.count == 0) return null;
    std.mem.sort(u16, g.lookups[0..g.count], {}, std.sort.asc(u16));
    return g;
}

fn languageOf(scripts: Table) ?Table {
    var found: ?Table = null;
    for (0..scripts.u16At(0)) |i| {
        const record = scripts.from(2 + i * 6);
        if (record.bytes.len < 6) break;
        const tag = record.u32At(0);
        const is_latin = tag == 0x6C61746E;
        if (!is_latin and tag != 0x44464C54) continue;
        const script = scripts.from(record.u16At(4));
        if (script.u16At(0) == 0) continue;
        found = script.from(script.u16At(0));
        if (is_latin) break;
    }
    return found;
}

pub fn kerning(g: *const Gpos, left: u16, right: u16) f32 {
    const list = g.table.from(g.table.u16At(8));
    var total: f32 = 0;
    for (g.lookups[0..g.count]) |index| {
        if (index >= list.u16At(0)) continue;
        const lookup = list.from(list.u16At(2 + @as(usize, index) * 2));
        const kind = lookup.u16At(0);
        for (0..@min(lookup.u16At(4), 512)) |i| {
            var sub = lookup.from(lookup.u16At(6 + i * 2));
            var actual = kind;
            if (kind == 9) {
                actual = sub.u16At(2);
                sub = sub.from(sub.u32At(4));
            }
            if (actual != 2) continue;
            total += pair(sub, left, right) orelse continue;
            break;
        }
    }
    return total;
}

fn pair(t: Table, left: u16, right: u16) ?f32 {
    const place = coverage(t.from(t.u16At(2)), left) orelse return null;
    const first = t.u16At(4);
    const size = (@as(usize, @popCount(first)) + @popCount(t.u16At(6))) * 2;
    const at = @as(usize, @popCount(first & 3)) * 2;
    const has_advance = first & 4 != 0;
    switch (t.u16At(0)) {
        1 => {
            if (place >= t.u16At(8)) return null;
            const set = t.from(t.u16At(10 + place * 2));
            var low: usize = 0;
            var high: usize = set.u16At(0);
            while (low < high) {
                const middle = (low + high) / 2;
                const record = set.from(2 + middle * (2 + size));
                const glyph = record.u16At(0);
                if (glyph == right) return if (has_advance) @floatFromInt(record.i16At(2 + at)) else 0;
                if (glyph < right) low = middle + 1 else high = middle;
            }
            return null;
        },
        2 => {
            const one = classOf(t.from(t.u16At(8)), left);
            const two = classOf(t.from(t.u16At(10)), right);
            if (one >= t.u16At(12) or two >= t.u16At(14)) return null;
            const record = t.from(16 + (@as(usize, one) * t.u16At(14) + two) * size);
            return if (has_advance) @floatFromInt(record.i16At(at)) else 0;
        },
        else => return null,
    }
}

fn rangeOf(t: Table, count: usize, glyph: u16) ?Table {
    var low: usize = 0;
    var high = count;
    while (low < high) {
        const middle = (low + high) / 2;
        const record = t.from(middle * 6);
        if (glyph < record.u16At(0)) high = middle else if (glyph > record.u16At(2)) low = middle + 1 else return record;
    }
    return null;
}

fn coverage(t: Table, glyph: u16) ?usize {
    if (t.u16At(0) == 2) {
        const record = rangeOf(t.from(4), t.u16At(2), glyph) orelse return null;
        return @as(usize, record.u16At(4)) + glyph - record.u16At(0);
    }
    if (t.u16At(0) != 1) return null;
    var low: usize = 0;
    var high: usize = t.u16At(2);
    while (low < high) {
        const middle = (low + high) / 2;
        const v = t.u16At(4 + middle * 2);
        if (v == glyph) return middle;
        if (v < glyph) low = middle + 1 else high = middle;
    }
    return null;
}

fn classOf(t: Table, glyph: u16) u16 {
    if (t.u16At(0) == 1) {
        const first = t.u16At(2);
        return if (glyph >= first and glyph - first < t.u16At(4)) t.u16At(6 + @as(usize, glyph - first) * 2) else 0;
    }
    const record = rangeOf(t.from(4), t.u16At(2), glyph) orelse return 0;
    return record.u16At(4);
}
