//! Takes WebM apart into the packets of its tracks. The data may arrive in pieces of any size.
const std = @import("std");
const Allocator = std.mem.Allocator;

const WebM = @This();

pub const Error = error{ InvalidWebM, UnsupportedWebM, OutOfMemory };

pub const Codec = enum { vp9, opus, other };

pub const Track = struct {
    number: u64 = 0,
    codec: Codec = .other,
    is_audio: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    channels: u8 = 1,
    /// Of a frame, in nanoseconds, or 0.
    duration: u64 = 0,
    /// The start of the audio that is not to be heard, in nanoseconds.
    delay: u64 = 0,
};

pub const Info = struct {
    /// In nanoseconds.
    duration: ?u64 = null,
    tracks: [max_tracks]Track = undefined,
    count: usize = 0,

    const max_tracks = 4;

    pub fn all(i: *const Info) []const Track {
        return i.tracks[0..i.count];
    }
};

pub const Packet = struct {
    track: u64,
    /// In nanoseconds.
    time: i64,
    duration: ?u64 = null,
    is_key: bool,
    data: []const u8,
};

pub const Event = union(enum) {
    /// The description of the tracks, which starts a stream.
    info: Info,
    packet: Packet,
};

const max_element = 64 << 20;

buffer: std.ArrayList(u8) = .empty,
/// How much of the buffer has been read.
at: usize = 0,
scale: u64 = 1_000_000,
duration: ?f64 = null,
cluster_time: ?u64 = null,
has_info: bool = false,

pub fn deinit(w: *WebM, gpa: Allocator) void {
    w.buffer.deinit(gpa);
}

/// Forgets an element that has arrived in part, but not the description of the tracks.
pub fn abort(w: *WebM) void {
    w.buffer.clearRetainingCapacity();
    w.at = 0;
    w.cluster_time = null;
}

/// Adds data, which makes packets returned before invalid.
pub fn push(w: *WebM, gpa: Allocator, data: []const u8) Allocator.Error!void {
    w.buffer.replaceRangeAssumeCapacity(0, w.at, &.{});
    w.at = 0;
    try w.buffer.appendSlice(gpa, data);
}

/// Whether the data so far ends in the middle of an element.
pub fn isPartial(w: *const WebM) bool {
    return w.at < w.buffer.items.len;
}

const Id = enum(u32) {
    ebml = 0x1A45DFA3,
    segment = 0x18538067,
    info = 0x1549A966,
    scale = 0x2AD7B1,
    duration = 0x4489,
    tracks = 0x1654AE6B,
    track = 0xAE,
    number = 0xD7,
    codec = 0x86,
    codec_delay = 0x56AA,
    default_duration = 0x23E383,
    video = 0xE0,
    width = 0xB0,
    height = 0xBA,
    audio = 0xE1,
    channels = 0x9F,
    encodings = 0x6D80,
    cluster = 0x1F43B675,
    time = 0xE7,
    simple_block = 0xA3,
    group = 0xA0,
    block = 0xA1,
    block_duration = 0x9B,
    reference = 0xFB,
    _,
};

const Element = struct {
    id: Id,
    header: usize,
    /// Unknown if the element lasts until the next of its kind.
    size: ?u64,

    /// Returns null if `data` ends too early.
    fn read(data: []const u8) Error!?Element {
        if (data.len == 0) return null;
        const id_len = @clz(data[0]) + @as(usize, 1);
        if (id_len > 4) return error.InvalidWebM;
        if (data.len < id_len + 1) return null;
        const id = std.mem.readVarInt(u32, data[0..id_len], .big);
        const first = data[id_len];
        const len = @clz(first) + @as(usize, 1);
        if (len > 8) return error.InvalidWebM;
        if (data.len < id_len + len) return null;
        const mask = (@as(u64, 1) << @intCast(7 * len)) - 1;
        const size = std.mem.readVarInt(u64, data[id_len..][0..len], .big) & mask;
        return .{ .id = @fromBackingInt(id), .header = id_len + len, .size = if (size == mask) null else size };
    }
};

/// Walks the elements inside a complete one.
const Children = struct {
    rest: []const u8,

    fn next(c: *Children) Error!?struct { id: Id, data: []const u8 } {
        if (c.rest.len == 0) return null;
        const e = try Element.read(c.rest) orelse return error.InvalidWebM;
        const size = e.size orelse return error.InvalidWebM;
        if (size > c.rest.len - e.header) return error.InvalidWebM;
        const data = c.rest[e.header..][0..@intCast(size)];
        c.rest = c.rest[e.header + data.len ..];
        return .{ .id = e.id, .data = data };
    }
};

fn unsigned(data: []const u8) Error!u64 {
    if (data.len > 8) return error.InvalidWebM;
    return std.mem.readVarInt(u64, data, .big);
}

fn float(data: []const u8) Error!f64 {
    return switch (data.len) {
        0 => 0,
        4 => @as(f32, @bitCast(std.mem.readInt(u32, data[0..4], .big))),
        8 => @bitCast(std.mem.readInt(u64, data[0..8], .big)),
        else => error.InvalidWebM,
    };
}

