const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = @import("../../net.zig");
const Budget = @import("../../js/Budget.zig");
const Engine = @import("../Engine.zig");
const workers = @import("../workers.zig");
const Databases = @import("Databases.zig");
const Mailbox = @import("Mailbox.zig");
const Message = @import("Message.zig");
const channels = @import("ports.zig");

const Shared = @This();

gpa: Allocator,
io: Io,
root: *Engine,
limits: Limits = .{},
memory: Budget,
count: std.atomic.Value(u32) = .init(0),
sockets: std.atomic.Value(u32) = .init(0),
next_blob: u32 = 1,
ports: channels.Registry = .{},
databases: Databases,
mutex: Io.Mutex = .init,
blobs: std.StringHashMapUnmanaged(Blob) = .empty,
listeners: std.ArrayList(Listener) = .empty,
scopes: std.ArrayList(Scope) = .empty,
mailboxes: std.ArrayList(*Mailbox) = .empty,

pub const Limits = struct { threads: u32 = 128, memory: usize = 2 << 30, blobs: usize = 512 << 20, patience_ms: f64 = 2000 };

const Blob = struct { bytes: []const u8, content_type: []const u8, owner: ?*const Engine };
const Scope = struct { url: []const u8, worker: u32 };
const Listener = struct { mailbox: *Mailbox, page: u32, origin: []const u8, name: []const u8 };

const startup_memory = 64 << 20;

pub fn create(root: *Engine) Allocator.Error!*Shared {
    const gpa = root.gpa;
    const s = try gpa.create(Shared);
    const machine = std.process.totalSystemMemory() catch 4 << 30;
    s.* = .{
        .gpa = gpa,
        .io = root.io,
        .root = root,
        .memory = .{ .backing = gpa, .limit = std.math.clamp(machine / 2, 512 << 20, 8 << 30) },
        .databases = .{ .gpa = gpa, .io = root.io },
    };
    return s;
}

pub fn destroy(s: *Shared) void {
    const gpa = s.gpa;
    s.ports.deinit();
    s.databases.deinit();
    var blobs = s.blobs.iterator();
    while (blobs.next()) |x| s.freeBlob(x.key_ptr.*, x.value_ptr.*);
    s.blobs.deinit(gpa);
    for (s.listeners.items) |x| s.freeListener(x);
    s.listeners.deinit(gpa);
    s.clearScopes();
    s.scopes.deinit(gpa);
    s.mailboxes.deinit(gpa);
    gpa.destroy(s);
}

fn lock(s: *Shared) void {
    s.mutex.lockUncancelable(s.io);
}

fn unlock(s: *Shared) void {
    s.mutex.unlock(s.io);
}

pub fn admit(s: *Shared) bool {
    if (s.memory.used.load(.monotonic) + startup_memory > s.memory.limit) return false;
    if (s.count.fetchAdd(1, .monotonic) < s.limits.threads) return true;
    s.leave();
    return false;
}

pub fn register(s: *Shared, mailbox: *Mailbox) Allocator.Error!void {
    s.lock();
    defer s.unlock();
    try s.mailboxes.append(s.gpa, mailbox);
}

pub fn tellCleared(s: *Shared, origin: []const u8) Allocator.Error!void {
    s.lock();
    defer s.unlock();
    for (s.mailboxes.items) |x| x.post(.{ .cleared = .{ .origin = try s.gpa.dupe(u8, origin), .storage = true } });
}

pub fn leave(s: *Shared) void {
    _ = s.count.fetchSub(1, .monotonic);
}

fn freeBlob(s: *Shared, url: []const u8, blob: Blob) void {
    s.gpa.free(url);
    s.gpa.free(blob.bytes);
    s.gpa.free(blob.content_type);
}

pub fn addBlob(s: *Shared, a: Allocator, owner: *const Engine, origin: []const u8, bytes: []const u8, content_type: []const u8) Allocator.Error![]const u8 {
    const id = @atomicRmw(u32, &s.next_blob, .Add, 1, .monotonic);
    const url = try std.fmt.allocPrint(s.gpa, "blob:{s}/{x:0>8}-0000-4000-8000-000000000000", .{ origin, id });
    errdefer s.gpa.free(url);
    const given = try a.dupe(u8, url);
    const kept = try s.gpa.dupe(u8, bytes);
    errdefer s.gpa.free(kept);
    const kind = try s.gpa.dupe(u8, content_type);
    errdefer s.gpa.free(kind);
    s.lock();
    defer s.unlock();
    if (owner != s.root) {
        var total = bytes.len;
        var it = s.blobs.valueIterator();
        while (it.next()) |x| if (x.owner == owner) {
            total += x.bytes.len;
        };
        if (total > s.limits.blobs) return error.OutOfMemory;
    }
    try s.blobs.put(s.gpa, url, .{ .bytes = kept, .content_type = kind, .owner = owner });
    return given;
}

pub fn readBlob(s: *Shared, a: Allocator, url: []const u8) Allocator.Error!?net.Response {
    s.lock();
    defer s.unlock();
    const x = s.blobs.get(url) orelse return null;
    return .{ .url = url, .body = try a.dupe(u8, x.bytes), .content_type = try a.dupe(u8, x.content_type) };
}

