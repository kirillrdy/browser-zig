//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const Table = @import("../TrueType.zig").Table;
const unicode = @import("unicode.zig");
const Buffer = @import("Buffer.zig");
const Plan = @import("Plan.zig");
const Tables = @import("Tables.zig");
const Applier = @import("Applier.zig");
const Shaper = @import("Shaper.zig");
const tagOf = unicode.tagOf;
const Info = Buffer.Info;
const Error = Buffer.Error;
const Run = Shaper.Run;

const forms = @embedFile("arabic_forms.bin");

const Action = enum(u8) { isol, fina, fin2, fin3, medi, med2, init, none, fixed, repeating };

pub const tags = [_]u32{ tagOf("isol"), tagOf("fina"), tagOf("fin2"), tagOf("fin3"), tagOf("medi"), tagOf("med2"), tagOf("init") };

pub fn isSyriac(tag: u32) bool {
    return tag & 0xFF == '2' or tag & 0xFF == '3';
}

const Edge = struct { Action, Action, u8 };

const machine = [7][6]Edge{
    .{ .{ .none, .none, 0 }, .{ .none, .isol, 2 }, .{ .none, .isol, 1 }, .{ .none, .isol, 2 }, .{ .none, .isol, 1 }, .{ .none, .isol, 6 } },
    .{ .{ .none, .none, 0 }, .{ .none, .isol, 2 }, .{ .none, .isol, 1 }, .{ .none, .isol, 2 }, .{ .none, .fin2, 5 }, .{ .none, .isol, 6 } },
    .{ .{ .none, .none, 0 }, .{ .none, .isol, 2 }, .{ .init, .fina, 1 }, .{ .init, .fina, 3 }, .{ .init, .fina, 4 }, .{ .init, .fina, 6 } },
    .{ .{ .none, .none, 0 }, .{ .none, .isol, 2 }, .{ .medi, .fina, 1 }, .{ .medi, .fina, 3 }, .{ .medi, .fina, 4 }, .{ .medi, .fina, 6 } },
    .{ .{ .none, .none, 0 }, .{ .none, .isol, 2 }, .{ .med2, .isol, 1 }, .{ .med2, .isol, 2 }, .{ .med2, .fin2, 5 }, .{ .med2, .isol, 6 } },
    .{ .{ .none, .none, 0 }, .{ .none, .isol, 2 }, .{ .isol, .isol, 1 }, .{ .isol, .isol, 2 }, .{ .isol, .fin2, 5 }, .{ .isol, .isol, 6 } },
    .{ .{ .none, .none, 0 }, .{ .none, .isol, 2 }, .{ .none, .isol, 1 }, .{ .none, .isol, 2 }, .{ .none, .fin3, 5 }, .{ .none, .isol, 6 } },
};

pub fn collect(b: *Plan.Builder) Error!void {
    const manual: Plan.Flags = .{ .manual_joiner = true };
    try b.enable(comptime tagOf("stch"), .{});
    try b.pause(.stretch);
    try b.enable(comptime tagOf("ccmp"), manual);
    try b.enable(comptime tagOf("locl"), manual);
    try b.pause(.none);
    for (tags) |tag| {
        try b.masked(tag, .{ .manual_joiner = true, .fallback = b.script == .arab and !isSyriac(tag) });
        try b.pause(.none);
    }
    try b.enable(comptime tagOf("rlig"), .{ .manual_joiner = true, .fallback = true });
    if (b.script == .arab) try b.pause(.arabic);
    try b.enable(comptime tagOf("calt"), manual);
    if (!b.hasFeature(comptime tagOf("rclt"))) try b.pause(.none);
    inline for (.{ "liga", "clig", "mset" }) |name| try b.enable(comptime tagOf(name), manual);
}

pub fn joins(script: unicode.Script) bool {
    return switch (script) {
        .adlm, .arab, .chrs, .rohg, .mand, .mani, .mong, .nkoo, .ougr, .phag, .phlp, .sogd, .syrc => true,
        else => false,
    };
}

