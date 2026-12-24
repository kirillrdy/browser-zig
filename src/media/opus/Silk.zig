//! The part of Opus that codes speech, by predicting it from its past. Numbers are fixed point, as
//! both sides have to compute exactly the same. Follows libopus; see its license in tables.zig.
const std = @import("std");
const RangeDecoder = @import("RangeDecoder.zig");
const tables = @import("tables.zig");

const Silk = @This();

const max_order = 16;
const max_frame = 320;
const taps = 5;

channels: [2]Channel = @splat(.{}),
channel_count: usize = 0,
middle: [2]i16 = @splat(0),
side: [2]i16 = @splat(0),
predictors: [2]i32 = @splat(0),
only_middle: bool = false,

const Signal = enum(u2) { inactive, unvoiced, voiced };
const Coding = enum { independent, independent_no_scaling, conditional };

/// a * b / 2^16, where only the low 16 bits of b count.
inline fn mulWB(a: i32, b: i32) i32 {
    return @truncate(@as(i64, a) * @as(i16, @truncate(b)) >> 16);
}

inline fn mulWW(a: i32, b: i32) i32 {
    return @truncate(@as(i64, a) * b >> 16);
}

inline fn mulHigh(a: i32, b: i32) i32 {
    return @truncate(@as(i64, a) * b >> 32);
}

inline fn roundShift(a: i32, n: u5) i32 {
    return ((a >> (n - 1)) + 1) >> 1;
}

inline fn roundShift64(a: i64, n: u6) i64 {
    return ((a >> (n - 1)) + 1) >> 1;
}

inline fn saturate(a: i32) i16 {
    return @intCast(std.math.clamp(a, -32768, 32767));
}

inline fn headroom(a: i32) u5 {
    return @intCast(@clz(@abs(a)) - 1);
}

fn shiftBack(v: i32, shift: i32) i32 {
    if (shift < 0) return v <<| @as(u5, @intCast(@min(31, -shift)));
    return if (shift < 32) v >> @intCast(shift) else 0;
}

/// 2^q / b
fn inverse(b: i32, q: i32) i32 {
    const room = headroom(b);
    const top = b << room;
    const inverted = @divTrunc(std.math.maxInt(i32) >> 2, top >> 16);
    const missed = ((1 << 29) -% mulWB(top, inverted)) << 3;
    return shiftBack((inverted << 16) +% mulWW(missed, inverted), 61 - @as(i32, room) - q);
}

/// 2^q * a / b
fn divide(a: i32, b: i32, q: i32) i32 {
    if (a == 0) return 0;
    const room_a = headroom(a);
    const room_b = headroom(b);
    const top_a = a << room_a;
    const top_b = b << room_b;
    const inverted = @divTrunc(std.math.maxInt(i32) >> 2, top_b >> 16);
    const first = mulWB(top_a, inverted);
    const missed = top_a -% (mulHigh(top_b, first) << 3);
    return shiftBack(first +% mulWB(missed, inverted), 29 + @as(i32, room_a) - room_b - q);
}

/// 2^(x / 128)
fn exponent(x: i32) i32 {
    if (x < 0) return 0;
    if (x >= 3967) return std.math.maxInt(i32);
    const out = @as(i32, 1) << @intCast(x >> 7);
    const f = x & 127;
    const v = f + mulWB(f * (128 - f), -174);
    return if (x < 2048) out + (out * v >> 7) else out + (out >> 7) * v;
}

