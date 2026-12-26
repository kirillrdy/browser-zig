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

/// The names of the boxes that are read, and of those that may come before `moov`.
const Kind = enum(u32) {
    ftyp = tag("ftyp"),
    styp = tag("styp"),
    free = tag("free"),
    skip = tag("skip"),
    wide = tag("wide"),
    pdin = tag("pdin"),
    sidx = tag("sidx"),
    emsg = tag("emsg"),
    meta = tag("meta"),
    udta = tag("udta"),
    prft = tag("prft"),
    mfra = tag("mfra"),
    uuid = tag("uuid"),
    mdat = tag("mdat"),
    moov = tag("moov"),
    mvhd = tag("mvhd"),
    mvex = tag("mvex"),
    mehd = tag("mehd"),
    trex = tag("trex"),
    trak = tag("trak"),
    tkhd = tag("tkhd"),
    edts = tag("edts"),
    elst = tag("elst"),
    mdia = tag("mdia"),
    mdhd = tag("mdhd"),
    hdlr = tag("hdlr"),
    minf = tag("minf"),
    stbl = tag("stbl"),
    stsd = tag("stsd"),
    vp09 = tag("vp09"),
    vpcC = tag("vpcC"),
    Opus = tag("Opus"),
    dOps = tag("dOps"),
    stts = tag("stts"),
    ctts = tag("ctts"),
    stsc = tag("stsc"),
    stsz = tag("stsz"),
    stz2 = tag("stz2"),
    stco = tag("stco"),
    co64 = tag("co64"),
    stss = tag("stss"),
    moof = tag("moof"),
    traf = tag("traf"),
    tfhd = tag("tfhd"),
    tfdt = tag("tfdt"),
    trun = tag("trun"),
    _,

    fn tag(name: *const [4]u8) u32 {
        return std.mem.readInt(u32, name, .big);
    }

    fn isPrintable(kind: Kind) bool {
        for (std.mem.toBytes(@backingInt(kind))) |c| if (c < 0x20 or c > 0x7E) return false;
        return true;
    }
};

/// What applies to the samples of a fragment that does not say otherwise.
const Defaults = struct { duration: u32 = 0, size: u32 = 0, flags: u32 = 0 };

const Trex = struct { track_id: u32, defaults: Defaults };

const TrackState = struct {
    id: u32,
    timescale: u32,
    is_audio: bool,
    codec: Codec,
    /// Presentation time shift from an edit list, in nanoseconds.
    edit_offset: i64 = 0,
    defaults: Defaults = .{},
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
    return switch (@as(Kind, @fromBackingInt(std.mem.readInt(u32, data[4..8], .big)))) {
        .ftyp, .moov, .moof, .styp, .free, .skip, .wide, .mdat, .pdin, .sidx, .meta => true,
        else => false,
    };
}

/// Forgets an incomplete box or fragment, but keeps track descriptions from `moov`.
pub fn abort(m: *Mp4) void {
    m.buffer.clearRetainingCapacity();
    m.stream_offset = 0;
    m.at = 0;
    m.keep_from = null;
    m.mdat_end = null;
    m.mdat_data_start = 0;
    m.clearPending();
}

fn clearPending(m: *Mp4) void {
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

const Box = struct {
    kind: Kind,
    header: usize,
    /// Total box size including header, or null if `size == 0` (extends to EOF).
    size: ?u64,

    /// Returns null if `data` ends too early.
    fn read(data: []const u8) Error!?Box {
        if (data.len < 8) return null;
        const size32 = std.mem.readInt(u32, data[0..4], .big);
        const kind: Kind = @fromBackingInt(std.mem.readInt(u32, data[4..8], .big));
        var header: usize = 8;
        var size: ?u64 = if (size32 == 0) null else size32;
        if (size32 == 1) {
            if (data.len < 16) return null;
            size = std.mem.readInt(u64, data[8..16], .big);
            header = 16;
        }
        if (kind == .uuid) {
            if (data.len < header + 16) return null;
            header += 16;
        }
        if (size) |s| if (s < header) return error.InvalidMp4;
        return .{ .kind = kind, .header = header, .size = size };
    }
};

/// Walks the boxes inside a complete one.
const Children = struct {
    rest: []const u8,

    fn next(c: *Children) Error!?struct { kind: Kind, data: []const u8 } {
        if (c.rest.len == 0) return null;
        const h = try Box.read(c.rest) orelse return error.InvalidMp4;
        const size = h.size orelse c.rest.len;
        if (size < h.header or size > c.rest.len) return error.InvalidMp4;
        const data = c.rest[h.header..@intCast(size)];
        c.rest = c.rest[h.header + data.len ..];
        return .{ .kind = h.kind, .data = data };
    }
};

/// Reads the fields of a box that starts with a version and flags.
const Reader = struct {
    rest: []const u8,
    version: u8,
    flags: u32,

    fn init(data: []const u8) Error!Reader {
        var r: Reader = .{ .rest = data, .version = 0, .flags = 0 };
        const word = try r.int(u32);
        r.version = @intCast(word >> 24);
        r.flags = word & 0xFFFFFF;
        return r;
    }

    fn slice(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.rest.len) return error.InvalidMp4;
        defer r.rest = r.rest[n..];
        return r.rest[0..n];
    }

    fn skip(r: *Reader, n: usize) Error!void {
        _ = try r.slice(n);
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        const n = @sizeOf(T);
        return std.mem.readInt(T, (try r.slice(n))[0..n], .big);
    }

    /// A number that has 32 bits in version 0 and 64 in version 1.
    fn long(r: *Reader) Error!u64 {
        return switch (r.version) {
            0 => try r.int(u32),
            1 => try r.int(u64),
            else => error.InvalidMp4,
        };
    }

    /// The times of creation and modification, which start several headers.
    fn skipDates(r: *Reader) Error!void {
        _ = try r.long();
        _ = try r.long();
    }
};

