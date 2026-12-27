//! The text shaping code in this folder is a port of HarfBuzz (harfbuzz.github.io).
//!
//! Copyright (C) 2010-2023 Google, Inc., 2004-2023 Red Hat, Inc., 2012, 2015 Mozilla Foundation,
//! 2005-2023 Behdad Esfahbod, 1998-2005 David Turner and Werner Lemberg, 2018-2021 Khaled Hosny,
//! 2018-2020 Adobe, Inc., 2011 Codethink Limited, 2008-2010 Nokia Corporation and/or its subsidiary(-ies),
//! 2009 Keith Stribley, 2011 Martin Hosken and SIL International, 2007 Chris Wilson
//!
//! Permission is hereby granted, without written agreement and without license or royalty fees, to use,
//! copy, modify, and distribute this software and its documentation for any purpose, provided that the
//! above copyright notice and the following two paragraphs appear in all copies of this software.
//!
//! IN NO EVENT SHALL THE COPYRIGHT HOLDER BE LIABLE TO ANY PARTY FOR DIRECT, INDIRECT, SPECIAL, INCIDENTAL,
//! OR CONSEQUENTIAL DAMAGES ARISING OUT OF THE USE OF THIS SOFTWARE AND ITS DOCUMENTATION, EVEN IF THE
//! COPYRIGHT HOLDER HAS BEEN ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//!
//! THE COPYRIGHT HOLDER SPECIFICALLY DISCLAIMS ANY WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
//! WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE. THE SOFTWARE PROVIDED HEREUNDER IS
//! ON AN "AS IS" BASIS, AND THE COPYRIGHT HOLDER HAS NO OBLIGATION TO PROVIDE MAINTENANCE, SUPPORT, UPDATES,
//! ENHANCEMENTS, OR MODIFICATIONS.

const std = @import("std");
const Allocator = std.mem.Allocator;
const unicode = @import("unicode.zig");

const Buffer = @This();

gpa: Allocator,
info: std.ArrayList(Info) = .empty,
out: std.ArrayList(Info) = .empty,
positions: std.ArrayList(Position) = .empty,
at: usize = 0,
has_output: bool = false,
failed: bool = false,
work: i64 = 0,
largest: usize = 0,
serial: u8 = 0,
random: u32 = 1,
right_to_left: bool = false,
script: unicode.Script = .zyyy,
before: []const u32 = &.{},
after: []const u32 = &.{},
seen: Seen = .{},

pub const Seen = struct {
    ignorables: bool = false,
    continuations: bool = false,
    joiner_blocks: bool = false,
    selectors: bool = false,
    spaces: bool = false,
    fraction: bool = false,
    attachments: bool = false,
    broken: bool = false,
    stretched: bool = false,
};

pub const Error = Allocator.Error;

pub const base = 2;
pub const ligature = 4;
pub const mark = 8;
pub const substituted = 0x10;
pub const ligated = 0x20;
pub const multiplied = 0x40;
pub const preserved = substituted | ligated | multiplied;

pub const Character = packed struct(u16) {
    category: unicode.Category = .Cc,
    ignorable: bool = false,
    hidden: bool = false,
    continuation: bool = false,
    high: u8 = 0,
};

const joiner = 1;
const non_joiner = 2;
const selector = 4;

