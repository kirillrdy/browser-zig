//! The part of Opus that codes music, and the high frequencies of speech, as a spectrum.
//! Follows libopus; see its license in tables.zig.
const std = @import("std");
const RangeDecoder = @import("RangeDecoder.zig");
const tables = @import("tables.zig");

const Celt = @This();

const band_count = 21;
const overlap = 120;
const history = 2048;
const max_frame = 960;
const min_period = 15;

const Bands = [band_count]f32;

/// The signal before the last filter, which reaches back to previous frames.
signal: [2][history + overlap]f32 = @splat(@splat(0)),
/// Logarithms of the energy of each band, in this frame and the last two.
energy: [2]Bands = @splat(@splat(0)),
energy_1: [2]Bands = @splat(@splat(-28)),
energy_2: [2]Bands = @splat(@splat(-28)),
seed: u32 = 0,
postfilter: Postfilter = .{},
postfilter_old: Postfilter = .{},
emphasis: [2]f32 = @splat(0),

const Postfilter = struct { period: usize = min_period, gain: f32 = 0, tapset: u8 = 0 };

fn width(band: usize) i32 {
    return @as(i32, tables.bands[band + 1]) - tables.bands[band];
}

/// Decodes a frame of `120 << log` samples in stereo. Of the bands, only those from `start` to
/// `end` are coded.
pub fn decode(d: *Celt, r: *RangeDecoder, log: u2, start: usize, end: usize, channels: usize, out: [][2]f32) void {
    const size = @as(usize, overlap) << log;
    std.debug.assert(out.len == size);
    if (channels == 1) for (&d.energy[0], d.energy[1]) |*a, b| {
        a.* = @max(a.*, b);
    };
    var total: i32 = @intCast(r.data.len * 8);
    var silent = r.tell() >= total;
    if (!silent and r.tell() == 1) silent = r.bit(15);
    if (silent) r.total_bits += total - r.tell();

    var post: Postfilter = .{};
    if (start == 0 and r.tell() + 16 <= total and r.bit(1)) {
        const octave: u5 = @intCast(r.uniform(6));
        post.period = (@as(usize, 16) << octave) + r.bits(4 + octave) - 1;
        post.gain = 0.09375 * @as(f32, @floatFromInt(r.bits(3) + 1));
        if (r.tell() + 2 <= total) post.tapset = r.symbol(&.{ 2, 1, 0 }, 2);
    }
    const transient = log > 0 and r.tell() + 3 <= total and r.bit(3);
    const intra = r.tell() + 3 <= total and r.bit(3);
    d.readCoarseEnergy(r, log, start, end, channels, intra);

    var resolution: [band_count]i32 = undefined;
    readResolution(r, &resolution, log, start, end, transient);
    const spread: Spread = if (r.tell() + 4 <= total) @fromBackingInt(@intCast(r.symbol(&.{ 25, 23, 2, 0 }, 5))) else .normal;

    const c: i32 = @intCast(channels);
    var caps: [band_count]i32 = undefined;
    for (&caps, 0..) |*x, i| {
        x.* = (@as(i32, tables.cache_caps[2 * @as(usize, log) + channels - 1][i]) + 64) * c * (width(i) << log) >> 2;
    }
    var offsets: [band_count]i32 = @splat(0);
    total <<= 3;
    var boost_cost: i32 = 6;
    for (start..end) |i| {
        const w = c * width(i) << log;
        const quanta = @min(w << 3, @max(6 << 3, w));
        var cost = boost_cost;
        while (r.tellFraction() + (cost << 3) < total and offsets[i] < caps[i]) {
            if (!r.bit(@intCast(cost))) break;
            offsets[i] += quanta;
            total -= quanta;
            cost = 1;
        }
        if (offsets[i] > 0) boost_cost = @max(2, boost_cost - 1);
    }
    const trim: i32 = if (r.tellFraction() + (6 << 3) <= total) r.symbol(&.{ 126, 124, 119, 109, 87, 41, 19, 9, 4, 2, 0 }, 7) else 5;
    const len: i32 = @intCast(r.data.len);
    var budget = (len * 8 << 3) - r.tellFraction() - 1;
    const collapse_bits: i32 = if (transient and log >= 2 and budget >= (@as(i32, log) + 2) << 3) 8 else 0;
    budget -= collapse_bits;
    var a: Allocation = .{ .start = start, .end = end, .log = log, .channels = c };
    a.compute(r, &offsets, &caps, trim, budget);

    for (start..end) |i| if (a.fine[i] > 0) for (d.energy[0..channels]) |*energy| {
        const q: f32 = @floatFromInt(r.bits(@intCast(a.fine[i])));
        energy[i] += (q + 0.5) / @as(f32, @floatFromInt(@as(u32, 1) << @intCast(a.fine[i]))) - 0.5;
    };

    var spectrum: [2][max_frame]f32 = undefined;
    var masks: [band_count][2]u8 = @splat(@splat(0));
    var reader: BandReader = .{
        .r = r,
        .seed = d.seed,
        .spread = spread,
        .intensity = a.intensity,
    };
    reader.readAll(&spectrum, &masks, &a, &resolution, transient, (len * 8 << 3) - collapse_bits);
    const refill = collapse_bits > 0 and r.bits(1) != 0;
    var left = len * 8 - r.tell();
    for (0..2) |priority| for (start..end) |i| {
        if (left < c) break;
        if (a.fine[i] >= 8 or @intFromBool(a.low_priority[i]) != priority) continue;
        for (d.energy[0..channels]) |*energy| {
            const q: f32 = @floatFromInt(r.bits(1));
            energy[i] += (q - 0.5) / @as(f32, @floatFromInt(@as(u32, 2) << @intCast(a.fine[i])));
            left -= 1;
        }
    };
    if (refill) d.fillCollapsed(&spectrum, &masks, &a, reader.seed);
    if (silent) for (d.energy[0..channels]) |*energy| {
        energy.* = @splat(-28);
    };

    for (&d.signal) |*s| @memmove(s[0 .. history - size + overlap], s[size..]);
    for (0..channels) |k| {
        scale(&spectrum[k], &d.energy[k], log, start, end, silent);
        d.synthesize(k, &spectrum[k], size, transient);
        if (channels == 1) d.synthesize(1, &spectrum[k], size, transient);
    }
    for (&d.signal) |*s| {
        combFilter(s, history - size, overlap, d.postfilter_old, d.postfilter);
        if (log > 0) combFilter(s, history - size + overlap, size - overlap, d.postfilter, post);
    }
    d.postfilter_old = if (log > 0) post else d.postfilter;
    d.postfilter = post;
    d.postfilter.period = @max(post.period, min_period);
    d.postfilter_old.period = @max(d.postfilter_old.period, min_period);

    if (channels == 1) d.energy[1] = d.energy[0];
    if (transient) {
        for (&d.energy_1, d.energy) |*x, y| for (x, y) |*p, q| {
            p.* = @min(p.*, q);
        };
    } else {
        d.energy_2 = d.energy_1;
        d.energy_1 = d.energy;
    }
    for (0..2) |k| for (0..band_count) |i| if (i < start or i >= end) {
        d.energy[k][i] = 0;
        d.energy_1[k][i] = -28;
        d.energy_2[k][i] = -28;
    };
    d.seed = r.range;

    for (&d.emphasis, 0..) |*m, k| for (out, d.signal[k][history - size ..][0..size]) |*o, x| {
        const v = x + m.*;
        m.* = 0.85000610 * v;
        o[k] = v / 32768;
    };
}

