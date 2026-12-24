//! Plays sound through the native protocol of PulseAudio, which PipeWire speaks as well.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;

const PulseAudio = @This();

pub const Error = error{ SoundServerFailed, OutOfMemory };

pub const rate = 48000;
pub const frame_size = 8;

const Command = enum(u32) {
    fail = 0,
    reply = 2,
    create_playback_stream = 3,
    delete_playback_stream = 4,
    auth = 8,
    set_client_name = 9,
    get_playback_latency = 14,
    cork_playback_stream = 41,
    request = 61,
    playback_stream_killed = 64,
    _,
};

const version = 14;
const none = std.math.maxInt(u32);
const latency = rate / 10 * frame_size;

pub const Position = struct {
    /// How many samples of the stream have been heard.
    heard: i64,
    is_playing: bool,
};

gpa: Allocator,
io: Io,
connection: Io.net.Stream,
in: std.ArrayList(u8) = .empty,
out: std.ArrayList(u8) = .empty,
serial: u32 = 0,
stream: ?u32 = null,
/// How many bytes the server wants.
wanted: usize = 0,
/// The number of the unanswered question for the latency.
question: ?u32 = null,
position: ?Position = null,

pub fn connect(gpa: Allocator, io: Io, path: []const u8, cookie: *const [256]u8) Error!PulseAudio {
    const address = Io.net.UnixAddress.init(path) catch return error.SoundServerFailed;
    const connection = address.connect(io) catch return error.SoundServerFailed;
    var p: PulseAudio = .{ .gpa = gpa, .io = io, .connection = connection };
    errdefer p.close();
    var m = try p.begin(.auth);
    try m.number(version);
    try m.bytes(cookie);
    var reply = try p.ask(m);
    if (try reply.number() & 0xFFFF < version) return error.SoundServerFailed;
    m = try p.begin(.set_client_name);
    try m.properties(&.{.{ "application.name", "Browser" }});
    _ = try p.ask(m);
    return p;
}

pub fn close(p: *PulseAudio) void {
    p.connection.close(p.io);
    p.in.deinit(p.gpa);
    p.out.deinit(p.gpa);
}

pub fn handle(p: *const PulseAudio) posix.fd_t {
    return p.connection.socket.handle;
}

/// Starts a new stream of stereo sound, forgetting what the previous one has not played yet.
pub fn start(p: *PulseAudio, paused: bool) Error!void {
    try p.stop();
    var m = try p.begin(.create_playback_stream);
    try m.append(&.{ 'a', 5, 2 });
    try m.word(rate);
    try m.append(&.{ 'm', 2, 1, 2 });
    try m.number(none);
    try m.append("N");
    try m.number(none);
    try m.boolean(paused);
    try m.number(latency);
    try m.number(latency / 2);
    try m.number(latency / 5);
    try m.number(0);
    try m.append(&.{ 'v', 2 });
    for (0..2) |_| try m.word(0x10000);
    for (0..8) |_| try m.boolean(false);
    try m.boolean(true);
    try m.properties(&.{ .{ "media.name", "Playback" }, .{ "media.role", "video" } });
    for (0..2) |_| try m.boolean(false);
    var reply = try p.ask(m);
    p.stream = try reply.number();
    _ = try reply.number();
    p.wanted = try reply.number();
}

pub fn stop(p: *PulseAudio) Error!void {
    const stream = p.stream orelse return;
    p.stream = null;
    p.wanted = 0;
    p.question = null;
    p.position = null;
    var m = try p.begin(.delete_playback_stream);
    try m.number(stream);
    _ = try p.ask(m);
}

pub fn pause(p: *PulseAudio, paused: bool) Error!void {
    var m = try p.begin(.cork_playback_stream);
    try m.number(p.stream orelse return);
    try m.boolean(paused);
    _ = try p.ask(m);
    p.question = null;
}

pub fn write(p: *PulseAudio, samples: []const [2]f32) Error!void {
    const data = std.mem.sliceAsBytes(samples);
    var header: [20]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], @intCast(data.len), .big);
    std.mem.writeInt(u32, header[4..8], p.stream orelse return, .big);
    try p.send(&header);
    try p.send(data);
    p.wanted -|= data.len;
}

/// Asks for the position, which `receive` stores once the answer arrives.
pub fn askPosition(p: *PulseAudio) Error!void {
    if (p.question != null) return;
    var m = try p.begin(.get_playback_latency);
    try m.number(p.stream orelse return);
    try m.append("T" ++ @as([8]u8, @splat(0)));
    p.question = p.serial;
    try m.finish();
}

/// Handles what the server has sent so far.
pub fn receive(p: *PulseAudio) Error!void {
    while (try p.read(linux.MSG.DONTWAIT)) {}
    while (try p.message()) |m| _ = try p.dispatch(m.command, m.serial, m.content);
}

/// Returns false when there is nothing to read.
fn read(p: *PulseAudio, flags: u32) Error!bool {
    try p.in.ensureUnusedCapacity(p.gpa, 4096);
    const space = p.in.unusedCapacitySlice();
    while (true) {
        const n = linux.recvfrom(p.handle(), space.ptr, space.len, flags, null, null);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) return error.SoundServerFailed;
                p.in.items.len += n;
                return true;
            },
            .INTR => {},
            .AGAIN => return false,
            else => return error.SoundServerFailed,
        }
    }
}

