const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const PulseAudio = @import("PulseAudio.zig");
const Track = @import("Track.zig");
const OpusDecoder = @import("opus/Decoder.zig");
const Stretch = @import("stretch.zig").Stretch;
const AacDecoder = @import("aac/Decoder.zig");
const H264Decoder = @import("h264/Decoder.zig");
const Vp9Decoder = @import("vp9/Decoder.zig");
pub const Frame = @import("Frame.zig");

const Player = @This();

pub const Sound = struct {
    path: []const u8,
    cookie: [256]u8 = @splat(0),

    pub fn find(io: Io, environ: *const std.process.Environ.Map, buffer: *[Io.net.UnixAddress.max_len]u8) ?Sound {
        const path = if (environ.get("PULSE_SERVER")) |server|
            std.fmt.bufPrint(buffer, "{s}", .{std.mem.cutPrefix(u8, server, "unix:") orelse return null}) catch return null
        else
            std.fmt.bufPrint(buffer, "{s}/pulse/native", .{environ.get("XDG_RUNTIME_DIR") orelse return null}) catch return null;
        var s: Sound = .{ .path = path };
        const home = environ.get("HOME") orelse return s;
        var name_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buffer, "{s}/.config/pulse/cookie", .{home}) catch return s;
        _ = Io.Dir.cwd().readFile(io, name, &s.cookie) catch {};
        return s;
    }
};

const Picture = struct { frame: *Frame, time: i64 };

const ns_per_ms = std.time.ns_per_ms;
const queue_length = 6;
const patience = 1500 * ns_per_ms;
const preroll = 80 * ns_per_ms;

gpa: Allocator,
io: Io,
wake: ?posix.fd_t,
sound: ?*const Sound,

mutex: Io.Mutex = .init,
changed: Io.Condition = .init,
bell: ?posix.fd_t = null,
tasks: [2]?Io.Future(void) = .{ null, null },
stopping: bool = false,

video: Track = .{},
audio: Track = .{},
audio_delay: i64 = 0,
is_complete: bool = false,

running: bool = false,
base: i64 = 0,
since: i64 = 0,
rate: f64 = 1,
volume: f32 = 1,
limit: i64 = std.math.maxInt(i64),
has_sound: bool = false,
waiting: ?i64 = null,
seen: i64 = 0,

target: i64 = 0,
jumps: u32 = 0,
turns: u32 = 0,

queue: [queue_length]Picture = undefined,
queued: usize = 0,
queue_jump: u32 = 0,
shown: ?Picture = null,
shown_jump: ?u32 = null,
failed: bool = false,
total: u32 = 0,
dropped: u32 = 0,
news: std.atomic.Value(bool) = .init(false),

pub fn create(gpa: Allocator, io: Io, wake: ?posix.fd_t, sound: ?*const Sound) Allocator.Error!*Player {
    const p = try gpa.create(Player);
    p.* = .{ .gpa = gpa, .io = io, .wake = wake, .sound = sound };
    return p;
}

pub fn destroy(p: *Player) void {
    p.stop();
    p.gpa.destroy(p);
}

pub fn stop(p: *Player) void {
    const io = p.io;
    p.mutex.lockUncancelable(io);
    p.stopping = true;
    p.notify();
    p.mutex.unlock(io);
    for (&p.tasks) |*t| if (t.*) |*task| {
        task.cancel(io);
        t.* = null;
    };
    if (p.bell) |fd| _ = linux.close(fd);
    p.emptyQueue();
    if (p.shown) |s| s.frame.release();
    p.video.deinit(p.gpa);
    p.audio.deinit(p.gpa);
    p.* = .{ .gpa = p.gpa, .io = io, .wake = p.wake, .sound = p.sound, .rate = p.rate, .volume = p.volume };
}

fn notify(p: *Player) void {
    p.changed.broadcast(p.io);
    ring(p.bell);
}

fn ring(event: ?posix.fd_t) void {
    if (event) |fd| _ = linux.write(fd, std.mem.asBytes(&@as(u64, 1)), 8);
}

fn announce(p: *Player) void {
    p.news.store(true, .release);
    ring(p.wake);
}

fn now(p: *const Player) i64 {
    return @intCast(Io.Clock.awake.now(p.io).nanoseconds);
}

