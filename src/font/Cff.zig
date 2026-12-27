const std = @import("std");
const Table = @import("TrueType.zig").Table;
const Path = @import("../Path.zig");
const fixed = @import("fixed.zig");
const Variations = @import("Variations.zig");
const Allocator = std.mem.Allocator;

const Cff = @This();

glyphs: Index,
global_subroutines: Index,
font_dicts: Index,
selector: Table,
table: Table,
variations: Variations = .{},
charset: ?Table = null,
own: Table = .{},
is_first: bool = false,

const max_axes = Variations.max_axes;
const max_stack = 513;
const max_regions = Variations.max_regions;
const max_operators = 100_000;
const largest = 1 << 20;

const Index = struct {
    table: Table = .{},
    short: bool = false,

    fn count(i: Index) u32 {
        return if (i.short) i.table.u16At(0) else i.table.u32At(0);
    }

    fn header(i: Index) usize {
        return if (i.short) 2 else 4;
    }

    fn after(i: Index) Table {
        if (i.count() == 0) return i.table.from(i.header());
        return i.table.from(i.body() + i.offset(i.count()));
    }

    fn body(i: Index) usize {
        return i.header() + (@as(usize, i.count()) + 1) * i.table.u8At(i.header());
    }

    fn offset(i: Index, n: usize) usize {
        const size = i.table.u8At(i.header());
        var v: usize = 0;
        for (0..@min(size, 4)) |k| v = v << 8 | i.table.u8At(i.header() + 1 + n * size + k);
        return v;
    }

    fn get(i: Index, n: usize) Table {
        if (n >= i.count()) return .{};
        const base = i.body();
        const start = base + i.offset(n);
        const end = base + i.offset(n + 1);
        if (end <= start or end > i.table.bytes.len) return .{};
        return .{ .bytes = i.table.bytes[start..end] };
    }
};

fn placeOf(t: Table, d: Table, op: u16) Table {
    const v = (lookUp(d, op) orelse return .{})[1];
    return if (v > 0) t.from(@intFromFloat(v)) else .{};
}

fn initFirst(table: Table) ?Cff {
    const names: Index = .{ .table = table.from(table.u8At(2)), .short = true };
    const tops: Index = .{ .table = names.after(), .short = true };
    const strings: Index = .{ .table = tops.after(), .short = true };
    const dict = tops.get(0);
    const glyphs: Index = .{ .table = placeOf(table, dict, 17), .short = true };
    if (glyphs.count() == 0) return null;
    const is_keyed = lookUp(dict, 0x0C00 | 30) != null;
    return .{
        .is_first = true,
        .table = table,
        .glyphs = glyphs,
        .global_subroutines = .{ .table = strings.after(), .short = true },
        .font_dicts = .{ .table = placeOf(table, dict, 0x0C00 | 36), .short = true },
        .selector = placeOf(table, dict, 0x0C00 | 37),
        .own = if (is_keyed) .{} else dict,
        .charset = if (is_keyed) null else placeOf(table, dict, 15),
    };
}

pub fn init(table: Table, coordinates: [max_axes]f32) ?Cff {
    if (table.u8At(0) == 1) return initFirst(table);
    if (table.u8At(0) != 2) return null;
    const header = table.u8At(2);
    const top_size = table.u16At(3);
    const top = table.from(header);
    if (top.bytes.len < top_size) return null;
    const dict: Table = .{ .bytes = top.bytes[0..top_size] };
    const variations = placeOf(table, dict, 24);
    return .{
        .table = table,
        .glyphs = .{ .table = placeOf(table, dict, 17) },
        .global_subroutines = .{ .table = top.from(top_size) },
        .font_dicts = .{ .table = placeOf(table, dict, 0x0C00 | 36) },
        .selector = placeOf(table, dict, 0x0C00 | 37),
        .variations = .{ .store = variations.from(2), .coordinates = coordinates },
    };
}

fn lookUp(dict: Table, wanted: u16) ?[2]f64 {
    const all = lastOperands(4, dict, wanted) orelse return null;
    return all[2..].*;
}

