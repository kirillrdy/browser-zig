const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const journal = @import("journal.zig");
pub const Op = journal.Op;

const Store = @This();

gpa: Allocator,
io: Io,
root: ?Io.Dir = null,
wake: ?std.posix.fd_t = null,
limits: Limits = .{},
mutex: Io.Mutex = .init,
changed: Io.Condition = .init,
sites: std.StringHashMapUnmanaged(*Site) = .empty,
jobs: std.ArrayList(Job) = .empty,
queued: usize = 0,
compacting: bool = false,
finished: std.ArrayList(Result) = .empty,
writer: ?Io.Future(void) = null,
closing: bool = false,
elsewhere: u64 = 0,
next_ticket: u32 = 1,
secret: u64 = 0,

pub const Limits = struct { site: u64 = 1 << 30, total: u64 = 4 << 30, queue: usize = 64 << 20 };
pub const Result = struct { ticket: u32, ok: bool, to: ?*anyopaque = null };
pub const Options = struct { must_sync: bool = false, generation: ?u32 = null, to: ?*anyopaque = null };
pub const Usage = struct { databases: u64 = 0, caches: u64 = 0, workers: u64 = 0, local: u64 = 0 };
pub const Status = union(enum) { saved, pending: u32 };

const magic = "bzsite01";
const private_file: Io.File.Permissions = .fromMode(0o600);
const private_dir: Io.Dir.Permissions = .fromMode(0o700);
const entry_cost = 32;
const slack = 256 << 10;
const max_padding = 14 << 20;

pub const Site = struct {
    origin: []const u8,
    name: [32]u8,
    lock: ?Io.File = null,
    can_save: bool = true,
    logs: std.StringHashMapUnmanaged(*Log) = .empty,
    closed: std.StringHashMapUnmanaged(u64) = .empty,
};

pub const Log = struct {
    site: *Site,
    area: []const u8,
    path: []const u8,
    index: std.StringHashMapUnmanaged(Entry) = .empty,
    end: u64 = 0,
    used: u64 = 0,
    live: u64 = 0,
    pending: u32 = 0,
    generation: u32 = 0,
    snapshot: ?Io.File = null,
    keeps_values: bool,
};

const Entry = struct {
    size: u32,
    padding: u32,
    place: union(enum) { disk: u64, queued: struct { batch: *Batch, at: usize }, memory: []const u8, dropped },

    fn cost(e: Entry, key: []const u8) u64 {
        return entry_cost + key.len + @as(u64, e.size) + e.padding;
    }

    fn stored(e: Entry, key: []const u8) u64 {
        return journal.opSize(.{ .key = key }) + e.size;
    }
};

const Batch = struct {
    log: *Log,
    bytes: []const u8,
    before: std.ArrayList(Before) = .empty,
    ticket: u32,
    must_sync: bool,
    to: ?*anyopaque,

    const Before = struct { key: []const u8, entry: ?Entry };
};

const Job = union(enum) { write: *Batch, survey };

pub fn start(s: *Store, path: []const u8) !void {
    const io = s.io;
    var parent = try Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = private_dir, .open_options = .{ .iterate = true } });
    defer parent.close(io);
    parent.setPermissions(io, private_dir) catch {};
    var root = try parent.createDirPathOpen(io, "sites", .{ .permissions = private_dir, .open_options = .{ .iterate = true } });
    errdefer root.close(io);
    io.random(std.mem.asBytes(&s.secret));
    try s.jobs.append(s.gpa, .survey);
    s.root = root;
    s.writer = io.concurrent(write, .{s}) catch |err| {
        s.root = null;
        return err;
    };
}

pub fn deinit(s: *Store) void {
    const io = s.io;
    if (s.writer) |*w| {
        s.mutex.lockUncancelable(io);
        s.closing = true;
        s.changed.broadcast(io);
        s.mutex.unlock(io);
        w.await(io);
    }
    var sites = s.sites.valueIterator();
    while (sites.next()) |site| s.destroySite(site.*);
    s.sites.deinit(s.gpa);
    s.jobs.deinit(s.gpa);
    s.finished.deinit(s.gpa);
    if (s.root) |d| d.close(io);
}