pub const Info = struct {
    code: u32,
    cluster: u32,
    mask: u32 = 0,
    glyph: u32 = 0,
    character: Character = .{},
    props: u16 = 0,
    lig: u8 = 0,
    syllable: u8 = 0,
    category: u8 = 0,
    place: u8 = 0,

    pub fn describe(i: *Info, seen: *Seen) void {
        const u = i.code;
        var c: Character = .{ .category = unicode.category(u) };
        if (u >= 0x80) {
            if (unicode.isIgnorable(u)) {
                seen.ignorables = true;
                c.ignorable = true;
                switch (u) {
                    0x200C => c.high = non_joiner,
                    0x200D => c.high = joiner,
                    0x180B...0x180D, 0x180F, 0xE0020...0xE007F => c.hidden = true,
                    0x34F => {
                        c.hidden = true;
                        seen.joiner_blocks = true;
                    },
                    else => {},
                }
            }
            if (c.category.isMark()) {
                seen.continuations = true;
                c.continuation = true;
                c.high = unicode.combining(u);
            }
        }
        i.character = c;
    }

    pub fn isMark(i: *const Info) bool {
        return i.character.category.isMark();
    }

    pub fn combining(i: *const Info) u8 {
        return if (i.isMark()) i.character.high else 0;
    }

    pub fn setCombining(i: *Info, class: u8) void {
        if (i.isMark()) i.character.high = class;
    }

    pub fn setCategory(i: *Info, category: unicode.Category) void {
        i.character.category = category;
        i.character.high = 0;
    }

    pub fn isJoiner(i: *const Info) bool {
        return i.character.category == .Cf and i.character.high & joiner != 0;
    }

    pub fn isNonJoiner(i: *const Info) bool {
        return i.character.category == .Cf and i.character.high & non_joiner != 0;
    }

    pub fn isSelector(i: *const Info) bool {
        return i.character.category == .Cf and i.character.high & selector != 0;
    }

    pub fn setSelector(i: *Info, is_selector: bool) void {
        i.setCategory(if (is_selector) .Cf else .Mn);
        if (is_selector) i.character.high = selector;
    }

    pub fn isIgnorable(i: *const Info) bool {
        return i.character.ignorable and i.props & substituted == 0;
    }

    pub fn ligId(i: *const Info) u8 {
        return i.lig >> 5;
    }

    pub fn ligComponent(i: *const Info) u8 {
        return if (i.lig & 0x10 != 0) 0 else i.lig & 15;
    }

    pub fn ligCount(i: *const Info) u8 {
        return if (i.props & ligature != 0 and i.lig & 0x10 != 0) i.lig & 15 else 1;
    }

    pub fn ligCountInLigation(i: *const Info) u8 {
        return if (i.props & multiplied != 0 and i.ligComponent() != 0) 0 else i.ligCount();
    }

    pub fn setLigature(i: *Info, id: u8, count: usize) void {
        i.lig = id << 5 | 0x10 | @as(u8, @intCast(count & 15));
    }

    pub fn setComponent(i: *Info, id: u8, component: usize) void {
        i.lig = id << 5 | @as(u8, @intCast(component & 15));
    }

    pub fn isLigatedOnly(i: *const Info) bool {
        return i.props & (ligated | multiplied) == ligated;
    }
};

pub const Position = struct {
    advance: i32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    chain: i32 = 0,
    kind: enum(u8) { none, mark, cursive } = .none,
};

pub fn deinit(b: *Buffer) void {
    b.info.deinit(b.gpa);
    b.out.deinit(b.gpa);
    b.positions.deinit(b.gpa);
}

pub fn reset(b: *Buffer, length: usize) void {
    b.info.clearRetainingCapacity();
    b.out.clearRetainingCapacity();
    b.positions.clearRetainingCapacity();
    b.* = .{ .gpa = b.gpa, .info = b.info, .out = b.out, .positions = b.positions };
    b.work = @intCast(4_000_000 + length * 4096);
    b.largest = 16384 + length * 16;
}

pub fn spend(b: *Buffer, amount: usize) void {
    b.work -= @intCast(amount);
    if (b.work < 0) b.failed = true;
}

pub fn len(b: *const Buffer) usize {
    return b.info.items.len;
}

pub fn cur(b: *Buffer) *Info {
    return &b.info.items[b.at];
}

pub fn prev(b: *Buffer) *Info {
    return &b.out.items[b.out.items.len - 1];
}

pub fn behind(b: *Buffer) []Info {
    return if (b.has_output) b.out.items else b.info.items[0..b.at];
}

pub fn backLength(b: *const Buffer) usize {
    return if (b.has_output) b.out.items.len else b.at;
}