fn readCoarseEnergy(d: *Celt, r: *RangeDecoder, log: u2, start: usize, end: usize, channels: usize, intra: bool) void {
    const model = &tables.energy_model[log][@intFromBool(intra)];
    const coef: f32 = if (intra) 0 else ([4]f32{ 29440, 26112, 21248, 16384 })[log] / 32768;
    const beta: f32 = (if (intra) 4915 else ([4]f32{ 30147, 22282, 12124, 6554 })[log]) / 32768;
    var previous: [2]f32 = @splat(0);
    const budget: i32 = @intCast(r.data.len * 8);
    for (start..end) |i| for (d.energy[0..channels], previous[0..channels]) |*energy, *p| {
        const left = budget - r.tell();
        const q: i32 = if (left >= 15) blk: {
            const at = @min(2 * i, 40);
            break :blk readLaplace(r, @as(u32, model[at]) << 7, @as(u32, model[at + 1]) << 6);
        } else if (left >= 2) blk: {
            const v: i32 = r.symbol(&.{ 2, 1, 0 }, 2);
            break :blk (v >> 1) ^ -(v & 1);
        } else if (left >= 1) -@as(i32, @intFromBool(r.bit(1))) else -1;
        const v: f32 = @floatFromInt(q);
        energy[i] = coef * @max(-9, energy[i]) + p.* + v;
        p.* += v - beta * v;
    };
}

fn readLaplace(r: *RangeDecoder, first: u32, decay: u32) i32 {
    const at = r.decode(32768);
    var size = first;
    var low: u32 = 0;
    var v: i32 = 0;
    if (at >= size) {
        v = 1;
        low = size;
        size = ((32768 - 32 - size) * (16384 - decay) >> 15) + 1;
        while (size > 1 and at >= low + 2 * size) {
            size *= 2;
            low += size;
            size = ((size - 2) * decay >> 15) + 1;
            v += 1;
        }
        if (size <= 1) {
            const more = (at - low) >> 1;
            v += @intCast(more);
            low += 2 * more;
        }
        if (at < low + size) v = -v else low += size;
    }
    r.update(low, @min(low + size, 32768), 32768);
    return v;
}

/// Reads for each band whether to trade resolution in time for resolution in frequency.
fn readResolution(r: *RangeDecoder, out: *[band_count]i32, log: u2, start: usize, end: usize, transient: bool) void {
    const table = [4][2][2][2]i8{
        .{ .{ .{ 0, -1 }, .{ 0, -1 } }, .{ .{ 0, -1 }, .{ 0, -1 } } },
        .{ .{ .{ 0, -1 }, .{ 0, -2 } }, .{ .{ 1, 0 }, .{ 1, -1 } } },
        .{ .{ .{ 0, -2 }, .{ 0, -3 } }, .{ .{ 2, 0 }, .{ 1, -1 } } },
        .{ .{ .{ 0, -2 }, .{ 0, -3 } }, .{ .{ 3, 0 }, .{ 1, -1 } } },
    };
    const choices = &table[log][@intFromBool(transient)];
    var budget: i32 = @intCast(r.data.len * 8);
    var cost: u5 = if (transient) 2 else 4;
    const has_choice = log > 0 and r.tell() + cost + 1 <= budget;
    if (has_choice) budget -= 1;
    var flags: [band_count]bool = undefined;
    var current = false;
    var changed = false;
    for (start..end) |i| {
        if (r.tell() + cost <= budget) {
            if (r.bit(cost)) current = !current;
            changed = changed or current;
        }
        flags[i] = current;
        cost = if (transient) 4 else 5;
    }
    const at: usize = @intFromBool(changed);
    const choice: usize = @intFromBool(has_choice and choices[0][at] != choices[1][at] and r.bit(1));
    for (start..end) |i| out[i] = choices[choice][@intFromBool(flags[i])];
}

