//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const unicode = @import("unicode.zig");
const Buffer = @import("Buffer.zig");
const Plan = @import("Plan.zig");
const Shaper = @import("Shaper.zig");
const Run = Shaper.Run;
const Error = Buffer.Error;
const tagOf = unicode.tagOf;

pub const tags = [_]u32{ 0, tagOf("ljmo"), tagOf("vjmo"), tagOf("tjmo"), tagOf("calt") };

const leading = 1;
const vowel = 2;
const trailing = 3;
const alternates = 4;

pub fn collect(b: *Plan.Builder) Error!void {
    for (tags[1..4]) |tag| try b.masked(tag, .{});
}

fn isLeading(cp: u32) bool {
    return (cp >= 0x1100 and cp <= 0x115F) or (cp >= 0xA960 and cp <= 0xA97C);
}

fn isVowel(cp: u32) bool {
    return (cp >= 0x1160 and cp <= 0x11A7) or (cp >= 0xD7B0 and cp <= 0xD7C6);
}

fn isTrailing(cp: u32) bool {
    return (cp >= 0x11A8 and cp <= 0x11FF) or (cp >= 0xD7CB and cp <= 0xD7FB);
}

fn isSyllable(cp: u32) bool {
    return cp >= 0xAC00 and cp < 0xAC00 + 19 * 588;
}

fn has(r: *Run, cp: u32) bool {
    return r.font.glyph(cp) != null;
}

fn isWidthless(r: *Run, cp: u32) bool {
    const g = r.font.glyph(cp) orelse return false;
    return r.font.advance(g) == 0;
}

fn ahead(b: *Buffer, n: usize) u32 {
    return if (b.at + n < b.len()) b.info.items[b.at + n].code else 0;
}

fn takeJamo(b: *Buffer, feature: u8) Error!void {
    b.cur().place = feature;
    try b.next();
}

fn tone(r: *Run, start: usize, end: usize) Error!void {
    const b = r.b;
    const cp = b.cur().code;
    if (start < end and end == b.out.items.len) {
        try b.next();
        if (isWidthless(r, cp)) return;
        b.mergeOut(start, end + 1);
        std.mem.rotate(Buffer.Info, b.out.items[start .. end + 1], end - start);
        return;
    }
    if (!has(r, 0x25CC)) return b.next();
    try b.replace(1, &if (isWidthless(r, cp)) [2]u32{ 0x25CC, cp } else [2]u32{ cp, 0x25CC });
}

fn jamo(r: *Run) Error!usize {
    const b = r.b;
    const start = b.out.items.len;
    const l = b.cur().code;
    const v = ahead(b, 1);
    const t = if (isTrailing(ahead(b, 2))) ahead(b, 2) else 0;
    const count: usize = if (t != 0) 3 else 2;
    if (unicode.compose(l, v)) |lv| {
        const whole: ?u32 = if (t == 0) lv else unicode.compose(lv, t);
        if (whole) |s| if (has(r, s)) {
            try b.replace(count, &.{s});
            return start + 1;
        };
    }
    try takeJamo(b, leading);
    try takeJamo(b, vowel);
    if (t != 0) try takeJamo(b, trailing);
    b.mergeOut(start, start + count);
    return start + count;
}

fn syllable(r: *Run) Error!?usize {
    const b = r.b;
    const start = b.out.items.len;
    const s = b.cur().code;
    const known = has(r, s);
    const t = (s - 0xAC00) % 28;
    const after = ahead(b, 1);
    if (t == 0) if (unicode.compose(s, after)) |whole| if (has(r, whole)) {
        try b.replace(2, &.{whole});
        return start + 1;
    };
    const has_old_trailing = t == 0 and isTrailing(after);
    if (!known or has_old_trailing) {
        const parts = [3]u32{ 0x1100 + (s - 0xAC00) / 588, 0x1161 + (s - 0xAC00) % 588 / 28, 0x11A7 + t };
        if (has(r, parts[0]) and has(r, parts[1]) and (t == 0 or has(r, parts[2]))) {
            var count: usize = if (t != 0) 3 else 2;
            try b.replace(1, parts[0..count]);
            if (known and t == 0) {
                try b.next();
                count += 1;
            }
            if (b.failed) return null;
            for (b.out.items[start..][0..count], 1..) |*i, feature| i.place = @intCast(feature);
            b.mergeOut(start, start + count);
            return start + count;
        }
    }
    if (known) {
        try b.next();
        return start + 1;
    }
    return null;
}

pub fn prepare(r: *Run) Error!void {
    const b = r.b;
    for (b.info.items) |*i| i.place = 0;
    b.clearOutput();
    var start: usize = 0;
    var end: usize = 0;
    while (b.at < b.len()) {
        const cp = b.cur().code;
        if (cp == 0x302E or cp == 0x302F) {
            try tone(r, start, end);
            start = b.out.items.len;
            end = start;
            continue;
        }
        start = b.out.items.len;
        if (isLeading(cp) and isVowel(ahead(b, 1))) {
            end = try jamo(r);
        } else if (isSyllable(cp)) {
            const at = b.at;
            if (try syllable(r)) |e| end = e else if (b.at == at) try b.next();
        } else try b.next();
    }
    try b.sync();
}

pub fn setMasks(b: *Buffer, masks: *const [16]u32) void {
    for (b.info.items) |*i| {
        i.mask |= masks[i.place & 3];
        if (isLeading(i.code) or isVowel(i.code) or isTrailing(i.code)) i.mask &= ~masks[alternates];
    }
}
