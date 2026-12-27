const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const css = @import("../css/style.zig");
const layout = @import("../layout.zig");
const Box = layout.Box;
const Fragment = layout.Fragment;
const Builder = @import("../layout/Builder.zig");
const columns = @import("../layout/columns.zig");
const Slice = columns.Slice;
const sizes = @import("../layout/sizes.zig");
const svg = @import("../image/svg.zig");
const Library = @import("../font/Library.zig");
const Page = @import("../Page.zig");
const Path = @import("../Path.zig");
const Transform = Path.Transform;
const canvas = @import("canvas.zig");
const forms = @import("forms.zig");
const range = @import("range.zig");

pub const Rect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    pub fn join(a: Rect, b: Rect) Rect {
        const x = @min(a.x, b.x);
        const y = @min(a.y, b.y);
        return .{ .x = x, .y = y, .width = @max(a.x + a.width, b.x + b.width) - x, .height = @max(a.y + a.height, b.y + b.height) - y };
    }

    fn moved(r: Rect, x: f32, y: f32) Rect {
        return .{ .x = r.x + x, .y = r.y + y, .width = r.width, .height = r.height };
    }

    fn through(r: Rect, t: Transform) Rect {
        var min: Path.Point = @splat(std.math.inf(f32));
        var max: Path.Point = @splat(-std.math.inf(f32));
        for ([_]Path.Point{ .{ r.x, r.y }, .{ r.x + r.width, r.y }, .{ r.x, r.y + r.height }, .{ r.x + r.width, r.y + r.height } }) |c| {
            const q = t.apply(c);
            for (0..2) |i| {
                min[i] = @min(min[i], q[i]);
                max[i] = @max(max[i], q[i]);
            }
        }
        return .{ .x = min[0], .y = min[1], .width = max[0] - min[0], .height = max[1] - min[1] };
    }
};

pub fn currentStyle(page: *const Page, node: *const Node) ?*const css.Style {
    if (node.style_generation != page.cascade.generation) return null;
    const computed: *const css.Computed = @ptrCast(@alignCast(node.computed orelse return null));
    return computed.style;
}

fn isShown(page: *const Page, node: *const Node) bool {
    var it: ?*const Node = node;
    while (it) |n| : (it = n.flatParent()) {
        if (n.data != .element) continue;
        const style = currentStyle(page, n) orelse return false;
        if (style.display == .none) return false;
    }
    return true;
}

fn prepare(page: *Page, node: *Node) Allocator.Error!bool {
    if (!node.isConnected() or !node.document.has_view) return false;
    try page.ensureLayout();
    return isShown(page, node);
}

pub fn boxOf(page: *Page, node: *Node) Allocator.Error!?*Box {
    if (!try prepare(page, node)) return null;
    return Builder.boxOf(node, page.generation);
}

fn placeIn(page: *const Page, box: *const Box, with_transforms: bool) Transform {
    return placeAt(page, box, 0, with_transforms);
}

fn placeAt(page: *const Page, box: *const Box, y: f32, with_transforms: bool) Transform {
    const s = segmentOf(page, box, with_transforms);
    const holder = s.holder orelse return s.place;
    const at = s.anchor orelse s.top + y;
    const list = holder.columns.?;
    const by = list.list[list.at(at)].move();
    return placeAt(page, holder, at + by[1], with_transforms).compose((Transform{ .e = by[0], .f = by[1] }).compose(s.place));
}

const Segment = struct {
    place: Transform = .{},
    top: f32 = 0,
    anchor: ?f32 = null,
    holder: ?*const Box = null,
};

fn segmentOf(page: *const Page, start: *const Box, with_transforms: bool) Segment {
    var out: Segment = .{};
    var box = start;
    while (true) {
        var own: Transform = .{ .e = box.x, .f = box.y };
        if (box.style.position == .fixed and !hasFixedAncestor(box)) {
            own.e += page.scroll[0];
            own.f += page.scroll[1];
        }
        if (with_transforms and box.style.transform.len > 0) own = own.compose(layout.matrixOf(box.style, box.width, box.height));
        out.place = own.compose(out.place);
        const y = box.y - columns.relativeShift(box)[1];
        out.top += y;
        if (columns.isWhole(box)) out.anchor = y else if (out.anchor) |*a| a.* += y;
        const parent = box.home orelse box.parent orelse return out;
        const s = parent.scrollOf();
        out.place = (Transform{ .e = -s[0], .f = -s[1] }).compose(out.place);
        if (parent.columns != null and box.home == null) {
            out.holder = parent;
            return out;
        }
        box = parent;
    }
}

