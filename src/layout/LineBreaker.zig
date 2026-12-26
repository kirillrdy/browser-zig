const std = @import("std");
const Allocator = std.mem.Allocator;
const css = @import("../css/style.zig");
const Style = css.Style;
const Library = @import("../font/Library.zig");
const layout = @import("../layout.zig");
const Layout = layout.Layout;
const Box = layout.Box;
const Fragment = layout.Fragment;
const Inline = layout.Inline;
const Origin = layout.Origin;
const Floats = layout.Floats;
const Extent = layout.Extent;
const sizes = @import("sizes.zig");
const Edges = sizes.Edges;
const snap = sizes.snap;
const snapUp = sizes.snapUp;
const usedMargins = sizes.usedMargins;
const textStyle = sizes.textStyle;
const unbounded = sizes.unbounded;

const LineBreaker = @This();

l: *Layout,
block: *const Style,
strut: Layout.FontMetrics,
floats: *Floats,
x: f32,
y: f32,
width: f32,
line_x: f32 = 0,
line_width: f32 = 0,
indent: f32,
pen: f32 = 0,
line: std.ArrayList(Piece) = .empty,
break_at: ?usize = null,
has_content: bool = false,
delayed: std.ArrayList(*Box) = .empty,
below: std.ArrayList(*Box) = .empty,
open: std.ArrayList(Open) = .empty,
nested: std.ArrayList(Nested) = .empty,
done: std.ArrayList(Fragment) = .empty,
finished: u32 = 0,
clamped: ?f32 = null,
widest: f32 = 0,
float_width: f32 = 0,

const Open = struct { origin: Origin, shift: f32, lean: f32 };

const Nested = struct { shift: f32, metrics: Layout.FontMetrics };

const Piece = struct {
    content: union(enum) { text: []const u8, open: bool, close: bool, line_break, box: *Box },
    origin: Origin,
    x: f32 = 0,
    width: f32,
    margin: [2]f32 = .{ 0, 0 },
    space: bool = false,
    ascent: f32 = 0,
    descent: f32 = 0,
    extent: ?[2]f32,
    shift: f32 = 0,
    skip: bool = false,
    lead: f32 = 0,
    offset: u32 = 0,
};

pub fn startLine(b: *LineBreaker) void {
    const free = b.floats.available(b.y, b.x, b.x + b.width);
    b.line_x = free[0];
    b.line_width = if (b.width == unbounded) unbounded else free[1] - free[0];
    if (b.line.items.len == 0) b.pen = b.indent;
}

pub fn isMeasuring(b: *LineBreaker) ?Extent {
    return if (b.width == unbounded) .max_content else if (b.width == 0) .min_content else null;
}

