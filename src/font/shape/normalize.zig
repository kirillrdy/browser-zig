//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const unicode = @import("unicode.zig");
const Buffer = @import("Buffer.zig");
const Shaper = @import("Shaper.zig");
const Info = Buffer.Info;
const Run = Shaper.Run;
const Error = Buffer.Error;

const most_marks = 32;

fn decompose(r: *Run, cp: u32) ?[2]u32 {
    switch (r.plan.shaper) {
        .indic => switch (cp) {
            0x931, 0x9DC, 0x9DD, 0xB94 => return null,
            else => {},
        },
        .khmer => switch (cp) {
            0x17BE, 0x17BF, 0x17C0, 0x17C4, 0x17C5 => return .{ 0x17C1, cp },
            else => {},
        },
        else => {},
    }
    return unicode.decompose(cp);
}

fn compose(r: *Run, a: u32, b: u32) ?u32 {
    switch (r.plan.shaper) {
        .indic, .khmer, .universal => {
            if (unicode.category(a).isMark()) return null;
            if (r.plan.shaper == .indic and a == 0x9AF and b == 0x9BC) return 0x9DF;
        },
        .hebrew => if (unicode.compose(a, b) == null and !r.plan.marks_in_table) return @import("hebrew.zig").compose(a, b),
        else => {},
    }
    return unicode.compose(a, b);
}

fn output(r: *Run, cp: u32, glyph: u32) Error!void {
    const b = r.b;
    var info = b.cur().*;
    info.code = cp;
    info.glyph = glyph;
    info.describe(&b.seen);
    try b.output(info);
}

fn next(r: *Run, glyph: u32) Error!void {
    r.b.cur().glyph = glyph;
    try r.b.next();
}

fn split(r: *Run, shortest: bool, cp: u32, depth: usize) Error!bool {
    if (depth > 8) return false;
    const pair = decompose(r, cp) orelse return false;
    const second = if (pair[1] != 0) r.font.glyph(pair[1]) orelse return false else 0;
    const first = r.font.glyph(pair[0]);
    if (first == null or !shortest) {
        if (try split(r, shortest, pair[0], depth + 1)) {
            if (pair[1] != 0) try output(r, pair[1], second);
            return true;
        }
    }
    try output(r, pair[0], first orelse return false);
    if (pair[1] != 0) try output(r, pair[1], second);
    return true;
}

fn spaceKind(cp: u32) u8 {
    return switch (cp) {
        0x20, 0xA0 => Shaper.space.plain,
        0x2000, 0x2002 => 2,
        0x2001, 0x2003, 0x3000 => 1,
        0x2004 => 3,
        0x2005 => 4,
        0x2006 => 6,
        0x2007 => Shaper.space.figure,
        0x2008 => Shaper.space.punctuation,
        0x2009 => 5,
        0x200A => 16,
        0x202F => Shaper.space.narrow,
        0x205F => Shaper.space.medium,
        else => 0,
    };
}

fn decomposeCurrent(r: *Run, shortest: bool) Error!void {
    const b = r.b;
    const cp = b.cur().code;
    const glyph = r.font.glyph(cp);
    if (shortest) if (glyph) |g| return next(r, g);
    if (try split(r, shortest, cp, 0)) {
        b.at += 1;
        return;
    }
    if (glyph) |g| return next(r, g);
    if (b.cur().character.category == .Zs) {
        const kind = spaceKind(cp);
        if (kind != 0) if (r.font.glyph(' ')) |g| {
            b.cur().character.high = kind;
            b.seen.spaces = true;
            return next(r, g);
        };
    }
    if (cp == 0x2011) if (r.font.glyph(0x2010)) |g| return next(r, g);
    return next(r, 0);
}

fn nominal(r: *Run) u32 {
    return r.font.glyph(r.b.cur().code) orelse 0;
}