/// The start of `mvhd` and `mdhd`.
const Clock = struct {
    timescale: u32 = 0,
    /// Or 0 if it is unknown.
    duration: u64 = 0,

    fn read(data: []const u8) Error!Clock {
        var r: Reader = try .init(data);
        try r.skipDates();
        const timescale = try r.int(u32);
        const duration = try r.long();
        const unknown: u64 = if (r.version == 0) std.math.maxInt(u32) else std.math.maxInt(u64);
        return .{ .timescale = timescale, .duration = if (duration == unknown) 0 else duration };
    }
};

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
            if (m.mdat_end) |end| if (m.pending.items[m.pending_index].offset < end) return null;
        }

        // 2. If we are currently inside an `mdat` and have no more samples belonging to it, skip to its end.
        if (m.mdat_end) |end| {
            if (m.stream_offset + m.buffer.items.len < end) {
                if (m.keep_from == null) m.at = m.buffer.items.len;
                return null;
            }
            m.at = @intCast(end - m.stream_offset);
            m.mdat_end = null;
            if (m.pending_index >= m.pending.items.len) m.clearPending();
            continue;
        }

        // 3. Parse the next top-level box.
        const rest = m.buffer.items[m.at..];
        const h = try Box.read(rest) orelse return null;
        if (!h.kind.isPrintable()) return error.InvalidMp4;
        const start = m.stream_offset + m.at;
        const size = h.size orelse if (m.complete) rest.len else return null;

        if (h.kind == .mdat) {
            if (size > max_mdat_box) return error.InvalidMp4;
            const end = std.math.add(u64, start, size) catch return error.InvalidMp4;
            if (!m.has_info) {
                // Non-fast-start MP4: `mdat` arrived before `moov`. Keep its bytes until `moov` arrives.
                if (m.keep_from == null) m.keep_from = start;
                if (rest.len < size) return null;
                m.at += @intCast(size);
                continue;
            }
            m.mdat_data_start = start + h.header;
            m.mdat_end = end;
            m.at += h.header;
            continue;
        }

        if (!m.has_info) switch (h.kind) {
            .ftyp, .moov, .moof, .styp, .free, .skip, .wide, .pdin, .sidx, .emsg, .meta, .udta, .prft, .mfra, .uuid => {},
            else => return error.InvalidMp4,
        };
        if (size > max_meta_box) return error.InvalidMp4;
        if (rest.len < size) return null;
        const data = rest[h.header..@intCast(size)];
        m.at += @intCast(size);

        switch (h.kind) {
            .ftyp => if (data.len < 8) return error.InvalidMp4,
            .moov => {
                const info = try m.parseMoov(gpa, data);
                m.has_info = true;
                return .{ .info = info };
            },
            .moof => {
                if (!m.has_info or m.pending_index < m.pending.items.len) return error.InvalidMp4;
                m.clearPending();
                try m.parseMoof(gpa, data, start);
            },
            else => {},
        }
    }
}

fn nextPendingSample(m: *Mp4) Error!?Packet {
    const s = m.pending.items[m.pending_index];
    const sample_end = std.math.add(u64, s.offset, s.size) catch return error.InvalidMp4;
    if (s.offset < m.stream_offset) return error.InvalidMp4;
    if (m.mdat_end) |end| {
        if (s.offset >= end) return null;
        if (s.offset < m.mdat_data_start or sample_end > end) return error.InvalidMp4;
    }
    if (sample_end > m.stream_offset + m.buffer.items.len) return null;
    const rel: usize = @intCast(s.offset - m.stream_offset);
    m.pending_index += 1;
    if (m.mdat_end != null and m.samples_monotonic and m.keep_from == null) m.at = @max(m.at, rel + s.size);
    if (m.pending_index >= m.pending.items.len) m.keep_from = null;
    return .{
        .track = s.track,
        .time = s.time,
        .duration = s.duration,
        .is_key = s.is_key,
        .data = m.buffer.items[rel..][0..s.size],
    };
}

fn parseMoov(m: *Mp4, gpa: Allocator, data: []const u8) Error!Info {
    var movie: Clock = .{};
    var fragments_duration: u64 = 0;
    var trex_buffer: [Info.max_tracks * 2]Trex = undefined;
    var trex: std.ArrayList(Trex) = .initBuffer(&trex_buffer);

    // Pass 1: read `mvhd` and `mvex` first so track parsing has movie timescale and `trex` defaults.
    var first: Children = .{ .rest = data };
    while (try first.next()) |c| switch (c.kind) {
        .mvhd => {
            const clock: Clock = try .read(c.data);
            movie = .{ .timescale = clock.timescale, .duration = if (clock.duration != 0) clock.duration else movie.duration };
        },
        .mvex => {
            var mvex: Children = .{ .rest = c.data };
            while (try mvex.next()) |x| switch (x.kind) {
                .mehd => {
                    var r: Reader = try .init(x.data);
                    const d = try r.long();
                    if (d != 0) fragments_duration = d;
                },
                .trex => if (trex.items.len < trex.capacity) {
                    var r: Reader = try .init(x.data);
                    const id = try r.int(u32);
                    try r.skip(4); // default_sample_description_index
                    trex.appendAssumeCapacity(.{ .track_id = id, .defaults = .{
                        .duration = try r.int(u32),
                        .size = try r.int(u32),
                        .flags = try r.int(u32),
                    } });
                },
                else => {},
            };
        },
        else => {},
    };

    var info: Info = .{};
    const duration = if (fragments_duration != 0) fragments_duration else movie.duration;
    if (movie.timescale > 0 and duration > 0) {
        const ns = try toDurationNs(duration, movie.timescale);
        if (ns < 1e18) info.duration = ns;
    }

    m.track_count = 0;
    m.clearPending();
    var longest: u64 = 0;
    var has_samples = false;

    // Pass 2: parse each `trak`.
    var second: Children = .{ .rest = data };
    while (try second.next()) |c| {
        if (c.kind != .trak) continue;
        const parsed = try m.parseTrak(gpa, c.data, movie.timescale, trex.items) orelse continue;
        if (info.count == Info.max_tracks) return error.UnsupportedMp4;
        info.tracks[info.count] = parsed.track;
        m.tracks[info.count] = parsed.state;
        info.count += 1;
        m.track_count = info.count;
        longest = @max(longest, parsed.duration);
        has_samples = has_samples or parsed.has_samples;
    }
    if (info.duration == null and has_samples and longest > 0) info.duration = longest;
    m.sortPending();
    return info;
}

/// If offsets are monotonic within each track, sorts the samples of all tracks by offset, so video and
/// audio stream out in file order while preserving per-track presentation order.
fn sortPending(m: *Mp4) void {
    if (!m.samples_monotonic) return;
    std.mem.sort(SampleRef, m.pending.items, {}, struct {
        fn less(_: void, a: SampleRef, b: SampleRef) bool {
            if (a.offset != b.offset) return a.offset < b.offset;
            return a.order < b.order;
        }
    }.less);
}

const ParsedTrack = struct {
    track: Track,
    state: TrackState,
    /// In nanoseconds, or 0.
    duration: u64,
    has_samples: bool,
};