pub fn add(b: *LineBreaker, item: *Inline) Allocator.Error!void {
    const arena = b.l.scratch;
    switch (item.*) {
        .text => |*t| try b.text(t),
        .line_break => |origin| {
            try b.breakPiece(origin);
            try b.finishLine(b.line.items.len, false);
        },
        .edge => |e| {
            const m = try b.l.fontMetrics(e.origin.style);
            const total = e.painted + e.margin;
            if (e.painted != 0) try b.wrapFor(total);
            if (!e.before) if (b.break_at) |at| if (at == b.line.items.len) {
                b.break_at = at + 1;
            };
            const shift = if (e.before) b.currentShift() + b.shiftOf(e.origin.style, .{ m.above, m.below }) else b.currentShift();
            if (e.before) try b.nested.append(arena, .{ .shift = shift, .metrics = m }) else _ = b.nested.pop();
            try b.line.append(arena, .{
                .content = if (e.before) .{ .open = e.cut } else .{ .close = e.cut },
                .origin = e.origin,
                .width = e.painted,
                .margin = if (e.before) .{ e.margin, 0 } else .{ 0, e.margin },
                .ascent = m.ascent,
                .descent = m.descent,
                .extent = if (total != 0) .{ m.above - shift, m.below + shift } else null,
                .shift = shift,
            });
            b.pen += total;
            if (e.painted != 0) b.has_content = true;
        },
        .box => |box| {
            const s = box.style;
            const margins = usedMargins(s, b.width);
            const total = if (b.isMeasuring()) |extent| try b.l.contribution(box, extent) else blk: {
                try b.l.independent(box, 0, 0, b.width, try b.l.fitWidth(box, b.width), null);
                break :blk margins[3] + box.width + margins[1];
            };
            const may_break = b.wrapsAround(box);
            if (b.line.items.len > 0 and may_break) {
                var at = b.line.items.len;
                while (at > 0 and b.line.items[at - 1].content == .open) at -= 1;
                if (at > 0) b.break_at = at;
            }
            try b.wrapFor(total);
            const above = margins[0] + ((if (box.clip) null else boxBaseline(box)) orelse box.height + if (box.replaced != null and box.replaced.?.content == .check) 0 else margins[2]);
            const height = margins[0] + box.height + margins[2];
            const shift = b.currentShift() + b.shiftOf(s, .{ above, height - above });
            try b.line.append(arena, .{
                .content = .{ .box = box },
                .origin = .{ .node = box.node.?, .style = s },
                .width = total,
                .ascent = above,
                .descent = height - above,
                .extent = .{ above - shift, height - above + shift },
                .shift = shift,
            });
            b.pen += total;
            b.has_content = true;
            if (may_break) b.break_at = b.line.items.len;
        },
        .float => |box| {
            if (b.isMeasuring()) |extent| {
                const w = try b.l.contribution(box, extent);
                if (extent == .max_content) b.float_width += w else b.widest = @max(b.widest, w);
                return;
            }
            const margins = usedMargins(box.style, b.width);
            try b.l.independent(box, 0, 0, b.width, try b.l.fitWidth(box, b.width), null);
            if (b.has_content and b.pen + box.width + margins[1] + margins[3] > b.line_width) return b.delayed.append(arena, box);
            try b.placeFloat(box);
        },
        .absolute => |box| {
            if (b.isMeasuring() != null) return;
            const is_inline = box.style.was_inline;
            if (!is_inline and b.has_content) return b.below.append(arena, box);
            try b.placeAbsolute(box, if (is_inline) b.line_x + b.pen else b.x);
        },
    }
}

fn cutLastLine(b: *LineBreaker) Allocator.Error!void {
    if (b.isMeasuring() != null or b.done.items.len == 0) return;
    const f = &b.done.items[b.done.items.len - 1];
    if (f.content != .text) return;
    const style = try textStyle(b.l.lib, f.origin.style);
    var string = f.content.text;
    while (true) {
        const cut = try std.mem.concat(b.l.arena, u8, &.{ string, "\u{2026}" });
        const width = try b.l.lib.textWidth(style, cut);
        if (f.x + width <= b.x + b.width or string.len == 0) {
            f.content = .{ .text = cut };
            f.width = snapUp(width);
            return;
        }
        string.len -= 1;
        while (string.len > 0 and string.ptr[string.len] & 0xC0 == 0x80) string.len -= 1;
    }
}

fn placeAbsolute(b: *LineBreaker, box: *Box, x: f32) Allocator.Error!void {
    box.static = null;
    box.x = x;
    box.y = b.y;
    try b.done.append(b.l.scratch, .{
        .x = box.x,
        .baseline = box.y,
        .width = 0,
        .top = box.y,
        .height = 0,
        .content = .{ .box = box },
        .origin = .{ .node = box.node.?, .style = box.style },
    });
}

fn wrapsAround(b: *const LineBreaker, box: *const Box) bool {
    const parent = box.node.?.flatParent() orelse return b.block.white_space.wraps();
    const computed: *const css.Computed = @ptrCast(@alignCast(parent.computed orelse return b.block.white_space.wraps()));
    return computed.style.white_space.wraps();
}

