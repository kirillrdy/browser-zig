//! Adjusts glyph coverage for the text color, so that dark-on-light and
//! light-on-dark text look equally heavy. The formulas and constants are those of
//! Skia, the graphics library of Chromium, on Linux.

const std = @import("std");
const Color = @import("../css/color.zig").Color;

const contrast = 0.2;
/// Skia stores 1.2 in 1/64 steps.
const gamma = 76.0 / 64.0;

pub const Table = [256]u8;
/// One table for each of 8 levels of luminance.
pub const Tables = [8]Table;

fn toLinear(v: f32) f32 {
    return std.math.pow(f32, v, gamma);
}

fn fromLinear(v: f32) f32 {
    return std.math.pow(f32, v, 1.0 / gamma);
}

pub fn compute() Tables {
    var tables: Tables = undefined;
    for (&tables, 0..) |*table, n| {
        const byte = canonical(@intCast(n << 5));
        const src = @as(f32, @floatFromInt(byte)) / 255;
        // The background is unknown; assume the opposite of the text.
        const dst = 1 - src;
        const linear_src = toLinear(src);
        const linear_dst = toLinear(dst);
        const amount = contrast * linear_dst;
        for (table, 0..) |*out, i| {
            const raw = @as(f32, @floatFromInt(i)) / 255;
            const alpha = raw + (1 - raw) * amount * raw;
            const v = fromLinear(linear_src * alpha + linear_dst * (1 - alpha));
            const result = if (@abs(dst - src) < 1.0 / 256.0) alpha else (v - dst) / (src - dst);
            out.* = @round(std.math.clamp(result * 255, 0, 255));
        }
    }
    return tables;
}

/// Keeps only the top three bits, repeating them to fill the byte.
fn canonical(channel: u32) u32 {
    const bits = channel >> 5;
    return bits << 5 | bits << 2 | bits >> 1;
}

/// Index of the table for a text color.
pub fn level(color: Color) u3 {
    const luminance = (canonical(color.r) * 54 + canonical(color.g) * 183 + canonical(color.b) * 19) >> 8;
    return @intCast(luminance >> 5);
}
