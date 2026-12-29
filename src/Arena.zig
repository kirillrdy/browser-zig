//! `std.heap.ArenaAllocator` without its atomics, for memory that one thread uses at a time.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const Arena = @This();

child_allocator: Allocator,
state: State = .{},

pub const State = struct {
    first: ?*Node = null,
    position: usize = 0,
    end: usize = 0,

    pub fn promote(state: State, child_allocator: Allocator) Arena {
        return .{ .child_allocator = child_allocator, .state = state };
    }
};

const Node = struct {
    next: ?*Node,
    size: usize,

    fn memory(n: *Node) []align(@alignOf(Node)) u8 {
        return @as([*]align(@alignOf(Node)) u8, @ptrCast(n))[0..n.size];
    }
};

const least_size = 2048;

pub fn init(child_allocator: Allocator) Arena {
    return .{ .child_allocator = child_allocator };
}

pub fn initBuffer(child_allocator: Allocator, buffer: []align(@alignOf(Node)) u8) Arena {
    return .{
        .child_allocator = child_allocator,
        .state = .{ .first = null, .position = @intFromPtr(buffer.ptr), .end = @intFromPtr(buffer.ptr) + buffer.len },
    };
}

pub fn deinit(arena: Arena) void {
    var it = arena.state.first;
    while (it) |node| {
        it = node.next;
        arena.child_allocator.free(node.memory());
    }
}

pub fn allocator(arena: *Arena) Allocator {
    return .{ .ptr = arena, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

pub fn queryCapacity(arena: Arena) usize {
    var total: usize = 0;
    var it = arena.state.first;
    while (it) |node| : (it = node.next) total += node.size - @sizeOf(Node);
    return total;
}

pub const ResetMode = union(enum) { free_all, retain_capacity, retain_with_limit: usize };

pub fn reset(arena: *Arena, mode: ResetMode) bool {
    const first = arena.state.first orelse return true;
    const limit: usize = switch (mode) {
        .free_all => 0,
        .retain_capacity => std.math.maxInt(usize),
        .retain_with_limit => |limit| limit,
    };
    if (first.next == null and first.size - @sizeOf(Node) <= limit) {
        arena.state.position = @intFromPtr(first) + @sizeOf(Node);
        return true;
    }
    const total = arena.queryCapacity();
    arena.deinit();
    arena.state = .{};
    if (limit == 0) return true;
    return arena.grow(@min(total, limit)) != null;
}

fn grow(arena: *Arena, size: usize) ?void {
    @branchHint(.unlikely);
    const memory = arena.child_allocator.alignedAlloc(u8, .of(Node), size + @sizeOf(Node)) catch return null;
    adviseHuge(memory);
    const node: *Node = @ptrCast(memory.ptr);
    node.* = .{ .next = arena.state.first, .size = memory.len };
    arena.state = .{ .first = node, .position = @intFromPtr(node) + @sizeOf(Node), .end = @intFromPtr(node) + memory.len };
}

/// Asks for memory in large pages, as the first touch of every small one costs a trip to the kernel.
pub fn adviseHuge(memory: []u8) void {
    if (builtin.os.tag != .linux or memory.len < 2 << 20) return;
    const page = std.heap.pageSize();
    const start = std.mem.alignForward(usize, @intFromPtr(memory.ptr), page);
    const end = std.mem.alignBackward(usize, @intFromPtr(memory.ptr) + memory.len, page);
    _ = std.os.linux.madvise(@ptrFromInt(start), end - start, std.os.linux.MADV.HUGEPAGE);
}

fn alloc(context: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    const arena: *Arena = @ptrCast(@alignCast(context));
    const s = &arena.state;
    var start = alignment.forward(s.position);
    if (s.position == 0 or start > s.end or len > s.end - start) {
        const previous = if (s.first) |node| node.size else 0;
        arena.grow(@max(least_size, previous + previous / 2, len + alignment.toByteUnits())) orelse return null;
        start = alignment.forward(s.position);
    }
    s.position = start + len;
    return @ptrFromInt(start);
}

fn resize(context: *anyopaque, memory: []u8, _: Alignment, len: usize, _: usize) bool {
    const arena: *Arena = @ptrCast(@alignCast(context));
    const s = &arena.state;
    const start = @intFromPtr(memory.ptr);
    if (start + memory.len != s.position) return len <= memory.len;
    if (len > s.end - start) return false;
    s.position = start + len;
    return true;
}

fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, len: usize, address: usize) ?[*]u8 {
    return if (resize(context, memory, alignment, len, address)) memory.ptr else null;
}

fn free(context: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
    const arena: *Arena = @ptrCast(@alignCast(context));
    if (@intFromPtr(memory.ptr) + memory.len == arena.state.position) arena.state.position = @intFromPtr(memory.ptr);
}

test Arena {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(u32) = .empty;
    for (0..5000) |i| try list.append(a, @intCast(i));
    const page = try a.alignedAlloc(u8, .fromByteUnits(4096), 10);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(page.ptr), 4096));
    for (list.items, 0..) |x, i| try std.testing.expectEqual(i, x);
    const capacity = arena.queryCapacity();
    try std.testing.expect(arena.reset(.retain_capacity));
    try std.testing.expectEqual(capacity, arena.queryCapacity());
    const first = try a.create(u64);
    a.destroy(first);
    try std.testing.expectEqual(first, try a.create(u64));
    try std.testing.expect(arena.reset(.free_all));
    try std.testing.expectEqual(0, arena.queryCapacity());
}
