const std = @import("std");
const Allocator = std.mem.Allocator;
const Budget = @import("Budget.zig");
const Value = @import("value.zig").Value;
const cell_types = @import("cells.zig").types;
const Pool = @import("Pool.zig");
const Code = @import("bytecode.zig").Code;

const Heap = @This();

gpa: Allocator,
marking: Allocator,
budget: ?*Budget = null,
least_threshold: usize = usual_threshold,
blocks: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,
spare: std.ArrayList(*Block) = .empty,
pool: Pool = .{},
codes: std.ArrayList(*Code) = .empty,
survived: usize = 0,
open: [class_count]?*Block = @splat(null),
open_ptr: [class_count]usize = @splat(0),
open_end: [class_count]usize = @splat(0),
free_lists: [class_count]?*FreeCell = @splat(null),
low: usize = std.math.maxInt(usize),
high: usize = 0,
allocated: usize = 0,
threshold: usize = usual_threshold,
gray: std.ArrayList(*anyopaque) = .empty,
ephemerons: std.ArrayList(*anyopaque) = .empty,
live_external: usize = 0,
collecting: bool = false,
prototype_epoch: u32 = 1,
stress: bool = false,

pub const Kind = u8;
const free_kind: Kind = 0xFF;

pub const Header = packed struct(u64) {
    kind: Kind,
    marked: bool,
    needs_finalize: bool = false,
    _: u54 = 0,
};

pub const FreeCell = struct { next: ?*FreeCell };

const block_size = 256 << 10;
pub const usual_threshold = 256 << 20;
const cell_unit = 16;
const class_count = 1024 / cell_unit + 1;
pub const max_cell = 1024 - @sizeOf(Header);

pub const Block = struct {
    cell_size: u32,
    capacity: u32,
    count: u32,

    const first = std.mem.alignForward(usize, @sizeOf(Block), cell_unit);

    fn init(b: *Block, class: usize) void {
        const cell_size = class * cell_unit;
        b.* = .{ .cell_size = @intCast(cell_size), .capacity = @intCast((block_size - first) / cell_size), .count = 0 };
    }

    fn memory(b: *Block) []align(block_size) u8 {
        return @as([*]align(block_size) u8, @ptrCast(@alignCast(b)))[0..block_size];
    }

    fn cell(b: *Block, i: usize) *Header {
        return @ptrFromInt(@intFromPtr(b) + first + i * b.cell_size);
    }
};

pub fn kindOf(T: type) Kind {
    inline for (cell_types, 0..) |C, i| if (C == T) return i;
    @compileError(@typeName(T) ++ " is not a cell type");
}

pub fn cellSize(T: type) usize {
    return std.mem.alignForward(usize, @sizeOf(Header) + @sizeOf(T), cell_unit);
}

pub fn classOf(T: type) usize {
    return cellSize(T) / cell_unit;
}

fn needsAutoFinalize(T: type) bool {
    if (!@hasDecl(T, "finalize") and !@hasDecl(T, "finalizeIn")) return false;
    if (@hasDecl(T, "lazy_finalize") and T.lazy_finalize) return false;
    return true;
}

inline fn headerOf(ptr: *const anyopaque) *Header {
    return @ptrFromInt(@intFromPtr(ptr) - @sizeOf(Header));
}

pub fn deinit(h: *Heap) void {
    for (h.blocks.keys()) |address| {
        const block: *Block = @ptrFromInt(address);
        for (0..block.count) |i| {
            const header = block.cell(i);
            if (header.needs_finalize) h.finalize(header);
        }
        h.gpa.free(block.memory());
    }
    for (h.spare.items) |block| h.gpa.free(block.memory());
    h.spare.deinit(h.gpa);
    h.blocks.deinit(h.gpa);
    h.gray.deinit(h.marking);
    h.ephemerons.deinit(h.marking);
    h.codes.deinit(h.marking);
    h.pool.deinit(h.gpa);
}

pub inline fn flushFreeWords(_: *Heap) void {}

pub inline fn registerFinalizer(_: *Heap, ptr: *const anyopaque) void {
    headerOf(ptr).needs_finalize = true;
}

pub inline fn create(h: *Heap, T: type) Allocator.Error!*T {
    return h.createWithTail(T, 0);
}