fn destroySite(s: *Store, site: *Site) void {
    var logs = site.logs.valueIterator();
    while (logs.next()) |l| {
        const log = l.*;
        s.empty(log);
        log.index.deinit(s.gpa);
        if (log.snapshot) |f| f.close(s.io);
        s.gpa.free(log.area);
        s.gpa.free(log.path);
        s.gpa.destroy(log);
    }
    site.logs.deinit(s.gpa);
    var names = site.closed.keyIterator();
    while (names.next()) |n| s.gpa.free(n.*);
    site.closed.deinit(s.gpa);
    if (site.lock) |f| f.close(s.io);
    s.gpa.free(site.origin);
    s.gpa.destroy(site);
}

fn empty(s: *Store, log: *Log) void {
    var it = log.index.iterator();
    while (it.next()) |x| {
        s.forget(x.value_ptr.*);
        s.gpa.free(x.key_ptr.*);
    }
    log.index.clearRetainingCapacity();
    log.used = 0;
    log.live = 0;
}

fn forget(s: *Store, entry: Entry) void {
    if (entry.place == .memory) s.gpa.free(entry.place.memory);
}

fn hashed(text: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return std.fmt.bytesToHex(digest[0..16].*, .lower);
}

pub fn siteOf(s: *Store, origin: []const u8, is_private: bool) Allocator.Error!*Site {
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    if (s.sites.get(origin)) |site| return site;
    const site = try s.gpa.create(Site);
    errdefer s.gpa.destroy(site);
    site.* = .{ .origin = try s.gpa.dupe(u8, origin), .name = hashed(origin), .can_save = s.root != null and !is_private };
    errdefer s.gpa.free(site.origin);
    try s.sites.put(s.gpa, site.origin, site);
    if (site.can_save) s.openSite(site) catch |err| switch (err) {
        error.FileNotFound => {},
        error.OutOfMemory => return error.OutOfMemory,
        else => site.can_save = false,
    };
    return site;
}

fn openSite(s: *Store, site: *Site) !void {
    const root = s.root.?;
    var dir = try root.openDir(s.io, &site.name, .{ .iterate = true });
    defer dir.close(s.io);
    site.lock = lockIn(s.io, dir) catch null;
    site.can_save = site.lock != null;
    if (site.lock) |f| f.setTimestampsNow(s.io) catch {};
    var it = dir.iterate();
    while (try it.next(s.io)) |x| {
        if (x.kind != .file or std.mem.eql(u8, x.name, "lock")) continue;
        const stat = dir.statFile(s.io, x.name, .{}) catch continue;
        const name = try s.gpa.dupe(u8, x.name);
        errdefer s.gpa.free(name);
        try site.closed.put(s.gpa, name, stat.size);
        if (site.can_save) s.elsewhere -|= stat.size;
    }
}

fn lockIn(io: Io, dir: Io.Dir) !Io.File {
    for (0..4) |_| {
        const file = try dir.createFile(io, "lock", .{ .truncate = false, .read = true, .lock = .exclusive, .lock_nonblocking = true, .permissions = private_file });
        const stat = file.stat(io) catch |err| {
            file.close(io);
            return err;
        };
        if (stat.nlink > 0) return file;
        file.close(io);
    }
    return error.WouldBlock;
}

fn claim(s: *Store, site: *Site) void {
    if (site.lock != null or !site.can_save) return;
    site.can_save = false;
    var dir = s.root.?.createDirPathOpen(s.io, &site.name, .{ .permissions = private_dir, .open_options = .{ .iterate = true } }) catch return;
    defer dir.close(s.io);
    const lock = lockIn(s.io, dir) catch return;
    var it = dir.iterate();
    const is_new = while (it.next(s.io) catch null) |x| {
        if (!std.mem.eql(u8, x.name, "lock")) break false;
    } else true;
    if (!is_new) return lock.close(s.io);
    site.lock = lock;
    site.can_save = true;
}

fn fileName(gpa: Allocator, area: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, area, "db:")) return gpa.dupe(u8, area);
    return std.mem.concat(gpa, u8, &.{ "db-", &hashed(area) });
}

