const std = @import("std");
const Allocator = std.mem.Allocator;
const Cookies = @import("../Cookies.zig");
const Page = @import("../Page.zig");
const Store = @import("../storage/Store.zig");
const js = @import("../js/js.zig");
const collections = @import("../js/collections.zig");
const b = @import("bind.zig");
const Engine = @import("Engine.zig");
const serialize = @import("serialize.zig");
const tabs = @import("tabs.zig");
const threads = @import("threads/threads.zig");
const Databases = @import("threads/Databases.zig");
const Mailbox = @import("threads/Mailbox.zig");
const url_parser = @import("url.zig");
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;

pub const registration_prefix = "\x50\x30s\x00";

const Save = struct { ticket: u32, page: *Page, callback: Value };

const Changes = struct {
    cleared: bool = false,
    values: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty,

    fn reset(c: *Changes, gpa: Allocator) void {
        for (c.values.keys(), c.values.values()) |k, v| {
            gpa.free(k);
            if (v) |x| gpa.free(x);
        }
        c.values.clearRetainingCapacity();
        c.cleared = false;
    }
};

pub const State = struct {
    store: Store,
    saves: std.ArrayList(Save) = .empty,
    local: std.StringArrayHashMapUnmanaged(Changes) = .empty,
    used: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn isFirstUse(s: *State, origin: []const u8) Allocator.Error!bool {
        const gpa = s.store.gpa;
        if (s.used.contains(origin)) return false;
        const kept = try gpa.dupe(u8, origin);
        errdefer gpa.free(kept);
        try s.used.put(gpa, kept, {});
        return true;
    }

    pub fn finish(s: *State) void {
        s.flush() catch {};
        s.store.drain();
    }

    pub fn deinit(s: *State, gpa: Allocator) void {
        s.finish();
        for (s.store.finished.items) |r| if (r.to) |to| mailboxOf(to).release();
        s.store.deinit();
        for (s.local.keys(), s.local.values()) |k, *c| {
            c.reset(gpa);
            c.values.deinit(gpa);
            gpa.free(k);
        }
        s.local.deinit(gpa);
        for (s.used.keys()) |k| gpa.free(k);
        s.used.deinit(gpa);
        s.saves.deinit(gpa);
    }

    pub fn trace(s: *const State, h: *js.Heap) void {
        for (s.saves.items) |x| h.mark(x.callback);
    }

    pub fn forget(s: *State, page: *const Page) void {
        var i: usize = 0;
        while (i < s.saves.items.len) {
            if (s.saves.items[i].page == page) _ = s.saves.swapRemove(i) else i += 1;
        }
    }

    pub fn turn(s: *State, e: *Engine) Allocator.Error!void {
        try s.flush();
        if (s.store.root == null) return;
        const results = try s.store.take(e.gpa);
        defer e.gpa.free(results);
        for (results) |r| {
            const to = r.to orelse {
                try s.settle(e, r.ticket, r.ok);
                continue;
            };
            mailboxOf(to).post(.{ .saved = .{ .ticket = r.ticket, .ok = r.ok } });
            mailboxOf(to).release();
        }
    }

    pub fn settle(s: *State, e: *Engine, ticket: u32, ok: bool) Allocator.Error!void {
        for (s.saves.items, 0..) |x, i| if (x.ticket == ticket) {
            try e.queueCallback(x.page, x.callback, .boolean(ok));
            _ = s.saves.swapRemove(i);
            return;
        };
    }

    pub fn hasChanges(s: *const State) bool {
        for (s.local.values()) |*c| if (c.cleared or c.values.count() > 0) return true;
        return false;
    }

    fn flush(s: *State) Allocator.Error!void {
        const gpa = s.store.gpa;
        for (s.local.keys(), s.local.values()) |origin, *c| {
            if (!c.cleared and c.values.count() == 0) continue;
            defer c.reset(gpa);
            var ops: std.ArrayList(Store.Op) = .empty;
            defer ops.deinit(gpa);
            if (c.cleared) try ops.append(gpa, .{ .kind = .delete_prefix, .key = "" });
            for (c.values.keys(), c.values.values()) |k, v| try ops.append(gpa, if (v) |x| .{ .key = k, .value = x } else .{ .kind = .delete, .key = k });
            const log = try s.store.logOf(try s.store.siteOf(origin, isOpaque(origin)), "local");
            _ = s.store.append(log, ops.items, false) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
    }

    fn changes(s: *State, origin: []const u8) Allocator.Error!*Changes {
        const gpa = s.store.gpa;
        const slot = try s.local.getOrPut(gpa, origin);
        if (!slot.found_existing) {
            slot.key_ptr.* = gpa.dupe(u8, origin) catch |err| {
                _ = s.local.pop();
                return err;
            };
            slot.value_ptr.* = .{};
        }
        return slot.value_ptr;
    }
};

fn mailboxOf(to: *anyopaque) *Mailbox {
    return @ptrCast(@alignCast(to));
}

fn storeOf(vm: *Vm) *Store {
    return &b.engineOf(vm).threads.shared.root.data.store;
}

fn isOpaque(origin: []const u8) bool {
    return std.mem.eql(u8, origin, "null");
}

pub fn originOf(a: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const u = try url_parser.parse(a, url, null) orelse return "null";
    return if (std.mem.eql(u8, u.scheme, "file:")) "file:" else u.origin(a);
}

fn siteOf(vm: *Vm) Error!*Store.Site {
    const origin = try originOf(b.scratch(vm), b.pageOf(vm).ownUrl());
    return storeOf(vm).siteOf(origin, isOpaque(origin));
}

fn logOf(vm: *Vm, c: *const Call) Error!*Store.Log {
    return storeOf(vm).logOf(try siteOf(vm), try b.string(vm, c.arg(0)));
}

fn keyOf(vm: *Vm, v: Value) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try serialize.encodeKey(vm, b.scratch(vm), &out, v);
    return out.items;
}

