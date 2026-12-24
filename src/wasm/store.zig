const std = @import("std");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const Heap = @import("../js/Heap.zig");
const Vm = @import("../js/Vm.zig");
const Value = @import("../js/value.zig").Value;
const Object = @import("../js/object.zig").Object;
const typed_array = @import("../js/typed_array.zig");
const code = @import("code.zig");
const ValType = code.ValType;
const FuncType = code.FuncType;
const Module = @import("Module.zig");
const Types = @import("Types.zig");
const page_size = Module.page_size;

/// What all instances of a virtual machine share.
pub const State = struct {
    types: Types,
    stack: []u64 = &.{},
    frames: []Frame = &.{},
    top: usize = 0,
    depth: usize = 0,

    pub const Frame = struct {
        next: [*]const code.Instruction,
        slots: [*]u64,
        body: *const code.Code,
        instance: *Instance,
    };

    const stack_size = 1 << 20;
    const max_depth = 1 << 16;

    /// The pages are only backed by memory once they are used.
    pub fn prepare(s: *State) Allocator.Error!void {
        if (s.stack.len > 0) return;
        const frames = try std.heap.page_allocator.alloc(Frame, max_depth);
        errdefer std.heap.page_allocator.free(frames);
        s.stack = try std.heap.page_allocator.alloc(u64, stack_size);
        s.frames = frames;
    }

    pub fn deinit(s: *State) void {
        s.types.deinit();
        if (s.stack.len == 0) return;
        std.heap.page_allocator.free(s.stack);
        std.heap.page_allocator.free(s.frames);
    }

    /// The stack does not say which slots hold references.
    pub fn trace(s: *State, h: *Heap) void {
        for (s.stack[0..s.top]) |word| h.markConservatively(word);
        for (s.frames[0..s.depth]) |f| h.markCell(f.instance);
    }
};

fn traceReference(h: *Heap, t: ValType, bits: u64) void {
    switch (t) {
        .funcref => if (bits != 0) h.markCell(@as(*Function, @ptrFromInt(bits))),
        .externref => h.mark(@fromBackingInt(@intCast(bits))),
        else => {},
    }
}

/// A module after compilation, as a garbage collected cell.
pub const Compiled = struct {
    module: Module,

    pub fn trace(m: *Compiled, h: *Heap) void {
        h.countExternal(m.module.arena.queryCapacity());
    }

    pub fn finalize(m: *Compiled, _: Allocator) void {
        m.module.deinit();
    }
};

pub const Function = struct {
    type: u32,
    index: u32 = 0,
    kind: union(enum) {
        wasm: struct { instance: *Instance, body: *const code.Code },
        host: Value,
    },
    /// What JavaScript sees of it
    object: ?*Object = null,

    pub fn trace(f: *Function, h: *Heap) void {
        h.markOptional(f.object);
        switch (f.kind) {
            .wasm => |w| h.markCell(w.instance),
            .host => |v| h.mark(v),
        }
    }
};

/// The address space for the largest size is reserved up front, so that growing never moves the memory.
pub const Memory = struct {
    region: []align(std.heap.page_size_min) u8,
    pages: u32 = 0,
    max: ?u32,
    /// The current ArrayBuffer over the memory
    buffer: ?*Object = null,
    object: ?*Object = null,

    pub fn create(h: *Heap, limits: Module.Limits) Allocator.Error!*Memory {
        const most = @max(1, @min(limits.max orelse Module.max_pages, Module.max_pages));
        const region = std.posix.mmap(null, @as(usize, most) * page_size, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0) catch return error.OutOfMemory;
        errdefer std.posix.munmap(region);
        const m = try h.create(Memory);
        m.* = .{ .region = region, .max = limits.max };
        errdefer m.region.len = 0;
        if (m.grow(h, limits.min) == null) return error.OutOfMemory;
        return m;
    }

    pub fn trace(m: *Memory, h: *Heap) void {
        h.markOptional(m.buffer);
        h.markOptional(m.object);
        h.countExternal(m.bytes().len);
    }

    pub fn finalize(m: *Memory, _: Allocator) void {
        if (m.region.len > 0) std.posix.munmap(m.region);
    }

    pub fn bytes(m: *const Memory) []align(std.heap.page_size_min) u8 {
        return m.region[0 .. @as(usize, m.pages) * page_size];
    }

    /// Returns the previous size in pages, or null if there is no room.
    pub fn grow(m: *Memory, h: *Heap, more: u32) ?u32 {
        const before = m.pages;
        const after = @as(u64, before) + more;
        if (after > (m.max orelse Module.max_pages) or after > Module.max_pages) return null;
        if (more > 0) {
            const added = m.region[@as(usize, before) * page_size ..][0 .. @as(usize, more) * page_size];
            if (linux.errno(linux.mprotect(added.ptr, added.len, .{ .READ = true, .WRITE = true })) != .SUCCESS) return null;
            h.external(added.len);
        }
        m.pages = @intCast(after);
        if (m.buffer) |o| {
            typed_array.detach(h.gpa, o.cell(typed_array.Buffer));
            m.buffer = null;
        }
        return before;
    }
};

