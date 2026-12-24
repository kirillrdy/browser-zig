//! Decodes Opus audio to stereo at 48 kHz.
const std = @import("std");
const Celt = @import("Celt.zig");
const RangeDecoder = @import("RangeDecoder.zig");
const Silk = @import("Silk.zig");

const Decoder = @This();

pub const Error = error{InvalidOpus};
pub const rate = 48000;
/// The most samples a packet may have.
pub const max_samples = rate * 120 / 1000;
const max_frame = 2880;

const Mode = enum { silk, hybrid, celt };

silk: Silk = .{},
celt: Celt = .{},
last_mode: ?Mode = null,
/// Whether the last frame ended with a part that eases the change to another mode.
last_eased: bool = false,

const Header = struct {
    mode: Mode,
    /// Of speech, in kHz.
    speech_rate: usize,
    end_band: usize,
    /// Samples in each frame.
    size: usize,
    channels: usize,

    fn init(byte: u8) Header {
        const config = byte >> 3;
        const channels: usize = if (byte & 4 != 0) 2 else 1;
        if (config < 12) return .{
            .mode = .silk,
            .speech_rate = 8 + 4 * @as(usize, config / 4),
            .end_band = if (config < 4) 13 else 17,
            .size = ([4]usize{ 480, 960, 1920, 2880 })[config % 4],
            .channels = channels,
        };
        if (config < 16) return .{
            .mode = .hybrid,
            .speech_rate = 16,
            .end_band = if (config < 14) 19 else 21,
            .size = if (config % 2 == 0) 480 else 960,
            .channels = channels,
        };
        return .{
            .mode = .celt,
            .speech_rate = 0,
            .end_band = ([4]usize{ 13, 17, 19, 21 })[(config - 16) / 4],
            .size = @as(usize, 120) << @intCast(config % 4),
            .channels = channels,
        };
    }
};

const Frames = struct {
    header: Header,
    list: [48][]const u8,
    count: usize,

    fn init(packet: []const u8) Error!Frames {
        if (packet.len == 0) return error.InvalidOpus;
        var f: Frames = .{ .header = .init(packet[0]), .list = undefined, .count = 1 };
        var rest = packet[1..];
        switch (packet[0] & 3) {
            0 => f.list[0] = rest,
            1 => {
                if (rest.len % 2 != 0) return error.InvalidOpus;
                f.count = 2;
                f.list[0] = rest[0 .. rest.len / 2];
                f.list[1] = rest[rest.len / 2 ..];
            },
            2 => {
                f.count = 2;
                const n = try readSize(&rest);
                if (n > rest.len) return error.InvalidOpus;
                f.list[0] = rest[0..n];
                f.list[1] = rest[n..];
            },
            else => {
                if (rest.len == 0) return error.InvalidOpus;
                const flags = rest[0];
                rest = rest[1..];
                f.count = flags & 63;
                if (f.count == 0 or f.count * f.header.size > max_samples) return error.InvalidOpus;
                if (flags & 0x40 != 0) while (true) {
                    if (rest.len == 0) return error.InvalidOpus;
                    const n = rest[0];
                    rest = rest[1..];
                    const padding = @min(n, 254);
                    if (padding > rest.len) return error.InvalidOpus;
                    rest = rest[0 .. rest.len - padding];
                    if (n != 255) break;
                };
                if (flags & 0x80 != 0) {
                    var sizes: [48]usize = undefined;
                    for (sizes[0 .. f.count - 1]) |*n| n.* = try readSize(&rest);
                    for (sizes[0 .. f.count - 1], f.list[0 .. f.count - 1]) |n, *to| {
                        if (n > rest.len) return error.InvalidOpus;
                        to.* = rest[0..n];
                        rest = rest[n..];
                    }
                    f.list[f.count - 1] = rest;
                } else {
                    if (rest.len % f.count != 0) return error.InvalidOpus;
                    const n = rest.len / f.count;
                    for (f.list[0..f.count], 0..) |*to, i| to.* = rest[i * n ..][0..n];
                }
            },
        }
        for (f.list[0..f.count]) |frame| if (frame.len > 1275) return error.InvalidOpus;
        return f;
    }

    fn readSize(rest: *[]const u8) Error!usize {
        const r = rest.*;
        if (r.len == 0) return error.InvalidOpus;
        if (r[0] < 252) {
            rest.* = r[1..];
            return r[0];
        }
        if (r.len < 2) return error.InvalidOpus;
        rest.* = r[2..];
        return @as(usize, r[1]) * 4 + r[0];
    }
};

