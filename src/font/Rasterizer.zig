//! Converts closed outlines to antialiased coverage masks.
//!
//! Each edge adds its exact signed area to an accumulation buffer; a running sum
//! along each row then gives coverage under the nonzero rule (for outlines that
//! do not overlap themselves).

const std = @import("std");
const Allocator = std.mem.Allocator;

const Rasterizer = @This();

lines: std.ArrayList([2][2]f32) = .empty,

pub const Mask = struct {
    /// Offset of the top-left pixel from the origin; y points down.
    left: i32 = 0,
    top: i32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    coverage: []const u8 = "",
};

const max_dimension = 4096;

pub fn deinit(r: *Rasterizer, gpa: Allocator) void {
    r.lines.deinit(gpa);
}

pub fn line(r: *Rasterizer, gpa: Allocator, a: [2]f32, b: [2]f32) Allocator.Error!void {
    if (a[0] == b[0] and a[1] == b[1]) return;
    try r.lines.append(gpa, .{ a, b });
}

pub fn quad(r: *Rasterizer, gpa: Allocator, a: [2]f32, c: [2]f32, b: [2]f32) Allocator.Error!void {
    // The deviation from a chord shrinks with the square of the segment count.
    const ddx = a[0] - 2 * c[0] + b[0];
    const ddy = a[1] - 2 * c[1] + b[1];
    const deviation = @sqrt(ddx * ddx + ddy * ddy);
    const n: usize = @intFromFloat(std.math.clamp(@ceil(@sqrt(deviation * 2)), 1, 32));
    var from = a;
    for (1..n + 1) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        const u = 1 - t;
        const to: [2]f32 = if (i == n) b else .{
            u * u * a[0] + 2 * u * t * c[0] + t * t * b[0],
            u * u * a[1] + 2 * u * t * c[1] + t * t * b[1],
        };
        try r.line(gpa, from, to);
        from = to;
    }
}

/// Rasterizes and clears the accumulated outline. Caller owns `coverage`.
pub fn finish(r: *Rasterizer, gpa: Allocator) Allocator.Error!Mask {
    defer r.lines.clearRetainingCapacity();
    if (r.lines.items.len == 0) return .{};
    var min: [2]f32 = @splat(std.math.inf(f32));
    var max: [2]f32 = @splat(-std.math.inf(f32));
    for (r.lines.items) |l| for (l) |p| for (0..2) |i| {
        min[i] = @min(min[i], p[i]);
        max[i] = @max(max[i], p[i]);
    };
    for (0..2) |i| {
        min[i] = @floor(min[i]);
        max[i] = @ceil(max[i]);
        if (!(@abs(min[i]) < 1e6) or !(max[i] - min[i] <= max_dimension)) return .{};
    }
    const width: usize = @intFromFloat(@max(1, max[0] - min[0]));
    const height: usize = @intFromFloat(@max(1, max[1] - min[1]));

    // One spare column absorbs the carry of edges on the right border.
    const stride = width + 2;
    const cells = try gpa.alloc(f32, stride * height);
    defer gpa.free(cells);
    @memset(cells, 0);
    for (r.lines.items) |l| accumulate(cells, stride, height, .{
        .{ l[0][0] - min[0], l[0][1] - min[1] },
        .{ l[1][0] - min[0], l[1][1] - min[1] },
    });

    const coverage = try gpa.alloc(u8, width * height);
    for (0..height) |y| {
        var sum: f32 = 0;
        for (0..width) |x| {
            sum += cells[y * stride + x];
            coverage[y * width + x] = @intFromFloat(@min(@abs(sum), 1) * 255 + 0.5);
        }
    }
    return .{
        .left = @intFromFloat(min[0]),
        .top = @intFromFloat(min[1]),
        .width = @intCast(width),
        .height = @intCast(height),
        .coverage = coverage,
    };
}

