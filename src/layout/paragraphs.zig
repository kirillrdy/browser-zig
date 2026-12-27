const std = @import("std");
const Allocator = std.mem.Allocator;
const css = @import("../css/style.zig");
const Style = css.Style;
const layout = @import("../layout.zig");
const Inline = layout.Inline;
const bidi = @import("bidi.zig");
const unicode = @import("../font/shape/unicode.zig");
const decode = @import("../font/Library.zig").decode;

const Mark = struct { item: u32, offset: u32 };

const Splitter = struct {
    arena: Allocator,
    block: *const Style,
    items: []const Inline,
    out: std.ArrayList(Inline) = .empty,
    open: std.ArrayList(*const Style) = .empty,
    chars: std.ArrayList(bidi.Char) = .empty,
    marks: std.ArrayList(Mark) = .empty,

    fn put(s: *Splitter, code: u32, mark: Mark) Allocator.Error!void {
        try s.chars.append(s.arena, .of(code));
        try s.marks.append(s.arena, mark);
    }

    fn control(s: *Splitter, codes: []const u21, item: usize) Allocator.Error!void {
        for (codes) |c| try s.put(c, .{ .item = @intCast(item), .offset = none });
    }

    fn enter(s: *Splitter, style: *const Style, item: usize) Allocator.Error!void {
        const rtl = style.is_rtl;
        try s.control(switch (style.unicode_bidi) {
            .normal => &.{},
            .embed => if (rtl) &.{0x202B} else &.{0x202A},
            .isolate => if (rtl) &.{0x2067} else &.{0x2066},
            .bidi_override => if (rtl) &.{0x202E} else &.{0x202D},
            .isolate_override => if (rtl) &.{ 0x2068, 0x202E } else &.{ 0x2068, 0x202D },
            .plaintext => &.{0x2068},
        }, item);
    }

    fn leave(s: *Splitter, style: *const Style, item: usize) Allocator.Error!void {
        try s.control(switch (style.unicode_bidi) {
            .normal => &.{},
            .embed, .bidi_override => &.{0x202C},
            .isolate, .plaintext => &.{0x2069},
            .isolate_override => &.{ 0x202C, 0x2069 },
        }, item);
    }

    fn breakAt(s: *Splitter, mark: Mark) Allocator.Error!void {
        var i = s.open.items.len;
        while (i > 0) {
            i -= 1;
            try s.leave(s.open.items[i], mark.item);
        }
        try s.put('\n', mark);
        for (s.open.items) |style| try s.enter(style, mark.item);
    }

    fn gather(s: *Splitter) Allocator.Error!void {
        for (s.items, 0..) |item, i| switch (item) {
            .text => |t| {
                var pos: usize = 0;
                while (pos < t.text.len) {
                    const mark: Mark = .{ .item = @intCast(i), .offset = @intCast(pos) };
                    const code = decode(t.text, &pos);
                    if (code == '\n') try s.breakAt(mark) else try s.put(code, mark);
                }
            },
            .edge => |e| if (e.before) {
                try s.enter(e.origin.style, i);
                try s.open.append(s.arena, e.origin.style);
            } else {
                _ = s.open.pop();
                try s.leave(e.origin.style, i);
            },
            .line_break => try s.breakAt(.{ .item = @intCast(i), .offset = 0 }),
            .box => try s.put(0xFFFC, .{ .item = @intCast(i), .offset = 0 }),
            .float, .absolute, .direction => {},
        };
    }

    fn neighbour(s: *const Splitter, start: u32, forward: bool) u21 {
        const chars = s.chars.items;
        var i: usize = start;
        while (if (forward) i + 1 < chars.len else i > 0) {
            if (forward) i += 1 else i -= 1;
            const c = &chars[i];
            if (s.marks.items[i].offset == none and c.isRemoved()) continue;
            if (unicode.joining(c.code) == .transparent) continue;
            return if (unicode.joining(c.code) == .none) 0 else @intCast(c.code);
        }
        return 0;
    }

    fn resolve(s: *Splitter) Allocator.Error![]const Inline {
        const plain = s.block.unicode_bidi == .plaintext;
        const levels = try s.arena.alloc(std.ArrayList(Piece), s.items.len);
        @memset(levels, .empty);
        var bases: std.ArrayList(struct { item: u32, offset: u32, base: u8 }) = .empty;
        var start: usize = 0;
        while (start < s.chars.items.len) {
            var end = start;
            while (end < s.chars.items.len and s.chars.items[end].original != .B) end += 1;
            end = @min(end + 1, s.chars.items.len);
            const chars = s.chars.items[start..end];
            const base = try bidi.resolve(s.arena, chars, if (plain) null else @intFromBool(s.block.is_rtl));
            for (chars, s.marks.items[start..end], start..) |c, mark, at| if (mark.offset != none) {
                const list = &levels[mark.item];
                const is_break = c.original == .B;
                if (list.items.len > 0) {
                    const last = &list.items[list.items.len - 1];
                    if (last.level == c.level and !last.is_break and !is_break) {
                        last.end = @intCast(at);
                        continue;
                    }
                }
                try list.append(s.arena, .{ .at = @intCast(at), .end = @intCast(at), .offset = mark.offset, .level = c.level, .is_break = is_break });
            };
            const at = s.marks.items[start];
            try bases.append(s.arena, .{ .item = at.item, .offset = if (at.offset == none) 0 else at.offset, .base = base });
            start = end;
        }
        var next: usize = 0;
        for (s.items, levels, 0..) |item, list, i| {
            if (item == .box) item.box.level = if (list.items.len > 0) list.items[0].level else 0;
            if (item != .text) {
                if (plain) while (next < bases.items.len and bases.items[next].item <= i) : (next += 1) try s.out.append(s.arena, .{ .direction = bases.items[next].base & 1 == 1 });
                try s.out.append(s.arena, item);
                continue;
            }
            const t = item.text;
            for (list.items, 0..) |piece, n| {
                const end = if (n + 1 < list.items.len) list.items[n + 1].offset else t.text.len;
                if (plain) while (next < bases.items.len and (bases.items[next].item < i or (bases.items[next].item == i and bases.items[next].offset <= piece.offset))) : (next += 1) {
                    try s.out.append(s.arena, .{ .direction = bases.items[next].base & 1 == 1 });
                };
                try s.out.append(s.arena, .{ .text = .{ .text = t.text[piece.offset..end], .origin = t.origin, .offset = piece.offset, .level = piece.level } });
                if (piece.level & 1 == 1) s.out.items[s.out.items.len - 1].text.around = .{
                    if (n == 0) s.neighbour(piece.at, false) else 0,
                    if (n + 1 == list.items.len) s.neighbour(piece.end, true) else 0,
                };
            }
        }
        return s.out.items;
    }
};

const Piece = struct { at: u32, end: u32, offset: u32, level: u8, is_break: bool };

const none = std.math.maxInt(u32);

fn needsBidi(items: []const Inline, block: *const Style) bool {
    if (block.is_rtl) return true;
    for (items) |item| switch (item) {
        .text => |t| if (bidi.isRightToLeft(t.text)) return true,
        .edge => |e| if (e.origin.style.is_rtl) return true,
        else => {},
    };
    return false;
}

pub fn split(arena: Allocator, items: []Inline, block: *const Style) Allocator.Error![]Inline {
    if (!needsBidi(items, block)) {
        for (items) |item| if (item == .box) {
            item.box.level = 0;
        };
        return items;
    }
    var s: Splitter = .{ .arena = arena, .block = block, .items = items };
    try s.gather();
    return @constCast(try s.resolve());
}
