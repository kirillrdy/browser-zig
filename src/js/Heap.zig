const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;
const cell_types = @import("cells.zig").types;

const Heap = @This();

gpa: Allocator,
blocks: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,
free_lists: [class_count]?*FreeCell = @splat(null),
low: usize = std.math.maxInt(usize),
high: usize = 0,
allocated: usize = 0,
threshold: usize = 128 << 20,
gray: std.ArrayList(*anyopaque) = .empty,
ephemerons: std.ArrayList(*anyopaque) = .empty,
live_external: usize = 0,
collecting: bool = false,
prototype_epoch: u32 = 1,

pub const Kind = u8;
const free_kind: Kind = 0xFF;

const Header = packed struct(u64) {
    kind: Kind,
    marked: bool,
    _: u55 = 0,
};

const FreeCell = struct { next: ?*FreeCell };

const block_size = 256 << 10;
const cell_unit = 16;
const class_count = 1024 / cell_unit + 1;
pub const max_cell = 1024 - @sizeOf(Header);

const Block = struct {
    cell_size: usize,

    const first = std.mem.alignForward(usize, @sizeOf(Block), cell_unit);

    fn count(b: *const Block) usize {
        return (block_size - first) / b.cell_size;
    }

    fn cell(b: *Block, i: usize) *Header {
        return @ptrFromInt(@intFromPtr(b) + first + i * b.cell_size);
    }
};

fn kindOf(T: type) Kind {
    inline for (cell_types, 0..) |C, i| if (C == T) return i;
    @compileError(@typeName(T) ++ " is not a cell type");
}

fn headerOf(ptr: *const anyopaque) *Header {
    return @ptrFromInt(@intFromPtr(ptr) - @sizeOf(Header));
}

pub fn deinit(h: *Heap) void {
    for (h.blocks.keys()) |address| {
        const block: *Block = @ptrFromInt(address);
        for (0..block.count()) |i| h.finalize(block.cell(i));
        h.gpa.free(@as([*]align(block_size) u8, @ptrFromInt(address))[0..block_size]);
    }
    h.blocks.deinit(h.gpa);
    h.gray.deinit(h.gpa);
    h.ephemerons.deinit(h.gpa);
}

pub fn create(h: *Heap, T: type) Allocator.Error!*T {
    return h.createWithTail(T, 0);
}

pub fn createWithTail(h: *Heap, T: type, tail: usize) Allocator.Error!*T {
    comptime std.debug.assert(@alignOf(T) <= 8);
    const size = std.mem.alignForward(usize, @sizeOf(Header) + @sizeOf(T) + tail, cell_unit);
    const class = size / cell_unit;
    const free = h.free_lists[class] orelse try h.addBlock(class);
    h.free_lists[class] = free.next;
    h.allocated += size;
    const header = headerOf(free);
    header.* = .{ .kind = comptime kindOf(T), .marked = false };
    return @ptrCast(@alignCast(free));
}

fn addBlock(h: *Heap, class: usize) Allocator.Error!*FreeCell {
    @branchHint(.cold);
    try h.blocks.ensureUnusedCapacity(h.gpa, 1);
    const memory = try h.gpa.alignedAlloc(u8, .fromByteUnits(block_size), block_size);
    const block: *Block = @ptrCast(memory.ptr);
    block.* = .{ .cell_size = class * cell_unit };
    const address = @intFromPtr(block);
    h.blocks.putAssumeCapacity(address, {});
    h.low = @min(h.low, address);
    h.high = @max(h.high, address + block_size);
    var i = block.count();
    while (i > 0) {
        i -= 1;
        h.release(block.cell(i), class);
    }
    return h.free_lists[class].?;
}

fn release(h: *Heap, header: *Header, class: usize) void {
    header.* = .{ .kind = free_kind, .marked = false };
    const free: *FreeCell = @ptrFromInt(@intFromPtr(header) + @sizeOf(Header));
    free.next = h.free_lists[class];
    h.free_lists[class] = free;
}