fn lastOperands(comptime n: usize, dict: Table, wanted: u16) ?[n]f64 {
    var operands: [n]f64 = @splat(0);
    var at: usize = 0;
    while (at < dict.bytes.len) {
        const b = dict.u8At(at);
        at += 1;
        const value: f64 = switch (b) {
            0...24 => {
                var op: u16 = b;
                if (b == 12) {
                    op = 0x0C00 | @as(u16, dict.u8At(at));
                    at += 1;
                }
                if (op == wanted) return operands;
                operands = @splat(0);
                continue;
            },
            28 => blk: {
                at += 2;
                break :blk @floatFromInt(dict.i16At(at - 2));
            },
            29 => blk: {
                at += 4;
                break :blk @floatFromInt(@as(i32, @bitCast(dict.u32At(at - 4))));
            },
            30 => {
                while (at < dict.bytes.len) {
                    const digits = dict.u8At(at);
                    at += 1;
                    if (digits & 0xF == 0xF) break;
                }
                continue;
            },
            32...246 => @floatFromInt(@as(i32, b) - 139),
            247...250 => blk: {
                at += 1;
                break :blk @floatFromInt((@as(i32, b) - 247) * 256 + dict.u8At(at - 1) + 108);
            },
            251...254 => blk: {
                at += 1;
                break :blk @floatFromInt(-(@as(i32, b) - 251) * 256 - @as(i32, dict.u8At(at - 1)) - 108);
            },
            else => continue,
        };
        operands = operands[1..].* ++ .{value};
    }
    return null;
}

fn standardGlyph(f: *const Cff, code: f32) ?u16 {
    if (!(code >= 0 and code < 256)) return null;
    const wanted = standardName(@intFromFloat(code));
    const t = f.charset orelse return null;
    if (wanted == 0) return null;
    if (t.bytes.len == 0) return if (wanted < f.glyphs.count()) wanted else null;
    const kind = t.u8At(0);
    const count = @min(f.glyphs.count(), 0xFFFF);
    if (kind == 0) {
        for (1..@max(1, count)) |i| if (t.u16At(i * 2 - 1) == wanted) return @intCast(i);
        return null;
    }
    if (kind > 2) return null;
    const size: usize = if (kind == 1) 3 else 4;
    var at: usize = 1;
    var glyph: usize = 1;
    while (glyph < count and at < t.bytes.len) : (at += size) {
        const first = t.u16At(at);
        const more: usize = if (kind == 1) t.u8At(at + 2) else t.u16At(at + 2);
        if (wanted >= first and wanted - first <= more) return std.math.cast(u16, glyph + wanted - first);
        glyph += more + 1;
    }
    return null;
}

fn standardName(code: u8) u16 {
    const runs = [_][3]u8{
        .{ 32, 126, 1 },    .{ 161, 175, 96 },  .{ 177, 180, 111 }, .{ 182, 189, 115 }, .{ 191, 191, 123 },
        .{ 193, 200, 124 }, .{ 202, 203, 132 }, .{ 205, 208, 134 }, .{ 225, 225, 138 }, .{ 227, 227, 139 },
        .{ 232, 235, 140 }, .{ 241, 241, 144 }, .{ 245, 245, 145 }, .{ 248, 251, 146 },
    };
    for (runs) |r| if (code >= r[0] and code <= r[1]) return r[2] + (code - r[0]);
    return 0;
}

fn dictOf(f: *const Cff, glyph: u16) usize {
    const s = f.selector;
    switch (s.bytes.len) {
        0 => return 0,
        else => {},
    }
    switch (s.u8At(0)) {
        0 => return s.u8At(1 + @as(usize, glyph)),
        3 => {
            var lo: usize = 0;
            var hi: usize = s.u16At(1);
            while (lo + 1 < hi) {
                const mid = (lo + hi) / 2;
                if (s.u16At(3 + mid * 3) <= glyph) lo = mid else hi = mid;
            }
            return s.u8At(3 + lo * 3 + 2);
        },
        4 => {
            var lo: usize = 0;
            var hi: usize = @min(s.u32At(1), s.bytes.len / 6);
            while (lo + 1 < hi) {
                const mid = (lo + hi) / 2;
                if (s.u32At(5 + mid * 6) <= glyph) lo = mid else hi = mid;
            }
            return s.u16At(5 + lo * 6 + 4);
        },
        else => return 0,
    }
}

