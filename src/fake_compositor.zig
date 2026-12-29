const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const platform = @import("platform.zig");
const wayland = @import("wayland.zig");

const Compositor = @This();

const Kind = enum { display, registry, callback, compositor, surface, shm, pool, buffer, wm_base, xdg_surface, toplevel, seat, pointer, keyboard };
const Object = struct { kind: Kind, memory: []align(std.heap.page_size_min) const u8 = &.{}, width: u32 = 0, height: u32 = 0 };
const globals = [_]struct { []const u8, Kind, u32 }{
    .{ "wl_compositor", .compositor, 4 },
    .{ "wl_shm", .shm, 1 },
    .{ "xdg_wm_base", .wm_base, 1 },
    .{ "wl_seat", .seat, 7 },
};

gpa: Allocator,
io: Io,
fd: posix.fd_t,
client: posix.fd_t,
thread: std.Thread = undefined,
mutex: Io.Mutex = .init,
objects: std.AutoHashMapUnmanaged(u32, Object) = .empty,
in: std.ArrayList(u8) = .empty,
fds: std.ArrayList(posix.fd_t) = .empty,
surface: u32 = 0,
xdg_surface: u32 = 0,
pointer: u32 = 0,
keyboard: u32 = 0,
attached: u32 = 0,
frame: u32 = 0,
is_configured: bool = false,
is_broken: bool = false,
serial: u32 = 1,
title: std.ArrayList(u8) = .empty,
shown: std.ArrayList(u32) = .empty,
width: u32 = 0,
height: u32 = 0,
frames: u32 = 0,

pub fn start(c: *Compositor, gpa: Allocator, io: Io) !void {
    var pair: [2]posix.fd_t = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)) != .SUCCESS) return error.SystemResources;
    c.* = .{ .gpa = gpa, .io = io, .fd = pair[0], .client = pair[1] };
    try c.objects.put(gpa, 1, .{ .kind = .display });
    c.thread = try std.Thread.spawn(.{}, serve, .{c});
}

pub fn openWindow(c: *Compositor, width: u32, height: u32) !*wayland.Window {
    return wayland.Window.openOn(c.gpa, c.io, .{ .socket = .{ .handle = c.client, .address = .{ .ip4 = .loopback(0) } } }, width, height);
}

pub fn stop(c: *Compositor) void {
    _ = linux.shutdown(c.fd, linux.SHUT.RDWR);
    c.thread.join();
    _ = linux.close(c.fd);
    var it = c.objects.valueIterator();
    while (it.next()) |o| if (o.memory.len > 0) posix.munmap(o.memory);
    for (c.fds.items) |fd| _ = linux.close(fd);
    c.objects.deinit(c.gpa);
    c.in.deinit(c.gpa);
    c.fds.deinit(c.gpa);
    c.title.deinit(c.gpa);
    c.shown.deinit(c.gpa);
}

fn serve(c: *Compositor) void {
    while (c.read() catch |err| blk: {
        std.debug.print("compositor: {s}\n", .{@errorName(err)});
        c.is_broken = true;
        break :blk false;
    }) {}
}

fn read(c: *Compositor) !bool {
    var bytes: [16 * 1024]u8 = undefined;
    var control: [Io.net.cmsg.space(28 * 4)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var iov: [1]posix.iovec = .{.{ .base = &bytes, .len = bytes.len }};
    var message: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    const rc = linux.recvmsg(c.fd, &message, linux.MSG.CMSG_CLOEXEC);
    if (linux.errno(rc) == .INTR) return true;
    if (linux.errno(rc) != .SUCCESS or rc == 0) return false;
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    var it: Io.net.cmsg.Iterator = .{ .control = @alignCast(control[0..message.controllen]) };
    while (it.next()) |m| for (0..m.data.len / 4) |i| try c.fds.append(c.gpa, std.mem.readInt(i32, m.data[i * 4 ..][0..4], .native));
    try c.in.appendSlice(c.gpa, bytes[0..rc]);
    var pos: usize = 0;
    while (c.in.items.len - pos >= 8) {
        const object = word(c.in.items[pos..], 0);
        const second = word(c.in.items[pos..], 1);
        if (c.in.items.len - pos < second >> 16) break;
        try c.dispatch(object, @truncate(second), c.in.items[pos + 8 ..][0 .. (second >> 16) - 8]);
        pos += second >> 16;
    }
    c.in.replaceRangeAssumeCapacity(0, pos, &.{});
    return true;
}

fn word(bytes: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, bytes[i * 4 ..][0..4], .native);
}

fn send(c: *Compositor, object: u32, opcode: u16, args: []const u32) void {
    var out: [16]u32 = undefined;
    out[0] = object;
    out[1] = @as(u32, @intCast(8 + args.len * 4)) << 16 | opcode;
    @memcpy(out[2..][0..args.len], args);
    c.write(std.mem.sliceAsBytes(out[0 .. 2 + args.len]));
}

fn write(c: *Compositor, bytes: []const u8) void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = linux.sendto(c.fd, bytes[sent..].ptr, bytes.len - sent, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => sent += rc,
            .INTR => {},
            else => return,
        }
    }
}

fn announce(c: *Compositor, registry: u32) !void {
    for (globals, 0..) |g, i| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(c.gpa);
        const size = 8 + 4 + 4 + g[0].len + (4 - g[0].len % 4) + 4;
        for ([_]u32{ registry, @intCast(size << 16), @intCast(i), @intCast(g[0].len + 1) }) |x| try out.appendSlice(c.gpa, std.mem.asBytes(&x));
        try out.appendSlice(c.gpa, g[0]);
        try out.appendNTimes(c.gpa, 0, 4 - g[0].len % 4);
        try out.appendSlice(c.gpa, std.mem.asBytes(&g[2]));
        c.write(out.items);
    }
}

