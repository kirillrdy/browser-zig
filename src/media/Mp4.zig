//! Takes MP4 and fragmented MP4 (ISOBMFF) apart into the packets of its tracks.
//! The data may arrive in pieces of any size.
const std = @import("std");
const Allocator = std.mem.Allocator;
const WebM = @import("WebM.zig");

const Mp4 = @This();

pub const Error = error{ InvalidMp4, UnsupportedMp4, OutOfMemory };

pub const Codec = WebM.Codec;
pub const Track = WebM.Track;
pub const Info = WebM.Info;
pub const Packet = WebM.Packet;
pub const Event = WebM.Event;

const max_meta_box: u64 = 64 << 20;
const max_mdat_box: u64 = 512 << 20;
const max_samples: usize = 1_000_000;

const TrackState = struct {
    id: u32 = 0,
    timescale: u32 = 0,
    is_audio: bool = false,
    codec: Codec = .other,
    /// Presentation time shift from an edit list, in nanoseconds.
    edit_offset: i64 = 0,
    /// Defaults from `mvex.trex`.
    default_duration: u32 = 0,
    default_size: u32 = 0,
    default_flags: u32 = 0,
    /// Running decode time across fragments, in track timescale units.
    decode_time: u64 = 0,
};

const SampleRef = struct {
    track: u64,
    offset: u64,
    size: u32,
    time: i64,
    duration: ?u64,
    is_key: bool,
    order: u32,
};

buffer: std.ArrayList(u8) = .empty,
/// Absolute byte offset of `buffer.items[0]` in the stream.
stream_offset: u64 = 0,
/// How much of `buffer` has been read as top-level boxes.
at: usize = 0,
/// When non-null, `buffer` must not discard bytes before this absolute offset (e.g. `mdat` before `moov`).
keep_from: ?u64 = null,
/// Absolute end offset of the `mdat` currently being read, if any.
mdat_end: ?u64 = null,
/// Absolute start offset of the payload of the current `mdat`, if any.
mdat_data_start: u64 = 0,
/// True when no more bytes will be pushed (allows top-level `size == 0` boxes to extend to EOF).
complete: bool = false,

has_info: bool = false,
/// True when pending samples are ordered by monotonic byte offset.
samples_monotonic: bool = true,
tracks: [Info.max_tracks]TrackState = undefined,
track_count: usize = 0,
pending: std.ArrayList(SampleRef) = .empty,
pending_index: usize = 0,

pub fn deinit(m: *Mp4, gpa: Allocator) void {
    m.buffer.deinit(gpa);
    m.pending.deinit(gpa);
}

/// Returns whether `data` starts with a recognizable ISOBMFF top-level box.
pub fn sniff(data: []const u8) bool {
    if (data.len < 8) return false;
    const size = std.mem.readInt(u32, data[0..4], .big);
    if (size != 0 and size != 1 and size < 8) return false;
    const kind = data[4..8];
    for ([_][4]u8{ "ftyp".*, "moov".*, "moof".*, "styp".*, "free".*, "skip".*, "wide".*, "mdat".*, "pdin".*, "sidx".*, "meta".* }) |tag| {
        if (std.mem.eql(u8, kind, &tag)) return true;
    }
    return false;
}

/// Forgets an incomplete box or fragment, but keeps track descriptions from `moov`.
pub fn abort(m: *Mp4) void {
    m.buffer.clearRetainingCapacity();
    m.stream_offset = 0;
    m.at = 0;
    m.keep_from = null;
    m.mdat_end = null;
    m.mdat_data_start = 0;
    m.pending.clearRetainingCapacity();
    m.pending_index = 0;
    m.samples_monotonic = true;
}

/// Adds data, which makes packets returned before invalid.
pub fn push(m: *Mp4, gpa: Allocator, data: []const u8) Allocator.Error!void {
    const discard = m.discardable();
    if (discard > 0) {
        m.buffer.replaceRangeAssumeCapacity(0, discard, &.{});
        m.stream_offset += discard;
        m.at -= discard;
    }
    try m.buffer.appendSlice(gpa, data);
}

fn discardable(m: *const Mp4) usize {
    var limit: u64 = m.stream_offset + m.at;
    if (m.keep_from) |k| limit = @min(limit, k);
    if (m.pending_index < m.pending.items.len) {
        if (m.samples_monotonic) {
            limit = @min(limit, m.pending.items[m.pending_index].offset);
        } else {
            var earliest = limit;
            for (m.pending.items[m.pending_index..]) |s| earliest = @min(earliest, s.offset);
            limit = earliest;
        }
    }
    if (limit <= m.stream_offset) return 0;
    return @intCast(@min(limit - m.stream_offset, m.at));
}

const BoxHeader = struct {
    kind: [4]u8,
    header: usize,
    /// Total box size including header, or null if `size == 0` (extends to EOF).
    size: ?u64,

    fn read(data: []const u8) Error!?BoxHeader {
        if (data.len < 8) return null;
        const size32 = std.mem.readInt(u32, data[0..4], .big);
        const kind: [4]u8 = data[4..8].*;
        var header: usize = 8;
        var size: ?u64 = size32;
        if (size32 == 1) {
            if (data.len < 16) return null;
            size = std.mem.readInt(u64, data[8..16], .big);
            header = 16;
        } else if (size32 == 0) {
            size = null;
        }
        if (std.mem.eql(u8, &kind, "uuid")) {
            if (data.len < header + 16) return null;
            header += 16;
        }
        if (size) |s| if (s < header) return error.InvalidMp4;
        return .{ .kind = kind, .header = header, .size = size };
    }

    fn is(h: BoxHeader, tag: *const [4]u8) bool {
        return std.mem.eql(u8, &h.kind, tag);
    }
};

fn isPrintableFourCC(kind: [4]u8) bool {
    for (kind) |c| if (c < 0x20 or c > 0x7E) return false;
    return true;
}

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn remaining(r: *const Reader) usize {
        return r.data.len - r.pos;
    }

    fn slice(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.remaining()) return error.InvalidMp4;
        const out = r.data[r.pos..][0..n];
        r.pos += n;
        return out;
    }

    fn skip(r: *Reader, n: usize) Error!void {
        if (n > r.remaining()) return error.InvalidMp4;
        r.pos += n;
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        const n = @sizeOf(T);
        const bytes = try r.slice(n);
        return std.mem.readInt(T, bytes[0..n], .big);
    }

    fn int24(r: *Reader) Error!u32 {
        const bytes = try r.slice(3);
        return @as(u32, bytes[0]) << 16 | @as(u32, bytes[1]) << 8 | bytes[2];
    }

    fn fullBox(r: *Reader) Error!struct { version: u8, flags: u32 } {
        const v = try r.int(u8);
        const f = try r.int24();
        return .{ .version = v, .flags = f };
    }
};

const Children = struct {
    rest: []const u8,

    fn next(c: *Children) Error!?struct { kind: [4]u8, data: []const u8 } {
        if (c.rest.len == 0) return null;
        const h = try BoxHeader.read(c.rest) orelse return error.InvalidMp4;
        const size: usize = if (h.size) |s| std.math.cast(usize, s) orelse return error.InvalidMp4 else c.rest.len;
        if (size < h.header or size > c.rest.len) return error.InvalidMp4;
        const data = c.rest[h.header..size];
        c.rest = c.rest[size..];
        return .{ .kind = h.kind, .data = data };
    }
};

fn eqlTag(a: [4]u8, tag: *const [4]u8) bool {
    return std.mem.eql(u8, &a, tag);
}

fn toNs(ticks: i128, timescale: u32) Error!i64 {
    if (timescale == 0) return error.InvalidMp4;
    const ns = @divFloor(ticks * std.time.ns_per_s, timescale);
    return std.math.cast(i64, ns) orelse error.InvalidMp4;
}

fn toDurationNs(ticks: u64, timescale: u32) Error!u64 {
    if (timescale == 0) return error.InvalidMp4;
    const ns = @as(u128, ticks) * std.time.ns_per_s / timescale;
    return std.math.cast(u64, ns) orelse error.InvalidMp4;
}

/// The next event of the data so far. Packets are valid until more data is added.
pub fn next(m: *Mp4, gpa: Allocator) Error!?Event {
    while (true) {
        // 1. Emit any pending samples whose bytes are already buffered (either inside the current
        // `mdat` or from an earlier `mdat` retained before `moov`).
        if (m.has_info and (m.mdat_end != null or m.keep_from != null) and m.pending_index < m.pending.items.len) {
            if (try m.nextPendingSample()) |packet| return .{ .packet = packet };
            // If we are inside an `mdat` and waiting for more bytes of the next sample, stop here.
            if (m.mdat_end) |end| {
                const s = m.pending.items[m.pending_index];
                if (s.offset < end) return null;
            }
        }

        // 2. If we are currently inside an `mdat` and have no more samples belonging to it, skip to its end.
        if (m.mdat_end) |end| {
            const avail_end = m.stream_offset + m.buffer.items.len;
            if (avail_end < end) {
                if (m.keep_from == null) m.at = m.buffer.items.len;
                return null;
            }
            m.at = @intCast(end - m.stream_offset);
            m.mdat_end = null;
            if (m.pending_index >= m.pending.items.len) {
                m.pending.clearRetainingCapacity();
                m.pending_index = 0;
                m.samples_monotonic = true;
            }
            continue;
        }

        // 3. Parse the next top-level box.
        const box_pos = m.at;
        const h = try BoxHeader.read(m.buffer.items[box_pos..]) orelse return null;
        if (!isPrintableFourCC(h.kind)) return error.InvalidMp4;
        const box_abs = m.stream_offset + box_pos;
        const box_size: u64 = h.size orelse if (m.complete) m.buffer.items.len - box_pos else return null;
        if (box_size < h.header) return error.InvalidMp4;

        if (h.is("mdat")) {
            if (box_size > max_mdat_box) return error.InvalidMp4;
            const mdat_end = std.math.add(u64, box_abs, box_size) catch return error.InvalidMp4;
            if (!m.has_info) {
                // Non-fast-start MP4: `mdat` arrived before `moov`. Keep its bytes until `moov` arrives.
                if (m.keep_from == null) m.keep_from = box_abs;
                if (m.stream_offset + m.buffer.items.len < mdat_end) return null;
                m.at = @intCast(mdat_end - m.stream_offset);
                continue;
            }
            m.mdat_data_start = box_abs + h.header;
            m.mdat_end = mdat_end;
            m.at = box_pos + h.header;
            continue;
        }

        if (!m.has_info and !isKnownTopLevel(h.kind)) return error.InvalidMp4;
        if (box_size > max_meta_box) return error.InvalidMp4;
        const data_start = box_pos + h.header;
        const payload_size: usize = @intCast(box_size - h.header);
        if (m.buffer.items.len - data_start < payload_size) return null;
        const data = m.buffer.items[data_start..][0..payload_size];
        m.at = data_start + payload_size;

        if (h.is("moov")) {
            const info = try m.parseMoov(gpa, data);
            m.has_info = true;
            return .{ .info = info };
        } else if (h.is("moof")) {
            if (!m.has_info) return error.InvalidMp4;
            // Clear any already-consumed pending samples before queuing the new fragment.
            if (m.pending_index < m.pending.items.len) return error.InvalidMp4;
            m.pending.clearRetainingCapacity();
            m.pending_index = 0;
            m.samples_monotonic = true;
            try m.parseMoof(gpa, data, box_abs);
        } else if (h.is("ftyp")) {
            if (payload_size < 8) return error.InvalidMp4;
        }
        // Other top-level boxes (`styp`, `sidx`, `emsg`, `free`, `skip`, `wide`, `pdin`, `meta`, `udta`, `prft`, `mfra`, `uuid`) are skipped.
    }
}

