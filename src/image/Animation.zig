const std = @import("std");
const Allocator = std.mem.Allocator;
const Bitmap = @import("png.zig").Bitmap;
const gif = @import("gif.zig");
const png = @import("png.zig");
const webp = @import("webp.zig");

const Animation = @This();

width: u32,
height: u32,
frames: []Frame,
source: Source,
plays: ?u32,
arena: Allocator = undefined,
started: f64 = 0,
target: usize = 0,
asked: Moment = .{},
due: ?f64 = null,
is_shown: bool = false,

still: []const Bitmap = &.{},
canvas: []const Bitmap = &.{},
kept: []u32 = &.{},
drawn: usize = 0,
has_canvas: bool = false,
has_levels: bool = false,

pub const Source = union(enum) {
    gif: []const gif.Source,
    png: png.Frames,
    webp: []const webp.Source,

    fn decode(s: Source, gpa: Allocator, index: usize, frame: Frame) ![]u32 {
        return switch (s) {
            .gif => |list| list[index].decode(gpa, frame.width, frame.height),
            .png => |all| all.decode(gpa, index, frame.width, frame.height),
            .webp => |list| list[index].decodeForPainting(gpa, frame.width, frame.height),
        };
    }
};

pub const Frame = struct {
    left: u32,
    top: u32,
    width: u32,
    height: u32,
    delay: u32,
    disposal: enum { keep, background, previous } = .keep,
    blends: bool = true,
    is_fresh: bool = false,
    ends: f64 = 0,

    fn covers(f: Frame, width: u32, height: u32) bool {
        return f.left == 0 and f.top == 0 and f.width >= width and f.height >= height;
    }

    fn visible(f: Frame, to: Bitmap) [2]u32 {
        if (f.left >= to.width or f.top >= to.height) return .{ 0, 0 };
        return .{ @min(f.width, to.width - f.left), @min(f.height, to.height - f.top) };
    }

    fn rowOf(f: Frame, to: Bitmap, y: usize) []u32 {
        return to.pixels[(f.top + y) * to.width + f.left ..][0..f.visible(to)[0]];
    }

    fn place(f: Frame, to: Bitmap, pixels: []const u32) void {
        for (0..f.visible(to)[1]) |y| {
            const row = f.rowOf(to, y);
            const from = pixels[y * f.width ..][0..row.len];
            if (f.blends) blend(row, from) else @memcpy(row, from);
        }
    }

    /// The whole picture with only this frame on it. Takes over the pixels.
    pub fn alone(f: Frame, gpa: Allocator, width: u32, height: u32, pixels: []u32) Allocator.Error!Bitmap {
        if (f.width == width and f.height == height) return .{ .width = width, .height = height, .pixels = pixels };
        defer gpa.free(pixels);
        const all = try gpa.alloc(u32, @as(usize, width) * height);
        @memset(all, 0);
        const bitmap: Bitmap = .{ .width = width, .height = height, .pixels = all };
        f.place(bitmap, pixels);
        return bitmap;
    }

    fn clear(f: Frame, to: Bitmap) void {
        for (0..f.visible(to)[1]) |y| @memset(f.rowOf(to, y), 0);
    }
};

const Moment = struct { at: f64 = 0, loop: f64 = 0 };

pub const max_frames = 1 << 16;
const max_pixels = 1 << 25;
const pixels_per_step = 8 << 20;

pub fn init(width: u32, height: u32, frames: []Frame, source: Source, plays: ?u32) ?Animation {
    if (frames.len < 2 or @as(u64, width) * height > max_pixels) return null;
    var ends: f64 = 0;
    for (frames, 0..) |*f, i| {
        ends += @floatFromInt(if (f.delay <= 10) 100 else f.delay);
        f.ends = ends;
        f.is_fresh = i == 0 or (!f.blends and f.covers(width, height));
        if (i > 0 and frames[i - 1].disposal == .background and (frames[i - 1].is_fresh or frames[i - 1].covers(width, height))) f.is_fresh = true;
    }
    return .{ .width = width, .height = height, .frames = frames, .source = source, .plays = plays };
}

