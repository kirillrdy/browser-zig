const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("../Canvas.zig");
const Path = @import("../Path.zig");
const Rasterizer = @import("../Rasterizer.zig");
const Stroker = @import("../Stroker.zig");
const Node = @import("../dom.zig").Node;
const css = @import("../css/style.zig");
const Library = @import("../font/Library.zig");
const sizes = @import("../layout/sizes.zig");
const web_canvas = @import("../web/canvas.zig");
const Transform = Path.Transform;

pub const Size = struct { width: ?f32 = null, height: ?f32 = null, ratio: ?f32 = null };

pub fn naturalSize(root: *const Node) Size {
    var size: Size = .{ .width = dimension(root, "width"), .height = dimension(root, "height") };
    if (size.width != null and size.height != null and size.height.? > 0) {
        size.ratio = size.width.? / size.height.?;
    } else if (viewBox(root)) |v| {
        size.ratio = v[2] / v[3];
    }
    return size;
}

fn dimension(node: *const Node, name: []const u8) ?f32 {
    const text = node.attr(name) orelse return null;
    if (std.mem.endsWith(u8, text, "%")) return null;
    var numbers: Numbers = .{ .text = text };
    return numbers.next();
}

fn viewBox(root: *const Node) ?[4]f32 {
    var numbers: Numbers = .{ .text = root.attr("viewBox") orelse return null };
    var v: [4]f32 = undefined;
    for (&v) |*x| x.* = numbers.next() orelse return null;
    return if (v[2] > 0 and v[3] > 0) v else null;
}

pub fn fitOf(root: *const Node, width: f32, height: f32) ?Transform {
    const natural = naturalSize(root);
    const box = viewBox(root) orelse [4]f32{ 0, 0, natural.width orelse width, natural.height orelse height };
    if (box[2] <= 0 or box[3] <= 0) return null;
    if (viewBox(root) == null) return .{};
    var sx = width / box[2];
    var sy = height / box[3];
    if (!std.mem.startsWith(u8, root.attr("preserveAspectRatio") orelse "", "none")) {
        sx = @min(sx, sy);
        sy = sx;
    }
    return .{
        .a = sx,
        .d = sy,
        .e = (width - box[2] * sx) / 2 - box[0] * sx,
        .f = (height - box[3] * sy) / 2 - box[1] * sy,
    };
}

pub fn draw(
    lib: *Library,
    canvas: *Canvas,
    root: *const Node,
    size: [2]f32,
    x: f32,
    y: f32,
    device_width: f32,
    device_height: f32,
    invert: bool,
) Allocator.Error!void {
    const width, const height = size;
    if (!(width > 0 and height > 0 and device_width > 0 and device_height > 0)) return;
    const fit = fitOf(root, width, height) orelse return;
    const place: Transform = .{ .a = device_width / width, .d = device_height / height, .e = x, .f = y };
    const base = place.compose(fit);
    const saved = canvas.clip;
    defer canvas.clip = saved;
    const overflows = if (styleOf(root)) |s| s.overflow[0] == .visible and s.display != .@"inline" else false;
    if (!overflows) canvas.clip = canvas.clip.intersect(.{ .left = Canvas.snap(x), .top = Canvas.snap(y), .right = Canvas.snap(x + device_width), .bottom = Canvas.snap(y + device_height) });
    if (canvas.clip.isEmpty()) return;
    var d: Drawing = .{ .canvas = canvas, .lib = lib, .path = .{ .gpa = lib.gpa }, .invert = invert, .root = root };
    defer d.path.deinit();
    try d.children(root, base, 1);
}

fn styleOf(node: *const Node) ?*const css.Style {
    const computed: *const css.Computed = @ptrCast(@alignCast(node.computed orelse return null));
    return computed.style;
}

const Shape = enum { path, polygon, polyline, line, rect, circle, ellipse };