pub fn clearOutput(b: *Buffer) void {
    b.has_output = true;
    b.out.clearRetainingCapacity();
    b.at = 0;
}

pub fn sync(b: *Buffer) Error!void {
    try b.nextMany(b.len() - b.at);
    std.mem.swap(std.ArrayList(Info), &b.info, &b.out);
    b.out.clearRetainingCapacity();
    b.has_output = false;
    b.at = 0;
}

pub fn next(b: *Buffer) Error!void {
    if (b.has_output) try b.out.append(b.gpa, b.cur().*);
    b.at += 1;
}

pub fn nextMany(b: *Buffer, count: usize) Error!void {
    if (b.has_output) try b.out.appendSlice(b.gpa, b.info.items[b.at..][0..count]);
    b.at += count;
}

pub fn output(b: *Buffer, info: Info) Error!void {
    if (b.out.items.len + b.len() - b.at > b.largest) {
        b.failed = true;
        return;
    }
    try b.out.append(b.gpa, info);
}

pub fn replace(b: *Buffer, taken: usize, codes: []const u32) Error!void {
    if (b.out.items.len + b.len() - b.at + codes.len > b.largest) {
        b.failed = true;
        return b.nextMany(taken);
    }
    b.mergeClusters(b.at, b.at + taken);
    const from = if (b.at < b.len()) b.cur().* else b.prev().*;
    for (codes) |code| {
        var info = from;
        info.code = code;
        try b.out.append(b.gpa, info);
    }
    b.at += taken;
}

pub fn replaceGlyph(b: *Buffer, code: u32) Error!void {
    if (b.has_output) return b.replace(1, &.{code});
    b.cur().code = code;
    b.at += 1;
}

pub fn moveTo(b: *Buffer, to: usize) Error!void {
    if (!b.has_output) {
        b.at = @min(to, b.len());
        return;
    }
    if (b.failed) return;
    const done = b.out.items.len;
    if (to > done) {
        const count = @min(to - done, b.len() - b.at);
        b.spend(count);
        return b.nextMany(count);
    }
    const count = done - to;
    b.spend(count);
    if (b.at < count) {
        const extra = count - b.at;
        b.spend(b.len());
        _ = try b.info.addManyAt(b.gpa, 0, extra);
        b.at += extra;
    }
    b.at -= count;
    @memcpy(b.info.items[b.at..][0..count], b.out.items[to..]);
    b.out.shrinkRetainingCapacity(to);
}

pub fn mergeClusters(b: *Buffer, from: usize, to: usize) void {
    if (to < from + 2) return;
    b.spend(to - from);
    const info = b.info.items;
    var start = from;
    var end = to;
    var cluster = info[start].cluster;
    for (info[start + 1 .. end]) |i| cluster = @min(cluster, i.cluster);
    if (cluster != info[end - 1].cluster) while (end < info.len and info[end - 1].cluster == info[end].cluster) {
        end += 1;
    };
    if (cluster != info[start].cluster) while (b.at < start and info[start - 1].cluster == info[start].cluster) {
        start -= 1;
    };
    if (b.at == start and info[start].cluster != cluster and b.has_output) {
        var i = b.out.items.len;
        while (i > 0 and b.out.items[i - 1].cluster == info[start].cluster) : (i -= 1) b.out.items[i - 1].cluster = cluster;
    }
    for (info[start..end]) |*i| i.cluster = cluster;
}

pub fn mergeOut(b: *Buffer, from: usize, to: usize) void {
    if (to < from + 2) return;
    b.spend(to - from);
    const out = b.out.items;
    var start = from;
    var end = to;
    var cluster = out[start].cluster;
    for (out[start + 1 .. end]) |i| cluster = @min(cluster, i.cluster);
    while (start > 0 and out[start - 1].cluster == out[start].cluster) start -= 1;
    while (end < out.len and out[end - 1].cluster == out[end].cluster) end += 1;
    if (end == out.len) {
        var i = b.at;
        while (i < b.len() and b.info.items[i].cluster == out[end - 1].cluster) : (i += 1) b.info.items[i].cluster = cluster;
    }
    for (out[start..end]) |*i| i.cluster = cluster;
}