/// Returns null for tracks other than video and audio (subtitles, metadata, timecode, hint, etc.).
fn parseTrak(m: *Mp4, gpa: Allocator, data: []const u8, movie_timescale: u32, trex: []const Trex) Error!?ParsedTrack {
    var track: Track = .{};
    var track_id: u32 = 0;
    var size: [2]u32 = .{ 0, 0 };
    var elst: ?[]const u8 = null;
    var mdia: ?[]const u8 = null;
    var children: Children = .{ .rest = data };
    while (try children.next()) |c| switch (c.kind) {
        .tkhd => {
            var r: Reader = try .init(c.data);
            try r.skipDates();
            track_id = try r.int(u32);
            const end = c.data[c.data.len - 8 ..];
            size = .{ std.mem.readInt(u16, end[0..2], .big), std.mem.readInt(u16, end[4..6], .big) };
        },
        .edts => {
            var edts: Children = .{ .rest = c.data };
            while (try edts.next()) |x| if (x.kind == .elst) {
                elst = x.data;
            };
        },
        .mdia => mdia = c.data,
        else => {},
    };

    var clock: Clock = .{};
    var handler: [4]u8 = @splat(0);
    var stbl: ?[]const u8 = null;
    children = .{ .rest = mdia orelse return null };
    while (try children.next()) |c| switch (c.kind) {
        .mdhd => {
            const read: Clock = try .read(c.data);
            clock = .{ .timescale = read.timescale, .duration = if (read.duration != 0) read.duration else clock.duration };
        },
        .hdlr => {
            var r: Reader = try .init(c.data);
            try r.skip(4); // pre_defined
            handler = (try r.slice(4))[0..4].*;
        },
        .minf => {
            var minf: Children = .{ .rest = c.data };
            while (try minf.next()) |x| if (x.kind == .stbl) {
                stbl = x.data;
            };
        },
        else => {},
    };

    track.number = track_id;
    track.is_audio = std.mem.eql(u8, &handler, "soun");
    if (!track.is_audio and !std.mem.eql(u8, &handler, "vide")) return null;
    if (clock.timescale == 0) return error.InvalidMp4;

    var tables: SampleTables = .{};
    children = .{ .rest = stbl orelse return error.InvalidMp4 };
    while (try children.next()) |c| switch (c.kind) {
        .stsd => try parseStsd(c.data, &track),
        inline .stts, .ctts, .stsc, .stsz, .stz2, .stco, .co64, .stss => |kind| @field(tables, @tagName(kind)) = c.data,
        else => {},
    };
    if (!track.is_audio and (track.width == 0 or track.height == 0)) track.width, track.height = size;

    var state: TrackState = .{
        .id = track_id,
        .timescale = clock.timescale,
        .is_audio = track.is_audio,
        .codec = track.codec,
    };
    for (trex) |x| if (x.track_id == track_id) {
        state.defaults = x.defaults;
        break;
    };

    if (elst) |x| {
        const edit = try parseElst(x, movie_timescale, clock.timescale);
        state.edit_offset = edit.empty_delay;
        if (!track.is_audio) {
            state.edit_offset -= edit.media_time;
        } else if (track.delay == 0) {
            // For Opus, `dOps.PreSkip` already sets `track.delay`; only fall back to `elst.media_time` if unset.
            track.delay = @intCast(edit.media_time);
        }
    }

    return .{
        .track = track,
        .state = state,
        .has_samples = track.codec != .other and try m.addTableSamples(gpa, &state, &tables),
        .duration = try toDurationNs(clock.duration, clock.timescale),
    };
}

fn parseStsd(data: []const u8, track: *Track) Error!void {
    var r: Reader = try .init(data);
    if (try r.int(u32) == 0) return;
    var entries: Children = .{ .rest = r.rest };
    const entry = try entries.next() orelse return error.InvalidMp4;
    if (!track.is_audio and entry.kind == .vp09) {
        // VisualSampleEntry: 6 reserved + 2 data_ref_index + 16 pre_defined/reserved + 2 width + 2 height + 50 rest = 78 bytes.
        if (entry.data.len < 78) return error.InvalidMp4;
        track.width = std.mem.readInt(u16, entry.data[24..26], .big);
        track.height = std.mem.readInt(u16, entry.data[26..28], .big);
        track.codec = .vp9;
        var children: Children = .{ .rest = entry.data[78..] };
        while (try children.next()) |c| if (c.kind == .vpcC and !try isSupportedVpcc(c.data)) {
            track.codec = .other;
            return;
        };
    } else if (track.is_audio and entry.kind == .Opus) {
        // AudioSampleEntry: 6 reserved + 2 data_ref_index + 8 reserved + 2 channels + 2 samplesize + 4 pre_def/res + 4 samplerate = 28 bytes.
        if (entry.data.len < 28) return error.InvalidMp4;
        const header_len: usize = switch (std.mem.readInt(u16, entry.data[8..10], .big)) {
            0 => 28,
            1 => 44,
            2 => 64,
            else => return error.InvalidMp4,
        };
        if (entry.data.len < header_len) return error.InvalidMp4;
        track.channels = std.math.cast(u8, @max(1, std.mem.readInt(u16, entry.data[16..18], .big))) orelse 2;
        track.codec = .opus;
        var children: Children = .{ .rest = entry.data[header_len..] };
        while (try children.next()) |c| if (c.kind == .dOps) {
            // OpusSpecificBox (NOT a FullBox): Version(1) OutputChannelCount(1) PreSkip(2) InputSampleRate(4) OutputGain(2) ChannelMappingFamily(1).
            if (c.data.len < 11) return error.InvalidMp4;
            const channels = c.data[1];
            if (c.data[0] != 0 or channels == 0 or channels > 2 or c.data[10] != 0) {
                track.codec = .other;
                return;
            }
            track.channels = channels;
            track.delay = @as(u64, std.mem.readInt(u16, c.data[2..4], .big)) * std.time.ns_per_s / 48000;
        };
    } else {
        track.codec = .other;
    }
}

fn isSupportedVpcc(data: []const u8) Error!bool {
    var r: Reader = try .init(data);
    if (r.version > 1) return false;
    const fields = try r.slice(if (r.version == 1) 8 else 6);
    const chroma = if (r.version == 1) fields[2] >> 1 & 7 else fields[2] & 15;
    // VP9 profile 0: 8-bit 4:2:0 (chroma 0 = vertical, 1 = colocated).
    return fields[0] == 0 and fields[2] >> 4 == 8 and chroma <= 1;
}