fn prefixOf(vm: *Vm, v: Value) Error![]const u8 {
    const key = try keyOf(vm, v);
    return key[0 .. key.len - 1];
}

pub fn fillLocal(vm: *Vm, origin: []const u8, map: *b.Object) Error!void {
    const store = storeOf(vm);
    const a = b.scratch(vm);
    const log = try store.logOf(try store.siteOf(origin, isOpaque(origin)), "local");
    const m = map.cell(collections.MapData);
    for (try store.keys(log, a, "")) |k| {
        const key = try serialize.decodeKey(vm, k) orelse continue;
        const value = try serialize.decode(vm, try store.read(log, a, k) orelse continue) orelse continue;
        if (key.isString() and value.isString()) try m.put(vm, key, value);
    }
}

fn localSet(vm: *Vm, c: *const Call) Error!Value {
    const e = b.engineOf(vm);
    const a = b.scratch(vm);
    const list = try e.data.changes(try originOf(a, b.pageOf(vm).ownUrl()));
    const gpa = e.gpa;
    if (c.args.len == 0) {
        list.reset(gpa);
        list.cleared = true;
        return .undefined;
    }
    const key = try keyOf(vm, c.arg(0));
    const value: ?[]const u8 = if (c.args.len > 1) try gpa.dupe(u8, try serialize.encode(vm, a, c.arg(1))) else null;
    errdefer if (value) |x| gpa.free(x);
    if (list.values.getPtr(key)) |old| {
        if (old.*) |x| gpa.free(x);
        old.* = value;
        return .undefined;
    }
    const kept = try gpa.dupe(u8, key);
    errdefer gpa.free(kept);
    try list.values.put(gpa, kept, value);
    return .undefined;
}

fn siteKeys(vm: *Vm, c: *const Call) Error!Value {
    const store = storeOf(vm);
    const a = b.scratch(vm);
    const prefix = try prefixOf(vm, c.arg(1));
    const list = try vm.newArray(&.{});
    for (try store.keys(try logOf(vm, c), a, prefix)) |k| {
        if (k.len <= prefix.len) continue;
        try list.push(&vm.heap, try serialize.decodeKey(vm, k[prefix.len .. k.len - 1]) orelse continue);
    }
    return .object(list);
}