fn isKnownTopLevel(kind: [4]u8) bool {
    for ([_][4]u8{ "ftyp".*, "moov".*, "moof".*, "styp".*, "free".*, "skip".*, "wide".*, "mdat".*, "pdin".*, "sidx".*, "emsg".*, "meta".*, "udta".*, "prft".*, "mfra".*, "uuid".* }) |tag| {
        if (std.mem.eql(u8, &kind, &tag)) return true;
    }
    return false;
}

fn nextPendingSample(m: *Mp4) Error!?Packet {
    const s = m.pending.items[m.pending_index];
    const sample_end = std.math.add(u64, s.offset, s.size) catch return error.InvalidMp4;
    if (s.offset < m.stream_offset) return error.InvalidMp4;
    const avail_end = m.stream_offset + m.buffer.items.len;
    if (m.mdat_end) |end| {
        if (s.offset >= end) return null;
        if (s.offset < m.mdat_data_start or sample_end > end) return error.InvalidMp4;
    }
    if (sample_end > avail_end) return null;
    const rel: usize = @intCast(s.offset - m.stream_offset);
    const data = m.buffer.items[rel..][0..s.size];
    m.pending_index += 1;
    if (m.mdat_end != null and m.samples_monotonic and m.keep_from == null) {
        m.at = @max(m.at, rel + s.size);
    }
    if (m.pending_index >= m.pending.items.len) {
        m.keep_from = null;
    }
    return .{
        .track = s.track,
        .time = s.time,
        .duration = s.duration,
        .is_key = s.is_key,
        .data = data,
    };
}

const Trex = struct {
    track_id: u32,
    default_duration: u32,
    default_size: u32,
    default_flags: u32,
};

fn parseMoov(m: *Mp4, gpa: Allocator, data: []const u8) Error!Info {
    var movie_timescale: u32 = 0;
    var movie_duration: ?u64 = null;
    var mehd_duration: ?u64 = null;
    var trex_list: [Info.max_tracks * 2]Trex = undefined;
    var trex_count: usize = 0;

    // Pass 1: read `mvhd` and `mvex` first so track parsing has movie timescale and `trex` defaults.
    var first: Children = .{ .rest = data };
    while (try first.next()) |c| {
        if (eqlTag(c.kind, "mvhd")) {
            var r: Reader = .{ .data = c.data };
            const fb = try r.fullBox();
            if (fb.version == 0) {
                try r.skip(8);
                movie_timescale = try r.int(u32);
                const d = try r.int(u32);
                if (d != 0 and d != std.math.maxInt(u32)) movie_duration = d;
            } else if (fb.version == 1) {
                try r.skip(16);
                movie_timescale = try r.int(u32);
                const d = try r.int(u64);
                if (d != 0 and d != std.math.maxInt(u64)) movie_duration = d;
            } else return error.InvalidMp4;
        } else if (eqlTag(c.kind, "mvex")) {
            var mvex: Children = .{ .rest = c.data };
            while (try mvex.next()) |mc| {
                if (eqlTag(mc.kind, "mehd")) {
                    var r: Reader = .{ .data = mc.data };
                    const fb = try r.fullBox();
                    const d: u64 = switch (fb.version) {
                        0 => try r.int(u32),
                        1 => try r.int(u64),
                        else => return error.InvalidMp4,
                    };
                    if (d != 0) mehd_duration = d;
                } else if (eqlTag(mc.kind, "trex") and trex_count < trex_list.len) {
                    var r: Reader = .{ .data = mc.data };
                    _ = try r.fullBox();
                    const id = try r.int(u32);
                    _ = try r.int(u32); // default_sample_description_index
                    trex_list[trex_count] = .{
                        .track_id = id,
                        .default_duration = try r.int(u32),
                        .default_size = try r.int(u32),
                        .default_flags = try r.int(u32),
                    };
                    trex_count += 1;
                }
            }
        }
    }

    var info: Info = .{};
    if (movie_timescale > 0) {
        if (mehd_duration orelse movie_duration) |d| {
            const ns = try toDurationNs(d, movie_timescale);
            if (ns < 1e18) info.duration = ns;
        }
    }

    m.track_count = 0;
    m.pending.clearRetainingCapacity();
    m.pending_index = 0;
    m.samples_monotonic = true;

    var max_track_duration: u64 = 0;
    var has_stbl_samples = false;

    // Pass 2: parse each `trak`.
    var second: Children = .{ .rest = data };
    while (try second.next()) |c| {
        if (!eqlTag(c.kind, "trak")) continue;
        const parsed = try m.parseTrak(gpa, c.data, movie_timescale, trex_list[0..trex_count]) orelse continue;
        if (info.count == Info.max_tracks) return error.UnsupportedMp4;
        info.tracks[info.count] = parsed.track;
        info.count += 1;
        m.tracks[m.track_count] = parsed.state;
        m.track_count += 1;
        if (parsed.duration_ns > max_track_duration) max_track_duration = parsed.duration_ns;
        if (parsed.had_samples) has_stbl_samples = true;
    }

    if (info.duration == null and has_stbl_samples and max_track_duration > 0) {
        info.duration = max_track_duration;
    }

    if (m.pending.items.len > 1) {
        // Check whether offsets are monotonic within each track; if so, sort all tracks' samples by offset
        // so video and audio stream out in file order while preserving per-track presentation order.
        if (m.samples_monotonic) {
            std.mem.sort(SampleRef, m.pending.items, {}, sampleOffsetLess);
        }
    }

    return info;
}

fn sampleOffsetLess(_: void, a: SampleRef, b: SampleRef) bool {
    if (a.offset != b.offset) return a.offset < b.offset;
    return a.order < b.order;
}

const ParsedTrack = struct {
    track: Track,
    state: TrackState,
    duration_ns: u64,
    had_samples: bool,
};

fn parseTrak(m: *Mp4, gpa: Allocator, data: []const u8, movie_timescale: u32, trex_list: []const Trex) Error!?ParsedTrack {
    var track_id: u32 = 0;
    var tkhd_width: u32 = 0;
    var tkhd_height: u32 = 0;
    var elst_data: ?[]const u8 = null;
    var mdia_data: ?[]const u8 = null;

    var children: Children = .{ .rest = data };
    while (try children.next()) |c| {
        if (eqlTag(c.kind, "tkhd")) {
            var r: Reader = .{ .data = c.data };
            const fb = try r.fullBox();
            if (fb.version == 0) {
                try r.skip(8);
                track_id = try r.int(u32);
            } else if (fb.version == 1) {
                try r.skip(16);
                track_id = try r.int(u32);
            } else return error.InvalidMp4;
            if (c.data.len >= 8) {
                tkhd_width = std.mem.readInt(u32, c.data[c.data.len - 8 ..][0..4], .big) >> 16;
                tkhd_height = std.mem.readInt(u32, c.data[c.data.len - 4 ..][0..4], .big) >> 16;
            }
        } else if (eqlTag(c.kind, "edts")) {
            var edts: Children = .{ .rest = c.data };
            while (try edts.next()) |ec| if (eqlTag(ec.kind, "elst")) {
                elst_data = ec.data;
            };
        } else if (eqlTag(c.kind, "mdia")) {
            mdia_data = c.data;
        }
    }

    const mdia = mdia_data orelse return null;
    var timescale: u32 = 0;
    var mdhd_duration: u64 = 0;
    var handler: [4]u8 = .{ 0, 0, 0, 0 };
    var stbl_data: ?[]const u8 = null;

    var mch: Children = .{ .rest = mdia };
    while (try mch.next()) |c| {
        if (eqlTag(c.kind, "mdhd")) {
            var r: Reader = .{ .data = c.data };
            const fb = try r.fullBox();
            if (fb.version == 0) {
                try r.skip(8);
                timescale = try r.int(u32);
                const d = try r.int(u32);
                if (d != std.math.maxInt(u32)) mdhd_duration = d;
            } else if (fb.version == 1) {
                try r.skip(16);
                timescale = try r.int(u32);
                const d = try r.int(u64);
                if (d != std.math.maxInt(u64)) mdhd_duration = d;
            } else return error.InvalidMp4;
        } else if (eqlTag(c.kind, "hdlr")) {
            var r: Reader = .{ .data = c.data };
            _ = try r.fullBox();
            try r.skip(4); // pre_defined
            handler = (try r.slice(4))[0..4].*;
        } else if (eqlTag(c.kind, "minf")) {
            var minf: Children = .{ .rest = c.data };
            while (try minf.next()) |mc| if (eqlTag(mc.kind, "stbl")) {
                stbl_data = mc.data;
            };
        }
    }

    const is_video = eqlTag(handler, "vide");
    const is_audio = eqlTag(handler, "soun");
    // Ignore non-audio/video tracks (subtitles, metadata, timecode, hint, etc.).
    if (!is_video and !is_audio) return null;
    if (timescale == 0) return error.InvalidMp4;

    const stbl = stbl_data orelse return error.InvalidMp4;

    var track: Track = .{
        .number = track_id,
        .is_audio = is_audio,
    };

    var stts_data: ?[]const u8 = null;
    var ctts_data: ?[]const u8 = null;
    var stsc_data: ?[]const u8 = null;
    var stsz_data: ?[]const u8 = null;
    var stz2_data: ?[]const u8 = null;
    var stco_data: ?[]const u8 = null;
    var co64_data: ?[]const u8 = null;
    var stss_data: ?[]const u8 = null;

    var sch: Children = .{ .rest = stbl };
    while (try sch.next()) |c| {
        if (eqlTag(c.kind, "stsd")) {
            try parseStsd(c.data, &track, is_audio);
        } else if (eqlTag(c.kind, "stts")) {
            stts_data = c.data;
        } else if (eqlTag(c.kind, "ctts")) {
            ctts_data = c.data;
        } else if (eqlTag(c.kind, "stsc")) {
            stsc_data = c.data;
        } else if (eqlTag(c.kind, "stsz")) {
            stsz_data = c.data;
        } else if (eqlTag(c.kind, "stz2")) {
            stz2_data = c.data;
        } else if (eqlTag(c.kind, "stco")) {
            stco_data = c.data;
        } else if (eqlTag(c.kind, "co64")) {
            co64_data = c.data;
        } else if (eqlTag(c.kind, "stss")) {
            stss_data = c.data;
        }
    }

    if (!is_audio and (track.width == 0 or track.height == 0)) {
        track.width = tkhd_width;
        track.height = tkhd_height;
    }

    var state: TrackState = .{
        .id = track_id,
        .timescale = timescale,
        .is_audio = is_audio,
        .codec = track.codec,
    };
    for (trex_list) |tx| if (tx.track_id == track_id) {
        state.default_duration = tx.default_duration;
        state.default_size = tx.default_size;
        state.default_flags = tx.default_flags;
        break;
    };

    if (elst_data) |ed| {
        const edit = try parseElst(ed, movie_timescale, timescale);
        state.edit_offset = edit.empty_delay_ns;
        if (is_audio) {
            // For Opus, `dOps.PreSkip` already sets `track.delay`; only fall back to `elst.media_time` if unset.
            if (track.delay == 0 and edit.media_time_ns > 0) {
                track.delay = @intCast(edit.media_time_ns);
            }
        } else if (edit.media_time_ns > 0) {
            state.edit_offset -= edit.media_time_ns;
        }
    }

    const had_samples = if (track.codec != .other)
        try m.buildStblSamples(gpa, &state, stts_data, ctts_data, stsc_data, stsz_data, stz2_data, stco_data, co64_data, stss_data)
    else
        false;

    const duration_ns = if (mdhd_duration > 0) try toDurationNs(mdhd_duration, timescale) else 0;

    return .{
        .track = track,
        .state = state,
        .duration_ns = duration_ns,
        .had_samples = had_samples,
    };
}