/// The next event of the data so far. Packets are valid until more data is added.
pub fn next(w: *WebM) Error!?Event {
    while (try Element.read(w.buffer.items[w.at..])) |e| {
        switch (e.id) {
            // Their children are read as if they were on the same level.
            .segment, .cluster => {
                w.at += e.header;
                if (e.id == .cluster) w.cluster_time = null;
                continue;
            },
            else => {},
        }
        const size = e.size orelse return error.InvalidWebM;
        if (size > max_element) return error.InvalidWebM;
        const data_start = w.at + e.header;
        if (w.buffer.items.len - data_start < size) return null;
        const data = w.buffer.items[data_start..][0..@intCast(size)];
        w.at = data_start + data.len;
        switch (e.id) {
            .ebml => {
                w.scale = 1_000_000;
                w.duration = null;
                w.has_info = false;
                w.cluster_time = null;
            },
            .info => {
                var children: Children = .{ .rest = data };
                while (try children.next()) |c| switch (c.id) {
                    .scale => {
                        w.scale = try unsigned(c.data);
                        if (w.scale == 0 or w.scale > 1_000_000_000) return error.InvalidWebM;
                    },
                    .duration => w.duration = try float(c.data),
                    else => {},
                };
            },
            .tracks => {
                w.has_info = true;
                return .{ .info = try w.readTracks(data) };
            },
            .time => w.cluster_time = try unsigned(data),
            .simple_block => return .{ .packet = try w.readBlock(data, true) },
            .group => {
                var children: Children = .{ .rest = data };
                var packet: ?Packet = null;
                var duration: ?u64 = null;
                var is_key = true;
                while (try children.next()) |c| switch (c.id) {
                    .block => packet = try w.readBlock(c.data, false),
                    .block_duration => duration = std.math.mul(u64, try unsigned(c.data), w.scale) catch return error.InvalidWebM,
                    .reference => is_key = false,
                    else => {},
                };
                if (packet) |*p| {
                    p.duration = duration;
                    p.is_key = is_key;
                    return .{ .packet = p.* };
                }
            },
            else => {},
        }
    }
    return null;
}

fn readBlock(w: *const WebM, data: []const u8, simple: bool) Error!Packet {
    if (!w.has_info or data.len < 4) return error.InvalidWebM;
    const len = @clz(data[0]) + @as(usize, 1);
    if (len > 8 or data.len < len + 3) return error.InvalidWebM;
    const track = std.mem.readVarInt(u64, data[0..len], .big) & (@as(u64, 1) << @intCast(7 * len)) - 1;
    const offset = std.mem.readInt(i16, data[len..][0..2], .big);
    const flags = data[len + 2];
    if (flags & 6 != 0) return error.UnsupportedWebM;
    const start = w.cluster_time orelse return error.InvalidWebM;
    const time = (@as(i128, start) + offset) * w.scale;
    return .{
        .track = track,
        .time = std.math.cast(i64, time) orelse return error.InvalidWebM,
        .is_key = simple and flags & 0x80 != 0,
        .data = data[len + 3 ..],
    };
}

fn readTracks(w: *const WebM, data: []const u8) Error!Info {
    var info: Info = .{};
    if (w.duration) |d| {
        const ns = d * @as(f64, @floatFromInt(w.scale));
        if (ns >= 0 and ns < 1e18) info.duration = @intFromFloat(ns);
    }
    var children: Children = .{ .rest = data };
    while (try children.next()) |c| {
        if (c.id != .track) continue;
        if (info.count == Info.max_tracks) return error.UnsupportedWebM;
        var t: Track = .{};
        var fields: Children = .{ .rest = c.data };
        while (try fields.next()) |f| switch (f.id) {
            .number => t.number = try unsigned(f.data),
            .codec => {
                const name = std.mem.trimEnd(u8, f.data, "\x00");
                t.codec = if (std.mem.eql(u8, name, "V_VP9")) .vp9 else if (std.mem.eql(u8, name, "A_OPUS")) .opus else .other;
            },
            .codec_delay => t.delay = try unsigned(f.data),
            .default_duration => t.duration = try unsigned(f.data),
            .encodings => return error.UnsupportedWebM,
            .video => {
                var parts: Children = .{ .rest = f.data };
                while (try parts.next()) |p| switch (p.id) {
                    .width => t.width = std.math.cast(u32, try unsigned(p.data)) orelse return error.InvalidWebM,
                    .height => t.height = std.math.cast(u32, try unsigned(p.data)) orelse return error.InvalidWebM,
                    else => {},
                };
            },
            .audio => {
                t.is_audio = true;
                var parts: Children = .{ .rest = f.data };
                while (try parts.next()) |p| switch (p.id) {
                    .channels => t.channels = std.math.cast(u8, try unsigned(p.data)) orelse return error.InvalidWebM,
                    else => {},
                };
            },
            else => {},
        };
        info.tracks[info.count] = t;
        info.count += 1;
    }
    return info;
}