pub fn logOf(s: *Store, site: *Site, area: []const u8) Allocator.Error!*Log {
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    if (site.logs.get(area)) |log| return log;
    const name = try fileName(s.gpa, area);
    defer s.gpa.free(name);
    const log = try s.gpa.create(Log);
    errdefer s.gpa.destroy(log);
    log.* = .{ .site = site, .area = try s.gpa.dupe(u8, area), .path = undefined, .keeps_values = std.mem.eql(u8, area, "caches") or std.mem.startsWith(u8, area, "db:") };
    errdefer s.gpa.free(log.area);
    log.path = try std.mem.concat(s.gpa, u8, &.{ &site.name, "/", name });
    errdefer s.gpa.free(log.path);
    if (site.closed.fetchRemove(name)) |old| {
        s.gpa.free(old.key);
        s.replay(log) catch |err| {
            s.empty(log);
            log.end = 0;
            if (err == error.OutOfMemory) return error.OutOfMemory;
        };
    }
    try site.logs.put(s.gpa, log.area, log);
    return log;
}

fn title(gpa: Allocator, log: *const Log) Allocator.Error![]const u8 {
    return std.mem.concat(gpa, u8, &.{ log.site.origin, "\x00", log.area });
}

fn replay(s: *Store, log: *Log) !void {
    const file = try s.root.?.openFile(s.io, log.path, .{ .mode = if (log.site.can_save) .read_write else .read_only });
    var keeps_open = false;
    defer if (!keeps_open) file.close(s.io);
    const size = (try file.stat(s.io)).size;
    const buffer = try s.gpa.alloc(u8, 64 << 10);
    defer s.gpa.free(buffer);
    var reader = file.reader(s.io, buffer);
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(s.gpa);
    var head: [magic.len]u8 = undefined;
    reader.interface.readSliceAll(&head) catch return error.InvalidRecord;
    if (!std.mem.eql(u8, &head, magic)) return error.InvalidRecord;
    var at: u64 = magic.len;
    var is_first = true;
    while (try nextRecord(s.gpa, &reader.interface, &payload, size - at)) {
        const start_of_payload = at + journal.record_header;
        if (is_first) {
            const wanted = try title(s.gpa, log);
            defer s.gpa.free(wanted);
            if (!std.mem.eql(u8, payload.items, wanted)) return error.InvalidRecord;
            is_first = false;
        } else {
            if (!journal.Iterator.isValid(payload.items)) break;
            var it: journal.Iterator = .{ .payload = payload.items };
            while (it.next() catch unreachable) |op| {
                const value_at = @intFromPtr(op.value.ptr) - @intFromPtr(payload.items.ptr);
                try s.apply(log, op, .{ .size = @intCast(op.value.len), .padding = op.padding, .place = .{ .disk = start_of_payload + value_at } }, null);
            }
        }
        at = start_of_payload + payload.items.len;
    }
    if (is_first) return error.InvalidRecord;
    log.end = at;
    if (log.site.can_save) {
        if (at < size) file.setLength(s.io, at) catch {};
    } else {
        log.snapshot = file;
        keeps_open = true;
    }
}

fn nextRecord(gpa: Allocator, reader: *Io.Reader, payload: *std.ArrayList(u8), left: u64) !bool {
    if (left < journal.record_header) return false;
    var header: [journal.record_header]u8 = undefined;
    reader.readSliceAll(&header) catch return false;
    const length = journal.payloadLength(&header);
    if (length > left - journal.record_header) return false;
    try payload.resize(gpa, length);
    reader.readSliceAll(payload.items) catch return false;
    return journal.isIntact(&header, payload.items);
}

