const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Mailbox = @import("Mailbox.zig");

const Databases = @This();

gpa: Allocator,
io: Io,
mutex: Io.Mutex = .init,
areas: std.StringHashMapUnmanaged(*Area) = .empty,

pub const Mode = enum(u8) { read, write };

const Owner = struct {
    mailbox: *Mailbox,
    page: u32,
    id: u32,

    fn eql(a: Owner, b: Owner) bool {
        return a.mailbox == b.mailbox and a.page == b.page and a.id == b.id;
    }
};

const Lock = struct {
    owner: Owner,
    mode: Mode,
    stores: []const u32,
    is_granted: bool = false,

    fn conflicts(a: *const Lock, b: *const Lock) bool {
        if (a.mode == .read and b.mode == .read) return false;
        for (a.stores) |x| if (std.mem.findScalar(u32, b.stores, x) != null) return true;
        return false;
    }
};

const Area = struct {
    locks: std.ArrayList(Lock) = .empty,
    connections: std.ArrayList(Owner) = .empty,
    asker: ?Owner = null,
    asked: std.ArrayList(Owner) = .empty,
    is_claimed: bool = false,
    revisions: std.AutoHashMapUnmanaged(u32, u32) = .empty,
};

fn enter(d: *Databases) void {
    d.mutex.lockUncancelable(d.io);
}

fn exit(d: *Databases) void {
    d.mutex.unlock(d.io);
}

pub fn deinit(d: *Databases) void {
    var it = d.areas.iterator();
    while (it.next()) |x| {
        const area = x.value_ptr.*;
        for (area.locks.items) |l| d.freeLock(l);
        area.locks.deinit(d.gpa);
        for (area.connections.items) |c| c.mailbox.release();
        area.connections.deinit(d.gpa);
        if (area.asker) |c| c.mailbox.release();
        area.asked.deinit(d.gpa);
        area.revisions.deinit(d.gpa);
        d.gpa.destroy(area);
        d.gpa.free(x.key_ptr.*);
    }
    d.areas.deinit(d.gpa);
}

fn freeLock(d: *Databases, l: Lock) void {
    l.owner.mailbox.release();
    d.gpa.free(l.stores);
}

fn areaOf(d: *Databases, name: []const u8) Allocator.Error!*Area {
    if (d.areas.get(name)) |x| return x;
    const area = try d.gpa.create(Area);
    errdefer d.gpa.destroy(area);
    area.* = .{};
    const key = try d.gpa.dupe(u8, name);
    errdefer d.gpa.free(key);
    try d.areas.put(d.gpa, key, area);
    return area;
}

pub fn lock(d: *Databases, name: []const u8, mailbox: *Mailbox, page: u32, id: u32, mode: Mode, stores: []const u32) Allocator.Error!bool {
    d.enter();
    defer d.exit();
    const area = try d.areaOf(name);
    const kept = try d.gpa.dupe(u32, stores);
    errdefer d.gpa.free(kept);
    try area.locks.append(d.gpa, .{ .owner = .{ .mailbox = mailbox.retain(), .page = page, .id = id }, .mode = mode, .stores = kept });
    grant(area, false);
    return area.locks.items[area.locks.items.len - 1].is_granted;
}

fn grant(area: *Area, tells: bool) void {
    for (area.locks.items, 0..) |*l, i| {
        if (l.is_granted) continue;
        l.is_granted = for (area.locks.items[0..i]) |*x| {
            if (x.conflicts(l)) break false;
        } else true;
        if (l.is_granted and tells) l.owner.mailbox.post(.{ .lock = .{ .page = l.owner.page, .id = l.owner.id } });
    }
}

pub fn unlock(d: *Databases, name: []const u8, mailbox: *Mailbox, page: u32, id: u32) void {
    d.enter();
    defer d.exit();
    const area = d.areas.get(name) orelse return;
    const owner: Owner = .{ .mailbox = mailbox, .page = page, .id = id };
    for (area.locks.items, 0..) |l, i| if (l.owner.eql(owner)) {
        d.freeLock(area.locks.orderedRemove(i));
        return grant(area, true);
    };
}

pub fn change(d: *Databases, name: []const u8, stores: []const u32) Allocator.Error!void {
    d.enter();
    defer d.exit();
    try d.bump(name, stores);
}

pub fn claim(d: *Databases, name: []const u8) Allocator.Error!bool {
    d.enter();
    defer d.exit();
    const area = try d.areaOf(name);
    defer area.is_claimed = true;
    return !area.is_claimed;
}

pub const Guard = struct { databases: *Databases, name: []const u8 };

pub fn hold(d: *Databases, name: []const u8, expected: u32) ?Guard {
    d.enter();
    const now = if (d.areas.get(name)) |area| area.revisions.get(0) orelse 0 else 0;
    if (now == expected) return .{ .databases = d, .name = name };
    d.exit();
    return null;
}

pub fn letGo(g: Guard, has_changed: bool) Allocator.Error!void {
    defer g.databases.exit();
    if (has_changed) try g.databases.bump(g.name, &.{0});
}

fn bump(d: *Databases, name: []const u8, stores: []const u32) Allocator.Error!void {
    const area = try d.areaOf(name);
    for (stores) |id| {
        const slot = try area.revisions.getOrPutValue(d.gpa, id, 0);
        slot.value_ptr.* +%= 1;
    }
}