fn placeFloat(b: *LineBreaker, box: *Box) Allocator.Error!void {
    const s = box.style;
    const margins = usedMargins(s, b.width);
    const width = box.width + margins[1] + margins[3];
    var y = b.y;
    if (s.clear != .none) y = @max(y, b.floats.bottom(s.clear));
    for (b.floats.items.items) |i| y = @max(y, i.top);
    var free = b.floats.available(y, b.x, b.x + b.width);
    while (free[1] - free[0] < width) {
        y = b.floats.next(y) orelse break;
        free = b.floats.available(y, b.x, b.x + b.width);
    }
    const left = if (s.float == .left) free[0] else free[1] - width;
    box.x = left + margins[3];
    box.y = y + margins[0];
    try b.floats.items.append(b.l.scratch, .{
        .side = s.float,
        .left = left,
        .right = left + width,
        .top = y,
        .bottom = y + box.height + margins[0] + margins[2],
    });
    try b.done.append(b.l.scratch, .{
        .x = box.x,
        .baseline = box.y,
        .width = box.width,
        .top = box.y,
        .height = box.height,
        .content = .{ .box = box },
        .origin = .{ .node = box.node.?, .style = s },
    });
    b.startLine();
}

fn currentShift(b: *const LineBreaker) f32 {
    return if (b.nested.getLastOrNull()) |n| n.shift else 0;
}

fn shiftOf(b: *LineBreaker, s: *const Style, extent: [2]f32) f32 {
    const parent = if (b.nested.getLastOrNull()) |n| n.metrics else b.strut;
    if (s.raise) |r| return -snap(r.resolve(extent[0] + extent[1]));
    return switch (s.vertical_align) {
        .sub => @round(parent.text.size * 0.2),
        .super => @round(parent.text.size * -0.34),
        .middle => (extent[0] - extent[1]) / 2 - @round(parent.text.face.font().x_height * parent.text.face.scale(parent.text.size) / 2 * 64) / 64,
        .text_top => extent[0] - parent.ascent,
        .text_bottom => parent.descent - extent[1],
        else => 0,
    };
}

fn breakPiece(b: *LineBreaker, origin: Origin) Allocator.Error!void {
    const m = try b.l.fontMetrics(origin.style);
    const shift = b.currentShift();
    try b.line.append(b.l.scratch, .{ .content = .line_break, .origin = origin, .width = 0, .ascent = m.ascent, .descent = m.descent, .shift = shift, .extent = .{ m.above - shift, m.below + shift } });
    b.has_content = true;
}

fn wordsOf(b: *LineBreaker, t: *Inline.Text, m: Layout.FontMetrics) Allocator.Error![]const Inline.Word {
    if (t.words) |w| return w;
    var out: std.ArrayList(Inline.Word) = .empty;
    var glyphs: Library.GlyphIterator = .{ .lib = b.l.lib, .style = m.text, .text = t.text };
    const one_space = t.origin.style.white_space == .break_spaces;
    const measures_faces = t.origin.style.line_height == .normal;
    var pos: usize = 0;
    while (pos < t.text.len) {
        var can_break_after = false;
        if (t.text[pos] == '\n') {
            pos += 1;
        } else if (t.text[pos] == ' ') {
            pos += 1;
            if (!one_space) while (pos < t.text.len and t.text[pos] == ' ') {
                pos += 1;
            };
        } else pos = wordEnd(t.text, pos, &can_break_after);
        const before = glyphs.x;
        var above = m.above;
        var below = m.below;
        var lead: ?f32 = null;
        while (glyphs.pos < pos and t.text[pos - 1] != '\n') {
            const glyph = try glyphs.next() orelse break;
            if (lead == null) lead = glyph.x - before;
            if (glyph.face == m.text.face or !measures_faces) continue;
            const other = Layout.faceMetrics(m.text, glyph.face, t.origin.style);
            above = @max(above, other.above);
            below = @max(below, other.below);
        }
        try out.append(b.l.scratch, .{ .end = @intCast(pos), .can_break_after = can_break_after, .width = glyphs.x - before, .lead = lead orelse 0, .above = above, .below = below });
    }
    const words = try b.l.arena.dupe(Inline.Word, out.items);
    t.words = words;
    return words;
}

