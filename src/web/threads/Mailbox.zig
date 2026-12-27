const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const Budget = @import("../../js/Budget.zig");
const Mail = @import("mail.zig").Mail;

const Mailbox = @This();

gpa: Allocator,
io: Io,
wake: ?std.posix.fd_t,
budget: *Budget,
owns_wake: bool = false,
refs: std.atomic.Value(u32) = .init(1),
held: std.atomic.Value(usize) = .init(0),
mutex: Io.Mutex = .init,
letters: std.ArrayList(*Letter) = .empty,
next: usize = 0,
is_closed: bool = false,

pub const Letter = struct { mail: Mail, weight: usize };

pub const max_held = 512 << 20;
const max_free = 4096;

pub fn create(gpa: Allocator, io: Io, wake: ?std.posix.fd_t, budget: *Budget) Allocator.Error!*Mailbox {
    const m = try gpa.create(Mailbox);
    m.* = .{ .gpa = gpa, .io = io, .wake = wake, .budget = budget };
    return m;
}

pub fn createWithWake(gpa: Allocator, io: Io, budget: *Budget) error{ OutOfMemory, SystemResources }!*Mailbox {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
    const wake: std.posix.fd_t = @intCast(rc);
    errdefer _ = linux.close(wake);
    const m = try create(gpa, io, wake, budget);
    m.owns_wake = true;
    return m;
}

pub fn retain(m: *Mailbox) *Mailbox {
    _ = m.refs.fetchAdd(1, .monotonic);
    return m;
}

pub fn release(m: *Mailbox) void {
    if (m.refs.fetchSub(1, .acq_rel) != 1) return;
    m.letters.deinit(m.gpa);
    if (m.owns_wake) _ = linux.close(m.wake.?);
    m.gpa.destroy(m);
}

pub fn hasRoom(m: *const Mailbox, weight: usize) bool {
    return m.held.load(.monotonic) +| weight <= max_held and m.budget.used.load(.monotonic) +| weight <= m.budget.limit;
}

pub fn post(m: *Mailbox, mail: Mail) void {
    var owned = mail;
    m.put(owned) catch return owned.deinit(m.gpa);
    m.ring();
}

fn put(m: *Mailbox, mail: Mail) error{ OutOfMemory, Closed }!void {
    const letter = try m.gpa.create(Letter);
    errdefer m.gpa.destroy(letter);
    letter.* = .{ .mail = mail, .weight = @sizeOf(Letter) + mail.weight() };
    m.mutex.lockUncancelable(m.io);
    defer m.mutex.unlock(m.io);
    if (m.is_closed) return error.Closed;
    try m.letters.ensureUnusedCapacity(m.gpa, 1);
    if (letter.weight > max_free and !m.budget.take(letter.weight)) return error.OutOfMemory;
    m.letters.appendAssumeCapacity(letter);
    _ = m.held.fetchAdd(letter.weight, .monotonic);
}

pub fn ring(m: *const Mailbox) void {
    if (m.wake) |fd| _ = linux.write(fd, std.mem.asBytes(&@as(u64, 1)), 8);
}

pub fn wait(m: *const Mailbox, ms: ?f64) void {
    var fds = [_]std.posix.pollfd{.{ .fd = m.wake.?, .events = std.posix.POLL.IN, .revents = 0 }};
    const limit: i32 = if (ms) |x| @ceil(std.math.clamp(x, 0, 1e6)) else -1;
    _ = std.posix.poll(&fds, limit) catch {};
    var count: u64 = 0;
    _ = linux.read(m.wake.?, std.mem.asBytes(&count), 8);
}

pub fn isEmpty(m: *Mailbox) bool {
    m.mutex.lockUncancelable(m.io);
    defer m.mutex.unlock(m.io);
    return m.next == m.letters.items.len;
}

pub fn take(m: *Mailbox) ?*Letter {
    m.mutex.lockUncancelable(m.io);
    defer m.mutex.unlock(m.io);
    if (m.next == m.letters.items.len) return null;
    defer {
        m.next += 1;
        if (m.next == m.letters.items.len) {
            m.letters.clearRetainingCapacity();
            m.next = 0;
        } else if (m.next >= 1024 and m.next * 2 > m.letters.items.len) {
            m.letters.replaceRangeAssumeCapacity(0, m.next, &.{});
            m.next = 0;
        }
    }
    return m.letters.items[m.next];
}

pub fn drop(m: *Mailbox, letter: *Letter) void {
    _ = m.held.fetchSub(letter.weight, .monotonic);
    if (letter.weight > max_free) m.budget.give(letter.weight);
    letter.mail.deinit(m.gpa);
    m.gpa.destroy(letter);
}

pub fn close(m: *Mailbox) void {
    {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        m.is_closed = true;
    }
    while (m.take()) |letter| m.drop(letter);
}