pub fn deleteGlyph(b: *Buffer) void {
    const cluster = b.cur().cluster;
    const out = b.out.items;
    const survives = (b.at + 1 < b.len() and b.info.items[b.at + 1].cluster == cluster) or (out.len > 0 and out[out.len - 1].cluster == cluster);
    if (!survives) {
        if (out.len > 0) {
            const old = out[out.len - 1].cluster;
            var i = out.len;
            if (cluster < old) while (i > 0 and out[i - 1].cluster == old) : (i -= 1) {
                out[i - 1].cluster = cluster;
            };
        } else if (b.at + 1 < b.len()) b.mergeClusters(b.at, b.at + 2);
    }
    b.at += 1;
}

pub fn removeIgnorables(b: *Buffer) void {
    const info = b.info.items;
    var kept: usize = 0;
    for (0..info.len) |i| {
        if (info[i].isIgnorable()) {
            const cluster = info[i].cluster;
            if (i + 1 < info.len and info[i + 1].cluster == cluster) continue;
            if (kept > 0) {
                const old = info[kept - 1].cluster;
                var k = kept;
                if (cluster < old) while (k > 0 and info[k - 1].cluster == old) : (k -= 1) {
                    info[k - 1].cluster = cluster;
                };
            } else if (i + 1 < info.len) b.mergeClusters(i, i + 2);
            continue;
        }
        info[kept] = info[i];
        b.positions.items[kept] = b.positions.items[i];
        kept += 1;
    }
    b.info.shrinkRetainingCapacity(kept);
    b.positions.shrinkRetainingCapacity(kept);
}

pub fn reverse(b: *Buffer) void {
    std.mem.reverse(Info, b.info.items);
    if (b.positions.items.len == b.len()) std.mem.reverse(Position, b.positions.items);
}

pub fn reverseClusters(b: *Buffer) void {
    var start: usize = 0;
    const info = b.info.items;
    for (0..info.len) |i| if (i + 1 == info.len or info[i + 1].cluster != info[i].cluster) {
        std.mem.reverse(Info, info[start .. i + 1]);
        start = i + 1;
    };
    std.mem.reverse(Info, info);
}

pub fn reverseGraphemes(b: *Buffer) void {
    const info = b.info.items;
    var start: usize = 0;
    for (0..info.len) |i| if (i + 1 == info.len or !info[i + 1].character.continuation) {
        std.mem.reverse(Info, info[start .. i + 1]);
        start = i + 1;
    };
    std.mem.reverse(Info, info);
}

pub fn formClusters(b: *Buffer) void {
    if (!b.seen.continuations) return;
    var start: usize = 0;
    for (1..b.len() + 1) |i| if (i == b.len() or !b.info.items[i].character.continuation) {
        b.mergeClusters(start, i);
        start = i;
    };
}

pub fn sort(b: *Buffer, start: usize, end: usize, comptime less: fn (*const Info, *const Info) bool) void {
    const info = b.info.items;
    for (start + 1..end) |i| {
        var j = i;
        while (j > start and less(&info[i], &info[j - 1])) j -= 1;
        if (j == i) continue;
        b.mergeClusters(j, i + 1);
        const moved = info[i];
        std.mem.copyBackwards(Info, info[j + 1 .. i + 1], info[j..i]);
        info[j] = moved;
    }
}

pub fn nextSyllable(b: *const Buffer, start: usize) usize {
    const info = b.info.items;
    if (start >= info.len) return start;
    var end = start + 1;
    while (end < info.len and end < start + 1024 and info[end].syllable == info[start].syllable) end += 1;
    return end;
}

pub fn newLigature(b: *Buffer) u8 {
    b.serial +%= 1;
    if (b.serial & 7 == 0) b.serial +%= 1;
    return b.serial & 7;
}