fn parseStsd(data: []const u8, track: *Track, is_audio: bool) Error!void {
    var r: Reader = .{ .data = data };
    _ = try r.fullBox();
    const count = try r.int(u32);
    if (count == 0) return;

    var entries: Children = .{ .rest = r.data[r.pos..] };
    const entry = try entries.next() orelse return error.InvalidMp4;
    if (!is_audio and eqlTag(entry.kind, "vp09")) {
        // VisualSampleEntry: 6 reserved + 2 data_ref_index + 16 pre_defined/reserved + 2 width + 2 height + 50 rest = 78 bytes.
        if (entry.data.len < 78) return error.InvalidMp4;
        track.width = std.mem.readInt(u16, entry.data[24..26], .big);
        track.height = std.mem.readInt(u16, entry.data[26..28], .big);
        track.codec = .vp9;
        var sub: Children = .{ .rest = entry.data[78..] };
        while (try sub.next()) |box| {
            if (eqlTag(box.kind, "vpcC")) {
                if (!try isSupportedVpcc(box.data)) {
                    track.codec = .other;
                    return;
                }
            }
        }
    } else if (is_audio and eqlTag(entry.kind, "Opus")) {
        // AudioSampleEntry: 6 reserved + 2 data_ref_index + 8 reserved + 2 channels + 2 samplesize + 4 pre_def/res + 4 samplerate = 28 bytes.
        if (entry.data.len < 28) return error.InvalidMp4;
        const version = std.mem.readInt(u16, entry.data[8..10], .big);
        const header_len: usize = switch (version) {
            0 => 28,
            1 => 44,
            2 => 64,
            else => return error.InvalidMp4,
        };
        if (entry.data.len < header_len) return error.InvalidMp4;
        const ch = std.mem.readInt(u16, entry.data[16..18], .big);
        track.channels = std.math.cast(u8, @max(1, ch)) orelse 2;
        track.codec = .opus;
        var sub: Children = .{ .rest = entry.data[header_len..] };
        while (try sub.next()) |box| {
            if (eqlTag(box.kind, "dOps")) {
                // OpusSpecificBox (NOT a FullBox): Version(1) OutputChannelCount(1) PreSkip(2) InputSampleRate(4) OutputGain(2) ChannelMappingFamily(1).
                if (box.data.len < 11) return error.InvalidMp4;
                if (box.data[0] != 0) {
                    track.codec = .other;
                    return;
                }
                const channels = box.data[1];
                const pre_skip = std.mem.readInt(u16, box.data[2..4], .big);
                const mapping_family = box.data[10];
                if (channels == 0 or channels > 2 or mapping_family != 0) {
                    track.codec = .other;
                    return;
                }
                track.channels = channels;
                track.delay = @as(u64, pre_skip) * std.time.ns_per_s / 48000;
            }
        }
    } else {
        track.codec = .other;
    }
}

fn isSupportedVpcc(data: []const u8) Error!bool {
    var r: Reader = .{ .data = data };
    const fb = try r.fullBox();
    if (fb.version == 1) {
        if (r.remaining() < 8) return error.InvalidMp4;
        const profile = try r.int(u8);
        _ = try r.int(u8); // level
        const byte2 = try r.int(u8);
        const bit_depth = byte2 >> 4;
        const chroma = (byte2 >> 1) & 7;
        // VP9 profile 0: 8-bit 4:2:0 (chroma 0 = vertical, 1 = colocated).
        return profile == 0 and bit_depth == 8 and chroma <= 1;
    } else if (fb.version == 0) {
        if (r.remaining() < 6) return error.InvalidMp4;
        const profile = try r.int(u8);
        _ = try r.int(u8); // level
        const byte2 = try r.int(u8);
        const bit_depth = byte2 >> 4;
        const chroma = byte2 & 0xF;
        return profile == 0 and bit_depth == 8 and chroma <= 1;
    }
    return false;
}

const Edit = struct { empty_delay_ns: i64 = 0, media_time_ns: i64 = 0 };

fn parseElst(data: []const u8, movie_timescale: u32, track_timescale: u32) Error!Edit {
    var r: Reader = .{ .data = data };
    const fb = try r.fullBox();
    const count = try r.int(u32);
    var edit: Edit = .{};
    for (0..@min(count, 16)) |_| {
        const seg_dur: u64, const media_time: i64 = if (fb.version == 0) blk: {
            const d = try r.int(u32);
            const t = try r.int(i32);
            break :blk .{ d, t };
        } else if (fb.version == 1) blk: {
            const d = try r.int(u64);
            const t = try r.int(i64);
            break :blk .{ d, t };
        } else return error.InvalidMp4;
        try r.skip(4); // media_rate_integer + media_rate_fraction
        if (media_time == -1) {
            if (movie_timescale > 0) {
                edit.empty_delay_ns +|= try toNs(seg_dur, movie_timescale);
            }
        } else {
            if (media_time > 0) {
                edit.media_time_ns = try toNs(media_time, track_timescale);
            }
            break;
        }
    }
    return edit;
}

const SttsCursor = struct {
    r: Reader,
    entries_left: u32,
    run_left: u32 = 0,
    delta: u32 = 0,

    fn init(data: ?[]const u8) Error!SttsCursor {
        const d = data orelse return .{ .r = .{ .data = &.{} }, .entries_left = 0 };
        var r: Reader = .{ .data = d };
        _ = try r.fullBox();
        const count = try r.int(u32);
        if (r.remaining() / 8 < count) return error.InvalidMp4;
        return .{ .r = r, .entries_left = count };
    }

    fn next(c: *SttsCursor) Error!u32 {
        while (c.run_left == 0) {
            if (c.entries_left == 0) return 0;
            c.entries_left -= 1;
            c.run_left = try c.r.int(u32);
            c.delta = try c.r.int(u32);
        }
        c.run_left -= 1;
        return c.delta;
    }
};

const CttsCursor = struct {
    r: Reader,
    version: u8 = 0,
    entries_left: u32 = 0,
    run_left: u32 = 0,
    offset: i64 = 0,

    fn init(data: ?[]const u8) Error!CttsCursor {
        const d = data orelse return .{ .r = .{ .data = &.{} } };
        var r: Reader = .{ .data = d };
        const fb = try r.fullBox();
        if (fb.version > 1) return error.InvalidMp4;
        const count = try r.int(u32);
        if (r.remaining() / 8 < count) return error.InvalidMp4;
        return .{ .r = r, .version = fb.version, .entries_left = count };
    }

    fn next(c: *CttsCursor) Error!i64 {
        while (c.run_left == 0) {
            if (c.entries_left == 0) return 0;
            c.entries_left -= 1;
            c.run_left = try c.r.int(u32);
            c.offset = if (c.version == 0) try c.r.int(u32) else try c.r.int(i32);
        }
        c.run_left -= 1;
        return c.offset;
    }
};

const StssCursor = struct {
    r: Reader,
    has_table: bool = false,
    left: u32 = 0,
    next_sync: u32 = 0,

    fn init(data: ?[]const u8) Error!StssCursor {
        const d = data orelse return .{ .r = .{ .data = &.{} } };
        var r: Reader = .{ .data = d };
        _ = try r.fullBox();
        const count = try r.int(u32);
        if (r.remaining() / 4 < count) return error.InvalidMp4;
        var c: StssCursor = .{ .r = r, .has_table = true, .left = count };
        try c.advance();
        return c;
    }

    fn advance(c: *StssCursor) Error!void {
        if (c.left > 0) {
            c.left -= 1;
            c.next_sync = try c.r.int(u32);
        } else {
            c.next_sync = 0;
        }
    }

    /// `sample_num` is 1-based.
    fn isSync(c: *StssCursor, sample_num: u32) Error!bool {
        if (!c.has_table) return true;
        while (c.next_sync != 0 and c.next_sync < sample_num) try c.advance();
        if (c.next_sync == sample_num) {
            try c.advance();
            return true;
        }
        return false;
    }
};

const SizeReader = struct {
    kind: enum { stsz, stz2 },
    constant: u32 = 0,
    field_size: u8 = 0,
    count: u32 = 0,
    data: []const u8 = &.{},

    fn init(stsz_data: ?[]const u8, stz2_data: ?[]const u8) Error!SizeReader {
        if (stsz_data) |d| {
            var r: Reader = .{ .data = d };
            _ = try r.fullBox();
            const sample_size = try r.int(u32);
            const count = try r.int(u32);
            if (count > max_samples) return error.InvalidMp4;
            if (sample_size == 0 and r.remaining() / 4 < count) return error.InvalidMp4;
            return .{ .kind = .stsz, .constant = sample_size, .count = count, .data = r.data[r.pos..] };
        }
        if (stz2_data) |d| {
            var r: Reader = .{ .data = d };
            _ = try r.fullBox();
            try r.skip(3);
            const field_size = try r.int(u8);
            if (field_size != 4 and field_size != 8 and field_size != 16) return error.InvalidMp4;
            const count = try r.int(u32);
            if (count > max_samples) return error.InvalidMp4;
            const needed: usize = switch (field_size) {
                4 => (@as(usize, count) + 1) / 2,
                8 => count,
                16 => @as(usize, count) * 2,
                else => unreachable,
            };
            if (r.remaining() < needed) return error.InvalidMp4;
            return .{ .kind = .stz2, .field_size = field_size, .count = count, .data = r.data[r.pos..] };
        }
        return .{ .kind = .stsz };
    }

    fn at(s: *const SizeReader, i: usize) u32 {
        if (s.kind == .stsz) {
            if (s.constant != 0) return s.constant;
            return std.mem.readInt(u32, s.data[i * 4 ..][0..4], .big);
        }
        return switch (s.field_size) {
            4 => if (i % 2 == 0) s.data[i / 2] >> 4 else s.data[i / 2] & 0xF,
            8 => s.data[i],
            16 => std.mem.readInt(u16, s.data[i * 2 ..][0..2], .big),
            else => unreachable,
        };
    }
};

