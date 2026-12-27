const std = @import("std");

pub const count = 16;
pub const V = @Vector(count, f32);

pub fn toInt(x: f32) i32 {
    if (std.math.isNan(x)) return 0;
    const limit: f32 = 2147483520;
    return @intFromFloat(@max(-limit, @min(limit, x)));
}