fn apply(s: *Store, log: *Log, op: Op, entry: Entry, before: ?*std.ArrayList(Batch.Before)) Allocator.Error!void {
    switch (op.kind) {
        .put => {
            if (before) |list| try list.ensureUnusedCapacity(s.gpa, 1);
            const spare = if (before != null) try s.gpa.dupe(u8, op.key) else "";
            errdefer s.gpa.free(spare);
            const slot = try log.index.getOrPut(s.gpa, op.key);
            const old: ?Entry = if (slot.found_existing) slot.value_ptr.* else null;
            if (!slot.found_existing) slot.key_ptr.* = s.gpa.dupe(u8, op.key) catch |err| {
                log.index.removeByPtr(slot.key_ptr);
                return err;
            };
            slot.value_ptr.* = entry;
            log.used += entry.cost(op.key);
            log.live += entry.stored(op.key);
            if (old) |x| {
                log.used -= x.cost(op.key);
                log.live -= x.stored(op.key);
            }
            if (before) |list| list.appendAssumeCapacity(.{ .key = spare, .entry = old }) else if (old) |x| s.forget(x);
        },
        .delete => try s.drop(log, op.key, before),
        .delete_prefix => {
            var doomed: std.ArrayList([]const u8) = .empty;
            defer doomed.deinit(s.gpa);
            var it = log.index.keyIterator();
            while (it.next()) |k| if (std.mem.startsWith(u8, k.*, op.key)) try doomed.append(s.gpa, k.*);
            for (doomed.items) |k| try s.drop(log, k, before);
        },
    }
}

fn drop(s: *Store, log: *Log, key: []const u8, before: ?*std.ArrayList(Batch.Before)) Allocator.Error!void {
    if (before) |list| try list.ensureUnusedCapacity(s.gpa, 1);
    const removed = log.index.fetchRemove(key) orelse return;
    log.used -= removed.value.cost(removed.key);
    log.live -= removed.value.stored(removed.key);
    if (before) |list| return list.appendAssumeCapacity(.{ .key = removed.key, .entry = removed.value });
    s.forget(removed.value);
    s.gpa.free(removed.key);
}

pub fn read(s: *Store, log: *Log, gpa: Allocator, key: []const u8) Allocator.Error!?[]u8 {
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    const entry = log.index.get(key) orelse return null;
    return switch (entry.place) {
        .memory => |bytes| try gpa.dupe(u8, bytes),
        .queued => |q| try gpa.dupe(u8, q.batch.bytes[q.at..][0..entry.size]),
        .dropped => null,
        .disk => |at| s.readAt(log, gpa, at, entry.size) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null,
    };
}

fn readAt(s: *Store, log: *Log, gpa: Allocator, at: u64, size: u32) ![]u8 {
    const file = log.snapshot orelse try s.root.?.openFile(s.io, log.path, .{});
    defer if (log.snapshot == null) file.close(s.io);
    const bytes = try gpa.alloc(u8, size);
    errdefer gpa.free(bytes);
    if (try file.readPositionalAll(s.io, bytes, at) != size) return error.EndOfStream;
    return bytes;
}

pub fn keys(s: *Store, log: *Log, gpa: Allocator, prefix: []const u8) Allocator.Error![][]const u8 {
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = log.index.keyIterator();
    while (it.next()) |k| if (std.mem.startsWith(u8, k.*, prefix)) try out.append(gpa, try gpa.dupe(u8, k.*));
    std.mem.sort([]const u8, out.items, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.before);
    return out.items;
}

pub fn padding(s: *const Store, text: []const u8) u32 {
    return @intCast(std.hash.Wyhash.hash(s.secret, text) % max_padding);
}

fn usedBy(site: *const Site) u64 {
    var total: u64 = 0;
    var logs = site.logs.valueIterator();
    while (logs.next()) |l| total += l.*.used;
    var closed = site.closed.valueIterator();
    while (closed.next()) |n| total += n.*;
    return total;
}

fn openTotal(s: *const Store) u64 {
    var total: u64 = 0;
    var sites = s.sites.valueIterator();
    while (sites.next()) |x| total += usedBy(x.*);
    return total;
}

pub fn usage(s: *Store, site: *const Site) Usage {
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    var out: Usage = .{};
    var logs = site.logs.iterator();
    while (logs.next()) |x| partOf(&out, x.key_ptr.*).* += x.value_ptr.*.used;
    var closed = site.closed.iterator();
    while (closed.next()) |x| partOf(&out, x.key_ptr.*).* += x.value_ptr.*;
    return out;
}

fn partOf(u: *Usage, name: []const u8) *u64 {
    if (std.mem.eql(u8, name, "caches")) return &u.caches;
    if (std.mem.eql(u8, name, "workers")) return &u.workers;
    return if (std.mem.eql(u8, name, "local")) &u.local else &u.databases;
}

pub fn generationOf(s: *Store, log: *const Log) u32 {
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    return log.generation;
}