/// How the bits of a frame are shared out between its bands.
const Allocation = struct {
    start: usize,
    end: usize,
    log: u2,
    channels: i32,
    /// In eighths of a bit.
    pulses: [band_count]i32 = @splat(0),
    fine: [band_count]i32 = @splat(0),
    low_priority: [band_count]bool = @splat(false),
    /// Bands from this one on are only coded once, for both channels.
    intensity: usize = 0,
    dual: bool = false,
    coded: usize = 0,
    balance: i32 = 0,

    fn compute(a: *Allocation, r: *RangeDecoder, offsets: *const [band_count]i32, caps: *const [band_count]i32, trim: i32, budget: i32) void {
        const c = a.channels;
        const log: u5 = a.log;
        const start = a.start;
        const end = a.end;
        var total: i32 = @max(budget, 0);
        const skip_bits: i32 = if (total >= 8) 8 else 0;
        total -= skip_bits;
        var intensity_bits: i32 = 0;
        var dual_bits: i32 = 0;
        if (c == 2) {
            intensity_bits = tables.log2_fractions[end - start];
            if (intensity_bits > total) intensity_bits = 0 else {
                total -= intensity_bits;
                dual_bits = if (total >= 8) 8 else 0;
                total -= dual_bits;
            }
        }
        var threshold: [band_count]i32 = undefined;
        var tilt: [band_count]i32 = undefined;
        for (start..end) |j| {
            const w = width(j);
            threshold[j] = @max(c << 3, (3 * w << log << 3) >> 4);
            tilt[j] = c * w * (trim - 5 - log) * @as(i32, @intCast(end - j - 1)) * (@as(i32, 1) << (log + 3)) >> 6;
            if (w << log == 1) tilt[j] -= c << 3;
        }
        const wanted = struct {
            fn wanted(al: *const Allocation, t: *const [band_count]i32, vector: usize, j: usize) i32 {
                const v = al.channels * width(j) * tables.allocation[vector][j] << al.log >> 2;
                return if (v > 0) @max(0, v + t[j]) else v;
            }
        }.wanted;
        var low: usize = 1;
        var high: usize = tables.allocation.len - 1;
        while (low <= high) {
            const middle = (low + high) / 2;
            var sum: i32 = 0;
            var done = false;
            var j = end;
            while (j > start) {
                j -= 1;
                const v = wanted(a, &tilt, middle, j) + offsets[j];
                if (v >= threshold[j] or done) {
                    done = true;
                    sum += @min(v, caps[j]);
                } else if (v >= c << 3) sum += c << 3;
            }
            if (sum > total) high = middle - 1 else low = middle + 1;
        }
        high = low;
        low -= 1;
        var skip_start = start;
        var base: [band_count]i32 = undefined;
        var extra: [band_count]i32 = undefined;
        for (start..end) |j| {
            base[j] = wanted(a, &tilt, low, j) + if (low > 0) offsets[j] else 0;
            const more = (if (high >= tables.allocation.len) @max(0, caps[j] + if (caps[j] > 0) tilt[j] else 0) else wanted(a, &tilt, high, j)) + offsets[j];
            if (offsets[j] > 0) skip_start = j;
            extra[j] = @max(0, more - base[j]);
        }
        a.interpolate(r, &base, &extra, &threshold, caps, total, skip_start, skip_bits, intensity_bits, dual_bits);
    }

    fn interpolate(a: *Allocation, r: *RangeDecoder, base: *const [band_count]i32, extra: *const [band_count]i32, threshold: *const [band_count]i32, caps: *const [band_count]i32, budget: i32, skip_start: usize, skip_bits: i32, reserved_intensity: i32, reserved_dual: i32) void {
        const c = a.channels;
        const log: u5 = a.log;
        const start = a.start;
        const end = a.end;
        const floor = c << 3;
        const stereo: u1 = @intFromBool(c > 1);
        const bits = &a.pulses;
        var total = budget;
        var intensity_bits = reserved_intensity;
        var low: i32 = 0;
        var high: i32 = 64;
        for (0..6) |_| {
            const middle = (low + high) >> 1;
            var sum: i32 = 0;
            var done = false;
            var j = end;
            while (j > start) {
                j -= 1;
                const v = base[j] + (middle * extra[j] >> 6);
                if (v >= threshold[j] or done) {
                    done = true;
                    sum += @min(v, caps[j]);
                } else if (v >= floor) sum += floor;
            }
            if (sum > total) high = middle else low = middle;
        }
        var sum: i32 = 0;
        var done = false;
        var j = end;
        while (j > start) {
            j -= 1;
            var v = base[j] + (low * extra[j] >> 6);
            if (v < threshold[j] and !done) v = if (v >= floor) floor else 0 else done = true;
            bits[j] = @min(v, caps[j]);
            sum += bits[j];
        }
        var coded = end;
        while (true) : (coded -= 1) {
            j = coded - 1;
            if (j <= skip_start) {
                total += skip_bits;
                break;
            }
            const span = @as(i32, tables.bands[coded]) - tables.bands[start];
            // The budget may be exceeded here, and the division is one of unsigned numbers.
            const each: i32 = @bitCast(@as(u32, @bitCast(total - sum)) / @as(u32, @intCast(span)));
            const left = (total - sum) -% span *% each;
            const rest = @max(left - (@as(i32, tables.bands[j]) - tables.bands[start]), 0);
            var band_bits = bits[j] +% each *% width(j) +% rest;
            if (band_bits >= @max(threshold[j], floor + 8)) {
                if (r.bit(1)) break;
                sum += 8;
                band_bits -= 8;
            }
            sum -= bits[j] + intensity_bits;
            if (intensity_bits > 0) intensity_bits = tables.log2_fractions[j - start];
            sum += intensity_bits;
            if (band_bits >= floor) {
                sum += floor;
                bits[j] = floor;
            } else bits[j] = 0;
        }
        a.coded = coded;
        if (intensity_bits > 0) a.intensity = start + r.uniform(@intCast(coded + 1 - start));
        if (a.intensity <= start) total += reserved_dual else if (reserved_dual > 0) a.dual = r.bit(1);

        var left: i32 = @max(0, total - sum);
        const span = @as(i32, tables.bands[coded]) - tables.bands[start];
        const each = @divTrunc(left, span);
        left -= span * each;
        for (start..coded) |i| bits[i] += each * width(i);
        for (start..coded) |i| {
            const v = @min(left, width(i));
            bits[i] += v;
            left -= v;
        }
        var balance: i32 = 0;
        for (start..coded) |i| {
            const n = width(i) << log;
            const bit = bits[i] + balance;
            var excess: i32 = 0;
            if (n > 1) {
                excess = @max(bit - caps[i], 0);
                bits[i] = bit - excess;
                const den = c * n + @intFromBool(c == 2 and n > 2 and !a.dual and i < a.intensity);
                const cost = den * (@as(i32, tables.log_sizes[i]) + (@as(i32, log) << 3));
                var offset = (cost >> 1) - den * 21;
                if (n == 2) offset += den << 3 >> 2;
                if (bits[i] + offset < den * 2 << 3) offset += cost >> 2 else if (bits[i] + offset < den * 3 << 3) offset += cost >> 3;
                var fine = @divTrunc(@max(0, bits[i] + offset + (den << 2)), den) >> 3;
                if (c * fine > bits[i] >> 3) fine = bits[i] >> stereo >> 3;
                fine = @min(fine, 8);
                a.fine[i] = fine;
                a.low_priority[i] = fine * (den << 3) >= bits[i] + offset;
                bits[i] -= c * fine << 3;
            } else {
                excess = @max(0, bit - (c << 3));
                bits[i] = bit - excess;
                a.fine[i] = 0;
                a.low_priority[i] = true;
            }
            if (excess > 0) {
                const more = @min(excess >> (@as(u5, stereo) + 3), 8 - a.fine[i]);
                a.fine[i] += more;
                const used = more * c << 3;
                a.low_priority[i] = used >= excess - balance;
                excess -= used;
            }
            balance = excess;
        }
        a.balance = balance;
        for (coded..end) |i| {
            a.fine[i] = bits[i] >> stereo >> 3;
            bits[i] = 0;
            a.low_priority[i] = a.fine[i] < 1;
        }
    }
};