fn blend(under: []u32, over: []const u32) void {
    for (under, over) |*to, pixel| {
        const alpha = pixel >> 24;
        if (alpha == 0) continue;
        to.* = if (alpha == 255) pixel else mixed(to.*, pixel, 256 - alpha);
    }
}

fn mixed(under: u32, over: u32, rest: u32) u32 {
    const V = @Vector(4, u16);
    const scaled = @as(V, @as(@Vector(4, u8), @bitCast(under))) * @as(V, @splat(@intCast(rest))) >> @splat(8);
    return @bitCast(@as(@Vector(4, u8), @intCast(@min(@as(V, @splat(255)), scaled + @as(@Vector(4, u8), @bitCast(over))))));
}

pub fn seek(a: *Animation, now: f64) void {
    const total = a.frames[a.frames.len - 1].ends;
    const elapsed = @max(0, now - a.started);
    const loop = @floor(elapsed / total);
    if (a.plays) |n| if (loop >= @as(f64, @floatFromInt(n))) {
        a.target = a.frames.len - 1;
        a.asked = .{ .at = now, .loop = @floatFromInt(n - 1) };
        a.due = null;
        return;
    };
    const within = elapsed - loop * total;
    const index = std.sort.partitionPoint(Frame, a.frames, within, struct {
        fn isOver(at: f64, f: Frame) bool {
            return f.ends <= at;
        }
    }.isOver);
    a.target = @min(index, a.frames.len - 1);
    a.asked = .{ .at = now, .loop = loop };
    a.due = a.started + loop * total + a.frames[a.target].ends;
}

pub fn picture(a: *Animation, gpa: Allocator, width: u32, height: u32) Allocator.Error![]const Bitmap {
    if (a.target == 0) return a.still;
    if (!a.has_canvas or a.drawn != a.target) try a.advance(gpa);
    const is_reduced = a.width / 2 >= width or a.height / 2 >= height;
    if (!is_reduced) return a.canvas[0..1];
    if (!a.has_levels) {
        for (a.canvas[1..], a.canvas[0 .. a.canvas.len - 1]) |half, full| full.halve(half);
        a.has_levels = true;
    }
    return a.canvas;
}

fn advance(a: *Animation, gpa: Allocator) Allocator.Error!void {
    if (a.canvas.len == 0) a.canvas = try a.still[0].emptyLevels(a.arena);
    const canvas = a.canvas[0];
    var from = a.target;
    while (!a.frames[from].is_fresh) from -= 1;
    var next = if (a.has_canvas and a.drawn < a.target and a.drawn >= from) a.drawn + 1 else from;
    var spent: usize = 0;
    a.has_levels = false;
    while (next <= a.target) : (next += 1) {
        const frame = a.frames[next];
        if (spent >= pixels_per_step) return a.fallBehind();
        if (next > from) try a.dispose(canvas) else @memset(canvas.pixels, 0);
        if (frame.disposal == .previous) try a.keep(canvas);
        a.has_canvas = true;
        a.drawn = next;
        spent += @as(usize, frame.width) * frame.height;
        if (next == 0) {
            @memcpy(canvas.pixels, a.still[0].pixels);
            continue;
        }
        const pixels = a.source.decode(gpa, next, frame) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer gpa.free(pixels);
        frame.place(canvas, pixels);
    }
}

fn dispose(a: *Animation, canvas: Bitmap) Allocator.Error!void {
    const frame = a.frames[a.drawn];
    switch (frame.disposal) {
        .keep => {},
        .background => frame.clear(canvas),
        .previous => for (0..frame.visible(canvas)[1]) |y| {
            const row = frame.rowOf(canvas, y);
            @memcpy(row, a.kept[(frame.top + y) * canvas.width + frame.left ..][0..row.len]);
        },
    }
}

fn keep(a: *Animation, canvas: Bitmap) Allocator.Error!void {
    if (a.kept.len == 0) a.kept = try a.arena.alloc(u32, canvas.pixels.len);
    @memcpy(a.kept, canvas.pixels);
}