/// In nanoseconds.
const Edit = struct { empty_delay: i64 = 0, media_time: i64 = 0 };

fn parseElst(data: []const u8, movie_timescale: u32, track_timescale: u32) Error!Edit {
    var r: Reader = try .init(data);
    var edit: Edit = .{};
    for (0..@min(try r.int(u32), 16)) |_| {
        const duration = try r.long();
        const media_time: i64 = if (r.version == 0) try r.int(i32) else try r.int(i64);
        try r.skip(4); // media_rate_integer + media_rate_fraction
        if (media_time != -1) {
            if (media_time > 0) edit.media_time = try toNs(media_time, track_timescale);
            break;
        }
        if (movie_timescale > 0) edit.empty_delay +|= try toNs(duration, movie_timescale);
    }
    return edit;
}

/// The contents of the boxes that describe the samples of a track in a file without fragments.
const SampleTables = struct {
    stts: ?[]const u8 = null,
    ctts: ?[]const u8 = null,
    stsc: ?[]const u8 = null,
    stsz: ?[]const u8 = null,
    stz2: ?[]const u8 = null,
    stco: ?[]const u8 = null,
    co64: ?[]const u8 = null,
    stss: ?[]const u8 = null,
};

/// A box with a count and that many entries, which consist of one type of number.
fn Table(comptime T: type, comptime columns: usize) type {
    return struct {
        version: u8 = 0,
        count: usize = 0,
        data: []const u8 = &.{},

        const entry_size = columns * @sizeOf(T);

        fn init(data: []const u8) Error!@This() {
            var r: Reader = try .init(data);
            const count = try r.int(u32);
            if (r.rest.len / entry_size < count) return error.InvalidMp4;
            return .{ .version = r.version, .count = count, .data = r.rest };
        }

        fn at(t: *const @This(), entry: usize, column: usize) T {
            return std.mem.readInt(T, t.data[entry * entry_size + column * @sizeOf(T) ..][0..@sizeOf(T)], .big);
        }
    };
}

/// Walks a table of values that each apply to a number of samples. After its end they are 0.
const Runs = struct {
    table: Table(u32, 2) = .{},
    entry: usize = 0,
    used: u32 = 0,

    fn next(r: *Runs) u32 {
        while (r.entry < r.table.count) {
            if (r.used < r.table.at(r.entry, 0)) {
                r.used += 1;
                return r.table.at(r.entry, 1);
            }
            r.entry += 1;
            r.used = 0;
        }
        return 0;
    }
};

const Sizes = struct {
    /// The size of all samples, unless it is 0.
    constant: u32 = 0,
    bits: u8 = 32,
    count: u32 = 0,
    data: []const u8 = &.{},

    fn init(tables: *const SampleTables) Error!Sizes {
        var s: Sizes = .{};
        var r: Reader = try .init(tables.stsz orelse tables.stz2 orelse return s);
        if (tables.stsz != null) {
            s.constant = try r.int(u32);
        } else {
            try r.skip(3);
            s.bits = try r.int(u8);
            if (s.bits != 4 and s.bits != 8 and s.bits != 16) return error.InvalidMp4;
        }
        s.count = try r.int(u32);
        s.data = r.rest;
        if (s.count > max_samples) return error.InvalidMp4;
        if (s.constant == 0 and s.data.len < (@as(u64, s.count) * s.bits + 7) / 8) return error.InvalidMp4;
        return s;
    }

    fn at(s: *const Sizes, i: usize) u32 {
        if (s.constant != 0) return s.constant;
        return switch (s.bits) {
            4 => if (i % 2 == 0) s.data[i / 2] >> 4 else s.data[i / 2] & 0xF,
            8 => s.data[i],
            16 => std.mem.readInt(u16, s.data[i * 2 ..][0..2], .big),
            32 => std.mem.readInt(u32, s.data[i * 4 ..][0..4], .big),
            else => unreachable,
        };
    }
};

/// Returns whether there were any.
fn addTableSamples(m: *Mp4, gpa: Allocator, track: *const TrackState, tables: *const SampleTables) Error!bool {
    const sizes: Sizes = try .init(tables);
    if (sizes.count == 0) return false;
    const spans: Table(u32, 3) = try .init(tables.stsc orelse return error.InvalidMp4);
    const long_chunks: ?Table(u64, 1) = if (tables.co64) |x| try .init(x) else null;
    const chunks: Table(u32, 1) = if (long_chunks != null) .{} else try .init(tables.stco orelse return error.InvalidMp4);
    const chunk_count = if (long_chunks) |x| x.count else chunks.count;
    if (spans.count == 0 or chunk_count == 0) return error.InvalidMp4;
    var durations: Runs = .{ .table = if (tables.stts) |x| try .init(x) else .{} };
    var shifts: Runs = .{ .table = if (tables.ctts) |x| try .init(x) else .{} };
    if (shifts.table.version > 1) return error.InvalidMp4;
    const keys: ?Table(u32, 1) = if (tables.stss) |x| try .init(x) else null;

    const first = m.pending.items.len;
    try m.pending.ensureUnusedCapacity(gpa, sizes.count);
    var time: u64 = 0;
    var span: usize = 0;
    var key: usize = 0;
    var sample: usize = 0;
    // Chunks and samples are counted from 1 in the tables.
    for (0..chunk_count) |chunk| {
        while (span + 1 < spans.count and spans.at(span + 1, 0) <= chunk + 1) span += 1;
        if (chunk + 1 < spans.at(span, 0)) continue;
        var offset: u64 = if (long_chunks) |x| x.at(chunk, 0) else chunks.at(chunk, 0);
        for (0..spans.at(span, 1)) |_| {
            if (sample == sizes.count) return true;
            const shift = shifts.next();
            const duration = durations.next();
            const is_key = if (keys) |k| blk: {
                while (key < k.count and k.at(key, 0) < sample + 1) key += 1;
                break :blk key < k.count and k.at(key, 0) == sample + 1;
            } else true;
            try m.addSample(first, track, .{
                .offset = &offset,
                .time = &time,
                .size = sizes.at(sample),
                .duration = duration,
                .shift = if (shifts.table.version == 0) shift else @as(i32, @bitCast(shift)),
                .is_key = is_key,
            });
            sample += 1;
        }
    }
    return sample > 0;
}