const Spread = enum(u2) { none, light, normal, aggressive };

fn nextSeed(seed: u32) u32 {
    return seed *% 1664525 +% 1013904223;
}

fn fractionMul(a: i32, b: i32) i32 {
    return (16384 + @as(i32, @as(i16, @truncate(a))) * @as(i16, @truncate(b))) >> 15;
}

/// The cosine as an integer, exactly as the encoder computes it.
fn exactCos(x: i32) i32 {
    const x2 = (4096 + x * x) >> 13;
    return 1 + (32767 - x2) + fractionMul(x2, -7651 + fractionMul(x2, 8277 + fractionMul(-626, x2)));
}

fn exactLogTan(sin: i32, cos: i32) i32 {
    const log_cos: i32 = 32 - @as(i32, @clz(cos));
    const log_sin: i32 = 32 - @as(i32, @clz(sin));
    const c = cos << @intCast(15 - log_cos);
    const s = sin << @intCast(15 - log_sin);
    return (log_sin - log_cos) * (1 << 11) + fractionMul(s, fractionMul(s, -2597) + 7932) - fractionMul(c, fractionMul(c, -2597) + 7932);
}

/// Reads the shape of the spectrum in each band.
const BandReader = struct {
    r: *RangeDecoder,
    seed: u32,
    spread: Spread,
    intensity: usize,
    band: usize = 0,
    change: i32 = 0,
    remaining: i32 = 0,

    const max_band = 176;
    const Lowband = ?[*]const f32;

    fn readAll(s: *BandReader, spectrum: *[2][max_frame]f32, masks: *[band_count][2]u8, a: *const Allocation, resolution: *const [band_count]i32, transient: bool, total: i32) void {
        const log = a.log;
        const start = a.start;
        const blocks: u32 = if (transient) @as(u32, 1) << log else 1;
        const stereo = a.channels == 2;
        var dual = a.dual;
        var balance = a.balance;
        const origin = @as(usize, tables.bands[start]) << log;
        // The bands so far, scaled to a common level, to fill those without any bits.
        var norm: [2][max_frame]f32 = @splat(@splat(0));
        var lowband: usize = 0;
        var update = true;
        for (start..a.end) |i| {
            s.band = i;
            const at = @as(usize, tables.bands[i]) << log;
            const n = @as(usize, @intCast(width(i))) << log;
            const x = spectrum[0][at..][0..n];
            const y = spectrum[1][at..][0..n];
            const tell = s.r.tellFraction();
            if (i != start) balance -= tell;
            s.remaining = total - tell - 1;
            var b: i32 = 0;
            if (i < a.coded) {
                const share = @divTrunc(balance, @as(i32, @intCast(@min(3, a.coded - i))));
                b = std.math.clamp(@min(s.remaining + 1, a.pulses[i] + share), 0, 16383);
            }
            if ((at >= n + origin or i == start + 1) and (update or lowband == 0)) lowband = i;
            if (i == start + 1) {
                const n1 = @as(usize, @intCast(width(start))) << log;
                if (n > n1) for (norm[0..if (dual) 2 else 1]) |*v| {
                    std.mem.copyForwards(f32, v[n1..n], v[2 * n1 - n .. n1]);
                };
            }
            s.change = resolution[i];
            const all: u32 = (@as(u32, 1) << @intCast(blocks)) - 1;
            var fill: [2]u32 = .{ all, all };
            var low: [2]Lowband = .{ null, null };
            if (lowband != 0 and (s.spread != .aggressive or blocks > 1 or s.change < 0)) {
                const low_at = (@as(usize, tables.bands[lowband]) << log) - origin -| n;
                low = .{ norm[0][low_at..].ptr, norm[1][low_at..].ptr };
                var from = lowband - 1;
                while (@as(usize, tables.bands[from]) << log > low_at + origin) from -= 1;
                var to = lowband;
                while (to < i and @as(usize, tables.bands[to]) << log < low_at + origin + n) to += 1;
                fill = .{ 0, 0 };
                for (masks[from..to]) |m| {
                    fill[0] |= m[0];
                    fill[1] |= m[if (stereo) 1 else 0];
                }
            }
            if (dual and i == a.intensity) {
                dual = false;
                for (norm[0][0 .. at - origin], norm[1][0 .. at - origin]) |*p, q| p.* = (p.* + q) / 2;
            }
            const last = i + 1 == a.end;
            const out: [2]?[*]f32 = if (last) .{ null, null } else .{ norm[0][at - origin ..].ptr, norm[1][at - origin ..].ptr };
            var mask: [2]u32 = undefined;
            if (dual) {
                mask[0] = s.readBand(x, @divTrunc(b, 2), blocks, low[0], log, out[0], 1, fill[0]);
                mask[1] = s.readBand(y, @divTrunc(b, 2), blocks, low[1], log, out[1], 1, fill[1]);
            } else {
                const f = fill[0] | fill[1];
                mask[0] = if (stereo) s.readStereo(x, y, b, blocks, low[0], log, out[0], f) else s.readBand(x, b, blocks, low[0], log, out[0], 1, f);
                mask[1] = mask[0];
            }
            masks[i] = .{ @truncate(mask[0]), @truncate(mask[1]) };
            balance += a.pulses[i] + tell;
            update = b > @as(i32, @intCast(n)) << 3;
        }
    }

    const Split = struct { inverted: bool = false, middle: i32, side: i32, delta: i32, theta: i32, cost: i32 };

    /// Reads the angle between the halves of a band, or between its channels.
    fn readSplit(s: *BandReader, n: usize, b: *i32, blocks: u32, blocks_before: u32, log: i32, stereo: bool, fill: *u32) Split {
        const r = s.r;
        const size: i32 = @intCast(n);
        const cap = @as(i32, tables.log_sizes[s.band]) + log * 8;
        const offset = (cap >> 1) - @as(i32, if (stereo and n == 2) 16 else 4);
        var steps: u32 = 1;
        if (!stereo or s.band < s.intensity) {
            const count = 2 * size - 1 - @intFromBool(stereo and n == 2);
            const q = @min(8 << 3, b.* - cap - (4 << 3), @divTrunc(b.* + count * offset, count));
            const table = [8]u32{ 16384, 17866, 19483, 21247, 23170, 25267, 27554, 30048 };
            if (q >= 4) steps = ((table[@intCast(q & 7)] >> @intCast(14 - (q >> 3))) + 1) >> 1 << 1;
        }
        const before = r.tellFraction();
        var theta: u32 = 0;
        var inverted = false;
        if (steps != 1) {
            const half = steps / 2;
            if (stereo and n > 2) {
                const total = 3 * (half + 1) + half;
                const at = r.decode(total);
                theta = if (at < (half + 1) * 3) at / 3 else half + 1 + (at - (half + 1) * 3);
                if (theta <= half) r.update(3 * theta, 3 * (theta + 1), total) else {
                    const low = theta - 1 - half + (half + 1) * 3;
                    r.update(low, low + 1, total);
                }
            } else if (blocks_before > 1 or stereo) {
                theta = r.uniform(steps + 1);
            } else {
                const total = (half + 1) * (half + 1);
                const at = r.decode(total);
                if (at < half * (half + 1) >> 1) {
                    theta = (std.math.sqrt(8 * at + 1) - 1) >> 1;
                    const low = theta * (theta + 1) >> 1;
                    r.update(low, low + theta + 1, total);
                } else {
                    theta = (2 * (steps + 1) - std.math.sqrt(8 * (total - at - 1) + 1)) >> 1;
                    const low = total - ((steps + 1 - theta) * (steps + 2 - theta) >> 1);
                    r.update(low, low + steps + 1 - theta, total);
                }
            }
            theta = theta * 16384 / steps;
        } else if (stereo and b.* > 2 << 3 and s.remaining > 2 << 3) inverted = r.bit(2);
        const cost = r.tellFraction() - before;
        b.* -= cost;
        const all = (@as(u32, 1) << @intCast(blocks)) - 1;
        if (theta == 0) {
            fill.* &= all;
            return .{ .inverted = inverted, .middle = 32767, .side = 0, .delta = -16384, .theta = 0, .cost = cost };
        }
        if (theta == 16384) {
            fill.* &= all << @intCast(blocks);
            return .{ .middle = 0, .side = 32767, .delta = 16384, .theta = 16384, .cost = cost };
        }
        const middle = exactCos(@intCast(theta));
        const side = exactCos(@intCast(16384 - theta));
        return .{ .middle = middle, .side = side, .delta = fractionMul((size - 1) << 7, exactLogTan(side, middle)), .theta = @intCast(theta), .cost = cost };
    }

    fn readSign(s: *BandReader) f32 {
        if (s.remaining < 8) return 1;
        s.remaining -= 8;
        return if (s.r.bits(1) != 0) -1 else 1;
    }

    fn readStereo(s: *BandReader, x: []f32, y: []f32, bits: i32, blocks: u32, low: Lowband, log: i32, out: ?[*]f32, fill_before: u32) u32 {
        const n = x.len;
        if (n == 1) {
            x[0] = s.readSign();
            y[0] = s.readSign();
            if (out) |o| o[0] = x[0];
            return 1;
        }
        var b = bits;
        var fill = fill_before;
        const split = s.readSplit(n, &b, blocks, blocks, log, true, &fill);
        const middle = @as(f32, @floatFromInt(split.middle)) / 32768;
        const side = @as(f32, @floatFromInt(split.side)) / 32768;
        var mask: u32 = undefined;
        if (n == 2) {
            const side_bits: i32 = if (split.theta != 0 and split.theta != 16384) 8 else 0;
            const swap = split.theta > 8192;
            s.remaining -= split.cost + side_bits;
            const p = if (swap) y else x;
            const q = if (swap) x else y;
            const sign: f32 = if (side_bits > 0 and s.r.bits(1) != 0) -1 else 1;
            mask = s.readBand(p, b - side_bits, blocks, low, log, out, 1, fill_before);
            q[0] = -sign * p[1];
            q[1] = sign * p[0];
            for (x, y) |*u, *v| {
                const m = middle * u.*;
                const d = side * v.*;
                u.* = m - d;
                v.* = m + d;
            }
        } else {
            var middle_bits: i32 = @max(0, @min(b, @divTrunc(b - split.delta, 2)));
            var side_bits = b - middle_bits;
            s.remaining -= split.cost;
            const before = s.remaining;
            if (middle_bits >= side_bits) {
                mask = s.readBand(x, middle_bits, blocks, low, log, out, 1, fill);
                const rebalance = middle_bits - (before - s.remaining);
                if (rebalance > 3 << 3 and split.theta != 0) side_bits += rebalance - (3 << 3);
                mask |= s.readBand(y, side_bits, blocks, null, log, null, side, fill >> @intCast(blocks));
            } else {
                mask = s.readBand(y, side_bits, blocks, null, log, null, side, fill >> @intCast(blocks));
                const rebalance = side_bits - (before - s.remaining);
                if (rebalance > 3 << 3 and split.theta != 16384) middle_bits += rebalance - (3 << 3);
                mask |= s.readBand(x, middle_bits, blocks, low, log, out, 1, fill);
            }
            merge(x, y, middle);
        }
        if (split.inverted) for (y) |*v| {
            v.* = -v.*;
        };
        return mask;
    }

    /// Turns the middle and side of a band into left and right.
    fn merge(x: []f32, y: []f32, middle: f32) void {
        var product: f32 = 0;
        var side: f32 = 0;
        for (x, y) |u, v| {
            product += u * v;
            side += v * v;
        }
        product *= middle;
        const left = middle * middle + side - 2 * product;
        const right = middle * middle + side + 2 * product;
        if (left < 6e-4 or right < 6e-4) {
            @memcpy(y, x);
            return;
        }
        const gain_left = 1 / @sqrt(left);
        const gain_right = 1 / @sqrt(right);
        for (x, y) |*u, *v| {
            const m = middle * u.*;
            const d = v.*;
            u.* = gain_left * (m - d);
            v.* = gain_right * (m + d);
        }
    }

    fn readBand(s: *BandReader, x: []f32, b: i32, blocks_before: u32, low: Lowband, log: i32, out: ?[*]f32, gain: f32, fill_before: u32) u32 {
        const n = x.len;
        if (n == 1) {
            x[0] = s.readSign();
            if (out) |o| o[0] = x[0];
            return 1;
        }
        var blocks = blocks_before;
        var fill = fill_before;
        var change = s.change;
        const recombine: u5 = @intCast(@max(0, change));
        var per_block = n / blocks;
        const long = blocks == 1;
        var copy: [max_band]f32 = undefined;
        if (low) |l| @memcpy(copy[0..n], l);
        const lowband: ?[]f32 = if (low != null) copy[0..n] else null;
        for (0..recombine) |k| {
            const interleaved = [16]u8{ 0, 1, 1, 1, 2, 3, 3, 3, 2, 3, 3, 3, 2, 3, 3, 3 };
            if (lowband) |l| haar(l, n >> @intCast(k), @as(usize, 1) << @intCast(k));
            fill = interleaved[fill & 15] | @as(u32, interleaved[fill >> 4 & 15]) << 2;
        }
        blocks >>= recombine;
        per_block <<= recombine;
        var divided: u32 = 0;
        while (per_block & 1 == 0 and change < 0) {
            if (lowband) |l| haar(l, per_block, blocks);
            fill |= fill << @intCast(blocks);
            blocks <<= 1;
            per_block >>= 1;
            divided += 1;
            change += 1;
        }
        const stride = blocks << recombine;
        if (blocks > 1) if (lowband) |l| deinterleave(l, stride, long);
        var mask = s.readPart(x, b, blocks, if (lowband) |l| l.ptr else null, log, gain, fill);
        if (blocks > 1) interleave(x, stride, long);
        for (0..divided) |_| {
            blocks >>= 1;
            per_block <<= 1;
            mask |= mask >> @intCast(blocks);
            haar(x, per_block, blocks);
        }
        for (0..recombine) |k| {
            const spaced = [16]u8{ 0x00, 0x03, 0x0C, 0x0F, 0x30, 0x33, 0x3C, 0x3F, 0xC0, 0xC3, 0xCC, 0xCF, 0xF0, 0xF3, 0xFC, 0xFF };
            mask = spaced[mask & 15];
            haar(x, n >> @intCast(k), @as(usize, 1) << @intCast(k));
        }
        blocks <<= recombine;
        if (out) |o| {
            const level = @sqrt(@as(f32, @floatFromInt(n)));
            for (o[0..n], x) |*to, v| to.* = level * v;
        }
        return mask & ((@as(u32, 1) << @intCast(blocks)) - 1);
    }

    fn readPart(s: *BandReader, x: []f32, bits: i32, blocks_before: u32, low: Lowband, log_before: i32, gain: f32, fill_before: u32) u32 {
        const n = x.len;
        var log = log_before;
        var b = bits;
        var fill = fill_before;
        const cache = tables.cache_bits[@intCast(@max(0, tables.cache_index[@intCast(log + 1)][s.band]))..];
        if (log != -1 and b > @as(i32, cache[cache[0]]) + 12 and n > 2) {
            const half = n / 2;
            log -= 1;
            if (blocks_before == 1) fill = (fill & 1) | (fill << 1);
            const blocks = (blocks_before + 1) >> 1;
            const split = s.readSplit(half, &b, blocks, blocks_before, log, false, &fill);
            const middle = gain * @as(f32, @floatFromInt(split.middle)) / 32768;
            const side = gain * @as(f32, @floatFromInt(split.side)) / 32768;
            var delta = split.delta;
            if (blocks_before > 1 and split.theta & 0x3FFF != 0) {
                if (split.theta > 8192) delta -= delta >> @intCast(4 - log) else delta = @min(0, delta + (@as(i32, @intCast(half)) << 3 >> @intCast(5 - log)));
            }
            var first_bits: i32 = @max(0, @min(b, @divTrunc(b - delta, 2)));
            var second_bits = b - first_bits;
            s.remaining -= split.cost;
            const low_second: Lowband = if (low) |l| l + half else null;
            const before = s.remaining;
            const shift: u5 = @intCast(blocks_before >> 1);
            if (first_bits >= second_bits) {
                const mask = s.readPart(x[0..half], first_bits, blocks, low, log, middle, fill);
                const rebalance = first_bits - (before - s.remaining);
                if (rebalance > 3 << 3 and split.theta != 0) second_bits += rebalance - (3 << 3);
                return mask | s.readPart(x[half..], second_bits, blocks, low_second, log, side, fill >> @intCast(blocks)) << shift;
            }
            const mask = s.readPart(x[half..], second_bits, blocks, low_second, log, side, fill >> @intCast(blocks)) << shift;
            const rebalance = second_bits - (before - s.remaining);
            if (rebalance > 3 << 3 and split.theta != 16384) first_bits += rebalance - (3 << 3);
            return mask | s.readPart(x[0..half], first_bits, blocks, low, log, middle, fill);
        }
        var q = bitsToPulses(cache, b);
        while (true) {
            const cost: i32 = if (q == 0) 0 else @as(i32, cache[q]) + 1;
            if (s.remaining >= cost or q == 0) {
                s.remaining -= cost;
                break;
            }
            q -= 1;
        }
        if (q != 0) {
            const pulses: usize = if (q < 8) q else (8 + (q & 7)) << @intCast((q >> 3) - 1);
            return s.readPulses(x, pulses, blocks_before, gain);
        }
        const all = (@as(u32, 1) << @intCast(blocks_before)) - 1;
        fill &= all;
        if (fill == 0) {
            @memset(x, 0);
            return 0;
        }
        var mask = fill;
        if (low) |l| {
            for (x, l) |*v, from| {
                s.seed = nextSeed(s.seed);
                v.* = from + @as(f32, if (s.seed & 0x8000 != 0) 1.0 / 256.0 else -1.0 / 256.0);
            }
        } else {
            for (x) |*v| {
                s.seed = nextSeed(s.seed);
                v.* = @floatFromInt(@as(i32, @bitCast(s.seed)) >> 20);
            }
            mask = all;
        }
        normalize(x, gain);
        return mask;
    }

    fn bitsToPulses(cache: []const u8, bits: i32) usize {
        const b = bits - 1;
        var low: usize = 0;
        var high: usize = cache[0];
        for (0..6) |_| {
            const middle = (low + high + 1) >> 1;
            if (cache[middle] >= b) high = middle else low = middle;
        }
        const below: i32 = if (low == 0) -1 else cache[low];
        return if (b - below <= @as(i32, cache[high]) - b) low else high;
    }

    /// Reads which of all the ways to place `k` signed pulses is used.
    fn readPulses(s: *BandReader, x: []f32, k: usize, blocks: u32, gain: f32) u32 {
        const n = x.len;
        // Row n of the number of ways to place pulses where the first is not negative.
        var row: [130]u32 = undefined;
        row[0] = 0;
        row[1] = 1;
        for (row[2 .. k + 2], 2..) |*u, i| u.* = @intCast(2 * i - 1);
        for (2..n) |_| {
            var carry: u32 = 1;
            for (2..k + 2) |j| {
                const next = row[j] +% row[j - 1] +% carry;
                row[j - 1] = carry;
                carry = next;
            }
            row[k + 1] = carry;
        }
        var index = s.r.uniform(row[k] +% row[k + 1]);
        var left = k;
        var pulses: [max_band]i32 = undefined;
        var energy: f32 = 0;
        for (pulses[0..n]) |*p| {
            const negative = index >= row[left + 1];
            if (negative) index -= row[left + 1];
            const before = left;
            while (row[left] > index) left -= 1;
            index -= row[left];
            const v: i32 = @intCast(before - left);
            p.* = if (negative) -v else v;
            energy += @floatFromInt(v * v);
            var carry: u32 = 0;
            for (1..left + 2) |j| {
                const next = row[j] -% row[j - 1] -% carry;
                row[j - 1] = carry;
                carry = next;
            }
            row[left + 1] = carry;
        }
        const g = gain / @sqrt(energy);
        for (x, pulses[0..n]) |*v, p| v.* = g * @as(f32, @floatFromInt(p));
        s.rotate(x, k, blocks);
        if (blocks <= 1) return 1;
        var mask: u32 = 0;
        const each = n / blocks;
        for (0..blocks) |i| {
            if (!std.mem.allEqual(i32, pulses[i * each ..][0..each], 0)) mask |= @as(u32, 1) << @intCast(i);
        }
        return mask;
    }

    /// Spreads few pulses over their neighbours, so that they sound less like tones.
    fn rotate(s: *const BandReader, x: []f32, k: usize, blocks: u32) void {
        if (2 * k >= x.len or s.spread == .none) return;
        const factor: usize = switch (s.spread) {
            .none => unreachable,
            .light => 15,
            .normal => 10,
            .aggressive => 5,
        };
        const len: f32 = @floatFromInt(x.len);
        const g = len / @as(f32, @floatFromInt(x.len + factor * k));
        const theta = g * g / 2;
        const c = @cos(theta * std.math.pi / 2.0);
        const v = @cos((1 - theta) * std.math.pi / 2.0);
        var second: usize = 0;
        if (x.len >= 8 * blocks) {
            second = 1;
            while ((second * second + second) * blocks + (blocks >> 2) < x.len) second += 1;
        }
        const each = x.len / blocks;
        for (0..blocks) |i| {
            const part = x[i * each ..][0..each];
            if (second > 0) rotateBy(part, second, v, c);
            rotateBy(part, 1, c, v);
        }
    }

    fn rotateBy(x: []f32, stride: usize, c: f32, s: f32) void {
        if (x.len < stride) return;
        for (0..x.len - stride) |i| turn(x, i, stride, c, s);
        if (x.len < 2 * stride + 1) return;
        var i = x.len - 2 * stride;
        while (i > 0) {
            i -= 1;
            turn(x, i, stride, c, s);
        }
    }

    inline fn turn(x: []f32, i: usize, stride: usize, c: f32, s: f32) void {
        const a = x[i];
        const b = x[i + stride];
        x[i + stride] = c * b + s * a;
        x[i] = c * a - s * b;
    }

    fn haar(x: []f32, n: usize, stride: usize) void {
        for (0..stride) |i| for (0..n / 2) |j| {
            const a = std.math.sqrt1_2 * x[stride * 2 * j + i];
            const b = std.math.sqrt1_2 * x[stride * (2 * j + 1) + i];
            x[stride * 2 * j + i] = a + b;
            x[stride * (2 * j + 1) + i] = a - b;
        };
    }

    const order = [30]u8{ 1, 0, 3, 0, 2, 1, 7, 0, 4, 3, 6, 1, 5, 2, 15, 0, 8, 7, 12, 3, 11, 4, 14, 1, 9, 6, 13, 2, 10, 5 };

    fn deinterleave(x: []f32, stride: usize, hadamard: bool) void {
        const n = x.len / stride;
        var copy: [max_band]f32 = undefined;
        @memcpy(copy[0..x.len], x);
        for (0..stride) |i| {
            const to = if (hadamard) order[stride - 2 + i] else i;
            for (0..n) |j| x[to * n + j] = copy[j * stride + i];
        }
    }

    fn interleave(x: []f32, stride: usize, hadamard: bool) void {
        const n = x.len / stride;
        var copy: [max_band]f32 = undefined;
        @memcpy(copy[0..x.len], x);
        for (0..stride) |i| {
            const from = if (hadamard) order[stride - 2 + i] else i;
            for (0..n) |j| x[j * stride + i] = copy[from * n + j];
        }
    }
};