pub fn startVideo(p: *Player) void {
    if (p.tasks[0] == null) p.tasks[0] = p.io.concurrent(playVideo, .{p}) catch {
        p.failed = true;
        return;
    };
}

pub fn startAudio(p: *Player) void {
    if (p.tasks[1] != null or p.sound == null) return;
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return;
    p.bell = @intCast(rc);
    p.has_sound = true;
    p.tasks[1] = p.io.concurrent(playAudio, .{p}) catch {
        p.has_sound = false;
        return;
    };
}

pub fn beginChange(p: *Player) void {
    p.mutex.lockUncancelable(p.io);
}

pub fn endChange(p: *Player) void {
    p.notify();
    p.mutex.unlock(p.io);
}

fn timeAt(p: *Player, at: i64) i64 {
    var t = p.base;
    if (p.waiting) |start| if (at - start > patience) {
        p.waiting = null;
        p.since = at;
    };
    if (p.running and p.waiting == null) t += @intFromFloat(@as(f64, @floatFromInt(at - p.since)) * p.rate);
    p.seen = @max(p.seen, @min(t, p.limit));
    return p.seen;
}

fn anchor(p: *Player) void {
    const at = p.now();
    p.base = p.timeAt(at);
    p.since = at;
}

pub fn time(p: *Player) i64 {
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    return p.timeAt(p.now());
}

pub fn setRunning(p: *Player, running: bool, limit: i64) void {
    p.beginChange();
    defer p.endChange();
    p.anchor();
    p.limit = @max(limit, p.base);
    if (p.running == running) return;
    p.running = running;
    p.waiting = if (running and p.has_sound) p.since else null;
}

pub fn setRate(p: *Player, rate: f64) void {
    if (p.rate == rate) return;
    p.beginChange();
    defer p.endChange();
    p.anchor();
    p.rate = rate;
    p.turns +%= 1;
    if (p.running and p.has_sound) p.waiting = p.since;
}

pub fn setVolume(p: *Player, volume: f32) void {
    p.beginChange();
    defer p.endChange();
    p.volume = volume;
}

pub fn seek(p: *Player, to: i64) void {
    p.beginChange();
    defer p.endChange();
    p.running = false;
    p.waiting = null;
    p.base = to;
    p.seen = to;
    p.target = to;
    p.limit = std.math.maxInt(i64);
    p.jumps +%= 1;
    p.turns +%= 1;
}

pub fn hasPicture(p: *const Player) bool {
    return p.shown_jump == p.jumps;
}

pub fn advance(p: *Player) bool {
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    if (p.queued == 0 or p.queue_jump != p.jumps) return false;
    const t = p.timeAt(p.now());
    var count: usize = 0;
    while (count < p.queued and (p.queue[count].time <= t or p.shown_jump != p.jumps)) : (count += 1) {
        if (p.shown) |s| s.frame.release();
        p.shown = p.queue[count];
        if (count > 0) p.dropped += 1;
        p.shown_jump = p.jumps;
    }
    if (count == 0) return false;
    p.queued -= count;
    std.mem.copyForwards(Picture, p.queue[0..p.queued], p.queue[count..][0..p.queued]);
    p.changed.broadcast(p.io);
    return true;
}

pub fn delay(p: *Player) ?i64 {
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    if (p.queued > 0 and p.queue_jump == p.jumps and p.shown_jump != p.jumps) return 0;
    if (!p.running or p.waiting != null) return null;
    const t = p.timeAt(p.now());
    if (t >= p.limit) return null;
    var next = p.limit;
    if (p.queued > 0 and p.queue_jump == p.jumps) next = @min(next, p.queue[0].time);
    const distance: f64 = @floatFromInt(@min(next -| t, std.time.ns_per_hour));
    return @intFromFloat(@max(0, distance / p.rate));
}

fn emptyQueue(p: *Player) void {
    for (p.queue[0..p.queued]) |x| x.frame.release();
    p.queued = 0;
}