const Channel = struct {
    /// In kHz: 8, 12 or 16. 0 if nothing has been decoded.
    rate: usize = 0,
    subframes: usize = 0,
    frames: usize = 0,
    decoded: usize = 0,
    active: [3]bool = @splat(false),
    redundant: [3]bool = @splat(false),
    is_first: bool = true,
    gain: i32 = 65536,
    gain_index: i32 = 10,
    /// The end of the prediction filter's output, in units of 2^-14.
    memory: [max_order]i32 = @splat(0),
    output: [max_frame + max_frame / 2]i16 = @splat(0),
    frequencies: [max_order]i16 = @splat(0),
    last_signal: Signal = .inactive,
    last_lag: i32 = 0,
    resampler: Resampler = .{},

    signal: Signal = .inactive,
    offset_kind: u1 = 0,
    gains: [4]i32 = undefined,
    frequency_indices: [max_order + 1]i32 = undefined,
    interpolation: i32 = 4,
    lag: i32 = 0,
    contour: usize = 0,
    periodicity: usize = 0,
    filters: [4]usize = undefined,
    scale: usize = 0,
    seed: u8 = 0,

    fn subframeLen(c: *const Channel) usize {
        return 5 * c.rate;
    }

    fn frameLen(c: *const Channel) usize {
        return c.subframes * c.subframeLen();
    }

    fn order(c: *const Channel) usize {
        return if (c.rate == 16) 16 else 10;
    }

    fn setRate(c: *Channel, rate: usize) void {
        if (c.rate == rate) return;
        c.resampler = .init(rate);
        c.is_first = true;
        c.last_lag = 100;
        c.gain_index = 10;
        c.last_signal = .inactive;
        c.output = @splat(0);
        c.memory = @splat(0);
        c.rate = rate;
    }

    fn readIndices(c: *Channel, r: *RangeDecoder, active: bool, coding: Coding) void {
        const kind = if (active) r.symbol(&tables.type_offset_active, 8) + 2 else r.symbol(&tables.type_offset, 8);
        const signal: Signal = @fromBackingInt(@intCast(kind >> 1));
        c.offset_kind = @truncate(kind);
        for (c.gains[0..c.subframes], 0..) |*g, i| {
            g.* = if (i > 0 or coding == .conditional)
                r.symbol(&tables.delta_gain, 8)
            else
                @as(i32, r.symbol(&tables.gain[@backingInt(signal)], 8)) * 8 + r.symbol(&tables.uniform8, 8);
        }
        const voiced = signal == .voiced;
        const first = r.symbol(if (c.rate == 16) &tables.nlsf_wide_first[@intFromBool(voiced)] else &tables.nlsf_narrow_first[@intFromBool(voiced)], 8);
        c.frequency_indices[0] = first;
        for (0..c.order()) |i| {
            const select = if (c.rate == 16) tables.nlsf_wide_select[first][i / 2] else tables.nlsf_narrow_select[first][i / 2];
            const book = select >> (if (i % 2 == 0) 1 else 5) & 7;
            var v: i32 = r.symbol(if (c.rate == 16) &tables.nlsf_wide_second[book] else &tables.nlsf_narrow_second[book], 8);
            if (v == 0) v -= r.symbol(&tables.nlsf_extension, 8) else if (v == 8) v += r.symbol(&tables.nlsf_extension, 8);
            c.frequency_indices[i + 1] = v - 4;
        }
        c.interpolation = if (c.subframes == 4) r.symbol(&tables.nlsf_interpolation, 8) else 4;
        if (voiced) {
            const delta: i32 = if (coding == .conditional and c.signal == .voiced) r.symbol(&tables.pitch_delta, 8) else 0;
            if (delta > 0) c.lag += delta - 9 else {
                c.lag = r.symbol(&tables.pitch_lag, 8) * @as(i32, @intCast(c.rate / 2));
                c.lag += switch (c.rate) {
                    16 => r.symbol(&tables.uniform8, 8),
                    12 => r.symbol(&tables.uniform6, 8),
                    else => r.symbol(&tables.uniform4, 8),
                };
            }
            const contours: []const u8 = if (c.rate == 8)
                (if (c.subframes == 4) &tables.pitch_contour_narrow else &tables.pitch_contour_narrow_10ms)
            else
                (if (c.subframes == 4) &tables.pitch_contour else &tables.pitch_contour_10ms);
            c.contour = r.symbol(contours, 8);
            c.periodicity = r.symbol(&tables.ltp_index, 8);
            for (c.filters[0..c.subframes]) |*f| f.* = switch (c.periodicity) {
                0 => r.symbol(&tables.ltp_gain_0, 8),
                1 => r.symbol(&tables.ltp_gain_1, 8),
                else => r.symbol(&tables.ltp_gain_2, 8),
            };
            c.scale = if (coding == .independent) r.symbol(&tables.ltp_scale, 8) else 0;
        }
        c.signal = signal;
        c.seed = r.symbol(&tables.uniform4, 8);
    }

    fn readPulses(c: *const Channel, r: *RangeDecoder, pulses: *[max_frame]i32) void {
        const voiced: usize = @intFromBool(c.signal == .voiced);
        const level = r.symbol(&tables.rate_levels[voiced], 8);
        const blocks = (c.frameLen() + 15) / 16;
        var sums: [max_frame / 16]u8 = undefined;
        var shifts: [max_frame / 16]u5 = @splat(0);
        for (sums[0..blocks], shifts[0..blocks]) |*sum, *shift| {
            sum.* = r.symbol(&tables.pulses_per_block[level], 8);
            while (sum.* == 17) {
                shift.* += 1;
                sum.* = r.symbol(tables.pulses_per_block[9][@intFromBool(shift.* == 10)..], 8);
            }
        }
        for (sums[0..blocks], 0..) |sum, i| split(r, pulses[16 * i ..][0..16], sum);
        for (shifts[0..blocks], 0..) |shift, i| {
            if (shift > 0) for (pulses[16 * i ..][0..16]) |*p| for (0..shift) |_| {
                p.* = p.* << 1 | r.symbol(&tables.lsb, 8);
            };
        }
        const signs = &tables.signs[2 * @as(usize, @backingInt(c.signal)) + c.offset_kind];
        for (sums[0..blocks], shifts[0..blocks], 0..) |sum, shift, i| {
            if (sum == 0 and shift == 0) continue;
            for (pulses[16 * i ..][0..16]) |*p| {
                if (p.* > 0 and r.symbol(&.{ signs[@min(sum, 6)], 0 }, 8) == 0) p.* = -p.*;
            }
        }
    }

    /// Distributes pulses over the halves of a block, and so on.
    fn split(r: *RangeDecoder, out: []i32, sum: u8) void {
        if (out.len == 1) {
            out[0] = sum;
            return;
        }
        const half = out.len / 2;
        if (sum == 0) return @memset(out, 0);
        const table = switch (out.len) {
            2 => &tables.shell_0,
            4 => &tables.shell_1,
            8 => &tables.shell_2,
            else => &tables.shell_3,
        };
        const first = r.symbol(table[tables.shell_offsets[sum]..], 8);
        split(r, out[0..half], first);
        split(r, out[half..], sum - first);
    }

    fn decodeGains(c: *Channel, coding: Coding) void {
        for (c.gains[0..c.subframes], 0..) |*g, i| {
            if (i == 0 and coding != .conditional) {
                c.gain_index = @max(g.*, c.gain_index - 16);
            } else {
                const v = g.* - 4;
                const threshold = 2 * 36 - 64 + c.gain_index;
                c.gain_index += if (v > threshold) 2 * v - threshold else v;
            }
            c.gain_index = std.math.clamp(c.gain_index, 0, 63);
            g.* = exponent(@min(mulWB(1907825, c.gain_index) + 2090, 3967));
        }
    }

    fn decodeFrequencies(c: *const Channel) [max_order]i16 {
        const n = c.order();
        const wide = n == 16;
        const first: usize = @intCast(c.frequency_indices[0]);
        const select: []const u8 = if (wide) &tables.nlsf_wide_select[first] else &tables.nlsf_narrow_select[first];
        const predictors: []const u8 = if (wide) std.mem.asBytes(&tables.nlsf_wide_predictors) else std.mem.asBytes(&tables.nlsf_narrow_predictors);
        const vector: []const u8 = if (wide) &tables.nlsf_wide_vectors[first] else &tables.nlsf_narrow_vectors[first];
        const weights: []const i16 = if (wide) &tables.nlsf_wide_weights[first] else &tables.nlsf_narrow_weights[first];
        const step: i32 = if (wide) 9830 else 11796;
        var out: [max_order]i16 = @splat(0);
        var v: i32 = 0;
        var i = n;
        while (i > 0) {
            i -= 1;
            const chosen: usize = select[i / 2] >> (if (i % 2 == 0) 0 else 4) & 1;
            const at = i + chosen * (n - 1);
            // The last value has nothing after it to be predicted from.
            const predicted = if (i + 1 == n) 0 else v * predictors[at] >> 8;
            v = c.frequency_indices[i + 1] << 10;
            if (v > 0) v -= 102 else if (v < 0) v += 102;
            v = predicted + @as(i32, @intCast(@as(i64, v) * step >> 16));
            out[i] = @intCast(std.math.clamp(@divTrunc(@as(i32, @as(i16, @truncate(v))) << 14, weights[i]) + (@as(i32, vector[i]) << 7), 0, 32767));
        }
        stabilize(out[0..n], if (wide) &tables.nlsf_wide_minimum else &tables.nlsf_narrow_minimum);
        return out;
    }

    /// Keeps frequencies in order and a minimal distance apart.
    fn stabilize(f: []i16, minimum: []const i16) void {
        const n = f.len;
        for (0..20) |_| {
            var worst: i32 = @as(i32, f[0]) - minimum[0];
            var at: usize = 0;
            for (1..n + 1) |i| {
                const d = (if (i == n) @as(i32, 1 << 15) else f[i]) - f[i - 1] - minimum[i];
                if (d < worst) {
                    worst = d;
                    at = i;
                }
            }
            if (worst >= 0) return;
            if (at == 0) f[0] = minimum[0] else if (at == n) f[n - 1] = @intCast((1 << 15) - @as(i32, minimum[n])) else {
                const half = minimum[at] >> 1;
                var low: i32 = half;
                for (minimum[0..at]) |m| low += m;
                var high: i32 = (1 << 15) - @as(i32, half);
                for (minimum[at + 1 .. n + 1]) |m| high -= m;
                const center = roundShift(@as(i32, f[at - 1]) + f[at], 1);
                const limited = if (low > high) std.math.clamp(center, high, low) else std.math.clamp(center, low, high);
                f[at - 1] = @intCast(limited - half);
                f[at] = f[at - 1] + minimum[at];
            }
        }
        std.mem.sort(i16, f, {}, std.sort.asc(i16));
        f[0] = @max(f[0], minimum[0]);
        for (1..n) |i| f[i] = @max(f[i], f[i - 1] +| minimum[i]);
        f[n - 1] = @intCast(@min(f[n - 1], (1 << 15) - @as(i32, minimum[n])));
        var i = n - 1;
        while (i > 0) {
            i -= 1;
            f[i] = @min(f[i], f[i + 1] - minimum[i + 1]);
        }
    }

    fn pitchLags(c: *const Channel) [4]i32 {
        const rate: i32 = @intCast(c.rate);
        var out: [4]i32 = @splat(0);
        for (out[0..c.subframes], 0..) |*lag, k| {
            const delta = if (c.rate == 8)
                (if (c.subframes == 4) tables.lags_narrow[k][c.contour] else tables.lags_narrow_10ms[k][c.contour])
            else
                (if (c.subframes == 4) tables.lags[k][c.contour] else tables.lags_10ms[k][c.contour]);
            lag.* = std.math.clamp(2 * rate + c.lag + delta, 2 * rate, 18 * rate);
        }
        return out;
    }

    fn decode(c: *Channel, r: *RangeDecoder, coding: Coding, out: []i16) void {
        var pulses: [max_frame]i32 = undefined;
        c.readIndices(r, c.active[c.decoded], coding);
        c.readPulses(r, &pulses);
        c.decodeGains(coding);
        const frequencies = c.decodeFrequencies();
        const n = c.order();
        var filters: [2][max_order]i16 = @splat(toFilter(frequencies[0..n]));
        const interpolated = !c.is_first and c.interpolation < 4;
        if (interpolated) {
            var between: [max_order]i16 = undefined;
            for (between[0..n], frequencies[0..n], c.frequencies[0..n]) |*x, new, old| {
                x.* = @intCast(old + (c.interpolation * (@as(i32, new) - old) >> 2));
            }
            filters[0] = toFilter(between[0..n]);
        }
        c.frequencies = frequencies;
        c.synthesize(&pulses, &filters, interpolated, out);

        const len = c.frameLen();
        const keep = 20 * c.rate - len;
        @memmove(c.output[0..keep], c.output[len..][0..keep]);
        @memcpy(c.output[keep..][0..len], out);
        c.last_signal = c.signal;
        c.is_first = false;
    }

    fn synthesize(c: *Channel, pulses: *const [max_frame]i32, filters: *const [2][max_order]i16, interpolated: bool, out: []i16) void {
        const n = c.order();
        const len = c.subframeLen();
        const past = 20 * c.rate;
        const lags = if (c.signal == .voiced) c.pitchLags() else @as([4]i32, @splat(0));
        const offset: i32 = tables.quantization_offsets[@intFromBool(c.signal == .voiced)][c.offset_kind];
        var excitation: [max_frame]i32 = undefined;
        var seed: i32 = c.seed;
        for (excitation[0..c.frameLen()], pulses[0..c.frameLen()]) |*e, p| {
            seed = seed *% 196314165 +% 907633515;
            var v = p << 14;
            if (v > 0) v -= 80 << 4 else if (v < 0) v += 80 << 4;
            v += offset << 4;
            e.* = if (seed < 0) -v else v;
            seed +%= p;
        }
        var history: [2 * max_frame]i32 = undefined;
        var at = past;
        var state: [max_order + max_frame / 4]i32 = undefined;
        state[0..max_order].* = c.memory;
        for (0..c.subframes) |k| {
            const filter = &filters[k / 2];
            const gain = c.gains[k];
            var inverse_gain = inverse(gain, 47);
            const change = if (gain != c.gain) divide(c.gain, gain, 16) else 1 << 16;
            if (gain != c.gain) for (state[0..max_order]) |*v| {
                v.* = mulWW(change, v.*);
            };
            c.gain = gain;
            const source = excitation[k * len ..][0..len];
            if (c.signal == .voiced) {
                const lag: usize = @intCast(lags[k]);
                const reach = lag + taps / 2;
                if (k == 0 or (k == 2 and interpolated)) {
                    // Finds what excitation the past output would have had with this filter.
                    if (k == 2) @memcpy(c.output[past..][0 .. 2 * len], out[0 .. 2 * len]);
                    if (k == 0) inverse_gain = mulWB(inverse_gain, tables.ltp_scales[c.scale]) << 2;
                    const from = c.output[k * len ..][0..past];
                    for (0..reach) |i| {
                        const x = past - 1 - i;
                        var sum: i32 = 0;
                        for (filter[0..n], 1..) |f, j| sum +%= @as(i32, f) * from[x - j];
                        const v = saturate(roundShift((@as(i32, from[x]) << 12) -% sum, 12));
                        history[at - 1 - i] = mulWB(inverse_gain, v);
                    }
                } else if (change != 1 << 16) for (history[at - reach .. at]) |*v| {
                    v.* = mulWW(change, v.*);
                };
                const index = c.filters[k];
                const pitch_filter = switch (c.periodicity) {
                    0 => &tables.ltp_filters_0[index],
                    1 => &tables.ltp_filters_1[index],
                    else => &tables.ltp_filters_2[index],
                };
                for (source) |*e| {
                    var v: i32 = 2;
                    for (pitch_filter, 0..) |f, j| v +%= mulWB(history[at - lag + taps / 2 - j], @as(i32, f) << 7);
                    e.* +%= v << 1;
                    history[at] = e.* << 1;
                    at += 1;
                }
            }
            for (source, out[k * len ..][0..len], max_order..) |e, *o, i| {
                var v: i32 = @intCast(n / 2);
                for (filter[0..n], 1..) |f, j| v +%= mulWB(state[i - j], f);
                state[i] = e +| (v <<| 4);
                o.* = saturate(roundShift(mulWW(state[i], gain >> 6), 8));
            }
            @memmove(state[0..max_order], state[len..][0..max_order]);
        }
        c.memory = state[0..max_order].*;
        c.last_lag = lags[c.subframes - 1];
    }
};

