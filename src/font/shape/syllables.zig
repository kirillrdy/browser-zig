//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
//! syllables.bin holds one automaton per script, made from the grammars in hb-ot-shaper-*-machine.rl.
const std = @import("std");
const Buffer = @import("Buffer.zig");
const Shaper = @import("Shaper.zig");
const Run = Shaper.Run;
const Error = Buffer.Error;

const data = @embedFile("syllables.bin");

pub const Machine = enum { indic, khmer, myanmar, universal };

const dead = 255;

const Automaton = struct {
    states: usize,
    classes: usize,
    table: []const u8,

    fn of(comptime m: Machine) Automaton {
        comptime {
            var at: usize = 0;
            var i: usize = 0;
            while (i < @backingInt(m)) : (i += 1) at += 2 + @as(usize, data[at]) * (1 + @as(usize, data[at + 1]));
            const states: usize = data[at];
            const classes: usize = data[at + 1];
            return .{ .states = states, .classes = classes, .table = data[at + 2 ..][0 .. states * (classes + 1)] };
        }
    }

    fn next(a: *const Automaton, state: usize, class: usize) usize {
        return if (class < a.classes) a.table[a.states + state * a.classes + class] else dead;
    }
};

pub const universal = struct {
    pub const base = 1;
    pub const joiner_block = 6;
    pub const non_joiner = 14;
};

fn isSkipped(info: []const Buffer.Info, i: usize) bool {
    if (info[i].category == universal.joiner_block) return true;
    if (info[i].category != universal.non_joiner) return false;
    for (info[i + 1 ..]) |*after| {
        if (after.category != universal.joiner_block) return after.isMark();
    }
    return false;
}

pub fn find(b: *Buffer, comptime m: Machine, broken: u8) void {
    const automaton = comptime Automaton.of(m);
    const info = b.info.items;
    var serial: u8 = 1;
    var start: usize = 0;
    if (m == .universal) while (start < info.len and isSkipped(info, start)) : (start += 1) {
        info[start].syllable = 0;
    };
    while (start < info.len) {
        var state: usize = 0;
        var end = start;
        var kind: u8 = 0;
        var i = start;
        while (i < info.len) : (i += 1) {
            if (m == .universal and isSkipped(info, i)) continue;
            state = automaton.next(state, info[i].category);
            if (state == dead) break;
            if (automaton.table[state] != 0) {
                kind = automaton.table[state] - 1;
                end = i + 1;
            }
        }
        b.spend(i - start + 1);
        if (end == start) {
            end = @min(info.len, i + 1);
            kind = 15;
        }
        if (m == .universal) while (end < info.len and isSkipped(info, end)) {
            end += 1;
        };
        if (b.failed) end = info.len;
        for (info[start..end]) |*s| s.syllable = serial << 4 | kind;
        if (kind == broken) b.seen.broken = true;
        serial = if (serial == 15) 1 else serial + 1;
        start = end;
    }
}

pub fn insertCircles(r: *Run, broken: u8, circle: u8, repha: ?u8, place: ?u8) Error!bool {
    const b = r.b;
    if (!b.seen.broken) return false;
    const glyph = r.font.glyph(0x25CC) orelse return false;
    b.clearOutput();
    var last: u8 = 0;
    while (b.at < b.len()) {
        const syllable = b.cur().syllable;
        if (syllable == last or syllable & 15 != broken) {
            try b.next();
            continue;
        }
        last = syllable;
        const info: Buffer.Info = .{
            .code = glyph,
            .cluster = b.cur().cluster,
            .mask = b.cur().mask,
            .syllable = syllable,
            .category = circle,
            .place = place orelse 0,
        };
        if (repha) |c| while (b.at < b.len() and b.cur().syllable == last and b.cur().category == c) try b.next();
        try b.output(info);
        if (b.failed) break;
    }
    try b.sync();
    return true;
}

