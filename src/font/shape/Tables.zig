//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Table = @import("../TrueType.zig").Table;
const Variations = @import("../Variations.zig");
const Buffer = @import("Buffer.zig");
const unicode = @import("unicode.zig");
const tagOf = unicode.tagOf;

const Tables = @This();

arena: Allocator,
sides: [2]Side,
gdef: Table,
classes: Table,
attachments: Table,
mark_sets: Table,
variations: Variations,

pub const none = 0xFFFF;

pub const Side = struct {
    table: Table = .{},
    scripts: Table = .{},
    features: Table = .{},
    list: Table = .{},
    substitutions: Table = .{},
    lookups: []?*const Lookup = &.{},
    budget: usize = 1 << 22,

    fn init(arena: Allocator, table: Table, coordinates: *const [Variations.max_axes]f32) Allocator.Error!Side {
        if (table.u16At(0) != 1) return .{};
        const list = table.from(table.u16At(8));
        const lookups = try arena.alloc(?*const Lookup, if (table.u16At(8) == 0) 0 else @min(list.u16At(0), list.bytes.len / 2));
        @memset(lookups, null);
        return .{
            .table = table,
            .scripts = if (table.u16At(4) == 0) .{} else table.from(table.u16At(4)),
            .features = if (table.u16At(6) == 0) .{} else table.from(table.u16At(6)),
            .list = list,
            .substitutions = if (table.u16At(2) >= 1 and table.u32At(10) != 0) varied(table.from(table.u32At(10)), coordinates) else .{},
            .lookups = lookups,
        };
    }

    fn varied(table: Table, coordinates: *const [Variations.max_axes]f32) Table {
        for (0..@min(table.u32At(4), 1024)) |i| {
            const conditions = table.u32At(8 + i * 8);
            if (conditions != 0 and !allHold(table.from(conditions), coordinates)) continue;
            const place = table.u32At(12 + i * 8);
            return if (place == 0) .{} else table.from(place);
        }
        return .{};
    }

    fn allHold(set: Table, coordinates: *const [Variations.max_axes]f32) bool {
        for (0..@min(set.u16At(0), 256)) |i| {
            const c = set.from(set.u32At(2 + i * 4));
            if (c.u16At(0) != 1) return false;
            const axis = c.u16At(2);
            const at = if (axis < coordinates.len) coordinates[axis] * 16384 else 0;
            if (at < @as(f32, @floatFromInt(c.i16At(4))) or at > @as(f32, @floatFromInt(c.i16At(6)))) return false;
        }
        return true;
    }

    pub fn exists(s: *const Side) bool {
        return s.table.bytes.len > 0;
    }

    pub fn script(s: *const Side, tag: u32) ?Table {
        return tagged(s.scripts, s.scripts, 0, tag);
    }

    fn tagged(from: Table, records: Table, at: usize, tag: u32) ?Table {
        for (0..records.u16At(at)) |i| {
            const place = at + 2 + i * 6;
            if (place + 6 > records.bytes.len) return null;
            if (records.u32At(place) == tag) return from.from(records.u16At(place + 4));
        }
        return null;
    }

    pub fn hasLanguage(_: *const Side, found: ?Table, tag: u32) bool {
        const t = found orelse return false;
        return tagged(t, t, 2, tag) != null;
    }

    pub fn language(_: *const Side, found: ?Table, tag: u32) Table {
        const t = found orelse return .{};
        if (tag != 0) if (tagged(t, t, 2, tag)) |l| return l;
        return if (t.u16At(0) == 0) .{} else t.from(t.u16At(0));
    }

    pub fn featureTag(s: *const Side, index: u16) u32 {
        return if (index < s.features.u16At(0)) s.features.u32At(2 + @as(usize, index) * 6) else 0;
    }

    pub fn required(s: *const Side, lang: Table) u16 {
        if (lang.bytes.len < 6) return none;
        const index = lang.u16At(2);
        return if (index < s.features.u16At(0)) index else none;
    }

    pub fn feature(s: *const Side, lang: Table, tag: u32) u16 {
        for (0..lang.u16At(4)) |i| {
            if (8 + i * 2 > lang.bytes.len) break;
            const index = lang.u16At(6 + i * 2);
            if (s.featureTag(index) == tag) return index;
        }
        return none;
    }

    pub fn featureTable(s: *const Side, index: u16) Table {
        for (0..s.substitutions.u16At(4)) |i| {
            if (12 + i * 6 > s.substitutions.bytes.len) break;
            if (s.substitutions.u16At(6 + i * 6) == index) return s.substitutions.from(s.substitutions.u32At(8 + i * 6));
        }
        if (index >= s.features.u16At(0)) return .{};
        return s.features.from(s.features.u16At(6 + @as(usize, index) * 6));
    }

    pub fn lookup(s: *Side, arena: Allocator, index: usize, is_positioning: bool) Allocator.Error!?*const Lookup {
        if (index >= s.lookups.len) return null;
        if (s.lookups[index] == null) s.lookups[index] = try Lookup.init(arena, s.list.from(s.list.u16At(2 + index * 2)), if (is_positioning) 9 else 7, &s.budget);
        return s.lookups[index];
    }
};