fn text(b: *LineBreaker, t: *Inline.Text) Allocator.Error!void {
    const ws = t.origin.style.white_space;
    const m = try b.l.fontMetrics(t.origin.style);
    const shift = b.currentShift();
    var start: usize = 0;
    for (try b.wordsOf(t, m)) |word| {
        const pos: usize = word.end;
        defer start = pos;
        if (t.text[start] == '\n') {
            try b.breakPiece(t.origin);
            try b.finishLine(b.line.items.len, false);
            continue;
        }
        const is_space = t.text[start] == ' ';
        const can_break_after = word.can_break_after;
        const above = word.above;
        const below = word.below;
        const collapsible = is_space and ws.collapses();
        if (collapsible and !b.has_content) continue;
        const width = word.width;
        if ((!is_space and ws.wraps()) or ws == .break_spaces) try b.wrapFor(width);
        if (width > b.line_width and b.isMeasuring() == null and !is_space and ws.wraps() and (t.origin.style.break_words or t.origin.style.break_all)) {
            try b.splitWord(t.*, start, pos, m, shift);
            continue;
        }
        try b.line.append(b.l.scratch, .{
            .content = .{ .text = t.text[start..pos] },
            .offset = @intCast(start),
            .origin = t.origin,
            .width = width,
            .lead = word.lead,
            .space = collapsible,
            .ascent = m.ascent,
            .descent = m.descent,
            .extent = .{ above - shift, below + shift },
            .shift = shift,
        });
        b.pen += width;
        if (!collapsible) b.has_content = true;
        if (ws.wraps() and (is_space or can_break_after)) b.break_at = b.line.items.len;
    }
    b.pen = snapUp(b.pen);
}

fn splitWord(b: *LineBreaker, t: Inline.Text, start: usize, end: usize, m: Layout.FontMetrics, shift: f32) Allocator.Error!void {
    var pos = start;
    while (pos < end) {
        var next = pos;
        var width: f32 = 0;
        var glyphs: Library.GlyphIterator = .{ .lib = b.l.lib, .style = m.text, .text = t.text[pos..pos] };
        while (next < end) {
            var after = next;
            _ = Library.decode(t.text, &after);
            glyphs.text = t.text[pos..after];
            _ = try glyphs.next();
            const wider = glyphs.x;
            if (wider > b.line_width - b.pen and next > pos) break;
            if (wider > b.line_width - b.pen and b.pen > 0) break;
            width = wider;
            next = after;
        }
        if (next > pos) {
            try b.line.append(b.l.scratch, .{
                .content = .{ .text = t.text[pos..next] },
                .offset = @intCast(pos),
                .origin = t.origin,
                .width = width,
                .ascent = m.ascent,
                .descent = m.descent,
                .extent = .{ m.above - shift, m.below + shift },
                .shift = shift,
            });
            b.pen += width;
            b.has_content = true;
        }
        if (next < end) {
            const before = b.y;
            try b.finishLine(b.line.items.len, false);
            if (next == pos and b.y == before) return;
        }
        pos = next;
    }
}

fn wrapFor(b: *LineBreaker, width: f32) Allocator.Error!void {
    const tolerance = 1.0 / 32.0;
    while (b.pen + width > b.line_width + tolerance) {
        if (!b.has_content) {
            if (b.isMeasuring() != null or b.line_width >= b.width) return;
            b.y = b.floats.next(b.y) orelse return;
            b.startLine();
            continue;
        }
        const at = b.break_at orelse return;
        if (at == 0) return;
        try b.finishLine(at, false);
    }
}

