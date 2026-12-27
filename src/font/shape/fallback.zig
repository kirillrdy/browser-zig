//! Part of the port of HarfBuzz; see the notice in Buffer.zig.
const std = @import("std");
const Buffer = @import("Buffer.zig");
const Shaper = @import("Shaper.zig");
const Run = Shaper.Run;
const Extents = Shaper.Extents;

fn category(cp: u32, class: u8) u8 {
    if (class >= 200) return class;
    if (cp & ~@as(u32, 0xFF) == 0xE00) switch (cp) {
        0xE31, 0xE34...0xE37, 0xE47, 0xE4C...0xE4E => if (class == 0) return 232,
        0xEB1, 0xEB4...0xEB7, 0xEBB, 0xECC, 0xECD => if (class == 0) return 230,
        0xEBC => if (class == 0) return 220,
        0xE3A => return 222,
        else => {},
    };
    return switch (class) {
        15...25 => 220,
        13 => 214,
        10, 107 => 232,
        11, 14 => 228,
        30, 33, 118, 129, 131 => 220,
        26...29, 31, 32, 34...36, 122, 132 => 230,
        3 => 222,
        else => class,
    };
}

pub fn recategorize(b: *Buffer) void {
    for (b.info.items) |*i| if (i.character.category == .Mn) i.setCombining(category(i.code, i.combining()));
}

pub fn positionMarks(r: *Run, adjusts: bool) Buffer.Error!void {
    const info = r.b.info.items;
    var start: usize = 0;
    for (1..info.len + 1) |i| {
        if (i < info.len and (info[i].isMark() or info[i].character.hidden or info[i].isIgnorable())) continue;
        if (i - start >= 2) try positionCluster(r, start, i, adjusts);
        start = i;
    }
}

fn positionCluster(r: *Run, start: usize, end: usize, adjusts: bool) Buffer.Error!void {
    const info = r.b.info.items;
    var i = start;
    while (i < end) : (i += 1) {
        if (info[i].isMark()) continue;
        var j = i + 1;
        while (j < end and (info[j].isMark() or info[j].character.hidden or info[j].isIgnorable())) j += 1;
        try positionAround(r, i, j, adjusts);
        i = j - 1;
    }
}

fn zeroAdvances(b: *Buffer, start: usize, end: usize, adjusts: bool) void {
    for (b.info.items[start..end], b.positions.items[start..end]) |i, *p| {
        if (i.character.category != .Mn) continue;
        if (adjusts) p.x -|= p.advance;
        p.advance = 0;
    }
}

fn positionAround(r: *Run, base: usize, end: usize, adjusts: bool) Buffer.Error!void {
    const b = r.b;
    const info = b.info.items;
    const pos = b.positions.items;
    r.b.spend((end - base) * 64);
    if (b.failed) return;
    var whole = try r.font.extents(info[base].code) orelse return zeroAdvances(b, base + 1, end, adjusts);
    whole.top +|= pos[base].y;
    whole.left = 0;
    whole.width = r.font.advance(info[base].code);
    const id = info[base].ligId();
    const count: i32 = info[base].ligCount();
    var offset: i32 = if (b.right_to_left) 0 else 0 -| pos[base].advance;
    var component = whole;
    var cluster = whole;
    var last_component: i32 = -1;
    var last_class: ?u8 = null;
    for (base + 1..end) |i| {
        const class = info[i].combining();
        if (class == 0) {
            if (b.right_to_left) offset +|= pos[i].advance else offset -|= pos[i].advance;
            continue;
        }
        if (count > 1) {
            var this = @as(i32, info[i].ligComponent()) - 1;
            if (id == 0 or id != info[i].ligId() or this >= count or this < 0) this = count - 1;
            if (this != last_component) {
                last_component = this;
                last_class = null;
                component = whole;
                const at = if (b.right_to_left) count - 1 - this else this;
                component.left += @divTrunc(at * component.width, count);
                component.width = @divTrunc(component.width, count);
            }
        }
        if (last_class != class) {
            last_class = class;
            cluster = component;
        }
        if (try r.font.extents(info[i].code)) |own| place(r, &cluster, own, &pos[i], class);
        pos[i].advance = 0;
        pos[i].x +|= offset;
    }
}

fn place(r: *Run, base: *Extents, own: Extents, pos: *Buffer.Position, class: u8) void {
    const gap = @divTrunc(r.font.unitsPerEm(), 16);
    pos.x = switch (class) {
        233, 234 => if (r.b.right_to_left) base.left - @divTrunc(own.width, 2) - own.left else base.left + base.width - @divTrunc(own.width, 2) - own.left,
        200, 218, 228 => base.left - own.left,
        216, 222, 232 => base.left + base.width - own.width - own.left,
        else => base.left + @divTrunc(base.width - own.width, 2) - own.left,
    };
    pos.y = 0;
    switch (class) {
        233, 218, 220, 222, 200, 202 => {
            if (class >= 218) base.height -|= gap;
            pos.y = base.top + base.height - own.top;
            if (pos.y > 0) {
                base.height -|= pos.y;
                pos.y = 0;
            }
            base.height +|= own.height;
        },
        234, 228, 230, 232, 214, 216 => {
            if (class >= 228) {
                base.top +|= gap;
                base.height -|= gap;
            }
            pos.y = base.top - own.top - own.height;
            if (pos.y <= 0) {
                const change = -@divTrunc(pos.y, 2);
                base.top +|= change;
                base.height -|= change;
                pos.y += change;
            }
            base.top -|= own.height;
            base.height +|= own.height;
        },
        else => {},
    }
}

pub fn spaces(r: *Run) void {
    const em = r.font.unitsPerEm();
    for (r.b.info.items, r.b.positions.items) |i, *p| {
        if (i.character.category != .Zs or i.props & Buffer.ligated != 0) continue;
        const kind = i.character.high;
        switch (kind) {
            0, Shaper.space.plain => {},
            Shaper.space.medium => p.advance = @divTrunc(em * 4, 18),
            Shaper.space.figure => for ('0'..'9' + 1) |digit| if (r.font.glyph(@intCast(digit))) |g| {
                p.advance = r.font.advance(g);
                break;
            },
            Shaper.space.punctuation => if (r.font.glyph('.') orelse r.font.glyph(',')) |g| {
                p.advance = r.font.advance(g);
            },
            Shaper.space.narrow => p.advance = @divTrunc(p.advance, 2),
            else => p.advance = @divTrunc(em + kind / 2, kind),
        }
    }
}