pub fn revokeBlob(s: *Shared, url: []const u8) void {
    s.lock();
    defer s.unlock();
    const entry = s.blobs.fetchRemove(url) orelse return;
    s.freeBlob(entry.key, entry.value);
}

fn revokeAllOf(s: *Shared, owner: *const Engine) void {
    var is_done = false;
    while (!is_done) {
        var it = s.blobs.iterator();
        is_done = while (it.next()) |x| {
            if (x.value_ptr.owner != owner) continue;
            const key = x.key_ptr.*;
            const value = x.value_ptr.*;
            s.blobs.removeByPtr(x.key_ptr);
            s.freeBlob(key, value);
            break false;
        } else true;
    }
}

fn clearScopes(s: *Shared) void {
    for (s.scopes.items) |x| s.gpa.free(x.url);
    s.scopes.clearRetainingCapacity();
}

pub fn publishScopes(s: *Shared, active: []const workers.Active) Allocator.Error!void {
    s.lock();
    defer s.unlock();
    s.clearScopes();
    try s.scopes.ensureTotalCapacity(s.gpa, active.len);
    for (active) |x| s.scopes.appendAssumeCapacity(.{ .url = try s.gpa.dupe(u8, x.scope), .worker = x.page.id });
}

pub fn controllerOf(s: *Shared, url: []const u8) u32 {
    const clean, _ = net.splitFragment(url);
    s.lock();
    defer s.unlock();
    var best: ?Scope = null;
    for (s.scopes.items) |x| {
        if (std.mem.startsWith(u8, clean, x.url) and (best == null or x.url.len > best.?.url.len)) best = x;
    }
    return if (best) |x| x.worker else 0;
}

fn freeListener(s: *Shared, x: Listener) void {
    x.mailbox.release();
    s.gpa.free(x.origin);
    s.gpa.free(x.name);
}

pub fn listen(s: *Shared, mailbox: *Mailbox, page: u32, origin: []const u8, name: []const u8) Allocator.Error!void {
    const kept_origin = try s.gpa.dupe(u8, origin);
    errdefer s.gpa.free(kept_origin);
    const kept_name = try s.gpa.dupe(u8, name);
    errdefer s.gpa.free(kept_name);
    s.lock();
    defer s.unlock();
    try s.listeners.append(s.gpa, .{ .mailbox = mailbox.retain(), .page = page, .origin = kept_origin, .name = kept_name });
}

pub fn unlisten(s: *Shared, mailbox: *const Mailbox, page: u32, name: ?[]const u8) void {
    s.lock();
    defer s.unlock();
    var i: usize = 0;
    while (i < s.listeners.items.len) {
        const x = s.listeners.items[i];
        if (x.mailbox != mailbox or x.page != page or (name != null and !std.mem.eql(u8, x.name, name.?))) {
            i += 1;
            continue;
        }
        s.freeListener(s.listeners.swapRemove(i));
        if (name != null) return;
    }
}

pub fn hasListeners(s: *Shared, except: *const Mailbox, origin: []const u8, name: []const u8) bool {
    s.lock();
    defer s.unlock();
    for (s.listeners.items) |x| if (x.mailbox != except and std.mem.eql(u8, x.name, name) and std.mem.eql(u8, x.origin, origin)) return true;
    return false;
}

pub fn listenerIn(s: *Shared, mailbox: *const Mailbox, origin: []const u8, name: []const u8) ?u32 {
    s.lock();
    defer s.unlock();
    for (s.listeners.items) |x| if (x.mailbox == mailbox and std.mem.eql(u8, x.name, name) and std.mem.eql(u8, x.origin, origin)) return x.page;
    return null;
}

pub fn broadcast(s: *Shared, from: *const Mailbox, origin: []const u8, name: []const u8, message: *const Message) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    var targets: std.ArrayList(*Mailbox) = .empty;
    {
        s.lock();
        defer s.unlock();
        for (s.listeners.items) |x| {
            if (x.mailbox == from or !std.mem.eql(u8, x.name, name) or !std.mem.eql(u8, x.origin, origin)) continue;
            if (std.mem.findScalar(*Mailbox, targets.items, x.mailbox) != null) continue;
            try targets.append(arena.allocator(), x.mailbox);
            _ = x.mailbox.retain();
        }
    }
    defer for (targets.items) |x| x.release();
    for (targets.items) |x| {
        if (!x.hasRoom(message.weight())) continue;
        x.post(.{ .broadcast = .{ .origin = try s.gpa.dupe(u8, origin), .name = try s.gpa.dupe(u8, name), .message = try message.copy(s.gpa) } });
    }
}

pub fn forget(s: *Shared, e: *const Engine) void {
    const mailbox = e.threads.mailbox;
    s.databases.forget(mailbox, null);
    s.lock();
    defer s.unlock();
    s.revokeAllOf(e);
    var i: usize = 0;
    while (i < s.listeners.items.len) {
        if (s.listeners.items[i].mailbox == mailbox) s.freeListener(s.listeners.swapRemove(i)) else i += 1;
    }
    if (std.mem.findScalar(*Mailbox, s.mailboxes.items, mailbox)) |at| _ = s.mailboxes.swapRemove(at);
}
