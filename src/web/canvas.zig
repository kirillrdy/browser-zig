const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("../Canvas.zig");
const Color = @import("../css/color.zig").Color;
const color = @import("../css/color.zig");
const css = @import("../css/style.zig");
const Library = @import("../font/Library.zig");
const Page = @import("../Page.zig");
const Sketch = @import("Sketch.zig");
const Path = @import("../Path.zig");
const Stroker = @import("../Stroker.zig");
const Transform = Path.Transform;
const js = @import("../js/js.zig");
const helpers = js.helpers;
const svg = @import("../image/svg.zig");
const typed_array = js.typed_array;
const b = @import("bind.zig");
const nodes = @import("nodes.zig");
const tree = @import("tree.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;
const HostClass = js.object.HostClass;

pub const Gradient = struct {
    radial: bool,
    from: [3]f32,
    to: [3]f32,
    stops: std.ArrayList(Stop) = .empty,
    inverse: Transform = .{},

    pub const Stop = struct { at: f32, color: Color };

    pub fn at(g: *const Gradient, x: f32, y: f32) u32 {
        const p = g.inverse.apply(.{ x + 0.5, y + 0.5 });
        const dx = g.to[0] - g.from[0];
        const dy = g.to[1] - g.from[1];
        const t = if (g.radial) blk: {
            const reach = g.to[2] - g.from[2];
            const px = p[0] - g.to[0];
            const py = p[1] - g.to[1];
            break :blk if (reach == 0) 0 else (@sqrt(px * px + py * py) - g.from[2]) / reach;
        } else blk: {
            const total = dx * dx + dy * dy;
            break :blk if (total == 0) 0 else ((p[0] - g.from[0]) * dx + (p[1] - g.from[1]) * dy) / total;
        };
        return g.colorAt(t);
    }

    fn colorAt(g: *const Gradient, t: f32) u32 {
        const stops = g.stops.items;
        if (stops.len == 0) return 0;
        if (t <= stops[0].at) return Canvas.pack(stops[0].color);
        for (stops[1..], stops[0 .. stops.len - 1]) |next, previous| {
            if (t > next.at) continue;
            const span = next.at - previous.at;
            const k = if (span <= 0) 1 else (t - previous.at) / span;
            return Canvas.pack(.{ .r = mix(previous.color.r, next.color.r, k), .g = mix(previous.color.g, next.color.g, k), .b = mix(previous.color.b, next.color.b, k), .a = mix(previous.color.a, next.color.a, k) });
        }
        return Canvas.pack(stops[stops.len - 1].color);
    }

    fn mix(x: u8, y: u8, k: f32) u8 {
        const from: f32 = @floatFromInt(x);
        return @intFromFloat(@round(from + (@as(f32, @floatFromInt(y)) - from) * k));
    }
};

const Paint = union(enum) { color: Color, gradient: *Gradient };

const State = struct {
    transform: Transform = .{},
    clip: Canvas.Rect,
    fill: Paint = .{ .color = .black },
    stroke: Paint = .{ .color = .black },
    fill_value: Value = .undefined,
    stroke_value: Value = .undefined,
    line_width: f32 = 1,
    alpha: f32 = 1,
    font: []const u8 = "10px sans-serif",
    font_size: f32 = 10,
    font_family: []const u8 = "sans-serif",
    font_weight: u16 = 400,
    italic: bool = false,
    text_align: []const u8 = "start",
    text_baseline: []const u8 = "alphabetic",
    direction: []const u8 = "inherit",
    line_cap: []const u8 = "butt",
    line_join: []const u8 = "miter",
    composite: []const u8 = "source-over",
    dash: []const f32 = &.{},
    dash_offset: f32 = 0,
};

pub const Context = struct {
    node: *Node,
    page: *Page,
    object: *Object,
    pixels: []u32,
    width: u32,
    height: u32,
    state: State,
    stack: std.ArrayList(State) = .empty,
    path: Path,
    sketch: Sketch,
    is_flat: bool = true,
    is_second: bool = false,

    pub fn target(c: *Context) Canvas {
        var canvas: Canvas = .init(c.pixels, c.width, c.height);
        canvas.clip = c.state.clip;
        return canvas;
    }

    pub fn resize(c: *Context) Allocator.Error!void {
        const size = sizeOf(c.node);
        const gpa = c.page.gpa;
        const pixels = try gpa.alloc(u32, @as(usize, size[0]) * size[1]);
        @memset(pixels, 0);
        c.sketch.discard();
        gpa.free(c.pixels);
        c.pixels = pixels;
        c.width, c.height = size;
        c.state = .{ .clip = .{ .left = 0, .top = 0, .right = @intCast(size[0]), .bottom = @intCast(size[1]) } };
        c.stack.clearRetainingCapacity();
        c.path.clear();
    }

    pub fn deinit(c: *Context) void {
        c.sketch.deinit();
        c.page.gpa.free(c.pixels);
        c.path.deinit();
        c.stack.deinit(c.page.gpa);
    }

    pub fn trace(c: *Context, h: *js.Heap) void {
        h.markCell(c.object);
        h.markAll(&.{ c.state.fill_value, c.state.stroke_value });
        for (c.stack.items) |s| h.markAll(&.{ s.fill_value, s.stroke_value });
    }

    fn painted(c: *Context) void {
        c.page.needs_paint = true;
    }

    pub fn settle(c: *Context) Allocator.Error!void {
        if (!c.is_flat) return;
        var canvas = c.target();
        try c.sketch.settle(&canvas, c.page.engine.lib);
    }

    fn drawShape(c: *Context, path: *const Path, rule: Path.FillRule, stroke: ?Sketch.Stroke, paint: Paint) Allocator.Error!void {
        const ink: Sketch.Ink = switch (paint) {
            .color => |v| blk: {
                var with_alpha = v;
                with_alpha.a = @intFromFloat(@round(@as(f32, @floatFromInt(v.a)) * c.state.alpha));
                if (with_alpha.a == 0) return;
                break :blk .{ .color = with_alpha };
            },
            .gradient => |g| blk: {
                var copy = g.*;
                copy.inverse = invert(c.state.transform) orelse return;
                break :blk .{ .gradient = .{ .gradient = copy, .alpha = c.state.alpha } };
            },
        };
        if (c.state.clip.isEmpty()) return;
        var canvas = c.target();
        try c.sketch.addShape(&canvas, c.page.engine.lib, path, rule, stroke, ink);
        c.painted();
    }

    fn fillPath(c: *Context, path: *const Path, rule: Path.FillRule, paint: Paint) Allocator.Error!void {
        return c.drawShape(path, rule, null, paint);
    }

    fn strokePath(c: *Context, path: *const Path) Allocator.Error!void {
        const s = &c.state;
        return c.drawShape(path, .nonzero, .{ .width = s.line_width, .dash = s.dash, .dash_offset = s.dash_offset, .transform = s.transform }, s.stroke);
    }

    fn isRightToLeft(c: *Context) Allocator.Error!bool {
        if (!std.mem.eql(u8, c.state.direction, "inherit")) return std.mem.eql(u8, c.state.direction, "rtl");
        const computed = (try c.page.computedStyle(c.node)) orelse return false;
        return computed.style.is_rtl;
    }

    fn lineOf(c: *Context, string: []const u8) Allocator.Error![]Library.Text.Part {
        const direction: u1 = @intFromBool(try c.isRightToLeft());
        return Library.Text.line(c.page.engine.lib, c.page.engine.scratch.allocator(), try c.textStyle(), string, direction);
    }

    fn textStyle(c: *Context) Allocator.Error!Library.TextStyle {
        const s = &c.state;
        const choice = try c.page.fonts.select(.{ .families = s.font_family, .weight = s.font_weight, .italic = s.italic });
        return .{ .face = choice.face, .web = choice.web, .size = s.font_size };
    }
};

pub fn outlineOf(gpa: Allocator, path: *const Path, stroke: Sketch.Stroke) Allocator.Error!?Path {
    const inverse = invert(stroke.transform) orelse return null;
    var source: Path = .{ .gpa = gpa, .transform = stroke.transform };
    defer source.deinit();
    try source.verbs.appendSlice(gpa, path.verbs.items);
    try source.points.ensureTotalCapacity(gpa, path.points.items.len);
    for (path.points.items) |p| source.points.appendAssumeCapacity(inverse.apply(p));
    if (stroke.dash.len > 0) {
        var dashed: Path = .{ .gpa = gpa, .transform = stroke.transform };
        defer dashed.deinit();
        try dash(&dashed, &source, stroke.dash, stroke.dash_offset);
        std.mem.swap(Path, &dashed, &source);
    }
    var outline: Path = .{ .gpa = gpa, .transform = stroke.transform };
    errdefer outline.deinit();
    try Stroker.stroke(&outline, &source, stroke.width);
    return outline;
}

pub fn dash(out: *Path, source: *const Path, pattern: []const f32, offset: f32) Allocator.Error!void {
    var total: f32 = 0;
    for (pattern) |p| total += p;
    if (!(total > 0)) return;
    var it = source.iterator();
    var index: usize = 0;
    var left: f32 = undefined;
    const count = pattern.len * (if (pattern.len % 2 == 1) @as(usize, 2) else 1);
    const reset = struct {
        fn reset(p: []const f32, sum: f32, from: f32, i: *usize, remaining: *f32) void {
            var at = @mod(from, sum * 2);
            i.* = 0;
            while (at >= p[i.* % p.len]) {
                at -= p[i.* % p.len];
                i.* += 1;
            }
            remaining.* = p[i.* % p.len] - at;
        }
    }.reset;
    reset(pattern, total, offset, &index, &left);
    var pen: ?Path.Point = null;
    var budget: usize = 100_000;
    while (it.next()) |segment| {
        var points: [17]Path.Point = undefined;
        const n: usize = if (segment == .line) 1 else 16;
        for (0..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const u = 1 - t;
            points[i] = switch (segment) {
                .line => |l| l[i],
                .quad => |q| .{ u * u * q[0][0] + 2 * u * t * q[1][0] + t * t * q[2][0], u * u * q[0][1] + 2 * u * t * q[1][1] + t * t * q[2][1] },
                .cubic => |q| .{ u * u * u * q[0][0] + 3 * u * u * t * q[1][0] + 3 * u * t * t * q[2][0] + t * t * t * q[3][0], u * u * u * q[0][1] + 3 * u * u * t * q[1][1] + 3 * u * t * t * q[2][1] + t * t * t * q[3][1] },
            };
        }
        if (pen == null or !std.meta.eql(pen.?, points[0])) {
            reset(pattern, total, offset, &index, &left);
            if (index % 2 == 0) try out.moveTo(points[0]);
        }
        for (points[0..n], points[1 .. n + 1]) |from, to| {
            const length = std.math.hypot(to[0] - from[0], to[1] - from[1]);
            var done: f32 = 0;
            while (length - done > left and budget > 0) : (budget -= 1) {
                done += left;
                const k = done / length;
                const p: Path.Point = .{ from[0] + (to[0] - from[0]) * k, from[1] + (to[1] - from[1]) * k };
                if (index % 2 == 0) try out.lineTo(p) else try out.moveTo(p);
                index = (index + 1) % count;
                left = pattern[index % pattern.len];
            }
            left -= length - done;
            if (index % 2 == 0) try out.lineTo(to);
        }
        pen = points[n];
    }
}

pub fn invert(t: Transform) ?Transform {
    const d = t.a * t.d - t.b * t.c;
    if (d == 0 or !std.math.isFinite(d)) return null;
    const a = t.d / d;
    const c = -t.c / d;
    const bb = -t.b / d;
    const dd = t.a / d;
    return .{ .a = a, .b = bb, .c = c, .d = dd, .e = -(a * t.e + c * t.f), .f = -(bb * t.e + dd * t.f) };
}

pub fn sizeOf(n: *const Node) [2]u32 {
    var size: [2]u32 = .{ 300, 150 };
    for (&size, [_][]const u8{ "width", "height" }) |*v, name| if (n.attr(name)) |value| {
        const digits = std.mem.findNone(u8, value, "0123456789") orelse value.len;
        v.* = @min(16384, std.fmt.parseInt(u32, value[0..digits], 10) catch v.*);
    };
    if (@as(u64, size[0]) * size[1] > 1 << 27) return .{ 0, 0 };
    return size;
}

pub fn contextOf(n: *const Node) ?*Context {
    return @ptrCast(@alignCast((n.state orelse return null).canvas orelse return null));
}

const context_class: HostClass = .{ .name = "CanvasRenderingContext2D", .trace = traceContext };

fn traceContext(o: *Object, h: *js.Heap) void {
    const c: *Context = @ptrCast(@alignCast(o.data.host.ptr.?));
    if (c.page.window) |w| h.markCell(w);
}

fn getContext(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const kind = try b.string(vm, c.arg(0));
    const is_flat = std.mem.eql(u8, kind, "2d");
    if (!is_flat and !std.mem.eql(u8, kind, "webgl") and !std.mem.eql(u8, kind, "webgl2") and !std.mem.eql(u8, kind, "experimental-webgl")) return .null;
    const is_second = std.mem.eql(u8, kind, "webgl2");
    if (contextOf(n)) |x| return if (x.is_flat == is_flat and x.is_second == is_second) .object(x.object) else .null;
    const page = b.pageOfNode(n);
    const o = if (is_flat) try vm.newObjectWith(page.prototype(.CanvasRenderingContext2D), .platform) else blk: {
        const made = try vm.call(try vm.getNamed(page.prelude, "createWebgl"), .undefined, &.{ try b.wrap(n), c.arg(1), .from(is_second) });
        if (!made.isObject()) return .null;
        break :blk made.asObject();
    };
    const x = try page.arena.allocator().create(Context);
    x.* = .{ .is_flat = is_flat, .is_second = is_second, .node = n, .page = page, .object = o, .pixels = &.{}, .width = 0, .height = 0, .state = .{ .clip = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 } }, .path = .{ .gpa = page.gpa }, .sketch = .{ .gpa = page.gpa, .io = page.engine.io } };
    try x.resize();
    if (is_flat) o.data = .{ .host = .{ .class = &context_class, .ptr = x } };
    (try n.ensureState()).canvas = x;
    try page.contexts.append(page.arena.allocator(), x);
    return .object(o);
}