fn fallBehind(a: *Animation) void {
    const frame = a.drawn;
    const begins = if (frame == 0) 0 else a.frames[frame - 1].ends;
    a.started = a.asked.at - a.asked.loop * a.frames[a.frames.len - 1].ends - begins - 0.01;
    a.seek(a.asked.at);
}

pub const Stage = struct {
    gpa: Allocator,
    now: f64 = 0,
    shown: std.ArrayList(*Animation) = .empty,

    pub fn deinit(s: *Stage) void {
        s.shown.deinit(s.gpa);
    }

    pub fn begin(s: *Stage, now: f64) *Stage {
        for (s.shown.items) |a| a.is_shown = false;
        s.shown.clearRetainingCapacity();
        s.now = now;
        return s;
    }

    pub fn show(s: *Stage, a: *Animation) Allocator.Error!void {
        if (a.is_shown) return;
        try s.shown.append(s.gpa, a);
        a.is_shown = true;
        a.seek(s.now);
    }

    pub fn forget(s: *Stage, a: *Animation) void {
        const i = std.mem.findScalar(*Animation, s.shown.items, a) orelse return;
        _ = s.shown.swapRemove(i);
        a.is_shown = false;
    }

    pub fn next(s: *const Stage) ?f64 {
        var at: ?f64 = null;
        for (s.shown.items) |a| if (a.due) |due| {
            at = @min(at orelse due, due);
        };
        return at;
    }

    pub fn hasNews(s: *Stage, now: f64) bool {
        var has_news = false;
        for (s.shown.items) |a| if (a.due) |due| if (due <= now) {
            a.due = null;
            has_news = true;
        };
        return has_news;
    }
};

fn expectFrames(name: []const u8, plays: u32, times: []const f64, wanted: []const u32) !void {
    const Image = @import("../Image.zig");
    const gpa = std.testing.allocator;
    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, name, gpa, .unlimited);
    defer gpa.free(data);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = (try Image.decode(gpa, arena.allocator(), std.testing.io, data)).?.animation.?;
    try std.testing.expectEqual(plays, a.plays);
    for ([_]usize{ 0, 2, 1, 0 }) |turned| for (0..times.len) |i| {
        const at = (i + turned) % times.len;
        a.seek(times[at]);
        const shown = (try a.picture(gpa, a.width, a.height))[0];
        try std.testing.expectEqual(wanted[at], std.hash.Crc32.hash(std.mem.sliceAsBytes(shown.pixels)));
    };
    a.seek(1e9);
    try std.testing.expectEqual(a.frames.len - 1, a.target);
    try std.testing.expectEqual(null, a.due);
}

test "frames are put together as Chromium does, in any order" {
    try expectFrames("testdata/images/moving.gif", 1, &.{ 1, 75, 145, 215 }, &.{ 1020211145, 2655093206, 1678579256, 1823503570 });
    try expectFrames("testdata/images/moving.png", 2, &.{ 1, 205, 405 }, &.{ 3348189939, 50207851, 2541417713 });
    try expectFrames("testdata/images/moving.webp", 2, &.{ 1, 55, 155, 355 }, &.{ 3925662248, 3226757228, 1420535316, 1863214200 });
}

test "a slow machine falls behind instead of decoding ever more at once" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const width = 4096;
    const height = 1024;
    const still = try arena.allocator().alloc(u32, width * height);
    @memset(still, 0xFF000000);
    const list = try arena.allocator().alloc(webp.Source, 10);
    @memset(list, .{ .data = &.{}, .alpha = null, .is_lossless = false });
    var frames: [10]Frame = @splat(.{ .left = 0, .top = 0, .width = width, .height = height, .delay = 50 });
    var a = init(width, height, &frames, .{ .webp = list }, null).?;
    a.arena = arena.allocator();
    a.still = &.{.{ .width = width, .height = height, .pixels = still }};
    a.seek(475);
    try std.testing.expectEqual(9, a.target);
    _ = try a.picture(gpa, width, height);
    try std.testing.expectEqual(1, a.drawn);
    try std.testing.expectEqual(1, a.target);
    a.seek(475 + 51);
    try std.testing.expectEqual(2, a.target);
}