pub const Lookup = struct {
    kind: u16,
    flags: u32,
    parts: []const Part,
    digest: Digest = .{},

    pub const Part = struct { table: Table, format: u16, kind: u16, digest: Digest, starts: Table };

    fn init(arena: Allocator, table: Table, extension: u16, budget: *usize) Allocator.Error!*const Lookup {
        const l = try arena.create(Lookup);
        var parts: std.ArrayList(Part) = .empty;
        const count: usize = @min(table.u16At(4), (table.bytes.len -| 6) / 2);
        var flags: u32 = table.u16At(2);
        if (flags & mark_filtering != 0) flags |= @as(u32, table.u16At(6 + count * 2)) << 16;
        l.* = .{ .kind = table.u16At(0), .flags = flags, .parts = &.{} };
        const is_extension = l.kind == extension;
        for (0..count) |i| {
            if (budget.* == 0) break;
            budget.* -|= 8;
            const place = table.u16At(6 + i * 2);
            if (place == 0) continue;
            var part = table.from(place);
            var kind = table.u16At(0);
            if (is_extension) {
                kind = part.u16At(2);
                if (part.u16At(0) != 1 or kind == extension or part.u32At(4) == 0) continue;
                if (l.kind == extension) l.kind = kind;
                if (kind != l.kind) continue;
                part = part.from(part.u32At(4));
            }
            const starts = firstCoverage(part, kind, extension == 9);
            const digest: Digest = .ofCoverage(starts, budget);
            l.digest.join(digest);
            try parts.append(arena, .{ .table = part, .format = part.u16At(0), .kind = kind, .digest = digest, .starts = starts });
        }
        l.parts = parts.items;
        return l;
    }

    fn firstCoverage(part: Table, kind: u16, is_positioning: bool) Table {
        const format = part.u16At(0);
        const context: u16 = if (is_positioning) 7 else 5;
        if (format == 3 and kind == context) return part.from(part.u16At(6));
        if (format == 3 and kind == context + 1) {
            const input = 4 + @as(usize, part.u16At(2)) * 2;
            return if (part.u16At(input) == 0) .{} else part.from(part.u16At(input + 2));
        }
        return part.from(part.u16At(2));
    }
};

pub const right_to_left = 1;
pub const ignore_bases = 2;
pub const ignore_ligatures = 4;
pub const ignore_marks = 8;
pub const ignored = 0xE;
pub const mark_filtering = 0x10;
pub const attachment = 0xFF00;

pub const Digest = struct {
    masks: [3]u64 = @splat(0),

    const shifts = [3]u5{ 4, 0, 6 };
    pub const full: Digest = .{ .masks = @splat(std.math.maxInt(u64)) };

    fn bit(glyph: u32, shift: u5) u64 {
        return @as(u64, 1) << @truncate(glyph >> shift);
    }

    pub fn add(d: *Digest, glyph: u32) void {
        for (&d.masks, shifts) |*m, s| m.* |= bit(glyph, s);
    }

    pub fn addRange(d: *Digest, first: u32, last: u32) void {
        if (last < first) return;
        for (&d.masks, shifts) |*m, s| {
            if ((last >> s) - (first >> s) >= 63) {
                m.* = std.math.maxInt(u64);
                continue;
            }
            const a = bit(first, s);
            const b = bit(last, s);
            m.* |= b +% (b -% a) -% @intFromBool(b < a);
        }
    }

    pub fn join(d: *Digest, other: Digest) void {
        for (&d.masks, other.masks) |*m, o| m.* |= o;
    }

    pub fn mayHave(d: *const Digest, glyph: u32) bool {
        for (d.masks, shifts) |m, s| if (m & bit(glyph, s) == 0) return false;
        return true;
    }

    pub fn mayMeet(d: *const Digest, other: *const Digest) bool {
        for (d.masks, other.masks) |m, o| if (m & o == 0) return false;
        return true;
    }

    fn ofCoverage(t: Table, budget: *usize) Digest {
        var d: Digest = .{};
        const count: usize = t.u16At(2);
        if (budget.* < count) {
            budget.* = 0;
            return full;
        }
        budget.* -= count;
        switch (t.u16At(0)) {
            1 => for (0..@min(count, t.bytes.len / 2)) |i| d.add(t.u16At(4 + i * 2)),
            2 => for (0..@min(count, t.bytes.len / 6)) |i| d.addRange(t.u16At(4 + i * 6), t.u16At(6 + i * 6)),
            else => {},
        }
        return d;
    }
};