fn flush(vm: *Vm, x: *Context) Error!void {
    if (x.is_flat) return try x.settle();
    _ = try vm.call(try vm.getNamed(x.page.prelude, "flushGl"), .undefined, &.{try b.wrap(x.node)});
}

pub fn unpack(pixel: u32) [4]u8 {
    const alpha = pixel >> 24;
    if (alpha == 0) return .{ 0, 0, 0, 0 };
    var out: [4]u8 = .{ 0, 0, 0, @intCast(alpha) };
    for (out[0..3], [_]u5{ 16, 8, 0 }) |*channel, shift| channel.* = @intCast(@min(255, ((pixel >> shift & 0xFF) * 255 + alpha / 2) / alpha));
    return out;
}

pub fn pixelsOf(n: *Node, a: Allocator) Allocator.Error!?struct { [2]u32, []const u32 } {
    if (contextOf(n)) |x| {
        try x.settle();
        return .{ .{ x.width, x.height }, x.pixels };
    }
    const page = b.pageOfNode(n);
    const image = page.imageOf(n) orelse return null;
    const natural: [2]f32 = .{ image.natural.width orelse 300, image.natural.height orelse 150 };
    const size: [2]u32 = .{ @intFromFloat(@min(8192, natural[0])), @intFromFloat(@min(8192, natural[1])) };
    const pixels = try a.alloc(u32, @as(usize, size[0]) * size[1]);
    @memset(pixels, 0);
    var to: Canvas = .init(pixels, size[0], size[1]);
    if (pixels.len > 0) try image.draw(page.engine.lib, &to, natural, 0, 0, natural[0], natural[1], false);
    return .{ size, pixels };
}

