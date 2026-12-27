const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("../Page.zig");
const Cascade = @import("../css/cascade.zig");
const js = @import("../js/js.zig");
const svg = @import("../image/svg.zig");
const Player = @import("../media/Player.zig");
const Track = @import("../media/Track.zig");
const Mp4 = @import("../media/Mp4.zig");
const WebM = @import("../media/WebM.zig");
const b = @import("bind.zig");
const Engine = @import("Engine.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;
const HostClass = js.object.HostClass;

const Demuxer = union(enum) {
    webm: WebM,
    mp4: Mp4,

    const DemuxError = WebM.Error || Mp4.Error;

    fn deinit(d: *Demuxer, gpa: Allocator) void {
        switch (d.*) {
            inline else => |*x| x.deinit(gpa),
        }
    }

    fn abort(d: *Demuxer) void {
        switch (d.*) {
            inline else => |*x| x.abort(),
        }
    }

    fn push(d: *Demuxer, gpa: Allocator, data: []const u8) Allocator.Error!void {
        switch (d.*) {
            inline else => |*x| try x.push(gpa, data),
        }
    }

    fn next(d: *Demuxer, gpa: Allocator) DemuxError!?WebM.Event {
        return switch (d.*) {
            .webm => |*w| try w.next(),
            .mp4 => |*m| try m.next(gpa),
        };
    }
};

const patience = 3000;

const Buffer = struct {
    demuxer: Demuxer = .{ .webm = .{} },
    info: ?WebM.Info = null,
    numbers: [2]?u64 = .{ null, null },
    has_video: bool = false,
    has_audio: bool = false,
    is_removed: bool = false,
};

pub const Media = struct {
    page: *Page,
    node: *Node,
    object: *Object,
    player: *Player,
    buffers: std.ArrayList(Buffer) = .empty,
    due: ?f64 = null,
    limit: ?i64 = null,
    size: [2]u32 = .{ 0, 0 },
    known_duration: u64 = 0,
    touched: f64 = -std.math.inf(f64),
    has_controls: bool = false,
    loaded: Value = .undefined,

    pub fn deinit(m: *Media) void {
        m.player.destroy();
        m.clearBuffers();
        m.buffers.deinit(m.page.gpa);
    }

    fn clearBuffers(m: *Media) void {
        for (m.buffers.items) |*x| x.demuxer.deinit(m.page.gpa);
        m.buffers.clearRetainingCapacity();
    }

    pub fn stop(m: *Media) void {
        m.player.stop();
        m.clearBuffers();
        m.due = null;
        m.limit = null;
        m.loaded = .undefined;
        m.page.needs_paint = true;
    }

    pub fn showsControls(m: *const Media) bool {
        return m.node.attr("controls") != null and (!m.player.running or m.page.engine.now() - m.touched < patience);
    }

    fn tracks(m: *Media, x: *const Buffer) [2]?*Track {
        return .{ if (x.has_video) &m.player.video else null, if (x.has_audio) &m.player.audio else null };
    }

    fn describe(m: *Media, size: [2]u32) void {
        m.size = size;
        if (!m.node.isConnected()) return;
        Cascade.markLayout(m.node);
        m.page.needs_layout = true;
    }

    fn append(m: *Media, x: *Buffer, data: []const u8, offset: i64, start: i64, end: i64) Demuxer.DemuxError!bool {
        const gpa = m.page.gpa;
        const p = m.player;
        try x.demuxer.push(gpa, data);
        var described = false;
        p.beginChange();
        defer {
            p.endChange();
            if (described) {
                if (x.has_video) p.startVideo();
                if (x.has_audio) p.startAudio();
            }
        }
        while (try x.demuxer.next(gpa)) |event| switch (event) {
            .info => |info| {
                if (info.count == 0) return error.UnsupportedWebM;
                if (info.duration) |d| m.known_duration = d;
                x.numbers = .{ null, null };
                for (info.all()) |t| {
                    const number = &x.numbers[@intFromBool(t.is_audio)];
                    if (!t.is_audio and number.* == null and t.width > 0 and t.height > 0) m.describe(.{ t.width, t.height });
                    if (t.codec == .other or number.* != null) continue;
                    number.* = t.number;
                    if (t.is_audio) p.audio_delay = @intCast(@min(t.delay, std.time.ns_per_s));
                }
                if (x.numbers[0] == null and x.numbers[1] == null) return error.UnsupportedWebM;
                x.has_video = x.numbers[0] != null;
                x.has_audio = x.numbers[1] != null;
                for (m.tracks(x)) |track| if (track) |t| t.interrupt();
                x.info = info;
                described = true;
            },
            .packet => |packet| {
                const info = x.info orelse continue;
                const t = for (info.all()) |*t| {
                    if (t.number == packet.track) break t;
                } else continue;
                if (x.numbers[@intFromBool(t.is_audio)] != t.number) continue;
                const track = if (t.is_audio) &p.audio else &p.video;
                const time = packet.time +| offset;
                if (time < start or time >= end) {
                    track.interrupt();
                    continue;
                }
                const duration: ?i64 = if (packet.duration) |d| @intCast(@min(d, 60 * std.time.ns_per_s)) else if (t.duration > 0) @intCast(@min(t.duration, 60 * std.time.ns_per_s)) else null;
                try track.append(gpa, time, duration, packet.is_key, .{ .codec = t.codec, .config = t.config, .shift = packet.shift }, packet.data);
            },
        };
        return described;
    }
};

const media_class: HostClass = .{ .name = "Media", .trace = trace };

fn trace(o: *Object, h: *js.Heap) void {
    const m: *Media = @ptrCast(@alignCast(o.data.host.ptr orelse return));
    if (m.page.window) |w| h.markCell(w);
    h.mark(m.loaded);
}

pub fn of(n: *const Node) ?*Media {
    return @ptrCast(@alignCast((n.state orelse return null).media orelse return null));
}

pub fn frameOf(n: *const Node) ?*const Player.Frame {
    const m = of(n) orelse return null;
    return if (m.player.shown) |s| s.frame else null;
}

pub fn naturalSize(n: *const Node) svg.Size {
    const size = if (of(n)) |m| m.size else .{ 0, 0 };
    if (size[0] == 0) return .{ .width = 300, .height = 150, .ratio = 2 };
    const width: f32 = @floatFromInt(size[0]);
    const height: f32 = @floatFromInt(size[1]);
    return .{ .width = width, .height = height, .ratio = width / height };
}

pub fn startLoading(page: *Page, node: *Node, restart: bool) Error!void {
    if (!node.document.has_view) return;
    const vm = page.engine.vm;
    _ = try page.engine.callback(try vm.getNamed(page.prelude, "loadMedia"), .undefined, &.{ try b.wrap(node), .boolean(restart) });
}

pub fn control(page: *Page, node: *Node, action: []const u8, amount: f64) Error!void {
    const vm = page.engine.vm;
    if (of(node)) |m| m.touched = page.engine.now();
    _ = try page.engine.callback(try vm.getNamed(page.prelude, "controlMedia"), .undefined, &.{ try b.wrap(node), try vm.newString(action), .number(amount) });
}

pub fn update(e: *Engine) Error!void {
    var i: usize = 0;
    while (i < e.pages.items.len) : (i += 1) {
        const page = e.pages.items[i];
        var n: usize = 0;
        while (n < page.players.items.len and !page.detached) : (n += 1) {
            const m = page.players.items[n];
            const p = m.player;
            if (p.advance()) {
                const frame = p.shown.?.frame;
                if (m.size[0] != frame.width or m.size[1] != frame.height) {
                    m.size = .{ frame.width, frame.height };
                    m.due = 0;
                    if (m.node.isConnected()) {
                        Cascade.markLayout(m.node);
                        page.needs_layout = true;
                    }
                }
                var top = page;
                while (top.parent) |parent| top = parent;
                top.has_new_frame = true;
            }
            const shows_controls = m.showsControls();
            if (shows_controls != m.has_controls) {
                m.has_controls = shows_controls;
                var top = page;
                while (top.parent) |parent| top = parent;
                top.needs_paint = true;
            }
            const has_news = p.news.swap(false, .acquire);
            const is_over = if (m.limit) |limit| p.time() >= limit else false;
            const is_due = if (m.due) |due| e.now() >= due else false;
            if (!has_news and !is_over and !is_due) continue;
            m.due = null;
            if (is_over) m.limit = null;
            e.enter(page);
            _ = try e.callback(try e.vm.getNamed(page.prelude, "updateMedia"), .undefined, &.{try b.wrap(m.node)});
        }
    }
}

pub fn nextUpdate(e: *const Engine) ?f64 {
    var at: ?f64 = null;
    for (e.pages.items) |page| for (page.players.items) |m| {
        if (page.detached) continue;
        if (m.due) |due| at = @min(at orelse due, due);
        if (m.has_controls and m.player.running) at = @min(at orelse m.touched + patience, m.touched + patience);
        if (m.player.delay()) |ns| {
            const t = e.now() + @as(f64, @floatFromInt(ns)) / 1e6;
            at = @min(at orelse t, t);
        }
    };
    return at;
}

fn this(vm: *Vm, c: *const Call) Error!*Media {
    return @ptrCast(@alignCast(b.hostPointer(c.this, &media_class) orelse return vm.throwType("Illegal invocation", .{})));
}

fn bufferOf(vm: *Vm, c: *const Call) Error!?*Buffer {
    const m = try this(vm, c);
    const i = try vm.toNumber(c.arg(0));
    if (!(i >= 0 and i < @as(f64, @floatFromInt(m.buffers.items.len)))) return null;
    const x = &m.buffers.items[@intFromFloat(i)];
    return if (x.is_removed) null else x;
}

fn timeArg(vm: *Vm, c: *const Call, i: usize) Error!i64 {
    const s = try vm.toNumber(c.arg(i));
    if (std.math.isNan(s)) return 0;
    if (@abs(s) > 1e8) return if (s > 0) std.math.maxInt(i64) else std.math.minInt(i64);
    return @intFromFloat(@round(s * 1e9));
}

fn seconds(t: i64) Value {
    return .number(@as(f64, @floatFromInt(@divTrunc(t, 1000))) / 1e6);
}

pub fn create(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.argNode(vm, c, 0);
    if (of(n)) |m| return .object(m.object);
    const page = b.pageOfNode(n);
    const e = page.engine;
    const o = try vm.newObjectWith(null, .platform);
    const m = try page.arena.allocator().create(Media);
    m.* = .{ .page = page, .node = n, .object = o, .player = try .create(page.gpa, e.io, e.wake, e.sound) };
    errdefer m.player.destroy();
    const state = try n.ensureState();
    try page.players.append(page.arena.allocator(), m);
    state.media = m;
    o.data = .{ .host = .{ .class = &media_class, .ptr = m } };
    for ([_]struct { []const u8, @import("../js/function.zig").NativeFn }{
        .{ "reset", reset },         .{ "load", load },      .{ "addBuffer", addBuffer },   .{ "removeBuffer", removeBuffer },
        .{ "append", append },       .{ "info", getInfo },   .{ "ranges", ranges },         .{ "size", getSize },
        .{ "remove", remove },       .{ "abort", abort },    .{ "changeType", changeType }, .{ "setComplete", setComplete },
        .{ "time", getTime },        .{ "seek", seek },      .{ "run", run },               .{ "setRate", setRate },
        .{ "setVolume", setVolume }, .{ "state", getState }, .{ "wakeIn", wakeIn },
    }) |entry| {
        const key = try vm.keyFrom(entry[0]);
        try vm.define(o, key, .object(try vm.newNative(key, entry[1], .{})), .method);
    }
    return .object(o);
}

fn reset(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    m.stop();
    m.size = .{ 0, 0 };
    m.known_duration = 0;
    if (m.node.isConnected()) {
        Cascade.markLayout(m.node);
        m.page.needs_layout = true;
    }
    return .undefined;
}

fn load(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const url = try b.string(vm, c.arg(0));
    m.loaded = c.arg(1);
    if (!@import("../net.zig").mayAccess(m.page.ownUrl(), url)) {
        try m.page.engine.queueCallback(m.page, m.loaded, .false);
        return .undefined;
    }
    _ = try m.page.engine.fetch(.{ .url = url, .destination = if (m.node.isTag(.audio)) .audio else .video }, .{ .page = m.page, .context = m, .notify = received }, false);
    return .undefined;
}

fn received(context: *anyopaque, r: *Engine.Resource) Error!void {
    const m: *Media = @ptrCast(@alignCast(context));
    const f = m.loaded;
    if (!f.isObject()) return;
    m.loaded = .undefined;
    const body = r.body();
    try m.buffers.append(m.page.gpa, .{
        .demuxer = if (Mp4.sniff(body)) .{ .mp4 = .{ .complete = true } } else .{ .webm = .{} },
    });
    const is_playable = m.append(&m.buffers.items[m.buffers.items.len - 1], body, 0, std.math.minInt(i64), std.math.maxInt(i64)) catch |err| switch (err) {
        error.OutOfMemory => |x| return x,
        else => false,
    };
    m.player.beginChange();
    m.player.is_complete = true;
    m.player.endChange();
    _ = try m.page.engine.callback(f, .undefined, &.{ .boolean(is_playable), try m.page.engine.vm.newString(r.url()) });
}

fn addBuffer(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const is_mp4 = c.args.len > 0 and std.mem.eql(u8, try b.string(vm, c.arg(0)), "mp4");
    try m.buffers.append(m.page.gpa, .{ .demuxer = if (is_mp4) .{ .mp4 = .{} } else .{ .webm = .{} } });
    return .int(@intCast(m.buffers.items.len - 1));
}

fn removeBuffer(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const x = try bufferOf(vm, c) orelse return .undefined;
    m.player.beginChange();
    defer m.player.endChange();
    for (m.tracks(x)) |track| if (track) |t| t.clear(m.page.gpa);
    x.demuxer.deinit(m.page.gpa);
    x.* = .{ .is_removed = true };
    return .undefined;
}

fn append(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const x = try bufferOf(vm, c) orelse return .null;
    const data = js.typed_array.bytesOf(c.arg(1)) orelse return vm.throwType("parameter 1 is not of type 'BufferSource'.", .{});
    const described = m.append(x, data, try timeArg(vm, c, 2), try timeArg(vm, c, 3), try timeArg(vm, c, 4)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return .null,
    };
    return .boolean(described);
}

fn getInfo(vm: *Vm, c: *const Call) Error!Value {
    const x = try bufferOf(vm, c) orelse return .null;
    const info = x.info orelse return .null;
    var size: [2]u32 = .{ 0, 0 };
    for (info.all()) |t| if (!t.is_audio and x.numbers[0] == t.number) {
        size = .{ t.width, t.height };
    };
    const duration: f64 = if (info.duration) |d| @as(f64, @floatFromInt(d)) / 1e9 else std.math.nan(f64);
    return .object(try vm.newArray(&.{ .number(duration), .boolean(x.has_video), .boolean(x.has_audio), .number(size[0]), .number(size[1]) }));
}

fn ranges(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const a = b.scratch(vm);
    var found: ?[]Track.Range = null;
    var last: i64 = 0;
    for ([_]*Track{ &m.player.video, &m.player.audio }) |t| {
        if (t.packets.getLastOrNull()) |p| last = @max(last, p.end);
    }
    const one = try bufferOf(vm, c);
    for (m.buffers.items) |*x| {
        if (x.is_removed or one != null and x != one) continue;
        if (one == null and x.info == null) return .object(try vm.newArray(&.{}));
        for (m.tracks(x)) |track| {
            const list = try (track orelse continue).ranges(a);
            if (m.player.is_complete and list.len > 0) list[list.len - 1].end = last;
            found = if (found) |other| try intersect(a, other, list) else list;
        }
    }
    const list = found orelse &.{};
    const out = try a.alloc(Value, 2 * list.len);
    for (list, 0..) |r, i| {
        out[2 * i] = seconds(r.start);
        out[2 * i + 1] = seconds(r.end);
    }
    return .object(try vm.newArray(out));
}

fn intersect(a: Allocator, x: []const Track.Range, y: []const Track.Range) Allocator.Error![]Track.Range {
    var out: std.ArrayList(Track.Range) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        const start = @max(x[i].start, y[j].start);
        const end = @min(x[i].end, y[j].end);
        if (start < end) try out.append(a, .{ .start = start, .end = end });
        if (x[i].end < y[j].end) i += 1 else j += 1;
    }
    return out.items;
}