fn join(b: *Buffer) void {
    const info = b.info.items;
    var state: usize = 0;
    var i = b.before.len;
    while (i > 0) {
        i -= 1;
        const kind = unicode.joining(b.before[i]);
        if (kind == .transparent) continue;
        state = machine[state][@backingInt(kind)][2];
        break;
    }
    var last: ?*Info = null;
    for (info) |*this| {
        const kind = unicode.joining(this.code);
        this.place = @backingInt(Action.none);
        if (kind == .transparent) continue;
        const edge = machine[state][@backingInt(kind)];
        if (last) |l| if (edge[0] != .none) {
            l.place = @backingInt(edge[0]);
        };
        this.place = @backingInt(edge[1]);
        last = this;
        state = edge[2];
    }
    for (b.after) |cp| {
        const kind = unicode.joining(cp);
        if (kind == .transparent) continue;
        const edge = machine[state][@backingInt(kind)];
        if (last) |l| if (edge[0] != .none) {
            l.place = @backingInt(edge[0]);
        };
        break;
    }
}

pub fn setMasks(b: *Buffer, masks: *const [16]u32) void {
    join(b);
    const info = b.info.items;
    if (b.script == .mong) for (1..info.len) |i| switch (info[i].code) {
        0x180B...0x180D, 0x180F => info[i].place = info[i - 1].place,
        else => {},
    };
    for (info) |*i| i.mask |= masks[i.place];
}

pub fn recordStretch(r: *Run) void {
    if (r.plan.maskOf("stch") == 0) return;
    for (r.b.info.items) |*i| if (i.props & Buffer.multiplied != 0) {
        i.place = @backingInt(if (i.ligComponent() % 2 == 1) Action.repeating else Action.fixed);
        r.b.seen.stretched = true;
    };
}

fn isTile(i: *const Info) bool {
    return i.place == @backingInt(Action.fixed) or i.place == @backingInt(Action.repeating);
}

fn isWord(i: *const Info) bool {
    if (i.isIgnorable()) return true;
    return switch (i.character.category) {
        .Cn, .Co, .Lm, .Lo, .Mc, .Me, .Mn, .Nd, .Nl, .No, .Sc, .Sk, .Sm, .So => true,
        else => false,
    };
}

const Tiles = struct {
    start: usize,
    end: usize,
    copies: i64 = 0,
    overlap: i32 = 0,
    remaining: i32 = 0,

    fn measure(r: *Run, end: usize) Tiles {
        const info = r.b.info.items;
        var t: Tiles = .{ .start = end, .end = end };
        var widths: [2]i64 = @splat(0);
        var counts: [2]i64 = @splat(0);
        while (t.start > 0 and isTile(&info[t.start - 1])) {
            t.start -= 1;
            const kind = @intFromBool(info[t.start].place == @backingInt(Action.repeating));
            widths[kind] += r.font.advance(info[t.start].code);
            counts[kind] += 1;
        }
        var total: i64 = 0;
        var i = t.start;
        while (i > 0 and !isTile(&info[i - 1]) and isWord(&info[i - 1])) {
            i -= 1;
            total += r.b.positions.items[i].advance;
        }
        var remaining = total - widths[0];
        const wide = widths[1];
        if (remaining > wide and wide > 0) t.copies = @divTrunc(remaining, wide) - 1;
        if (remaining - wide * (t.copies + 1) > 0 and counts[1] > 0) {
            t.copies += 1;
            const excess = (t.copies + 1) * wide - remaining;
            if (excess > 0) {
                t.overlap = Shaper.narrowed(@divTrunc(excess, t.copies * counts[1]));
                remaining = 0;
            }
        }
        const most = if (counts[1] > 0 and counts[0] + counts[1] < 256) @divTrunc(256 - counts[0] - counts[1], counts[1]) else 0;
        t.copies = @min(t.copies, most);
        t.remaining = Shaper.narrowed(remaining);
        return t;
    }
};

pub fn stretch(r: *Run) Error!void {
    const b = r.b;
    if (!b.seen.stretched) return;
    if (!b.right_to_left) b.reverse();
    var positions: std.ArrayList(Buffer.Position) = .empty;
    defer positions.deinit(b.gpa);
    b.out.clearRetainingCapacity();
    var i = b.len();
    while (i > 0) {
        if (!isTile(&b.info.items[i - 1])) {
            i -= 1;
            try b.out.append(b.gpa, b.info.items[i]);
            try positions.append(b.gpa, b.positions.items[i]);
            continue;
        }
        const t: Tiles = .measure(r, i);
        var x = @divTrunc(t.remaining, 2);
        var k = t.end;
        while (k > t.start) {
            k -= 1;
            const info = b.info.items[k];
            const width = r.font.advance(info.code);
            const repeats: usize = if (info.place == @backingInt(Action.repeating)) @intCast(1 + t.copies) else 1;
            for (0..repeats) |n| {
                const step = width -| if (n > 0) t.overlap else 0;
                if (b.right_to_left) x -|= step;
                try b.out.append(b.gpa, info);
                try positions.append(b.gpa, .{ .x = x, .y = b.positions.items[k].y });
                if (!b.right_to_left) x +|= step;
            }
        }
        i = t.start;
    }
    std.mem.swap(std.ArrayList(Info), &b.info, &b.out);
    std.mem.swap(std.ArrayList(Buffer.Position), &b.positions, &positions);
    std.mem.reverse(Info, b.info.items);
    std.mem.reverse(Buffer.Position, b.positions.items);
    if (!b.right_to_left) b.reverse();
}