fn this(vm: *Vm, c: *const Call) Error!*Context {
    return @ptrCast(@alignCast(b.hostPointer(c.this, &context_class) orelse return vm.throwType("Illegal invocation", .{})));
}

fn canvasSize(vm: *Vm, c: *const Call) Error!Value {
    return .int(@intCast(sizeOf(try b.thisElement(vm, c))[c.native().magic]));
}

fn setCanvasSize(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const v = try vm.toUint32(c.arg(0));
    try tree.setAttribute(n, if (c.native().magic == 0) "width" else "height", try std.fmt.allocPrint(b.scratch(vm), "{d}", .{v}));
    return .undefined;
}

fn toDataUrl(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const x = contextOf(n) orelse return b.text(vm, "data:,");
    try flush(vm, x);
    const a = b.scratch(vm);
    var out: std.Io.Writer.Allocating = .init(a);
    x.target().writePng(a, &out.writer) catch return error.OutOfMemory;
    const encoder = std.base64.standard.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(out.written().len));
    return b.text(vm, try std.mem.concat(a, u8, &.{ "data:image/png;base64,", encoder.encode(encoded, out.written()) }));
}

fn floats(vm: *Vm, c: *const Call, comptime n: usize) Error!?[n]f32 {
    var v: [n]f32 = undefined;
    for (&v, 0..) |*x, i| {
        const d = try vm.toNumber(c.arg(i));
        if (!std.math.isFinite(d)) return null;
        x.* = @floatCast(d);
    }
    return v;
}

const Plain = enum(u32) { save, restore, beginPath, closePath, resetTransform, reset };

fn plain(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    switch (@as(Plain, @fromBackingInt(c.native().magic))) {
        .save => try x.stack.append(x.page.gpa, x.state),
        .restore => if (x.stack.pop()) |s| {
            x.state = s;
        },
        .beginPath => x.path.clear(),
        .closePath => try x.path.close(),
        .resetTransform => x.state.transform = .{},
        .reset => try x.resize(),
    }
    return .undefined;
}

const Turn = enum(u32) { scale, translate, rotate, transform, setTransform };

fn transform(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const t = &x.state.transform;
    switch (@as(Turn, @fromBackingInt(c.native().magic))) {
        .scale => if (try floats(vm, c, 2)) |v| {
            t.* = t.compose(.{ .a = v[0], .d = v[1] });
        },
        .translate => if (try floats(vm, c, 2)) |v| {
            t.* = t.compose(.{ .e = v[0], .f = v[1] });
        },
        .rotate => if (try floats(vm, c, 1)) |v| {
            t.* = t.compose(.{ .a = @cos(v[0]), .b = @sin(v[0]), .c = -@sin(v[0]), .d = @cos(v[0]) });
        },
        .transform, .setTransform => |kind| {
            var m: Transform = .{};
            if (c.arg(0).isObject()) {
                const names = [_][]const u8{ "a", "b", "c", "d", "e", "f" };
                var v: [6]f64 = undefined;
                for (&v, names) |*o, name| o.* = try vm.toNumber(try b.member(vm, c.arg(0), name));
                m = .{ .a = @floatCast(v[0]), .b = @floatCast(v[1]), .c = @floatCast(v[2]), .d = @floatCast(v[3]), .e = v[4], .f = v[5] };
            } else if (c.args.len > 0) {
                const v = (try floats(vm, c, 6)) orelse return .undefined;
                m = .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
            }
            t.* = if (kind == .setTransform) m else t.compose(m);
        },
    }
    return .undefined;
}