const Part = struct { rect: Rect, anchor: ?f32 };

fn spread(page: *const Page, a: Allocator, start: *const Box, rect: Rect, anchor: ?f32, with_transforms: bool) Allocator.Error![]const Part {
    var parts: std.ArrayList(Part) = .empty;
    try parts.append(a, .{ .rect = rect, .anchor = anchor });
    var box = start;
    while (true) {
        const s = segmentOf(page, box, with_transforms);
        const holder = s.holder orelse {
            for (parts.items) |*p| p.rect = p.rect.through(s.place);
            return parts.items;
        };
        const list = holder.columns.?;
        var out: std.ArrayList(Part) = .empty;
        for (parts.items) |p| {
            if (s.anchor orelse if (p.anchor) |v| v + s.top else null) |at| {
                const by = list.list[list.at(at)].move();
                try out.append(a, .{ .rect = p.rect.through(s.place).moved(by[0], by[1]), .anchor = at + by[1] });
                continue;
            }
            const top = p.rect.y + s.top;
            const bottom = top + p.rect.height;
            for (list.at(top)..list.list.len) |i| {
                const slice = list.slice(i);
                if (!list.reaches(i, top, bottom)) break;
                const from = @max(top, slice.start);
                const by = list.list[i].move();
                const piece: Rect = .{ .x = p.rect.x, .y = from - s.top, .width = p.rect.width, .height = @max(0, @min(bottom, slice.end) - from) };
                try out.append(a, .{ .rect = piece.through(s.place).moved(by[0], by[1]), .anchor = null });
            }
        }
        parts = out;
        box = holder;
    }
}

fn isInColumns(box: *const Box) bool {
    var it: ?*const Box = box;
    while (it) |b| : (it = b.home orelse b.parent) if (b.home == null) if (b.parent) |p| if (p.columns != null) return true;
    return false;
}

fn partsOf(page: *const Page, a: Allocator, box: *const Box, with_transforms: bool) Allocator.Error![]const Part {
    const whole: Rect = .{ .x = 0, .y = 0, .width = box.width, .height = box.height };
    if (isInColumns(box)) return spread(page, a, box, whole, null, with_transforms);
    const out = try a.alloc(Part, 1);
    out[0] = .{ .rect = whole.through(placeIn(page, box, with_transforms)), .anchor = null };
    return out;
}

fn wholeRect(page: *Page, box: *const Box, with_transforms: bool) Allocator.Error!Rect {
    if (!isInColumns(box)) return (Rect{ .x = 0, .y = 0, .width = box.width, .height = box.height }).through(placeIn(page, box, with_transforms));
    const parts = try partsOf(page, page.scratch.allocator(), box, with_transforms);
    var out = parts[0].rect;
    for (parts[1..]) |p| out = out.join(p.rect);
    return out;
}

fn hasFixedAncestor(box: *const Box) bool {
    var it = box.parent;
    while (it) |p| : (it = p.parent) if (p.style.position == .fixed or p.style.transform.len > 0) return true;
    return false;
}

const Found = struct { fragment: *const Fragment, box: *const Box };

fn containerOf(page: *const Page, node: *Node) ?*Box {
    var it: ?*Node = node.flatParent();
    while (it) |n| : (it = n.flatParent()) if (Builder.boxOf(n, page.generation)) |box| return box;
    return null;
}

fn belongs(fragment: *const Fragment, node: *const Node) bool {
    var it: ?*const Node = fragment.origin.node;
    while (it) |n| : (it = n.flatParent()) if (n == node) return true;
    return false;
}

fn findFragments(a: Allocator, box: *const Box, node: *const Node, out: *std.ArrayList(Found)) Allocator.Error!void {
    for (box.fragments) |*f| if (belongs(f, node)) try out.append(a, .{ .fragment = f, .box = box });
    for (box.children) |c| if (c.node == null) try findFragments(a, c, node, out);
}