/// Turns the frequencies that describe a prediction filter into its coefficients.
fn toFilter(frequencies: []const i16) [max_order]i16 {
    const n = frequencies.len;
    const order: []const u8 = if (n == 16) &.{ 0, 15, 8, 7, 4, 11, 12, 3, 2, 13, 10, 5, 6, 9, 14, 1 } else &.{ 0, 9, 6, 3, 4, 5, 8, 1, 2, 7 };
    var cosines: [max_order]i32 = undefined;
    for (frequencies, order) |f, to| {
        const i: usize = @intCast(f >> 8);
        const v: i32 = tables.cosines[i];
        cosines[to] = roundShift((v << 8) + (tables.cosines[i + 1] - v) * (f & 255), 4);
    }
    const p = polynomial(cosines[0..n], 0);
    const q = polynomial(cosines[0..n], 1);
    var a: [max_order]i32 = undefined;
    for (0..n / 2) |k| {
        const sum = p[k + 1] +% p[k];
        const difference = q[k + 1] -% q[k];
        a[k] = -%difference -% sum;
        a[n - k - 1] = difference -% sum;
    }
    var out: [max_order]i16 = @splat(0);
    const fits = for (0..10) |_| {
        var largest: i32 = 0;
        var at: i32 = 0;
        for (a[0..n], 0..) |v, i| {
            const size: i32 = @intCast(@min(@abs(v), std.math.maxInt(i32)));
            if (size > largest) {
                largest = size;
                at = @intCast(i);
            }
        }
        largest = roundShift(largest, 5);
        if (largest <= 32767) break true;
        largest = @min(largest, 163838);
        expand(a[0..n], 65470 - @divTrunc((largest - 32767) << 14, largest * (at + 1) >> 2));
    } else false;
    for (out[0..n], a[0..n]) |*x, *v| {
        x.* = saturate(roundShift(v.*, 5));
        if (!fits) v.* = @as(i32, x.*) << 5;
    }
    for (0..16) |i| {
        if (isStable(out[0..n])) break;
        expand(a[0..n], 65536 - (@as(i32, 2) << @intCast(i)));
        for (out[0..n], a[0..n]) |*x, v| x.* = @truncate(roundShift(v, 5));
    }
    return out;
}