fn buildStblSamples(
    m: *Mp4,
    gpa: Allocator,
    state: *const TrackState,
    stts_data: ?[]const u8,
    ctts_data: ?[]const u8,
    stsc_data: ?[]const u8,
    stsz_data: ?[]const u8,
    stz2_data: ?[]const u8,
    stco_data: ?[]const u8,
    co64_data: ?[]const u8,
    stss_data: ?[]const u8,
) Error!bool {
    const sizes = try SizeReader.init(stsz_data, stz2_data);
    if (sizes.count == 0) return false;

    const stsc_bytes = stsc_data orelse return error.InvalidMp4;
    var stsc_r: Reader = .{ .data = stsc_bytes };
    _ = try stsc_r.fullBox();
    const stsc_count = try stsc_r.int(u32);
    if (stsc_count == 0 or stsc_r.remaining() / 12 < stsc_count) return error.InvalidMp4;

    const is_co64 = co64_data != null;
    const co_bytes = co64_data orelse stco_data orelse return error.InvalidMp4;
    var co_r: Reader = .{ .data = co_bytes };
    _ = try co_r.fullBox();
    const chunk_count = try co_r.int(u32);
    const entry_bytes: usize = if (is_co64) 8 else 4;
    if (chunk_count == 0 or co_r.remaining() / entry_bytes < chunk_count) return error.InvalidMp4;

    var stts = try SttsCursor.init(stts_data);
    var ctts = try CttsCursor.init(ctts_data);
    var stss = try StssCursor.init(stss_data);

    try m.pending.ensureUnusedCapacity(gpa, sizes.count);

    var sample_idx: usize = 0;
    var dts: u64 = 0;
    var prev_offset: u64 = 0;

    var stsc_idx: u32 = 0;
    var cur_first = try stsc_r.int(u32);
    var cur_spc = try stsc_r.int(u32);
    _ = try stsc_r.int(u32); // sample_description_index
    var next_first: u32 = if (stsc_count > 1) blk: {
        stsc_idx = 1;
        break :blk try stsc_r.int(u32);
    } else std.math.maxInt(u32);
    var next_spc: u32 = if (stsc_count > 1) blk: {
        const spc = try stsc_r.int(u32);
        _ = try stsc_r.int(u32);
        break :blk spc;
    } else 0;

    for (0..chunk_count) |chunk_zero| {
        if (sample_idx >= sizes.count) break;
        const chunk_num: u32 = @intCast(chunk_zero + 1);
        while (chunk_num >= next_first) {
            cur_first = next_first;
            cur_spc = next_spc;
            if (stsc_idx + 1 < stsc_count) {
                stsc_idx += 1;
                next_first = try stsc_r.int(u32);
                next_spc = try stsc_r.int(u32);
                _ = try stsc_r.int(u32);
            } else {
                next_first = std.math.maxInt(u32);
            }
        }
        var offset: u64 = if (is_co64) try co_r.int(u64) else try co_r.int(u32);
        if (chunk_num < cur_first) continue;
        for (0..cur_spc) |_| {
            if (sample_idx >= sizes.count) break;
            const size = sizes.at(sample_idx);
            const delta = try stts.next();
            const cto = try ctts.next();
            const pts_ticks = @as(i128, dts) + cto;
            const time = (try toNs(pts_ticks, state.timescale)) +| state.edit_offset;
            const duration: ?u64 = if (delta > 0) try toDurationNs(delta, state.timescale) else null;
            const is_key = if (state.is_audio) true else try stss.isSync(@intCast(sample_idx + 1));
            if (sample_idx > 0 and offset < prev_offset) m.samples_monotonic = false;
            prev_offset = offset;
            m.pending.appendAssumeCapacity(.{
                .track = state.id,
                .offset = offset,
                .size = size,
                .time = time,
                .duration = duration,
                .is_key = is_key,
                .order = @intCast(m.pending.items.len),
            });
            offset = std.math.add(u64, offset, size) catch return error.InvalidMp4;
            dts +|= delta;
            sample_idx += 1;
        }
    }
    return sample_idx > 0;
}

fn findTrack(m: *Mp4, id: u32) ?*TrackState {
    for (m.tracks[0..m.track_count]) |*t| if (t.id == id) return t;
    return null;
}

fn parseMoof(m: *Mp4, gpa: Allocator, data: []const u8, moof_abs: u64) Error!void {
    var prev_traf_end: u64 = moof_abs;
    var first_traf = true;

    var children: Children = .{ .rest = data };
    while (try children.next()) |c| {
        if (!eqlTag(c.kind, "traf")) continue;
        try m.parseTraf(gpa, c.data, moof_abs, &prev_traf_end, first_traf);
        first_traf = false;
    }

    if (m.pending.items.len > 1 and m.samples_monotonic) {
        std.mem.sort(SampleRef, m.pending.items, {}, sampleOffsetLess);
    }
}

fn parseTraf(m: *Mp4, gpa: Allocator, data: []const u8, moof_abs: u64, prev_traf_end: *u64, first_traf: bool) Error!void {
    var track: ?*TrackState = null;
    var base_offset: u64 = moof_abs;
    var default_duration: u32 = 0;
    var default_size: u32 = 0;
    var default_flags: u32 = 0;
    var duration_is_empty = false;
    var has_tfhd = false;
    var tfdt_time: ?u64 = null;

    // Pass 1: parse `tfhd` and `tfdt` (in any order).
    var first: Children = .{ .rest = data };
    while (try first.next()) |c| {
        if (eqlTag(c.kind, "tfhd")) {
            var r: Reader = .{ .data = c.data };
            const fb = try r.fullBox();
            const track_id = try r.int(u32);
            track = m.findTrack(track_id);
            if (track) |t| {
                default_duration = t.default_duration;
                default_size = t.default_size;
                default_flags = t.default_flags;
            }
            const flags = fb.flags;
            if (flags & 0x000001 != 0) {
                base_offset = try r.int(u64);
            } else if (flags & 0x020000 != 0 or first_traf) {
                base_offset = moof_abs;
            } else {
                base_offset = prev_traf_end.*;
            }
            if (flags & 0x000002 != 0) _ = try r.int(u32); // sample_description_index
            if (flags & 0x000008 != 0) default_duration = try r.int(u32);
            if (flags & 0x000010 != 0) default_size = try r.int(u32);
            if (flags & 0x000020 != 0) default_flags = try r.int(u32);
            duration_is_empty = flags & 0x010000 != 0;
            has_tfhd = true;
        } else if (eqlTag(c.kind, "tfdt")) {
            var r: Reader = .{ .data = c.data };
            const fb = try r.fullBox();
            tfdt_time = switch (fb.version) {
                0 => try r.int(u32),
                1 => try r.int(u64),
                else => return error.InvalidMp4,
            };
        }
    }

    if (!has_tfhd) return error.InvalidMp4;
    const t = track orelse return;
    if (tfdt_time) |dt| t.decode_time = dt;
    if (t.codec == .other or duration_is_empty) return;

    // Pass 2: parse each `trun`.
    var cursor_offset = base_offset;
    var prev_offset: u64 = 0;
    var any_sample = false;

    var second: Children = .{ .rest = data };
    while (try second.next()) |c| {
        if (!eqlTag(c.kind, "trun")) continue;
        var r: Reader = .{ .data = c.data };
        const fb = try r.fullBox();
        const flags = fb.flags;
        const count = try r.int(u32);
        if (count > max_samples) return error.InvalidMp4;

        if (flags & 0x000001 != 0) {
            const rel = try r.int(i32);
            const sum = @as(i128, base_offset) + rel;
            if (sum < 0) return error.InvalidMp4;
            cursor_offset = std.math.cast(u64, sum) orelse return error.InvalidMp4;
        }
        const first_sample_flags: ?u32 = if (flags & 0x000004 != 0) try r.int(u32) else null;

        const has_dur = flags & 0x000100 != 0;
        const has_size = flags & 0x000200 != 0;
        const has_flags = flags & 0x000400 != 0;
        const has_cto = flags & 0x000800 != 0;

        const per_sample: usize =
            (@as(usize, @intFromBool(has_dur)) +
                @intFromBool(has_size) +
                @intFromBool(has_flags) +
                @intFromBool(has_cto)) * 4;
        if (per_sample > 0 and r.remaining() / per_sample < count) return error.InvalidMp4;

        try m.pending.ensureUnusedCapacity(gpa, count);
        for (0..count) |i| {
            const dur: u32 = if (has_dur) try r.int(u32) else default_duration;
            const size: u32 = if (has_size) try r.int(u32) else default_size;
            const sflags: u32 = if (has_flags)
                try r.int(u32)
            else if (i == 0)
                first_sample_flags orelse default_flags
            else
                default_flags;
            const cto: i64 = if (has_cto)
                (if (fb.version == 0) try r.int(u32) else try r.int(i32))
            else
                0;

            const pts_ticks = @as(i128, t.decode_time) + cto;
            const time = (try toNs(pts_ticks, t.timescale)) +| t.edit_offset;
            const duration: ?u64 = if (dur > 0) try toDurationNs(dur, t.timescale) else null;
            const is_key = if (t.is_audio) true else isKeySampleFlags(sflags);

            if (any_sample and cursor_offset < prev_offset) m.samples_monotonic = false;
            prev_offset = cursor_offset;
            any_sample = true;

            m.pending.appendAssumeCapacity(.{
                .track = t.id,
                .offset = cursor_offset,
                .size = size,
                .time = time,
                .duration = duration,
                .is_key = is_key,
                .order = @intCast(m.pending.items.len),
            });

            cursor_offset = std.math.add(u64, cursor_offset, size) catch return error.InvalidMp4;
            t.decode_time +|= dur;
        }
    }
    prev_traf_end.* = cursor_offset;
}

/// ISO/IEC 14496-12 section 8.8.3.1 sample_flags:
/// bit 16 = sample_is_non_sync_sample (1 => non-key),
/// bits 25..24 = sample_depends_on (1 => depends on others / non-key).
fn isKeySampleFlags(flags: u32) bool {
    if (flags & 0x00010000 != 0) return false;
    return ((flags >> 24) & 3) != 1;
}

