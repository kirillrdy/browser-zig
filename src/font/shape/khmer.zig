//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const unicode = @import("unicode.zig");
const Buffer = @import("Buffer.zig");
const Plan = @import("Plan.zig");
const Shaper = @import("Shaper.zig");
const syllables = @import("syllables.zig");
const category = @import("indic.zig").category;
const Info = Buffer.Info;
const Run = Shaper.Run;
const Error = Buffer.Error;
const tagOf = unicode.tagOf;

pub const tags = [_]u32{ tagOf("pref"), tagOf("blwf"), tagOf("abvf"), tagOf("pstf"), tagOf("cfar") };
const pref = 0;
const cfar = 4;

const left_vowel = 22;
const broken = 1;

pub fn collect(b: *Plan.Builder) Error!void {
    try b.pause(.khmer_syllables);
    try b.pause(.khmer_reorder);
    try b.enable(comptime tagOf("locl"), .{ .per_syllable = true });
    try b.enable(comptime tagOf("ccmp"), .{ .per_syllable = true });
    for (tags) |tag| try b.masked(tag, .{ .manual_non_joiner = true, .manual_joiner = true, .per_syllable = true });
    try b.pause(.clear_syllables);
    inline for (.{ "pres", "abvs", "blws", "psts" }) |name| try b.enable(comptime tagOf(name), .{ .manual_non_joiner = true, .manual_joiner = true });
}

pub fn findSyllables(b: *Buffer) void {
    syllables.find(b, .khmer, broken);
}

pub fn reorder(r: *Run) Error!bool {
    const inserted = try syllables.insertCircles(r, broken, category.circle, null, null);
    const b = r.b;
    var it: Buffer.Syllables = .{ .buffer = b };
    while (it.next()) |syllable| {
        const start, const end = syllable;
        if (b.info.items[start].syllable & 15 <= broken) reorderSyllable(r, start, end);
    }
    return inserted;
}

fn reorderSyllable(r: *Run, start: usize, end: usize) void {
    const b = r.b;
    const info = b.info.items;
    const masks = &r.plan.own.masks;
    for (info[start + 1 .. end]) |*i| i.mask |= masks[1] | masks[2] | masks[3];
    var coengs: usize = 0;
    for (start + 1..end) |i| {
        if (info[i].category == category.halant and coengs <= 2 and i + 1 < end) {
            coengs += 1;
            if (info[i + 1].category != category.ra) continue;
            info[i].mask |= masks[pref];
            info[i + 1].mask |= masks[pref];
            b.mergeClusters(start, i + 2);
            std.mem.rotate(Info, info[start .. i + 2], i - start);
            for (info[i + 2 .. end]) |*j| j.mask |= masks[cfar];
            coengs = 2;
        } else if (info[i].category == left_vowel) {
            b.mergeClusters(start, i + 1);
            std.mem.rotate(Info, info[start .. i + 1], i - start);
        }
    }
}