fn accumulate(cells: []f32, stride: usize, height: usize, l: [2][2]f32) void {
    if (l[0][1] == l[1][1]) return;
    const direction: f32 = if (l[0][1] < l[1][1]) 1 else -1;
    const top, const bottom = if (direction > 0) .{ l[0], l[1] } else .{ l[1], l[0] };
    const slope = (bottom[0] - top[0]) / (bottom[1] - top[1]);
    var x = top[0];
    const first: usize = @intFromFloat(@max(0, top[1]));
    const end: usize = @min(height, @as(usize, @intFromFloat(@ceil(bottom[1]))));
    for (first..end) |row| {
        const cells_row = cells[row * stride ..][0..stride];
        const y: f32 = @floatFromInt(row);
        const dy = @min(y + 1, bottom[1]) - @max(y, top[1]);
        if (dy <= 0) continue;
        const next_x = x + slope * dy;
        const area = dy * direction;
        const max_x: f32 = @floatFromInt(stride - 2);
        const x0 = std.math.clamp(@min(x, next_x), 0, max_x);
        const x1 = std.math.clamp(@max(x, next_x), 0, max_x);
        x = next_x;
        const x0_floor = @floor(x0);
        const first_cell: usize = @intFromFloat(x0_floor);
        const x1_ceil = @ceil(x1);
        const last_cell: usize = @intFromFloat(x1_ceil);
        if (last_cell <= first_cell + 1) {
            // The edge stays within one pixel column on this row.
            const mid = (x0 + x1) / 2 - x0_floor;
            cells_row[first_cell] += area * (1 - mid);
            cells_row[first_cell + 1] += area * mid;
            continue;
        }
        const s = 1 / (x1 - x0);
        const f0 = x0 - x0_floor;
        const a0 = 0.5 * s * (1 - f0) * (1 - f0);
        const f1 = x1 - x1_ceil + 1;
        const am = 0.5 * s * f1 * f1;
        cells_row[first_cell] += area * a0;
        if (last_cell == first_cell + 2) {
            cells_row[first_cell + 1] += area * (1 - a0 - am);
        } else {
            const a1 = s * (1.5 - f0);
            cells_row[first_cell + 1] += area * (a1 - a0);
            for (first_cell + 2..last_cell - 1) |i| cells_row[i] += area * s;
            const a2 = a1 + @as(f32, @floatFromInt(last_cell - first_cell - 3)) * s;
            cells_row[last_cell - 1] += area * (1 - a2 - am);
        }
        cells_row[last_cell] += area * am;
    }
}

test "coverage equals area" {
    const gpa = std.testing.allocator;
    var r: Rasterizer = .{};
    defer r.deinit(gpa);
    // A rectangle from (1.5, -2) to (4, 0.5), wound clockwise.
    const p = [_][2]f32{ .{ 1.5, -2 }, .{ 4, -2 }, .{ 4, 0.5 }, .{ 1.5, 0.5 } };
    for (p, 0..) |a, i| try r.line(gpa, a, p[(i + 1) % 4]);
    const m = try r.finish(gpa);
    defer gpa.free(m.coverage);
    try std.testing.expectEqual(1, m.left);
    try std.testing.expectEqual(-2, m.top);
    try std.testing.expectEqualSlices(u8, &.{ 128, 255, 255, 128, 255, 255, 64, 128, 128 }, m.coverage);
}

test "a wide triangle sums to its area" {
    const gpa = std.testing.allocator;
    var r: Rasterizer = .{};
    defer r.deinit(gpa);
    const p = [_][2]f32{ .{ 0.3, 0.2 }, .{ 9.7, 3.1 }, .{ 2.2, 5.9 } };
    for (p, 0..) |a, i| try r.line(gpa, a, p[(i + 1) % 3]);
    const m = try r.finish(gpa);
    defer gpa.free(m.coverage);
    var total: f32 = 0;
    for (m.coverage) |c| total += @as(f32, @floatFromInt(c)) / 255;
    const area = @abs((9.4 * 5.7 - 1.9 * 2.9) / 2.0);
    try std.testing.expectApproxEqAbs(area, total, 0.1);
}