fn fragmentsOf(page: *const Page, a: Allocator, node: *Node) Allocator.Error![]const Found {
    var out: std.ArrayList(Found) = .empty;
    if (containerOf(page, node)) |box| try findFragments(a, box, node, &out);
    if (currentStyle(page, node)) |own| {
        var count: usize = 0;
        for (out.items) |f| if (f.fragment.content == .element and f.fragment.origin.node == node and f.fragment.origin.style == own) {
            out.items[count] = f;
            count += 1;
        };
        if (count > 0) return out.items[0..count];
    }
    return out.items;
}

fn fragmentRect(page: *const Page, f: Found, with_transforms: bool) Rect {
    const s = f.box.scrollOf();
    const r: Rect = .{ .x = f.fragment.x - s[0], .y = f.fragment.top - s[1], .width = f.fragment.width, .height = f.fragment.height };
    return r.through(fragmentPlace(page, f, with_transforms));
}

fn fragmentPlace(page: *const Page, f: Found, with_transforms: bool) Transform {
    const middle = f.fragment.top + f.fragment.height / 2;
    const list = f.box.columns orelse return placeAt(page, f.box, middle, with_transforms);
    const by = list.list[list.at(middle)].move();
    return placeAt(page, f.box, middle + by[1], with_transforms).compose(.{ .e = by[0], .f = by[1] });
}

fn svgRoot(node: *Node) ?*Node {
    const e = node.element() orelse return null;
    if (e.namespace != .svg) return null;
    var found: ?*Node = null;
    var it: ?*Node = node.parent;
    while (it) |n| : (it = n.parent) if (n.isTag(.svg)) {
        found = n;
    };
    return found;
}

fn svgPlace(page: *const Page, root: *Node, node: *Node) ?Transform {
    const box = Builder.boxOf(root, page.generation) orelse return null;
    const e = box.borders();
    const s = box.style;
    const left = e[3] + s.padding[3].resolve(box.width);
    const top = e[0] + s.padding[0].resolve(box.width);
    const width = box.width - left - e[1] - s.padding[1].resolve(box.width);
    const height = box.height - top - e[2] - s.padding[2].resolve(box.width);
    const base = placeIn(page, box, true).compose(.{ .e = left, .f = top }).compose(svg.fitOf(root, width, height) orelse return null);
    return base.compose(chain(root, node));
}

fn chain(root: *const Node, node: *const Node) Transform {
    if (node == root) return .{};
    const p = node.parent orelse return svg.placeOf(node);
    return chain(root, p).compose(svg.placeOf(node));
}

pub fn svgMatrix(page: *Page, node: *Node, to_screen: bool) Allocator.Error![6]f64 {
    const root = svgRoot(node) orelse node;
    _ = try prepare(page, node);
    var t: Transform = undefined;
    if (to_screen) {
        t = svgPlace(page, root, node) orelse Transform{};
        t.e -= page.scroll[0];
        t.f -= page.scroll[1];
    } else {
        const box = Builder.boxOf(root, page.generation);
        const fit = if (box) |b| svg.fitOf(root, b.width, b.height) orelse Transform{} else Transform{};
        t = fit.compose(chain(root, node));
    }
    return .{ t.a, t.b, t.c, t.d, t.e, t.f };
}

pub fn layoutRectOf(page: *Page, node: *Node) Allocator.Error!?Rect {
    return anyRect(page, node, false);
}

fn anyRect(page: *Page, node: *Node, with_transforms: bool) Allocator.Error!?Rect {
    if (!try prepare(page, node)) return null;
    if (Builder.boxOf(node, page.generation)) |box| {
        return try wholeRect(page, box, with_transforms);
    }
    if (svgRoot(node)) |root| {
        const t = svgPlace(page, root, node) orelse return null;
        const r = (try svg.bounds(page.engine.lib, node)) orelse return null;
        return (Rect{ .x = r[0], .y = r[1], .width = r[2], .height = r[3] }).through(t);
    }
    var result: ?Rect = null;
    for (try fragmentsOf(page, page.scratch.allocator(), node)) |f| {
        const r = fragmentRect(page, f, with_transforms);
        result = if (result) |x| x.join(r) else r;
    }
    if (result == null) {
        var it = node.flatChildren();
        while (it.next()) |c| if (c.data == .element) if (Builder.boxOf(c, page.generation)) |box| {
            const r = try wholeRect(page, box, with_transforms);
            result = if (result) |x| x.join(r) else r;
        };
    }
    return result;
}

