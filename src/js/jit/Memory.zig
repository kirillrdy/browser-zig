const std = @import("std");
const platform = @import("../../platform.zig");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const page = std.heap.page_size_min;
const Assembler = @import("Assembler.zig");

const Memory = @This();

region: []align(page) u8 = &.{},
used: usize = 0,
free: std.ArrayList(Range) = .empty,
random: std.Random.DefaultPrng = .init(0),

const Range = struct { start: usize, len: usize };
const unit = 32;
pub const limit = 64 << 20;

pub fn init(seed: u64) !Memory {
    const region = try std.posix.mmap(null, limit, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    return .{ .region = region, .random = .init(seed) };
}

pub fn deinit(m: *Memory, gpa: Allocator) void {
    if (m.region.len > 0) platform.release(m.region);
    m.free.deinit(gpa);
}

pub const Block = struct { memory: []const u8, base: usize };

pub fn install(m: *Memory, a: *Assembler) ?Block {
    const code = a.code.items;
    const slack = m.random.random().uintLessThan(usize, 8) * unit;
    const range = m.take(std.mem.alignForward(usize, code.len + slack, unit)) orelse return null;
    const memory = m.region[range.start..][0..range.len];
    a.relocate(@intFromPtr(memory.ptr) + slack);
    if (!m.protect(range, .{ .READ = true, .WRITE = true })) return null;
    @memset(memory[0..slack], 0xCC);
    @memcpy(memory[slack..][0..code.len], code);
    @memset(memory[slack + code.len ..], 0xCC);
    if (!m.protect(range, .{ .READ = true, .EXEC = true })) @panic("cannot make compiled code executable");
    return .{ .memory = memory, .base = @intFromPtr(memory.ptr) + slack };
}

pub fn release(m: *Memory, gpa: Allocator, memory: []const u8) void {
    m.give(gpa, .{ .start = @intFromPtr(memory.ptr) - @intFromPtr(m.region.ptr), .len = memory.len }) catch {};
}

fn protect(m: *Memory, range: Range, protection: linux.PROT) bool {
    const start = std.mem.alignBackward(usize, range.start, page);
    const end = std.mem.alignForward(usize, range.start + range.len, page);
    return linux.errno(linux.mprotect(m.region.ptr + start, end - start, protection)) == .SUCCESS;
}

fn take(m: *Memory, len: usize) ?Range {
    for (m.free.items, 0..) |*r, i| if (r.len >= len) {
        const start = r.start;
        r.start += len;
        r.len -= len;
        if (r.len == 0) _ = m.free.orderedRemove(i);
        return .{ .start = start, .len = len };
    };
    if (m.region.len - m.used < len) return null;
    m.used += len;
    return .{ .start = m.used - len, .len = len };
}

fn give(m: *Memory, gpa: Allocator, range: Range) Allocator.Error!void {
    const i = std.sort.lowerBound(Range, m.free.items, range.start, struct {
        fn order(start: usize, r: Range) std.math.Order {
            return std.math.order(start, r.start);
        }
    }.order);
    if (i > 0 and m.free.items[i - 1].start + m.free.items[i - 1].len == range.start) {
        const before = &m.free.items[i - 1];
        before.len += range.len;
        if (i < m.free.items.len and before.start + before.len == m.free.items[i].start) before.len += m.free.orderedRemove(i).len;
        return;
    }
    if (i < m.free.items.len and range.start + range.len == m.free.items[i].start) {
        m.free.items[i].start = range.start;
        m.free.items[i].len += range.len;
        return;
    }
    try m.free.insert(gpa, i, range);
}
