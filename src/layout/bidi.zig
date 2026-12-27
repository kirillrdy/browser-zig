const std = @import("std");
const Allocator = std.mem.Allocator;
const unicode = @import("../font/shape/unicode.zig");
const Class = unicode.Bidi;

const max_depth = 125;
const max_open_brackets = 63;
const none = std.math.maxInt(u32);

pub const Char = struct {
    code: u32 = 0,
    class: Class,
    original: Class,
    level: u8 = 0,
    match: u32 = none,

    pub fn of(code: u32) Char {
        const class = unicode.bidi(code);
        return .{ .code = code, .class = class, .original = class };
    }

    pub fn ofClass(class: Class) Char {
        return .{ .class = class, .original = class };
    }

    pub fn isRemoved(c: *const Char) bool {
        return switch (c.original) {
            .LRE, .RLE, .LRO, .RLO, .PDF, .BN => true,
            else => false,
        };
    }

    fn startsIsolate(c: *const Char) bool {
        return c.original == .LRI or c.original == .RLI or c.original == .FSI;
    }

    fn isNeutral(c: *const Char) bool {
        return switch (c.class) {
            .B, .S, .WS, .ON, .LRI, .RLI, .FSI, .PDI => true,
            else => false,
        };
    }
};

pub fn isRightToLeft(text: []const u8) bool {
    for (text, 0..) |c, i| if (c >= 0xD6) switch (c) {
        0xD6...0xDF => return true,
        0xE0 => if (i + 1 < text.len and text[i + 1] < 0xA4) return true,
        0xE2 => if (i + 2 < text.len and (text[i + 1] == 0x80 or text[i + 1] == 0x81) and unicode.isIgnorable(@as(u32, 0x2000) | @as(u32, text[i + 1] & 0x3F) << 6 | text[i + 2] & 0x3F) and text[i + 2] != 0x8B) return true,
        0xEF => if (i + 1 < text.len and text[i + 1] >= 0xAC and text[i + 1] <= 0xBB) return true,
        0xF0 => if (i + 1 < text.len and (text[i + 1] == 0x90 or text[i + 1] == 0x9E)) return true,
        else => {},
    };
    return false;
}

pub fn firstStrong(text: []const u8) ?u1 {
    var pos: usize = 0;
    var isolates: usize = 0;
    while (pos < text.len) {
        const code = @import("../font/Library.zig").decode(text, &pos);
        switch (unicode.bidi(code)) {
            .L => if (isolates == 0) return 0,
            .R, .AL => if (isolates == 0) return 1,
            .LRI, .RLI, .FSI => isolates += 1,
            .PDI => isolates -|= 1,
            else => {},
        }
    }
    return null;
}

fn strongAfter(chars: []const Char, start: usize, end: usize) ?u1 {
    var i = start;
    while (i < end) : (i += 1) switch (chars[i].original) {
        .L => return 0,
        .R, .AL => return 1,
        .LRI, .RLI, .FSI => i = if (chars[i].match == none) return null else chars[i].match,
        else => {},
    };
    return null;
}

const Run = struct { first: u32, last: u32, level: u8 };

const Resolver = struct {
    arena: Allocator,
    chars: []Char,
    base: u8,
    runs: std.ArrayList(Run) = .empty,
    run_of: []u32,
    sequence: std.ArrayList(u32) = .empty,
};

pub fn resolve(arena: Allocator, chars: []Char, wanted: ?u1) Allocator.Error!u8 {
    try matchIsolates(arena, chars);
    const base: u8 = wanted orelse strongAfter(chars, 0, chars.len) orelse 0;
    explicitLevels(chars, base);
    var r: Resolver = .{ .arena = arena, .chars = chars, .base = base, .run_of = try arena.alloc(u32, chars.len) };
    try levelRuns(&r);
    for (r.runs.items, 0..) |run, i| {
        const first = &chars[run.first];
        if (first.original == .PDI and first.match != none) continue;
        try sequenceFrom(&r, i);
    }
    resetSeparators(chars, base);
    return base;
}

fn matchIsolates(arena: Allocator, chars: []Char) Allocator.Error!void {
    var open: std.ArrayList(u32) = .empty;
    for (chars, 0..) |*c, i| {
        if (c.startsIsolate()) try open.append(arena, @intCast(i)) else if (c.original == .PDI) {
            const start = open.pop() orelse continue;
            c.match = start;
            chars[start].match = @intCast(i);
        }
    }
}