fn normalize(x: []f32, gain: f32) void {
    var energy: f32 = 1e-15;
    for (x) |v| energy += v * v;
    const g = gain / @sqrt(energy);
    for (x) |*v| v.* *= g;
}

/// Puts noise in the short blocks of a transient that got no pulses at all.
fn fillCollapsed(d: *const Celt, spectrum: *[2][max_frame]f32, masks: *const [band_count][2]u8, a: *const Allocation, seed_before: u32) void {
    var seed = seed_before;
    const channels: usize = @intCast(a.channels);
    const blocks = @as(usize, 1) << a.log;
    for (a.start..a.end) |i| {
        const w: usize = @intCast(width(i));
        const depth: f32 = @floatFromInt(@divTrunc(1 + a.pulses[i], width(i)) >> a.log);
        const threshold = 0.5 * @exp2(-0.125 * depth);
        const level = 1 / @sqrt(@as(f32, @floatFromInt(w << a.log)));
        for (0..channels) |c| {
            var before_1 = d.energy_1[c][i];
            var before_2 = d.energy_2[c][i];
            if (channels == 1) {
                before_1 = @max(before_1, d.energy_1[1][i]);
                before_2 = @max(before_2, d.energy_2[1][i]);
            }
            const rise = @max(0, d.energy[c][i] - @min(before_1, before_2));
            var g = 2 * @exp2(-rise);
            if (a.log == 3) g *= 1.41421356;
            g = @min(threshold, g) * level;
            const x = spectrum[c][@as(usize, tables.bands[i]) << a.log ..][0 .. w << a.log];
            var filled = false;
            for (0..blocks) |k| if (masks[i][c] >> @intCast(k) & 1 == 0) {
                for (0..w) |j| {
                    seed = nextSeed(seed);
                    x[(j << a.log) + k] = if (seed & 0x8000 != 0) g else -g;
                }
                filled = true;
            };
            if (filled) normalize(x, 1);
        }
    }
}