fn polynomial(cosines: []const i32, from: usize) [max_order / 2 + 1]i32 {
    var out: [max_order / 2 + 1]i32 = undefined;
    out[0] = 1 << 16;
    out[1] = -cosines[from];
    for (1..cosines.len / 2) |k| {
        const f: i64 = cosines[from + 2 * k];
        out[k + 1] = (out[k - 1] << 1) -% @as(i32, @truncate(roundShift64(f * out[k], 16)));
        var i = k;
        while (i > 1) : (i -= 1) out[i] +%= out[i - 2] -% @as(i32, @truncate(roundShift64(f * out[i - 1], 16)));
        out[1] -%= @intCast(f);
    }
    return out;
}

/// Makes the resonances of a filter wider.
fn expand(a: []i32, factor: i32) void {
    const less = factor - 65536;
    var f = factor;
    for (a) |*v| {
        v.* = mulWW(f, v.*);
        f += roundShift(f *% less, 16);
    }
}

fn isStable(filter: []const i16) bool {
    const limit = 16773022;
    var a: [max_order]i32 = undefined;
    var sum: i32 = 0;
    for (a[0..filter.len], filter) |*v, f| {
        sum += f;
        v.* = @as(i32, f) << 12;
    }
    if (sum >= 4096) return false;
    var gain: i32 = 1 << 30;
    var k = filter.len;
    while (k > 0) {
        k -= 1;
        if (a[k] > limit or a[k] < -limit) return false;
        const reflection = -(a[k] << 7);
        const rest = (1 << 30) - mulHigh(reflection, reflection);
        gain = mulHigh(gain, rest) << 2;
        if (gain < 107374) return false;
        if (k == 0) break;
        const q: u6 = @intCast(32 - @clz(rest));
        const factor: i64 = inverse(rest, @as(i32, q) + 30);
        for (0..(k + 1) / 2) |i| {
            const x = a[i];
            const y = a[k - i - 1];
            const new_x = roundShift64((x -| @as(i32, @truncate(roundShift64(@as(i64, y) * reflection, 31)))) * factor, q);
            const new_y = roundShift64((y -| @as(i32, @truncate(roundShift64(@as(i64, x) * reflection, 31)))) * factor, q);
            a[i] = std.math.cast(i32, new_x) orelse return false;
            a[k - i - 1] = std.math.cast(i32, new_y) orelse return false;
        }
    }
    return true;
}