fn finish(c: *Compositor, callback: u32) void {
    c.send(callback, 0, &.{c.serial});
    _ = c.objects.remove(callback);
    c.send(1, 1, &.{callback});
}

fn dispatch(c: *Compositor, id: u32, opcode: u16, args: []const u8) !void {
    const o = c.objects.getPtr(id) orelse return error.UnknownObject;
    const kind = o.kind;
    switch (kind) {
        .display => {
            try c.add(word(args, 0), if (opcode == 0) .callback else .registry);
            if (opcode == 0) c.finish(word(args, 0)) else try c.announce(word(args, 0));
        },
        .registry => {
            const g = globals[word(args, 0)];
            const new = word(args, args.len / 4 - 1);
            try c.add(new, g[1]);
            if (g[1] == .seat) c.send(new, 0, &.{3});
        },
        .compositor => {
            c.surface = word(args, 0);
            try c.add(c.surface, .surface);
        },
        .shm => {
            if (c.fds.items.len == 0) return error.NoFile;
            const fd = c.fds.orderedRemove(0);
            defer _ = linux.close(fd);
            const memory = try posix.mmap(null, word(args, 1), .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
            try c.objects.put(c.gpa, word(args, 0), .{ .kind = .pool, .memory = memory });
        },
        .pool => switch (opcode) {
            0 => {
                const memory = o.memory;
                o.memory = &.{};
                try c.objects.put(c.gpa, word(args, 0), .{ .kind = .buffer, .memory = memory, .width = word(args, 2), .height = word(args, 3) });
            },
            else => c.drop(id),
        },
        .buffer => {
            posix.munmap(o.memory);
            c.drop(id);
        },
        .wm_base => if (opcode == 2) {
            c.xdg_surface = word(args, 0);
            try c.add(c.xdg_surface, .xdg_surface);
        },
        .xdg_surface => if (opcode == 1) try c.add(word(args, 0), .toplevel),
        .toplevel => if (opcode == 2) {
            c.title.clearRetainingCapacity();
            try c.title.appendSlice(c.gpa, args[4..][0 .. word(args, 0) - 1]);
        },
        .seat => {
            const new = word(args, 0);
            if (opcode == 0) c.pointer = new;
            if (opcode == 1) c.keyboard = new;
            try c.add(new, if (opcode == 0) .pointer else .keyboard);
        },
        .surface => switch (opcode) {
            1 => c.attached = word(args, 0),
            3 => {
                c.frame = word(args, 0);
                try c.add(c.frame, .callback);
            },
            6 => try c.commit(),
            else => {},
        },
        .callback, .pointer, .keyboard => {},
    }
}

fn add(c: *Compositor, id: u32, kind: Kind) !void {
    try c.objects.put(c.gpa, id, .{ .kind = kind });
}

fn drop(c: *Compositor, id: u32) void {
    _ = c.objects.remove(id);
    c.send(1, 1, &.{id});
}

fn commit(c: *Compositor) !void {
    if (!c.is_configured) {
        c.is_configured = true;
        return c.send(c.xdg_surface, 0, &.{c.serial});
    }
    if (c.attached != 0) {
        const b = c.objects.get(c.attached) orelse return error.UnknownObject;
        c.shown.clearRetainingCapacity();
        try c.shown.appendSlice(c.gpa, @ptrCast(b.memory[0 .. @as(usize, b.width) * b.height * 4]));
        c.width = b.width;
        c.height = b.height;
        c.frames += 1;
        c.send(c.attached, 0, &.{});
        c.attached = 0;
    }
    if (c.frame != 0) c.finish(c.frame);
    c.frame = 0;
}

fn event(c: *Compositor, object: u32, opcode: u16, args: []const u32) void {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    c.serial += 1;
    c.send(object, opcode, args);
}

fn fixed(x: f32) u32 {
    return @bitCast(@as(i32, @trunc(x * 256)));
}

pub fn enter(c: *Compositor, x: f32, y: f32) void {
    c.event(c.pointer, 0, &.{ c.serial, c.surface, fixed(x), fixed(y) });
}

pub fn move(c: *Compositor, x: f32, y: f32) void {
    c.event(c.pointer, 2, &.{ 0, fixed(x), fixed(y) });
}

pub fn button(c: *Compositor, code: u32, pressed: bool) void {
    c.event(c.pointer, 3, &.{ c.serial, 0, code, @intFromBool(pressed) });
}

pub fn scroll(c: *Compositor, clicks: i32) void {
    c.event(c.pointer, 9, &.{ 0, @bitCast(clicks * 120) });
    c.event(c.pointer, 5, &.{});
}

pub fn key(c: *Compositor, code: u32, pressed: bool) void {
    c.event(c.keyboard, 3, &.{ c.serial, 0, code, @intFromBool(pressed) });
}

pub fn modifiers(c: *Compositor, m: platform.Modifiers) void {
    const active = @as(u32, @intFromBool(m.shift)) | @as(u32, @intFromBool(m.ctrl)) << 2 | @as(u32, @intFromBool(m.alt)) << 3;
    c.event(c.keyboard, 4, &.{ c.serial, active, 0, 0, 0 });
}