fn selectors(r: *Run, end: usize) Error!void {
    const b = r.b;
    while (b.at + 1 < end) {
        const selector = b.info.items[b.at + 1].code;
        if (!unicode.isVariationSelector(selector)) {
            try next(r, nominal(r));
            continue;
        }
        if (r.font.variant(b.cur().code, selector)) |g| {
            b.cur().glyph = g;
            try b.replace(2, &.{b.cur().code});
        } else {
            try next(r, nominal(r));
            b.seen.selectors = true;
            b.cur().setSelector(true);
            b.cur().character.ignorable = true;
            try next(r, nominal(r));
        }
        while (b.at < end and unicode.isVariationSelector(b.cur().code)) try next(r, nominal(r));
    }
    if (b.at < end) try next(r, nominal(r));
}

fn decomposeCluster(r: *Run, end: usize, shortest: bool) Error!void {
    const b = r.b;
    for (b.info.items[b.at..end]) |i| if (unicode.isVariationSelector(i.code)) return selectors(r, end);
    while (b.at < end) try decomposeCurrent(r, shortest);
}

pub fn run(r: *Run) Error!void {
    const b = r.b;
    if (b.len() == 0) return;
    const never_composes = r.plan.shaper == .hangul;
    const shortest = switch (r.plan.shaper) {
        .indic, .khmer, .myanmar, .universal => false,
        else => true,
    };
    var is_simple = true;
    b.clearOutput();
    const count = b.len();
    while (b.at < count) {
        var end = b.at + 1;
        while (end < count and !b.info.items[end].isMark()) end += 1;
        if (end < count) end -= 1;
        while (b.at < end) try decomposeCurrent(r, shortest);
        if (b.at == count) break;
        is_simple = false;
        end = b.at + 1;
        while (end < count and b.info.items[end].isMark()) end += 1;
        try decomposeCluster(r, end, never_composes);
    }
    try b.sync();
    if (is_simple or b.failed) return;
    reorder(r);
    if (b.seen.joiner_blocks) unhide(b);
    if (!never_composes) try recompose(r);
}

fn before(a: *const Info, b: *const Info) bool {
    return a.combining() < b.combining();
}

fn reorder(r: *Run) void {
    const b = r.b;
    var i: usize = 0;
    while (i < b.len()) : (i += 1) {
        const info = b.info.items;
        if (info[i].combining() == 0) continue;
        var end = i + 1;
        while (end < info.len and info[end].combining() != 0) end += 1;
        if (end - i <= most_marks) {
            b.sort(i, end, before);
            switch (r.plan.shaper) {
                .arabic => @import("arabic.zig").reorderMarks(b, i, end),
                .hebrew => @import("hebrew.zig").reorderMarks(b, i, end),
                else => {},
            }
        }
        i = end;
    }
}

fn unhide(b: *Buffer) void {
    const info = b.info.items;
    if (info.len < 3) return;
    for (1..info.len - 1) |i| {
        if (info[i].code != 0x34F) continue;
        if (info[i + 1].combining() == 0 or info[i - 1].combining() <= info[i + 1].combining()) info[i].character.hidden = false;
    }
}

fn recompose(r: *Run) Error!void {
    const b = r.b;
    b.clearOutput();
    var starter: usize = 0;
    try b.next();
    while (b.at < b.len()) {
        if (b.cur().isMark() and (starter + 1 == b.out.items.len or b.prev().combining() < b.cur().combining())) {
            if (compose(r, b.out.items[starter].code, b.cur().code)) |whole| if (r.font.glyph(whole)) |glyph| {
                try b.next();
                b.mergeOut(starter, b.out.items.len);
                _ = b.out.pop();
                const first = &b.out.items[starter];
                first.code = whole;
                first.glyph = glyph;
                first.describe(&b.seen);
                continue;
            };
        }
        try b.next();
        if (b.prev().combining() == 0) starter = b.out.items.len - 1;
    }
    try b.sync();
}