// ---- Unit tests (including remuxing real VP9+Opus packets from `test.webm`) ----

const testing = std.testing;

const Writer = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: Allocator,

    fn deinit(w: *Writer) void {
        w.buf.deinit(w.gpa);
    }

    fn u8v(w: *Writer, v: u8) !void {
        try w.buf.append(w.gpa, v);
    }

    fn u16v(w: *Writer, v: u16) !void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .big);
        try w.buf.appendSlice(w.gpa, &b);
    }

    fn u32v(w: *Writer, v: u32) !void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .big);
        try w.buf.appendSlice(w.gpa, &b);
    }

    fn i32v(w: *Writer, v: i32) !void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(i32, &b, v, .big);
        try w.buf.appendSlice(w.gpa, &b);
    }

    fn u64v(w: *Writer, v: u64) !void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .big);
        try w.buf.appendSlice(w.gpa, &b);
    }

    fn zeros(w: *Writer, n: usize) !void {
        try w.buf.appendNTimes(w.gpa, 0, n);
    }

    fn box(w: *Writer, kind: *const [4]u8, payload: []const u8) !void {
        try w.u32v(@intCast(payload.len + 8));
        try w.buf.appendSlice(w.gpa, kind);
        try w.buf.appendSlice(w.gpa, payload);
    }

    fn fullBox(w: *Writer, kind: *const [4]u8, version: u8, flags: u32, payload: []const u8) !void {
        try w.u32v(@intCast(payload.len + 12));
        try w.buf.appendSlice(w.gpa, kind);
        try w.u8v(version);
        try w.u8v(@intCast((flags >> 16) & 0xFF));
        try w.u8v(@intCast((flags >> 8) & 0xFF));
        try w.u8v(@intCast(flags & 0xFF));
        try w.buf.appendSlice(w.gpa, payload);
    }
};

fn buildVp09Entry(gpa: Allocator, width: u16, height: u16, profile: u8, bit_depth: u8) ![]u8 {
    var vpcc: Writer = .{ .gpa = gpa };
    defer vpcc.deinit();
    try vpcc.u8v(profile);
    try vpcc.u8v(10); // level
    try vpcc.u8v((bit_depth << 4) | 0); // 4:2:0 vertical, limited range
    try vpcc.u8v(1); // bt709
    try vpcc.u8v(1);
    try vpcc.u8v(1);
    try vpcc.u16v(0);

    var entry: Writer = .{ .gpa = gpa };
    errdefer entry.deinit();
    try entry.zeros(6);
    try entry.u16v(1); // data_reference_index
    try entry.zeros(16);
    try entry.u16v(width);
    try entry.u16v(height);
    try entry.u32v(0x00480000);
    try entry.u32v(0x00480000);
    try entry.u32v(0);
    try entry.u16v(1);
    try entry.zeros(32);
    try entry.u16v(0x0018);
    try entry.u16v(0xFFFF);
    try entry.fullBox("vpcC", 1, 0, vpcc.buf.items);

    var out: Writer = .{ .gpa = gpa };
    errdefer out.deinit();
    try out.box("vp09", entry.buf.items);
    entry.deinit();
    return out.buf.toOwnedSlice(gpa);
}

fn buildOpusEntry(gpa: Allocator, channels: u8, pre_skip: u16) ![]u8 {
    var dops: Writer = .{ .gpa = gpa };
    defer dops.deinit();
    try dops.u8v(0); // Version
    try dops.u8v(channels);
    try dops.u16v(pre_skip);
    try dops.u32v(48000);
    try dops.u16v(0); // OutputGain
    try dops.u8v(0); // ChannelMappingFamily

    var entry: Writer = .{ .gpa = gpa };
    errdefer entry.deinit();
    try entry.zeros(6);
    try entry.u16v(1);
    try entry.zeros(8);
    try entry.u16v(channels);
    try entry.u16v(16);
    try entry.u32v(0);
    try entry.u32v(48000 << 16);
    try entry.box("dOps", dops.buf.items);

    var out: Writer = .{ .gpa = gpa };
    errdefer out.deinit();
    try out.box("Opus", entry.buf.items);
    entry.deinit();
    return out.buf.toOwnedSlice(gpa);
}

const RawSample = struct { track: u64, time_ns: i64, duration_ns: u64, is_key: bool, data: []u8 };

const Extracted = struct {
    info: Info,
    samples: []RawSample,
    gpa: Allocator,

    fn deinit(e: *Extracted) void {
        for (e.samples) |s| e.gpa.free(s.data);
        e.gpa.free(e.samples);
    }
};

fn extractTestWebm(gpa: Allocator) !Extracted {
    const file = @embedFile("test.webm");
    var w: WebM = .{};
    defer w.deinit(gpa);
    try w.push(gpa, file);
    var info: Info = .{};
    var list: std.ArrayList(RawSample) = .empty;
    errdefer {
        for (list.items) |s| gpa.free(s.data);
        list.deinit(gpa);
    }
    while (try w.next()) |ev| switch (ev) {
        .info => |i| info = i,
        .packet => |p| try list.append(gpa, .{
            .track = p.track,
            .time_ns = p.time,
            .duration_ns = p.duration orelse 0,
            .is_key = p.is_key,
            .data = try gpa.dupe(u8, p.data),
        }),
    };
    // Fill missing durations from next packet on the same track.
    for (list.items, 0..) |*s, i| {
        if (s.duration_ns > 0) continue;
        for (list.items[i + 1 ..]) |n| if (n.track == s.track) {
            s.duration_ns = @intCast(@max(1, n.time_ns - s.time_ns));
            break;
        };
        if (s.duration_ns == 0) s.duration_ns = 33 * std.time.ns_per_ms;
    }
    return .{ .info = info, .samples = try list.toOwnedSlice(gpa), .gpa = gpa };
}

/// Builds a valid standard (non-fragmented) MP4 from the tracks and samples of `test.webm`.
/// When `mdat_first` is true, places `mdat` before `moov` (non-fast-start).
pub fn buildTestMp4(gpa: Allocator, mdat_first: bool) ![]u8 {
    var ex = try extractTestWebm(gpa);
    defer ex.deinit();

    var ftyp: Writer = .{ .gpa = gpa };
    defer ftyp.deinit();
    try ftyp.buf.appendSlice(gpa, "isom");
    try ftyp.u32v(512);
    try ftyp.buf.appendSlice(gpa, "isomiso2mp41");

    var ftyp_box: Writer = .{ .gpa = gpa };
    defer ftyp_box.deinit();
    try ftyp_box.box("ftyp", ftyp.buf.items);

    // Collect payload bytes per track and compute relative offsets inside `mdat`.
    var mdat_payload: std.ArrayList(u8) = .empty;
    defer mdat_payload.deinit(gpa);
    const rel_offsets = try gpa.alloc(u64, ex.samples.len);
    defer gpa.free(rel_offsets);
    for (ex.samples, 0..) |s, i| {
        rel_offsets[i] = mdat_payload.items.len;
        try mdat_payload.appendSlice(gpa, s.data);
    }

    var mdat_box: Writer = .{ .gpa = gpa };
    defer mdat_box.deinit();
    try mdat_box.box("mdat", mdat_payload.items);

    const buildMoov = struct {
        fn build(a: Allocator, info: Info, samples: []const RawSample, offsets: []const u64, mdat_data_base: u64) ![]u8 {
            var moov_body: Writer = .{ .gpa = a };
            errdefer moov_body.deinit();

            var mvhd: Writer = .{ .gpa = a };
            defer mvhd.deinit();
            try mvhd.u32v(0);
            try mvhd.u32v(0);
            try mvhd.u32v(1000); // timescale = 1000 Hz
            try mvhd.u32v(@intCast((info.duration orelse 0) / std.time.ns_per_ms));
            try mvhd.u32v(0x00010000);
            try mvhd.u16v(0x0100);
            try mvhd.zeros(10 + 36 + 24);
            try mvhd.u32v(@intCast(info.count + 1));
            try moov_body.fullBox("mvhd", 0, 0, mvhd.buf.items);

            for (info.all(), 0..) |t, ti| {
                const track_id: u32 = @intCast(ti + 1);
                const timescale: u32 = if (t.is_audio) 48000 else 1000;

                var trak_body: Writer = .{ .gpa = a };
                defer trak_body.deinit();

                var tkhd: Writer = .{ .gpa = a };
                defer tkhd.deinit();
                try tkhd.u32v(0);
                try tkhd.u32v(0);
                try tkhd.u32v(track_id);
                try tkhd.u32v(0);
                try tkhd.u32v(@intCast((info.duration orelse 0) / std.time.ns_per_ms));
                try tkhd.zeros(8 + 2 + 2 + 2 + 2 + 36);
                try tkhd.u32v(t.width << 16);
                try tkhd.u32v(t.height << 16);
                try trak_body.fullBox("tkhd", 0, 3, tkhd.buf.items);

                var mdia_body: Writer = .{ .gpa = a };
                defer mdia_body.deinit();

                var mdhd: Writer = .{ .gpa = a };
                defer mdhd.deinit();
                try mdhd.u32v(0);
                try mdhd.u32v(0);
                try mdhd.u32v(timescale);
                try mdhd.u32v(@intCast(@as(u128, info.duration orelse 0) * timescale / std.time.ns_per_s));
                try mdhd.u16v(0x55C4);
                try mdhd.u16v(0);
                try mdia_body.fullBox("mdhd", 0, 0, mdhd.buf.items);

                var hdlr: Writer = .{ .gpa = a };
                defer hdlr.deinit();
                try hdlr.u32v(0);
                try hdlr.buf.appendSlice(a, if (t.is_audio) "soun" else "vide");
                try hdlr.zeros(12);
                try hdlr.u8v(0);
                try mdia_body.fullBox("hdlr", 0, 0, hdlr.buf.items);

                var stbl_body: Writer = .{ .gpa = a };
                defer stbl_body.deinit();

                const sample_entry = if (t.is_audio)
                    try buildOpusEntry(a, t.channels, @intCast(t.delay * 48000 / std.time.ns_per_s))
                else
                    try buildVp09Entry(a, @intCast(t.width), @intCast(t.height), 0, 8);
                defer a.free(sample_entry);

                var stsd: Writer = .{ .gpa = a };
                defer stsd.deinit();
                try stsd.u32v(1);
                try stsd.buf.appendSlice(a, sample_entry);
                try stbl_body.fullBox("stsd", 0, 0, stsd.buf.items);

                // Build per-sample tables for this track (one sample per chunk for simplicity).
                var stts: Writer = .{ .gpa = a };
                defer stts.deinit();
                var stsz: Writer = .{ .gpa = a };
                defer stsz.deinit();
                var co64: Writer = .{ .gpa = a };
                defer co64.deinit();
                var stss: Writer = .{ .gpa = a };
                defer stss.deinit();

                var n: u32 = 0;
                var sync_n: u32 = 0;
                for (samples) |s| if (s.track == t.number) {
                    n += 1;
                    if (s.is_key) sync_n += 1;
                };

                try stts.u32v(n);
                try stsz.u32v(0);
                try stsz.u32v(n);
                try co64.u32v(n);
                try stss.u32v(sync_n);

                var stsc: Writer = .{ .gpa = a };
                defer stsc.deinit();
                try stsc.u32v(1);
                try stsc.u32v(1);
                try stsc.u32v(1);
                try stsc.u32v(1);

                var idx: u32 = 0;
                for (samples, offsets) |s, rel| {
                    if (s.track != t.number) continue;
                    idx += 1;
                    const delta: u32 = @intCast(@max(1, @as(u128, s.duration_ns) * timescale / std.time.ns_per_s));
                    try stts.u32v(1);
                    try stts.u32v(delta);
                    try stsz.u32v(@intCast(s.data.len));
                    try co64.u64v(mdat_data_base + rel);
                    if (s.is_key) try stss.u32v(idx);
                }

                try stbl_body.fullBox("stts", 0, 0, stts.buf.items);
                try stbl_body.fullBox("stsc", 0, 0, stsc.buf.items);
                try stbl_body.fullBox("stsz", 0, 0, stsz.buf.items);
                try stbl_body.fullBox("co64", 0, 0, co64.buf.items);
                if (!t.is_audio) try stbl_body.fullBox("stss", 0, 0, stss.buf.items);

                var minf_body: Writer = .{ .gpa = a };
                defer minf_body.deinit();
                try minf_body.box("stbl", stbl_body.buf.items);
                try mdia_body.box("minf", minf_body.buf.items);
                try trak_body.box("mdia", mdia_body.buf.items);
                try moov_body.box("trak", trak_body.buf.items);
            }

            var moov_box: Writer = .{ .gpa = a };
            errdefer moov_box.deinit();
            try moov_box.box("moov", moov_body.buf.items);
            moov_body.deinit();
            return moov_box.buf.toOwnedSlice(a);
        }
    }.build;

    var out: Writer = .{ .gpa = gpa };
    errdefer out.deinit();
    try out.buf.appendSlice(gpa, ftyp_box.buf.items);

    if (mdat_first) {
        const mdat_data_base = out.buf.items.len + 8;
        try out.buf.appendSlice(gpa, mdat_box.buf.items);
        const moov = try buildMoov(gpa, ex.info, ex.samples, rel_offsets, mdat_data_base);
        defer gpa.free(moov);
        try out.buf.appendSlice(gpa, moov);
    } else {
        // Measure moov size first with dummy offsets (co64 has fixed width 8 bytes per entry).
        const probe = try buildMoov(gpa, ex.info, ex.samples, rel_offsets, 0);
        const moov_len = probe.len;
        gpa.free(probe);
        const mdat_data_base = out.buf.items.len + moov_len + 8;
        const moov = try buildMoov(gpa, ex.info, ex.samples, rel_offsets, mdat_data_base);
        defer gpa.free(moov);
        try out.buf.appendSlice(gpa, moov);
        try out.buf.appendSlice(gpa, mdat_box.buf.items);
    }

    return out.buf.toOwnedSlice(gpa);
}

