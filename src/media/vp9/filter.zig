//! The filter that smooths the edges between blocks.
const std = @import("std");

pub const Limits = struct {
    inside: u8,
    edge: u8,
    variance: u8,

    pub fn init(level: u6, sharpness: u3) Limits {
        var inside = level >> (@as(u3, @intFromBool(sharpness > 0)) + @intFromBool(sharpness > 4));
        if (sharpness > 0) inside = @min(inside, 9 - @as(u6, sharpness));
        inside = @max(inside, 1);
        return .{ .inside = inside, .edge = 2 * (@as(u8, level) + 2) + inside, .variance = level >> 4 };
    }
};

const V = @Vector(8, i16);
const Mask = @Vector(8, bool);

inline fn all(x: i16) V {
    return @splat(x);
}

inline fn distance(a: V, b: V) V {
    return @intCast(@abs(a - b));
}

inline fn clampSigned(a: V) V {
    return std.math.clamp(a, all(-128), all(127));
}

/// Smooths across the middle of `p`, for `taps` 4, 8 or 16. The lines before the edge come first.
inline fn smooth(comptime taps: usize, p: *[if (taps == 16) 16 else 8]V, limits: Limits) void {
    const m = p.len / 2;
    const p3, const p2, const p1, const p0 = p[m - 4 ..][0..4].*;
    const q0, const q1, const q2, const q3 = p[m..][0..4].*;
    const inside = @max(distance(p3, p2), distance(p2, p1), distance(p1, p0), distance(q1, q0), distance(q2, q1), distance(q3, q2));
    const across = distance(p0, q0) * all(2) + (distance(p1, q1) >> @splat(1));
    const mask = (inside <= all(limits.inside)) & (across <= all(limits.edge));
    if (!@reduce(.Or, mask)) return;
    const flat: Mask = if (taps >= 8) mask & (@max(distance(p1, p0), distance(q1, q0), distance(p2, p0), distance(q2, q0), distance(p3, p0), distance(q3, q0)) <= all(1)) else @splat(false);

    if (!@reduce(.And, flat)) {
        const high = @max(distance(p1, p0), distance(q1, q0)) > all(limits.variance);
        const outer = @select(i16, high, clampSigned(p1 - q1), all(0));
        const f = @select(i16, mask, clampSigned(outer + all(3) * (q0 - p0)), all(0));
        const f1 = clampSigned(f + all(4)) >> @splat(3);
        const f2 = clampSigned(f + all(3)) >> @splat(3);
        const rest = @select(i16, high, all(0), (f1 + all(1)) >> @splat(1));
        const bias = all(128);
        p[m] = clampSigned(q0 - bias - f1) + bias;
        p[m - 1] = clampSigned(p0 - bias + f2) + bias;
        p[m + 1] = clampSigned(q1 - bias - rest) + bias;
        p[m - 2] = clampSigned(p1 - bias + rest) + bias;
    }
    if (taps == 4 or !@reduce(.Or, flat)) return;
    const flat2: Mask = if (taps == 16) blk: {
        var far = all(0);
        inline for (0..4) |i| far = @max(far, distance(p[i], p0), distance(p[15 - i], q0));
        break :blk flat & (far <= all(1));
    } else @splat(false);

    if (!@reduce(.And, flat2)) {
        const lines = [8]V{ p3, p2, p1, p0, q0, q1, q2, q3 };
        var sum = p3 * all(3) + p2 * all(2) + p1 + p0 + q0 + all(4);
        inline for (1..7) |i| {
            p[m - 4 + i] = @select(i16, flat, sum >> @splat(3), p[m - 4 + i]);
            if (i < 6) sum += lines[@min(7, i + 4)] + lines[i + 1] - lines[if (i < 3) 0 else i - 3] - lines[i];
        }
    }
    if (taps != 16 or !@reduce(.Or, flat2)) return;
    var lines = p.*;
    lines[4..12].* = .{ p3, p2, p1, p0, q0, q1, q2, q3 };
    var sum = lines[0] * all(7) + lines[1] * all(2) + all(8);
    inline for (2..9) |i| sum += lines[i];
    inline for (1..15) |i| {
        p[i] = @select(i16, flat2, sum >> @splat(4), p[i]);
        if (i < 14) sum += lines[@min(15, i + 8)] + lines[i + 1] - lines[if (i < 7) 0 else i - 7] - lines[i];
    }
}

/// Filters 8 pixels along the edge above `at`.
pub fn horizontal(comptime taps: usize, at: [*]u8, stride: usize, limits: Limits) void {
    const n = if (taps == 16) 16 else 8;
    const first = at - n / 2 * stride;
    var p: [n]V = undefined;
    for (&p, 0..) |*v, i| v.* = @as(@Vector(8, u8), first[i * stride ..][0..8].*);
    smooth(taps, &p, limits);
    const reach = taps / 2 - @as(usize, if (taps == 4) 0 else 1);
    for (p[n / 2 - reach .. n / 2 + reach], n / 2 - reach..) |v, i| first[i * stride ..][0..8].* = @as(@Vector(8, u8), @intCast(v));
}

/// Filters 8 pixels along the edge to the left of `at`.
pub fn vertical(comptime taps: usize, at: [*]u8, stride: usize, limits: Limits) void {
    const n = if (taps == 16) 16 else 8;
    const first = at - n / 2;
    var p: [n]V = undefined;
    inline for (0..n / 8) |part| {
        var rows: [8]@Vector(8, u8) = undefined;
        for (&rows, 0..) |*row, r| row.* = first[r * stride + part * 8 ..][0..8].*;
        for (transpose(rows), p[part * 8 ..][0..8]) |v, *to| to.* = v;
    }
    const before = p;
    smooth(taps, &p, limits);
    inline for (0..n / 8) |part| {
        var changed = false;
        for (p[part * 8 ..][0..8], before[part * 8 ..][0..8]) |a, b| changed = changed or @reduce(.Or, a != b);
        if (changed) {
            var columns: [8]@Vector(8, u8) = undefined;
            for (&columns, p[part * 8 ..][0..8]) |*c, v| c.* = @intCast(v);
            for (transpose(columns), 0..) |row, r| first[r * stride + part * 8 ..][0..8].* = row;
        }
    }
}

inline fn transpose(in: [8]@Vector(8, u8)) [8]@Vector(8, u8) {
    var a = in;
    inline for (0..3) |_| {
        var b: [8]@Vector(8, u8) = undefined;
        inline for (0..4) |i| {
            b[2 * i] = @shuffle(u8, a[i], a[i + 4], [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 2, ~@as(i32, 2), 3, ~@as(i32, 3) });
            b[2 * i + 1] = @shuffle(u8, a[i], a[i + 4], [8]i32{ 4, ~@as(i32, 4), 5, ~@as(i32, 5), 6, ~@as(i32, 6), 7, ~@as(i32, 7) });
        }
        a = b;
    }
    return a;
}