pub inline fn createWithTail(h: *Heap, T: type, tail: usize) Allocator.Error!*T {
    comptime std.debug.assert(@alignOf(T) <= 8);
    const size = std.mem.alignForward(usize, @sizeOf(Header) + @sizeOf(T) + tail, cell_unit);
    const class = size / cell_unit;
    const auto_fin = comptime needsAutoFinalize(T);
    if (h.free_lists[class]) |free| {
        h.free_lists[class] = free.next;
        h.allocated += size;
        const header = headerOf(free);
        header.* = .{ .kind = comptime kindOf(T), .marked = false, .needs_finalize = auto_fin };
        return @ptrCast(@alignCast(free));
    }
    const ptr = h.open_ptr[class];
    if (ptr < h.open_end[class]) {
        h.open_ptr[class] = ptr + size;
        h.open[class].?.count += 1;
        h.allocated += size;
        const header: *Header = @ptrFromInt(ptr);
        header.* = .{ .kind = comptime kindOf(T), .marked = false, .needs_finalize = auto_fin };
        return @ptrFromInt(ptr + @sizeOf(Header));
    }
    return h.allocFromNewBlock(T, size, class);
}

fn allocFromNewBlock(h: *Heap, T: type, size: usize, class: usize) Allocator.Error!*T {
    @branchHint(.unlikely);
    const block = try h.addBlock(class);
    const base = @intFromPtr(block) + Block.first;
    block.count = 1;
    h.open_ptr[class] = base + size;
    h.open_end[class] = base + @as(usize, block.capacity) * size;
    h.allocated += size;
    const header: *Header = @ptrFromInt(base);
    header.* = .{ .kind = comptime kindOf(T), .marked = false, .needs_finalize = comptime needsAutoFinalize(T) };
    return @ptrFromInt(base + @sizeOf(Header));
}

fn addBlock(h: *Heap, class: usize) Allocator.Error!*Block {
    try h.blocks.ensureUnusedCapacity(h.gpa, 1);
    const block = h.spare.pop() orelse @as(*Block, @ptrCast(try h.gpa.alignedAlloc(u8, .fromByteUnits(block_size), block_size)));
    block.init(class);
    const address = @intFromPtr(block);
    h.blocks.putAssumeCapacity(address, {});
    h.low = @min(h.low, address);
    h.high = @max(h.high, address + block_size);
    h.open[class] = block;
    return block;
}

inline fn release(h: *Heap, header: *Header, class: usize) void {
    header.* = .{ .kind = free_kind, .marked = false, .needs_finalize = false };
    const free: *FreeCell = @ptrFromInt(@intFromPtr(header) + @sizeOf(Header));
    free.next = h.free_lists[class];
    h.free_lists[class] = free;
}

fn finalize(h: *Heap, header: *Header) void {
    switch (header.kind) {
        inline 0...cell_types.len - 1 => |k| {
            const T = cell_types[k];
            const body: *T = @ptrFromInt(@intFromPtr(header) + @sizeOf(Header));
            if (@hasDecl(T, "finalizeIn")) body.finalizeIn(h) else if (@hasDecl(T, "finalize")) body.finalize(h.gpa);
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

/// Whether enough has been allocated to collect while there is nothing else to do.
pub fn wantsCollection(h: *const Heap) bool {
    return h.allocated -| h.survived >= (h.threshold -| h.survived) / 3;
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
    h.gray.append(h.marking, @constCast(ptr)) catch @panic("out of memory during garbage collection");
}

pub fn markOptional(h: *Heap, ptr: anytype) void {
    if (ptr) |p| h.markCell(p);
}

pub inline fn isMarked(ptr: *const anyopaque) bool {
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
        if (i >= block.count) continue;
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
    for (h.codes.items) |c| c.forgetDead();
    h.codes.clearRetainingCapacity();
    h.free_lists = @splat(null);
    var live: usize = 0;
    var i: usize = 0;
    while (i < h.blocks.count()) {
        const block: *Block = @ptrFromInt(h.blocks.keys()[i]);
        const class = block.cell_size / cell_unit;
        const before = h.free_lists[class];
        var used: usize = 0;
        var n = block.count;
        while (n > 0) {
            n -= 1;
            const header = block.cell(n);
            if (header.marked) {
                header.marked = false;
                used += 1;
                continue;
            }
            if (header.needs_finalize) h.finalize(header);
            h.release(header, class);
        }
        if (used == 0) {
            h.free_lists[class] = before;
            h.blocks.swapRemoveAt(i);
            if (h.open[class] == block) {
                h.open[class] = null;
                h.open_ptr[class] = 0;
                h.open_end[class] = 0;
            }
            if (h.spare.items.len < h.least_threshold / block_size) {
                if (h.spare.append(h.gpa, block)) continue else |_| {}
            }
            h.gpa.free(block.memory());
            continue;
        }
        live += used * block.cell_size;
        i += 1;
    }
    const kept_external = h.live_external;
    h.live_external = 0;
    h.allocated = live + kept_external;
    h.survived = h.allocated;
    h.threshold = if (h.stress) 0 else @max(h.least_threshold, h.allocated * 2);
}

pub fn countExternal(h: *Heap, bytes: usize) void {
    h.live_external += bytes;
}
