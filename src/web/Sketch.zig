//! The drawing that a 2D canvas still has to do. Outlines are turned into masks on other threads while
//! the script goes on, and `settle` puts them on the pixels in the order in which they were drawn.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = @import("../Arena.zig");
const Canvas = @import("../Canvas.zig");
const Color = @import("../css/color.zig").Color;
const Library = @import("../font/Library.zig");
const Path = @import("../Path.zig");
const Rasterizer = @import("../Rasterizer.zig");
const canvas = @import("canvas.zig");

const Sketch = @This();

gpa: Allocator,
io: Io,
/// Never moves once there is a batch in it, as other threads read it.
batches: std.ArrayList(*Batch) = .empty,
spare: std.ArrayList(*Batch) = .empty,
/// How many batches are complete, and how many of those a thread has taken.
sent: std.atomic.Value(usize) = .init(0),
taken: std.atomic.Value(usize) = .init(0),
helpers: std.atomic.Value(usize) = .init(0),
group: Io.Group = .init,
area: usize = 0,

const batch_size = 32;
const batch_points = 1024;
const most_batches = 256;
const most_area = 1 << 26;
const most_helpers = 12;
const most_spare = 16;
const most_kept = 2 << 20;

pub const Ink = union(enum) { color: Color, gradient: struct { gradient: canvas.Gradient, alpha: f32 } };

pub const Stroke = struct { width: f32, dash: []const f32, dash_offset: f32, transform: Path.Transform };

const Shape = struct {
    path: Path,
    rule: Path.FillRule,
    stroke: ?Stroke,
    ink: Ink,
    mask: Allocator.Error!Rasterizer.Mask = .{},

    fn render(s: *Shape, clip: Canvas.Rect) void {
        s.mask = s.draw(clip);
    }

    fn draw(s: *Shape, clip: Canvas.Rect) Allocator.Error!Rasterizer.Mask {
        const stroke = s.stroke orelse return s.path.maskWithin(s.rule, clip);
        var outline = (try canvas.outlineOf(s.path.gpa, &s.path, stroke)) orelse return .{};
        defer outline.deinit();
        return outline.maskWithin(.nonzero, clip);
    }
};

const Text = struct { style: Library.TextStyle, transform: Path.Transform, at: Path.Point, text: []const u8, ink: Color };

const Command = struct {
    clip: Canvas.Rect,
    work: union(enum) { shape: Shape, rect: struct { area: Canvas.Rect, color: Color }, text: Text, clear },
};

/// Everything its commands need is in `arena`, which belongs to one thread at a time.
const Batch = struct {
    arena: Arena,
    commands: [batch_size]Command = undefined,
    count: usize = 0,
    points: usize = 0,

    fn run(b: *Batch) void {
        for (b.commands[0..b.count]) |*c| if (c.work == .shape) c.work.shape.render(c.clip);
    }
};

pub fn deinit(s: *Sketch) void {
    s.discard();
    for (s.spare.items) |b| s.destroy(b);
    s.spare.deinit(s.gpa);
    s.batches.deinit(s.gpa);
}

fn take(s: *Sketch) ?*Batch {
    var i = s.taken.load(.monotonic);
    while (i < s.sent.load(.acquire)) i = s.taken.cmpxchgWeak(i, i + 1, .monotonic, .monotonic) orelse return s.batches.items.ptr[i];
    return null;
}

fn help(s: *Sketch) void {
    while (true) {
        while (s.take()) |b| b.run();
        _ = s.helpers.fetchSub(1, .seq_cst);
        // A batch that was sent just before that may have been left to this thread.
        if (s.taken.load(.seq_cst) >= s.sent.load(.seq_cst)) return;
        _ = s.helpers.fetchAdd(1, .seq_cst);
    }
}

fn send(s: *Sketch) void {
    s.sent.store(s.batches.items.len, .seq_cst);
    if (s.helpers.load(.seq_cst) >= most_helpers) return;
    _ = s.helpers.fetchAdd(1, .seq_cst);
    s.group.concurrent(s.io, help, .{s}) catch {
        _ = s.helpers.fetchSub(1, .seq_cst);
    };
}