const means = [band_count]f32{ 6.4375, 6.25, 5.75, 5.3125, 5.0625, 4.8125, 4.5, 4.375, 4.875, 4.6875, 4.5625, 4.4375, 4.875, 4.625, 4.3125, 4.5, 4.375, 4.625, 4.75, 4.4375, 3.75 };

fn scale(x: *[max_frame]f32, energy: *const Bands, log: u2, start: usize, end: usize, silent: bool) void {
    if (silent) return @memset(x, 0);
    @memset(x[0 .. @as(usize, tables.bands[start]) << log], 0);
    for (start..end) |i| {
        const g = @exp2(@min(32, energy[i] + means[i]));
        for (x[@as(usize, tables.bands[i]) << log .. @as(usize, tables.bands[i + 1]) << log]) |*v| v.* *= g;
    }
    @memset(x[@as(usize, tables.bands[end]) << log ..], 0);
}

pub const window = blk: {
    @setEvalBranchQuota(10000);
    var w: [overlap]f32 = undefined;
    for (&w, 0..) |*x, i| {
        const s = @sin(0.5 * std.math.pi * (@as(f64, i) + 0.5) / overlap);
        x.* = @floatCast(@sin(0.5 * std.math.pi * s * s));
    }
    break :blk w;
};

fn synthesize(d: *Celt, channel: usize, spectrum: *const [max_frame]f32, size: usize, transient: bool) void {
    const blocks = if (transient) size / overlap else 1;
    const n = size / blocks;
    for (0..blocks) |b| {
        const out = d.signal[channel][history - size + b * n ..][0 .. n + overlap / 2];
        inverseMdct(spectrum[b..], blocks, n, out[overlap / 2 ..]);
        for (0..overlap / 2) |i| {
            const mirror = overlap - 1 - i;
            const x = out[mirror];
            const y = out[i];
            out[i] = window[mirror] * y - window[i] * x;
            out[mirror] = window[i] * y + window[mirror] * x;
        }
    }
}