/// Adds a sample to those of its track that start at `first`, and moves the offset and the time to its end.
/// There has to be capacity for it.
fn addSample(m: *Mp4, first: usize, track: *const TrackState, s: struct {
    offset: *u64,
    /// These are in units of the track's timescale.
    time: *u64,
    duration: u32,
    /// From the time of decoding to that of presentation.
    shift: i64,
    size: u32,
    is_key: bool,
}) Error!void {
    const order = m.pending.items.len;
    if (order > first and s.offset.* < m.pending.items[order - 1].offset) m.samples_monotonic = false;
    m.pending.appendAssumeCapacity(.{
        .track = track.id,
        .offset = s.offset.*,
        .size = s.size,
        .time = (try toNs(@as(i128, s.time.*) + s.shift, track.timescale)) +| track.edit_offset,
        .duration = if (s.duration > 0) try toDurationNs(s.duration, track.timescale) else null,
        .is_key = track.is_audio or s.is_key,
        .order = @intCast(order),
    });
    s.offset.* = std.math.add(u64, s.offset.*, s.size) catch return error.InvalidMp4;
    s.time.* +|= s.duration;
}

fn parseMoof(m: *Mp4, gpa: Allocator, data: []const u8, moof_start: u64) Error!void {
    var previous_end: ?u64 = null;
    var children: Children = .{ .rest = data };
    while (try children.next()) |c| if (c.kind == .traf) {
        previous_end = try m.parseTraf(gpa, c.data, moof_start, previous_end orelse moof_start);
    };
    m.sortPending();
}

/// Returns where the data of the next `traf` starts if it does not say.
fn parseTraf(m: *Mp4, gpa: Allocator, data: []const u8, moof_start: u64, previous_end: u64) Error!u64 {
    var track_id: ?u32 = null;
    var defaults: Defaults = .{};
    var base = moof_start;
    var is_empty = false;
    var decode_time: ?u64 = null;

    // Pass 1: parse `tfhd` and `tfdt` (in any order).
    var first: Children = .{ .rest = data };
    while (try first.next()) |c| switch (c.kind) {
        .tfhd => {
            var r: Reader = try .init(c.data);
            track_id = try r.int(u32);
            defaults = if (m.findTrack(track_id.?)) |t| t.defaults else .{};
            base = if (r.flags & 0x000001 != 0) try r.int(u64) else if (r.flags & 0x020000 != 0) moof_start else previous_end;
            if (r.flags & 0x000002 != 0) try r.skip(4); // sample_description_index
            if (r.flags & 0x000008 != 0) defaults.duration = try r.int(u32);
            if (r.flags & 0x000010 != 0) defaults.size = try r.int(u32);
            if (r.flags & 0x000020 != 0) defaults.flags = try r.int(u32);
            is_empty = r.flags & 0x010000 != 0;
        },
        .tfdt => {
            var r: Reader = try .init(c.data);
            decode_time = try r.long();
        },
        else => {},
    };

    const t = m.findTrack(track_id orelse return error.InvalidMp4) orelse return previous_end;
    if (decode_time) |x| t.decode_time = x;
    if (t.codec == .other or is_empty) return previous_end;

    // Pass 2: parse each `trun`.
    var offset = base;
    const first_sample = m.pending.items.len;
    var second: Children = .{ .rest = data };
    while (try second.next()) |c| {
        if (c.kind != .trun) continue;
        var r: Reader = try .init(c.data);
        const count = try r.int(u32);
        if (count > max_samples) return error.InvalidMp4;
        if (r.flags & 0x000001 != 0) offset = std.math.cast(u64, @as(i128, base) + try r.int(i32)) orelse return error.InvalidMp4;
        const first_flags = if (r.flags & 0x000004 != 0) try r.int(u32) else defaults.flags;
        const sample_size = 4 * @as(usize, @popCount(r.flags & 0x000F00));
        if (r.rest.len < sample_size * count) return error.InvalidMp4;

        try m.pending.ensureUnusedCapacity(gpa, count);
        for (0..count) |i| {
            const duration = if (r.flags & 0x000100 != 0) try r.int(u32) else defaults.duration;
            const size = if (r.flags & 0x000200 != 0) try r.int(u32) else defaults.size;
            const flags = if (r.flags & 0x000400 != 0) try r.int(u32) else if (i == 0) first_flags else defaults.flags;
            const shift: i64 = if (r.flags & 0x000800 == 0) 0 else if (r.version == 0) try r.int(u32) else try r.int(i32);
            try m.addSample(first_sample, t, .{
                .offset = &offset,
                .time = &t.decode_time,
                .duration = duration,
                .shift = shift,
                .size = size,
                .is_key = isKeySampleFlags(flags),
            });
        }
    }
    return offset;
}

fn findTrack(m: *Mp4, id: u32) ?*TrackState {
    for (m.tracks[0..m.track_count]) |*t| if (t.id == id) return t;
    return null;
}

/// ISO/IEC 14496-12 section 8.8.3.1 sample_flags:
/// bit 16 = sample_is_non_sync_sample (1 => non-key),
/// bits 25..24 = sample_depends_on (1 => depends on others / non-key).
fn isKeySampleFlags(flags: u32) bool {
    return flags & 0x00010000 == 0 and flags >> 24 & 3 != 1;
}

// ---- Unit tests (including remuxing real VP9+Opus packets from `test.webm`) ----

const testing = std.testing;
const ms = std.time.ns_per_ms;