const Heights = struct {
    scale: i64,
    em_box: ?struct { bottom: i64, top: i64, scale: i64 } = null,

    const one = 1 << 16;
    const bottom = -120 * one - 1;
    const top = 880 * one + 1;

    fn init(scale: i64, private: Table) Heights {
        const group = lookUp(private, 0x0C11) orelse return .{ .scale = scale };
        if (group[1] != 1) return .{ .scale = scale };
        if (lastOperands(4, private, 6)) |d| {
            const low = d[0] + d[1];
            if (!(d[0] < -120 and low < -120 and low + d[2] > 880 and low + d[2] + d[3] > 880)) return .{ .scale = scale };
        }
        const low = whole(fixed.mul(bottom, scale)) - one / 2;
        const high = whole(fixed.mul(top, scale)) + one / 2;
        return .{ .scale = scale, .em_box = .{ .bottom = low, .top = high, .scale = fixed.div(high - low, top - bottom) } };
    }

    fn whole(v: i64) i64 {
        return (v + one / 2) & ~@as(i64, one - 1);
    }

    fn place(h: Heights, y: i64) i64 {
        const box = h.em_box orelse return fixed.mul(y, h.scale);
        if (y < bottom) return fixed.mul(y - bottom, h.scale) + box.bottom;
        if (y < top) return fixed.mul(y - bottom, box.scale) + box.bottom;
        return fixed.mul(y - top, h.scale) + box.top;
    }
};

pub fn addTo(f: *const Cff, path: *Path, glyph: u16, pixel_size: f32, units_per_em: f32, x: f32, is_hinted: bool) Allocator.Error!void {
    const dict = if (f.own.bytes.len > 0) f.own else f.font_dicts.get(f.dictOf(glyph));
    const scale = (fixed.div(@as(i32, @intFromFloat(@min(pixel_size, 4096) * 64)), @as(i32, @intFromFloat(@max(units_per_em, 1)))) + 32) >> 6;
    var run: Run = .{ .font = f, .path = path, .heights = .{ .scale = scale }, .origin = x };
    if (lookUp(dict, 18)) |private| if (private[0] > 0 and private[1] > 0) {
        const offset: usize = @intFromFloat(private[1]);
        const area = f.table.from(offset);
        const size: usize = @intFromFloat(private[0]);
        const private_dict: Table = .{ .bytes = area.bytes[0..@min(size, area.bytes.len)] };
        if (is_hinted) run.heights = .init(scale, private_dict);
        if (lookUp(private_dict, 19)) |v| if (v[1] > 0) {
            run.subroutines = .{ .table = area.from(@intFromFloat(v[1])), .short = f.is_first };
        };
        if (lookUp(private_dict, 22)) |v| if (v[1] >= 0) {
            run.setVariation(@intFromFloat(@min(v[1], 0xFFFF)));
        };
    };
    if (run.region_count == null) run.setVariation(0);
    run.width_pending = f.is_first;
    run.call(f.glyphs.get(glyph), 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => {},
    };
    if (run.open) try path.close();
}