const Status = struct { level: u8, override: ?Class, is_isolate: bool };

fn explicitLevels(chars: []Char, base: u8) void {
    var stack: [max_depth + 2]Status = undefined;
    stack[0] = .{ .level = base, .override = null, .is_isolate = false };
    var depth: usize = 1;
    var overflow_isolates: usize = 0;
    var overflow_embeddings: usize = 0;
    var valid_isolates: usize = 0;
    for (chars, 0..) |*c, i| {
        const top = stack[depth - 1];
        c.level = top.level;
        switch (c.original) {
            .RLE, .LRE, .RLO, .LRO => |class| {
                const next = nextLevel(top.level, class == .RLE or class == .RLO);
                if (next <= max_depth and overflow_isolates == 0 and overflow_embeddings == 0) {
                    stack[depth] = .{ .level = next, .override = switch (class) {
                        .RLO => .R,
                        .LRO => .L,
                        else => null,
                    }, .is_isolate = false };
                    depth += 1;
                } else if (overflow_isolates == 0) overflow_embeddings += 1;
            },
            .RLI, .LRI, .FSI => |class| {
                if (top.override) |o| c.class = o;
                const is_rtl = if (class == .FSI) strongAfter(chars, i + 1, if (c.match == none) chars.len else c.match) == 1 else class == .RLI;
                const next = nextLevel(top.level, is_rtl);
                if (next <= max_depth and overflow_isolates == 0 and overflow_embeddings == 0) {
                    valid_isolates += 1;
                    stack[depth] = .{ .level = next, .override = null, .is_isolate = true };
                    depth += 1;
                } else overflow_isolates += 1;
            },
            .PDI => {
                if (overflow_isolates > 0) overflow_isolates -= 1 else if (valid_isolates > 0) {
                    overflow_embeddings = 0;
                    while (!stack[depth - 1].is_isolate) depth -= 1;
                    depth -= 1;
                    valid_isolates -= 1;
                }
                const outer = stack[depth - 1];
                c.level = outer.level;
                if (outer.override) |o| c.class = o;
            },
            .PDF => if (overflow_isolates == 0) {
                if (overflow_embeddings > 0) overflow_embeddings -= 1 else if (!top.is_isolate and depth >= 2) depth -= 1;
            },
            .B => c.level = base,
            .BN => {},
            else => if (top.override) |o| {
                c.class = o;
            },
        }
    }
}

fn nextLevel(level: u8, is_rtl: bool) u8 {
    return if (is_rtl) (level + 1) | 1 else (level + 2) & ~@as(u8, 1);
}

fn levelRuns(r: *Resolver) Allocator.Error!void {
    var last: ?u8 = null;
    for (r.chars, 0..) |*c, i| {
        if (c.isRemoved()) continue;
        if (last != c.level) try r.runs.append(r.arena, .{ .first = @intCast(i), .last = @intCast(i), .level = c.level });
        last = c.level;
        r.runs.items[r.runs.items.len - 1].last = @intCast(i);
        r.run_of[i] = @intCast(r.runs.items.len - 1);
    }
}

fn sequenceFrom(r: *Resolver, start: usize) Allocator.Error!void {
    r.sequence.clearRetainingCapacity();
    const runs = r.runs.items;
    var at = start;
    while (true) {
        for (r.chars[runs[at].first .. runs[at].last + 1], runs[at].first..) |*c, i| if (!c.isRemoved()) try r.sequence.append(r.arena, @intCast(i));
        const last = &r.chars[runs[at].last];
        if (!last.startsIsolate() or last.match == none) break;
        at = r.run_of[last.match];
    }
    const level = runs[start].level;
    const before = if (start > 0) runs[start - 1].level else r.base;
    const after = if (r.chars[runs[at].last].startsIsolate() or at + 1 == runs.len) r.base else runs[at + 1].level;
    const seq: Sequence = .{
        .chars = r.chars,
        .items = r.sequence.items,
        .level = level,
        .sos = directionOf(@max(level, before)),
        .eos = directionOf(@max(level, after)),
    };
    seq.weak();
    try seq.brackets(r.arena);
    seq.neutrals();
    seq.implicit();
}

fn directionOf(level: u8) Class {
    return if (level & 1 == 1) .R else .L;
}