/// Writes boxes, which are open until `end` sets their sizes.
const Writer = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn deinit(w: *Writer) void {
        w.out.deinit(w.gpa);
    }

    fn bytes(w: *Writer, data: []const u8) !void {
        try w.out.appendSlice(w.gpa, data);
    }

    fn zeros(w: *Writer, n: usize) !void {
        try w.out.appendNTimes(w.gpa, 0, n);
    }

    fn ints(w: *Writer, comptime T: type, values: []const T) !void {
        for (values) |v| std.mem.writeInt(T, try w.out.addManyAsArray(w.gpa, @sizeOf(T)), v, .big);
    }

    fn set(w: *Writer, comptime T: type, at: usize, value: T) void {
        std.mem.writeInt(T, w.out.items[at..][0..@sizeOf(T)], value, .big);
    }

    fn begin(w: *Writer, kind: *const [4]u8) !usize {
        const start = w.out.items.len;
        try w.zeros(4);
        try w.bytes(kind);
        return start;
    }

    fn beginFull(w: *Writer, kind: *const [4]u8, version: u8, flags: u24) !usize {
        const start = try w.begin(kind);
        try w.ints(u32, &.{@as(u32, version) << 24 | flags});
        return start;
    }

    fn end(w: *Writer, start: usize) void {
        w.set(u32, start, @intCast(w.out.items.len - start));
    }

    fn box(w: *Writer, kind: *const [4]u8, data: []const u8) !void {
        const start = try w.begin(kind);
        try w.bytes(data);
        w.end(start);
    }

    fn fullBox(w: *Writer, kind: *const [4]u8, version: u8, flags: u24, words: []const u32) !void {
        const start = try w.beginFull(kind, version, flags);
        try w.ints(u32, words);
        w.end(start);
    }

    fn mvhd(w: *Writer, duration_ms: u32, next_track: u32) !void {
        const start = try w.beginFull("mvhd", 0, 0);
        try w.ints(u32, &.{ 0, 0, 1000, duration_ms, 0x00010000 });
        try w.ints(u16, &.{0x0100});
        try w.zeros(10 + 36 + 24);
        try w.ints(u32, &.{next_track});
        w.end(start);
    }

    fn tkhd(w: *Writer, id: u32, duration_ms: u32, width: u32, height: u32) !void {
        const start = try w.beginFull("tkhd", 0, 3);
        try w.ints(u32, &.{ 0, 0, id, 0, duration_ms });
        try w.zeros(8 + 8 + 36);
        try w.ints(u32, &.{ width << 16, height << 16 });
        w.end(start);
    }

    fn hdlr(w: *Writer, handler: *const [4]u8) !void {
        const start = try w.beginFull("hdlr", 0, 0);
        try w.zeros(4);
        try w.bytes(handler);
        try w.zeros(13);
        w.end(start);
    }

    /// Starts a track up to the first entry of its `stbl`. `endTrack` takes the result.
    fn beginTrack(w: *Writer, id: u32, t: Track, duration: u64) ![4]usize {
        const timescale = timescaleOf(t);
        const trak = try w.begin("trak");
        try w.tkhd(id, @intCast(duration / ms), t.width, t.height);
        const mdia = try w.begin("mdia");
        try w.fullBox("mdhd", 0, 0, &.{ 0, 0, timescale, toTicks(duration, timescale), 0x55C40000 });
        try w.hdlr(if (t.is_audio) "soun" else "vide");
        const minf = try w.begin("minf");
        const stbl = try w.begin("stbl");
        return .{ trak, mdia, minf, stbl };
    }

    fn endTrack(w: *Writer, starts: [4]usize) void {
        for (starts) |start| w.end(start);
    }

    fn stsd(w: *Writer, t: Track) !void {
        const start = try w.beginFull("stsd", 0, 0);
        try w.ints(u32, &.{1});
        if (t.is_audio) {
            try w.opus(t.channels, @intCast(t.delay * 48000 / std.time.ns_per_s), 0);
        } else {
            try w.vp09(@intCast(t.width), @intCast(t.height), 0, 8);
        }
        w.end(start);
    }

    fn vp09(w: *Writer, width: u16, height: u16, profile: u8, bit_depth: u8) !void {
        const entry = try w.begin("vp09");
        try w.zeros(6);
        try w.ints(u16, &.{1}); // data_reference_index
        try w.zeros(16);
        try w.ints(u16, &.{ width, height });
        try w.ints(u32, &.{ 0x00480000, 0x00480000, 0 });
        try w.ints(u16, &.{1});
        try w.zeros(32);
        try w.ints(u16, &.{ 0x0018, 0xFFFF });
        const vpcc = try w.beginFull("vpcC", 1, 0);
        // Level 10, 4:2:0 vertical, limited range, bt709.
        try w.bytes(&.{ profile, 10, bit_depth << 4, 1, 1, 1, 0, 0 });
        w.end(vpcc);
        w.end(entry);
    }

    fn opus(w: *Writer, channels: u8, pre_skip: u16, mapping_family: u8) !void {
        const entry = try w.begin("Opus");
        try w.zeros(6);
        try w.ints(u16, &.{1});
        try w.zeros(8);
        try w.ints(u16, &.{ channels, 16 });
        try w.ints(u32, &.{ 0, 48000 << 16 });
        const dops = try w.begin("dOps");
        try w.bytes(&.{ 0, channels });
        try w.ints(u16, &.{pre_skip});
        try w.ints(u32, &.{48000});
        try w.bytes(&.{ 0, 0, mapping_family });
        w.end(dops);
        w.end(entry);
    }
};

fn timescaleOf(t: Track) u32 {
    return if (t.is_audio) 48000 else 1000;
}

fn toTicks(ns: u64, timescale: u32) u32 {
    return @intCast(@as(u128, ns) * timescale / std.time.ns_per_s);
}

/// What `test.webm` contains. All packets have a duration.
const Clip = struct {
    info: Info = .{},
    packets: []Packet,

    fn read(arena: Allocator) !Clip {
        var w: WebM = .{};
        try w.push(arena, @embedFile("test.webm"));
        var info: Info = .{};
        var packets: std.ArrayList(Packet) = .empty;
        while (try w.next()) |event| switch (event) {
            .info => |i| info = i,
            .packet => |p| try packets.append(arena, p),
        };
        for (packets.items, 1..) |*p, i| {
            if (p.duration orelse 0 > 0) continue;
            p.duration = for (packets.items[i..]) |n| {
                if (n.track == p.track) break @intCast(@max(1, n.time - p.time));
            } else 33 * ms;
        }
        return .{ .info = info, .packets = packets.items };
    }
};

