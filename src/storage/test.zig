const std = @import("std");
const platform = @import("../platform.zig");
const Store = @import("Store.zig");
const journal = @import("journal.zig");
const gpa = std.testing.allocator;
const io = platform.testing_io;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buffer);
        return .{ .tmp = tmp, .path = try gpa.dupe(u8, buffer[0..n]) };
    }

    fn deinit(f: *Fixture) void {
        gpa.free(f.path);
        f.tmp.cleanup();
    }

    fn open(f: *Fixture) !*Store {
        const s = try gpa.create(Store);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .io = io };
        try s.start(f.path);
        return s;
    }
};

fn close(s: *Store) void {
    s.deinit();
    gpa.destroy(s);
}

fn put(s: *Store, origin: []const u8, area: []const u8, key: []const u8, value: []const u8) !void {
    const log = try s.logOf(try s.siteOf(origin, false), area);
    _ = try s.append(log, &.{.{ .key = key, .value = value }}, false);
}

fn expect(s: *Store, origin: []const u8, area: []const u8, key: []const u8, wanted: ?[]const u8) !void {
    const log = try s.logOf(try s.siteOf(origin, false), area);
    const got = try s.read(log, gpa, key);
    defer if (got) |x| gpa.free(x);
    if (wanted) |w| try std.testing.expectEqualStrings(w, got orelse return error.Missing) else try std.testing.expect(got == null);
}

fn fileOf(f: *Fixture, origin: []const u8, name: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(origin, &digest, .{});
    return std.fmt.allocPrint(gpa, "{s}/sites/{x}/{s}", .{ f.path, digest[0..16], name });
}

test "site data survives a restart, privately and by origin" {
    var f: Fixture = try .init();
    defer f.deinit();
    {
        const s = try f.open();
        defer close(s);
        try put(s, "https://a.example", "local", "k", "one");
        try put(s, "https://a.example", "local", "k", "two");
        try put(s, "https://a.example", "local", "gone", "x");
        const log = try s.logOf(try s.siteOf("https://a.example", false), "local");
        _ = try s.append(log, &.{.{ .kind = .delete, .key = "gone" }}, true);
        try put(s, "https://a.example", "db:../../etc/passwd", "k", "three");
        try expect(s, "https://b.example", "local", "k", null);
    }
    const s = try f.open();
    defer close(s);
    try expect(s, "https://a.example", "local", "k", "two");
    try expect(s, "https://a.example", "local", "gone", null);
    try expect(s, "https://b.example", "local", "k", null);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const names = try s.databases(try s.siteOf("https://a.example", false), arena.allocator());
    try std.testing.expectEqual(1, names.len);
    try std.testing.expectEqualStrings("../../etc/passwd", names[0]);

    const path = try fileOf(&f, "https://a.example", "local");
    defer gpa.free(path);
    const cwd = std.Io.Dir.cwd();
    if (!platform.is_windows) try std.testing.expectEqual(0o600, (try cwd.statFile(io, path, .{})).permissions.toMode() & 0o777);
    if (!platform.is_windows) try std.testing.expectEqual(0o700, (try cwd.statFile(io, std.fs.path.dirname(path).?, .{})).permissions.toMode() & 0o777);
}

test "a second browser reads a site's data but leaves it alone" {
    var f: Fixture = try .init();
    defer f.deinit();
    const one = try f.open();
    try put(one, "o", "local", "k", "first");
    one.drain();
    const two = try f.open();
    try expect(two, "o", "local", "k", "first");
    try put(two, "o", "local", "k", "second");
    for (0..40) |_| try put(one, "o", "local", "big", &@as([60000]u8, @splat('x')));
    one.drain();
    try expect(two, "o", "local", "k", null);
    try put(two, "other", "local", "k", "mine");
    close(two);
    close(one);
    const s = try f.open();
    defer close(s);
    try expect(s, "o", "local", "k", "first");
    try expect(s, "other", "local", "k", "mine");
}

fn age(f: *Fixture, origin: []const u8) !void {
    const path = try fileOf(f, origin, "lock");
    defer gpa.free(path);
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const past: std.Io.Timestamp = .{ .nanoseconds = (try file.stat(io)).mtime.nanoseconds - std.time.ns_per_hour };
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = past } });
}