/// Brings the signal to 48 kHz: doubles the rate, then interpolates.
const Resampler = struct {
    rate: usize = 0,
    /// How much of the input is held back, so that all rates have the same delay.
    delay: usize = 0,
    step: i32 = 0,
    waiting: [16]i16 = @splat(0),
    state: [6]i32 = @splat(0),
    tail: [8]i16 = @splat(0),

    fn init(rate: usize) Resampler {
        var r: Resampler = .{ .rate = rate, .delay = switch (rate) {
            8 => 0,
            12 => 4,
            else => 7,
        } };
        const hz: i32 = @intCast(rate * 1000);
        r.step = @divTrunc(hz << 15, 48000) << 2;
        while (mulWW(r.step, 48000) < hz << 1) r.step += 1;
        return r;
    }

    fn run(r: *Resampler, in: []const i16, out: []i16) void {
        const first = r.rate - r.delay;
        @memcpy(r.waiting[r.delay..r.rate], in[0..first]);
        r.convert(r.waiting[0..r.rate], out[0..48]);
        var rest = in[first .. in.len - r.delay];
        var to = out[48..];
        while (rest.len > 0) {
            const n = @min(rest.len, 10 * r.rate);
            r.convert(rest[0..n], to[0 .. n * 48 / r.rate]);
            rest = rest[n..];
            to = to[n * 48 / r.rate ..];
        }
        @memcpy(r.waiting[0..r.delay], in[in.len - r.delay ..]);
    }

    fn convert(r: *Resampler, in: []const i16, out: []i16) void {
        var doubled: [8 + 2 * 160]i16 = undefined;
        doubled[0..8].* = r.tail;
        for (in, 0..) |x, i| {
            const v = @as(i32, x) << 10;
            doubled[8 + 2 * i] = r.allpass(0, v, .{ 1746, 14986, 39083 - 65536 });
            doubled[9 + 2 * i] = r.allpass(3, v, .{ 6854, 25769, 55542 - 65536 });
        }
        for (out, 0..) |*o, i| {
            const at = @as(i32, @intCast(i)) * r.step;
            const table: usize = @intCast((at & 0xFFFF) * 12 >> 16);
            const x = doubled[@intCast(at >> 16)..][0..8];
            var sum: i32 = 0;
            for (0..4) |j| {
                sum +%= @as(i32, x[j]) * tables.resampler[table][j];
                sum +%= @as(i32, x[7 - j]) * tables.resampler[11 - table][j];
            }
            o.* = saturate(roundShift(sum, 15));
        }
        r.tail = doubled[2 * in.len ..][0..8].*;
    }

    fn allpass(r: *Resampler, from: usize, in: i32, factors: [3]i32) i16 {
        var v = in;
        for (r.state[from..][0..3], factors, 0..) |*s, f, i| {
            const y = v -% s.*;
            const x = mulWB(y, f) +% if (i == 2) y else 0;
            const next = s.* +% x;
            s.* = v +% x;
            v = next;
        }
        return saturate(roundShift(v, 10));
    }
};