/// Builds a valid standard (non-fragmented) MP4 from the tracks and samples of `test.webm`.
/// When `mdat_first` is true, places `mdat` before `moov` (non-fast-start).
pub fn buildTestMp4(gpa: Allocator, mdat_first: bool) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const clip: Clip = try .read(arena.allocator());
    const duration = clip.info.duration orelse 0;

    var w: Writer = .{ .gpa = gpa };
    errdefer w.deinit();
    try w.box("ftyp", "isom\x00\x00\x02\x00isomiso2mp41");
    var mdat: usize = undefined;
    if (mdat_first) mdat = try writeMdat(&w, clip.packets);

    // Where the offsets of the packets have to be written.
    const places = try arena.allocator().alloc(usize, clip.packets.len);
    const moov = try w.begin("moov");
    try w.mvhd(@intCast(duration / ms), @intCast(clip.info.count + 1));
    for (clip.info.all(), 1..) |t, id| {
        var durations: std.ArrayList(u32) = .empty;
        var sizes: std.ArrayList(u32) = .empty;
        var keys: std.ArrayList(u32) = .empty;
        const a = arena.allocator();
        for (clip.packets) |p| if (p.track == t.number) {
            try durations.appendSlice(a, &.{ 1, @max(1, toTicks(p.duration.?, timescaleOf(t))) });
            try sizes.append(a, @intCast(p.data.len));
            if (p.is_key) try keys.append(a, @intCast(sizes.items.len));
        };
        const count: u32 = @intCast(sizes.items.len);
        const track = try w.beginTrack(@intCast(id), t, duration);
        try w.stsd(t);
        try w.fullBox("stts", 0, 0, try std.mem.concat(a, u32, &.{ &.{count}, durations.items }));
        try w.fullBox("stsc", 0, 0, &.{ 1, 1, 1, 1 }); // one sample per chunk
        try w.fullBox("stsz", 0, 0, try std.mem.concat(a, u32, &.{ &.{ 0, count }, sizes.items }));
        const co64 = try w.beginFull("co64", 0, 0);
        try w.ints(u32, &.{count});
        for (clip.packets, places) |p, *place| if (p.track == t.number) {
            place.* = w.out.items.len;
            try w.zeros(8);
        };
        w.end(co64);
        if (!t.is_audio) try w.fullBox("stss", 0, 0, try std.mem.concat(a, u32, &.{ &.{@intCast(keys.items.len)}, keys.items }));
        w.endTrack(track);
    }
    w.end(moov);
    if (!mdat_first) mdat = try writeMdat(&w, clip.packets);

    var offset = mdat + 8;
    for (clip.packets, places) |p, place| {
        w.set(u64, place, offset);
        offset += p.data.len;
    }
    return w.out.toOwnedSlice(gpa);
}

fn writeMdat(w: *Writer, packets: []const Packet) !usize {
    const start = try w.begin("mdat");
    for (packets) |p| try w.bytes(p.data);
    w.end(start);
    return start;
}

/// Builds a fragmented MP4 (init segment + multiple `moof`+`mdat` fragments) from `test.webm`.
pub fn buildTestFmp4(gpa: Allocator) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const clip: Clip = try .read(arena.allocator());

    var w: Writer = .{ .gpa = gpa };
    errdefer w.deinit();
    try w.box("ftyp", "iso5\x00\x00\x02\x00iso5iso6mp41");
    const moov = try w.begin("moov");
    try w.mvhd(0, @intCast(clip.info.count + 1)); // mehd provides the duration
    for (clip.info.all(), 1..) |t, id| {
        const track = try w.beginTrack(@intCast(id), t, 0);
        try w.stsd(t);
        w.endTrack(track);
    }
    const mvex = try w.begin("mvex");
    try w.fullBox("mehd", 0, 0, &.{@intCast((clip.info.duration orelse 0) / ms)});
    for (clip.info.all(), 1..) |t, id| try w.fullBox("trex", 0, 0, &.{ @intCast(id), 1, 0, 0, sampleFlags(t.is_audio) });
    w.end(mvex);
    w.end(moov);

    // Two fragments with both tracks in each.
    const split = clip.packets.len / 2;
    for ([_][]const Packet{ clip.packets[0..split], clip.packets[split..] }, 1..) |packets, sequence| {
        try w.box("styp", "msdh\x00\x00\x00\x00msdhmsix");
        const moof = try w.begin("moof");
        try w.fullBox("mfhd", 0, 0, &.{@intCast(sequence)});
        // Where the offset of the data of a track has to be written.
        var places: [Info.max_tracks]?usize = @splat(null);
        for (clip.info.all(), 1.., places[0..clip.info.count]) |t, id, *place| {
            const timescale = timescaleOf(t);
            const traf = try w.begin("traf");
            try w.fullBox("tfhd", 0, 0x020000, &.{@intCast(id)}); // default-base-is-moof
            const tfdt = try w.beginFull("tfdt", 1, 0);
            const start = for (packets) |p| {
                if (p.track == t.number) break p.time;
            } else 0;
            try w.ints(u64, &.{toTicks(@intCast(start), timescale)});
            w.end(tfdt);
            const trun = try w.beginFull("trun", 0, 0x000701);
            place.* = w.out.items.len + 4;
            try w.zeros(8);
            var count: u32 = 0;
            for (packets) |p| if (p.track == t.number) {
                try w.ints(u32, &.{ @max(1, toTicks(p.duration.?, timescale)), @intCast(p.data.len), sampleFlags(p.is_key) });
                count += 1;
            };
            w.set(u32, place.*.? - 4, count);
            w.end(trun);
            w.end(traf);
        }
        w.end(moof);
        const mdat = try w.begin("mdat");
        for (clip.info.all(), places[0..clip.info.count]) |t, place| {
            w.set(u32, place.?, @intCast(w.out.items.len - moof));
            for (packets) |p| if (p.track == t.number) try w.bytes(p.data);
        }
        w.end(mdat);
    }
    return w.out.toOwnedSlice(gpa);
}

fn sampleFlags(is_key: bool) u32 {
    return if (is_key) 0x02000000 else 0x01010000;
}

/// Demuxes a file that arrives in pieces and checks that it has the tracks and as many packets as `test.webm`.
fn expectClip(bytes: []const u8, piece: usize) !void {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const clip: Clip = try .read(arena.allocator());

    var m: Mp4 = .{};
    defer m.deinit(gpa);
    var infos: usize = 0;
    var packets: usize = 0;
    var video_keys: usize = 0;
    var pieces = std.mem.window(u8, bytes, piece, piece);
    while (pieces.next()) |data| {
        try m.push(gpa, data);
        while (try m.next(gpa)) |event| switch (event) {
            .info => |info| {
                infos += 1;
                try testing.expectEqual(clip.info.count, info.count);
                try testing.expect(info.duration != null);
                try testing.expectEqual(96, info.tracks[0].width);
                try testing.expectEqual(64, info.tracks[0].height);
                try testing.expectEqual(.vp9, info.tracks[0].codec);
                try testing.expectEqual(.opus, info.tracks[1].codec);
            },
            .packet => |p| {
                packets += 1;
                if (p.track == 1 and p.is_key) video_keys += 1;
                try testing.expect(p.data.len > 0);
            },
        };
    }
    try testing.expectEqual(1, infos);
    try testing.expectEqual(clip.packets.len, packets);
    try testing.expect(video_keys >= 1);
}

test "demuxes regular MP4 (fast-start and mdat-before-moov)" {
    for ([_]bool{ false, true }) |mdat_first| {
        const bytes = try buildTestMp4(testing.allocator, mdat_first);
        defer testing.allocator.free(bytes);
        try testing.expect(sniff(bytes));
        try expectClip(bytes, 257);
    }
}