pub const Table = struct {
    type: ValType,
    max: ?u32,
    elements: std.ArrayList(u64) = .empty,
    object: ?*Object = null,

    pub fn create(h: *Heap, t: Module.TableType, fill: u64) Allocator.Error!*Table {
        if (t.limits.min > Module.max_table) return error.OutOfMemory;
        const table = try h.create(Table);
        table.* = .{ .type = t.element, .max = t.limits.max };
        if (table.grow(h, t.limits.min, fill) == null) return error.OutOfMemory;
        return table;
    }

    pub fn trace(t: *Table, h: *Heap) void {
        h.markOptional(t.object);
        h.countExternal(t.elements.capacity * 8);
        for (t.elements.items) |e| traceReference(h, t.type, e);
    }

    pub fn finalize(t: *Table, gpa: Allocator) void {
        t.elements.deinit(gpa);
    }

    pub fn grow(t: *Table, h: *Heap, more: u32, fill: u64) ?u32 {
        const before: u32 = @intCast(t.elements.items.len);
        if (@as(u64, before) + more > @min(t.max orelse Module.max_table, Module.max_table)) return null;
        t.elements.appendNTimes(h.gpa, fill, more) catch return null;
        h.external(@as(usize, more) * 8);
        return before;
    }
};

pub const Global = struct {
    value: u64,
    type: ValType,
    mutable: bool,
    object: ?*Object = null,

    pub fn trace(g: *Global, h: *Heap) void {
        h.markOptional(g.object);
        traceReference(h, g.type, g.value);
    }
};

pub const Instance = struct {
    compiled: *Compiled,
    functions: []*Function = &.{},
    tables: []*Table = &.{},
    globals: []*Global = &.{},
    memory: ?*Memory = null,
    /// Contents of segments, emptied when they are dropped
    data: [][]const u8 = &.{},
    elements: [][]u64 = &.{},
    exports: ?*Object = null,
    /// How much of the lists above is filled in, for the collector
    ready: struct { functions: usize = 0, tables: usize = 0, globals: usize = 0, elements: usize = 0 } = .{},

    pub fn trace(i: *Instance, h: *Heap) void {
        h.markCell(i.compiled);
        for (i.functions[0..i.ready.functions]) |f| h.markCell(f);
        for (i.tables[0..i.ready.tables]) |t| h.markCell(t);
        for (i.globals[0..i.ready.globals]) |g| h.markCell(g);
        h.markOptional(i.memory);
        h.markOptional(i.exports);
        for (i.elements[0..i.ready.elements], i.compiled.module.elements[0..i.ready.elements]) |list, e| {
            for (list) |bits| traceReference(h, e.type, bits);
        }
        h.countExternal((i.functions.len + i.globals.len) * 8);
    }

    pub fn finalize(i: *Instance, gpa: Allocator) void {
        for (i.elements[0..i.ready.elements]) |list| gpa.free(list);
        gpa.free(i.elements);
        gpa.free(i.data);
        gpa.free(i.functions);
        gpa.free(i.tables);
        gpa.free(i.globals);
    }

    pub fn dropElements(i: *Instance, gpa: Allocator, segment: usize) void {
        gpa.free(i.elements[segment]);
        i.elements[segment] = &.{};
    }
};