fn getTransform(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const t = x.state.transform;
    const constructor = try vm.getNamed(.object(x.page.realm.global), "DOMMatrix");
    return try vm.construct(constructor, &.{.object(try vm.newArray(&.{ .number(t.a), .number(t.b), .number(t.c), .number(t.d), .number(t.e), .number(t.f) }))}, constructor);
}

const path_class: HostClass = .{ .name = "Path2D", .finalize = finalizePath };

fn finalizePath(o: *Object, gpa: Allocator) void {
    const p: *Path = @ptrCast(@alignCast(o.data.host.ptr.?));
    p.deinit();
    gpa.destroy(p);
}

fn pathFrom(v: Value) ?*Path {
    return @ptrCast(@alignCast(b.hostPointer(v, &path_class) orelse return null));
}

pub fn constructPath(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const p = try vm.gpa.create(Path);
    p.* = .{ .gpa = vm.gpa };
    const o = try vm.newObjectWith(page.prototype(.Path2D), .platform);
    o.data = .{ .host = .{ .class = &path_class, .ptr = p } };
    if (pathFrom(c.arg(0))) |other| {
        try p.verbs.appendSlice(vm.gpa, other.verbs.items);
        try p.points.appendSlice(vm.gpa, other.points.items);
    } else if (c.arg(0).isString()) try svg.parsePath(p, try b.string(vm, c.arg(0)));
    return .object(o);
}

const Target = struct { path: *Path, transform: Transform };

fn pathTarget(vm: *Vm, c: *const Call) Error!Target {
    if (pathFrom(c.this)) |p| return .{ .path = p, .transform = .{} };
    const x = try this(vm, c);
    return .{ .path = &x.path, .transform = x.state.transform };
}

const Draw = enum(u32) { moveTo, lineTo, quadraticCurveTo, bezierCurveTo, rect, arc, ellipse, arcTo, roundRect, addPath };

fn draw(vm: *Vm, c: *const Call) Error!Value {
    const t = try pathTarget(vm, c);
    const p = t.path;
    const m = t.transform;
    switch (@as(Draw, @fromBackingInt(c.native().magic))) {
        .moveTo => if (try floats(vm, c, 2)) |v| try p.moveTo(m.apply(v)),
        .lineTo => if (try floats(vm, c, 2)) |v| {
            const to = m.apply(v);
            if (p.verbs.items.len == 0) try p.moveTo(to) else try p.lineTo(to);
        },
        .quadraticCurveTo => if (try floats(vm, c, 4)) |v| {
            if (p.verbs.items.len == 0) try p.moveTo(m.apply(v[0..2].*));
            try p.quadTo(m.apply(v[0..2].*), m.apply(v[2..4].*));
        },
        .bezierCurveTo => if (try floats(vm, c, 6)) |v| {
            if (p.verbs.items.len == 0) try p.moveTo(m.apply(v[0..2].*));
            try p.cubicTo(m.apply(v[0..2].*), m.apply(v[2..4].*), m.apply(v[4..6].*));
        },
        .rect => if (try floats(vm, c, 4)) |v| try addRect(p, m, v),
        .arc => if (try floats(vm, c, 5)) |v| {
            if (v[2] < 0) return b.throwDom(vm, "IndexSizeError", "The radius provided ({d}) is negative.", .{v[2]});
            try arc(p, m, .{ v[0], v[1] }, .{ v[2], v[2] }, 0, v[3], v[4], c.arg(5).truthy());
        },
        .ellipse => if (try floats(vm, c, 7)) |v| try arc(p, m, .{ v[0], v[1] }, .{ v[2], v[3] }, v[4], v[5], v[6], c.arg(7).truthy()),
        .arcTo => if (try floats(vm, c, 5)) |v| try arcTo(p, m, v),
        .roundRect => if (try floats(vm, c, 4)) |v| {
            var radii: [4]f32 = @splat(0);
            const given = c.arg(4);
            if (given.isObject()) {
                const n: usize = @intCast(@min(4, try vm.lengthOf(given.asObject())));
                var list: [4]f32 = @splat(0);
                for (0..n) |i| list[i] = try b.float(vm, try vm.get(given, .int(@intCast(i))));
                radii = switch (n) {
                    0 => @splat(0),
                    1 => @splat(list[0]),
                    2 => .{ list[0], list[1], list[0], list[1] },
                    3 => .{ list[0], list[1], list[2], list[1] },
                    else => list,
                };
            } else if (given != .undefined) radii = @splat(try b.float(vm, given));
            var own: Path = .{ .gpa = p.gpa };
            defer own.deinit();
            try own.roundedRect(v[0], v[1], v[0] + v[2], v[1] + v[3], radii);
            try append(p, m, &own);
        },
        .addPath => if (pathFrom(c.arg(0))) |other| try append(p, .{}, other),
    }
    return .undefined;
}

fn append(p: *Path, m: Transform, other: *const Path) Allocator.Error!void {
    p.known_convex = false;
    try p.verbs.appendSlice(p.gpa, other.verbs.items);
    for (other.points.items) |q| try p.points.append(p.gpa, m.apply(q));
    p.pen = m.apply(other.pen);
    p.start = m.apply(other.start);
}

fn addRect(p: *Path, m: Transform, v: [4]f32) Allocator.Error!void {
    try p.moveTo(m.apply(.{ v[0], v[1] }));
    try p.lineTo(m.apply(.{ v[0] + v[2], v[1] }));
    try p.lineTo(m.apply(.{ v[0] + v[2], v[1] + v[3] }));
    try p.lineTo(m.apply(.{ v[0], v[1] + v[3] }));
    try p.close();
}