fn trace(p: *Path, node: *const Node, kind: Shape) Allocator.Error!void {
    switch (kind) {
        .path => try parsePath(p, node.attr("d") orelse return),
        .polygon, .polyline => {
            var numbers: Numbers = .{ .text = node.attr("points") orelse return };
            var first = true;
            while (numbers.point()) |at| {
                if (first) try p.moveTo(at) else try p.lineTo(at);
                first = false;
            }
            if (kind == .polygon) try p.close();
        },
        .line => {
            try p.moveTo(.{ number(node, "x1"), number(node, "y1") });
            try p.lineTo(.{ number(node, "x2"), number(node, "y2") });
        },
        .rect => {
            const x = number(node, "x");
            const y = number(node, "y");
            const r = if (node.attr("rx") != null) number(node, "rx") else number(node, "ry");
            const width = side(node, "width");
            const height = side(node, "height");
            if (width <= 0 or height <= 0) return;
            try p.roundedRect(x, y, x + width, y + height, @splat(@max(0, r)));
        },
        .circle, .ellipse => {
            const rx = number(node, if (kind == .circle) "r" else "rx");
            const ry = number(node, if (kind == .circle) "r" else "ry");
            if (rx <= 0 or ry <= 0) return;
            try p.ellipse(.{ number(node, "cx"), number(node, "cy") }, rx, ry);
        },
    }
}

fn side(node: *const Node, name: []const u8) f32 {
    const text = node.attr(name) orelse return 0;
    if (!std.mem.endsWith(u8, text, "%")) return number(node, name);
    var it = node.parent;
    while (it) |n| : (it = n.parent) if (n.isTag(.svg)) {
        const share = number(node, name) / 100;
        const axis: usize = if (std.mem.eql(u8, name, "width")) 0 else 1;
        if (viewBox(n)) |v| return share * v[2 + axis];
        const size = naturalSize(n);
        return share * ((if (axis == 0) size.width else size.height) orelse 0);
    };
    return 0;
}

fn viewSize(node: *const Node) [2]f32 {
    var it = node.parent;
    while (it) |n| : (it = n.parent) if (n.isTag(.svg)) {
        if (viewBox(n)) |v| return .{ v[2], v[3] };
        const size = naturalSize(n);
        return .{ size.width orelse 0, size.height orelse 0 };
    };
    return .{ 0, 0 };
}

fn inheritedAttr(nodes: []const *const Node, name: []const u8) ?[]const u8 {
    for (nodes) |n| if (n.attr(name)) |v| return v;
    return null;
}

fn measure(nodes: []const *const Node, name: []const u8, default: f32, whole: f32) f32 {
    var numbers: Numbers = .{ .text = inheritedAttr(nodes, name) orelse return default * whole };
    const v = numbers.next() orelse return default * whole;
    return if (std.mem.startsWith(u8, numbers.text[numbers.pos..], "%")) v / 100 * whole else v;
}

pub fn placeOf(node: *const Node) Transform {
    var t: Transform = if (node.attr("transform")) |text| parseTransform(text) else .{};
    if (styleOf(node)) |s| if (s.transform.len > 0) {
        t = .{};
        for (s.transform) |op| t = t.compose(switch (op) {
            .translate => |v| .{ .e = v[0].resolve(0), .f = v[1].resolve(0) },
            .matrix => |m| .{ .a = m[0], .b = m[1], .c = m[2], .d = m[3], .e = m[4], .f = m[5] },
        });
    };
    return t;
}

pub fn bounds(lib: *Library, node: *const Node) Allocator.Error!?[4]f32 {
    var path: Path = .{ .gpa = lib.gpa };
    defer path.deinit();
    try gather(lib, &path, node, .{}, true);
    if (path.points.items.len == 0) return null;
    var min: Path.Point = @splat(std.math.inf(f32));
    var max: Path.Point = @splat(-std.math.inf(f32));
    for (path.points.items) |q| for (0..2) |i| {
        min[i] = @min(min[i], q[i]);
        max[i] = @max(max[i], q[i]);
    };
    return .{ min[0], min[1], max[0] - min[0], max[1] - min[1] };
}

fn gather(lib: *Library, out: *Path, node: *const Node, outer: Transform, is_top: bool) Allocator.Error!void {
    const e = node.element() orelse return;
    if (styleOf(node)) |s| if (s.display == .none) return;
    const t = if (is_top) outer else outer.compose(placeOf(node));
    if (std.meta.stringToEnum(Shape, e.name)) |kind| {
        var own: Path = .{ .gpa = lib.gpa };
        defer own.deinit();
        try trace(&own, node, kind);
        for (own.points.items) |*q| q.* = t.apply(q.*);
        if (own.points.items.len == 0) return;
        try out.verbs.appendSlice(lib.gpa, own.verbs.items);
        try out.points.appendSlice(lib.gpa, own.points.items);
        return;
    }
    if (std.mem.eql(u8, e.name, "text") or std.mem.eql(u8, e.name, "tspan")) {
        var runs: Runs = .{ .lib = lib };
        defer runs.list.deinit(lib.gpa);
        try runs.collect(node);
        for (runs.list.items) |r| {
            const style = try sizes.textStyle(lib, r.style);
            const font = style.face.font();
            const scale = style.face.scale(style.size);
            const top = r.y - @round(font.ascent * scale);
            const bottom = r.y + @round(font.descent * scale);
            try out.moveTo(t.apply(.{ r.x, top }));
            for ([_]Path.Point{ .{ r.x + r.width, top }, .{ r.x + r.width, bottom }, .{ r.x, bottom } }) |q| try out.lineTo(t.apply(q));
        }
        return;
    }
    if (isHidden(e.name)) return;
    var child = node.first_child;
    while (child) |c| : (child = c.next) try gather(lib, out, c, t, false);
}