const Sequence = struct {
    chars: []Char,
    items: []const u32,
    level: u8,
    sos: Class,
    eos: Class,

    fn at(s: Sequence, i: usize) *Char {
        return &s.chars[s.items[i]];
    }

    fn weak(s: Sequence) void {
        var previous = s.sos;
        var strong = s.sos;
        for (0..s.items.len) |i| {
            const c = s.at(i);
            if (c.class == .NSM) c.class = switch (previous) {
                .LRI, .RLI, .FSI, .PDI => .ON,
                else => previous,
            };
            previous = c.class;
            switch (c.class) {
                .L, .R, .AL => strong = c.class,
                .EN => if (strong == .AL) {
                    c.class = .AN;
                },
                else => {},
            }
        }
        for (0..s.items.len) |i| if (s.at(i).class == .AL) {
            s.at(i).class = .R;
        };
        if (s.items.len > 2) for (1..s.items.len - 1) |i| {
            const c = s.at(i);
            const left = s.at(i - 1).class;
            if (left != s.at(i + 1).class) continue;
            if (c.class == .ES and left == .EN) c.class = .EN;
            if (c.class == .CS and (left == .EN or left == .AN)) c.class = left;
        };
        s.terminators();
        strong = s.sos;
        for (0..s.items.len) |i| {
            const c = s.at(i);
            if (c.class == .L or c.class == .R) strong = c.class;
            if (c.class == .EN and strong == .L) c.class = .L;
        }
    }

    fn terminators(s: Sequence) void {
        var i: usize = 0;
        while (i < s.items.len) {
            if (s.at(i).class != .ET) {
                switch (s.at(i).class) {
                    .ES, .CS => s.at(i).class = .ON,
                    else => {},
                }
                i += 1;
                continue;
            }
            const start = i;
            while (i < s.items.len and s.at(i).class == .ET) i += 1;
            const joins = (start > 0 and s.at(start - 1).class == .EN) or (i < s.items.len and s.at(i).class == .EN);
            for (start..i) |n| s.at(n).class = if (joins) .EN else .ON;
        }
    }

    const Pair = struct { open: u32, close: u32 };

    fn pairs(s: Sequence, arena: Allocator) Allocator.Error![]Pair {
        var out: std.ArrayList(Pair) = .empty;
        var stack: [max_open_brackets]struct { code: u32, at: u32 } = undefined;
        var depth: usize = 0;
        for (0..s.items.len) |i| {
            const c = s.at(i);
            if (c.class != .ON or c.code == 0) continue;
            const b = unicode.bracket(c.code) orelse continue;
            if (b.opens) {
                if (depth == stack.len) return &.{};
                stack[depth] = .{ .code = canonical(b.pair), .at = @intCast(i) };
                depth += 1;
                continue;
            }
            var n = depth;
            while (n > 0) {
                n -= 1;
                if (stack[n].code != canonical(c.code)) continue;
                try out.append(arena, .{ .open = stack[n].at, .close = @intCast(i) });
                depth = n;
                break;
            }
        }
        std.mem.sortUnstable(Pair, out.items, {}, struct {
            fn less(_: void, a: Pair, b: Pair) bool {
                return a.open < b.open;
            }
        }.less);
        return out.items;
    }

    fn brackets(s: Sequence, arena: Allocator) Allocator.Error!void {
        const found = try s.pairs(arena);
        if (found.len == 0) return;
        const embedding = directionOf(s.level);
        const opposite: Class = if (embedding == .L) .R else .L;
        const counts = try arena.alloc([2]u32, s.items.len + 1);
        counts[0] = .{ 0, 0 };
        for (counts[0..s.items.len], counts[1..], 0..) |before, *count, i| {
            count.* = before;
            if (strongOf(s.at(i).class)) |d| count[@intFromBool(d == .R)] += 1;
        }
        var context = s.sos;
        var scanned: usize = 0;
        for (found) |pair| {
            while (scanned < pair.open) : (scanned += 1) context = strongOf(s.at(scanned).class) orelse context;
            const from = counts[pair.open + 1];
            const to = counts[pair.close];
            const has_embedding = from[s.level & 1] < to[s.level & 1];
            const has_opposite = from[1 - (s.level & 1)] < to[1 - (s.level & 1)];
            if (!has_embedding and !has_opposite) continue;
            const class = if (!has_embedding and context == opposite) opposite else embedding;
            s.setBracket(pair.open, class);
            s.setBracket(pair.close, class);
        }
    }

    fn setBracket(s: Sequence, i: u32, class: Class) void {
        s.at(i).class = class;
        for (i + 1..s.items.len) |n| {
            if (s.at(n).original != .NSM) break;
            s.at(n).class = class;
        }
    }

    fn neutrals(s: Sequence) void {
        var i: usize = 0;
        while (i < s.items.len) {
            if (!s.at(i).isNeutral()) {
                i += 1;
                continue;
            }
            const start = i;
            while (i < s.items.len and s.at(i).isNeutral()) i += 1;
            const left = if (start == 0) s.sos else strongOf(s.at(start - 1).class).?;
            const right = if (i == s.items.len) s.eos else strongOf(s.at(i).class).?;
            const class = if (left == right) left else directionOf(s.level);
            for (start..i) |n| s.at(n).class = class;
        }
    }

    fn implicit(s: Sequence) void {
        for (0..s.items.len) |i| {
            const c = s.at(i);
            c.level += if (s.level & 1 == 0) @as(u8, switch (c.class) {
                .R => 1,
                .AN, .EN => 2,
                else => 0,
            }) else @intFromBool(c.class != .R);
        }
    }
};