fn arc(p: *Path, m: Transform, center: Path.Point, radii: Path.Point, rotation: f32, start: f32, end: f32, backwards: bool) Allocator.Error!void {
    const full = std.math.tau;
    var sweep = end - start;
    if (backwards) {
        sweep = if (-sweep >= full) -full else -@mod(-sweep, full);
    } else sweep = if (sweep >= full) full else @mod(sweep, full);
    const steps: usize = @max(1, @as(usize, @intFromFloat(@ceil(@abs(sweep) / (std.math.pi / 2.0) - 1e-4))));
    const delta = sweep / @as(f32, @floatFromInt(steps));
    const k = 4.0 / 3.0 * @tan(delta / 4);
    const place = m.compose(.{ .a = @cos(rotation), .b = @sin(rotation), .c = -@sin(rotation), .d = @cos(rotation), .e = center[0], .f = center[1] }).compose(.{ .a = radii[0], .d = radii[1] });
    var angle = start;
    const first = place.apply(.{ @cos(angle), @sin(angle) });
    if (p.verbs.items.len == 0) try p.moveTo(first) else try p.lineTo(first);
    if (sweep == 0) return;
    for (0..steps) |_| {
        const next = angle + delta;
        try p.cubicTo(
            place.apply(.{ @cos(angle) - k * @sin(angle), @sin(angle) + k * @cos(angle) }),
            place.apply(.{ @cos(next) + k * @sin(next), @sin(next) - k * @cos(next) }),
            place.apply(.{ @cos(next), @sin(next) }),
        );
        angle = next;
    }
}

fn arcTo(p: *Path, m: Transform, v: [5]f32) Allocator.Error!void {
    const corner: Path.Point = .{ v[0], v[1] };
    if (p.verbs.items.len == 0) try p.moveTo(m.apply(corner));
    const inverse = invert(m) orelse return;
    const from = inverse.apply(p.pen);
    const ax = from[0] - corner[0];
    const ay = from[1] - corner[1];
    const bx = v[2] - corner[0];
    const by = v[3] - corner[1];
    const la = std.math.hypot(ax, ay);
    const lb = std.math.hypot(bx, by);
    const cross = ax * by - ay * bx;
    if (la == 0 or lb == 0 or cross == 0 or v[4] <= 0) return p.lineTo(m.apply(corner));
    const cosine = std.math.clamp((ax * bx + ay * by) / (la * lb), -1, 1);
    const half = std.math.acos(cosine) / 2;
    const reach = v[4] / @tan(half);
    const one: Path.Point = .{ corner[0] + ax / la * reach, corner[1] + ay / la * reach };
    const two: Path.Point = .{ corner[0] + bx / lb * reach, corner[1] + by / lb * reach };
    const middle = v[4] / @sin(half);
    const mx = ax / la + bx / lb;
    const my = ay / la + by / lb;
    const lm = std.math.hypot(mx, my);
    const center: Path.Point = .{ corner[0] + mx / lm * middle, corner[1] + my / lm * middle };
    try arc(p, m, center, .{ v[4], v[4] }, 0, std.math.atan2(one[1] - center[1], one[0] - center[0]), std.math.atan2(two[1] - center[1], two[0] - center[0]), cross > 0);
}

const Finish = enum(u32) { fill, stroke, clip };

fn finish(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const given = pathFrom(c.arg(0));
    var own: Path = .{ .gpa = vm.gpa };
    defer own.deinit();
    if (given) |g| try append(&own, x.state.transform, g);
    const path = if (given != null) &own else &x.path;
    const rule_argument = c.arg(if (given != null) 1 else 0);
    const rule: Path.FillRule = if (rule_argument.isString() and std.mem.eql(u8, try b.string(vm, rule_argument), "evenodd")) .evenodd else .nonzero;
    if (path.points.items.len == 0 and c.native().magic != @backingInt(Finish.clip)) return .undefined;
    switch (@as(Finish, @fromBackingInt(c.native().magic))) {
        .fill => try x.fillPath(path, rule, x.state.fill),
        .stroke => try x.strokePath(path),
        .clip => x.state.clip = x.state.clip.intersect(path.bounds()),
    }
    return .undefined;
}

const Block = enum(u32) { fillRect, strokeRect, clearRect };

fn block(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const v = (try floats(vm, c, 4)) orelse return .undefined;
    var path: Path = .{ .gpa = vm.gpa };
    defer path.deinit();
    try addRect(&path, x.state.transform, v);
    switch (@as(Block, @fromBackingInt(c.native().magic))) {
        .fillRect => try x.fillPath(&path, .nonzero, x.state.fill),
        .strokeRect => try x.strokePath(&path),
        .clearRect => {
            const r = path.bounds().intersect(x.state.clip);
            if (r.isEmpty()) return .undefined;
            var canvas = x.target();
            try x.sketch.addClear(&canvas, x.page.engine.lib, r);
            x.painted();
        },
    }
    return .undefined;
}

fn measure(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const style = try x.textStyle();
    const width = Library.Text.widthOf(try x.lineOf(try b.string(vm, c.arg(0))));
    const o = try vm.newObjectWith(x.page.prototype(.TextMetrics), .object);
    const font = style.face.font();
    const scale = style.face.scale(style.size);
    const fields = [_]struct { []const u8, f32 }{
        .{ "width", width },                                 .{ "actualBoundingBoxLeft", 0 },
        .{ "actualBoundingBoxRight", width },                .{ "actualBoundingBoxAscent", style.size * 0.72 },
        .{ "actualBoundingBoxDescent", style.size * 0.2 },   .{ "fontBoundingBoxAscent", font.ascent * scale },
        .{ "fontBoundingBoxDescent", font.descent * scale },
    };
    for (fields) |f| try vm.putNamed(o, f[0], .number(f[1]));
    return .object(o);
}

fn text(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const string = try b.string(vm, c.arg(0));
    const px = try vm.toNumber(c.arg(1));
    const py = try vm.toNumber(c.arg(2));
    if (!std.math.isFinite(px) or !std.math.isFinite(py) or string.len == 0) return .undefined;
    const s = &x.state;
    const lib = x.page.engine.lib;
    const eql = std.mem.eql;
    const style = try x.textStyle();
    const parts = try x.lineOf(string);
    const width = Library.Text.widthOf(parts);
    const ends = eql(u8, s.text_align, "right") or eql(u8, s.text_align, if (try x.isRightToLeft()) "start" else "end");
    const font = style.face.font();
    const scale = style.face.scale(style.size);
    const dx: f32 = if (eql(u8, s.text_align, "center")) -width / 2 else if (ends) -width else 0;
    const dy: f32 = if (eql(u8, s.text_baseline, "middle")) (font.ascent - font.descent) * scale / 2 else if (eql(u8, s.text_baseline, "top") or eql(u8, s.text_baseline, "hanging")) font.ascent * scale else if (eql(u8, s.text_baseline, "bottom") or eql(u8, s.text_baseline, "ideographic")) -font.descent * scale else 0;
    const paint = if (c.native().magic == 0) s.fill else s.stroke;
    var ink = switch (paint) {
        .color => |v| v,
        .gradient => |g| if (g.stops.items.len > 0) g.stops.items[0].color else return .undefined,
    };
    ink.a = @intFromFloat(@round(@as(f32, @floatFromInt(ink.a)) * s.alpha));
    if (ink.a == 0 or s.clip.isEmpty()) return .undefined;
    var canvas = x.target();
    for (parts) |p| try x.sketch.addText(&canvas, lib, p.style, s.transform, .{ @as(f32, @floatCast(px)) + dx + p.x, @as(f32, @floatCast(py)) + dy }, p.text, ink);
    x.painted();
    return .undefined;
}