fn isModifier(cp: u32) bool {
    return switch (cp) {
        0x654, 0x655, 0x658, 0x6DC, 0x6E3, 0x6E7, 0x6E8, 0x8CA, 0x8CB, 0x8CD...0x8CF, 0x8D3, 0x8F3 => true,
        else => false,
    };
}

pub fn reorderMarks(b: *Buffer, from: usize, end: usize) void {
    const info = b.info.items;
    var start = from;
    var i = from;
    for ([2]u8{ 220, 230 }) |class| {
        while (i < end and info[i].combining() < class) i += 1;
        if (i == end) break;
        if (info[i].combining() > class) continue;
        var j = i;
        while (j < end and info[j].combining() == class and isModifier(info[j].code)) j += 1;
        if (i == j) continue;
        b.mergeClusters(start, j);
        std.mem.rotate(Info, info[start..j], i - start);
        for (info[start..][0 .. j - i]) |*moved| moved.setCombining(if (class == 220) 25 else 26);
        start += j - i;
        i = j;
    }
}

const pairs = [_][3]u16{ .{ 0xFE91, 0xFEE2, 0xFC08 }, .{ 0xFE91, 0xFEE4, 0xFC9F }, .{ 0xFE91, 0xFEA0, 0xFC9C }, .{ 0xFE91, 0xFEA4, 0xFC9D }, .{ 0xFE91, 0xFEA8, 0xFC9E }, .{ 0xFE92, 0xFEAE, 0xFC6A }, .{ 0xFE92, 0xFEE6, 0xFC6D }, .{ 0xFE92, 0xFEF2, 0xFC6F }, .{ 0xFE97, 0xFEE2, 0xFC0E }, .{ 0xFE97, 0xFEE4, 0xFCA4 }, .{ 0xFE97, 0xFEA0, 0xFCA1 }, .{ 0xFE97, 0xFEA4, 0xFCA2 }, .{ 0xFE97, 0xFEA8, 0xFCA3 }, .{ 0xFE98, 0xFEAE, 0xFC70 }, .{ 0xFE98, 0xFEE6, 0xFC73 }, .{ 0xFE98, 0xFEF2, 0xFC75 }, .{ 0xFE9B, 0xFEE2, 0xFC12 }, .{ 0xFE9F, 0xFEE4, 0xFCA8 }, .{ 0xFEA3, 0xFEE4, 0xFCAA }, .{ 0xFEA7, 0xFEE4, 0xFCAC }, .{ 0xFEB3, 0xFEE4, 0xFCB0 }, .{ 0xFEB7, 0xFEE4, 0xFD30 }, .{ 0xFED3, 0xFEF2, 0xFC32 }, .{ 0xFEDF, 0xFE9E, 0xFC3F }, .{ 0xFEDF, 0xFEA0, 0xFCC9 }, .{ 0xFEDF, 0xFEA2, 0xFC40 }, .{ 0xFEDF, 0xFEA4, 0xFCCA }, .{ 0xFEDF, 0xFEA6, 0xFC41 }, .{ 0xFEDF, 0xFEA8, 0xFCCB }, .{ 0xFEDF, 0xFEE2, 0xFC42 }, .{ 0xFEDF, 0xFEE4, 0xFCCC }, .{ 0xFEDF, 0xFEF0, 0xFC43 }, .{ 0xFEDF, 0xFEF2, 0xFC44 }, .{ 0xFEDF, 0xFEEC, 0xFCCD }, .{ 0xFEDF, 0xFE82, 0xFEF5 }, .{ 0xFEDF, 0xFE84, 0xFEF7 }, .{ 0xFEDF, 0xFE88, 0xFEF9 }, .{ 0xFEDF, 0xFE8E, 0xFEFB }, .{ 0xFEE0, 0xFEF0, 0xFC86 }, .{ 0xFEE0, 0xFE82, 0xFEF6 }, .{ 0xFEE0, 0xFE84, 0xFEF8 }, .{ 0xFEE0, 0xFE88, 0xFEFA }, .{ 0xFEE0, 0xFE8E, 0xFEFC }, .{ 0xFEE3, 0xFEA0, 0xFCCE }, .{ 0xFEE3, 0xFEA4, 0xFCCF }, .{ 0xFEE3, 0xFEA8, 0xFCD0 }, .{ 0xFEE3, 0xFEE4, 0xFCD1 }, .{ 0xFEE7, 0xFEE2, 0xFC4E }, .{ 0xFEE7, 0xFEE4, 0xFCD5 }, .{ 0xFEE7, 0xFEA0, 0xFCD2 }, .{ 0xFEE7, 0xFEA4, 0xFCD3 }, .{ 0xFEE8, 0xFEF2, 0xFC8F }, .{ 0xFEF3, 0xFEA0, 0xFCDA }, .{ 0xFEF3, 0xFEA4, 0xFCDB }, .{ 0xFEF3, 0xFEA8, 0xFCDC }, .{ 0xFEF3, 0xFEE4, 0xFCDD }, .{ 0xFEF4, 0xFEAE, 0xFC91 }, .{ 0xFEF4, 0xFEE6, 0xFC94 } };