/// cos(2 * pi * (i + 1/8) / 1920), of which shorter transforms use every second value and so on.
const Twiddles = struct {
    fn Table(comptime n: usize) type {
        return struct {
            const values = blk: {
                @setEvalBranchQuota(20000);
                var t: [n]f32 = undefined;
                for (&t, 0..) |*x, i| x.* = @floatCast(@cos(std.math.pi * (@as(f64, i) + 0.125) / n));
                break :blk t;
            };
        };
    }

    fn get(n: usize) []const f32 {
        return switch (n) {
            inline 120, 240, 480, 960 => |c| &Table(c).values,
            else => unreachable,
        };
    }
};

const Complex = std.math.Complex(f32);

/// `n` values, `stride` apart, become `n` samples.
fn inverseMdct(in: []const f32, stride: usize, n: usize, out: []f32) void {
    const t = Twiddles.get(n);
    const quarter = n / 2;
    var z: [max_frame / 2]Complex = undefined;
    for (z[0..quarter], 0..) |*v, i| {
        const a = in[2 * i * stride];
        const b = in[(n - 1 - 2 * i) * stride];
        v.* = .{ .re = a * t[i] - b * t[quarter + i], .im = b * t[i] + a * t[quarter + i] };
    }
    fourier(z[0..quarter]);
    for (z[0..quarter], 0..) |v, i| {
        out[2 * i] = v.im * t[i] + v.re * t[quarter + i];
        out[n - 1 - 2 * i] = v.im * t[quarter + i] - v.re * t[i];
    }
}

