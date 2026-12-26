const std = @import("std");
const Allocator = std.mem.Allocator;

const WebM = @import("WebM.zig");

const Track = @This();

pub const Coding = struct { codec: WebM.Codec = .other, config: []const u8 = &.{}, shift: i64 = 0 };

pub const Packet = struct {
    time: i64,
    end: i64,
    group: u32,
    is_key: bool,
    codec: WebM.Codec = .other,
    shift: i64 = 0,
    config_size: usize = 0,
    data: []const u8,
};

pub const Range = struct { start: i64, end: i64 };

pub const tolerance = 100 * std.time.ns_per_ms;

packets: std.ArrayList(Packet) = .empty,
size: usize = 0,
groups: u32 = 0,
last: ?i64 = null,
last_duration: i64 = 0,
needs_key: bool = true,

pub fn deinit(t: *Track, gpa: Allocator) void {
    t.clear(gpa);
    t.packets.deinit(gpa);
}

pub fn clear(t: *Track, gpa: Allocator) void {
    for (t.packets.items) |p| gpa.free(p.data);
    t.packets.clearRetainingCapacity();
    t.size = 0;
    t.interrupt();
}

pub fn interrupt(t: *Track) void {
    t.last = null;
    t.needs_key = true;
}

pub fn append(t: *Track, gpa: Allocator, time: i64, duration: ?i64, is_key: bool, coding: Coding, data: []const u8) Allocator.Error!void {
    if (t.last) |last| {
        if (time <= last or time - last > @max(2 * t.last_duration, tolerance)) t.interrupt();
    }
    if (t.needs_key and !is_key) return;
    const length = @max(1, duration orelse if (t.last) |last| time - last else if (t.last_duration > 0) t.last_duration else 33 * std.time.ns_per_ms);
    var first = t.after(time - 1);
    if (t.last) |last| {
        const previous = t.after(last - 1);
        if (previous < t.packets.items.len and t.packets.items[previous].time == last) {
            t.packets.items[previous].end = time;
            first = previous + 1;
        }
    } else if (first > 0) {
        const previous = &t.packets.items[first - 1];
        previous.end = @min(previous.end, time);
    }
    t.removeFrames(gpa, first, t.after(time + length - 1));

    try t.packets.ensureUnusedCapacity(gpa, 1);
    const config = if (is_key) coding.config else &.{};
    const copy = try std.mem.concat(gpa, u8, &.{ config, data });
    if (is_key) t.groups +%= 1;
    t.packets.insertAssumeCapacity(first, .{ .time = time, .end = time + length, .group = t.groups, .is_key = is_key, .codec = coding.codec, .shift = coding.shift, .config_size = config.len, .data = copy });
    t.size += copy.len;
    t.last = time;
    t.last_duration = length;
    t.needs_key = false;
}

fn removeFrames(t: *Track, gpa: Allocator, first: usize, end: usize) void {
    if (end <= first) return;
    var last = end;
    while (last < t.packets.items.len and !t.packets.items[last].is_key) last += 1;
    for (t.packets.items[first..last]) |p| {
        t.size -= p.data.len;
        gpa.free(p.data);
    }
    t.packets.replaceRangeAssumeCapacity(first, last - first, &.{});
}

pub fn remove(t: *Track, gpa: Allocator, start: i64, end: i64) void {
    const size = t.packets.items.len;
    t.removeFrames(gpa, t.after(start -| 1), t.after(end -| 1));
    if (t.packets.items.len != size) t.interrupt();
}

pub fn after(t: *const Track, time: i64) usize {
    var low: usize = 0;
    var high = t.packets.items.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (t.packets.items[middle].time > time) high = middle else low = middle + 1;
    }
    return low;
}

pub fn at(t: *const Track, time: i64) ?usize {
    const i = t.after(time);
    if (i > 0 and t.packets.items[i - 1].end + tolerance > time) return i - 1;
    return if (i < t.packets.items.len and t.packets.items[i].time - time <= tolerance) i else null;
}

pub fn keyOf(t: *const Track, index: usize) usize {
    var i = index;
    while (i > 0 and !t.packets.items[i].is_key) i -= 1;
    return i;
}

pub fn ranges(t: *const Track, arena: Allocator) Allocator.Error![]Range {
    var out: std.ArrayList(Range) = .empty;
    for (t.packets.items) |p| {
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (p.time - last.end <= tolerance) {
                last.end = @max(last.end, p.end);
                continue;
            }
        }
        try out.append(arena, .{ .start = p.time, .end = p.end });
    }
    return out.items;
}

const testing = std.testing;
const ms = std.time.ns_per_ms;

fn expectRanges(t: *const Track, wanted: []const [2]i64) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const found = try t.ranges(arena.allocator());
    try testing.expectEqual(wanted.len, found.len);
    for (wanted, found) |w, f| try testing.expectEqual(w, [2]i64{ @divExact(f.start, ms), @divExact(f.end, ms) });
}

test "frames replace those they overlap" {
    const gpa = testing.allocator;
    var t: Track = .{};
    defer t.deinit(gpa);
    try t.append(gpa, 0, null, false, .{}, "x");
    try testing.expectEqual(0, t.packets.items.len);
    for (0..20) |i| try t.append(gpa, @intCast(i * 40 * ms), null, i % 10 == 0, .{}, "abc");
    try expectRanges(&t, &.{.{ 0, 800 }});
    try testing.expectEqual(60, t.size);
    try testing.expectEqual(10, t.keyOf(13));

    t.interrupt();
    try t.append(gpa, 200 * ms, 40 * ms, true, .{}, "new");
    try expectRanges(&t, &.{ .{ 0, 240 }, .{ 400, 800 } });
    try testing.expectEqual(5, t.at(210 * ms).?);

    t.remove(gpa, 80 * ms, 220 * ms);
    try expectRanges(&t, &.{ .{ 0, 80 }, .{ 400, 800 } });
    try testing.expectEqual(36, t.size);
    try testing.expectEqual(null, t.at(200 * ms));
}