const mark_pairs = [_][3]u16{ .{ 0x0651, 0x064C, 0xFC5E }, .{ 0x0651, 0x064E, 0xFC60 }, .{ 0x0651, 0x064F, 0xFC61 }, .{ 0x0651, 0x0650, 0xFC62 }, .{ 0x0651, 0x064B, 0xF2EE } };

const triples = [_][4]u16{ .{ 0xFEDF, 0xFEE4, 0xFEA4, 0xFD88 }, .{ 0xFEDF, 0xFEE0, 0xFEEA, 0xF201 }, .{ 0xFEDF, 0xFEE4, 0xFEA0, 0xF211 } };

fn formOf(cp: u32, feature: usize) u32 {
    const first = std.mem.readInt(u16, forms[0..2], .little);
    const count = std.mem.readInt(u16, forms[2..4], .little);
    if (cp < first or cp >= first + count) return 0;
    return std.mem.readInt(u16, forms[4 + ((cp - first) * 4 + feature) * 2 ..][0..2], .little);
}

pub fn shapeFallback(r: *Run) Error!void {
    if (!r.plan.own.needs_fallback) return;
    const order = [4]Action{ .init, .medi, .fina, .isol };
    for (order, 0..) |action, feature| {
        const mask = r.plan.own.masks[@backingInt(action)];
        for (r.b.info.items) |*i| {
            if (i.mask & mask == 0 or i.props & Buffer.mark != 0) continue;
            const form = formOf(i.glyph, feature);
            if (form == 0) continue;
            const glyph = r.font.glyph(form) orelse continue;
            i.code = glyph;
            i.props |= Buffer.substituted;
        }
    }
    const mask = r.plan.maskOf("rlig");
    if (mask == 0) return;
    r.applier.refresh();
    try ligate(r, mask, 3, &triples, Tables.ignore_marks);
    try ligate(r, mask, 2, &pairs, Tables.ignore_marks);
    try ligate(r, mask, 2, &mark_pairs, 0);
}

fn ligate(r: *Run, mask: u32, comptime count: usize, comptime list: []const [count + 1]u16, flags: u32) Error!void {
    var glyphs: [list.len][(count + 1) * 2]u8 = undefined;
    var found: usize = 0;
    for (list) |l| {
        const usable = for (l) |cp| {
            if (r.font.glyph(cp) == null) break false;
        } else true;
        if (!usable) continue;
        for (l, 0..) |cp, i| std.mem.writeInt(u16, glyphs[found][i * 2 ..][0..2], @intCast(r.font.glyph(cp).?), .big);
        found += 1;
    }
    if (found == 0) return;
    const b = r.b;
    r.applier.begin(mask, flags);
    b.clearOutput();
    while (b.at < b.len()) {
        const done = for (glyphs[0..found]) |*g| {
            const t: Table = .{ .bytes = g };
            if (t.u16At(0) == b.cur().code and try r.applier.ligateSimply(count, t.from(2), t.u16At(count * 2))) break true;
        } else false;
        if (!done) try b.next();
    }
    try b.sync();
}
