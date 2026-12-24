//! Draws SVG elements from a parsed and styled document tree.
//!
//! Supports shapes, groups, transforms, solid fills and strokes. Gradients,
//! clipping, masks, text and `<use>` are not implemented.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("../Canvas.zig");
const Path = @import("../Path.zig");
const Stroker = @import("../Stroker.zig");
const Node = @import("../dom.zig").Node;
const css = @import("../css/style.zig");
const Transform = Path.Transform;

/// Natural dimensions of an `<svg>` element, where it has them.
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
    // The HTML tokenizer lowercases attribute names.
    var numbers: Numbers = .{ .text = root.attr("viewbox") orelse return null };
    var v: [4]f32 = undefined;
    for (&v) |*x| x.* = numbers.next() orelse return null;
    return if (v[2] > 0 and v[3] > 0) v else null;
}

/// Draws `root`, laid out for a viewport of `size`, stretched over a rectangle in
/// device pixels.
pub fn draw(
    gpa: Allocator,
    canvas: *Canvas,
    root: *const Node,
    styles: *const css.StyleMap,
    size: [2]f32,
    x: f32,
    y: f32,
    device_width: f32,
    device_height: f32,
    invert: bool,
) Allocator.Error!void {
    const width, const height = size;
    if (!(width > 0 and height > 0 and device_width > 0 and device_height > 0)) return;
    const natural = naturalSize(root);
    const box = viewBox(root) orelse [4]f32{ 0, 0, natural.width orelse width, natural.height orelse height };
    if (box[2] <= 0 or box[3] <= 0) return;
    // preserveAspectRatio "xMidYMid meet", or "none".
    var sx = width / box[2];
    var sy = height / box[3];
    if (!std.mem.startsWith(u8, root.attr("preserveaspectratio") orelse "", "none")) {
        sx = @min(sx, sy);
        sy = sx;
    }
    const fit: Transform = .{
        .a = sx,
        .d = sy,
        .e = (width - box[2] * sx) / 2 - box[0] * sx,
        .f = (height - box[3] * sy) / 2 - box[1] * sy,
    };
    const place: Transform = .{ .a = device_width / width, .d = device_height / height, .e = x, .f = y };
    const base = place.compose(fit);
    const saved = canvas.clip;
    defer canvas.clip = saved;
    canvas.clip = canvas.clip.intersect(.{ .left = Canvas.snap(x), .top = Canvas.snap(y), .right = Canvas.snap(x + device_width), .bottom = Canvas.snap(y + device_height) });
    if (canvas.clip.isEmpty()) return;
    var d: Drawing = .{ .canvas = canvas, .styles = styles, .path = .{ .gpa = gpa }, .invert = invert };
    defer d.path.deinit();
    try d.children(root, base);
}

const Drawing = struct {
    canvas: *Canvas,
    styles: *const css.StyleMap,
    path: Path,
    invert: bool,

    fn children(d: *Drawing, node: *const Node, transform: Transform) Allocator.Error!void {
        var child = node.first_child;
        while (child) |c| : (child = c.next) if (c.data == .element) try d.element(c, transform);
    }

    fn element(d: *Drawing, node: *const Node, outer: Transform) Allocator.Error!void {
        const style = (d.styles.get(node) orelse return).style;
        if (style.display == .none) return;
        const name = node.element().?.name;
        const Kind = enum { g, a, path, polygon, polyline, line, rect, circle, ellipse };
        // Anything else either draws nothing itself or is unsupported.
        const kind = std.meta.stringToEnum(Kind, name) orelse return;
        const transform = if (node.attr("transform")) |t| outer.compose(parseTransform(t)) else outer;
        if (kind == .g or kind == .a) return d.children(node, transform);
        if (!style.visible) return;

        const p = &d.path;
        p.* = .{ .gpa = p.gpa, .verbs = p.verbs, .points = p.points, .transform = transform };
        p.clear();
        switch (kind) {
            .g, .a => unreachable,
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
                try p.roundedRect(x, y, x + number(node, "width"), y + number(node, "height"), @splat(@max(0, r)));
            },
            .circle, .ellipse => {
                const cx = number(node, "cx");
                const cy = number(node, "cy");
                const rx = number(node, if (kind == .circle) "r" else "rx");
                const ry = number(node, if (kind == .circle) "r" else "ry");
                try p.ellipse(.{ cx, cy }, rx, ry);
            },
        }
        if (d.paint(style, style.fill, style.fill_opacity)) |color| {
            try p.fill(d.canvas, if (style.fill_evenodd) .evenodd else .nonzero, color, !style.crisp_edges);
        }
        if (d.paint(style, style.stroke, style.stroke_opacity)) |color| if (style.stroke_width > 0) {
            var outline: Path = .{ .gpa = p.gpa, .transform = transform };
            defer outline.deinit();
            try Stroker.stroke(&outline, p, style.stroke_width);
            try outline.fill(d.canvas, .nonzero, color, !style.crisp_edges);
        };
    }

    fn paint(d: *Drawing, style: *const css.Style, value: css.Paint, opacity: f32) ?css.Color {
        var color = switch (value) {
            .none => return null,
            .current => style.color,
            .color => |c| c,
        };
        color.a = @intFromFloat(@round(@as(f32, @floatFromInt(color.a)) * opacity));
        return if (d.invert) color.inverted() else color;
    }
};

fn number(node: *const Node, name: []const u8) f32 {
    var numbers: Numbers = .{ .text = node.attr(name) orelse return 0 };
    return numbers.next() orelse 0;
}

/// Reads the compact number lists of SVG, where "1.5.5-2" is three numbers.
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

    /// Arc flags may be run together, as in "a1 1 0 01.5.5".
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

/// Interprets path data up to the first error, as the standard requires.
fn parsePath(p: *Path, text: []const u8) Allocator.Error!void {
    var n: Numbers = .{ .text = text };
    var command: u8 = 0;
    var control: Path.Point = .{ 0, 0 };
    // Which curve type `control` belongs to, for smooth continuation.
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
    // The first pair moves; the pair after it is an implicit lineto.
    try std.testing.expectEqualSlices(Path.Point, &.{ .{ 1.5, 0.5 }, .{ -2, 3 }, .{ 0, 3 }, .{ 0, 2 }, .{ 10, 2 } }, p.points.items[0..5]);
    try std.testing.expectEqual(Path.Point{ 3.5, 2.5 }, p.pen);
    const t = parseTransform("translate(10 5) scale(2)");
    try std.testing.expectEqual(Path.Point{ 12, 9 }, t.apply(.{ 1, 2 }));
}