const Run = struct {
    font: *const Cff,
    path: *Path,
    heights: Heights,
    origin: f32,
    subroutines: Index = .{},
    stack: [max_stack]f32 = undefined,
    len: usize = 0,
    point: Path.Point = .{ 0, 0 },
    open: bool = false,
    stems: usize = 0,
    region_count: ?usize = null,
    scalars: [max_regions]f32 = undefined,
    budget: usize = max_operators,
    width_pending: bool = false,
    ended: bool = false,
    is_accent: bool = false,
    memory: [32]f32 = @splat(0),

    const Error = error{Malformed} || Allocator.Error;

    fn setVariation(r: *Run, which: u16) void {
        r.region_count = r.font.variations.scalars(which, &r.scalars);
    }

    fn call(r: *Run, code: Table, depth: usize) Error!void {
        if (depth > 10) return error.Malformed;
        var at: usize = 0;
        while (at < code.bytes.len and !r.ended) {
            const b = code.u8At(at);
            at += 1;
            switch (b) {
                28 => {
                    try r.push(@floatFromInt(code.i16At(at)));
                    at += 2;
                    continue;
                },
                32...246 => {
                    try r.push(@floatFromInt(@as(i32, b) - 139));
                    continue;
                },
                247...250 => {
                    try r.push(@floatFromInt((@as(i32, b) - 247) * 256 + code.u8At(at) + 108));
                    at += 1;
                    continue;
                },
                251...254 => {
                    try r.push(@floatFromInt(-(@as(i32, b) - 251) * 256 - @as(i32, code.u8At(at)) - 108));
                    at += 1;
                    continue;
                },
                255 => {
                    try r.push(@as(f32, @floatFromInt(@as(i32, @bitCast(code.u32At(at))))) / 65536);
                    at += 4;
                    continue;
                },
                else => {},
            }
            if (r.budget == 0) return error.Malformed;
            r.budget -= 1;
            const s = r.operands(b);
            switch (b) {
                10, 29 => {
                    const index = if (b == 10) r.subroutines else r.font.global_subroutines;
                    const bias: f32 = if (index.count() < 1240) 107 else if (index.count() < 33900) 1131 else 32768;
                    const n = (try r.pop()) + bias;
                    if (!(n >= 0 and n < 65536)) return error.Malformed;
                    try r.call(index.get(@intFromFloat(n)), depth + 1);
                    continue;
                },
                11 => return,
                14 => {
                    r.ended = true;
                    if (r.font.is_first and s.len >= 4) return r.accented(s[s.len - 4 ..][0..4].*);
                    return;
                },
                15 => {
                    const n = try r.pop();
                    r.setVariation(if (n >= 0 and n < 65536) @intFromFloat(n) else return error.Malformed);
                },
                16 => {
                    try r.blend();
                    continue;
                },
                1, 3, 18, 23 => r.stems += s.len / 2,
                19, 20 => {
                    r.stems += s.len / 2;
                    at += (r.stems + 7) / 8;
                },
                21 => if (s.len >= 2) try r.move(s[s.len - 2], s[s.len - 1]),
                22 => if (s.len >= 1) try r.move(s[s.len - 1], 0),
                4 => if (s.len >= 1) try r.move(0, s[s.len - 1]),
                5 => {
                    var i: usize = 0;
                    while (i + 2 <= s.len) : (i += 2) try r.line(s[i], s[i + 1]);
                },
                6, 7 => for (s, 0..) |v, i| {
                    if ((b == 6) == (i % 2 == 0)) try r.line(v, 0) else try r.line(0, v);
                },
                8, 24 => {
                    var i: usize = 0;
                    while (i + 6 <= s.len) : (i += 6) try r.curve(s[i], s[i + 1], s[i + 2], s[i + 3], s[i + 4], s[i + 5]);
                    if (b == 24 and i + 2 <= s.len) try r.line(s[i], s[i + 1]);
                },
                25 => {
                    var i: usize = 0;
                    while (i + 8 <= s.len) : (i += 2) try r.line(s[i], s[i + 1]);
                    if (i + 6 <= s.len) try r.curve(s[i], s[i + 1], s[i + 2], s[i + 3], s[i + 4], s[i + 5]);
                },
                26, 27 => {
                    var i: usize = s.len % 4;
                    var extra: f32 = if (i != 0) s[0] else 0;
                    if (i > 1) return error.Malformed;
                    while (i + 4 <= s.len) : (i += 4) {
                        if (b == 26) {
                            try r.curve(extra, s[i], s[i + 1], s[i + 2], 0, s[i + 3]);
                        } else {
                            try r.curve(s[i], extra, s[i + 1], s[i + 2], s[i + 3], 0);
                        }
                        extra = 0;
                    }
                },
                30, 31 => {
                    var horizontal = b == 31;
                    var i: usize = 0;
                    while (i + 4 <= s.len) : (i += 4) {
                        const last = if (s.len - i == 5) s[i + 4] else 0;
                        if (horizontal) {
                            try r.curve(s[i], 0, s[i + 1], s[i + 2], last, s[i + 3]);
                        } else {
                            try r.curve(0, s[i], s[i + 1], s[i + 2], s[i + 3], last);
                        }
                        horizontal = !horizontal;
                    }
                },
                12 => {
                    const op = code.u8At(at);
                    at += 1;
                    if (r.font.is_first and op < 34) {
                        try r.compute(op);
                        continue;
                    }
                    try r.flex(op, s);
                },
                else => return error.Malformed,
            }
            r.len = 0;
        }
    }

    fn operands(r: *Run, op: u8) []const f32 {
        const s = r.stack[0..r.len];
        if (!r.width_pending) return s;
        const has_width = switch (op) {
            1, 3, 18, 19, 20, 23 => s.len % 2 == 1,
            4, 22 => s.len > 1,
            21 => s.len > 2,
            14 => s.len == 1 or s.len == 5,
            else => return s,
        };
        r.width_pending = false;
        return if (has_width) s[1..] else s;
    }

    fn accented(r: *Run, s: [4]f32) Error!void {
        if (r.is_accent) return error.Malformed;
        r.is_accent = true;
        for ([_]f32{ s[2], s[3] }, [_]Path.Point{ .{ 0, 0 }, .{ s[0], s[1] } }) |code, from| {
            const glyph = r.font.standardGlyph(code) orelse continue;
            if (r.open) try r.path.close();
            r.open = false;
            r.ended = false;
            r.width_pending = true;
            r.stems = 0;
            r.len = 0;
            r.point = from;
            try r.call(r.font.glyphs.get(glyph), 1);
        }
        r.ended = true;
    }

    fn compute(r: *Run, op: u8) Error!void {
        switch (op) {
            3, 4, 10, 11, 12, 15, 24 => {
                const b = try r.pop();
                const a = try r.pop();
                try r.push(switch (op) {
                    3 => @floatFromInt(@intFromBool(a != 0 and b != 0)),
                    4 => @floatFromInt(@intFromBool(a != 0 or b != 0)),
                    10 => a + b,
                    11 => a - b,
                    12 => if (b == 0) return error.Malformed else a / b,
                    15 => @floatFromInt(@intFromBool(a == b)),
                    else => a * b,
                });
            },
            5, 9, 14, 26 => {
                const a = try r.pop();
                try r.push(switch (op) {
                    5 => @floatFromInt(@intFromBool(a == 0)),
                    9 => @abs(a),
                    14 => -a,
                    else => @sqrt(@max(0, a)),
                });
            },
            18 => _ = try r.pop(),
            20 => {
                const place = try r.slot();
                place.* = try r.pop();
            },
            21 => {
                const place = try r.slot();
                try r.push(place.*);
            },
            22 => {
                const b = try r.pop();
                const a = try r.pop();
                const second = try r.pop();
                const first = try r.pop();
                try r.push(if (a <= b) first else second);
            },
            23 => try r.push(0.5),
            27 => {
                const a = try r.pop();
                try r.push(a);
                try r.push(a);
            },
            28 => {
                const b = try r.pop();
                const a = try r.pop();
                try r.push(b);
                try r.push(a);
            },
            29 => {
                const wanted = std.math.clamp(try r.pop(), 0, max_stack);
                const i: usize = @intFromFloat(wanted);
                if (i >= r.len) return error.Malformed;
                try r.push(r.stack[r.len - 1 - i]);
            },
            30 => {
                const by = try r.pop();
                const wanted = try r.pop();
                if (!(wanted >= 0 and wanted <= max_stack and @abs(by) <= max_stack)) return error.Malformed;
                const count: usize = @intFromFloat(wanted);
                if (count > r.len) return error.Malformed;
                if (count == 0) return;
                const turn: usize = @intCast(@mod(@as(i32, @intFromFloat(by)), @as(i32, @intCast(count))));
                std.mem.rotate(f32, r.stack[r.len - count .. r.len], count - turn);
            },
            else => return error.Malformed,
        }
    }

    fn slot(r: *Run) Error!*f32 {
        const i = try r.pop();
        if (!(i >= 0 and i < r.memory.len)) return error.Malformed;
        return &r.memory[@intFromFloat(i)];
    }

    fn flex(r: *Run, op: u8, s: []const f32) Error!void {
        const needed: usize = switch (op) {
            34 => 7,
            35 => 12,
            36 => 9,
            37 => 11,
            else => return error.Malformed,
        };
        if (s.len < needed) return error.Malformed;
        switch (op) {
            34 => {
                try r.curve(s[0], 0, s[1], s[2], s[3], 0);
                try r.curve(s[4], 0, s[5], -s[2], s[6], 0);
            },
            35 => {
                try r.curve(s[0], s[1], s[2], s[3], s[4], s[5]);
                try r.curve(s[6], s[7], s[8], s[9], s[10], s[11]);
            },
            36 => {
                try r.curve(s[0], s[1], s[2], s[3], s[4], 0);
                try r.curve(s[5], 0, s[6], s[7], s[8], -(s[1] + s[3] + s[7]));
            },
            else => {
                const dx = s[0] + s[2] + s[4] + s[6] + s[8];
                const dy = s[1] + s[3] + s[5] + s[7] + s[9];
                try r.curve(s[0], s[1], s[2], s[3], s[4], s[5]);
                if (@abs(dx) > @abs(dy)) {
                    try r.curve(s[6], s[7], s[8], s[9], s[10], -dy);
                } else {
                    try r.curve(s[6], s[7], s[8], s[9], -dx, s[10]);
                }
            },
        }
    }

    fn blend(r: *Run) Error!void {
        const wanted = try r.pop();
        const regions = r.region_count orelse 0;
        if (!(wanted >= 0 and wanted <= max_stack)) return error.Malformed;
        const count: usize = @intFromFloat(wanted);
        const total = count * (regions + 1);
        if (total > r.len) return error.Malformed;
        const base = r.len - total;
        for (0..count) |i| {
            const deltas = r.stack[base + count + i * regions ..][0..regions];
            const v = &r.stack[base + i];
            for (deltas, r.scalars[0..regions]) |delta, scalar| v.* += delta * scalar;
            v.* = std.math.clamp(v.*, -largest, largest);
        }
        r.len = base + count;
    }

    fn push(r: *Run, v: f32) Error!void {
        if (r.len == max_stack or !(@abs(v) <= largest)) return error.Malformed;
        r.stack[r.len] = v;
        r.len += 1;
    }

    fn pop(r: *Run) Error!f32 {
        if (r.len == 0) return error.Malformed;
        r.len -= 1;
        return r.stack[r.len];
    }

    fn advance(r: *Run, dx: f32, dy: f32) Path.Point {
        const limit = 1 << 15;
        r.point = .{ std.math.clamp(r.point[0] + dx, -limit, limit), std.math.clamp(r.point[1] + dy, -limit, limit) };
        const x: i64 = @round(r.point[0] * 65536);
        const y: i64 = @round(r.point[1] * 65536);
        return .{ toPixels(fixed.mul(x, r.heights.scale)) + r.origin, -toPixels(r.heights.place(y)) };
    }

    fn toPixels(v: i64) f32 {
        return @as(f32, @floatFromInt(v >> 10)) / 64;
    }

    fn move(r: *Run, dx: f32, dy: f32) Error!void {
        if (r.open) try r.path.close();
        r.open = true;
        try r.path.moveTo(r.advance(dx, dy));
    }

    fn line(r: *Run, dx: f32, dy: f32) Error!void {
        if (!r.open) return error.Malformed;
        try r.path.lineTo(r.advance(dx, dy));
    }

    fn curve(r: *Run, dx1: f32, dy1: f32, dx2: f32, dy2: f32, dx3: f32, dy3: f32) Error!void {
        if (!r.open) return error.Malformed;
        const a = r.advance(dx1, dy1);
        const b = r.advance(dx2, dy2);
        try r.path.cubicTo(a, b, r.advance(dx3, dy3));
    }
};