pub fn revision(d: *Databases, name: []const u8, store: u32) u32 {
    d.enter();
    defer d.exit();
    const area = d.areas.get(name) orelse return 0;
    return area.revisions.get(store) orelse 0;
}

pub fn connect(d: *Databases, name: []const u8, mailbox: *Mailbox, page: u32, id: u32) Allocator.Error!void {
    d.enter();
    defer d.exit();
    const area = try d.areaOf(name);
    try area.connections.append(d.gpa, .{ .mailbox = mailbox.retain(), .page = page, .id = id });
}

pub fn disconnect(d: *Databases, name: []const u8, mailbox: *Mailbox, page: u32, id: u32) void {
    d.enter();
    defer d.exit();
    const area = d.areas.get(name) orelse return;
    const owner: Owner = .{ .mailbox = mailbox, .page = page, .id = id };
    for (area.connections.items, 0..) |x, i| if (x.eql(owner)) {
        area.connections.swapRemove(i).mailbox.release();
        return d.freed(name, area);
    };
}

fn freed(d: *Databases, name: []const u8, area: *Area) void {
    const x = area.asker orelse return;
    const kept = d.gpa.dupe(u8, name) catch return;
    x.mailbox.post(.{ .freed = .{ .page = x.page, .area = kept } });
}

pub fn others(d: *Databases, name: []const u8, mailbox: *const Mailbox) u32 {
    d.enter();
    defer d.exit();
    const area = d.areas.get(name) orelse return 0;
    var n: u32 = 0;
    for (area.connections.items) |x| {
        if (x.mailbox != mailbox) n += 1;
    }
    return n;
}

pub fn unanswered(d: *Databases, name: []const u8) usize {
    d.enter();
    defer d.exit();
    const area = d.areas.get(name) orelse return 0;
    return area.asked.items.len;
}

pub fn told(d: *Databases, name: []const u8, mailbox: *const Mailbox) void {
    d.enter();
    defer d.exit();
    const area = d.areas.get(name) orelse return;
    var i: usize = 0;
    while (i < area.asked.items.len) {
        if (area.asked.items[i].mailbox == mailbox) _ = area.asked.swapRemove(i) else i += 1;
    }
    if (area.asked.items.len == 0) d.freed(name, area);
}

pub fn upgrade(d: *Databases, name: []const u8, mailbox: *Mailbox, page: u32, old: f64, new: ?f64) Allocator.Error!void {
    d.enter();
    defer d.exit();
    const area = d.areas.get(name) orelse return;
    if (area.asker) |x| x.mailbox.release();
    area.asker = .{ .mailbox = mailbox.retain(), .page = page, .id = 0 };
    area.asked.clearRetainingCapacity();
    for (area.connections.items, 0..) |x, i| {
        if (x.mailbox == mailbox) continue;
        const is_known = for (area.connections.items[0..i]) |y| {
            if (y.mailbox == x.mailbox) break true;
        } else false;
        if (is_known) continue;
        try area.asked.ensureUnusedCapacity(d.gpa, 1);
        const kept = try d.gpa.dupe(u8, name);
        area.asked.appendAssumeCapacity(x);
        x.mailbox.post(.{ .upgrade = .{ .page = x.page, .area = kept, .old = old, .new = new } });
    }
}

pub fn dropConnections(d: *Databases, prefix: []const u8) void {
    d.enter();
    defer d.exit();
    var it = d.areas.iterator();
    while (it.next()) |entry| {
        const area = entry.value_ptr.*;
        if (!std.mem.startsWith(u8, entry.key_ptr.*, prefix)) continue;
        for (area.connections.items) |x| x.mailbox.release();
        area.connections.clearRetainingCapacity();
        area.asked.clearRetainingCapacity();
        d.freed(entry.key_ptr.*, area);
    }
}

pub fn forget(d: *Databases, mailbox: *const Mailbox, page: ?u32) void {
    d.enter();
    defer d.exit();
    var it = d.areas.iterator();
    while (it.next()) |entry| {
        const area = entry.value_ptr.*;
        var i: usize = 0;
        var has_changed = false;
        while (i < area.locks.items.len) {
            const l = area.locks.items[i];
            if (isOf(l.owner, mailbox, page)) {
                d.freeLock(area.locks.orderedRemove(i));
                has_changed = true;
            } else i += 1;
        }
        if (has_changed) grant(area, true);
        if (area.asker) |x| if (isOf(x, mailbox, page)) {
            x.mailbox.release();
            area.asker = null;
        };
        i = 0;
        has_changed = false;
        while (i < area.asked.items.len) {
            if (isOf(area.asked.items[i], mailbox, page)) {
                _ = area.asked.swapRemove(i);
                has_changed = true;
            } else i += 1;
        }
        i = 0;
        while (i < area.connections.items.len) {
            if (isOf(area.connections.items[i], mailbox, page)) {
                area.connections.swapRemove(i).mailbox.release();
                has_changed = true;
            } else i += 1;
        }
        if (has_changed) d.freed(entry.key_ptr.*, area);
    }
}

fn isOf(owner: Owner, mailbox: *const Mailbox, page: ?u32) bool {
    return owner.mailbox == mailbox and (page == null or owner.page == page.?);
}