pub fn discard(s: *Sketch) void {
    s.taken.store(s.batches.items.len, .seq_cst);
    s.group.await(s.io) catch {};
    for (s.batches.items) |b| {
        const is_kept = s.spare.items.len < most_spare and b.arena.reset(.{ .retain_with_limit = most_kept });
        if (is_kept) if (s.spare.append(s.gpa, b)) continue else |_| {};
        s.destroy(b);
    }
    s.batches.clearRetainingCapacity();
    s.sent.store(0, .seq_cst);
    s.taken.store(0, .seq_cst);
    s.area = 0;
}

fn destroy(s: *Sketch, b: *Batch) void {
    b.arena.deinit();
    s.gpa.destroy(b);
}

/// The batch that the next command goes to.
fn open(s: *Sketch, target: *Canvas, lib: *Library) Allocator.Error!*Batch {
    if (s.batches.items.len >= most_batches or s.area >= most_area) try s.settle(target, lib);
    if (s.batches.items.len == s.sent.load(.monotonic)) {
        try s.batches.ensureTotalCapacityPrecise(s.gpa, most_batches);
        const b = s.spare.pop() orelse blk: {
            const b = try s.gpa.create(Batch);
            b.arena = .init(s.gpa);
            break :blk b;
        };
        b.count = 0;
        b.points = 0;
        s.batches.appendAssumeCapacity(b);
    }
    return s.batches.items[s.batches.items.len - 1];
}

fn add(s: *Sketch, b: *Batch, command: Command, points: usize) void {
    b.commands[b.count] = command;
    b.count += 1;
    b.points += points;
    if (b.count == batch_size or b.points >= batch_points) s.send();
}

pub fn addShape(s: *Sketch, target: *Canvas, lib: *Library, path: *const Path, rule: Path.FillRule, stroke: ?Stroke, ink: Ink) Allocator.Error!void {
    const b = try s.open(target, lib);
    if (stroke == null and ink == .color) if (wholePixels(path)) |area| {
        return s.add(b, .{ .clip = target.clip, .work = .{ .rect = .{ .area = area, .color = ink.color } } }, 0);
    };
    const a = b.arena.allocator();
    var kept = ink;
    if (kept == .gradient) kept.gradient.gradient.stops = try ink.gradient.gradient.stops.clone(a);
    var own: Path = .{ .gpa = a, .transform = path.transform };
    try own.verbs.appendSlice(a, path.verbs.items);
    try own.points.appendSlice(a, path.points.items);
    const box = path.bounds().intersect(target.clip);
    if (stroke != null) {
        s.area += target.pixels.len / 4;
    } else if (!box.isEmpty()) s.area += @as(usize, @intCast(box.right - box.left)) * @as(usize, @intCast(box.bottom - box.top));
    s.add(b, .{ .clip = target.clip, .work = .{ .shape = .{ .path = own, .rule = rule, .stroke = stroke, .ink = kept } } }, path.points.items.len);
}

/// The area of a rectangle without partly covered pixels, which needs no mask.
fn wholePixels(path: *const Path) ?Canvas.Rect {
    if (!std.meta.eql(path.transform, .{})) return null;
    const edges = path.asRect() orelse return null;
    for (edges) |v| if (@abs(v) >= Rasterizer.limit or v != @floor(v)) return null;
    return .{ .left = @intFromFloat(edges[0]), .top = @intFromFloat(edges[1]), .right = @intFromFloat(edges[2]), .bottom = @intFromFloat(edges[3]) };
}

pub fn addText(s: *Sketch, target: *Canvas, lib: *Library, style: Library.TextStyle, transform: Path.Transform, at: Path.Point, text: []const u8, ink: Color) Allocator.Error!void {
    const b = try s.open(target, lib);
    const own = try b.arena.allocator().dupe(u8, text);
    s.add(b, .{ .clip = target.clip, .work = .{ .text = .{ .style = style, .transform = transform, .at = at, .text = own, .ink = ink } } }, 0);
}