test "damaged tables" {
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    var path: Path = .{ .gpa = std.testing.allocator };
    defer path.deinit();
    for (0..2000) |_| {
        var data: [400]u8 = undefined;
        random.bytes(&data);
        data[0..5].* = .{ 2, 0, 5, 0, 7 };
        data[5..12].* = .{ 28, 0, 40, 17, 28, 0, 100 };
        data[12] = 24;
        data[40..52].* = .{ 0, 0, 0, 1, 2, 0, 1, 1, 0, 139, 139, 21 };
        const font = init(.{ .bytes = &data }, @splat(0.5)) orelse continue;
        path.clear();
        try font.addTo(&path, 0, 10, 1000, 0, true);
    }
}

test "em box alignment" {
    const h: Heights = .init(1049, .{ .bytes = &.{ 140, 12, 17 } });
    try std.testing.expectEqual(-5 * 65536 / 2, h.place(Heights.bottom));
    try std.testing.expectEqual(29 * 65536 / 2, h.place(Heights.top));
    const plain: Heights = .init(1049, .{});
    try std.testing.expectEqual(1049 * 100, plain.place(100 * 65536));
}

fn testFont(gpa: Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, "testdata/fonts/outlines.otf", gpa, .limited(1 << 16));
}

fn expectOutline(font: *const Cff, glyph: u16, wanted: []const Path.Point) !void {
    var path: Path = .{ .gpa = std.testing.allocator };
    defer path.deinit();
    try font.addTo(&path, glyph, 1000, 1000, 0, true);
    for (path.points.items) |*p| p[1] = 0 - p[1];
    try std.testing.expectEqualSlices(Path.Point, wanted, path.points.items);
}