const forbidden = [_]struct { u32, []const u32 }{
    .{ 0xB85, &.{0xBC2} },
    .{ 0x905, &.{ 0x93A, 0x93B, 0x93E, 0x945, 0x946, 0x949, 0x94A, 0x94B, 0x94C, 0x94F, 0x956, 0x957 } },
    .{ 0x906, &.{ 0x93A, 0x945, 0x946, 0x947, 0x948 } },
    .{ 0x909, &.{0x941} },
    .{ 0x90F, &.{ 0x945, 0x946, 0x947 } },
    .{ 0x985, &.{0x9BE} },
    .{ 0x98B, &.{0x9C3} },
    .{ 0x98C, &.{0x9E2} },
    .{ 0xA05, &.{ 0xA3E, 0xA48, 0xA4C } },
    .{ 0xA72, &.{ 0xA3F, 0xA40, 0xA47 } },
    .{ 0xA73, &.{ 0xA41, 0xA42, 0xA4B } },
    .{ 0xA85, &.{ 0xABE, 0xAC5, 0xAC7, 0xAC8, 0xAC9, 0xACB, 0xACC } },
    .{ 0xAC5, &.{0xABE} },
    .{ 0xB05, &.{0xB3E} },
    .{ 0xB0F, &.{0xB57} },
    .{ 0xB13, &.{0xB57} },
    .{ 0xC12, &.{ 0xC4C, 0xC55 } },
    .{ 0xC3F, &.{0xC55} },
    .{ 0xC46, &.{0xC55} },
    .{ 0xC4A, &.{0xC55} },
    .{ 0xC89, &.{0xCBE} },
    .{ 0xC8B, &.{0xCBE} },
    .{ 0xC92, &.{0xCCC} },
    .{ 0xD07, &.{0xD57} },
    .{ 0xD09, &.{0xD57} },
    .{ 0xD0E, &.{0xD46} },
    .{ 0xD12, &.{ 0xD3E, 0xD57 } },
    .{ 0xD85, &.{ 0xDCF, 0xDD0, 0xDD1 } },
    .{ 0xD8B, &.{0xDDF} },
    .{ 0xD8F, &.{0xDDF} },
    .{ 0xD94, &.{0xDDF} },
    .{ 0xD8D, &.{0xDD8} },
    .{ 0xD91, &.{ 0xDCA, 0xDD9, 0xDDA, 0xDDC, 0xDDD, 0xDDE } },
    .{ 0x11005, &.{0x11038} },
    .{ 0x1100B, &.{0x1103E} },
    .{ 0x1100F, &.{0x11042} },
    .{ 0x11200, &.{ 0x1122C, 0x11231, 0x11233 } },
    .{ 0x11206, &.{0x1122C} },
    .{ 0x1122C, &.{ 0x11230, 0x11231 } },
    .{ 0x11240, &.{0x1122E} },
    .{ 0x112B0, &.{ 0x112E0, 0x112E5, 0x112E6, 0x112E7, 0x112E8 } },
    .{ 0x11481, &.{0x114B0} },
    .{ 0x1148B, &.{0x114BA} },
    .{ 0x1148D, &.{0x114BA} },
    .{ 0x114AA, &.{ 0x114B5, 0x114B6 } },
    .{ 0x11600, &.{ 0x11639, 0x1163A } },
    .{ 0x11601, &.{ 0x11639, 0x1163A } },
    .{ 0x11680, &.{ 0x116AD, 0x116B4, 0x116B5 } },
    .{ 0x11686, &.{0x116B2} },
};

fn isForbidden(first: u32, second: u32) bool {
    for (forbidden) |f| if (f[0] == first) return std.mem.indexOfScalar(u32, f[1], second) != null;
    return false;
}

pub fn separateVowels(b: *Buffer) Error!void {
    const needed = for (b.info.items) |i| {
        if (i.code >= 0x905) break true;
    } else false;
    if (!needed) return;
    b.clearOutput();
    while (b.at + 1 < b.len()) {
        const first = b.cur().code;
        const second = b.info.items[b.at + 1].code;
        var matched = isForbidden(first, second);
        if (first == 0x930 and second == 0x94D and b.at + 2 < b.len() and b.info.items[b.at + 2].code == 0x907) {
            try b.next();
            matched = true;
        }
        try b.next();
        if (!matched) continue;
        var circle = b.cur().*;
        circle.code = 0x25CC;
        circle.character.continuation = false;
        try b.output(circle);
        if (b.failed) break;
        try b.next();
    }
    try b.sync();
}
