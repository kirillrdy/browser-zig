const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("../Canvas.zig");
const Path = @import("../Path.zig");
const css = @import("../css/style.zig");
const svg = @import("../image/svg.zig");
const Painter = @import("../paint.zig").Painter;
const Media = @import("../web/media.zig").Media;

const button = 48;
const icon = 20;
const row_center = 48;
const track_top = 24;
const track_inset = 16;

const shade = [_]u8{ 1, 1, 1, 2, 2, 2, 3, 3, 4, 5, 6, 7, 8, 9, 10, 12, 13, 15, 16, 18, 20, 22, 23, 25, 27, 30, 32, 35, 37, 40, 42, 45, 48, 51, 54, 57, 60, 63, 66, 70, 73, 77, 80, 84, 87, 91, 95, 99, 102, 106, 110, 114, 118, 122, 126, 129, 133, 137, 141, 145, 149, 153, 156, 160, 164, 168, 171, 175, 178, 182, 185, 189, 192, 195, 198, 201, 204, 207, 210, 213, 215, 218, 220, 223, 225, 228, 230, 232, 233, 235, 237, 239, 240, 242, 243, 245, 246, 247, 248, 249, 250, 251, 252, 252, 253, 253, 253, 254, 254, 254, 254 };

const Icon = enum {
    play,
    pause,
    loud,
    muted,
    fullscreen,
    more,

    fn shape(i: Icon) []const u8 {
        return switch (i) {
            .play => "M8 5v14l11-7z",
            .pause => "M6 19h4V5H6v14zm8-14v14h4V5h-4z",
            .loud => "M3 9v6h4l5 5V4L7 9H3zm13.5 3c0-1.77-1.02-3.29-2.5-4.03v8.05c1.48-.73 2.5-2.25 2.5-4.02zM14 3.23v2.06c2.89.86 5 3.54 5 6.71s-2.11 5.85-5 6.71v2.06c4.01-.91 7-4.49 7-8.77s-2.99-7.86-7-8.77z",
            .muted => "M16.5 12c0-1.77-1.02-3.29-2.5-4.03v2.21l2.45 2.45c.03-.2.05-.41.05-.63zm2.5 0c0 .94-.2 1.82-.54 2.64l1.51 1.51C20.63 14.91 21 13.5 21 12c0-4.28-2.99-7.86-7-8.77v2.06c2.89.86 5 3.54 5 6.71zM4.27 3L3 4.27 7.73 9H3v6h4l5 5v-6.73l4.25 4.25c-.67.52-1.42.93-2.25 1.18v2.06c1.38-.31 2.63-.95 3.69-1.81L19.73 21 21 19.73l-9-9L4.27 3zM12 4L9.91 6.09 12 8.18V4z",
            .fullscreen => "M7 14H5v5h5v-2H7v-3zm-2-4h2V7h3V5H5v5zm12 7h-3v2h5v-5h-2v3zM14 5v2h3v3h2V5h-5z",
            .more => "M12 8c1.1 0 2-.9 2-2s-.9-2-2-2-2 .9-2 2 .9 2 2 2zm0 2c-1.1 0-2 .9-2 2s.9 2 2 2 2-.9 2-2-.9-2-2-2zm0 6c-1.1 0-2 .9-2 2s.9 2 2 2 2-.9 2-2-.9-2-2-2z",
        };
    }
};

pub const Part = union(enum) { picture, play, mute, other, track: f32 };

pub fn partAt(width: f32, height: f32, x: f32, y: f32) Part {
    const up = height - y;
    if (up < 0 or up > row_center + button / 2) return .picture;
    if (up < track_top + 4) return .{ .track = shareAt(width, x) };
    if (x < button) return .play;
    if (width > 6 * button and x > width - 3 * button and x < width - 2 * button) return .mute;
    return .other;
}

pub fn shareAt(width: f32, x: f32) f32 {
    return std.math.clamp((x - track_inset) / @max(1, width - 2 * track_inset), 0, 1);
}

