const std = @import("std");
const Allocator = std.mem.Allocator;
const LineBreaker = @import("LineBreaker.zig");
const Piece = LineBreaker.Piece;
const bidi = @import("bidi.zig");

const Element = struct {
    piece: Piece,
    parent: ?u32,
    depth: u32,
    edges: [2]?Edge = .{ null, null },
    is_empty: bool = true,
    fragments: u32 = 0,
    seen: u32 = 0,

    const Edge = struct { width: f32, margin: f32 };

    fn setEdge(e: *Element, p: Piece, is_start: bool) void {
        const cut = if (is_start) p.content.open else p.content.close;
        if (cut) return;
        const is_left = is_start != p.origin.style.is_rtl;
        e.edges[@intFromBool(!is_left)] = .{ .width = p.width, .margin = p.margin[0] + p.margin[1] };
    }
};

const Atom = struct { piece: ?Piece, element: ?u32, level: u8 };

pub fn isNeeded(b: *const LineBreaker, pieces: []const Piece) bool {
    if (b.is_rtl) return true;
    for (pieces) |p| {
        if (p.level & 1 == 1) return true;
        if ((p.content == .open or p.content == .close) and p.origin.style.is_rtl) return true;
    }
    return false;
}

const Line = struct {
    arena: Allocator,
    base: u8,
    elements: std.ArrayList(Element) = .empty,
    atoms: std.ArrayList(Atom) = .empty,
    current: ?u32 = null,
    out: std.ArrayList(Piece) = .empty,

    fn open(l: *Line, p: Piece) Allocator.Error!void {
        const depth = if (l.current) |c| l.elements.items[c].depth + 1 else 0;
        try l.elements.append(l.arena, .{ .piece = p, .parent = l.current, .depth = depth });
        l.current = @intCast(l.elements.items.len - 1);
        l.elements.items[l.current.?].setEdge(p, true);
    }

    fn close(l: *Line, p: Piece) Allocator.Error!void {
        const e = &l.elements.items[l.current orelse return];
        e.setEdge(p, false);
        if (e.is_empty) try l.add(null, if (l.atoms.getLastOrNull()) |a| a.level else l.base);
        l.current = e.parent;
    }

    fn add(l: *Line, piece: ?Piece, level: u8) Allocator.Error!void {
        try l.atoms.append(l.arena, .{ .piece = piece, .element = l.current, .level = level });
        var it = l.current;
        while (it) |i| : (it = l.elements.items[i].parent) {
            if (!l.elements.items[i].is_empty) break;
            l.elements.items[i].is_empty = false;
        }
    }

    fn resetTrailing(l: *Line) void {
        var i = l.atoms.items.len;
        while (i > 0) {
            i -= 1;
            const a = &l.atoms.items[i];
            const p = a.piece orelse continue;
            switch (p.content) {
                .line_break => {},
                .text => |t| if (std.mem.findNone(u8, t, " ") != null) return,
                else => return,
            }
            a.level = l.base;
        }
    }

    fn shared(l: *const Line, first: ?u32, second: ?u32) ?u32 {
        var a = first;
        var b = second;
        while (a != b) {
            const x = a orelse return null;
            const y = b orelse return null;
            const deep = l.elements.items[x].depth;
            const other = l.elements.items[y].depth;
            if (deep >= other) a = l.elements.items[x].parent;
            if (other >= deep) b = l.elements.items[y].parent;
        }
        return a;
    }

    fn walk(l: *Line, order: []const u32, counting: bool) Allocator.Error!void {
        var at: ?u32 = null;
        for (order) |i| {
            const atom = l.atoms.items[i];
            const common = l.shared(at, atom.element);
            if (!counting) try l.leave(at, common);
            try l.enter(atom.element, common, counting);
            if (!counting) if (atom.piece) |p| try l.out.append(l.arena, p);
            at = atom.element;
        }
        if (!counting) try l.leave(at, null);
    }

    fn leave(l: *Line, from: ?u32, to: ?u32) Allocator.Error!void {
        var it = from;
        while (it != to) {
            const e = &l.elements.items[it.?];
            try l.edge(e, false, if (e.seen == e.fragments) e.edges[1] else null);
            it = e.parent;
        }
    }

    fn enter(l: *Line, wanted: ?u32, from: ?u32, counting: bool) Allocator.Error!void {
        const start = l.out.items.len;
        var it = wanted;
        while (it != from) {
            const e = &l.elements.items[it.?];
            it = e.parent;
            if (counting) {
                e.fragments += 1;
                continue;
            }
            e.seen += 1;
            try l.edge(e, true, if (e.seen == 1) e.edges[0] else null);
        }
        std.mem.reverse(Piece, l.out.items[start..]);
    }

    fn edge(l: *Line, e: *const Element, is_open: bool, known: ?Element.Edge) Allocator.Error!void {
        var p = e.piece;
        p.width = if (known) |k| k.width else 0;
        const margin = if (known) |k| k.margin else 0;
        p.margin = if (is_open) .{ margin, 0 } else .{ 0, margin };
        p.content = if (is_open) .{ .open = known == null } else .{ .close = known == null };
        try l.out.append(l.arena, p);
    }
};

pub fn arrange(b: *LineBreaker, pieces: []const Piece) Allocator.Error![]Piece {
    const arena = b.l.scratch;
    var l: Line = .{ .arena = arena, .base = @intFromBool(b.is_rtl) };
    for (b.open.items) |o| {
        const m = try b.l.fontMetrics(o.origin.style);
        try l.open(.{ .content = .{ .open = true }, .origin = o.origin, .width = 0, .extent = null, .shift = o.shift, .ascent = m.ascent, .descent = m.descent });
    }
    for (pieces) |p| {
        if (p.skip) continue;
        switch (p.content) {
            .open => try l.open(p),
            .close => try l.close(p),
            else => try l.add(p, p.level),
        }
    }
    while (l.current) |i| {
        if (l.elements.items[i].is_empty) try l.add(null, l.base);
        l.current = l.elements.items[i].parent;
    }
    l.resetTrailing();
    const levels = try arena.alloc(u8, l.atoms.items.len);
    for (levels, l.atoms.items) |*level, a| level.* = a.level;
    const order = try arena.alloc(u32, levels.len);
    bidi.reorder(levels, order);
    try l.walk(order, true);
    try l.walk(order, false);
    return l.out.items;
}