/// Decodes the speech of an Opus frame, `out.len` samples at 48 kHz.
pub fn decode(s: *Silk, r: *RangeDecoder, rate: usize, channel_count: usize, out: [][2]i16) void {
    const ms = out.len / 48;
    const all = s.channels[0..channel_count];
    if (channel_count > s.channel_count) s.channels[1] = .{};
    const was_stereo = channel_count == 1 and s.channel_count == 2 and s.channels[0].rate == rate;
    for (all) |*c| {
        c.decoded = 0;
        c.frames = @max(1, ms / 20);
        c.subframes = if (ms == 10) 2 else 4;
        c.setRate(rate);
    }
    if (channel_count == 2 and s.channel_count == 1) {
        s.predictors = @splat(0);
        s.side = @splat(0);
        s.channels[1].resampler = s.channels[0].resampler;
    }
    s.channel_count = channel_count;
    for (all) |*c| {
        for (c.active[0..c.frames]) |*a| a.* = r.bit(1);
        c.redundant[0] = r.bit(1);
    }
    for (all) |*c| {
        const any = c.redundant[0];
        c.redundant = @splat(false);
        if (!any) continue;
        const flags: u8 = switch (c.frames) {
            1 => 1,
            2 => r.symbol(&tables.lbrr_2, 8) + 1,
            else => r.symbol(&tables.lbrr_3, 8) + 1,
        };
        for (&c.redundant, 0..) |*x, i| x.* = flags >> @intCast(i) & 1 != 0;
    }
    // A copy of the previous packet, in case that was lost.
    for (0..all[0].frames) |i| for (all, 0..) |*c, n| if (c.redundant[i]) {
        if (channel_count == 2 and n == 0) {
            _ = readPredictors(r);
            if (!s.channels[1].redundant[i]) _ = r.symbol(&tables.stereo_mid_only, 8);
        }
        var pulses: [max_frame]i32 = undefined;
        c.readIndices(r, true, if (i > 0 and c.redundant[i - 1]) .conditional else .independent);
        c.readPulses(r, &pulses);
    };
    const each = out.len / all[0].frames;
    for (0..all[0].frames) |i| s.decodeFrame(r, out[i * each ..][0..each], was_stereo);
}