fn send(p: *PulseAudio, data: []const u8) Error!void {
    var sent: usize = 0;
    while (sent < data.len) {
        const n = linux.sendto(p.handle(), data[sent..].ptr, data.len - sent, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(n)) {
            .SUCCESS => sent += n,
            .INTR => {},
            else => return error.SoundServerFailed,
        }
    }
}

const Message = struct { command: Command, serial: u32, content: Reader };

/// Takes the next message. What it holds is valid until more is read.
fn message(p: *PulseAudio) Error!?Message {
    while (p.in.items.len >= 20) {
        const length = std.mem.readInt(u32, p.in.items[0..4], .big);
        if (length > 1 << 20) return error.SoundServerFailed;
        if (p.in.items.len < 20 + length) return null;
        const is_command = std.mem.readInt(u32, p.in.items[4..8], .big) == none;
        p.out.clearRetainingCapacity();
        try p.out.appendSlice(p.gpa, p.in.items[20..][0..length]);
        p.in.replaceRangeAssumeCapacity(0, 20 + length, &.{});
        if (!is_command) continue;
        var content: Reader = .{ .data = p.out.items };
        const command: Command = @fromBackingInt(try content.number());
        return .{ .command = command, .serial = try content.number(), .content = content };
    }
    return null;
}

fn dispatch(p: *PulseAudio, command: Command, serial: u32, content: Reader) Error!void {
    var m = content;
    switch (command) {
        .request => {
            const stream = try m.number();
            const size = try m.number();
            if (stream == p.stream) p.wanted += size;
        },
        .playback_stream_killed => if (try m.number() == p.stream) return error.SoundServerFailed,
        .reply => if (serial == p.question) {
            p.question = null;
            const delay = try m.long('U');
            _ = try m.long('U');
            const is_playing = try m.boolean();
            for (0..2) |_| _ = try m.long('T');
            _ = try m.long('r');
            const played: i64 = @bitCast(try m.long('r'));
            const late: i64 = @intCast(@min(delay, 10 * std.time.us_per_s));
            p.position = .{ .heard = @divTrunc(played, frame_size) - @divTrunc(late * rate, std.time.us_per_s), .is_playing = is_playing };
        },
        .fail => return error.SoundServerFailed,
        else => {},
    }
}

/// Sends a question and waits for its answer.
fn ask(p: *PulseAudio, m: Writer) Error!Reader {
    const serial = p.serial;
    try m.finish();
    while (true) {
        while (try p.message()) |answer| {
            if (answer.command == .reply and answer.serial == serial) return answer.content;
            try p.dispatch(answer.command, answer.serial, answer.content);
        }
        var fds = [_]posix.pollfd{.{ .fd = p.handle(), .events = posix.POLL.IN }};
        if ((posix.poll(&fds, 5000) catch 0) == 0) return error.SoundServerFailed;
        _ = try p.read(linux.MSG.DONTWAIT);
    }
}

fn begin(p: *PulseAudio, command: Command) Error!Writer {
    p.serial +%= 1;
    p.out.clearRetainingCapacity();
    try p.out.appendNTimes(p.gpa, 0, 20);
    const w: Writer = .{ .p = p };
    try w.number(@backingInt(command));
    try w.number(p.serial);
    return w;
}

const Writer = struct {
    p: *PulseAudio,

    fn append(w: Writer, data: []const u8) Error!void {
        try w.p.out.appendSlice(w.p.gpa, data);
    }

    fn word(w: Writer, value: u32) Error!void {
        try w.append(&std.mem.toBytes(std.mem.nativeToBig(u32, value)));
    }

    fn number(w: Writer, value: u32) Error!void {
        try w.append("L");
        try w.word(value);
    }

    fn boolean(w: Writer, value: bool) Error!void {
        try w.append(if (value) "1" else "0");
    }

    fn bytes(w: Writer, data: []const u8) Error!void {
        try w.append("x");
        try w.word(@intCast(data.len));
        try w.append(data);
    }

    fn properties(w: Writer, list: []const [2][:0]const u8) Error!void {
        try w.append("P");
        for (list) |entry| {
            try w.append("t");
            try w.append(entry[0][0 .. entry[0].len + 1]);
            try w.number(@intCast(entry[1].len + 1));
            try w.bytes(entry[1][0 .. entry[1].len + 1]);
        }
        try w.append("N");
    }

    fn finish(w: Writer) Error!void {
        const data = w.p.out.items;
        std.mem.writeInt(u32, data[0..4], @intCast(data.len - 20), .big);
        std.mem.writeInt(u32, data[4..8], none, .big);
        try w.p.send(data);
    }
};

const Reader = struct {
    data: []const u8,

    fn take(r: *Reader, count: usize) Error![]const u8 {
        if (r.data.len < count) return error.SoundServerFailed;
        defer r.data = r.data[count..];
        return r.data[0..count];
    }

    fn number(r: *Reader) Error!u32 {
        if ((try r.take(1))[0] != 'L') return error.SoundServerFailed;
        return std.mem.readInt(u32, (try r.take(4))[0..4], .big);
    }

    fn long(r: *Reader, tag: u8) Error!u64 {
        if ((try r.take(1))[0] != tag) return error.SoundServerFailed;
        return std.mem.readInt(u64, (try r.take(8))[0..8], .big);
    }

    fn boolean(r: *Reader) Error!bool {
        return (try r.take(1))[0] == '1';
    }
};