pub fn append(s: *Store, log: *Log, ops: []const Op, must_sync: bool) error{ OutOfMemory, QuotaExceeded }!Status {
    return s.appendWith(log, ops, .{ .must_sync = must_sync }) catch |err| switch (err) {
        error.Stale => unreachable,
        else => |x| x,
    };
}

pub fn appendWith(s: *Store, log: *Log, ops: []const Op, options: Options) error{ OutOfMemory, QuotaExceeded, Stale }!Status {
    const bytes = journal.encode(s.gpa, ops) catch |err| return if (err == error.TooLarge) error.QuotaExceeded else error.OutOfMemory;
    var owns_bytes = true;
    defer if (owns_bytes) s.gpa.free(bytes);
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    if (options.generation) |x| if (x != log.generation) return error.Stale;
    const site = log.site;
    var added: u64 = 0;
    for (ops) |op| if (op.kind == .put) {
        const new: Entry = .{ .size = @intCast(op.value.len), .padding = op.padding, .place = .dropped };
        added += new.cost(op.key);
        if (log.index.get(op.key)) |old| added -|= old.cost(op.key);
    };
    if (added > 0 and (usedBy(site) + added > s.limits.site or s.openTotal() + added > s.limits.total)) return error.QuotaExceeded;
    s.claim(site);

    const batch = try s.gpa.create(Batch);
    batch.* = .{ .log = log, .bytes = bytes, .ticket = 0, .must_sync = options.must_sync, .to = options.to };
    var is_kept = false;
    defer if (!is_kept) s.destroyBatch(batch);
    owns_bytes = false;
    errdefer s.restore(batch);
    const is_saved = site.can_save;
    var it: journal.Iterator = .{ .payload = bytes[journal.record_header..] };
    while (it.next() catch unreachable) |op| {
        var entry: Entry = .{ .size = @intCast(op.value.len), .padding = op.padding, .place = .dropped };
        if (is_saved) {
            entry.place = .{ .queued = .{ .batch = batch, .at = @intFromPtr(op.value.ptr) - @intFromPtr(bytes.ptr) } };
        } else if (log.keeps_values and op.kind == .put) entry.place = .{ .memory = try s.gpa.dupe(u8, op.value) };
        s.apply(log, op, entry, &batch.before) catch |err| {
            s.forget(entry);
            return err;
        };
    }
    if (!is_saved) return .saved;
    try s.jobs.append(s.gpa, .{ .write = batch });
    is_kept = true;
    batch.ticket = s.next_ticket;
    s.next_ticket +%= 1;
    log.pending += 1;
    s.queued += bytes.len;
    s.changed.broadcast(s.io);
    while (s.queued > s.limits.queue) s.changed.waitUncancelable(s.io, &s.mutex);
    return .{ .pending = batch.ticket };
}

fn restore(s: *Store, batch: *Batch) void {
    const log = batch.log;
    while (batch.before.pop()) |x| {
        const now = log.index.getPtr(x.key);
        const is_ours = if (now) |e| e.place != .queued or e.place.queued.batch == batch else true;
        if (!is_ours) {
            if (x.entry) |old| s.forget(old);
            s.gpa.free(x.key);
            continue;
        }
        const old = x.entry orelse {
            s.drop(log, x.key, null) catch {};
            s.gpa.free(x.key);
            continue;
        };
        s.apply(log, .{ .key = x.key }, old, null) catch s.forget(old);
        s.gpa.free(x.key);
    }
}

fn destroyBatch(s: *Store, batch: *Batch) void {
    for (batch.before.items) |x| {
        if (x.entry) |old| s.forget(old);
        s.gpa.free(x.key);
    }
    batch.before.deinit(s.gpa);
    s.gpa.free(batch.bytes);
    s.gpa.destroy(batch);
}

pub fn take(s: *Store, gpa: Allocator) Allocator.Error![]Result {
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    const out = try gpa.dupe(Result, s.finished.items);
    s.finished.clearRetainingCapacity();
    return out;
}

/// Waits until everything is written and no file is being made smaller.
pub fn drain(s: *Store) void {
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    while (s.queued > 0 or s.compacting) s.changed.waitUncancelable(s.io, &s.mutex);
}

