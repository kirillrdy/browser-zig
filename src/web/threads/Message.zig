const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("../../js/js.zig");
const b = @import("../bind.zig");
const serialize = @import("../serialize.zig");
const ports = @import("ports.zig");
const typed_array = js.typed_array;
const Buffer = typed_array.Buffer;
const Vm = b.Vm;
const Value = b.Value;
const Error = b.Error;

const Message = @This();

bytes: []const u8,
buffers: []Moved = &.{},
ends: []ports.End = &.{},

pub const Moved = struct { memory: []align(8) u8 = &.{}, length: usize = 0, max_length: ?usize = null };

pub const max_size = 1 << 30;

pub fn weight(m: *const Message) usize {
    var total = m.bytes.len + m.ends.len * 256;
    for (m.buffers) |x| total += x.memory.len;
    return total;
}

pub fn deinit(m: *Message, gpa: Allocator) void {
    gpa.free(m.bytes);
    for (m.buffers) |x| gpa.free(x.memory);
    gpa.free(m.buffers);
    for (m.ends) |x| x.close();
    gpa.free(m.ends);
}

pub fn copy(m: *const Message, gpa: Allocator) Allocator.Error!Message {
    std.debug.assert(m.buffers.len == 0 and m.ends.len == 0);
    return .{ .bytes = try gpa.dupe(u8, m.bytes) };
}

pub fn listed(vm: *Vm, a: Allocator, list: Value) Error![]const Value {
    if (!list.isObject()) return &.{};
    const n: usize = @intCast(try vm.lengthOf(list.asObject()));
    const out = try a.alloc(Value, n);
    for (out, 0..) |*v, i| v.* = try vm.get(list, .int(@intCast(i)));
    return out;
}

fn checkBuffer(vm: *Vm, v: Value) Error!*Buffer {
    const x = v.asObject().cell(Buffer);
    if (x.detached or x.owner != null or x.shared) return b.throwDom(vm, "DataCloneError", "An ArrayBuffer could not be cloned.", .{});
    return x;
}

pub fn pack(vm: *Vm, data: Value, buffer_list: Value, port_list: Value) Error!Message {
    const e = b.engineOf(vm);
    const gpa = e.threads.shared.gpa;
    var arena: std.heap.ArenaAllocator = .init(vm.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const moved = try listed(vm, a, buffer_list);
    const sent = try listed(vm, a, port_list);
    for (moved) |v| _ = try checkBuffer(vm, v);
    const bytes = try serialize.encodeMessage(vm, gpa, data, .{ .buffers = moved, .ports = sent, .limit = max_size });
    var m: Message = .{ .bytes = bytes };
    errdefer m.deinit(gpa);
    for (moved) |v| _ = try checkBuffer(vm, v);
    const buffers = try gpa.alloc(Moved, moved.len);
    @memset(buffers, .{});
    m.buffers = buffers;
    if (sent.len > 0) {
        const leave = try vm.getNamed(b.pageOf(vm).prelude, "portLeaves");
        var ends: std.ArrayList(ports.End) = try .initCapacity(gpa, sent.len);
        errdefer {
            for (ends.items) |x| x.close();
            ends.deinit(gpa);
        }
        for (sent) |p| {
            const id = try vm.toUint32(try vm.call(leave, .undefined, &.{p}));
            ends.appendAssumeCapacity(ports.detach(e, id) orelse return b.throwDom(vm, "DataCloneError", "A MessagePort could not be cloned.", .{}));
        }
        m.ends = try ends.toOwnedSlice(gpa);
    }
    for (buffers, moved) |*to, v| {
        const x = v.asObject().cell(Buffer);
        to.* = .{ .memory = x.memory, .length = x.length, .max_length = x.max_length };
        if (vm.heap.budget) |budget| budget.give(x.memory.len);
        x.memory = &.{};
        typed_array.detach(vm.gpa, x);
    }
    return m;
}

pub fn unpack(m: *Message, vm: *Vm) Error!?Value {
    const e = b.engineOf(vm);
    const buffers = try vm.newArray(&.{});
    for (m.buffers) |*x| {
        if (vm.heap.budget) |budget| if (!budget.take(x.memory.len)) return error.OutOfMemory;
        const memory = x.memory;
        x.memory = &.{};
        try buffers.push(&vm.heap, .object(try typed_array.adoptBuffer(vm, memory, x.length, x.max_length)));
    }
    const slot = try vm.root(.object(buffers));
    defer vm.unroot(slot);
    const arrived = try vm.newArray(&.{});
    const other = try vm.root(.object(arrived));
    defer vm.unroot(other);
    if (m.ends.len > 0) {
        const make = try vm.getNamed(b.pageOf(vm).prelude, "portArrives");
        const ends = m.ends;
        defer e.threads.shared.gpa.free(ends);
        m.ends = &.{};
        for (ends, 0..) |end, i| {
            errdefer for (ends[i + 1 ..]) |x| x.close();
            const id = try ports.attach(e, b.pageOf(vm), end);
            try arrived.push(&vm.heap, try vm.call(make, .undefined, &.{.int(@intCast(id))}));
        }
    }
    const data = try serialize.decodeMessage(vm, m.bytes, .{ .buffers = buffers.items(), .ports = arrived.items() }) orelse return null;
    return .object(try vm.newArray(&.{ data, .object(arrived) }));
}