pub fn rectOf(page: *Page, node: *Node) Allocator.Error!?Rect {
    const r = (try anyRect(page, node, true)) orelse return null;
    return r.moved(-page.scroll[0], -page.scroll[1]);
}

pub fn rectsOf(page: *Page, a: Allocator, node: *Node) Allocator.Error![]const Rect {
    var out: std.ArrayList(Rect) = .empty;
    if (!try prepare(page, node)) return out.items;
    if (Builder.boxOf(node, page.generation)) |box| {
        for (try partsOf(page, a, box, true)) |p| try out.append(a, p.rect.moved(-page.scroll[0], -page.scroll[1]));
        return out.items;
    }
    if (svgRoot(node) != null) {
        if (try rectOf(page, node)) |r| try out.append(a, r);
        return out.items;
    }
    for (try fragmentsOf(page, a, node)) |f| {
        const r = fragmentRect(page, f, true).moved(-page.scroll[0], -page.scroll[1]);
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (r.y < last.y + last.height and last.y < r.y + r.height and r.x <= last.x + last.width + 0.5 and r.x + r.width >= last.x) {
                last.* = last.join(r);
                continue;
            }
        }
        try out.append(a, r);
    }
    return out.items;
}

pub fn offsetParent(page: *Page, node: *Node) Allocator.Error!?*Node {
    if (!try prepare(page, node)) return null;
    if (node.isTag(.body) or node.isTag(.html)) return null;
    const own = currentStyle(page, node) orelse return null;
    if (own.position == .fixed) return null;
    var it = node.flatParent();
    while (it) |n| : (it = n.flatParent()) {
        if (n.data != .element) return null;
        if (n.isTag(.body)) return n;
        const s = currentStyle(page, n) orelse continue;
        if (s.position != .static or s.transform.len > 0) return n;
        if (own.position == .static and (n.isTag(.td) or n.isTag(.th) or n.isTag(.table))) return n;
    }
    return null;
}

pub fn offsetPoint(page: *Page, node: *Node) Allocator.Error!?[2]f32 {
    if (Builder.boxOf(node, page.generation)) |box| if (isInColumns(box)) {
        const first = (try partsOf(page, page.scratch.allocator(), box, false))[0].rect;
        return .{ first.x, first.y };
    };
    const r = (try layoutRectOf(page, node)) orelse return null;
    return .{ r.x, r.y };
}

pub fn offsetOrigin(page: *Page, node: *Node) Allocator.Error![2]f32 {
    const parent = (try offsetParent(page, node)) orelse return .{ 0, 0 };
    if (parent.isTag(.body)) {
        const box = Builder.boxOf(parent, page.generation) orelse return .{ 0, 0 };
        if (box.style.position == .static) return .{ 0, 0 };
    }
    const p = (try offsetPoint(page, parent)) orelse return .{ 0, 0 };
    const box = Builder.boxOf(parent, page.generation) orelse return p;
    const e = box.borders();
    const s = box.scrollOf();
    return .{ p[0] + e[3] - s[0], p[1] + e[0] - s[1] };
}