pub fn drawTextTransformed(canvas: *Canvas, lib: *Library, style: Library.TextStyle, t: Transform, x: f32, y: f32, string: []const u8, ink: Color) Allocator.Error!void {
    if (t.b == 0 and t.c == 0 and t.a == t.d and t.a > 0) {
        const at = t.apply(.{ x, y });
        var scaled = style;
        scaled.size *= t.a;
        scaled.letter_spacing *= t.a;
        return canvas.drawText(lib, scaled, at[0], at[1], string, ink);
    }
    var scratch: std.heap.ArenaAllocator = .init(lib.gpa);
    defer scratch.deinit();
    var it: Library.GlyphIterator = .{ .lib = lib, .style = style, .text = string };
    while (try it.next()) |glyph| {
        _ = scratch.reset(.retain_capacity);
        var path = (try lib.outline(scratch.allocator(), glyph.face, glyph.index, style.size)) orelse continue;
        path.transform = t.compose(.{ .e = x + glyph.x, .f = y + glyph.y });
        path.gpa = lib.gpa;
        try path.fill(canvas, .nonzero, ink, true);
    }
}

const Setting = enum(u32) { lineWidth, globalAlpha, miterLimit, lineDashOffset, shadowBlur, shadowOffsetX, shadowOffsetY, font, textAlign, textBaseline, lineCap, lineJoin, globalCompositeOperation, shadowColor, filter, direction, imageSmoothingQuality, letterSpacing };

fn getSetting(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const s = &x.state;
    return switch (@as(Setting, @fromBackingInt(c.native().magic))) {
        .lineWidth => .number(s.line_width),
        .globalAlpha => .number(s.alpha),
        .miterLimit => .int(10),
        .lineDashOffset => .number(s.dash_offset),
        .shadowBlur, .shadowOffsetX, .shadowOffsetY => .int(0),
        .font => b.text(vm, s.font),
        .textAlign => b.text(vm, s.text_align),
        .textBaseline => b.text(vm, s.text_baseline),
        .lineCap => b.text(vm, s.line_cap),
        .lineJoin => b.text(vm, s.line_join),
        .globalCompositeOperation => b.text(vm, s.composite),
        .shadowColor => b.atom(vm, "rgba(0, 0, 0, 0)"),
        .filter => b.atom(vm, "none"),
        .direction => b.text(vm, s.direction),
        .imageSmoothingQuality => b.atom(vm, "low"),
        .letterSpacing => b.atom(vm, "0px"),
    };
}

fn setSetting(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const s = &x.state;
    const which: Setting = @fromBackingInt(c.native().magic);
    switch (which) {
        .lineWidth, .globalAlpha, .lineDashOffset => {
            const v = try vm.toNumber(c.arg(0));
            if (!std.math.isFinite(v)) return .undefined;
            const f: f32 = @floatCast(v);
            switch (which) {
                .lineWidth => if (f > 0) {
                    s.line_width = f;
                },
                .globalAlpha => if (f >= 0 and f <= 1) {
                    s.alpha = f;
                },
                else => s.dash_offset = f,
            }
        },
        .font, .textAlign, .textBaseline, .lineCap, .lineJoin, .globalCompositeOperation, .direction => {
            const given = try b.string(vm, c.arg(0));
            const v = try x.page.keep(given);
            switch (which) {
                .textAlign => s.text_align = v,
                .textBaseline => s.text_baseline = v,
                .direction => for ([_][]const u8{ "ltr", "rtl", "inherit" }) |known| if (std.mem.eql(u8, v, known)) {
                    s.direction = known;
                },
                .lineCap => s.line_cap = v,
                .lineJoin => s.line_join = v,
                .globalCompositeOperation => s.composite = v,
                else => {
                    if (std.mem.eql(u8, v, s.font)) return .undefined;
                    var style: css.Style = .{};
                    const parent: css.Style = .{ .font_size = 10, .font_family = "sans-serif" };
                    if (!try css.applyFont(b.scratch(vm), &style, &parent, v)) return .undefined;
                    s.font = v;
                    s.font_size = style.font_size;
                    s.font_family = try x.page.keep(style.font_family);
                    s.font_weight = style.font_weight;
                    s.italic = style.italic;
                },
            }
        },
        else => {},
    }
    return .undefined;
}

const gradient_class: HostClass = .{ .name = "CanvasGradient", .finalize = finalizeGradient };

fn finalizeGradient(o: *Object, gpa: Allocator) void {
    const g: *Gradient = @ptrCast(@alignCast(o.data.host.ptr.?));
    g.stops.deinit(gpa);
    gpa.destroy(g);
}

fn createGradient(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const radial = c.native().magic == 1;
    const g = try vm.gpa.create(Gradient);
    g.* = .{ .radial = radial, .from = @splat(0), .to = @splat(0) };
    const o = try vm.newObjectWith(x.page.prototype(.CanvasGradient), .platform);
    o.data = .{ .host = .{ .class = &gradient_class, .ptr = g } };
    if (radial) {
        const v = (try floats(vm, c, 6)) orelse return vm.throwType("The provided double value is non-finite.", .{});
        g.from = v[0..3].*;
        g.to = v[3..6].*;
    } else {
        const v = (try floats(vm, c, 4)) orelse return vm.throwType("The provided double value is non-finite.", .{});
        g.from = .{ v[0], v[1], 0 };
        g.to = .{ v[2], v[3], 0 };
    }
    return .object(o);
}

