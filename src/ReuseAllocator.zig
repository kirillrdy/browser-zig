//! Hands what the main thread has freed back to it. Underneath, `std.heap.smp_allocator` takes a lock for each small
//! allocation, and maps new pages that the kernel has to clear for each large one.
//! Memory may move between threads: both allocators agree on the size of each piece.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const smp = std.heap.smp_allocator;

const Free = struct { next: ?*Free };

const min_shift = 3;
const max_shift = 15;
const small_limit = 1 << max_shift;
const large_limit = 8 << 20;
const large_count = 4 * (std.math.log2(large_limit) - max_shift);
const max_kept = 64 << 20;

threadlocal var is_main = false;
var small: [max_shift + 1]?*Free = @splat(null);
var large: [large_count]?*Free = @splat(null);
var kept: usize = 0;

/// Call this on the main thread, once.
pub fn init() Allocator {
    is_main = true;
    return .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

const Size = union(enum) {
    small: u6,
    large: struct { index: usize, bytes: usize },
    other,

    fn of(len: usize, alignment: Alignment) Size {
        const least = @max(len, alignment.toByteUnits());
        if (least <= small_limit) return .{ .small = @intCast(@max(min_shift, std.math.log2_int_ceil(usize, least))) };
        if (len > large_limit or alignment.toByteUnits() > std.heap.page_size_min) return .other;
        // Four sizes for each doubling.
        const shift = std.math.log2_int(usize, len - 1);
        const step = @as(usize, 1) << (shift - 2);
        const quarter = (len - 1 - (@as(usize, 1) << shift)) / step;
        return .{ .large = .{ .index = @as(usize, shift - max_shift) * 4 + quarter, .bytes = (@as(usize, 1) << shift) + (quarter + 1) * step } };
    }
};

fn pop(list: *?*Free) ?[*]u8 {
    const first = list.* orelse return null;
    list.* = first.next;
    return @ptrCast(first);
}

fn push(list: *?*Free, memory: [*]u8) void {
    const first: *Free = @ptrCast(@alignCast(memory));
    first.next = list.*;
    list.* = first;
}

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    switch (Size.of(len, alignment)) {
        .small => |shift| {
            if (is_main) if (pop(&small[shift])) |p| return p;
            return smp.rawAlloc(len, alignment, ra);
        },
        .large => |size| {
            if (is_main) if (pop(&large[size.index])) |p| {
                kept -= size.bytes;
                return p;
            };
            return smp.rawAlloc(size.bytes, alignment, ra);
        },
        .other => return smp.rawAlloc(len, alignment, ra),
    }
}

fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
    const new: Size = .of(new_len, alignment);
    return switch (Size.of(memory.len, alignment)) {
        .small => |shift| new == .small and new.small == shift,
        .large => |size| new == .large and new.large.index == size.index,
        .other => new == .other and smp.rawResize(memory, alignment, new_len, ra),
    };
}

fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
    if (Size.of(memory.len, alignment) == .other and Size.of(new_len, alignment) == .other) return smp.rawRemap(memory, alignment, new_len, ra);
    return if (resize(context, memory, alignment, new_len, ra)) memory.ptr else null;
}

fn free(_: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
    switch (Size.of(memory.len, alignment)) {
        .small => |shift| if (is_main) push(&small[shift], memory.ptr) else smp.rawFree(memory, alignment, ra),
        .large => |size| if (is_main and kept + size.bytes <= max_kept) {
            kept += size.bytes;
            push(&large[size.index], memory.ptr);
        } else smp.rawFree(memory.ptr[0..size.bytes], alignment, ra),
        .other => smp.rawFree(memory, alignment, ra),
    }
}

test "sizes cover what was asked for, without gaps between them" {
    var previous: usize = small_limit;
    var len: usize = small_limit + 1;
    while (len <= large_limit) : (len += 511) {
        const size = Size.of(len, .@"8").large;
        try std.testing.expect(size.bytes >= len and size.bytes <= len + len / 4 + 1 and size.index < large_count);
        try std.testing.expect(size.bytes >= previous and size.bytes % std.heap.page_size_min == 0);
        try std.testing.expectEqual(size, Size.of(size.bytes, .@"8").large);
        previous = size.bytes;
    }
    try std.testing.expectEqual(Size{ .small = max_shift }, Size.of(small_limit, .@"1"));
    try std.testing.expectEqual(Size{ .small = 12 }, Size.of(3, .fromByteUnits(4096)));
    try std.testing.expectEqual(Size.other, Size.of(1 << 18, .fromByteUnits(1 << 18)));
}

test "random allocations keep their contents" {
    const a = init();
    defer is_main = false;
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    var slots: [64][]u8 = @splat(&.{});
    defer for (slots) |s| a.free(s);
    for (0..20000) |i| {
        const slot = &slots[r.uintLessThan(usize, slots.len)];
        const byte: u8 = @truncate(@intFromPtr(slot) >> 4);
        const len = r.uintLessThan(usize, @as(usize, 2) << r.uintLessThan(u6, 20)) + 1;
        if (i % 3 == 0) {
            const old = slot.len;
            slot.* = try a.realloc(slot.*, len);
            if (len > old) @memset(slot.*[old..], byte);
        } else {
            a.free(slot.*);
            slot.* = try a.alloc(u8, len);
            @memset(slot.*, byte);
        }
        for ([_]usize{ 0, len / 2, len - 1 }) |at| try std.testing.expectEqual(byte, slot.*[at]);
    }
}