const VideoState = struct {
    jump: ?u32 = null,
    group: ?u32 = null,
    time: i64 = 0,
    end: i64 = 0,
    visible: i64 = 0,

    fn next(s: *VideoState, p: *Player) ?Track.Packet {
        const list = p.video.packets.items;
        if (s.jump != p.jumps) {
            s.* = .{ .jump = p.jumps, .visible = p.target };
            p.emptyQueue();
            p.queue_jump = p.jumps;
        }
        if (p.queued == queue_length) return null;
        const group = s.group orelse {
            const i = p.video.at(p.target) orelse return null;
            return list[p.video.keyOf(i)];
        };
        const i = p.video.after(s.time);
        if (i == list.len) return null;
        const t = p.timeAt(p.now());
        if (t - s.time > std.time.ns_per_s) {
            const late = p.video.after(t);
            if (late > i) {
                const key = p.video.keyOf(late - 1);
                if (key >= i and list[key].is_key) return list[key];
            }
        }
        if (list[i].time - s.end > Track.tolerance) return null;
        if (list[i].is_key or list[i].group == group) return list[i];
        s.visible = @max(s.visible, list[i].time + 1);
        return list[p.video.keyOf(i)];
    }

    fn isOver(s: *const VideoState, p: *Player) bool {
        return p.is_complete and p.queued < queue_length and s.jump == p.jumps and s.group != null and p.video.after(s.time) == p.video.packets.items.len;
    }

    fn offer(s: *const VideoState, p: *Player, frame: *Frame, at: i64, end: i64) void {
        if (s.jump != p.jumps or p.stopping or end <= s.visible) return frame.release();
        p.total += 1;
        p.queue[p.queued] = .{ .frame = frame, .time = at };
        p.queued += 1;
        if (p.queued == 1) p.announce();
    }
};

fn playVideo(p: *Player) void {
    var vp9: Vp9Decoder = .init(p.gpa, p.io);
    defer vp9.deinit();
    var h264: H264Decoder = .init(p.gpa, p.io);
    defer h264.deinit();
    var is_flushed = true;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(p.gpa);
    var s: VideoState = .{};
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    while (!p.stopping) {
        if (s.jump == p.jumps and p.queued < queue_length) if (h264.next()) |o| {
            s.offer(p, o.frame, o.time, o.end);
            continue;
        };
        const jump = s.jump;
        const next = s.next(p);
        if (s.jump != jump) h264.reset();
        const packet = next orelse {
            if (!is_flushed and s.isOver(p)) {
                is_flushed = true;
                h264.flush() catch {};
                continue;
            }
            p.changed.waitUncancelable(p.io, &p.mutex);
            continue;
        };
        data.clearRetainingCapacity();
        const kept = data.appendSlice(p.gpa, packet.data);
        p.mutex.unlock(p.io);
        const end = packet.time + packet.shift + (packet.end - packet.time);
        const result: anyerror!?*Frame = if (kept) |_| switch (packet.codec) {
            .h264 => if (h264.decode(data.items[0..packet.config_size], data.items[packet.config_size..], packet.time + packet.shift, end)) |_| null else |err| err,
            else => vp9.decode(data.items),
        } else |err| err;
        is_flushed = packet.codec != .h264;
        p.mutex.lockUncancelable(p.io);
        const frame = result catch {
            p.failed = true;
            p.announce();
            return;
        };
        s.group = packet.group;
        s.time = packet.time;
        s.end = packet.end;
        s.offer(p, frame orelse continue, packet.time, packet.end);
    }
}

