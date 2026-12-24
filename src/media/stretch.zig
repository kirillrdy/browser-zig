//! Plays sound faster or slower at the same pitch, by overlapping pieces of it where they match best.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Stretch = struct {
    input: std.ArrayList([2]f32) = .empty,
    /// Where the next piece should be taken from.
    at: f64 = search,
    /// What would follow the last piece.
    tail: [hop][2]f32 = @splat(@splat(0)),

    pub const hop = 720;
    const search = 480;

    pub fn deinit(s: *Stretch, gpa: Allocator) void {
        s.input.deinit(gpa);
    }

    pub fn reset(s: *Stretch) void {
        s.input.clearRetainingCapacity();
        s.at = search;
        s.tail = @splat(@splat(0));
    }

    /// How many more samples `next` needs.
    pub fn missing(s: *const Stretch) usize {
        return (@as(usize, @intFromFloat(s.at)) + search + 2 * hop) -| s.input.items.len;
    }

    pub fn next(s: *Stretch, rate: f64, out: *[hop][2]f32) void {
        const middle: usize = @intFromFloat(s.at);
        const start = middle - search + s.bestMatch(s.input.items[middle - search ..][0 .. 2 * search + hop]);
        const piece = s.input.items[start..][0 .. 2 * hop];
        for (out, &s.tail, piece[0..hop], 0..) |*o, old, new, i| {
            const share = (@as(f32, @floatFromInt(i)) + 0.5) / hop;
            for (o, old, new) |*x, a, b| x.* = a + (b - a) * share;
        }
        s.tail = piece[hop..][0..hop].*;
        s.at += hop * rate;
        const used = @min(@as(usize, @intFromFloat(s.at)) - search, s.input.items.len);
        s.input.replaceRangeAssumeCapacity(0, used, &.{});
        s.at -= @floatFromInt(used);
    }

    fn bestMatch(s: *const Stretch, area: []const [2]f32) usize {
        var best: usize = search;
        var best_score: f32 = -std.math.inf(f32);
        var offset: usize = 0;
        while (offset < 2 * search) : (offset += 4) {
            const score = s.likeness(area[offset..][0..hop], 6);
            if (score > best_score) {
                best_score = score;
                best = offset;
            }
        }
        const from = best -| 3;
        best_score = -std.math.inf(f32);
        for (from..@min(best + 4, 2 * search)) |o| {
            const score = s.likeness(area[o..][0..hop], 2);
            if (score > best_score) {
                best_score = score;
                best = o;
            }
        }
        return best;
    }

    fn likeness(s: *const Stretch, piece: *const [hop][2]f32, step: usize) f32 {
        var product: f32 = 0;
        var energy: f32 = 1e-6;
        var i: usize = 0;
        while (i < hop) : (i += step) {
            const x = piece[i][0] + piece[i][1];
            product += x * (s.tail[i][0] + s.tail[i][1]);
            energy += x * x;
        }
        return product / @sqrt(energy);
    }
};

test Stretch {
    const gpa = std.testing.allocator;
    for ([_]f64{ 0.5, 1.5, 2 }) |rate| {
        var s: Stretch = .{};
        defer s.deinit(gpa);
        var position: usize = 0;
        var crossings: usize = 0;
        var last: f32 = 0;
        for (0..100) |i| {
            while (s.missing() > 0) : (position += 1) {
                const x = @sin(@as(f32, @floatFromInt(position)) * 2 * std.math.pi * 440 / 48000);
                try s.input.append(gpa, @splat(x));
            }
            var out: [Stretch.hop][2]f32 = undefined;
            s.next(rate, &out);
            if (i > 0) for (out) |x| {
                crossings += @intFromBool(last < 0 and x[0] >= 0);
                last = x[0];
            };
        }
        try std.testing.expectApproxEqAbs(99 * 720 * rate, @as(f64, @floatFromInt(position)), 4000);
        try std.testing.expectApproxEqAbs(653.4, @as(f64, @floatFromInt(crossings)), 5);
    }
}