test intersect {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const x = [_]Track.Range{ .{ .start = 0, .end = 10 }, .{ .start = 20, .end = 30 } };
    const y = [_]Track.Range{ .{ .start = 5, .end = 25 }, .{ .start = 28, .end = 40 } };
    const found = try intersect(arena.allocator(), &x, &y);
    try std.testing.expectEqualDeep(&[_]Track.Range{ .{ .start = 5, .end = 10 }, .{ .start = 20, .end = 25 }, .{ .start = 28, .end = 30 } }, found);
}

fn getSize(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    var size: usize = 0;
    if (try bufferOf(vm, c)) |x| for (m.tracks(x)) |track| if (track) |t| {
        size += t.size;
    };
    return .number(@floatFromInt(size));
}

fn remove(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const x = try bufferOf(vm, c) orelse return .undefined;
    const start = try timeArg(vm, c, 1);
    const end = try timeArg(vm, c, 2);
    m.player.beginChange();
    defer m.player.endChange();
    for (m.tracks(x)) |track| if (track) |t| t.remove(m.page.gpa, start, end);
    return .undefined;
}

fn abort(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const x = try bufferOf(vm, c) orelse return .undefined;
    x.demuxer.abort();
    for (m.tracks(x)) |track| if (track) |t| t.interrupt();
    return .undefined;
}