/// The number of samples in a packet.
pub fn sampleCount(packet: []const u8) Error!usize {
    const f = try Frames.init(packet);
    return f.count * f.header.size;
}

/// Returns the part of `out` that has been filled.
pub fn decode(d: *Decoder, packet: []const u8, out: *[max_samples][2]f32) Error![]const [2]f32 {
    const f = try Frames.init(packet);
    for (f.list[0..f.count], 0..) |frame, i| d.decodeFrame(&f.header, frame, out[i * f.header.size ..][0..f.header.size]);
    return out[0 .. f.count * f.header.size];
}

fn decodeFrame(d: *Decoder, h: *const Header, data: []const u8, out: [][2]f32) void {
    @memset(out, @splat(0));
    // The encoder had nothing to say.
    if (data.len <= 1) return;
    var r: RangeDecoder = .init(data);
    const mode = h.mode;
    if (mode != .celt) {
        if (d.last_mode == .celt) d.silk = .{};
        var speech: [max_frame][2]i16 = undefined;
        d.silk.decode(&r, h.speech_rate, h.channels, speech[0..out.len]);
        for (out, speech[0..out.len]) |*o, s| o.* = .{ @as(f32, @floatFromInt(s[0])) / 32768, @as(f32, @floatFromInt(s[1])) / 32768 };
    }

    // Where the mode changes, a short frame of music covers the gap.
    var eased = false;
    var from_celt = false;
    var easing: [240][2]f32 = undefined;
    var extra: []const u8 = &.{};
    if (mode != .celt and r.tell() + 17 + @as(i32, if (mode == .hybrid) 20 else 0) <= 8 * data.len) {
        eased = if (mode == .hybrid) r.bit(12) else true;
        if (eased) {
            from_celt = r.bit(1);
            const n: usize = if (mode == .hybrid) r.uniform(256) + 2 else data.len - @as(usize, @intCast((r.tell() + 7) >> 3));
            if (n > data.len or (data.len - n) * 8 < r.tell()) eased = false else {
                extra = data[data.len - n ..];
                r.data = data[0 .. data.len - n];
            }
        }
    }
    if (eased and from_celt) d.decodeEasing(h, extra, &easing);
    if (mode != .silk) {
        if (d.last_mode != null and d.last_mode != mode and !d.last_eased) d.celt = .{};
        var music: [960][2]f32 = undefined;
        d.celt.decode(&r, @intCast(std.math.log2_int(usize, out.len / 120)), if (mode == .hybrid) 17 else 0, h.end_band, h.channels, music[0..out.len]);
        for (out, music[0..out.len]) |*o, m| o.* = .{ o[0] + m[0], o[1] + m[1] };
    } else if (d.last_mode == .hybrid and !(eased and from_celt and d.last_eased)) {
        // Lets the high frequencies fade.
        var fade: [120][2]f32 = undefined;
        var silence: RangeDecoder = .init(&.{ 0xFF, 0xFF });
        d.celt.decode(&silence, 0, 0, h.end_band, h.channels, &fade);
        for (out[0..120], fade) |*o, m| o.* = .{ o[0] + m[0], o[1] + m[1] };
    }
    if (eased and !from_celt) {
        d.celt = .{};
        d.decodeEasing(h, extra, &easing);
        crossFade(out[out.len - 120 ..], easing[120..], out[out.len - 120 ..]);
    }
    if (eased and from_celt and (d.last_mode != .silk or d.last_eased)) {
        @memcpy(out[0..120], easing[0..120]);
        crossFade(easing[120..], out[120..240], out[120..240]);
    }
    d.last_mode = mode;
    d.last_eased = eased and !from_celt;
}

fn decodeEasing(d: *Decoder, h: *const Header, data: []const u8, out: *[240][2]f32) void {
    out.* = @splat(@splat(0));
    if (data.len <= 1) return;
    var r: RangeDecoder = .init(data);
    d.celt.decode(&r, 1, 0, h.end_band, h.channels, out);
}

fn crossFade(from: []const [2]f32, to: []const [2]f32, out: [][2]f32) void {
    for (from, to, out, Celt.window) |a, b, *o, w| {
        const f = w * w;
        o.* = .{ (1 - f) * a[0] + f * b[0], (1 - f) * a[1] + f * b[1] };
    }
}
