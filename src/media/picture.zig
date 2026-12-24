//! Draws a frame of a video, scaled.

const std = @import("std");
const Io = std.Io;
const Canvas = @import("../Canvas.zig");
const Frame = @import("vp9/Decoder.zig").Frame;
const Plane = @import("vp9/predict.zig").Plane;

const lanes = 16;
const Ints = @Vector(lanes, i32);
const Shorts = @Vector(lanes, u16);
const widest = 16384;

/// How red, green and blue follow from a pixel, in 1/65536.
const Matrix = struct {
    black: i32,
    luma: i32,
    red: i32,
    green: [2]i32,
    blue: i32,

    fn init(frame: *const Frame) Matrix {
        const kr: f64, const kb: f64 = switch (frame.colors.matrix) {
            .unknown => if (frame.height >= 720) .{ 0.2126, 0.0722 } else .{ 0.299, 0.114 },
            .bt601 => .{ 0.299, 0.114 },
            .bt709 => .{ 0.2126, 0.0722 },
            .bt2020 => .{ 0.2627, 0.0593 },
        };
        const full = frame.colors.full_range;
        const y: f64 = if (full) 1 else 255.0 / 219.0;
        const c: f64 = if (full) 1 else 255.0 / 224.0;
        const kg = 1 - kr - kb;
        return .{
            .black = if (full) 0 else 16,
            .luma = fixed(y),
            .red = fixed(c * 2 * (1 - kr)),
            .green = .{ fixed(c * 2 * (1 - kb) * kb / kg), fixed(c * 2 * (1 - kr) * kr / kg) },
            .blue = fixed(c * 2 * (1 - kb)),
        };
    }

    fn fixed(x: f64) i32 {
        return @intFromFloat(@round(x * 65536));
    }
};

/// Where the pixels of a line come from.
const Axis = struct {
    size: i64,
    step: i64,
    first: i64,

    fn init(size: u32, out: i32) Axis {
        const step = @divTrunc(@as(i64, size) << 16, out);
        return .{ .size = size, .step = step, .first = @divTrunc(step, 2) - 32768 };
    }

    const Sample = struct { index: u32, share: u16 };

    /// The source pixel and the share of the next one, in 1/256.
    fn at(a: Axis, i: i64) Sample {
        const v = std.math.clamp(a.first + i * a.step, 0, (a.size - 1) << 16);
        return .{ .index = @intCast(v >> 16), .share = @intCast(v >> 8 & 255) };
    }
};

const Job = struct {
    canvas: *Canvas,
    frame: *const Frame,
    area: Canvas.Rect,
    shown: Canvas.Rect,
    columns: [2][]const Axis.Sample,
    invert: bool,
    matrix: Matrix,

    fn run(j: *const Job, top: i32, bottom: i32) void {
        var lines: [3][widest + lanes]u8 = undefined;
        const width: usize = @intCast(j.shown.right - j.shown.left);
        var row = top;
        while (row < bottom) : (row += 1) {
            for (&lines, &j.frame.planes, 0..) |*line, *plane, i| {
                const vertical: Axis = .init(plane.height, j.area.bottom - j.area.top);
                scaleLine(plane, vertical.at(row - j.area.top), j.columns[@min(i, 1)], line);
            }
            const y: usize = @intCast(row);
            const out = j.canvas.pixels[y * j.canvas.width + @as(usize, @intCast(j.shown.left)) ..][0..width];
            j.convert(&lines, out);
        }
    }

    fn convert(j: *const Job, lines: *const [3][widest + lanes]u8, out: []u32) void {
        const m = &j.matrix;
        var x: usize = 0;
        while (x < out.len) : (x += lanes) {
            const luma = (load(&lines[0], x) - splat(m.black)) * splat(m.luma) + splat(32768);
            const u = load(&lines[1], x) - splat(128);
            const v = load(&lines[2], x) - splat(128);
            const red = clamp(luma + v * splat(m.red));
            const green = clamp(luma - u * splat(m.green[0]) - v * splat(m.green[1]));
            const blue = clamp(luma + u * splat(m.blue));
            const Words = @Vector(lanes, u32);
            var pixels: Words = @as(Words, @splat(0xFF000000)) | red << @splat(16) | green << @splat(8) | blue;
            if (j.invert) pixels ^= @splat(0xFFFFFF);
            const list: [lanes]u32 = pixels;
            const count = @min(lanes, out.len - x);
            @memcpy(out[x..][0..count], list[0..count]);
        }
    }

    fn load(line: *const [widest + lanes]u8, x: usize) Ints {
        return @as(@Vector(lanes, u8), line[x..][0..lanes].*);
    }

    fn splat(v: i32) Ints {
        return @splat(v);
    }

    fn clamp(v: Ints) @Vector(lanes, u32) {
        return @intCast(@min(@max(v >> @splat(16), splat(0)), splat(255)));
    }
};