pub fn addClear(s: *Sketch, target: *Canvas, lib: *Library, area: Canvas.Rect) Allocator.Error!void {
    const b = try s.open(target, lib);
    s.add(b, .{ .clip = area, .work = .clear }, 0);
}

pub fn settle(s: *Sketch, target: *Canvas, lib: *Library) Allocator.Error!void {
    if (s.batches.items.len == 0) return;
    s.sent.store(s.batches.items.len, .seq_cst);
    while (s.take()) |b| b.run();
    s.group.await(s.io) catch {};
    defer s.discard();
    const saved = target.clip;
    defer target.clip = saved;
    for (s.batches.items) |b| for (b.commands[0..b.count]) |*c| {
        target.clip = c.clip;
        switch (c.work) {
            .shape => |*x| {
                const mask = try x.mask;
                switch (x.ink) {
                    .color => |v| target.drawMask(mask, 0, 0, v, null),
                    .gradient => |*g| Path.shadeMask(target, mask, &g.gradient, g.alpha),
                }
            },
            .rect => |r| target.fill(r.area, r.color),
            .text => |*t| try canvas.drawTextTransformed(target, lib, t.style, t.transform, t.at[0], t.at[1], t.text, t.ink),
            .clear => for (@intCast(c.clip.top)..@intCast(c.clip.bottom)) |y| {
                @memset(target.pixels[y * target.width ..][@intCast(c.clip.left)..@intCast(c.clip.right)], 0);
            },
        }
    };
}

test "a sketch draws what drawing at once does" {
    const gpa = std.testing.allocator;
    const side = 64;
    var now: [side * side]u32 = @splat(0);
    var later: [side * side]u32 = @splat(0);
    var at_once: Canvas = .init(&now, side, side);
    var target: Canvas = .init(&later, side, side);
    var s: Sketch = .{ .gpa = gpa, .io = std.testing.io };
    defer s.deinit();
    for (0..100) |i| {
        var path: Path = .{ .gpa = gpa };
        defer path.deinit();
        const k: f32 = @floatFromInt(i % 50);
        try path.moveTo(.{ k, 3 });
        try path.cubicTo(.{ 60, k }, .{ 40, 60 }, .{ k / 2, 50 });
        try path.close();
        const ink: Color = .{ .r = @intCast(i * 2), .g = 90, .b = 10, .a = 200 };
        const width: ?Stroke = if (i % 3 == 0) .{ .width = 2.5, .dash = &.{}, .dash_offset = 0, .transform = .{} } else null;
        try s.addShape(&target, undefined, &path, .nonzero, width, .{ .color = ink });
        if (width) |w| {
            var outline = (try canvas.outlineOf(gpa, &path, w)).?;
            defer outline.deinit();
            try outline.fill(&at_once, .nonzero, ink, true);
        } else try path.fill(&at_once, .nonzero, ink, true);
        if (i % 7 == 0) {
            var box: Path = .{ .gpa = gpa };
            defer box.deinit();
            const inset: f32 = if (i % 2 == 0) 0 else 0.5;
            const corners = [_]Path.Point{ .{ k - 9 + inset, 4 }, .{ k + 20, 4 }, .{ k + 20, 70 }, .{ k - 9 + inset, 70 } };
            try box.moveTo(corners[0]);
            for (corners[1..]) |p| try box.lineTo(p);
            try box.close();
            const tint: Color = .{ .r = 20, .g = @intCast(i), .b = 90, .a = if (i % 3 == 0) 255 else 77 };
            try s.addShape(&target, undefined, &box, .nonzero, null, .{ .color = tint });
            try box.fill(&at_once, .nonzero, tint, true);
        }
        if (i == 70) {
            const area: Canvas.Rect = .{ .left = 5, .top = 5, .right = 30, .bottom = 20 };
            try s.addClear(&target, undefined, area);
            for (5..20) |y| @memset(now[y * side ..][5..30], 0);
        }
    }
    try s.settle(&target, undefined);
    try std.testing.expectEqualSlices(u32, &now, &later);
}
