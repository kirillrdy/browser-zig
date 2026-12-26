const std = @import("std");

const Resampler = @This();

const target = 48000;
const reach = 16;
const max_phases = 640;
const input = 1024;
pub const most = input * target / 7350 + 2;

phases: u32 = 1,
step: u32 = 1,
position: usize = 0,
history: [2 * reach][2]f32 = @splat(.{ 0, 0 }),
kernel: [max_phases][2 * reach]f32 = undefined,

pub fn init(r: *Resampler, rate: u32) void {
    const common = std.math.gcd(rate, target);
    r.phases = target / common;
    r.step = rate / common;
    if (r.phases > max_phases) {
        r.phases = max_phases;
        r.step = @intCast((@as(u64, rate) * max_phases + target / 2) / target);
    }
    const cutoff = @min(1, @as(f64, target) / @as(f64, @floatFromInt(rate)));
    for (r.kernel[0..r.phases], 0..) |*line, phase| {
        const shift = @as(f64, @floatFromInt(phase)) / @as(f64, @floatFromInt(r.phases));
        var sum: f64 = 0;
        var values: [2 * reach]f64 = undefined;
        for (&values, 0..) |*v, i| {
            const x = @as(f64, @floatFromInt(i)) - (reach - 1) - shift;
            const a = std.math.pi * x * cutoff;
            const window = @cos(std.math.pi / 2.0 * std.math.clamp(x / reach, -1, 1));
            v.* = (if (@abs(a) < 1e-9) 1 else @sin(a) / a) * window * window;
            sum += v.*;
        }
        for (line, values) |*o, v| o.* = @floatCast(v / sum);
    }
    r.clear();
}

pub fn clear(r: *Resampler) void {
    r.history = @splat(.{ 0, 0 });
    r.position = 0;
}

pub fn run(r: *Resampler, in: *const [input][2]f32, out: *[most][2]f32) []const [2]f32 {
    if (r.phases == 1 and r.step == 1) {
        @memcpy(out[0..input], in);
        return out[0..input];
    }
    var all: [2 * reach + input][2]f32 = undefined;
    all[0 .. 2 * reach].* = r.history;
    all[2 * reach ..].* = in.*;
    var count: usize = 0;
    while (r.position < input * r.phases) : (r.position += r.step) {
        const at = r.position / r.phases;
        var sum: @Vector(2, f32) = @splat(0);
        for (all[at + 1 ..][0 .. 2 * reach], r.kernel[r.position % r.phases]) |x, k| sum += @as(@Vector(2, f32), x) * @as(@Vector(2, f32), @splat(k));
        out[count] = sum;
        count += 1;
    }
    r.position -= input * r.phases;
    r.history = all[input..].*;
    return out[0..count];
}

test "a tone keeps its pitch and loudness" {
    var r: Resampler = .{};
    r.init(44100);
    var phase: f64 = 0;
    var count: usize = 0;
    var worst: f32 = 0;
    for (0..20) |_| {
        var in: [input][2]f32 = undefined;
        for (&in) |*x| {
            x.* = @splat(@floatCast(@sin(phase)));
            phase += 2 * std.math.pi * 1000.0 / 44100.0;
        }
        var out: [most][2]f32 = undefined;
        for (r.run(&in, &out)) |x| {
            const t = @as(f64, @floatFromInt(count)) / 48000 - @as(f64, reach) / 44100;
            if (count > 100) worst = @max(worst, @abs(x[0] - @as(f32, @floatCast(@sin(2 * std.math.pi * 1000 * t)))));
            count += 1;
        }
    }
    try std.testing.expect(worst < 1e-3);
    try std.testing.expectApproxEqAbs(20 * 1024 * 48000.0 / 44100.0, @as(f32, @floatFromInt(count)), 1);
}