test "demuxes fragmented MP4 across arbitrary chunk sizes" {
    const bytes = try buildTestFmp4(testing.allocator);
    defer testing.allocator.free(bytes);
    for ([_]usize{ 13, 199, 1000, bytes.len }) |piece| try expectClip(bytes, piece);
}

test "rejects unsupported codecs and non-MP4 data" {
    const gpa = testing.allocator;

    // WebM data must not sniff as MP4 and must fail to demux as MP4.
    const webm = @embedFile("test.webm");
    try testing.expect(!sniff(webm));
    var m: Mp4 = .{};
    defer m.deinit(gpa);
    try m.push(gpa, webm);
    try testing.expectError(error.InvalidMp4, m.next(gpa));

    // 10-bit VP9 profile 2, and Opus with 6 channels and mapping family 1.
    for ([_]bool{ false, true }) |is_audio| {
        var w: Writer = .{ .gpa = gpa };
        defer w.deinit();
        try w.ints(u32, &.{ 0, 1 });
        if (is_audio) try w.opus(6, 312, 1) else try w.vp09(1920, 1080, 2, 10);
        var track: Track = .{ .is_audio = is_audio, .codec = if (is_audio) .opus else .vp9 };
        try parseStsd(w.out.items, &track);
        try testing.expectEqual(.other, track.codec);
    }
}

test "handles stco, multi-entry stsc, stz2, ctts, elst, non-av tracks, and size-0 mdat" {
    const gpa = testing.allocator;
    var w: Writer = .{ .gpa = gpa };
    defer w.deinit();
    try w.box("ftyp", "isom\x00\x00\x02\x00isommp41");
    const moov = try w.begin("moov");
    try w.mvhd(500, 3);

    // A metadata track, which is ignored.
    const other = try w.begin("trak");
    try w.tkhd(1, 0, 0, 0);
    const mdia = try w.begin("mdia");
    try w.hdlr("meta");
    w.end(mdia);
    w.end(other);

    const track = try w.beginTrack(2, .{ .width = 320, .height = 240 }, 400 * ms);
    try w.stsd(.{}); // without a size, so that of the track counts
    try w.fullBox("stts", 0, 0, &.{ 1, 4, 100 });
    try w.fullBox("ctts", 1, 0, &.{ 2, 2, 10, 2, @bitCast(@as(i32, -5)) });
    try w.fullBox("stsc", 0, 0, &.{ 2, 1, 2, 1, 2, 1, 1 }); // 2 samples in the first chunk, then 1
    try w.fullBox("stz2", 0, 0, &.{ 8, 4, 0x03040205 });
    const stco = w.out.items.len + 16;
    try w.fullBox("stco", 0, 0, &.{ 3, 0, 0, 0 });
    try w.fullBox("stss", 0, 0, &.{ 2, 1, 3 });
    for (track[1..]) |start| w.end(start);
    const edts = try w.begin("edts");
    // Nothing for 50 ms, then the track from its start.
    try w.fullBox("elst", 0, 0, &.{ 2, 50, @bitCast(@as(i32, -1)), 0x00010000, 400, 0, 0x00010000 });
    w.end(edts);
    w.end(track[0]);
    w.end(moov);
    _ = try w.begin("mdat"); // lasts until the end of the file
    for ([_]u32{ 0, 7, 9 }, 0..) |offset, i| w.set(u32, stco + 4 * i, @intCast(w.out.items.len + offset));
    try w.bytes("aaabbbbccddddd");

    var m: Mp4 = .{ .complete = true };
    defer m.deinit(gpa);
    try m.push(gpa, w.out.items);
    const info = (try m.next(gpa)).?.info;
    try testing.expectEqual(1, info.count);
    try testing.expectEqual(320, info.tracks[0].width);
    try testing.expectEqual(240, info.tracks[0].height);
    for (
        [_][]const u8{ "aaa", "bbbb", "cc", "ddddd" },
        [_]i64{ 60, 160, 245, 345 },
        [_]bool{ true, false, true, false },
    ) |data, time, is_key| {
        const p = (try m.next(gpa)).?.packet;
        try testing.expectEqualStrings(data, p.data);
        try testing.expectEqual(time * ms, p.time);
        try testing.expectEqual(is_key, p.is_key);
    }
    try testing.expectEqual(null, try m.next(gpa));
}

test "handles tfdt before tfhd, trex defaults, first_sample_flags, and abort" {
    const gpa = testing.allocator;
    var w: Writer = .{ .gpa = gpa };
    defer w.deinit();
    try w.box("ftyp", "iso5\x00\x00\x02\x00iso5mp41");
    const moov = try w.begin("moov");
    try w.mvhd(0, 2);
    const video: Track = .{ .width = 160, .height = 90 };
    const track = try w.beginTrack(1, video, 0);
    try w.stsd(video);
    w.endTrack(track);
    const mvex = try w.begin("mvex");
    try w.fullBox("trex", 0, 0, &.{ 1, 1, 40, 3, sampleFlags(false) }); // 40 ms and 3 bytes
    w.end(mvex);
    w.end(moov);

    const moof = w.out.items.len;
    _ = try w.begin("moof");
    const traf = try w.begin("traf");
    try w.fullBox("tfdt", 0, 0, &.{200});
    try w.fullBox("tfhd", 0, 0x020000, &.{1});
    const offset = w.out.items.len + 16;
    try w.fullBox("trun", 0, 0x000005, &.{ 2, 0, sampleFlags(true) });
    w.end(traf);
    w.end(moof);
    w.set(u32, offset, @intCast(w.out.items.len - moof + 8));
    try w.box("mdat", "KEYINT");
    const fragment = w.out.items[moof..];

    var m: Mp4 = .{};
    defer m.deinit(gpa);
    try m.push(gpa, w.out.items[0..moof]);
    try testing.expectEqual(1, (try m.next(gpa)).?.info.count);

    // Half of the fragment is forgotten.
    try m.push(gpa, fragment[0 .. fragment.len / 2]);
    _ = try m.next(gpa);
    m.abort();

    try m.push(gpa, fragment);
    for ([_][]const u8{ "KEY", "INT" }, [_]i64{ 200, 240 }, [_]bool{ true, false }) |data, time, is_key| {
        const p = (try m.next(gpa)).?.packet;
        try testing.expectEqualStrings(data, p.data);
        try testing.expectEqual(time * ms, p.time);
        try testing.expectEqual(40 * ms, p.duration);
        try testing.expectEqual(is_key, p.is_key);
    }
    try testing.expectEqual(null, try m.next(gpa));
}