const Hit = struct {
    page: *Page,
    a: Allocator,
    slice: ?Slice = null,

    const Layer = struct { box: *const Box, x: f32, y: f32, z: i32, fixed: bool, slice: ?Slice };

    fn collect(h: *Hit, list: *std.ArrayList(Layer), box: *const Box, x: f32, y: f32, fixed: bool) Allocator.Error!void {
        if (!box.has_layers) return;
        const s = box.scrollOf();
        const all = box.columns orelse return h.collectIn(list, box, x + s[0], y + s[1], fixed);
        const outer = h.slice;
        defer h.slice = outer;
        for (all.extents(box), 0..) |column, i| {
            const at = h.enterColumn(all, column, i, x + s[0], y + s[1], outer) orelse continue;
            try h.collectIn(list, box, at[0], at[1], fixed);
        }
        h.slice = outer;
        for (all.outside.items) |o| try h.visit(list, o, x + s[0], y + s[1], fixed);
    }

    fn collectIn(h: *Hit, list: *std.ArrayList(Layer), box: *const Box, x: f32, y: f32, fixed: bool) Allocator.Error!void {
        for (box.children) |c| if (c.home == null) try h.visit(list, c, x, y, fixed);
        for (box.fragments) |f| if (f.content == .box and f.content.box.home == null) try h.visit(list, f.content.box, x, y, fixed);
    }

    fn enterColumn(h: *Hit, all: *const columns.Columns, column: columns.Column, index: usize, x: f32, y: f32, outer: ?Slice) ?[2]f32 {
        if (outer) |o| if (!o.owns(column.y - y)) return null;
        const by = column.move();
        const at: [2]f32 = .{ x - by[0], y - by[1] };
        const ink = column.ink;
        if (at[0] < ink[0] or at[1] < ink[1] or at[0] > ink[2] or at[1] > ink[3]) return null;
        h.slice = all.slice(index).moved(-at[1]);
        return at;
    }

    fn sliceOf(h: *Hit, box: *const Box, y: f32) bool {
        const outer = h.slice orelse return true;
        const lift = columns.relativeShift(box)[1];
        if (!columns.isWhole(box) and box.style.transform.len == 0) {
            h.slice = outer.moved(lift);
            return true;
        }
        h.slice = null;
        return outer.owns(-y - lift);
    }

    fn sees(h: *const Hit) bool {
        const s = h.slice orelse return true;
        return s.start <= 0 and s.end > 0;
    }

    fn visit(h: *Hit, list: *std.ArrayList(Layer), c: *const Box, x: f32, y: f32, outer_fixed: bool) Allocator.Error!void {
        var cx = x - c.x;
        var cy = y - c.y;
        var fixed = outer_fixed;
        const outer = h.slice;
        defer h.slice = outer;
        if (!h.sliceOf(c, cy)) return;
        if (!c.isLayer()) return h.collect(list, c, cx, cy, fixed);
        if (c.style.position == .fixed and !fixed) {
            cx -= h.page.scroll[0];
            cy -= h.page.scroll[1];
            fixed = true;
        }
        if (c.style.transform.len > 0) {
            const inverse = canvas.invert(layout.matrixOf(c.style, c.width, c.height)) orelse return;
            const at = inverse.apply(.{ cx, cy });
            cx, cy = at;
        }
        try list.append(h.a, .{ .box = c, .x = cx, .y = cy, .z = c.style.z_index orelse 0, .fixed = fixed, .slice = h.slice });
        const s = c.style;
        if (s.z_index == null and s.opacity >= 1 and s.transform.len == 0 and s.position != .fixed) {
            const inside = cx >= 0 and cy >= 0 and cx < c.width and cy < c.height;
            if (!c.clip or inside) try h.collect(list, c, cx, cy, fixed);
        }
    }

    fn stack(h: *Hit, box: *const Box, x: f32, y: f32, fixed: bool, whole: bool) Allocator.Error!?*Node {
        var list: std.ArrayList(Layer) = .empty;
        const inside = x >= 0 and y >= 0 and x < box.width and y < box.height;
        if (whole and (!box.clip or inside)) try h.collect(&list, box, x, y, fixed);
        std.mem.sort(Layer, list.items, {}, struct {
            fn less(_: void, one: Layer, two: Layer) bool {
                return one.z < two.z;
            }
        }.less);
        var i = list.items.len;
        while (i > 0 and list.items[i - 1].z >= 0) {
            i -= 1;
            if (try h.layer(list.items[i])) |n| return n;
        }
        if (try h.flow(box, x, y)) |n| return n;
        while (i > 0) {
            i -= 1;
            if (try h.layer(list.items[i])) |n| return n;
        }
        return null;
    }

    fn layer(h: *Hit, l: Layer) Allocator.Error!?*Node {
        const s = l.box.style;
        const outer = h.slice;
        defer h.slice = outer;
        h.slice = l.slice;
        return h.stack(l.box, l.x, l.y, l.fixed, s.z_index != null or s.opacity < 1 or s.transform.len > 0 or s.position == .fixed);
    }

    fn flow(h: *Hit, box: *const Box, x: f32, y: f32) Allocator.Error!?*Node {
        const inside = x >= 0 and y >= 0 and x < box.width and y < box.height;
        if (box.clip and !inside) return null;
        const scroll = box.scrollOf();
        const ix = x + scroll[0];
        const iy = y + scroll[1];
        if (box.columns) |all| {
            if (try h.columnsIn(box, all, ix, iy)) |n| return n;
        } else if (try h.contents(box, ix, iy)) |n| return n;
        if (!inside or !h.sees() or !accepts(box.style)) return null;
        const node = box.node orelse return null;
        if (box.replaced) |r| if (r.content == .svg) {
            const e = box.borders();
            const left = e[3] + box.style.padding[3].resolve(box.width);
            const top = e[0] + box.style.padding[0].resolve(box.width);
            if (svg.fitOf(node, box.width - left - e[1], box.height - top - e[2])) |fit| {
                if (try svg.hit(h.page.engine.lib, node, fit, x - left, y - top)) |n| return n;
            }
        };
        return node;
    }

    fn columnsIn(h: *Hit, box: *const Box, all: *columns.Columns, x: f32, y: f32) Allocator.Error!?*Node {
        const outer = h.slice;
        defer h.slice = outer;
        var o = all.outside.items.len;
        while (o > 0) {
            o -= 1;
            const c = all.outside.items[o];
            if (!c.isLayer()) if (try h.child(c, x, y)) |n| return n;
        }
        const list = all.extents(box);
        var i = list.len;
        while (i > 0) {
            i -= 1;
            const at = h.enterColumn(all, list[i], i, x, y, outer) orelse continue;
            if (try h.contents(box, at[0], at[1])) |n| return n;
        }
        return null;
    }

    fn child(h: *Hit, c: *const Box, x: f32, y: f32) Allocator.Error!?*Node {
        const outer = h.slice;
        defer h.slice = outer;
        return if (h.sliceOf(c, y - c.y)) h.flow(c, x - c.x, y - c.y) else null;
    }

    fn contents(h: *Hit, box: *const Box, ix: f32, iy: f32) Allocator.Error!?*Node {
        var f = box.fragments.len;
        while (f > 0) {
            f -= 1;
            const fragment = box.fragments[f];
            if (fragment.content == .box) {
                const c = fragment.content.box;
                if (!c.isLayer() and c.home == null) if (try h.child(c, ix, iy)) |n| return n;
            } else if (accepts(fragment.origin.style) and ix >= fragment.x and ix < fragment.x + fragment.width and iy >= fragment.top and iy < fragment.top + fragment.height) {
                if (h.slice) |s| if (!s.owns(fragment.top + fragment.height / 2 - iy)) continue;
                const n = fragment.origin.node;
                return if (n.data == .text) n.flatParent() else n;
            }
        }
        var i = box.children.len;
        while (i > 0) {
            i -= 1;
            const c = box.children[i];
            if (c.isLayer() or c.home != null) continue;
            if (try h.child(c, ix, iy)) |n| return n;
        }
        return null;
    }

    fn accepts(s: *const css.Style) bool {
        return s.visible and s.pointer_events;
    }
};