fn decodeFrame(s: *Silk, r: *RangeDecoder, out: [][2]i16, was_stereo: bool) void {
    const stereo = s.channel_count == 2;
    const index = s.channels[0].decoded;
    var predictors: [2]i32 = @splat(0);
    var only_middle = false;
    if (stereo) {
        predictors = readPredictors(r);
        if (!s.channels[1].active[index]) only_middle = r.symbol(&tables.stereo_mid_only, 8) != 0;
        if (!only_middle and s.only_middle) {
            const c = &s.channels[1];
            c.output = @splat(0);
            c.memory = @splat(0);
            c.last_lag = 100;
            c.gain_index = 10;
            c.last_signal = .inactive;
            c.is_first = true;
        }
    }
    const len = s.channels[0].frameLen();
    // Two samples of the last frame come first.
    var samples: [2][2 + max_frame]i16 = undefined;
    for (s.channels[0..s.channel_count], 0..) |*c, n| {
        const to = samples[n][2..][0..len];
        if (n == 0 or !only_middle) {
            const coding: Coding = if (index == 0) .independent else if (n > 0 and s.only_middle) .independent_no_scaling else .conditional;
            c.decode(r, coding, to);
        } else @memset(to, 0);
        c.decoded += 1;
    }
    samples[0][0..2].* = s.middle;
    s.middle = samples[0][len..][0..2].*;
    if (stereo) {
        samples[1][0..2].* = s.side;
        s.side = samples[1][len..][0..2].*;
        s.separate(samples[0][0 .. len + 2], samples[1][0 .. len + 2], predictors);
    }
    var resampled: [960]i16 = undefined;
    const to = resampled[0..out.len];
    s.channels[0].resampler.run(samples[0][1..][0..len], to);
    for (out, to) |*o, v| o.* = @splat(v);
    if (stereo or was_stereo) {
        s.channels[1].resampler.run(samples[@intFromBool(stereo)][1..][0..len], to);
        for (out, to) |*o, v| o[1] = v;
    }
    s.only_middle = only_middle;
}