fn siteRead(vm: *Vm, c: *const Call) Error!Value {
    const store = storeOf(vm);
    const gpa = vm.gpa;
    const bytes = try store.read(try logOf(vm, c), gpa, try keyOf(vm, c.arg(1))) orelse return .undefined;
    defer gpa.free(bytes);
    return try serialize.decode(vm, bytes) orelse .undefined;
}

const Written = enum(i32) { refused, saved, pending, stale };

fn siteWrite(vm: *Vm, c: *const Call) Error!Value {
    const e = b.engineOf(vm);
    const log = try logOf(vm, c);
    const generation = try vm.toUint32(c.arg(4));
    const stores = try threads.numbers(vm, c.arg(5));
    const name = try threads.databaseNameOf(vm, c.arg(0));
    var arena: std.heap.ArenaAllocator = .init(vm.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const list = c.arg(1).asObject();
    const n = try vm.lengthOf(list);
    var ops: std.ArrayList(Store.Op) = .empty;
    var i: i32 = 0;
    while (i + 2 < n) : (i += 3) {
        const kind = try vm.toUint32(try vm.get(c.arg(1), .int(i)));
        const key = try vm.get(c.arg(1), .int(i + 1));
        const value = try vm.get(c.arg(1), .int(i + 2));
        var text: std.ArrayList(u8) = .empty;
        try serialize.encodeKey(vm, a, &text, key);
        try ops.append(a, switch (kind) {
            1 => .{ .key = text.items, .value = try serialize.encode(vm, a, value) },
            2 => .{ .kind = .delete, .key = text.items },
            3 => .{ .kind = .delete_prefix, .key = text.items[0 .. text.items.len - 1] },
            else => .{
                .key = text.items,
                .value = try serialize.encode(vm, a, value),
                .padding = storeOf(vm).padding(try sealedUrl(vm, value)),
            },
        });
    }
    try e.data.saves.ensureUnusedCapacity(e.gpa, 1);
    const databases = &e.threads.shared.databases;
    const guard = if (c.arg(6) == .undefined) null else databases.hold(name, try vm.toUint32(c.arg(6))) orelse return .int(@backingInt(Written.stale));
    const to = if (e.threads.own) |t| t.mailbox.retain() else null;
    const result = storeOf(vm).appendWith(log, ops.items, .{ .must_sync = c.arg(2).truthy(), .generation = generation, .to = to });
    if (to) |x| if (result) |status| {
        if (status == .saved) x.release();
    } else |_| x.release();
    if (guard) |g| try Databases.letGo(g, !std.meta.isError(result)) else if (stores.len > 0) try databases.change(name, stores);
    const status = result catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.QuotaExceeded, error.Stale => return .int(@backingInt(Written.refused)),
    };
    if (status == .saved) return .int(@backingInt(Written.saved));
    e.data.saves.appendAssumeCapacity(.{ .ticket = status.pending, .page = b.pageOf(vm), .callback = c.arg(3) });
    return .int(@backingInt(Written.pending));
}

fn sealedUrl(vm: *Vm, v: Value) Error![]const u8 {
    const parts = try vm.call(try vm.getNamed(b.pageOf(vm).prelude, "pack"), .undefined, &.{v});
    return b.string(vm, try vm.get(try vm.get(parts, .int(1)), .int(2)));
}

fn siteGeneration(vm: *Vm, c: *const Call) Error!Value {
    return .from(storeOf(vm).generationOf(try logOf(vm, c)));
}

fn siteNames(vm: *Vm, _: *const Call) Error!Value {
    const list = try vm.newArray(&.{});
    for (try storeOf(vm).databases(try siteOf(vm), b.scratch(vm))) |name| try list.push(&vm.heap, try b.text(vm, name));
    return .object(list);
}

fn siteUsage(vm: *Vm, _: *const Call) Error!Value {
    const store = storeOf(vm);
    const u = store.usage(try siteOf(vm));
    return .object(try vm.newArray(&.{ .from(u.databases), .from(u.caches), .from(u.workers), .from(store.limits.site) }));
}