fn scaleLine(plane: *const Plane, row: Axis.Sample, columns: []const Axis.Sample, out: *[widest + lanes]u8) void {
    var mixed: [widest + lanes]u8 = undefined;
    const upper = plane.data + row.index * plane.stride;
    const source: [*]const u8 = if (row.share == 0) upper else blk: {
        const lower = upper + plane.stride;
        const first = columns[0].index;
        const end = @min(plane.width, columns[columns.len - 1].index + 2);
        var x: usize = first;
        while (x < end) : (x += lanes) {
            var a: @Vector(lanes, u8) = undefined;
            var b: @Vector(lanes, u8) = undefined;
            if (x + lanes <= plane.stride) {
                a = upper[x..][0..lanes].*;
                b = lower[x..][0..lanes].*;
            } else {
                var left: [lanes]u8 = undefined;
                var right: [lanes]u8 = undefined;
                for (&left, &right, x..) |*l, *r, from| {
                    l.* = upper[@min(from, plane.width - 1)];
                    r.* = lower[@min(from, plane.width - 1)];
                }
                a = left;
                b = right;
            }
            const share: Shorts = @splat(row.share);
            const value = (@as(Shorts, a) * (@as(Shorts, @splat(256)) - share) + @as(Shorts, b) * share + @as(Shorts, @splat(128))) >> @splat(8);
            mixed[x..][0..lanes].* = @as(@Vector(lanes, u8), @intCast(value));
        }
        break :blk &mixed;
    };
    for (out[0..columns.len], columns) |*o, c| {
        const a: u32 = source[c.index];
        const b: u32 = source[@min(c.index + 1, plane.width - 1)];
        o.* = @intCast((a * (256 - @as(u32, c.share)) + b * c.share + 128) >> 8);
    }
}

pub fn draw(io: Io, canvas: *Canvas, frame: *const Frame, area: Canvas.Rect, invert: bool) void {
    const shown = area.intersect(canvas.clip);
    if (shown.isEmpty()) return;
    const width: usize = @intCast(shown.right - shown.left);
    if (width > widest) return;
    var samples: [2][widest]Axis.Sample = undefined;
    for (&samples, [2]u32{ frame.planes[0].width, frame.planes[1].width }) |*list, size| {
        const axis: Axis = .init(size, area.right - area.left);
        for (list[0..width], 0..) |*s, i| s.* = axis.at(shown.left - area.left + @as(i64, @intCast(i)));
    }
    const job: Job = .{
        .canvas = canvas,
        .frame = frame,
        .area = area,
        .shown = shown,
        .columns = .{ samples[0][0..width], samples[1][0..width] },
        .invert = invert,
        .matrix = .init(frame),
    };
    var group: Io.Group = .init;
    const step = 64;
    var top = shown.top;
    while (top < shown.bottom) : (top += step) group.async(io, Job.run, .{ &job, top, @min(top + step, shown.bottom) });
    group.await(io) catch {};
}