pub fn child(t: Table, at: usize) Table {
    const place = t.u16At(at);
    return if (place == 0) .{} else t.from(place);
}

fn rangeOf(t: Table, count: usize, glyph: u32) ?Table {
    var low: usize = 0;
    var high = count;
    while (low < high) {
        const middle = (low + high) / 2;
        const record = t.from(middle * 6);
        if (glyph < record.u16At(0)) high = middle else if (glyph > record.u16At(2)) low = middle + 1 else return record;
    }
    return null;
}

pub fn coverage(t: Table, glyph: u32) ?usize {
    switch (t.u16At(0)) {
        1 => {
            var low: usize = 0;
            var high: usize = t.u16At(2);
            while (low < high) {
                const middle = (low + high) / 2;
                const v = t.u16At(4 + middle * 2);
                if (v == glyph) return if (4 + middle * 2 + 2 <= t.bytes.len) middle else null;
                if (v < glyph) low = middle + 1 else high = middle;
            }
            return null;
        },
        2 => {
            const record = rangeOf(t.from(4), @min(t.u16At(2), t.bytes.len / 6), glyph) orelse return null;
            return @as(usize, record.u16At(4)) + glyph - record.u16At(0);
        },
        else => return null,
    }
}

pub fn classOf(t: Table, glyph: u32) u16 {
    switch (t.u16At(0)) {
        1 => {
            const first = t.u16At(2);
            return if (glyph >= first and glyph - first < t.u16At(4)) t.u16At(6 + (glyph - first) * 2) else 0;
        },
        2 => {
            const record = rangeOf(t.from(4), @min(t.u16At(2), t.bytes.len / 6), glyph) orelse return 0;
            return record.u16At(4);
        },
        else => return 0,
    }
}

pub fn init(arena: Allocator, gsub: Table, gpos: Table, gdef: Table, coordinates: [Variations.max_axes]f32) Allocator.Error!Tables {
    const known = gdef.u16At(0) == 1;
    const minor = gdef.u16At(2);
    return .{
        .arena = arena,
        .sides = .{ try .init(arena, gsub, &coordinates), try .init(arena, gpos, &coordinates) },
        .gdef = gdef,
        .classes = if (known and gdef.u16At(4) != 0) gdef.from(gdef.u16At(4)) else .{},
        .attachments = if (known and gdef.u16At(10) != 0) gdef.from(gdef.u16At(10)) else .{},
        .mark_sets = if (known and minor >= 2 and gdef.u16At(12) != 0) gdef.from(gdef.u16At(12)) else .{},
        .variations = .{ .store = if (known and minor >= 3 and gdef.u32At(14) != 0) gdef.from(gdef.u32At(14)) else .{}, .coordinates = coordinates },
    };
}

pub fn hasClasses(t: *const Tables) bool {
    return t.classes.bytes.len > 0;
}

pub fn propsOf(t: *const Tables, glyph: u32) u16 {
    return switch (classOf(t.classes, glyph)) {
        1 => Buffer.base,
        2 => Buffer.ligature,
        3 => Buffer.mark | classOf(t.attachments, glyph) << 8,
        else => 0,
    };
}

pub fn inMarkSet(t: *const Tables, set: usize, glyph: u32) bool {
    if (t.mark_sets.u16At(0) != 1 or set >= t.mark_sets.u16At(2)) return false;
    const place = t.mark_sets.u32At(4 + set * 4);
    return place != 0 and coverage(t.mark_sets.from(place), glyph) != null;
}

pub fn cleanFlags(t: *const Tables, flags: u32) u32 {
    return if (flags & mark_filtering != 0 and flags >> 16 >= t.mark_sets.u16At(2)) flags & ~@as(u32, mark_filtering) else flags;
}

test "digests" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..500) |_| {
        var d: Digest = .{};
        const first = random.uintLessThan(u32, 60000);
        const last = first + random.uintLessThan(u32, 200);
        d.addRange(first, last);
        for (first..last + 1) |g| try std.testing.expect(d.mayHave(@intCast(g)));
    }
}
