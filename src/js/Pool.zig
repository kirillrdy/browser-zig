//! Storage for the properties and elements of objects. Small blocks are kept in lists by size, without locks.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;

const Pool = @This();

free_lists: [class_count]?*Free = @splat(null),
chunks: std.ArrayList([]Value) = .empty,
rest: []Value = &.{},

const Free = struct { next: ?*Free };

const step = 4;
const largest = 64;
const class_count = largest / step + 1;
const chunk_size = (64 << 10) / @sizeOf(Value);

pub fn deinit(p: *Pool, gpa: Allocator) void {
    for (p.chunks.items) |c| gpa.free(c);
    p.chunks.deinit(gpa);
}

/// Returns at least `count` values.
pub fn alloc(p: *Pool, gpa: Allocator, count: usize) Allocator.Error![]Value {
    if (count > largest) return try gpa.alloc(Value, count);
    const class = (count + step - 1) / step;
    const size = class * step;
    if (p.free_lists[class]) |f| {
        p.free_lists[class] = f.next;
        if (f.next) |next| @prefetch(next, .{ .rw = .write });
        return @as([*]Value, @ptrCast(f))[0..size];
    }
    if (p.rest.len < size) try p.grow(gpa);
    defer p.rest = p.rest[size..];
    return p.rest[0..size];
}

fn grow(p: *Pool, gpa: Allocator) Allocator.Error!void {
    @branchHint(.unlikely);
    try p.chunks.ensureUnusedCapacity(gpa, 1);
    const chunk = try gpa.alloc(Value, chunk_size);
    p.chunks.appendAssumeCapacity(chunk);
    if (p.rest.len >= step) p.free(gpa, p.rest);
    p.rest = chunk;
}

pub fn realloc(p: *Pool, gpa: Allocator, old: []Value, count: usize) Allocator.Error![]Value {
    if (old.len > largest and count > largest) return try gpa.realloc(old, count);
    const new = try p.alloc(gpa, count);
    const kept = @min(old.len, new.len);
    @memcpy(new[0..kept], old[0..kept]);
    if (old.len > 0) p.free(gpa, old);
    return new;
}

pub fn free(p: *Pool, gpa: Allocator, memory: []Value) void {
    if (memory.len > largest) return gpa.free(memory);
    const class = memory.len / step;
    const f: *Free = @ptrCast(memory.ptr);
    f.next = p.free_lists[class];
    p.free_lists[class] = f;
}

test Pool {
    const gpa = std.testing.allocator;
    var p: Pool = .{};
    defer p.deinit(gpa);
    var held: std.ArrayList([]Value) = .empty;
    defer held.deinit(gpa);
    for (0..3000) |i| {
        const m = try p.alloc(gpa, i % 90 + 1);
        try std.testing.expect(m.len > i % 90);
        @memset(m, .int(@intCast(i)));
        try held.append(gpa, m);
    }
    for (held.items, 0..) |*m, i| m.* = try p.realloc(gpa, m.*, i % 90 + 20);
    for (held.items, 0..) |m, i| {
        try std.testing.expectEqual(Value.int(@intCast(i)), m[i % 90]);
        p.free(gpa, m);
    }
}
