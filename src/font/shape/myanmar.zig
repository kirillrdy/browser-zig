//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const unicode = @import("unicode.zig");
const Buffer = @import("Buffer.zig");
const Plan = @import("Plan.zig");
const Shaper = @import("Shaper.zig");
const syllables = @import("syllables.zig");
const indic = @import("indic.zig");
const category = indic.category;
const place = indic.place;
const Info = Buffer.Info;
const Run = Shaper.Run;
const Error = Buffer.Error;
const tagOf = unicode.tagOf;

const anusvara = 9;
const vowel_below = 21;
const vowel_left = 22;
const asat = 32;
const medial_ra = 36;
const selector = 40;
const broken = 1;

pub fn collect(b: *Plan.Builder) Error!void {
    try b.pause(.myanmar_syllables);
    try b.enable(comptime tagOf("locl"), .{ .per_syllable = true });
    try b.enable(comptime tagOf("ccmp"), .{ .per_syllable = true });
    try b.pause(.myanmar_reorder);
    inline for (.{ "rphf", "pref", "blwf", "pstf" }) |name| {
        try b.enable(comptime tagOf(name), .{ .manual_joiner = true, .per_syllable = true });
        try b.pause(.none);
    }
    try b.pause(.clear_syllables);
    inline for (.{ "pres", "abvs", "blws", "psts" }) |name| try b.enable(comptime tagOf(name), .{ .manual_joiner = true });
}

pub fn findSyllables(b: *Buffer) void {
    syllables.find(b, .myanmar, broken);
}

pub fn reorder(r: *Run) Error!bool {
    const inserted = try syllables.insertCircles(r, broken, category.circle, null, null);
    const b = r.b;
    var it: Buffer.Syllables = .{ .buffer = b };
    while (it.next()) |syllable| {
        const start, const end = syllable;
        if (b.info.items[start].syllable & 15 <= broken) reorderSyllable(b, start, end);
    }
    return inserted;
}

fn isConsonant(i: *const Info) bool {
    if (i.props & Buffer.ligated != 0) return false;
    return switch (i.category) {
        category.consonant, category.stacker, category.ra, category.vowel, category.placeholder, category.circle => true,
        else => false,
    };
}

fn isLeftVowel(i: *const Info) bool {
    return i.category == vowel_left;
}

fn before(a: *const Info, b: *const Info) bool {
    return a.place < b.place;
}

fn reorderSyllable(b: *Buffer, start: usize, end: usize) void {
    const info = b.info.items;
    const has_reph = start + 3 <= end and info[start].category == category.ra and info[start + 1].category == asat and info[start + 2].category == category.halant;
    const limit = if (has_reph) start + 3 else start;
    const base = for (limit..end) |i| {
        if (isConsonant(&info[i])) break i;
    } else start;
    for (info[start..limit]) |*i| i.place = place.after_main;
    var at = limit;
    while (at < base) : (at += 1) info[at].place = place.pre_consonant;
    if (at < end) {
        info[at].place = place.base;
        at += 1;
    }
    placeRest(info, at, end);
    b.sort(start, end, before);
    var first: ?usize = null;
    var last: usize = 0;
    for (start..end) |i| if (info[i].place == place.pre_matra) {
        if (first == null) first = i;
        last = i;
    };
    if (first) |f| if (f < last) indic.flipMatras(info, f, last, isLeftVowel);
}

fn placeRest(info: []Info, start: usize, end: usize) void {
    var now: u8 = place.after_main;
    for (start..end) |i| {
        const c = info[i].category;
        info[i].place = switch (c) {
            medial_ra => place.pre_consonant,
            vowel_left => place.pre_matra,
            selector => info[i - 1].place,
            else => other: {
                if (now == place.after_main and c == vowel_below) now = place.below else if (now == place.below) {
                    if (c == anusvara) break :other place.before_sub;
                    if (c != vowel_below) now = place.after_sub;
                }
                break :other now;
            },
        };
    }
}