/// Builds a fragmented MP4 (init segment + multiple `moof`+`mdat` fragments) from `test.webm`.
pub fn buildTestFmp4(gpa: Allocator) ![]u8 {
    var ex = try extractTestWebm(gpa);
    defer ex.deinit();

    var out: Writer = .{ .gpa = gpa };
    errdefer out.deinit();

    // ftyp
    var ftyp: Writer = .{ .gpa = gpa };
    defer ftyp.deinit();
    try ftyp.buf.appendSlice(gpa, "iso5");
    try ftyp.u32v(512);
    try ftyp.buf.appendSlice(gpa, "iso5iso6mp41");
    try out.box("ftyp", ftyp.buf.items);

    // moov (empty stbl + mvex/trex)
    var moov_body: Writer = .{ .gpa = gpa };
    defer moov_body.deinit();

    var mvhd: Writer = .{ .gpa = gpa };
    defer mvhd.deinit();
    try mvhd.u32v(0);
    try mvhd.u32v(0);
    try mvhd.u32v(1000);
    try mvhd.u32v(0); // duration 0 in mvhd; mehd provides duration
    try mvhd.u32v(0x00010000);
    try mvhd.u16v(0x0100);
    try mvhd.zeros(10 + 36 + 24);
    try mvhd.u32v(@intCast(ex.info.count + 1));
    try moov_body.fullBox("mvhd", 0, 0, mvhd.buf.items);

    var mvex_body: Writer = .{ .gpa = gpa };
    defer mvex_body.deinit();
    var mehd: Writer = .{ .gpa = gpa };
    defer mehd.deinit();
    try mehd.u32v(@intCast((ex.info.duration orelse 0) / std.time.ns_per_ms));
    try mvex_body.fullBox("mehd", 0, 0, mehd.buf.items);

    for (ex.info.all(), 0..) |t, ti| {
        const track_id: u32 = @intCast(ti + 1);
        const timescale: u32 = if (t.is_audio) 48000 else 1000;

        var trak_body: Writer = .{ .gpa = gpa };
        defer trak_body.deinit();
        var tkhd: Writer = .{ .gpa = gpa };
        defer tkhd.deinit();
        try tkhd.u32v(0);
        try tkhd.u32v(0);
        try tkhd.u32v(track_id);
        try tkhd.u32v(0);
        try tkhd.u32v(0);
        try tkhd.zeros(8 + 2 + 2 + 2 + 2 + 36);
        try tkhd.u32v(t.width << 16);
        try tkhd.u32v(t.height << 16);
        try trak_body.fullBox("tkhd", 0, 3, tkhd.buf.items);

        var mdia_body: Writer = .{ .gpa = gpa };
        defer mdia_body.deinit();
        var mdhd: Writer = .{ .gpa = gpa };
        defer mdhd.deinit();
        try mdhd.u32v(0);
        try mdhd.u32v(0);
        try mdhd.u32v(timescale);
        try mdhd.u32v(0);
        try mdhd.u16v(0x55C4);
        try mdhd.u16v(0);
        try mdia_body.fullBox("mdhd", 0, 0, mdhd.buf.items);

        var hdlr: Writer = .{ .gpa = gpa };
        defer hdlr.deinit();
        try hdlr.u32v(0);
        try hdlr.buf.appendSlice(gpa, if (t.is_audio) "soun" else "vide");
        try hdlr.zeros(12);
        try hdlr.u8v(0);
        try mdia_body.fullBox("hdlr", 0, 0, hdlr.buf.items);

        var stbl_body: Writer = .{ .gpa = gpa };
        defer stbl_body.deinit();
        const sample_entry = if (t.is_audio)
            try buildOpusEntry(gpa, t.channels, @intCast(t.delay * 48000 / std.time.ns_per_s))
        else
            try buildVp09Entry(gpa, @intCast(t.width), @intCast(t.height), 0, 8);
        defer gpa.free(sample_entry);
        var stsd: Writer = .{ .gpa = gpa };
        defer stsd.deinit();
        try stsd.u32v(1);
        try stsd.buf.appendSlice(gpa, sample_entry);
        try stbl_body.fullBox("stsd", 0, 0, stsd.buf.items);

        var minf_body: Writer = .{ .gpa = gpa };
        defer minf_body.deinit();
        try minf_body.box("stbl", stbl_body.buf.items);
        try mdia_body.box("minf", minf_body.buf.items);
        try trak_body.box("mdia", mdia_body.buf.items);
        try moov_body.box("trak", trak_body.buf.items);

        var trex: Writer = .{ .gpa = gpa };
        defer trex.deinit();
        try trex.u32v(track_id);
        try trex.u32v(1);
        try trex.u32v(0);
        try trex.u32v(0);
        try trex.u32v(if (t.is_audio) 0x02000000 else 0x01010000); // video defaults to non-sync
        try mvex_body.fullBox("trex", 0, 0, trex.buf.items);
    }
    try moov_body.box("mvex", mvex_body.buf.items);
    try out.box("moov", moov_body.buf.items);

    // Emit two fragments (split halfway) with both tracks in each `moof` + `mdat`.
    const split = ex.samples.len / 2;
    const chunks = [_][]const RawSample{ ex.samples[0..split], ex.samples[split..] };
    for (chunks, 1..) |frag, seq| {
        // Optional `styp` before each fragment.
        try out.box("styp", "msdh\x00\x00\x00\x00msdhmsix");

        var mdat_payload: std.ArrayList(u8) = .empty;
        defer mdat_payload.deinit(gpa);
        var track_offsets: [Info.max_tracks]usize = @splat(0);
        for (ex.info.all(), 0..) |t, ti| {
            track_offsets[ti] = mdat_payload.items.len;
            for (frag) |s| if (s.track == t.number) try mdat_payload.appendSlice(gpa, s.data);
        }

        const buildMoof = struct {
            fn build(a: Allocator, info: Info, samples: []const RawSample, seq_num: u32, rel_offs: []const usize, mdat_rel: usize) ![]u8 {
                var moof_body: Writer = .{ .gpa = a };
                errdefer moof_body.deinit();
                var mfhd: Writer = .{ .gpa = a };
                defer mfhd.deinit();
                try mfhd.u32v(seq_num);
                try moof_body.fullBox("mfhd", 0, 0, mfhd.buf.items);

                for (info.all(), 0..) |t, ti| {
                    var count: u32 = 0;
                    var first_time_ns: i64 = 0;
                    for (samples) |s| if (s.track == t.number) {
                        if (count == 0) first_time_ns = s.time_ns;
                        count += 1;
                    };
                    if (count == 0) continue;
                    const track_id: u32 = @intCast(ti + 1);
                    const timescale: u32 = if (t.is_audio) 48000 else 1000;

                    var traf_body: Writer = .{ .gpa = a };
                    defer traf_body.deinit();
                    var tfhd: Writer = .{ .gpa = a };
                    defer tfhd.deinit();
                    try tfhd.u32v(track_id);
                    try traf_body.fullBox("tfhd", 0, 0x020000, tfhd.buf.items); // default-base-is-moof

                    var tfdt: Writer = .{ .gpa = a };
                    defer tfdt.deinit();
                    try tfdt.u64v(@intCast(@divFloor(@as(i128, first_time_ns) * timescale, std.time.ns_per_s)));
                    try traf_body.fullBox("tfdt", 1, 0, tfdt.buf.items);

                    var trun: Writer = .{ .gpa = a };
                    defer trun.deinit();
                    try trun.u32v(count);
                    try trun.i32v(@intCast(mdat_rel + rel_offs[ti]));
                    for (samples) |s| if (s.track == t.number) {
                        const dur: u32 = @intCast(@max(1, @as(u128, s.duration_ns) * timescale / std.time.ns_per_s));
                        try trun.u32v(dur);
                        try trun.u32v(@intCast(s.data.len));
                        try trun.u32v(if (s.is_key) 0x02000000 else 0x01010000);
                    };
                    try traf_body.fullBox("trun", 0, 0x000701, trun.buf.items);
                    try moof_body.box("traf", traf_body.buf.items);
                }

                var moof_box: Writer = .{ .gpa = a };
                errdefer moof_box.deinit();
                try moof_box.box("moof", moof_body.buf.items);
                moof_body.deinit();
                return moof_box.buf.toOwnedSlice(a);
            }
        }.build;

        const probe = try buildMoof(gpa, ex.info, frag, @intCast(seq), &track_offsets, 0);
        const moof_len = probe.len;
        gpa.free(probe);
        const moof = try buildMoof(gpa, ex.info, frag, @intCast(seq), &track_offsets, moof_len + 8);
        defer gpa.free(moof);
        try out.buf.appendSlice(gpa, moof);
        try out.box("mdat", mdat_payload.items);
    }

    return out.buf.toOwnedSlice(gpa);
}