fn changeType(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const x = try bufferOf(vm, c) orelse return .undefined;
    const is_mp4 = c.args.len > 1 and std.mem.eql(u8, try b.string(vm, c.arg(1)), "mp4");
    x.demuxer.deinit(m.page.gpa);
    x.demuxer = if (is_mp4) .{ .mp4 = .{} } else .{ .webm = .{} };
    for (m.tracks(x)) |track| if (track) |t| t.interrupt();
    return .undefined;
}

fn setComplete(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    m.player.beginChange();
    defer m.player.endChange();
    m.player.is_complete = c.arg(0).truthy();
    return .undefined;
}

fn getTime(vm: *Vm, c: *const Call) Error!Value {
    return seconds((try this(vm, c)).player.time());
}

fn seek(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    m.limit = null;
    m.player.seek(try timeArg(vm, c, 0));
    return .undefined;
}

fn run(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const running = c.arg(0).truthy();
    const limit = try timeArg(vm, c, 1);
    m.limit = if (running) limit else null;
    m.player.setRunning(running, limit);
    return .undefined;
}

fn setRate(vm: *Vm, c: *const Call) Error!Value {
    (try this(vm, c)).player.setRate(std.math.clamp(try vm.toNumber(c.arg(0)), 0.0625, 16));
    return .undefined;
}

fn setVolume(vm: *Vm, c: *const Call) Error!Value {
    (try this(vm, c)).player.setVolume(std.math.clamp(try b.float(vm, c.arg(0)), 0, 1));
    return .undefined;
}

fn getState(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const p = m.player;
    return .object(try vm.newArray(&.{ .boolean(p.hasPicture()), .number(m.size[0]), .number(m.size[1]), .number(p.total), .number(p.dropped), .boolean(p.failed) }));
}

fn wakeIn(vm: *Vm, c: *const Call) Error!Value {
    const m = try this(vm, c);
    const at = m.page.engine.now() + try b.float(vm, c.arg(0));
    m.due = @min(m.due orelse at, at);
    return .undefined;
}
