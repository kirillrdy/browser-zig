//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const unicode = @import("unicode.zig");
const Buffer = @import("Buffer.zig");
const Plan = @import("Plan.zig");
const Shaper = @import("Shaper.zig");
const syllables = @import("syllables.zig");
const arabic = @import("arabic.zig");
const Info = Buffer.Info;
const Run = Shaper.Run;
const Error = Buffer.Error;
const tagOf = unicode.tagOf;

pub const tags = arabic.tags ++ [_]u32{ 0, tagOf("rphf") };
const rphf = 8;
const isolated = 0;
const final = 1;
const medial = 4;
const initial = 6;

const repha = 18;
const vowel_left = 22;
const modifier_left = 23;
const halant = 12;
const stacker = 44;
const halant_or_modifier = 53;

const hieroglyph = 6;
const broken = 7;
const other = 8;

pub fn collect(b: *Plan.Builder) Error!void {
    const local: Plan.Flags = .{ .manual_joiner = true, .per_syllable = true };
    try b.pause(.universal_syllables);
    inline for (.{ "locl", "ccmp", "nukt" }) |name| try b.enable(comptime tagOf(name), .{ .per_syllable = true });
    try b.enable(comptime tagOf("akhn"), local);
    try b.pause(.universal_clear);
    try b.masked(comptime tagOf("rphf"), local);
    try b.pause(.universal_repha);
    try b.enable(comptime tagOf("pref"), local);
    try b.pause(.universal_prebase);
    inline for (.{ "rkrf", "abvf", "blwf", "half", "pstf", "vatu", "cjct" }) |name| try b.enable(comptime tagOf(name), local);
    try b.pause(.universal_reorder);
    try b.pause(.clear_syllables);
    inline for (.{ "isol", "init", "medi", "fina" }) |name| try b.masked(comptime tagOf(name), .{});
    try b.pause(.none);
    inline for (.{ "abvs", "blws", "haln", "pres", "psts" }) |name| try b.enable(comptime tagOf(name), .{ .manual_joiner = true });
}

pub fn setMasks(r: *Run) void {
    if (arabic.joins(r.plan.script)) {
        var masks = r.plan.own.masks;
        masks[7] = 0;
        arabic.setMasks(r.b, &masks);
    }
    for (r.b.info.items) |*i| i.category = unicode.universal(i.code);
}

pub fn findSyllables(r: *Run) void {
    const b = r.b;
    syllables.find(b, .universal, broken);
    const mask = r.plan.own.masks[rphf];
    const info = b.info.items;
    var it: Buffer.Syllables = .{ .buffer = b };
    if (mask != 0) while (it.next()) |syllable| {
        const start, const end = syllable;
        const limit = if (info[start].category == repha) 1 else @min(3, end - start);
        for (info[start..][0..limit]) |*i| i.mask |= mask;
    };
    if (!arabic.joins(r.plan.script)) setForms(r);
}

fn setForms(r: *Run) void {
    const b = r.b;
    const masks = &r.plan.own.masks;
    const all = masks[isolated] | masks[initial] | masks[medial] | masks[final];
    if (all == 0) return;
    const info = b.info.items;
    var it: Buffer.Syllables = .{ .buffer = b };
    var last_start: usize = 0;
    var last: ?usize = null;
    while (it.next()) |syllable| {
        const start, const end = syllable;
        const kind = info[start].syllable & 15;
        if (kind == hieroglyph or kind >= other) {
            last = null;
        } else {
            const joined = last != null;
            if (last) |form| for (info[last_start..start]) |*i| {
                i.mask = i.mask & ~all | masks[if (form == final) medial else initial];
            };
            last = if (joined) final else isolated;
            for (info[start..end]) |*i| i.mask = i.mask & ~all | masks[last.?];
        }
        last_start = start;
    }
}

pub fn clearSubstituted(b: *Buffer) void {
    for (b.info.items) |*i| i.props &= ~@as(u16, Buffer.substituted);
}

pub fn recordRepha(r: *Run) void {
    const mask = r.plan.own.masks[rphf];
    if (mask != 0) recordFirst(r.b, mask, repha);
}

pub fn recordPrebase(r: *Run) void {
    recordFirst(r.b, null, vowel_left);
}

fn recordFirst(b: *Buffer, mask: ?u32, category: u8) void {
    var it: Buffer.Syllables = .{ .buffer = b };
    while (it.next()) |syllable| {
        const start, const end = syllable;
        for (b.info.items[start..end]) |*i| {
            if (mask) |m| if (i.mask & m == 0) break;
            if (i.props & Buffer.substituted == 0) continue;
            i.category = category;
            break;
        }
    }
}

pub fn reorder(r: *Run) Error!bool {
    const inserted = try syllables.insertCircles(r, broken, syllables.universal.base, repha, null);
    const b = r.b;
    var it: Buffer.Syllables = .{ .buffer = b };
    while (it.next()) |syllable| {
        const start, const end = syllable;
        switch (b.info.items[start].syllable & 15) {
            0, 1, 2, 5, broken => reorderSyllable(b, start, end),
            else => {},
        }
    }
    return inserted;
}

fn isHalant(i: *const Info) bool {
    return (i.category == halant or i.category == halant_or_modifier or i.category == stacker) and i.props & Buffer.ligated == 0;
}

fn isAfterBase(i: *const Info) bool {
    return switch (i.category) {
        24...30, 33...35, 22, 23, 37...39, 45...47 => true,
        else => isHalant(i),
    };
}

fn reorderSyllable(b: *Buffer, start: usize, end: usize) void {
    const info = b.info.items;
    if (info[start].category == repha and end - start > 1) for (start + 1..end) |i| {
        const stops = isAfterBase(&info[i]);
        if (!stops and i != end - 1) continue;
        const to = if (stops) i - 1 else i;
        b.mergeClusters(start, to + 1);
        std.mem.rotate(Info, info[start .. to + 1], 1);
        break;
    };
    var j = start;
    for (start..end) |i| {
        if (isHalant(&info[i])) {
            j = i + 1;
        } else if ((info[i].category == vowel_left or info[i].category == modifier_left) and info[i].ligComponent() == 0 and j < i) {
            b.mergeClusters(j, i + 1);
            std.mem.rotate(Info, info[j .. i + 1], i - j);
        }
    }
}