pub fn clear(s: *Store, site: *Site) Allocator.Error!void {
    var cleared: std.ArrayList(*Log) = .empty;
    defer cleared.deinit(s.gpa);
    {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var names = site.closed.iterator();
        while (names.next()) |x| {
            if (site.can_save) s.deleteFile(site, x.key_ptr.*);
            s.gpa.free(x.key_ptr.*);
        }
        site.closed.clearRetainingCapacity();
        var logs = site.logs.valueIterator();
        while (logs.next()) |x| {
            x.*.generation += 1;
            try cleared.append(s.gpa, x.*);
        }
    }
    for (cleared.items) |log| {
        _ = s.append(log, &.{.{ .kind = .delete_prefix, .key = "" }}, false) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.QuotaExceeded => {},
        };
    }
}

fn deleteFile(s: *Store, site: *const Site, name: []const u8) void {
    var buffer: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ &site.name, name }) catch return;
    s.root.?.deleteFile(s.io, path) catch {};
}

pub fn databases(s: *Store, site: *Site, gpa: Allocator) Allocator.Error![][]const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var closed = site.closed.keyIterator();
        while (closed.next()) |k| if (std.mem.startsWith(u8, k.*, "db-")) try files.append(gpa, try gpa.dupe(u8, k.*));
    }
    for (files.items) |name| if (try s.areaOf(site, name, gpa)) |area| {
        _ = try s.logOf(site, area);
    };
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    var logs = site.logs.iterator();
    while (logs.next()) |x| if (std.mem.startsWith(u8, x.key_ptr.*, "db:") and x.value_ptr.*.index.count() > 0) try out.append(gpa, try gpa.dupe(u8, x.key_ptr.*["db:".len..]));
    return out.items;
}