pub fn hitTest(page: *Page, x: f32, y: f32) Allocator.Error!?*Node {
    try page.ensureLayout();
    if (x < 0 or y < 0 or x >= page.viewport.width or y >= page.viewport.height) return null;
    const root = page.tree.root orelse return null;
    var h: Hit = .{ .page = page, .a = page.scratch.allocator() };
    return (try h.stack(root, x + page.scroll[0] - root.x, y + page.scroll[1] - root.y, false, true)) orelse root.node;
}

pub fn processedOffset(node: *const Node, style: *const css.Style, raw: usize, to_processed: bool) usize {
    const text = switch (node.data) {
        .text => |t| t.items,
        else => return raw,
    };
    const ws = style.white_space;
    if (!ws.collapses()) return raw;
    var after_space = node.dirty.lead;
    var out: usize = 0;
    for (text, 0..) |c, i| {
        if (to_processed) {
            if (i >= raw) return out;
        } else if (out >= raw and !(after_space and std.ascii.isWhitespace(c))) return i;
        if (std.ascii.isWhitespace(c)) {
            if (c == '\n' and ws.keepsNewlines()) {
                if (out > 0 and after_space) out -= 0;
                out += 1;
                after_space = true;
            } else {
                if (!after_space) out += 1;
                after_space = true;
            }
        } else {
            out += 1;
            after_space = false;
        }
    }
    return if (to_processed) out else text.len;
}