test "CFF glyphs" {
    const gpa = std.testing.allocator;
    const data = try testFont(gpa);
    defer gpa.free(data);
    const font = (try @import("TrueType.zig").init(data, .{})).cff.?;
    try expectOutline(&font, 2, &.{ .{ 50, 0 }, .{ 250, 700 }, .{ 450, 0 } });
    try expectOutline(&font, 4, &.{ .{ 50, 0 }, .{ 250, 700 }, .{ 450, 0 }, .{ 240, 750 }, .{ 300, 850 }, .{ 340, 840 }, .{ 290, 750 } });
    try expectOutline(&font, 6, &.{ .{ 0, 0 }, .{ 100, 0 }, .{ 100, 100 }, .{ 50, 100 } });
}

test "charstring arithmetic" {
    var path: Path = .{ .gpa = std.testing.allocator };
    defer path.deinit();
    const font: Cff = .{ .glyphs = .{}, .global_subroutines = .{}, .font_dicts = .{}, .selector = .{}, .table = .{}, .is_first = true };
    var run: Run = .{ .font = &font, .path = &path, .heights = .{ .scale = 65536 }, .origin = 0 };
    const n = struct {
        fn n(v: i32) u8 {
            return @intCast(v + 139);
        }
    }.n;
    try run.call(.{ .bytes = &.{
        n(3),  n(4),  12,    10,    n(5),  12,   24, n(50), 21,
        n(10), n(20), n(30), n(40), n(4),  n(1), 12, 30,    5,
        n(7),  n(0),  12,    20,    n(0),  12,   21, n(1),  n(2),
        n(3),  n(4),  12,    22,    12,    28,   5,  n(9),  12,
        14,    12,    27,    5,     n(16), 12,   26, n(3),  12,
        9,     n(1),  12,    29,    12,    18,   12, 11,    6,
    } }, 0);
    for (path.points.items) |*p| p[1] = 0 - p[1];
    try std.testing.expectEqualSlices(Path.Point, &.{ .{ 35, 50 }, .{ 75, 60 }, .{ 95, 90 }, .{ 96, 97 }, .{ 87, 88 }, .{ 88, 88 } }, path.points.items);
}

test "damaged CFF fonts" {
    const gpa = std.testing.allocator;
    const data = try testFont(gpa);
    defer gpa.free(data);
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    const copy = try gpa.dupe(u8, data);
    defer gpa.free(copy);
    var path: Path = .{ .gpa = gpa };
    defer path.deinit();
    for (0..3000) |_| {
        @memcpy(copy, data);
        for (0..random.intRangeAtMost(usize, 1, 6)) |_| copy[random.uintLessThan(usize, copy.len)] = random.int(u8);
        const font = @import("TrueType.zig").init(copy, .{}) catch continue;
        path.clear();
        if (font.cff) |*cff| for (0..7) |g| try cff.addTo(&path, @intCast(g), 20, font.units_per_em, 0, true);
    }
}