const AudioReader = struct {
    opus: OpusDecoder = .{},
    aac: AacDecoder = .{},
    data: std.ArrayList(u8) = .empty,
    samples: [@max(OpusDecoder.max_samples, AacDecoder.max_samples)][2]f32 = undefined,
    rest: []const [2]f32 = &.{},
    rest_at: i64 = 0,
    at: i64 = 0,
    target: i64 = 0,
    last: ?Track.Packet = null,

    fn jump(r: *AudioReader, to: i64) void {
        r.opus = .{};
        r.aac.restart();
        r.rest = &.{};
        r.at = toSamples(to);
        r.target = to;
        r.last = null;
    }

    fn next(r: *AudioReader, p: *Player) ?Track.Packet {
        const track = &p.audio;
        const last = r.last orelse {
            const i = track.at(r.target) orelse return null;
            const start = track.at(r.target - preroll) orelse i;
            return track.packets.items[if (track.packets.items[i].time - track.packets.items[start].time <= 2 * preroll) start else i];
        };
        const i = track.after(last.time);
        if (i == track.packets.items.len) return null;
        const packet = track.packets.items[i];
        return if (packet.time - last.end > Track.tolerance) null else packet;
    }

    fn read(r: *AudioReader, p: *Player, out: [][2]f32) Allocator.Error!usize {
        var done: usize = 0;
        while (done < out.len) {
            if (r.rest_at < r.at) {
                const skipped: usize = @intCast(@min(r.at - r.rest_at, @as(i64, @intCast(r.rest.len))));
                r.rest = r.rest[skipped..];
                r.rest_at += @intCast(skipped);
            }
            if (r.rest.len > 0) {
                const room = out[done..];
                const count = if (r.rest_at > r.at) blk: {
                    const n: usize = @intCast(@min(r.rest_at - r.at, @as(i64, @intCast(room.len))));
                    @memset(room[0..n], .{ 0, 0 });
                    break :blk n;
                } else blk: {
                    const n = @min(r.rest.len, room.len);
                    @memcpy(room[0..n], r.rest[0..n]);
                    break :blk n;
                };
                done += count;
                r.at += @intCast(count);
                continue;
            }
            p.mutex.lockUncancelable(p.io);
            const packet = r.next(p) orelse {
                const silent = p.is_complete and (p.audio.packets.items.len == 0 or r.at >= toSamples(p.audio.packets.getLast().time));
                p.mutex.unlock(p.io);
                if (!silent) return done;
                @memset(out[done..], .{ 0, 0 });
                r.at += @intCast(out.len - done);
                return out.len;
            };
            r.data.clearRetainingCapacity();
            const kept = r.data.appendSlice(p.gpa, packet.data);
            const late = p.audio_delay;
            p.mutex.unlock(p.io);
            try kept;
            const continued = r.rest_at;
            const start = toSamples(packet.time - late);
            r.rest_at = if (r.last != null and @abs(start - continued) <= PulseAudio.rate / 100) continued else start;
            r.last = packet;
            r.rest = switch (packet.codec) {
                .aac => r.aac.decode(r.data.items[0..packet.config_size], r.data.items[packet.config_size..], r.samples[0..AacDecoder.max_samples]) catch &.{},
                else => r.opus.decode(r.data.items, r.samples[0..OpusDecoder.max_samples]) catch &.{},
            };
        }
        return done;
    }
};

fn toSamples(t: i64) i64 {
    return @intCast(@divFloor(@as(i128, t) * PulseAudio.rate + std.time.ns_per_s / 2, std.time.ns_per_s));
}

fn playAudio(p: *Player) void {
    p.runAudio() catch {};
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    p.anchor();
    p.has_sound = false;
    p.waiting = null;
}