pub fn caretRect(page: *Page, p: range.Point) Allocator.Error!?Rect {
    if (!try prepare(page, p.node)) return null;
    const a = page.scratch.allocator();
    if (p.node.data != .text) {
        if (range.childAt(p.node, p.offset)) |c| if (c.data == .text) return caretRect(page, .{ .node = c, .offset = 0 }) else if (try rectOf(page, c)) |r| return .{ .x = r.x, .y = r.y, .width = 0, .height = r.height };
        if (p.offset > 0) if (range.childAt(p.node, p.offset - 1)) |c| {
            if (c.data == .text) return caretRect(page, .{ .node = c, .offset = range.length(c) });
            if (try rectOf(page, c)) |r| return .{ .x = r.x + r.width, .y = r.y, .width = 0, .height = r.height };
        };
        const r = (try rectOf(page, p.node)) orelse return null;
        const box = Builder.boxOf(p.node, page.generation) orelse return .{ .x = r.x, .y = r.y, .width = 0, .height = r.height };
        const e = box.borders();
        const s = box.style;
        return .{ .x = r.x + e[3] + s.padding[3].resolve(box.width), .y = r.y + e[0] + s.padding[0].resolve(box.width), .width = 0, .height = s.font_size * 1.2 };
    }
    const found = try fragmentsOf(page, a, p.node);
    if (found.len == 0) return null;
    const bytes = forms.byteOffset(p.node.data.text.items, p.offset);
    var best: ?Found = null;
    var at: usize = 0;
    for (found) |f| if (f.fragment.content == .text) {
        const offset = processedOffset(p.node, f.fragment.origin.style, bytes, true);
        if (!isNearer(f.fragment, if (best) |x| x.fragment else null, offset)) continue;
        best = f;
        at = offset;
    };
    return inFragment(page, best orelse found[0], at);
}

pub fn isRightToLeft(page: *Page, node: *Node) Allocator.Error!bool {
    var it: ?*Node = node;
    while (it) |n| : (it = n.flatParent()) if (n.data == .element) {
        const computed = (try page.computedStyle(n)) orelse continue;
        if (computed.style.display != .@"inline") return computed.style.is_rtl;
    };
    return false;
}

fn isNearer(f: *const Fragment, best: ?*const Fragment, offset: usize) bool {
    if (offset < f.offset) return false;
    const other = best orelse return true;
    const later, const earlier = if (f.offset > other.offset) .{ f, other } else .{ other, f };
    const is_edge = later.offset == offset and earlier.offset + earlier.content.text.len == offset and earlier.baseline == later.baseline;
    return f == if (is_edge and earlier.level < later.level) earlier else later;
}

fn inFragment(page: *Page, f: Found, offset: usize) Allocator.Error!?Rect {
    if (f.fragment.content != .text) return null;
    const string = f.fragment.content.text;
    const inside = @min(string.len, offset -| f.fragment.offset);
    const lib = page.engine.lib;
    const width = try Library.Text.caret(lib, try f.fragment.textStyle(lib), string, inside);
    const s = f.box.scrollOf();
    const r: Rect = .{ .x = f.fragment.x + width - s[0], .y = f.fragment.top - s[1], .width = 0, .height = f.fragment.height };
    return r.through(fragmentPlace(page, f, true)).moved(-page.scroll[0], -page.scroll[1]);
}

pub fn fieldCaret(page: *Page, node: *Node, offset: usize) Allocator.Error!?Rect {
    const box = (try boxOf(page, node)) orelse return null;
    var best: ?Found = null;
    for (box.fragments) |*f| if (f.content == .text) {
        if (best) |x| if (!isNearer(f, x.fragment, offset)) continue;
        best = .{ .fragment = f, .box = box };
    };
    return inFragment(page, best orelse return null, offset);
}

pub fn fieldRects(page: *Page, a: Allocator, node: *Node, from: usize, to: usize) Allocator.Error![]const Rect {
    var out: std.ArrayList(Rect) = .empty;
    const box = (try boxOf(page, node)) orelse return out.items;
    for (box.fragments) |*f| if (f.content == .text) {
        if (to <= f.offset or from >= f.offset + f.content.text.len) continue;
        const found: Found = .{ .fragment = f, .box = box };
        const left = (try inFragment(page, found, from)) orelse continue;
        const right = (try inFragment(page, found, to)) orelse continue;
        try out.append(a, left.join(right));
    };
    return out.items;
}

