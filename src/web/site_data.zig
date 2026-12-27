const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("../Page.zig");
const Store = @import("../storage/Store.zig");
const js = @import("../js/js.zig");
const collections = @import("../js/collections.zig");
const b = @import("bind.zig");
const Engine = @import("Engine.zig");
const serialize = @import("serialize.zig");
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

    pub fn deinit(s: *State, gpa: Allocator) void {
        s.flush() catch {};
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
        for (results) |r| for (s.saves.items, 0..) |x, i| if (x.ticket == r.ticket) {
            try e.queueCallback(x.page, x.callback, .boolean(r.ok));
            _ = s.saves.swapRemove(i);
            break;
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

fn isOpaque(origin: []const u8) bool {
    return std.mem.eql(u8, origin, "null");
}

pub fn originOf(a: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const u = try url_parser.parse(a, url, null) orelse return "null";
    return if (std.mem.eql(u8, u.scheme, "file:")) "file:" else u.origin(a);
}

fn siteOf(vm: *Vm) Error!*Store.Site {
    const origin = try originOf(b.scratch(vm), b.pageOf(vm).ownUrl());
    return b.engineOf(vm).data.store.siteOf(origin, isOpaque(origin));
}

fn logOf(vm: *Vm, c: *const Call) Error!*Store.Log {
    return b.engineOf(vm).data.store.logOf(try siteOf(vm), try b.string(vm, c.arg(0)));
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
    const store = &b.engineOf(vm).data.store;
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
    const store = &b.engineOf(vm).data.store;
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
    const store = &b.engineOf(vm).data.store;
    const gpa = vm.gpa;
    const bytes = try store.read(try logOf(vm, c), gpa, try keyOf(vm, c.arg(1))) orelse return .undefined;
    defer gpa.free(bytes);
    return try serialize.decode(vm, bytes) orelse .undefined;
}

const Written = enum(i32) { refused, saved, pending };

fn siteWrite(vm: *Vm, c: *const Call) Error!Value {
    const e = b.engineOf(vm);
    const log = try logOf(vm, c);
    if (try vm.toUint32(c.arg(4)) != log.generation) return .int(@backingInt(Written.refused));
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
                .padding = e.data.store.padding(try sealedUrl(vm, value)),
            },
        });
    }
    const status = e.data.store.append(log, ops.items, c.arg(2).truthy()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.QuotaExceeded => return .int(@backingInt(Written.refused)),
    };
    if (status == .saved) return .int(@backingInt(Written.saved));
    try e.data.saves.append(e.gpa, .{ .ticket = status.pending, .page = b.pageOf(vm), .callback = c.arg(3) });
    return .int(@backingInt(Written.pending));
}

fn sealedUrl(vm: *Vm, v: Value) Error![]const u8 {
    const parts = try vm.call(try vm.getNamed(b.pageOf(vm).prelude, "pack"), .undefined, &.{v});
    return b.string(vm, try vm.get(try vm.get(parts, .int(1)), .int(2)));
}

fn siteGeneration(vm: *Vm, c: *const Call) Error!Value {
    return .from((try logOf(vm, c)).generation);
}

fn siteNames(vm: *Vm, _: *const Call) Error!Value {
    const list = try vm.newArray(&.{});
    for (try b.engineOf(vm).data.store.databases(try siteOf(vm), b.scratch(vm))) |name| try list.push(&vm.heap, try b.text(vm, name));
    return .object(list);
}

fn siteUsage(vm: *Vm, _: *const Call) Error!Value {
    const store = &b.engineOf(vm).data.store;
    const u = store.usage(try siteOf(vm));
    return .object(try vm.newArray(&.{ .from(u.databases), .from(u.caches), .from(u.workers), .from(store.limits.site) }));
}

pub fn clear(e: *Engine, origin: []const u8) Error!void {
    const a = e.scratch.allocator();
    const store = &e.data.store;
    if (e.data.local.getPtr(origin)) |c| c.reset(e.gpa);
    try store.clear(try store.siteOf(origin, isOpaque(origin)));
    for ([_][]const u8{ "local:", "session:", "databases:", "caches:" }) |area| {
        const map = e.storages.get(try std.mem.concat(a, u8, &.{ area, origin })) orelse continue;
        map.asObject().cell(collections.MapData).clear();
        for ([_][]const u8{ "used", "next" }) |name| try e.vm.putNamed(map.asObject(), name, .undefined);
    }
    for (e.pages.items) |p| {
        if (p.detached or (!p.is_worker and p.loader.phase == .waiting) or !std.mem.eql(u8, try originOf(a, p.ownUrl()), origin)) continue;
        _ = try e.callback(try e.vm.getNamed(p.prelude, "expire"), .undefined, &.{});
        break;
    }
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