/// e^(-2 * pi * i * k / 480)
const roots = blk: {
    @setEvalBranchQuota(20000);
    var t: [480]Complex = undefined;
    for (&t, 0..) |*x, k| {
        const angle = -2 * std.math.pi * @as(f64, k) / 480;
        x.* = .{ .re = @floatCast(@cos(angle)), .im = @floatCast(@sin(angle)) };
    }
    break :blk t;
};

/// The discrete Fourier transform of 60, 120, 240 or 480 values.
fn fourier(z: []Complex) void {
    var other: [480]Complex = undefined;
    var from = z;
    var to: []Complex = other[0..z.len];
    var done: usize = 1;
    while (done < z.len) {
        const left = z.len / done;
        const radix_now: usize = if (left % 4 == 0) 4 else if (left % 2 == 0) 2 else if (left % 3 == 0) 3 else 5;
        switch (radix_now) {
            inline 2, 3, 4, 5 => |radix| {
                pass(radix, from, to, done);
                done *= radix;
            },
            else => unreachable,
        }
        std.mem.swap([]Complex, &from, &to);
    }
    if (from.ptr != z.ptr) @memcpy(z, from);
}

fn pass(comptime radix: usize, from: []const Complex, to: []Complex, done: usize) void {
    const n = from.len;
    const groups = n / radix / done;
    const step = 480 / (done * radix);
    for (0..groups) |g| for (0..done) |k| {
        var in: [radix]Complex = undefined;
        inline for (&in, 0..) |*v, r| {
            const x = from[(g + r * groups) * done + k];
            v.* = if (r == 0) x else x.mul(roots[r * k * step]);
        }
        inline for (0..radix) |i| {
            var sum = in[0];
            inline for (1..radix) |r| sum = sum.add(in[r].mul(roots[comptime i * r % radix * (480 / radix)]));
            to[g * radix * done + i * done + k] = sum;
        }
    };
}

/// Brings out the pitch, changing smoothly from one setting to the next.
fn combFilter(x: *[history + overlap]f32, at: usize, n: usize, old: Postfilter, new: Postfilter) void {
    if (old.gain == 0 and new.gain == 0) return;
    const taps = [3][3]f32{ .{ 0.3066406250, 0.2170410156, 0.1296386719 }, .{ 0.4638671875, 0.2680664062, 0 }, .{ 0.7998046875, 0.1000976562, 0 } };
    const t0 = @max(old.period, min_period);
    const t1 = @max(new.period, min_period);
    const a = &taps[old.tapset];
    const b = &taps[new.tapset];
    const same = old.gain == new.gain and t0 == t1 and old.tapset == new.tapset;
    for (0..n) |i| {
        const f: f32 = if (same or i >= overlap) 1 else window[i] * window[i];
        var v = x[at + i];
        if (f < 1) v += (1 - f) * old.gain * comb(x[at + i - t0 - 2 ..][0..5], a);
        if (new.gain != 0) v += f * new.gain * comb(x[at + i - t1 - 2 ..][0..5], b);
        x[at + i] = v;
    }
}

inline fn comb(x: *const [5]f32, taps: *const [3]f32) f32 {
    return taps[0] * x[2] + taps[1] * (x[1] + x[3]) + taps[2] * (x[0] + x[4]);
}