pub fn rectsOfRange(page: *Page, a: Allocator, r: *const range.Range) Allocator.Error![]const Rect {
    var out: std.ArrayList(Rect) = .empty;
    if (!try prepare(page, r.start.node)) return out.items;
    if (r.isCollapsed()) {
        if (r.start.node.data == .text) if (try caretRect(page, r.start)) |c| try out.append(a, c);
        return out.items;
    }
    const top = r.start.node.document.root;
    var it: ?*Node = if (r.start.node.data == .text) r.start.node else range.childAt(r.start.node, r.start.offset) orelse r.start.node.followingSkippingChildren(top);
    while (it) |n| : (it = n.following(top)) {
        const at = range.order(.{ .node = n, .offset = 0 }, r.end);
        if (at == .gt or (at == .eq and n.data != .text)) break;
        if (n.data == .text) {
            const from = if (n == r.start.node) r.start.offset else 0;
            const to = if (n == r.end.node) r.end.offset else range.length(n);
            for (try fragmentsOf(page, a, n)) |f| if (f.fragment.content == .text) {
                const style = f.fragment.origin.style;
                const first = processedOffset(n, style, forms.byteOffset(n.data.text.items, from), true);
                const last = processedOffset(n, style, forms.byteOffset(n.data.text.items, to), true);
                const end = f.fragment.offset + f.fragment.content.text.len;
                if (last <= f.fragment.offset or first >= end) continue;
                const left = (try inFragment(page, f, first)) orelse continue;
                const right = (try inFragment(page, f, last)) orelse continue;
                try out.append(a, left.join(right));
            };
        } else if (n.data == .element and n.parent != null and range.order(.{ .node = n.parent.?, .offset = range.indexOf(n) + 1 }, r.end) != .gt) {
            if (Builder.boxOf(n, page.generation)) |_| if (try rectOf(page, n)) |x| try out.append(a, x);
        }
    }
    return out.items;
}

pub fn pointAt(page: *Page, x: f32, y: f32) Allocator.Error!?range.Point {
    const node = (try hitTest(page, x, y)) orelse return null;
    const a = page.scratch.allocator();
    var container: ?*Node = node;
    while (container) |n| : (container = n.flatParent()) if (Builder.boxOf(n, page.generation) != null) break;
    const top = container orelse return null;
    var best: ?Found = null;
    var best_distance: f32 = std.math.inf(f32);
    var it: ?*Node = top;
    while (it) |n| : (it = n.following(top)) if (n.data == .text) {
        for (try fragmentsOf(page, a, n)) |f| if (f.fragment.content == .text) {
            const r = fragmentRect(page, f, true).moved(-page.scroll[0], -page.scroll[1]);
            const dy = @max(0, @max(r.y - y, y - r.y - r.height));
            const dx = @max(0, @max(r.x - x, x - r.x - r.width));
            const distance = dy * 1000 + dx;
            if (distance < best_distance) {
                best_distance = distance;
                best = f;
            }
        };
    };
    const f = best orelse return .{ .node = top, .offset = 0 };
    const at = try offsetIn(page, f, x);
    const n = f.fragment.origin.node;
    const raw = processedOffset(n, f.fragment.origin.style, at, false);
    return .{ .node = n, .offset = @intCast(forms.unitOffset(n.data.text.items, raw)) };
}

fn offsetIn(page: *Page, f: Found, x: f32) Allocator.Error!usize {
    const string = f.fragment.content.text;
    const lib = page.engine.lib;
    const style = try f.fragment.textStyle(lib);
    const left = fragmentRect(page, f, true).x - page.scroll[0];
    return f.fragment.offset + try Library.Text.offsetAt(lib, style, string, x - left);
}

pub fn fieldOffsetAt(page: *Page, node: *Node, x: f32, y: f32) Allocator.Error!usize {
    const box = (try boxOf(page, node)) orelse return 0;
    var best: ?Found = null;
    for (box.fragments) |*f| if (f.content == .text) {
        const found: Found = .{ .fragment = f, .box = box };
        const r = fragmentRect(page, found, true).moved(-page.scroll[0], -page.scroll[1]);
        if (best != null and y < r.y) break;
        best = found;
    };
    return offsetIn(page, best orelse return 0, x);
}