fn runAudio(p: *Player) PulseAudio.Error!void {
    const io = p.io;
    var output: ?PulseAudio = null;
    defer if (output) |*o| o.close();
    const reader = try p.gpa.create(AudioReader);
    defer p.gpa.destroy(reader);
    reader.* = .{};
    defer reader.data.deinit(p.gpa);
    var stretch: Stretch = .{};
    defer stretch.deinit(p.gpa);

    var turn: ?u32 = null;
    var start: i64 = 0;
    var rate: f64 = 1;
    var gain: f32 = 0;
    var is_playing = false;
    var asked: i64 = 0;
    while (true) {
        p.mutex.lockUncancelable(io);
        const running = p.running;
        const volume = p.volume;
        const wanted = p.turns;
        const stopping = p.stopping;
        const is_new = turn != wanted;
        if (is_new) {
            p.anchor();
            start = p.base;
            rate = p.rate;
        }
        p.mutex.unlock(io);
        if (stopping) return;
        if (is_new) {
            if (output) |*o| try o.stop();
            reader.jump(start);
            stretch.reset();
            turn = wanted;
            gain = volume;
        }
        if (running and output == null) output = try .connect(p.gpa, io, p.sound.?.path, &p.sound.?.cookie);
        if (output) |*o| {
            if (running and o.stream == null) {
                try o.start(false);
                is_playing = true;
            } else if (o.stream != null and running != is_playing) {
                try o.pause(!running);
                is_playing = running;
            }
            while (o.wanted >= Stretch.hop * PulseAudio.frame_size) {
                var piece: [Stretch.hop][2]f32 = undefined;
                var count: usize = piece.len;
                if (rate == 1) {
                    count = try reader.read(p, &piece);
                } else {
                    const missing = stretch.missing();
                    try stretch.input.ensureUnusedCapacity(p.gpa, missing);
                    stretch.input.items.len += try reader.read(p, stretch.input.unusedCapacitySlice()[0..missing]);
                    if (stretch.missing() > 0) break;
                    stretch.next(rate, &piece);
                }
                if (count == 0) break;
                for (piece[0..count]) |*x| {
                    gain += std.math.clamp(volume - gain, -0.002, 0.002);
                    for (x) |*y| y.* *= gain;
                }
                try o.write(piece[0..count]);
            }
            if (is_playing and p.now() - asked > 50 * ns_per_ms) {
                try o.askPosition();
                asked = p.now();
            }
        }

        var fds = [_]posix.pollfd{
            .{ .fd = p.bell.?, .events = posix.POLL.IN },
            .{ .fd = if (output) |*o| o.handle() else -1, .events = posix.POLL.IN },
        };
        _ = posix.poll(&fds, if (is_playing) 50 else -1) catch return error.SoundServerFailed;
        if (fds[0].revents != 0) {
            var count: u64 = 0;
            _ = linux.read(p.bell.?, std.mem.asBytes(&count), 8);
        }
        if (output) |*o| if (fds[1].revents != 0) {
            try o.receive();
            if (o.position) |position| {
                o.position = null;
                if (position.is_playing and position.heard > 0) {
                    const heard: f64 = @floatFromInt(position.heard);
                    p.follow(turn.?, start + @as(i64, @intFromFloat(heard * rate * std.time.ns_per_s / PulseAudio.rate)));
                }
            }
        };
    }
}

fn follow(p: *Player, turn: u32, heard: i64) void {
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    if (!p.running or turn != p.turns) return;
    const at = p.now();
    if (p.waiting != null) {
        p.waiting = null;
        p.base = @max(p.base, heard);
        p.since = at;
        p.announce();
        return;
    }
    const t = p.base + @as(i64, @intFromFloat(@as(f64, @floatFromInt(at - p.since)) * p.rate));
    const difference = heard - t;
    p.base = if (@abs(difference) > 200 * ns_per_ms) heard else t + @divTrunc(difference, 8);
    p.since = at;
}

test "AAC is read at the right time" {
    const Mp4 = @import("Mp4.zig");
    const gpa = std.testing.allocator;
    const p = try Player.create(gpa, std.testing.io, null, null);
    defer p.destroy();
    var m: Mp4 = .{ .complete = true };
    defer m.deinit(gpa);
    try m.push(gpa, @embedFile("test.mp4"));
    var track: Mp4.Track = .{};
    while (try m.next(gpa)) |event| switch (event) {
        .info => |info| for (info.all()) |t| if (t.is_audio) {
            track = t;
        },
        .packet => |x| if (x.track == track.number) try p.audio.append(gpa, x.time, @intCast(x.duration.?), true, .{ .codec = .aac, .config = track.config }, x.data),
    };
    p.audio_delay = @intCast(track.delay);
    p.is_complete = true;
    const r = try gpa.create(AudioReader);
    defer gpa.destroy(r);
    r.* = .{};
    defer r.data.deinit(gpa);
    for ([_]i64{ 0, 500 }) |start| {
        r.jump(start * ns_per_ms);
        const out = try gpa.alloc([2]f32, 19200);
        defer gpa.free(out);
        try std.testing.expectEqual(out.len, try r.read(p, out));
        var tone: f64 = 0;
        for (out, 0..) |s, i| tone += s[0] * @sin(2 * std.math.pi * 440.0 * (@as(f64, @floatFromInt(i)) / PulseAudio.rate + @as(f64, @floatFromInt(start)) / 1000));
        try std.testing.expectApproxEqAbs(0.125, 2 * tone / @as(f64, @floatFromInt(out.len)), 0.015);
    }
}