fn addColorStop(vm: *Vm, c: *const Call) Error!Value {
    const g: *Gradient = @ptrCast(@alignCast(b.hostPointer(c.this, &gradient_class) orelse return vm.throwType("Illegal invocation", .{})));
    const at = try b.float(vm, c.arg(0));
    const string = try b.string(vm, c.arg(1));
    const v = color.parse(string) orelse return b.throwDom(vm, "SyntaxError", "The value provided ('{s}') could not be parsed as a color.", .{string});
    var i = g.stops.items.len;
    while (i > 0 and g.stops.items[i - 1].at > at) i -= 1;
    try g.stops.insert(vm.gpa, i, .{ .at = at, .color = v });
    return .undefined;
}

fn getStyle(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const v = if (c.native().magic == 0) x.state.fill_value else x.state.stroke_value;
    if (v != .undefined) return v;
    return b.atom(vm, "#000000");
}

fn setStyle(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const v = c.arg(0);
    const is_fill = c.native().magic == 0;
    var shown = v;
    const paint: Paint = if (b.hostPointer(v, &gradient_class)) |g| .{ .gradient = @ptrCast(@alignCast(g)) } else blk: {
        if (v.isObject() and b.hostPointer(v, &gradient_class) == null and v.asObject().class == .object) return .undefined;
        const string = try b.string(vm, v);
        const parsed = color.parse(string) orelse return .undefined;
        const a = b.scratch(vm);
        shown = try b.text(vm, if (parsed.a == 255)
            try std.fmt.allocPrint(a, "#{x:0>2}{x:0>2}{x:0>2}", .{ parsed.r, parsed.g, parsed.b })
        else
            try std.fmt.allocPrint(a, "rgba({d}, {d}, {d}, {d})", .{ parsed.r, parsed.g, parsed.b, @round(@as(f64, @floatFromInt(parsed.a)) / 255 * 1000) / 1000 }));
        break :blk .{ .color = parsed };
    };
    if (is_fill) {
        x.state.fill = paint;
        x.state.fill_value = shown;
    } else {
        x.state.stroke = paint;
        x.state.stroke_value = shown;
    }
    return .undefined;
}

fn setLineDash(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    if (!c.arg(0).isObject()) return vm.throwType("The provided value cannot be converted to a sequence.", .{});
    const n: usize = @intCast(@min(64, try vm.lengthOf(c.arg(0).asObject())));
    if (n == 0) {
        x.state.dash = &.{};
        return .undefined;
    }
    const list = try b.scratch(vm).alloc(f32, n);
    for (list, 0..) |*v, i| {
        v.* = try b.float(vm, try vm.get(c.arg(0), .int(@intCast(i))));
        if (v.* < 0) return .undefined;
    }
    if (!std.mem.eql(f32, list, x.state.dash)) x.state.dash = try x.page.arena.allocator().dupe(f32, list);
    return .undefined;
}

fn getLineDash(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const list = try vm.newArray(&.{});
    for (x.state.dash) |v| try list.push(&vm.heap, .number(v));
    return .object(list);
}

fn drawImage(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const n = b.nodeFrom(c.arg(0)) orelse return .undefined;
    var v: [8]f32 = @splat(0);
    const count = @min(8, c.args.len -| 1);
    for (0..count) |i| v[i] = try b.float(vm, c.arg(i + 1));
    try x.settle();
    var canvas = x.target();
    const page = b.pageOfNode(n);
    var natural: [2]f32 = undefined;
    const source = contextOf(n);
    if (source) |s| try flush(vm, s);
    const image = if (source == null) page.imageOf(n) orelse return .undefined else null;
    if (source) |s| natural = .{ @floatFromInt(s.width), @floatFromInt(s.height) } else natural = .{ image.?.natural.width orelse 300, image.?.natural.height orelse 150 };
    if (natural[0] <= 0 or natural[1] <= 0) return .undefined;
    var from: [4]f32 = .{ 0, 0, natural[0], natural[1] };
    var to: [4]f32 = .{ v[0], v[1], natural[0], natural[1] };
    if (count >= 8) {
        from = v[0..4].*;
        to = v[4..8].*;
    } else if (count >= 4) {
        to[2] = v[2];
        to[3] = v[3];
    }
    if (from[2] == 0 or from[3] == 0) return .undefined;
    const t = x.state.transform;
    const top_left = t.apply(.{ to[0], to[1] });
    const bottom_right = t.apply(.{ to[0] + to[2], to[1] + to[3] });
    canvas.clip = canvas.clip.intersect(.{ .left = Canvas.snap(@min(top_left[0], bottom_right[0])), .top = Canvas.snap(@min(top_left[1], bottom_right[1])), .right = Canvas.snap(@max(top_left[0], bottom_right[0])), .bottom = Canvas.snap(@max(top_left[1], bottom_right[1])) });
    const sx = (bottom_right[0] - top_left[0]) / from[2];
    const sy = (bottom_right[1] - top_left[1]) / from[3];
    if (canvas.clip.isEmpty() or sx <= 0 or sy <= 0) return .undefined;
    const left = top_left[0] - from[0] * sx;
    const top = top_left[1] - from[1] * sy;
    if (source) |s| {
        if (s.pixels.len == 0) return .undefined;
        canvas.drawLayer(.{ .width = s.width, .height = s.height, .pixels = s.pixels }, .{ left, top, natural[0] * sx, natural[1] * sy }, x.state.alpha);
    } else try image.?.draw(page.engine.lib, &canvas, natural, left, top, natural[0] * sx, natural[1] * sy, false);
    x.painted();
    return .undefined;
}

fn imageData(vm: *Vm, page: *Page, width: u32, height: u32) Error!struct { Value, []u8 } {
    const o = try vm.newObjectWith(page.prototype(.ImageData), .object);
    const array = try typed_array.newArray(vm, .uint8_clamped, @as(usize, width) * height * 4);
    try vm.putNamed(o, "width", .int(@intCast(width)));
    try vm.putNamed(o, "height", .int(@intCast(height)));
    try vm.putNamed(o, "data", .object(array));
    return .{ .object(o), typed_array.bytesOf(.object(array)).? };
}

pub fn constructImageData(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const from_array = c.arg(0).isObject();
    const width = try vm.toUint32(c.arg(if (from_array) 1 else 0));
    const given = if (from_array) typed_array.bytesOf(c.arg(0)) orelse return vm.throwType("parameter 1 is not a Uint8ClampedArray.", .{}) else null;
    if (width == 0 or width > 16384) return b.throwDom(vm, "IndexSizeError", "The source width is zero or not a number.", .{});
    const height: u32 = if (from_array and c.args.len < 3) @intCast(given.?.len / 4 / width) else @min(16384, try vm.toUint32(c.arg(if (from_array) 2 else 1)));
    const v, const bytes = try imageData(vm, page, width, height);
    if (given) |g| {
        const n = @min(g.len, bytes.len);
        @memcpy(bytes[0..n], g[0..n]);
    }
    return v;
}