fn canonical(code: u32) u32 {
    return switch (code) {
        0x2329 => 0x3008,
        0x232A => 0x3009,
        else => code,
    };
}

fn strongOf(class: Class) ?Class {
    return switch (class) {
        .L => .L,
        .R, .EN, .AN => .R,
        else => null,
    };
}

fn resetSeparators(chars: []Char, base: u8) void {
    var level = base;
    for (chars) |*c| {
        if (c.isRemoved()) c.level = level else level = c.level;
    }
    var is_trailing = true;
    var i = chars.len;
    while (i > 0) {
        i -= 1;
        const c = &chars[i];
        switch (c.original) {
            .S, .B => is_trailing = true,
            .WS, .LRI, .RLI, .FSI, .PDI => {},
            else => if (!c.isRemoved()) {
                is_trailing = false;
            },
        }
        if (is_trailing) c.level = base;
    }
}

pub fn reorder(levels: []const u8, order: []u32) void {
    var highest: u8 = 0;
    var lowest_odd: u8 = 255;
    for (levels, order, 0..) |level, *o, i| {
        o.* = @intCast(i);
        highest = @max(highest, level);
        if (level & 1 == 1) lowest_odd = @min(lowest_odd, level);
    }
    while (highest >= lowest_odd) : (highest -= 1) {
        var i: usize = 0;
        while (i < order.len) {
            if (levels[order[i]] < highest) {
                i += 1;
                continue;
            }
            const start = i;
            while (i < order.len and levels[order[i]] >= highest) i += 1;
            std.mem.reverse(u32, order[start..i]);
        }
    }
}

fn expectLevels(codes: []const u21, wanted: ?u1, levels: []const u8, order: []const u32) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const chars = try a.alloc(Char, codes.len);
    for (chars, codes) |*c, code| c.* = .of(code);
    _ = try resolve(a, chars, wanted);
    const found = try a.alloc(u8, codes.len);
    for (found, chars) |*level, c| level.* = c.level;
    try std.testing.expectEqualSlices(u8, levels, found);
    const places = try a.alloc(u32, codes.len);
    reorder(found, places);
    try std.testing.expectEqualSlices(u32, order, places);
}

test "levels and visual order" {
    try expectLevels(&.{ 'a', ' ', 0x5D0, ' ', '1', '.' }, null, &.{ 0, 0, 1, 1, 2, 0 }, &.{ 0, 1, 4, 3, 2, 5 });
    try expectLevels(&.{ 0x5D0, '(', 'b', ')', 0x5D1 }, null, &.{ 1, 1, 2, 1, 1 }, &.{ 4, 3, 2, 1, 0 });
    try expectLevels(&.{ 'a', '(', 0x5D0, ')', 'b' }, 0, &.{ 0, 0, 1, 0, 0 }, &.{ 0, 1, 2, 3, 4 });
    try expectLevels(&.{ 0x627, '1', '2', ' ', 'x' }, 1, &.{ 1, 2, 2, 1, 2 }, &.{ 4, 3, 1, 2, 0 });
    try expectLevels(&.{ 'a', 0x2067, 'b', '!', 0x2069, 'c' }, 0, &.{ 0, 0, 2, 1, 0, 0 }, &.{ 0, 1, 3, 2, 4, 5 });
    try expectLevels(&.{ 0x202E, 'a', 'b', 0x202C, 'c', ' ' }, 0, &.{ 0, 1, 1, 1, 0, 0 }, &.{ 0, 3, 2, 1, 4, 5 });
}