test "quotas are kept and old sites make room" {
    var f: Fixture = try .init();
    defer f.deinit();
    const page = &@as([50000]u8, @splat('y'));
    {
        const s = try f.open();
        defer close(s);
        s.limits = .{ .site = 200_000, .total = 500_000 };
        for ([_][]const u8{ "1", "2", "3" }) |k| try put(s, "old", "local", k, page);
        try std.testing.expectError(error.QuotaExceeded, put(s, "old", "local", "4", page));
        try put(s, "old", "local", "3", page);
    }
    try age(&f, "old");
    {
        const s = try f.open();
        defer close(s);
        for ([_][]const u8{ "1", "2", "3" }) |k| try put(s, "newer", "local", k, page);
    }
    {
        const s = try f.open();
        defer close(s);
        s.limits = .{ .site = 400_000, .total = 400_000 };
        for ([_][]const u8{ "1", "2", "3" }) |k| try put(s, "newest", "local", k, page);
        s.drain();
    }
    const s = try f.open();
    defer close(s);
    try expect(s, "old", "local", "1", null);
    try expect(s, "newer", "local", "1", page);
    try expect(s, "newest", "local", "3", page);
}

test "files stay small and right when values are written again and again" {
    var f: Fixture = try .init();
    defer f.deinit();
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    var model: [64]?u32 = @splat(null);
    for (0..4) |_| {
        const s = try f.open();
        defer close(s);
        const log = try s.logOf(try s.siteOf("o", false), "caches");
        for (0..1500) |i| {
            const k = r.uintLessThan(u8, 64);
            const key = [_]u8{ k >> 3, k };
            if (r.uintLessThan(u8, 40) == 0) {
                _ = try s.append(log, &.{.{ .kind = .delete_prefix, .key = &.{k >> 3} }}, false);
                for (0..8) |j| model[(k & 0x38) | j] = null;
            } else {
                var value: [2000]u8 = @splat(@truncate(i));
                std.mem.writeInt(u32, value[0..4], @intCast(i), .little);
                _ = try s.append(log, &.{.{ .key = &key, .value = &value }}, false);
                model[k] = @intCast(i);
            }
            const probe = r.uintLessThan(u8, 64);
            const got = try s.read(log, gpa, &.{ probe >> 3, probe });
            defer if (got) |x| gpa.free(x);
            try std.testing.expectEqual(model[probe], if (got) |x| std.mem.readInt(u32, x[0..4], .little) else null);
        }
        s.drain();
        try std.testing.expect(log.end < 2 * log.live + (300 << 10));
    }
}

test "damaged files lose no more than the damage and never fail" {
    var f: Fixture = try .init();
    defer f.deinit();
    {
        const s = try f.open();
        defer close(s);
        for (0..20) |i| try put(s, "o", "local", &.{@intCast(i)}, &.{ @intCast(i), 7, 7 });
    }
    const path = try fileOf(&f, "o", "local");
    defer gpa.free(path);
    const cwd = std.Io.Dir.cwd();
    const good = try cwd.readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(good);
    var random: std.Random.DefaultPrng = .init(9);
    const r = random.random();
    for (0..600) |round| {
        const bytes = try gpa.dupe(u8, good);
        defer gpa.free(bytes);
        var end = bytes.len;
        if (round % 3 == 0) end = r.uintLessThan(usize, bytes.len) else for (0..1 + r.uintLessThan(usize, 4)) |_| {
            bytes[r.uintLessThan(usize, bytes.len)] = r.int(u8);
        }
        try cwd.writeFile(io, .{ .sub_path = path, .data = bytes[0..end] });
        const same = std.mem.findDiff(u8, good, bytes[0..end]) orelse good.len;
        {
            const s = try f.open();
            defer close(s);
            const log = try s.logOf(try s.siteOf("o", false), "local");
            const count = log.index.count();
            const record = journal.record_header + 13 + 1 + 3;
            try std.testing.expect(count >= (same -| (good.len - 20 * record)) / record);
            for (0..count) |i| try expect(s, "o", "local", &.{@intCast(i)}, &.{ @intCast(i), 7, 7 });
            try put(s, "o", "local", "after", "fine");
        }
        const s = try f.open();
        defer close(s);
        try expect(s, "o", "local", "after", "fine");
    }
}