fn finalize(h: *Heap, header: *Header) void {
    if (header.kind == free_kind) return;
    switch (header.kind) {
        inline 0...cell_types.len - 1 => |k| {
            const T = cell_types[k];
            if (@hasDecl(T, "finalize")) {
                const body: *T = @ptrFromInt(@intFromPtr(header) + @sizeOf(Header));
                body.finalize(h.gpa);
            }
        },
        else => unreachable,
    }
}

pub fn external(h: *Heap, bytes: usize) void {
    h.allocated += bytes;
}

pub fn shouldCollect(h: *const Heap) bool {
    return h.allocated >= h.threshold;
}

pub fn mark(h: *Heap, v: Value) void {
    if (v.heapPointer()) |p| h.markCell(p);
}

pub fn markAll(h: *Heap, values: []const Value) void {
    for (values) |v| h.mark(v);
}

pub fn markCell(h: *Heap, ptr: *const anyopaque) void {
    const header = headerOf(ptr);
    if (header.marked) return;
    header.marked = true;
    h.gray.append(h.gpa, @constCast(ptr)) catch @panic("out of memory during garbage collection");
}

pub fn markOptional(h: *Heap, ptr: anytype) void {
    if (ptr) |p| h.markCell(p);
}

pub fn isMarked(ptr: *const anyopaque) bool {
    return headerOf(ptr).marked;
}

pub fn valueIsLive(v: Value) bool {
    return if (v.heapPointer()) |p| isMarked(p) else true;
}

pub fn markConservatively(h: *Heap, word: usize) void {
    for ([2]usize{ word, word & 0xFFFF_FFFF_FFFF }) |address| {
        if (address < h.low or address >= h.high) continue;
        const base = std.mem.alignBackward(usize, address, block_size);
        if (!h.blocks.contains(base)) continue;
        const block: *Block = @ptrFromInt(base);
        if (address < base + Block.first) continue;
        const i = (address - base - Block.first) / block.cell_size;
        if (i >= block.count()) continue;
        const header = block.cell(i);
        if (header.kind != free_kind) h.markCell(@ptrFromInt(@intFromPtr(header) + @sizeOf(Header)));
        return;
    }
}

pub fn drain(h: *Heap) void {
    while (true) {
        while (h.gray.pop()) |ptr| switch (headerOf(ptr).kind) {
            inline 0...cell_types.len - 1 => |k| {
                const T = cell_types[k];
                if (@hasDecl(T, "trace")) @as(*T, @ptrCast(@alignCast(ptr))).trace(h);
            },
            else => unreachable,
        };
        for (h.ephemerons.items) |ptr| {
            const map: *@import("collections.zig").MapData = @ptrCast(@alignCast(ptr));
            map.traceEphemerons(h);
        }
        if (h.gray.items.len == 0) return;
    }
}

pub fn sweep(h: *Heap) void {
    for (h.ephemerons.items) |ptr| {
        const map: *@import("collections.zig").MapData = @ptrCast(@alignCast(ptr));
        map.dropDead();
    }
    h.ephemerons.clearRetainingCapacity();
    h.free_lists = @splat(null);
    var live: usize = 0;
    var i: usize = 0;
    while (i < h.blocks.count()) {
        const block: *Block = @ptrFromInt(h.blocks.keys()[i]);
        const class = block.cell_size / cell_unit;
        const before = h.free_lists[class];
        var used: usize = 0;
        var n = block.count();
        while (n > 0) {
            n -= 1;
            const header = block.cell(n);
            if (header.marked) {
                header.marked = false;
                used += 1;
                continue;
            }
            h.finalize(header);
            h.release(header, class);
        }
        if (used == 0) {
            h.free_lists[class] = before;
            h.blocks.swapRemoveAt(i);
            h.gpa.free(@as([*]align(block_size) u8, @ptrCast(@alignCast(block)))[0..block_size]);
            continue;
        }
        live += used * block.cell_size;
        i += 1;
    }
    const kept_external = h.live_external;
    h.live_external = 0;
    h.allocated = live + kept_external;
    h.threshold = @max(128 << 20, h.allocated * 2);
}

pub fn countExternal(h: *Heap, bytes: usize) void {
    h.live_external += bytes;
}