fn areaOf(s: *Store, site: *Site, name: []const u8, gpa: Allocator) Allocator.Error!?[]const u8 {
    const path = try std.mem.concat(gpa, u8, &.{ &site.name, "/", name });
    const file = s.root.?.openFile(s.io, path, .{}) catch return null;
    defer file.close(s.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(s.io, &buffer);
    reader.interface.discardAll(magic.len) catch return null;
    var payload: std.ArrayList(u8) = .empty;
    const size = (file.stat(s.io) catch return null).size;
    if (size < magic.len or !(try nextRecord(gpa, &reader.interface, &payload, size - magic.len))) return null;
    const origin, const area = std.mem.cutScalar(u8, payload.items, 0) orelse return null;
    if (!std.mem.eql(u8, origin, site.origin)) return null;
    const own = try fileName(gpa, area);
    return if (std.mem.eql(u8, own, name)) area else null;
}

fn write(s: *Store) void {
    const io = s.io;
    s.mutex.lockUncancelable(io);
    defer s.mutex.unlock(io);
    while (true) {
        while (s.jobs.items.len == 0 and !s.closing) s.changed.waitUncancelable(io, &s.mutex);
        if (s.jobs.items.len == 0) return;
        switch (s.jobs.orderedRemove(0)) {
            .survey => {
                if (s.closing) continue;
                s.mutex.unlock(io);
                const found = s.survey();
                s.mutex.lockUncancelable(io);
                s.elsewhere = found;
            },
            .write => |batch| s.save(batch),
        }
        if (s.elsewhere > 0 and s.elsewhere + s.openTotal() > s.limits.total) s.evict();
    }
}

fn save(s: *Store, batch: *Batch) void {
    const io = s.io;
    const log = batch.log;
    const at = log.end;
    s.mutex.unlock(io);
    const result = s.writeBatch(log, batch, at);
    s.mutex.lockUncancelable(io);
    log.pending -= 1;
    s.queued -= batch.bytes.len;
    const ok = if (result) |end| blk: {
        settle(log, batch, end - batch.bytes.len);
        log.end = end;
        break :blk true;
    } else |_| blk: {
        s.restore(batch);
        break :blk false;
    };
    s.finished.append(s.gpa, .{ .ticket = batch.ticket, .ok = ok, .to = batch.to }) catch {};
    s.destroyBatch(batch);
    if (log.pending == 0 and log.end > 2 * log.live + slack or log.index.count() == 0 and log.pending == 0) {
        s.compacting = true;
        defer s.compacting = false;
        s.compact(log);
    }
    s.changed.broadcast(io);
    if (s.wake) |fd| _ = std.os.linux.write(fd, std.mem.asBytes(&@as(u64, 1)), 8);
}

fn settle(log: *Log, batch: *Batch, base: u64) void {
    var it: journal.Iterator = .{ .payload = batch.bytes[journal.record_header..] };
    while (it.next() catch unreachable) |op| {
        const entry = log.index.getPtr(op.key) orelse continue;
        if (entry.place != .queued or entry.place.queued.batch != batch) continue;
        const at = base + entry.place.queued.at;
        entry.place = .{ .disk = at };
    }
}

fn preamble(gpa: Allocator, log: *const Log) Allocator.Error![]u8 {
    const text = try title(gpa, log);
    defer gpa.free(text);
    const out = try gpa.alloc(u8, magic.len + journal.record_header + text.len);
    @memcpy(out[0..magic.len], magic);
    std.mem.writeInt(u32, out[magic.len..][0..4], @intCast(text.len), .little);
    std.mem.writeInt(u64, out[magic.len + 4 ..][0..8], journal.checksum(text), .little);
    @memcpy(out[magic.len + journal.record_header ..], text);
    return out;
}

fn writeBatch(s: *Store, log: *const Log, batch: *const Batch, from: u64) !u64 {
    const io = s.io;
    const file = try s.root.?.createFile(io, log.path, .{ .truncate = from == 0, .permissions = private_file });
    defer file.close(io);
    errdefer file.setLength(io, from) catch {};
    var at = from;
    if (at == 0) {
        const head = try preamble(s.gpa, log);
        defer s.gpa.free(head);
        try file.writePositionalAll(io, head, 0);
        at = head.len;
    }
    try file.writePositionalAll(io, batch.bytes, at);
    if (batch.must_sync) try file.sync(io);
    return at + batch.bytes.len;
}

const Move = struct { key: []const u8, from: u64, size: u32, padding: u32, to: u64 = 0 };

fn compact(s: *Store, log: *Log) void {
    const io = s.io;
    if (log.index.count() == 0) {
        s.root.?.deleteFile(io, log.path) catch {};
        log.end = 0;
        return;
    }
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var moves: std.ArrayList(Move) = .empty;
    var it = log.index.iterator();
    while (it.next()) |x| {
        if (x.value_ptr.place != .disk) return;
        moves.append(a, .{ .key = a.dupe(u8, x.key_ptr.*) catch return, .from = x.value_ptr.place.disk, .size = x.value_ptr.size, .padding = x.value_ptr.padding }) catch return;
    }
    s.mutex.unlock(io);
    var new = s.root.?.createFileAtomic(io, log.path, .{ .permissions = private_file, .replace = true }) catch return s.mutex.lockUncancelable(io);
    defer new.deinit(io);
    const result = s.rewrite(a, log, moves.items, new.file);
    var moved: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    const is_mapped = if (moved.ensureTotalCapacity(a, @intCast(moves.items.len))) |_| true else |_| false;
    if (is_mapped) for (moves.items) |m| moved.putAssumeCapacity(m.from, m.to);
    s.mutex.lockUncancelable(io);
    const end = result catch return;
    if (!is_mapped) return;
    new.replace(io) catch return;
    log.end = end;
    var entries = log.index.valueIterator();
    while (entries.next()) |e| follow(&moved, e);
    for (s.jobs.items) |j| if (j == .write and j.write.log == log) for (j.write.before.items) |*x| if (x.entry) |*e| follow(&moved, e);
}

fn follow(moved: *const std.AutoHashMapUnmanaged(u64, u64), entry: *Entry) void {
    if (entry.place != .disk) return;
    const to = moved.get(entry.place.disk) orelse return;
    entry.place = .{ .disk = to };
}

fn rewrite(s: *Store, a: Allocator, log: *const Log, moves: []Move, new: Io.File) !u64 {
    const io = s.io;
    const old = try s.root.?.openFile(io, log.path, .{});
    defer old.close(io);
    const head = try preamble(a, log);
    try new.writePositionalAll(io, head, 0);
    var end: u64 = head.len;
    var scratch: std.heap.ArenaAllocator = .init(s.gpa);
    defer scratch.deinit();
    var next: usize = 0;
    while (next < moves.len) {
        _ = scratch.reset(.retain_capacity);
        const b = scratch.allocator();
        var ops: std.ArrayList(Op) = .empty;
        var size: usize = 0;
        while (next < moves.len and (size == 0 or size + moves[next].size < 1 << 20)) : (next += 1) {
            const m = &moves[next];
            const value = try b.alloc(u8, m.size);
            if (try old.readPositionalAll(io, value, m.from) != m.size) return error.EndOfStream;
            const op: Op = .{ .key = m.key, .value = value, .padding = m.padding };
            try ops.append(b, op);
            size += journal.opSize(op);
            m.to = end + journal.record_header + size - value.len;
        }
        const record = try journal.encode(b, ops.items);
        try new.writePositionalAll(io, record, end);
        end += record.len;
    }
    try new.sync(io);
    return end;
}

fn survey(s: *Store) u64 {
    var total: u64 = 0;
    var it = s.root.?.iterate();
    while (it.next(s.io) catch null) |x| {
        if (x.kind != .directory or x.name.len != 32) continue;
        s.mutex.lockUncancelable(s.io);
        const is_open = s.isOpen(x.name);
        s.mutex.unlock(s.io);
        if (is_open) continue;
        const size, const used_files = s.measure(x.name) orelse continue;
        total += size;
        if (used_files > 0) continue;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (!s.isOpen(x.name)) _ = s.remove(x.name);
    }
    return total;
}

fn isOpen(s: *const Store, name: []const u8) bool {
    var sites = s.sites.valueIterator();
    while (sites.next()) |x| if (std.mem.eql(u8, &x.*.name, name)) return true;
    return false;
}

fn measure(s: *Store, name: []const u8) ?struct { u64, u32 } {
    var dir = s.root.?.openDir(s.io, name, .{ .iterate = true }) catch return null;
    defer dir.close(s.io);
    var size: u64 = 0;
    var count: u32 = 0;
    var it = dir.iterate();
    while (it.next(s.io) catch null) |x| {
        if (std.mem.eql(u8, x.name, "lock")) continue;
        const stat = dir.statFile(s.io, x.name, .{}) catch continue;
        size += stat.size;
        count += 1;
    }
    return .{ size, count };
}

fn remove(s: *Store, name: []const u8) bool {
    var dir = s.root.?.openDir(s.io, name, .{ .iterate = true }) catch return false;
    defer dir.close(s.io);
    const lock = lockIn(s.io, dir) catch return false;
    defer lock.close(s.io);
    var it = dir.iterate();
    while (it.next(s.io) catch null) |x| if (!std.mem.eql(u8, x.name, "lock")) dir.deleteFile(s.io, x.name) catch {};
    dir.deleteFile(s.io, "lock") catch {};
    s.root.?.deleteDir(s.io, name) catch {};
    return true;
}

fn evict(s: *Store) void {
    const Old = struct { name: [32]u8, size: u64, used: i96 };
    var list: std.ArrayList(Old) = .empty;
    defer list.deinit(s.gpa);
    var it = s.root.?.iterate();
    while (it.next(s.io) catch null) |x| {
        if (x.kind != .directory or x.name.len != 32 or s.isOpen(x.name)) continue;
        const size, _ = s.measure(x.name) orelse continue;
        var path: [37]u8 = undefined;
        const stat = s.root.?.statFile(s.io, std.fmt.bufPrint(&path, "{s}/lock", .{x.name}) catch unreachable, .{}) catch continue;
        list.append(s.gpa, .{ .name = x.name[0..32].*, .size = size, .used = stat.mtime.nanoseconds }) catch return;
    }
    std.mem.sort(Old, list.items, {}, struct {
        fn before(_: void, a: Old, b: Old) bool {
            return a.used < b.used;
        }
    }.before);
    const open = s.openTotal();
    var left: u64 = 0;
    for (list.items) |x| left += x.size;
    for (list.items) |x| {
        if (open + left <= s.limits.total / 10 * 9) break;
        if (s.remove(&x.name)) left -= x.size;
    }
    s.elsewhere = left;
}