test partAt {
    try std.testing.expectEqual(.picture, partAt(640, 360, 300, 100));
    try std.testing.expectEqual(.play, partAt(640, 360, 24, 313));
    try std.testing.expectEqual(.mute, partAt(640, 360, 520, 313));
    try std.testing.expectEqual(.other, partAt(640, 360, 300, 313));
    try std.testing.expectEqual(0.5, partAt(640, 360, 320, 339).track);
}

pub fn draw(p: *Painter, m: *const Media, area: Canvas.Rect) Allocator.Error!void {
    if (m.known_duration == 0 or !m.showsControls()) return;
    const scale = p.scale;
    const bottom: f32 = @floatFromInt(area.bottom);
    const left: f32 = @floatFromInt(area.left);
    const right: f32 = @floatFromInt(area.right);
    for (@intCast(@max(0, area.top))..@intCast(@max(0, area.top, area.bottom))) |y| {
        const up: usize = @intFromFloat((bottom - @as(f32, @floatFromInt(y)) - 0.5) / scale);
        if (up < shade.len) p.canvas.fill(.{ .left = area.left, .top = @intCast(y), .right = area.right, .bottom = @intCast(y + 1) }, .{ .r = 0, .g = 0, .b = 0, .a = shade[shade.len - 1 - up] });
    }
    const middle = bottom - row_center * scale;
    const half = button / 2 * scale;
    const player = m.player;
    try drawIcon(p, if (player.running) .pause else .play, left + half, middle);
    try drawIcon(p, .more, right - half, middle);
    if (right - left > 6 * button * scale) {
        try drawIcon(p, .fullscreen, right - 3 * half, middle);
        try drawIcon(p, if (player.volume == 0) .muted else .loud, right - 5 * half, middle);
    }
    const elapsed: f64 = @floatFromInt(@max(0, player.time()));
    const total: f64 = @floatFromInt(m.known_duration);
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    writeTime(&w, elapsed) catch return;
    w.writeAll(" / ") catch return;
    writeTime(&w, total) catch return;
    var style: css.Style = .{ .font_size = 14, .font_family = "sans-serif", .color = .white };
    try p.text(&style, (left - p.x) / scale + button, (middle - p.y) / scale + 5, w.buffered());

    const top = bottom - track_top * scale;
    const start = left + track_inset * scale;
    const end = right - (track_inset + 0.5) * scale;
    if (end <= start) return;
    p.canvas.roundShadow(.{ start, top + 1.5 * scale, end, top + 5.5 * scale }, .empty, 2 * scale, 4 * scale, .{ .r = 0, .g = 0, .b = 0, .a = 102 });
    var track: Path = .{ .gpa = p.lib.gpa };
    defer track.deinit();
    try track.roundedRect(start, top, end, top + 4 * scale, @splat(2 * scale));
    try track.fill(p.canvas, .nonzero, .{ .r = 255, .g = 255, .b = 255, .a = 76 }, true);
    try track.fill(p.canvas, .nonzero, .{ .r = 255, .g = 255, .b = 255, .a = 140 }, true);
    if (elapsed == 0) return;
    track.clear();
    try track.roundedRect(start, top, start + (end - start) * @as(f32, @floatCast(@min(1, elapsed / total))), top + 4 * scale, @splat(2 * scale));
    try track.fill(p.canvas, .nonzero, .white, true);
}

fn drawIcon(p: *Painter, which: Icon, x: f32, y: f32) Allocator.Error!void {
    const factor = p.scale * icon / 24.0;
    var path: Path = .{ .gpa = p.lib.gpa, .transform = .{ .a = factor, .d = factor, .e = x - 12 * factor, .f = y - 12 * factor } };
    defer path.deinit();
    try svg.parsePath(&path, which.shape());
    try path.fill(p.canvas, .nonzero, .white, true);
}

fn writeTime(w: *std.Io.Writer, ns: f64) std.Io.Writer.Error!void {
    const all: u64 = @intFromFloat(ns / std.time.ns_per_s);
    if (all >= 3600) try w.print("{d}:{d:0>2}:{d:0>2}", .{ all / 3600, all / 60 % 60, all % 60 }) else try w.print("{d}:{d:0>2}", .{ all / 60, all % 60 });
}