test "demuxes regular MP4 (fast-start and mdat-before-moov)" {
    const gpa = testing.allocator;
    var ex = try extractTestWebm(gpa);
    defer ex.deinit();

    for ([_]bool{ false, true }) |mdat_first| {
        const bytes = try buildTestMp4(gpa, mdat_first);
        defer gpa.free(bytes);
        try testing.expect(Mp4.sniff(bytes));

        var m: Mp4 = .{};
        defer m.deinit(gpa);
        // Feed in small chunks to verify streaming works for both layouts.
        var got_info = false;
        var count: usize = 0;
        var video_keys: usize = 0;
        var pos: usize = 0;
        while (pos < bytes.len) {
            const step = @min(257, bytes.len - pos);
            try m.push(gpa, bytes[pos..][0..step]);
            pos += step;
            while (try m.next(gpa)) |ev| switch (ev) {
                .info => |info| {
                    got_info = true;
                    try testing.expectEqual(ex.info.count, info.count);
                    try testing.expectEqual(@as(u32, 96), info.tracks[0].width);
                    try testing.expectEqual(@as(u32, 64), info.tracks[0].height);
                    try testing.expectEqual(Codec.vp9, info.tracks[0].codec);
                    try testing.expectEqual(Codec.opus, info.tracks[1].codec);
                },
                .packet => |p| {
                    count += 1;
                    if (p.track == 1 and p.is_key) video_keys += 1;
                    try testing.expect(p.data.len > 0);
                },
            };
        }
        try testing.expect(got_info);
        try testing.expectEqual(ex.samples.len, count);
        try testing.expect(video_keys >= 1);
    }
}

test "demuxes fragmented MP4 across arbitrary chunk sizes" {
    const gpa = testing.allocator;
    var ex = try extractTestWebm(gpa);
    defer ex.deinit();

    const bytes = try buildTestFmp4(gpa);
    defer gpa.free(bytes);

    for ([_]usize{ 13, 199, 1000, bytes.len }) |chunk| {
        var m: Mp4 = .{};
        defer m.deinit(gpa);
        var info_count: usize = 0;
        var packet_count: usize = 0;
        var pos: usize = 0;
        while (pos < bytes.len) {
            const step = @min(chunk, bytes.len - pos);
            try m.push(gpa, bytes[pos..][0..step]);
            pos += step;
            while (try m.next(gpa)) |ev| switch (ev) {
                .info => |info| {
                    info_count += 1;
                    try testing.expectEqual(ex.info.count, info.count);
                    try testing.expect(info.duration != null);
                },
                .packet => |p| {
                    packet_count += 1;
                    try testing.expect(p.data.len > 0);
                },
            };
        }
        try testing.expectEqual(@as(usize, 1), info_count);
        try testing.expectEqual(ex.samples.len, packet_count);
    }
}

test "rejects unsupported codecs and non-MP4 data" {
    const gpa = testing.allocator;

    // WebM data must not sniff as MP4 and must fail to demux as MP4.
    const webm = @embedFile("test.webm");
    try testing.expect(!Mp4.sniff(webm));
    var m: Mp4 = .{};
    defer m.deinit(gpa);
    try m.push(gpa, webm);
    try testing.expectError(error.InvalidMp4, m.next(gpa));

    // 10-bit VP9 profile 2 in vpcC must be reported as Codec.other.
    const vp10 = try buildVp09Entry(gpa, 1920, 1080, 2, 10);
    defer gpa.free(vp10);
    var stsd: Writer = .{ .gpa = gpa };
    defer stsd.deinit();
    try stsd.u32v(1);
    try stsd.buf.appendSlice(gpa, vp10);
    var stsd_full: Writer = .{ .gpa = gpa };
    defer stsd_full.deinit();
    try stsd_full.fullBox("stsd", 0, 0, stsd.buf.items);
    var track: Track = .{};
    try parseStsd(stsd_full.buf.items[8..], &track, false);
    try testing.expectEqual(Codec.other, track.codec);

    // Multichannel Opus (6 channels, mapping family 1) must be reported as Codec.other.
    var dops: Writer = .{ .gpa = gpa };
    defer dops.deinit();
    try dops.u8v(0);
    try dops.u8v(6);
    try dops.u16v(312);
    try dops.u32v(48000);
    try dops.u16v(0);
    try dops.u8v(1);
    var opus_entry: Writer = .{ .gpa = gpa };
    defer opus_entry.deinit();
    try opus_entry.zeros(6);
    try opus_entry.u16v(1);
    try opus_entry.zeros(8);
    try opus_entry.u16v(6);
    try opus_entry.u16v(16);
    try opus_entry.u32v(0);
    try opus_entry.u32v(48000 << 16);
    try opus_entry.box("dOps", dops.buf.items);
    var opus_box: Writer = .{ .gpa = gpa };
    defer opus_box.deinit();
    try opus_box.box("Opus", opus_entry.buf.items);
    var audio_stsd: Writer = .{ .gpa = gpa };
    defer audio_stsd.deinit();
    try audio_stsd.u32v(1);
    try audio_stsd.buf.appendSlice(gpa, opus_box.buf.items);
    var audio_stsd_full: Writer = .{ .gpa = gpa };
    defer audio_stsd_full.deinit();
    try audio_stsd_full.fullBox("stsd", 0, 0, audio_stsd.buf.items);
    var audio_track: Track = .{ .is_audio = true };
    try parseStsd(audio_stsd_full.buf.items[8..], &audio_track, true);
    try testing.expectEqual(Codec.other, audio_track.codec);
}

test "handles stco, multi-entry stsc, stz2, ctts, elst, non-av tracks, and size-0 mdat" {
    const gpa = testing.allocator;

    const payloads = [_][]const u8{ "aaa", "bbbb", "cc", "ddddd" };
    var mdat_bytes: std.ArrayList(u8) = .empty;
    defer mdat_bytes.deinit(gpa);
    for (payloads) |p| try mdat_bytes.appendSlice(gpa, p);

    const buildFile = struct {
        fn build(a: Allocator, mdat_data_base: u32, payload: []const u8) ![]u8 {
            var out: Writer = .{ .gpa = a };
            errdefer out.deinit();
            try out.box("ftyp", "isom\x00\x00\x02\x00isommp41");

            var moov: Writer = .{ .gpa = a };
            defer moov.deinit();
            var mvhd: Writer = .{ .gpa = a };
            defer mvhd.deinit();
            try mvhd.u32v(0);
            try mvhd.u32v(0);
            try mvhd.u32v(1000);
            try mvhd.u32v(500);
            try mvhd.u32v(0x00010000);
            try mvhd.u16v(0x0100);
            try mvhd.zeros(10 + 36 + 24);
            try mvhd.u32v(3);
            try moov.fullBox("mvhd", 0, 0, mvhd.buf.items);

            // Track 1: metadata track (should be ignored, not treated as unsupported).
            {
                var trak: Writer = .{ .gpa = a };
                defer trak.deinit();
                var tkhd: Writer = .{ .gpa = a };
                defer tkhd.deinit();
                try tkhd.u32v(0);
                try tkhd.u32v(0);
                try tkhd.u32v(1);
                try tkhd.zeros(4 + 4 + 8 + 8 + 36 + 8);
                try trak.fullBox("tkhd", 0, 3, tkhd.buf.items);
                var mdia: Writer = .{ .gpa = a };
                defer mdia.deinit();
                var hdlr: Writer = .{ .gpa = a };
                defer hdlr.deinit();
                try hdlr.u32v(0);
                try hdlr.buf.appendSlice(a, "meta");
                try hdlr.zeros(13);
                try mdia.fullBox("hdlr", 0, 0, hdlr.buf.items);
                try trak.box("mdia", mdia.buf.items);
                try moov.box("trak", trak.buf.items);
            }

            // Track 2: VP9 video with elst (+50ms delay), ctts v1, multi-entry stsc (chunk1=2, chunk2=1, chunk3=1), stz2 (8-bit), stco, stss.
            {
                var trak: Writer = .{ .gpa = a };
                defer trak.deinit();
                var tkhd: Writer = .{ .gpa = a };
                defer tkhd.deinit();
                try tkhd.u32v(0);
                try tkhd.u32v(0);
                try tkhd.u32v(2);
                try tkhd.u32v(0);
                try tkhd.u32v(400);
                try tkhd.zeros(8 + 8 + 36);
                try tkhd.u32v(320 << 16);
                try tkhd.u32v(240 << 16);
                try trak.fullBox("tkhd", 0, 3, tkhd.buf.items);

                var elst: Writer = .{ .gpa = a };
                defer elst.deinit();
                try elst.u32v(2);
                try elst.u32v(50); // 50ms empty edit delay
                try elst.i32v(-1);
                try elst.u32v(0x00010000);
                try elst.u32v(400);
                try elst.i32v(0);
                try elst.u32v(0x00010000);
                var edts: Writer = .{ .gpa = a };
                defer edts.deinit();
                try edts.fullBox("elst", 0, 0, elst.buf.items);
                try trak.box("edts", edts.buf.items);

                var mdia: Writer = .{ .gpa = a };
                defer mdia.deinit();
                var mdhd: Writer = .{ .gpa = a };
                defer mdhd.deinit();
                try mdhd.u32v(0);
                try mdhd.u32v(0);
                try mdhd.u32v(1000);
                try mdhd.u32v(400);
                try mdhd.u32v(0);
                try mdia.fullBox("mdhd", 0, 0, mdhd.buf.items);

                var hdlr: Writer = .{ .gpa = a };
                defer hdlr.deinit();
                try hdlr.u32v(0);
                try hdlr.buf.appendSlice(a, "vide");
                try hdlr.zeros(13);
                try mdia.fullBox("hdlr", 0, 0, hdlr.buf.items);

                var stbl: Writer = .{ .gpa = a };
                defer stbl.deinit();
                const vp9 = try buildVp09Entry(a, 0, 0, 0, 8); // width/height 0 => fallback to tkhd 320x240
                defer a.free(vp9);
                var stsd: Writer = .{ .gpa = a };
                defer stsd.deinit();
                try stsd.u32v(1);
                try stsd.buf.appendSlice(a, vp9);
                try stbl.fullBox("stsd", 0, 0, stsd.buf.items);

                var stts: Writer = .{ .gpa = a };
                defer stts.deinit();
                try stts.u32v(1);
                try stts.u32v(4);
                try stts.u32v(100);
                try stbl.fullBox("stts", 0, 0, stts.buf.items);

                var ctts: Writer = .{ .gpa = a };
                defer ctts.deinit();
                try ctts.u32v(2);
                try ctts.u32v(2);
                try ctts.i32v(10);
                try ctts.u32v(2);
                try ctts.i32v(-5);
                try stbl.fullBox("ctts", 1, 0, ctts.buf.items);

                var stsc: Writer = .{ .gpa = a };
                defer stsc.deinit();
                try stsc.u32v(2);
                try stsc.u32v(1);
                try stsc.u32v(2);
                try stsc.u32v(1);
                try stsc.u32v(2);
                try stsc.u32v(1);
                try stsc.u32v(1);
                try stbl.fullBox("stsc", 0, 0, stsc.buf.items);

                var stz2: Writer = .{ .gpa = a };
                defer stz2.deinit();
                try stz2.zeros(3);
                try stz2.u8v(8);
                try stz2.u32v(4);
                try stz2.u8v(3);
                try stz2.u8v(4);
                try stz2.u8v(2);
                try stz2.u8v(5);
                try stbl.fullBox("stz2", 0, 0, stz2.buf.items);

                var stco: Writer = .{ .gpa = a };
                defer stco.deinit();
                try stco.u32v(3);
                try stco.u32v(mdat_data_base);
                try stco.u32v(mdat_data_base + 7);
                try stco.u32v(mdat_data_base + 9);
                try stbl.fullBox("stco", 0, 0, stco.buf.items);

                var stss: Writer = .{ .gpa = a };
                defer stss.deinit();
                try stss.u32v(2);
                try stss.u32v(1);
                try stss.u32v(3);
                try stbl.fullBox("stss", 0, 0, stss.buf.items);

                var minf: Writer = .{ .gpa = a };
                defer minf.deinit();
                try minf.box("stbl", stbl.buf.items);
                try mdia.box("minf", minf.buf.items);
                try trak.box("mdia", mdia.buf.items);
                try moov.box("trak", trak.buf.items);
            }

            try out.box("moov", moov.buf.items);
            // size == 0 mdat extending to EOF!
            try out.u32v(0);
            try out.buf.appendSlice(a, "mdat");
            try out.buf.appendSlice(a, payload);
            return out.buf.toOwnedSlice(a);
        }
    }.build;

    const probe = try buildFile(gpa, 0, mdat_bytes.items);
    const mdat_base: u32 = @intCast(probe.len - mdat_bytes.items.len);
    gpa.free(probe);
    const file = try buildFile(gpa, mdat_base, mdat_bytes.items);
    defer gpa.free(file);

    var m: Mp4 = .{ .complete = true };
    defer m.deinit(gpa);
    try m.push(gpa, file);

    const info_ev = (try m.next(gpa)).?;
    try testing.expectEqual(@as(usize, 1), info_ev.info.count);
    try testing.expectEqual(@as(u32, 320), info_ev.info.tracks[0].width);
    try testing.expectEqual(@as(u32, 240), info_ev.info.tracks[0].height);

    const expected_times = [_]i64{ 60 * std.time.ns_per_ms, 160 * std.time.ns_per_ms, 245 * std.time.ns_per_ms, 345 * std.time.ns_per_ms };
    const expected_keys = [_]bool{ true, false, true, false };
    for (payloads, expected_times, expected_keys) |want_data, want_time, want_key| {
        const p = (try m.next(gpa)).?.packet;
        try testing.expectEqualStrings(want_data, p.data);
        try testing.expectEqual(want_time, p.time);
        try testing.expectEqual(want_key, p.is_key);
    }
    try testing.expectEqual(@as(?Event, null), try m.next(gpa));
}