pub fn finishLine(b: *LineBreaker, count: usize, last: bool) Allocator.Error!void {
    const pieces = b.line.items;
    var i = count;
    while (i > 0) {
        i -= 1;
        const p = &pieces[i];
        if (p.space) p.skip = true else if (p.content == .text or p.content == .box) break;
    }
    const is_empty = for (pieces[0..count]) |p| {
        if (!p.skip and p.extent != null) break false;
    } else true;
    if (last and is_empty) {
        for (b.delayed.items) |box| try b.placeFloat(box);
        return;
    }

    var pen = b.indent;
    var above = b.strut.above;
    var below = b.strut.below;
    var tallest: f32 = 0;
    for (pieces[0..count], 0..) |*p, at| {
        if (p.skip) continue;
        p.x = pen;
        if (p.content == .text) {
            const string = &p.content.text;
            for (pieces[at + 1 .. count]) |*q| {
                if (q.skip or q.content != .text or q.origin.node != p.origin.node or q.content.text.ptr != string.ptr + string.len) break;
                string.len += q.content.text.len;
                p.width += q.width;
                q.skip = true;
            }
            p.width = @ceil((p.width - p.lead) * 64 - 0.02) / 64;
        }
        pen += p.width + p.margin[0] + p.margin[1];
        const extent = p.extent orelse continue;
        switch (p.origin.style.vertical_align) {
            .top, .bottom => tallest = @max(tallest, extent[0] + extent[1]),
            else => {
                above = @max(above, extent[0]);
                below = @max(below, extent[1]);
            },
        }
    }
    below = @max(below, tallest - above);
    b.widest = @max(b.widest, pen);
    if (b.isMeasuring() == null) {
        const free = @max(0, b.line_width - pen);
        const left = b.line_x + switch (b.block.text_align) {
            .left => 0,
            .center => snap(free / 2),
            .right => free,
        };
        try b.emit(pieces[0..count], left, left + pen, b.y + above, .{ above, below });
    }
    b.y += above + below;
    b.indent = 0;
    b.finished += 1;
    if (b.finished == b.block.line_clamp and b.block.clip and !last) {
        b.clamped = b.y;
        try b.cutLastLine();
    }

    const rest = pieces.len - count;
    b.has_content = false;
    b.pen = 0;
    for (0..rest) |n| {
        pieces[n] = pieces[count + n];
        const p = pieces[n];
        b.pen += p.width + p.margin[0] + p.margin[1];
        if (!p.space and (p.width != 0 or p.content == .text)) b.has_content = true;
    }
    b.line.shrinkRetainingCapacity(rest);
    b.break_at = null;
    for (b.below.items) |box| try b.placeAbsolute(box, b.x);
    b.below.clearRetainingCapacity();
    const delayed = b.delayed.items;
    b.delayed = .empty;
    for (delayed) |box| try b.placeFloat(box);
    b.startLine();
}

fn emit(b: *LineBreaker, pieces: []const Piece, left: f32, right: f32, baseline: f32, line: [2]f32) Allocator.Error!void {
    const arena = b.l.scratch;
    var pending: std.ArrayList(?usize) = .empty;
    for (b.open.items) |o| {
        const m = try b.l.fontMetrics(o.origin.style);
        try pending.append(arena, try b.elementFragment(o.origin, left, baseline + o.shift, m.ascent, m.descent, false));
    }
    for (pieces) |p| {
        if (p.skip) continue;
        const x = left + p.x + p.margin[0];
        const at = baseline + p.shift;
        switch (p.content) {
            .line_break => if (p.origin.node.data == .element) try b.done.append(arena, .{
                .x = x,
                .baseline = at,
                .width = 0,
                .top = at - p.ascent,
                .height = p.ascent + p.descent,
                .content = .{ .text = "" },
                .origin = p.origin,
            }),
            .open => |cut| {
                const edge = Edges.init(p.origin.style, 0).top;
                try b.open.append(arena, .{ .origin = p.origin, .shift = p.shift, .lean = @round(edge) - edge });
                try pending.append(arena, try b.elementFragment(p.origin, x, at, p.ascent, p.descent, !cut));
            },
            .close => |cut| {
                _ = b.open.pop();
                if (pending.pop().?) |index| {
                    const f = &b.done.items[index];
                    f.width = x + p.width - f.x;
                    f.content.element[1] = !cut;
                }
            },
            .text => |string| if (string.len > 0) try b.done.append(arena, .{
                .x = x,
                .baseline = if (b.open.getLastOrNull()) |o| at + o.lean else at,
                .width = p.width,
                .top = at - p.ascent,
                .height = p.ascent + p.descent,
                .content = .{ .text = string },
                .offset = p.offset,
                .origin = p.origin,
            }),
            .box => |box| {
                const margins = usedMargins(box.style, b.width);
                const top = switch (box.style.vertical_align) {
                    .top => baseline - line[0],
                    .bottom => baseline + line[1] - p.ascent - p.descent,
                    else => at - p.ascent,
                };
                box.x = x + margins[3];
                box.y = top + margins[0];
                b.l.shift(box, b.width);
                try b.done.append(arena, .{
                    .x = box.x,
                    .baseline = baseline,
                    .width = box.width,
                    .top = box.y,
                    .height = box.height,
                    .content = .{ .box = box },
                    .origin = p.origin,
                });
            },
        }
    }
    for (pending.items) |index| if (index) |n| {
        const f = &b.done.items[n];
        f.width = right - f.x;
    };
}