fn readPredictors(r: *RangeDecoder) [2]i32 {
    const joint = r.symbol(&tables.stereo_joint, 8);
    var out: [2]i32 = undefined;
    for (&out, [2]u8{ joint / 5, joint % 5 }) |*p, high| {
        const i = r.symbol(&tables.uniform3, 8) + 3 * high;
        const part: i32 = r.symbol(&tables.uniform5, 8);
        const low: i32 = tables.stereo_predictors[i];
        p.* = low + mulWB(tables.stereo_predictors[i + 1] - low, 6554) * (2 * part + 1);
    }
    out[0] -= out[1];
    return out;
}

/// Turns middle and side into left and right.
fn separate(s: *Silk, middle: []i16, side: []i16, predictors: [2]i32) void {
    const n = middle.len - 2;
    const fade = 8 * s.channels[0].rate;
    const part: i32 = @intCast(65536 / fade);
    var p = s.predictors;
    var delta: [2]i32 = undefined;
    for (&delta, predictors, p) |*d, new, old| d.* = roundShift(@as(i32, @as(i16, @truncate(new - old))) * part, 16);
    for (0..n) |i| {
        p = if (i < fade) .{ p[0] + delta[0], p[1] + delta[1] } else predictors;
        const smooth = (@as(i32, middle[i]) + middle[i + 2] + (@as(i32, middle[i + 1]) << 1)) << 9;
        var v = (@as(i32, side[i + 1]) << 8) +% mulWB(smooth, p[0]);
        v +%= mulWB(@as(i32, middle[i + 1]) << 11, p[1]);
        side[i + 1] = saturate(roundShift(v, 8));
    }
    s.predictors = predictors;
    for (middle[1..][0..n], side[1..][0..n]) |*m, *d| {
        const a: i32 = m.*;
        const b: i32 = d.*;
        m.* = saturate(a + b);
        d.* = saturate(a - b);
    }
}