test "handles tfdt before tfhd, trex defaults, first_sample_flags, and abort" {
    const gpa = testing.allocator;

    // Build minimal fMP4 init segment with trex defaults (dur=40, size=3, flags=non-sync).
    var init_w: Writer = .{ .gpa = gpa };
    defer init_w.deinit();
    try init_w.box("ftyp", "iso5\x00\x00\x02\x00iso5mp41");

    var moov: Writer = .{ .gpa = gpa };
    defer moov.deinit();
    var mvhd: Writer = .{ .gpa = gpa };
    defer mvhd.deinit();
    try mvhd.u32v(0);
    try mvhd.u32v(0);
    try mvhd.u32v(1000);
    try mvhd.u32v(0);
    try mvhd.u32v(0x00010000);
    try mvhd.u16v(0x0100);
    try mvhd.zeros(10 + 36 + 24);
    try mvhd.u32v(2);
    try moov.fullBox("mvhd", 0, 0, mvhd.buf.items);

    var trak: Writer = .{ .gpa = gpa };
    defer trak.deinit();
    var tkhd: Writer = .{ .gpa = gpa };
    defer tkhd.deinit();
    try tkhd.u32v(0);
    try tkhd.u32v(0);
    try tkhd.u32v(1);
    try tkhd.zeros(4 + 4 + 8 + 8 + 36 + 8);
    try trak.fullBox("tkhd", 0, 3, tkhd.buf.items);
    var mdia: Writer = .{ .gpa = gpa };
    defer mdia.deinit();
    var mdhd: Writer = .{ .gpa = gpa };
    defer mdhd.deinit();
    try mdhd.u32v(0);
    try mdhd.u32v(0);
    try mdhd.u32v(1000);
    try mdhd.u32v(0);
    try mdhd.u32v(0);
    try mdia.fullBox("mdhd", 0, 0, mdhd.buf.items);
    var hdlr: Writer = .{ .gpa = gpa };
    defer hdlr.deinit();
    try hdlr.u32v(0);
    try hdlr.buf.appendSlice(gpa, "vide");
    try hdlr.zeros(13);
    try mdia.fullBox("hdlr", 0, 0, hdlr.buf.items);
    var stbl: Writer = .{ .gpa = gpa };
    defer stbl.deinit();
    const vp9 = try buildVp09Entry(gpa, 160, 90, 0, 8);
    defer gpa.free(vp9);
    var stsd: Writer = .{ .gpa = gpa };
    defer stsd.deinit();
    try stsd.u32v(1);
    try stsd.buf.appendSlice(gpa, vp9);
    try stbl.fullBox("stsd", 0, 0, stsd.buf.items);
    var minf: Writer = .{ .gpa = gpa };
    defer minf.deinit();
    try minf.box("stbl", stbl.buf.items);
    try mdia.box("minf", minf.buf.items);
    try trak.box("mdia", mdia.buf.items);
    try moov.box("trak", trak.buf.items);

    var trex: Writer = .{ .gpa = gpa };
    defer trex.deinit();
    try trex.u32v(1);
    try trex.u32v(1);
    try trex.u32v(40); // default_sample_duration = 40ms
    try trex.u32v(3); // default_sample_size = 3
    try trex.u32v(0x01010000); // default_sample_flags = non-sync
    var mvex: Writer = .{ .gpa = gpa };
    defer mvex.deinit();
    try mvex.fullBox("trex", 0, 0, trex.buf.items);
    try moov.box("mvex", mvex.buf.items);
    try init_w.box("moov", moov.buf.items);

    // Build fragment where `tfdt` precedes `tfhd`, and `trun` uses `first_sample_flags` + `trex` defaults.
    var frag_w: Writer = .{ .gpa = gpa };
    defer frag_w.deinit();
    var traf: Writer = .{ .gpa = gpa };
    defer traf.deinit();
    var tfdt: Writer = .{ .gpa = gpa };
    defer tfdt.deinit();
    try tfdt.u32v(200);
    try traf.fullBox("tfdt", 0, 0, tfdt.buf.items);
    var tfhd: Writer = .{ .gpa = gpa };
    defer tfhd.deinit();
    try tfhd.u32v(1);
    try traf.fullBox("tfhd", 0, 0x020000, tfhd.buf.items);
    // Measure moof size with placeholder data_offset.
    const buildMoof = struct {
        fn build(a: Allocator, traf_prefix: []const u8, data_offset: i32) ![]u8 {
            var tr: Writer = .{ .gpa = a };
            defer tr.deinit();
            try tr.buf.appendSlice(a, traf_prefix);
            var trun: Writer = .{ .gpa = a };
            defer trun.deinit();
            try trun.u32v(2); // 2 samples using trex default size & duration
            try trun.i32v(data_offset);
            try trun.u32v(0x02000000); // first_sample_flags = sync/key
            try tr.fullBox("trun", 0, 0x000005, trun.buf.items);
            var moof_w: Writer = .{ .gpa = a };
            errdefer moof_w.deinit();
            var body: Writer = .{ .gpa = a };
            defer body.deinit();
            try body.box("traf", tr.buf.items);
            try moof_w.box("moof", body.buf.items);
            return moof_w.buf.toOwnedSlice(a);
        }
    }.build;
    const probe_moof = try buildMoof(gpa, traf.buf.items, 0);
    const moof_len: i32 = @intCast(probe_moof.len);
    gpa.free(probe_moof);
    const moof_bytes = try buildMoof(gpa, traf.buf.items, moof_len + 8);
    defer gpa.free(moof_bytes);
    try frag_w.buf.appendSlice(gpa, moof_bytes);
    try frag_w.box("mdat", "KEYINT");

    var m: Mp4 = .{};
    defer m.deinit(gpa);
    try m.push(gpa, init_w.buf.items);
    const info_ev = (try m.next(gpa)).?;
    try testing.expectEqual(@as(usize, 1), info_ev.info.count);

    // Push half a fragment, abort(), then push the full fragment.
    try m.push(gpa, frag_w.buf.items[0 .. frag_w.buf.items.len / 2]);
    _ = try m.next(gpa);
    m.abort();

    try m.push(gpa, frag_w.buf.items);
    const p0 = (try m.next(gpa)).?.packet;
    try testing.expectEqualStrings("KEY", p0.data);
    try testing.expectEqual(@as(i64, 200 * std.time.ns_per_ms), p0.time);
    try testing.expectEqual(@as(?u64, 40 * std.time.ns_per_ms), p0.duration);
    try testing.expect(p0.is_key);

    const p1 = (try m.next(gpa)).?.packet;
    try testing.expectEqualStrings("INT", p1.data);
    try testing.expectEqual(@as(i64, 240 * std.time.ns_per_ms), p1.time);
    try testing.expect(!p1.is_key);
    try testing.expectEqual(@as(?Event, null), try m.next(gpa));
}