fn elementFragment(b: *LineBreaker, origin: Origin, x: f32, baseline: f32, ascent: f32, descent: f32, first: bool) Allocator.Error!?usize {
    const s = origin.style;
    const edges: Edges = .init(s, 0);
    try b.done.append(b.l.scratch, .{
        .x = x,
        .baseline = baseline,
        .width = 0,
        .top = baseline - ascent - edges.top,
        .height = ascent + descent + edges.top + edges.bottom,
        .content = .{ .element = .{ first, false } },
        .origin = origin,
    });
    return b.done.items.len - 1;
}

fn breaksBetween(earlier: u8, before: u8, after: u8) bool {
    const closes = "!),./:;?]}";
    if (after <= ' ' or after >= 0x7F) return false;
    return switch (before) {
        '-' => if (std.ascii.isDigit(after)) std.ascii.isAlphanumeric(earlier) else after != '$' and std.mem.findScalar(u8, closes, after) == null,
        '?' => after != '"' and after != '\'' and std.mem.findScalar(u8, closes, after) == null,
        '!', '"', '#', '%', '&', ')', '*', '+', ',', '.', ':', ';', '=', '>', '\\', ']', '|', '}', '~' => std.mem.findScalar(u8, "(<[{", after) != null,
        else => false,
    };
}

fn wordEnd(string: []const u8, start: usize, can_break_after: *bool) usize {
    var pos = start;
    while (pos < string.len and string[pos] != ' ' and string[pos] != '\n') {
        const before = pos;
        const cp = Library.decode(string, &pos);
        const at_end = pos >= string.len or string[pos] == ' ' or string[pos] == '\n';
        if (cp < 0x80 and !at_end and breaksBetween(if (before > start) string[before - 1] else 0, @intCast(cp), string[pos])) {
            can_break_after.* = true;
            return pos;
        }
        const ideograph = switch (cp) {
            0x2E80...0x2FFF, 0x3040...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x3FFFF => true,
            else => false,
        };
        if (ideograph or cp == 0x200B) {
            can_break_after.* = true;
            return pos;
        }
    }
    return pos;
}

fn boxBaseline(box: *const Box) ?f32 {
    return switch (box.style.display) {
        .inline_flex, .inline_grid, .flex, .grid => firstBaseline(box),
        else => lastBaseline(box),
    };
}

fn isBaseline(f: *const Fragment) bool {
    return switch (f.content) {
        .text => true,
        .box => |box| !box.isOut() and box.style.float == .none,
        .element => false,
    };
}

fn firstBaseline(box: *const Box) ?f32 {
    for (box.fragments) |f| if (isBaseline(&f)) return f.baseline;
    var top: ?*const Box = null;
    for (box.children) |c| {
        if (c.isOut()) continue;
        if (top) |t| if (c.y >= t.y) continue;
        top = c;
    }
    const first = top orelse return null;
    return first.y + (firstBaseline(first) orelse first.height);
}

fn lastBaseline(box: *const Box) ?f32 {
    var n = box.fragments.len;
    while (n > 0) {
        n -= 1;
        if (isBaseline(&box.fragments[n])) return box.fragments[n].baseline;
    }
    if (box.fragments.len > 0) return box.fragments[box.fragments.len - 1].baseline;
    var i = box.children.len;
    while (i > 0) {
        i -= 1;
        const child = box.children[i];
        if (child.isOut()) continue;
        if (lastBaseline(child)) |b| return b + child.y;
    }
    return null;
}
