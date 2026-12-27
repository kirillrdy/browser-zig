const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Page = @import("../../Page.zig");
const Engine = @import("../Engine.zig");
const b = @import("../bind.zig");
const Mailbox = @import("Mailbox.zig");
const Message = @import("Message.zig");
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;

const max_held = 256 << 20;

pub const Table = struct {
    ports: std.AutoHashMapUnmanaged(u32, Port) = .empty,
    next_id: u32 = 1,
};

const Port = struct { end: End, page: *Page };

pub const Registry = struct {
    held: std.atomic.Value(usize) = .init(0),
    mutex: Io.Mutex = .init,
    channels: std.DoublyLinkedList = .{},

    pub fn deinit(r: *Registry) void {
        var it = r.channels.first;
        while (it) |node| : (it = node.next) {
            const channel: *Channel = @fieldParentPtr("node", node);
            channel.refs += 1;
        }
        it = r.channels.first;
        while (it) |node| : (it = node.next) {
            const channel: *Channel = @fieldParentPtr("node", node);
            for (0..2) |i| (End{ .channel = channel, .side = @intCast(i) }).empty();
        }
        while (r.channels.first) |node| {
            const channel: *Channel = @fieldParentPtr("node", node);
            std.debug.assert(channel.refs == 1);
            channel.release();
        }
    }
};

const Side = struct {
    queue: std.ArrayList(Message) = .empty,
    next: usize = 0,
    home: ?*Mailbox = null,
    id: u32 = 0,
    is_started: bool = false,
    is_announced: bool = false,
    is_closed: bool = false,

    fn announce(s: *Side) void {
        if (s.is_announced or !s.is_started or s.next == s.queue.items.len) return;
        const home = s.home orelse return;
        s.is_announced = true;
        home.post(.{ .port = s.id });
    }
};

pub const Channel = struct {
    gpa: Allocator,
    io: Io,
    registry: *Registry,
    node: std.DoublyLinkedList.Node = .{},
    refs: u32 = 2,
    mutex: Io.Mutex = .init,
    sides: [2]Side = .{ .{}, .{} },

    fn create(r: *Registry, gpa: Allocator, io: Io) Allocator.Error!*Channel {
        const c = try gpa.create(Channel);
        c.* = .{ .gpa = gpa, .io = io, .registry = r };
        r.mutex.lockUncancelable(io);
        defer r.mutex.unlock(io);
        r.channels.append(&c.node);
        return c;
    }

    fn release(c: *Channel) void {
        const r = c.registry;
        {
            r.mutex.lockUncancelable(c.io);
            defer r.mutex.unlock(c.io);
            c.refs -= 1;
            if (c.refs > 0) return;
            r.channels.remove(&c.node);
        }
        c.gpa.destroy(c);
    }
};

pub const End = struct {
    channel: *Channel,
    side: u1,

    fn own(e: End) *Side {
        return &e.channel.sides[e.side];
    }

    fn lock(e: End) void {
        e.channel.mutex.lockUncancelable(e.channel.io);
    }

    fn unlock(e: End) void {
        e.channel.mutex.unlock(e.channel.io);
    }

    fn settle(e: End, home: ?*Mailbox, id: u32) void {
        e.lock();
        defer e.unlock();
        const s = e.own();
        if (s.home) |old| old.release();
        s.home = if (home) |x| x.retain() else null;
        s.id = id;
        s.is_started = false;
        s.is_announced = false;
    }

    fn start(e: End) void {
        e.lock();
        defer e.unlock();
        e.own().is_started = true;
        e.own().announce();
    }

    fn put(e: End, message: Message) void {
        var owned = message;
        for (owned.ends) |x| if (x.channel == e.channel) return owned.deinit(e.channel.gpa);
        const weight = message.weight() + @sizeOf(Message);
        const is_kept = blk: {
            e.lock();
            defer e.unlock();
            const s = e.own();
            if (s.is_closed) break :blk false;
            s.queue.append(e.channel.gpa, message) catch break :blk false;
            _ = e.channel.registry.held.fetchAdd(weight, .monotonic);
            s.announce();
            break :blk true;
        };
        if (!is_kept) owned.deinit(e.channel.gpa);
    }

    fn take(e: End) ?Message {
        e.lock();
        defer e.unlock();
        const s = e.own();
        s.is_announced = false;
        if (s.next == s.queue.items.len) return null;
        const message = s.queue.items[s.next];
        s.next += 1;
        if (s.next == s.queue.items.len) {
            s.queue.clearRetainingCapacity();
            s.next = 0;
        }
        _ = e.channel.registry.held.fetchSub(message.weight() + @sizeOf(Message), .monotonic);
        s.announce();
        return message;
    }

    fn empty(e: End) void {
        const list = blk: {
            e.lock();
            defer e.unlock();
            const s = e.own();
            s.is_closed = true;
            defer {
                s.queue = .empty;
                s.next = 0;
            }
            break :blk .{ s.queue, s.next };
        };
        var queue, const from = list;
        for (queue.items[from..]) |*x| {
            _ = e.channel.registry.held.fetchSub(x.weight() + @sizeOf(Message), .monotonic);
            x.deinit(e.channel.gpa);
        }
        queue.deinit(e.channel.gpa);
    }

    pub fn close(e: End) void {
        e.settle(null, 0);
        e.empty();
        e.channel.release();
    }
};