fn isHidden(name: []const u8) bool {
    for ([_][]const u8{ "defs", "clipPath", "mask", "pattern", "symbol", "linearGradient", "radialGradient", "title", "desc", "style", "script", "marker", "filter", "metadata" }) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

pub fn lengthOf(gpa: Allocator, node: *const Node) Allocator.Error!f32 {
    const kind = std.meta.stringToEnum(Shape, (node.element() orelse return 0).name) orelse return 0;
    var path: Path = .{ .gpa = gpa };
    defer path.deinit();
    try trace(&path, node, kind);
    var total: f32 = 0;
    var it = path.iterator();
    while (it.next()) |segment| {
        const steps = 16;
        var previous = switch (segment) {
            inline else => |s| s[0],
        };
        for (1..steps + 1) |i| {
            const k = @as(f32, @floatFromInt(i)) / steps;
            const j = 1 - k;
            const q: Path.Point = switch (segment) {
                .line => |s| .{ s[0][0] * j + s[1][0] * k, s[0][1] * j + s[1][1] * k },
                .quad => |s| .{ s[0][0] * j * j + 2 * s[1][0] * j * k + s[2][0] * k * k, s[0][1] * j * j + 2 * s[1][1] * j * k + s[2][1] * k * k },
                .cubic => |s| .{
                    s[0][0] * j * j * j + 3 * s[1][0] * j * j * k + 3 * s[2][0] * j * k * k + s[3][0] * k * k * k,
                    s[0][1] * j * j * j + 3 * s[1][1] * j * j * k + 3 * s[2][1] * j * k * k + s[3][1] * k * k * k,
                },
            };
            const dx = q[0] - previous[0];
            const dy = q[1] - previous[1];
            total += @sqrt(dx * dx + dy * dy);
            previous = q;
        }
    }
    return total;
}

pub fn hit(lib: *Library, node: *Node, outer: Transform, x: f32, y: f32) Allocator.Error!?*Node {
    var child = node.last_child;
    while (child) |c| : (child = c.prev) {
        const e = c.element() orelse continue;
        const s = styleOf(c) orelse continue;
        if (s.display == .none or isHidden(e.name)) continue;
        const t = outer.compose(placeOf(c));
        if (std.meta.stringToEnum(Shape, e.name)) |kind| {
            if (!s.visible or !s.pointer_events) continue;
            var path: Path = .{ .gpa = lib.gpa, .transform = t };
            defer path.deinit();
            try trace(&path, c, kind);
            if (s.fill != .none and try path.contains(.{ x, y })) return c;
            if (s.stroke != .none and s.stroke_width > 0) {
                var outline: Path = .{ .gpa = lib.gpa, .transform = t };
                defer outline.deinit();
                try Stroker.stroke(&outline, &path, s.stroke_width);
                if (try outline.contains(.{ x, y })) return c;
            }
            continue;
        }
        if (std.mem.eql(u8, e.name, "text")) {
            if (!s.visible or !s.pointer_events) continue;
            const r = (try bounds(lib, c)) orelse continue;
            const inverse = web_canvas.invert(t) orelse continue;
            const at = inverse.apply(.{ x, y });
            if (at[0] >= r[0] and at[0] < r[0] + r[2] and at[1] >= r[1] and at[1] < r[1] + r[3]) return c;
            continue;
        }
        if (try hit(lib, c, t, x, y)) |n| return n;
    }
    return null;
}

const Run = struct { text: []const u8, x: f32, y: f32, width: f32, style: *const css.Style, is_rtl: bool = false };

const Runs = struct {
    lib: *Library,
    list: std.ArrayList(Run) = .empty,
    x: f32 = 0,
    y: f32 = 0,
    chunk: usize = 0,

    fn collect(r: *Runs, node: *const Node) Allocator.Error!void {
        try r.walk(node);
        r.endChunk(node);
    }

    fn walk(r: *Runs, node: *const Node) Allocator.Error!void {
        const style = styleOf(node) orelse return;
        if (style.display == .none) return;
        const em = style.font_size;
        if (node.attr("x") != null or node.attr("y") != null) {
            r.endChunk(node);
            if (node.attr("x") != null) r.x = coordinate(node, "x", em);
            if (node.attr("y") != null) r.y = coordinate(node, "y", em);
        }
        r.x += coordinate(node, "dx", em);
        r.y += coordinate(node, "dy", em);
        var child = node.first_child;
        while (child) |c| : (child = c.next) switch (c.data) {
            .text => |t| {
                const text = std.mem.trim(u8, t.items, "\t\r\n");
                if (text.len == 0) continue;
                const face = try sizes.textStyle(r.lib, style);
                var arena: std.heap.ArenaAllocator = .init(r.lib.gpa);
                defer arena.deinit();
                const parts = try Library.Text.line(r.lib, arena.allocator(), face, text, @intFromBool(style.is_rtl));
                for (parts) |p| try r.list.append(r.lib.gpa, .{ .text = p.text, .x = r.x + p.x, .y = r.y + baselineOffset(style, face), .width = p.width, .style = style, .is_rtl = p.style.is_rtl });
                r.x += Library.Text.widthOf(parts);
            },
            .element => |e| if (std.mem.eql(u8, e.name, "tspan") or std.mem.eql(u8, e.name, "a") or std.mem.eql(u8, e.name, "textPath")) try r.walk(c),
            else => {},
        };
    }

    fn endChunk(r: *Runs, node: *const Node) void {
        defer r.chunk = r.list.items.len;
        const runs = r.list.items[r.chunk..];
        if (runs.len == 0) return;
        _ = node;
        const last = runs[runs.len - 1];
        const total = last.x + last.width - runs[0].x;
        const shift: f32 = switch (runs[0].style.text_anchor) {
            .start => if (runs[0].style.is_rtl) -total else 0,
            .middle => -total / 2,
            .end => if (runs[0].style.is_rtl) 0 else -total,
        };
        for (runs) |*run| run.x += shift;
    }

    fn baselineOffset(s: *const css.Style, style: Library.TextStyle) f32 {
        const font = style.face.font();
        const scale = style.face.scale(style.size);
        return switch (s.dominant_baseline) {
            .auto, .alphabetic => 0,
            .middle => font.x_height * scale / 2,
            .central, .mathematical => (font.ascent - font.descent) * scale / 2,
            .hanging, .text_before_edge => font.ascent * scale,
            .text_after_edge, .ideographic => -font.descent * scale,
        };
    }
};

fn coordinate(node: *const Node, name: []const u8, em: f32) f32 {
    var numbers: Numbers = .{ .text = node.attr(name) orelse return 0 };
    const v = numbers.next() orelse return 0;
    return if (std.mem.startsWith(u8, numbers.text[numbers.pos..], "em")) v * em else v;
}

const Drawing = struct {
    canvas: *Canvas,
    lib: *Library,
    path: Path,
    invert: bool,
    root: *const Node,
    depth: u8 = 0,

    fn children(d: *Drawing, node: *const Node, transform: Transform, opacity: f32) Allocator.Error!void {
        var child = node.first_child;
        while (child) |c| : (child = c.next) if (c.data == .element) try d.element(c, transform, opacity);
    }

    fn element(d: *Drawing, node: *const Node, outer: Transform, outer_opacity: f32) Allocator.Error!void {
        const style = styleOf(node) orelse return;
        if (style.display == .none) return;
        const name = node.element().?.name;
        const opacity = outer_opacity * style.opacity;
        if (opacity <= 0) return;
        const transform = outer.compose(placeOf(node));
        const saved = d.canvas.clip;
        defer d.canvas.clip = saved;
        if (node.attr("clip-path")) |reference| try d.clipTo(reference, transform);
        const mask: ?Rasterizer.Mask = if (style.mask) |id| try d.maskOf(id, node, transform) else null;
        defer if (mask) |m| m.deinit(d.lib.gpa);
        if (d.canvas.clip.isEmpty()) return;
        const kept: Canvas.Kept = if (mask != null) try d.canvas.keep(d.lib.gpa, d.canvas.clip) else .{ .area = .empty, .pixels = &.{} };
        defer d.lib.gpa.free(kept.pixels);
        defer if (mask) |m| kept.restore(d.canvas, m, true);
        const kind = std.meta.stringToEnum(Shape, name) orelse {
            const Group = enum { g, a, svg, text, @"switch" };
            switch (std.meta.stringToEnum(Group, name) orelse return) {
                .g, .a, .@"switch" => return d.children(node, transform, opacity),
                .svg => {
                    const x = number(node, "x");
                    const y = number(node, "y");
                    const size = naturalSize(node);
                    const width = size.width orelse side(node, "width");
                    const height = size.height orelse side(node, "height");
                    const fit = fitOf(node, width, height) orelse return;
                    return d.children(node, transform.compose(.{ .e = x, .f = y }).compose(fit), opacity);
                },
                .text => return d.text(node, transform, opacity),
            }
        };
        if (!style.visible) return;

        const p = &d.path;
        p.* = .{ .gpa = p.gpa, .verbs = p.verbs, .points = p.points, .transform = transform };
        p.clear();
        try trace(p, node, kind);
        if (p.points.items.len == 0) return;
        try d.pour(p, if (style.fill_evenodd) .evenodd else .nonzero, node, style, style.fill, style.fill_opacity * opacity);
        if (style.stroke != .none and style.stroke_width > 0) {
            var outline: Path = .{ .gpa = p.gpa, .transform = transform };
            defer outline.deinit();
            if (style.stroke_dasharray.len > 0) {
                var dashes: Path = .{ .gpa = p.gpa };
                defer dashes.deinit();
                try web_canvas.dash(&dashes, p, style.stroke_dasharray, 0);
                try Stroker.stroke(&outline, &dashes, style.stroke_width);
            } else try Stroker.stroke(&outline, p, style.stroke_width);
            try d.pour(&outline, .nonzero, node, style, style.stroke, style.stroke_opacity * opacity);
        }
    }

    fn pour(d: *Drawing, p: *const Path, rule: Path.FillRule, node: *const Node, style: *const css.Style, value: css.Paint, opacity: f32) Allocator.Error!void {
        if (value == .server) if (d.find(value.server.id)) |server| if (isGradient(server)) {
            var gradient = (try d.gradientOf(server, node, p.transform)) orelse return;
            defer gradient.stops.deinit(d.lib.gpa);
            return p.shade(d.canvas, rule, &gradient, opacity);
        };
        const color = d.paint(style, value, opacity) orelse return;
        try p.fill(d.canvas, rule, color, !style.crisp_edges);
    }

    fn find(d: *const Drawing, id: []const u8) ?*Node {
        const top = d.root.document.root;
        var it: ?*Node = top;
        while (it) |n| : (it = n.following(top)) if (n.attr("id")) |v| if (std.mem.eql(u8, v, id)) return n;
        return null;
    }

    fn isGradient(node: *const Node) bool {
        const name = (node.element() orelse return false).name;
        return std.mem.eql(u8, name, "linearGradient") or std.mem.eql(u8, name, "radialGradient");
    }

    fn gradientOf(d: *Drawing, server: *const Node, node: *const Node, transform: Transform) Allocator.Error!?web_canvas.Gradient {
        var chain: [8]*const Node = undefined;
        chain[0] = server;
        var len: usize = 1;
        while (len < chain.len) : (len += 1) {
            const last = chain[len - 1];
            const reference = last.attr("href") orelse last.attr("xlink:href") orelse break;
            if (!std.mem.startsWith(u8, reference, "#")) break;
            const next = d.find(reference[1..]) orelse break;
            if (!isGradient(next)) break;
            chain[len] = next;
        }
        const nodes = chain[0..len];
        var place = transform;
        const is_user_space = std.mem.eql(u8, inheritedAttr(nodes, "gradientUnits") orelse "", "userSpaceOnUse");
        var size: [2]f32 = .{ 1, 1 };
        if (is_user_space) {
            size = viewSize(node);
        } else {
            const box = (try bounds(d.lib, node)) orelse return null;
            place = place.compose(.{ .a = box[2], .d = box[3], .e = box[0], .f = box[1] });
        }
        if (inheritedAttr(nodes, "gradientTransform")) |value| place = place.compose(parseTransform(value));
        var g: web_canvas.Gradient = .{ .radial = std.mem.eql(u8, server.element().?.name, "radialGradient"), .from = @splat(0), .to = @splat(0), .inverse = web_canvas.invert(place) orelse return null };
        if (g.radial) {
            const diagonal = @sqrt((size[0] * size[0] + size[1] * size[1]) / 2);
            g.to = .{ measure(nodes, "cx", 0.5, size[0]), measure(nodes, "cy", 0.5, size[1]), measure(nodes, "r", 0.5, diagonal) };
            g.from = .{ g.to[0], g.to[1], measure(nodes, "fr", 0, diagonal) };
        } else {
            g.from = .{ measure(nodes, "x1", 0, size[0]), measure(nodes, "y1", 0, size[1]), 0 };
            g.to = .{ measure(nodes, "x2", 1, size[0]), measure(nodes, "y2", 0, size[1]), 0 };
        }
        errdefer g.stops.deinit(d.lib.gpa);
        for (nodes) |n| {
            var child = n.first_child;
            while (child) |c| : (child = c.next) {
                const e = c.element() orelse continue;
                if (!std.mem.eql(u8, e.name, "stop")) continue;
                const style = styleOf(c) orelse continue;
                const least = if (g.stops.items.len > 0) g.stops.items[g.stops.items.len - 1].at else 0;
                try g.stops.append(d.lib.gpa, .{
                    .at = @max(least, std.math.clamp(measure(&.{c}, "offset", 0, 1), 0, 1)),
                    .color = d.paint(style, style.stop_color, style.stop_opacity) orelse .transparent,
                });
            }
            if (g.stops.items.len > 0) return g;
        }
        return null;
    }

    fn maskOf(d: *Drawing, id: []const u8, node: *const Node, transform: Transform) Allocator.Error!?Rasterizer.Mask {
        const source = d.find(id) orelse return null;
        if (!std.mem.eql(u8, (source.element() orelse return null).name, "mask")) return null;
        if (d.depth >= 3) return null;
        const gpa = d.lib.gpa;
        const box = (try bounds(d.lib, node)) orelse [4]f32{ 0, 0, 0, 0 };
        const unit: Transform = .{ .a = box[2], .d = box[3], .e = box[0], .f = box[1] };
        const is_user_space = std.mem.eql(u8, source.attr("maskUnits") orelse "", "userSpaceOnUse");
        const size: [2]f32 = if (is_user_space) viewSize(node) else .{ 1, 1 };
        var region: Path = .{ .gpa = gpa, .transform = if (is_user_space) transform else transform.compose(unit) };
        defer region.deinit();
        const x = measure(&.{source}, "x", -0.1, size[0]);
        const y = measure(&.{source}, "y", -0.1, size[1]);
        try region.roundedRect(x, y, x + measure(&.{source}, "width", 1.2, size[0]), y + measure(&.{source}, "height", 1.2, size[1]), @splat(0));
        const area = d.canvas.clip.intersect(region.bounds());
        d.canvas.clip = area;
        if (area.isEmpty()) return null;
        const width: u32 = @intCast(area.right - area.left);
        const height: u32 = @intCast(area.bottom - area.top);
        const pixels = try gpa.alloc(u32, @as(usize, width) * height);
        defer gpa.free(pixels);
        @memset(pixels, 0);
        var canvas: Canvas = .init(pixels, width, height);
        var inner: Drawing = .{ .canvas = &canvas, .lib = d.lib, .path = .{ .gpa = gpa }, .invert = false, .root = d.root, .depth = d.depth + 1 };
        defer inner.path.deinit();
        const moved = (Transform{ .e = @floatFromInt(-area.left), .f = @floatFromInt(-area.top) }).compose(transform);
        const uses_box = std.mem.eql(u8, source.attr("maskContentUnits") orelse "", "objectBoundingBox");
        try inner.children(source, if (uses_box) moved.compose(unit) else moved, 1);
        const coverage = try gpa.alloc(u8, pixels.len);

        for (coverage, pixels) |*to, p| {
            const r: f32 = @floatFromInt(p >> 16 & 0xFF);
            const g: f32 = @floatFromInt(p >> 8 & 0xFF);
            const b: f32 = @floatFromInt(p & 0xFF);
            to.* = @intFromFloat(@round(@min(255, r * 0.2125 + g * 0.7154 + b * 0.0721)));
        }
        return .{ .left = area.left, .top = area.top, .width = width, .height = height, .coverage = coverage };
    }

    fn clipTo(d: *Drawing, reference: []const u8, transform: Transform) Allocator.Error!void {
        const start = std.mem.findScalar(u8, reference, '#') orelse return;
        const node = d.find(std.mem.trim(u8, reference[start + 1 ..], ")\"' ")) orelse return;
        const r = (try bounds(d.lib, node)) orelse return;
        var path: Path = .{ .gpa = d.path.gpa, .transform = transform };
        defer path.deinit();
        try path.moveTo(.{ r[0], r[1] });
        for ([_]Path.Point{ .{ r[0] + r[2], r[1] }, .{ r[0] + r[2], r[1] + r[3] }, .{ r[0], r[1] + r[3] } }) |q| try path.lineTo(q);
        d.canvas.clip = d.canvas.clip.intersect(path.bounds());
    }

    fn text(d: *Drawing, node: *const Node, transform: Transform, opacity: f32) Allocator.Error!void {
        var runs: Runs = .{ .lib = d.lib };
        defer runs.list.deinit(d.lib.gpa);
        try runs.collect(node);
        for (runs.list.items) |r| {
            if (!r.style.visible) continue;
            const color = d.paint(r.style, r.style.fill, r.style.fill_opacity * opacity) orelse continue;
            var style = try sizes.textStyle(d.lib, r.style);
            style.is_rtl = r.is_rtl;
            try web_canvas.drawTextTransformed(d.canvas, d.lib, style, transform, r.x, r.y, r.text, color);
        }
    }

    fn paint(d: *Drawing, style: *const css.Style, value: css.Paint, opacity: f32) ?css.Color {
        var color = switch (value) {
            .none => return null,
            .current => style.color,
            .color => |c| c,
            .server => |r| r.fallback orelse blk: {
                const server = d.find(r.id) orelse return null;
                var child = server.first_child;
                break :blk while (child) |c| : (child = c.next) {
                    const s = styleOf(c) orelse continue;
                    if (s.stop_color == .color) break s.stop_color.color;
                } else return null;
            },
        };
        color.a = @intFromFloat(@round(@as(f32, @floatFromInt(color.a)) * opacity));
        return if (d.invert) color.inverted() else color;
    }
};

fn number(node: *const Node, name: []const u8) f32 {
    var numbers: Numbers = .{ .text = node.attr(name) orelse return 0 };
    return numbers.next() orelse 0;
}

const Numbers = struct {
    text: []const u8,
    pos: usize = 0,

    fn skip(n: *Numbers) void {
        while (n.pos < n.text.len and (std.ascii.isWhitespace(n.text[n.pos]) or n.text[n.pos] == ',')) n.pos += 1;
    }

    fn next(n: *Numbers) ?f32 {
        n.skip();
        const start = n.pos;
        var i = start;
        const t = n.text;
        if (i < t.len and (t[i] == '-' or t[i] == '+')) i += 1;
        const digits = i;
        while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
        if (i < t.len and t[i] == '.') {
            i += 1;
            while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
        }
        if (i == digits) return null;
        if (i + 1 < t.len and (t[i] == 'e' or t[i] == 'E')) {
            var j = i + 1;
            if (t[j] == '-' or t[j] == '+') j += 1;
            if (j < t.len and std.ascii.isDigit(t[j])) {
                while (j < t.len and std.ascii.isDigit(t[j])) j += 1;
                i = j;
            }
        }
        const value = std.fmt.parseFloat(f32, t[start..i]) catch return null;
        n.pos = i;
        return value;
    }

    fn point(n: *Numbers) ?Path.Point {
        return .{ n.next() orelse return null, n.next() orelse return null };
    }

    fn flag(n: *Numbers) ?bool {
        n.skip();
        if (n.pos >= n.text.len) return null;
        defer n.pos += 1;
        return switch (n.text[n.pos]) {
            '0' => false,
            '1' => true,
            else => null,
        };
    }
};

fn parseTransform(text: []const u8) Transform {
    var result: Transform = .{};
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, text, pos, '(')) |open| {
        const end = std.mem.findScalarPos(u8, text, open, ')') orelse break;
        const name = std.mem.trim(u8, text[pos..open], " ,\t\r\n");
        pos = end + 1;
        var numbers: Numbers = .{ .text = text[open + 1 .. end] };
        var v: [6]f32 = @splat(0);
        var n: usize = 0;
        while (n < 6) : (n += 1) v[n] = numbers.next() orelse break;
        const Kind = enum { matrix, translate, scale, rotate, skewX, skewY };
        const step: Transform = switch (std.meta.stringToEnum(Kind, name) orelse continue) {
            .matrix => .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] },
            .translate => .{ .e = v[0], .f = v[1] },
            .scale => .{ .a = v[0], .d = if (n > 1) v[1] else v[0] },
            .rotate => blk: {
                const a = std.math.degreesToRadians(v[0]);
                const turn: Transform = .{ .a = @cos(a), .b = @sin(a), .c = -@sin(a), .d = @cos(a) };
                break :blk (Transform{ .e = v[1], .f = v[2] }).compose(turn).compose(.{ .e = -v[1], .f = -v[2] });
            },
            .skewX => .{ .c = @tan(std.math.degreesToRadians(v[0])) },
            .skewY => .{ .b = @tan(std.math.degreesToRadians(v[0])) },
        };
        result = result.compose(step);
    }
    return result;
}

