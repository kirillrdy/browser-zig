const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const Budget = @This();

backing: Allocator,
limit: usize,
parent: ?*Budget = null,
used: std.atomic.Value(usize) = .init(0),

const small = 512 << 10;

pub fn allocator(b: *Budget) Allocator {
    return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

pub fn take(b: *Budget, n: usize) bool {
    if (b.parent) |p| if (!p.take(n)) return false;
    if (b.used.fetchAdd(n, .monotonic) +| n <= b.limitFor(n)) return true;
    b.give(n);
    return false;
}

/// Large requests leave something for small ones, or there would be no room to say that the memory ran out.
fn limitFor(b: *const Budget, n: usize) usize {
    return if (n > small) b.limit - b.limit / 32 else b.limit;
}

pub fn give(b: *Budget, n: usize) void {
    _ = b.used.fetchSub(n, .monotonic);
    if (b.parent) |p| p.give(n);
}

fn alloc(context: *anyopaque, n: usize, alignment: Alignment, address: usize) ?[*]u8 {
    const b: *Budget = @ptrCast(@alignCast(context));
    if (!b.take(n)) return null;
    return b.backing.rawAlloc(n, alignment, address) orelse {
        b.give(n);
        return null;
    };
}

fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, n: usize, address: usize) bool {
    const b: *Budget = @ptrCast(@alignCast(context));
    if (n > memory.len and !b.take(n - memory.len)) return false;
    const is_done = b.backing.rawResize(memory, alignment, n, address);
    b.settle(memory.len, n, is_done);
    return is_done;
}

fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, n: usize, address: usize) ?[*]u8 {
    const b: *Budget = @ptrCast(@alignCast(context));
    if (n > memory.len and !b.take(n - memory.len)) return null;
    const moved = b.backing.rawRemap(memory, alignment, n, address);
    b.settle(memory.len, n, moved != null);
    return moved;
}

fn settle(b: *Budget, before: usize, after: usize, is_done: bool) void {
    if (after > before and !is_done) b.give(after - before);
    if (after < before and is_done) b.give(before - after);
}

fn free(context: *anyopaque, memory: []u8, alignment: Alignment, address: usize) void {
    const b: *Budget = @ptrCast(@alignCast(context));
    b.backing.rawFree(memory, alignment, address);
    b.give(memory.len);
}

test "a budget refuses what goes over it and gets back what is freed" {
    var whole: Budget = .{ .backing = std.testing.allocator, .limit = 150 };
    var one: Budget = .{ .backing = std.testing.allocator, .limit = 100, .parent = &whole };
    var other: Budget = .{ .backing = std.testing.allocator, .limit = 100, .parent = &whole };
    const first = try one.allocator().alloc(u8, 90);
    try std.testing.expectError(error.OutOfMemory, one.allocator().alloc(u8, 11));
    try std.testing.expectError(error.OutOfMemory, other.allocator().alloc(u8, 61));
    const second = try other.allocator().alloc(u8, 60);
    one.allocator().free(first);
    other.allocator().free(second);
    try std.testing.expectEqual(0, whole.used.load(.monotonic) + one.used.load(.monotonic) + other.used.load(.monotonic));
}

test "large requests leave room for small ones" {
    var b: Budget = .{ .backing = std.testing.allocator, .limit = 32 << 20 };
    try std.testing.expect(b.take(30 << 20));
    try std.testing.expect(!b.take((1 << 20) + 1));
    try std.testing.expect(b.take(1 << 20));
    for (0..4) |_| try std.testing.expect(b.take(256 << 10));
    try std.testing.expect(!b.take(1));
}
