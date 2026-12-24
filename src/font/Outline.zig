//! A glyph shape made of closed quadratic contours, with y pointing up.

const std = @import("std");
const Path = @import("../Path.zig");

const Outline = @This();

points: []Point,
/// Index one past the last point of each contour.
ends: []const u32,

pub const Point = struct { x: i32, y: i32, on: bool };

/// Appends the outline, given in 1/64 pixels, to a path with y pointing down.
/// Consecutive off-curve points imply an on-curve point halfway between them.
pub fn addTo(o: Outline, path: *Path, offset: f32) std.mem.Allocator.Error!void {
    var start: usize = 0;
    for (o.ends) |end| {
        defer start = end;
        if (end <= start + 1) continue;
        const points = o.points[start..end];
        const last = points[points.len - 1];
        var body = points[1..];
        const first = if (points[0].on) place(points[0], offset) else if (last.on) blk: {
            body = points[0 .. points.len - 1];
            break :blk place(last, offset);
        } else blk: {
            body = points;
            break :blk place(middle(last, points[0]), offset);
        };
        try path.moveTo(first);
        var control: ?Point = null;
        for (body) |p| {
            const to = place(p, offset);
            if (p.on) {
                if (control) |c| try path.quadTo(place(c, offset), to) else try path.lineTo(to);
                control = null;
            } else {
                if (control) |c| try path.quadTo(place(c, offset), place(middle(c, p), offset));
                control = p;
            }
        }
        if (control) |c| try path.quadTo(place(c, offset), first);
        try path.close();
    }
}

fn place(p: Point, offset: f32) Path.Point {
    return .{ @as(f32, @floatFromInt(p.x)) / 64 + offset, -@as(f32, @floatFromInt(p.y)) / 64 };
}

/// Rounds towards zero, like FreeType and its descendants.
fn middle(a: Point, b: Point) Point {
    return .{ .x = @divTrunc(a.x + b.x, 2), .y = @divTrunc(a.y + b.y, 2), .on = true };
}