fn getImageData(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const creating = c.native().magic == 1;
    const left = if (creating) 0 else try vm.toInt32(c.arg(0));
    const top = if (creating) 0 else try vm.toInt32(c.arg(1));
    const width = @min(16384, try vm.toUint32(c.arg(if (creating) 0 else 2)));
    const height = @min(16384, try vm.toUint32(c.arg(if (creating) 1 else 3)));
    if (width == 0 or height == 0) return b.throwDom(vm, "IndexSizeError", "The source width is 0.", .{});
    const v, const bytes = try imageData(vm, x.page, width, height);
    if (creating) return v;
    try x.settle();
    for (0..height) |row| for (0..width) |column| {
        const px = left +| @as(i32, @intCast(column));
        const py = top +| @as(i32, @intCast(row));
        if (px < 0 or py < 0 or px >= x.width or py >= x.height) continue;
        const pixel = x.pixels[@as(usize, @intCast(py)) * x.width + @as(usize, @intCast(px))];
        const alpha = pixel >> 24;
        if (alpha == 0) continue;
        const out = bytes[(row * width + column) * 4 ..][0..4];
        for (out[0..3], [_]u5{ 16, 8, 0 }) |*channel, shift| channel.* = @intCast(@min(255, ((pixel >> shift & 0xFF) * 255 + alpha / 2) / alpha));
        out[3] = @intCast(alpha);
    };
    return v;
}

fn putImageData(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const bytes = typed_array.bytesOf(try vm.getNamed(c.arg(0), "data")) orelse return vm.throwType("parameter 1 is not of type 'ImageData'.", .{});
    const width = try vm.toUint32(try vm.getNamed(c.arg(0), "width"));
    const left = try vm.toInt32(c.arg(1));
    const top = try vm.toInt32(c.arg(2));
    if (width == 0) return .undefined;
    try x.settle();
    for (0..bytes.len / 4) |i| {
        const px = left +| @as(i32, @intCast(i % width));
        const py = top +| @as(i32, @intCast(i / width));
        if (px < 0 or py < 0 or px >= x.width or py >= x.height) continue;
        const from = bytes[i * 4 ..][0..4];
        x.pixels[@as(usize, @intCast(py)) * x.width + @as(usize, @intCast(px))] = Canvas.pack(.{ .r = from[0], .g = from[1], .b = from[2], .a = from[3] });
    }
    x.painted();
    return .undefined;
}

fn isPointInPath(vm: *Vm, c: *const Call) Error!Value {
    const x = try this(vm, c);
    const given = pathFrom(c.arg(0));
    const at: usize = if (given != null) 1 else 0;
    const px = try b.float(vm, c.arg(at));
    const py = try b.float(vm, c.arg(at + 1));
    var own: Path = .{ .gpa = vm.gpa };
    defer own.deinit();
    if (given) |g| try append(&own, x.state.transform, g);
    return .boolean(try (if (given != null) &own else &x.path).contains(.{ px, py }));
}

fn getCanvas(vm: *Vm, c: *const Call) Error!Value {
    return b.wrap((try this(vm, c)).node);
}

pub fn install(vm: *Vm, page: *Page) Error!void {
    try nodes.method(vm, page, .HTMLCanvasElement, "getContext", getContext, 1, 0);
    try nodes.method(vm, page, .HTMLCanvasElement, "toDataURL", toDataUrl, 0, 0);
    for ([_][]const u8{ "width", "height" }, 0..) |name, i| try nodes.accessor(vm, page, .HTMLCanvasElement, name, canvasSize, setCanvasSize, @intCast(i));
    for (std.enums.values(Plain)) |k| try nodes.method(vm, page, .CanvasRenderingContext2D, @tagName(k), plain, 0, @backingInt(k));
    for (std.enums.values(Turn)) |k| try nodes.method(vm, page, .CanvasRenderingContext2D, @tagName(k), transform, 2, @backingInt(k));
    for (std.enums.values(Draw)) |k| {
        if (k != .addPath) try nodes.method(vm, page, .CanvasRenderingContext2D, @tagName(k), draw, 2, @backingInt(k));
        try nodes.method(vm, page, .Path2D, @tagName(k), draw, 2, @backingInt(k));
    }
    try nodes.method(vm, page, .Path2D, "closePath", closeOwn, 0, 0);
    for (std.enums.values(Finish)) |k| try nodes.method(vm, page, .CanvasRenderingContext2D, @tagName(k), finish, 0, @backingInt(k));
    for (std.enums.values(Block)) |k| try nodes.method(vm, page, .CanvasRenderingContext2D, @tagName(k), block, 4, @backingInt(k));
    for (std.enums.values(Setting)) |k| try nodes.accessor(vm, page, .CanvasRenderingContext2D, @tagName(k), getSetting, setSetting, @backingInt(k));
    try nodes.accessor(vm, page, .CanvasRenderingContext2D, "fillStyle", getStyle, setStyle, 0);
    try nodes.accessor(vm, page, .CanvasRenderingContext2D, "strokeStyle", getStyle, setStyle, 1);
    try nodes.accessor(vm, page, .CanvasRenderingContext2D, "canvas", getCanvas, null, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "getTransform", getTransform, 0, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "measureText", measure, 1, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "fillText", text, 3, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "strokeText", text, 3, 1);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "createLinearGradient", createGradient, 4, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "createRadialGradient", createGradient, 6, 1);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "createPattern", helpers.returnNull, 2, 0);
    try nodes.method(vm, page, .CanvasGradient, "addColorStop", addColorStop, 2, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "setLineDash", setLineDash, 1, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "getLineDash", getLineDash, 0, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "drawImage", drawImage, 3, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "getImageData", getImageData, 4, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "createImageData", getImageData, 2, 1);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "putImageData", putImageData, 3, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "isPointInPath", isPointInPath, 2, 0);
    try nodes.method(vm, page, .CanvasRenderingContext2D, "isPointInStroke", isPointInPath, 2, 0);
}

fn closeOwn(vm: *Vm, c: *const Call) Error!Value {
    if (pathFrom(c.this)) |p| try p.close();
    _ = vm;
    return .undefined;
}