pub fn parsePath(p: *Path, text: []const u8) Allocator.Error!void {
    var n: Numbers = .{ .text = text };
    var command: u8 = 0;
    var control: Path.Point = .{ 0, 0 };
    var previous: u8 = 0;
    while (true) {
        n.skip();
        if (n.pos >= text.len) return;
        if (std.ascii.isAlphabetic(text[n.pos])) {
            command = text[n.pos];
            n.pos += 1;
        } else if (command == 0 or command == 'z' or command == 'Z') return;
        const relative = std.ascii.isLower(command);
        const o: Path.Point = if (relative) p.pen else .{ 0, 0 };
        const kind = std.ascii.toUpper(command);
        switch (kind) {
            'M' => {
                const to = n.point() orelse return;
                try p.moveTo(.{ o[0] + to[0], o[1] + to[1] });
                command = if (relative) 'l' else 'L';
            },
            'L' => {
                const to = n.point() orelse return;
                try p.lineTo(.{ o[0] + to[0], o[1] + to[1] });
            },
            'H' => try p.lineTo(.{ o[0] + (n.next() orelse return), p.pen[1] }),
            'V' => try p.lineTo(.{ p.pen[0], o[1] + (n.next() orelse return) }),
            'C', 'S' => {
                const c1: Path.Point = if (kind == 'C')
                    offset(o, n.point() orelse return)
                else if (previous == 'C') .{ 2 * p.pen[0] - control[0], 2 * p.pen[1] - control[1] } else p.pen;
                const c2 = offset(o, n.point() orelse return);
                const to = offset(o, n.point() orelse return);
                try p.cubicTo(c1, c2, to);
                control = c2;
            },
            'Q', 'T' => {
                const c: Path.Point = if (kind == 'Q')
                    offset(o, n.point() orelse return)
                else if (previous == 'Q') .{ 2 * p.pen[0] - control[0], 2 * p.pen[1] - control[1] } else p.pen;
                try p.quadTo(c, offset(o, n.point() orelse return));
                control = c;
            },
            'A' => {
                const radii = n.point() orelse return;
                const rotation = std.math.degreesToRadians(n.next() orelse return);
                const large = n.flag() orelse return;
                const sweep = n.flag() orelse return;
                try p.arcTo(radii, rotation, large, sweep, offset(o, n.point() orelse return));
            },
            'Z' => try p.close(),
            else => return,
        }
        previous = switch (kind) {
            'C', 'S' => 'C',
            'Q', 'T' => 'Q',
            else => 0,
        };
    }
}

fn offset(origin: Path.Point, p: Path.Point) Path.Point {
    return .{ origin[0] + p[0], origin[1] + p[1] };
}

test "compact path syntax" {
    var p: Path = .{ .gpa = std.testing.allocator };
    defer p.deinit();
    try parsePath(&p, "M1.5.5-2,3h2v-1l1e1 0zm1 1a1 1 0 011 1");
    try std.testing.expectEqualSlices(Path.Point, &.{ .{ 1.5, 0.5 }, .{ -2, 3 }, .{ 0, 3 }, .{ 0, 2 }, .{ 10, 2 } }, p.points.items[0..5]);
    try std.testing.expectEqual(Path.Point{ 3.5, 2.5 }, p.pen);
    const t = parseTransform("translate(10 5) scale(2)");
    try std.testing.expectEqual(Path.Point{ 12, 9 }, t.apply(.{ 1, 2 }));
}