fn keep(e: *Engine, page: *Page, end: End) Allocator.Error!u32 {
    const t = &e.threads.ports;
    try t.ports.ensureUnusedCapacity(e.gpa, 1);
    const id = t.next_id;
    t.next_id += 1;
    end.settle(e.threads.mailbox, id);
    t.ports.putAssumeCapacity(id, .{ .end = end, .page = page });
    return id;
}

pub fn attach(e: *Engine, page: *Page, end: End) Allocator.Error!u32 {
    return keep(e, page, end) catch |err| {
        end.close();
        return err;
    };
}

pub fn detach(e: *Engine, id: u32) ?End {
    const entry = e.threads.ports.ports.fetchRemove(id) orelse return null;
    const end = entry.value.end;
    end.settle(null, 0);
    return end;
}

pub fn pageOf(e: *Engine, id: u32) ?*Page {
    const port = e.threads.ports.ports.get(id) orelse return null;
    return if (port.page.detached) null else port.page;
}

pub fn forget(e: *Engine, page: *const Page) void {
    const t = &e.threads.ports;
    var is_done = false;
    while (!is_done) {
        var it = t.ports.iterator();
        is_done = while (it.next()) |x| {
            if (x.value_ptr.page != page) continue;
            const end = x.value_ptr.end;
            t.ports.removeByPtr(x.key_ptr);
            end.close();
            break false;
        } else true;
    }
}

pub fn deinit(e: *Engine) void {
    var it = e.threads.ports.ports.valueIterator();
    while (it.next()) |x| x.end.close();
    e.threads.ports.ports.deinit(e.gpa);
}

fn pair(vm: *Vm, _: *const Call) Error!Value {
    const e = b.engineOf(vm);
    const page = b.pageOf(vm);
    const shared = e.threads.shared;
    const channel = try Channel.create(&shared.ports, shared.gpa, shared.io);
    const one = attach(e, page, .{ .channel = channel, .side = 0 }) catch |err| {
        (End{ .channel = channel, .side = 1 }).close();
        return err;
    };
    const other = try attach(e, page, .{ .channel = channel, .side = 1 });
    return .object(try vm.newArray(&.{ .int(@intCast(one)), .int(@intCast(other)) }));
}

fn endAt(vm: *Vm, c: *const Call) Error!?End {
    const port = b.engineOf(vm).threads.ports.ports.get(try vm.toUint32(c.arg(0))) orelse return null;
    return port.end;
}

fn send(vm: *Vm, c: *const Call) Error!Value {
    const held = &b.engineOf(vm).threads.shared.ports.held;
    if (held.load(.monotonic) > max_held) return b.throwDom(vm, "DataCloneError", "Data cannot be cloned, out of memory.", .{});
    var message = try Message.pack(vm, c.arg(1), c.arg(2), c.arg(3));
    const end = try endAt(vm, c) orelse {
        message.deinit(b.engineOf(vm).threads.shared.gpa);
        return .undefined;
    };
    (End{ .channel = end.channel, .side = ~end.side }).put(message);
    return .undefined;
}

fn move(vm: *Vm, c: *const Call) Error!Value {
    if (b.engineOf(vm).threads.ports.ports.getPtr(try vm.toUint32(c.arg(0)))) |port| port.page = b.pageOf(vm);
    return .undefined;
}

fn start(vm: *Vm, c: *const Call) Error!Value {
    if (try endAt(vm, c)) |end| end.start();
    return .undefined;
}

fn close(vm: *Vm, c: *const Call) Error!Value {
    const port = b.engineOf(vm).threads.ports.ports.fetchRemove(try vm.toUint32(c.arg(0))) orelse return .undefined;
    port.value.end.close();
    return .undefined;
}

fn take(vm: *Vm, c: *const Call) Error!Value {
    const end = try endAt(vm, c) orelse return .undefined;
    var message = end.take() orelse return .undefined;
    defer message.deinit(b.engineOf(vm).threads.shared.gpa);
    return try message.unpack(vm) orelse .undefined;
}

pub const functions = [_]@import("../window.zig").NativeEntry{
    .{ "portPair", .{}, pair },
    .{ "portSend", .{}, send },
    .{ "portMove", .{}, move },
    .{ "portStart", .{}, start },
    .{ "portClose", .{}, close },
    .{ "portTake", .{}, take },
};