pub fn clearFor(e: *Engine, origin: []const u8, has_storage: bool) Error!void {
    e.expireResources(origin);
    if (!has_storage) return;
    if (e.threads.own == null) {
        const store = &e.data.store;
        if (e.data.local.getPtr(origin)) |c| c.reset(e.gpa);
        try store.clear(try store.siteOf(origin, isOpaque(origin)));
        e.threads.shared.databases.dropConnections(try std.mem.concat(e.scratch.allocator(), u8, &.{ origin, "\x00" }));
        try e.threads.shared.tellCleared(origin);
    }
    try dropMirrors(e, origin);
}

fn dropMirrors(e: *Engine, origin: []const u8) Error!void {
    const a = e.scratch.allocator();
    for ([_][]const u8{ "local:", "session:", "databases:", "caches:" }) |area| {
        const map = e.storages.get(try std.mem.concat(a, u8, &.{ area, origin })) orelse continue;
        map.asObject().cell(collections.MapData).clear();
        for ([_][]const u8{ "used", "next" }) |name| try e.vm.putNamed(map.asObject(), name, .undefined);
    }
    tabs.clearSessions(e, origin);
    if (e.threads.own != null) return;
    for (e.pages.items) |p| {
        if (p.detached or (!p.is_worker and p.loader.phase == .waiting) or !std.mem.eql(u8, try originOf(a, p.ownUrl()), origin)) continue;
        _ = try e.callback(try e.vm.getNamed(p.prelude, "expire"), .undefined, &.{});
        break;
    }
}

pub fn siteName(a: Allocator, page: *const Page) Allocator.Error!?[]const u8 {
    const u = try url_parser.parse(a, page.ownUrl(), null) orelse return null;
    const is_web = std.mem.eql(u8, u.scheme, "http:") or std.mem.eql(u8, u.scheme, "https:");
    return if (is_web) Cookies.siteOf(u.host) else null;
}

pub fn clearSite(e: *Engine, page: *Page) Error!void {
    const a = e.scratch.allocator();
    const site = try siteName(a, page) orelse return;
    const own = (try url_parser.parse(a, page.ownUrl(), null)).?;
    e.cookies.clearSite(&own);
    var origins: std.StringArrayHashMapUnmanaged(void) = .empty;
    try origins.put(a, try own.origin(a), {});
    for ([_][]const u8{ "http://", "https://" }) |scheme| for ([_][]const u8{ own.host, site, try std.mem.concat(a, u8, &.{ "www.", site }) }) |host| {
        try origins.put(a, try std.mem.concat(a, u8, &.{ scheme, host }), {});
    };
    for (e.data.used.keys()) |x| try addOrigin(a, &origins, x, site);
    for (e.pages.items) |p| try addOrigin(a, &origins, p.ownUrl(), site);
    var stored = e.storages.keyIterator();
    while (stored.next()) |k| try addOrigin(a, &origins, k.*[(std.mem.findScalar(u8, k.*, ':') orelse continue) + 1 ..], site);
    for (e.tabs.list.items) |t| {
        var sessions = t.sessions.keyIterator();
        while (sessions.next()) |k| try addOrigin(a, &origins, k.*, site);
    }
    for (origins.keys()) |origin| {
        clearFor(e, origin, true) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        if (e.client.cache) |c| c.clearOrigin(origin);
    }
}

fn addOrigin(a: Allocator, origins: *std.StringArrayHashMapUnmanaged(void), url: []const u8, site: []const u8) Allocator.Error!void {
    const u = try url_parser.parse(a, url, null) orelse return;
    if (u.host.len > 0 and std.mem.eql(u8, Cookies.siteOf(u.host), site)) try origins.put(a, try u.origin(a), {});
}

pub const functions = [_]@import("window.zig").NativeEntry{
    .{ "localSet", .{}, localSet },
    .{ "siteKeys", .{}, siteKeys },
    .{ "siteRead", .{}, siteRead },
    .{ "siteWrite", .{}, siteWrite },
    .{ "siteGeneration", .{}, siteGeneration },
    .{ "siteNames", .{}, siteNames },
    .{ "siteUsage", .{}, siteUsage },
};
